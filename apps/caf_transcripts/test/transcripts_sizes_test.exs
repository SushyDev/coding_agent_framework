defmodule CodingAgentFramework.TranscriptsSizesTest do
  # The sizing run of a read (F-898): the sizes wc gives, whatever the paths, and no size at all
  # when wc did not run to its end. A read that finds a session's sizes at what its fold read to
  # starts no tail, so "reads nothing" shows that every size was exact.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Transcripts

  setup do
    dir = test_dir()
    reads = Path.join(dir, "reads")
    File.write!(reads, "")

    # The shell takes an argument limit of 128 KB from a file `small`; Linux derives it from the
    # stack's size, and other systems have a fixed one.
    sh =
      wrap(dir, "sh", """
      [ -e '#{dir}/small' ] && ulimit -s 512
      exec #{program!(:sh)} "$@"
      """)

    tail =
      wrap(dir, "tail", """
      for f; do :; done
      printf '%s\\n' "$f" >> '#{reads}'
      exec #{program!(:tail)} "$@"
      """)

    # An armed `remove` names a file that goes between the shell's listing and wc's look at it.
    # An armed `status` ends wc with that status, once it printed its sizes.
    wc =
      wrap(dir, "wc", """
      if [ -e '#{dir}/remove' ]; then
        IFS= read -r f < '#{dir}/remove'
        #{program!(:rm)} -- "$f" '#{dir}/remove'
      fi
      [ -e '#{dir}/status' ] || exec #{program!(:wc)} "$@"
      #{program!(:wc)} "$@"
      read -r s < '#{dir}/status'
      exit "$s"
      """)

    t =
      start_supervised!(
        {Transcripts,
         programs: programs(host(), %{sh: sh, tail: tail, wc: wc}),
         accounts: ["work"],
         db: Path.join(dir, "t.db")}
      )

    {:ok, t: t, dir: dir, reads: reads}
  end

  defp wrap(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!#{program!(:sh)}\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  defp prompt(id),
    do: JSON.encode!(%{type: "user", promptId: id, message: %{content: "go #{id}"}}) <> "\n"

  defp side(text) do
    line = %{type: "user", isSidechain: true, agentId: "g1", message: %{content: text}}
    JSON.encode!(line) <> "\n"
  end

  defp session(dir, sid) do
    path = Path.join(dir, sid <> ".jsonl")
    File.mkdir_p!(dir)
    File.write!(path, prompt(sid))
    {"work", sid, path}
  end

  defp subagent({"work", _sid, path}, agent) do
    dir = Path.join(String.replace_suffix(path, ".jsonl", ""), "subagents")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "agent-#{agent}.meta.json"), ~s({"toolUseId":"t1"}\n))
    file = Path.join(dir, "agent-#{agent}.jsonl")
    File.write!(file, side("a"))
    file
  end

  # A read of `sessions`: what failed, and the files tail read.
  defp read(ctx, sessions) do
    {:ok, %{failed: failed}} = Transcripts.read(ctx.t, sessions, timeout: scaled(60_000))
    reads = ctx.reads |> File.read!() |> String.split("\n", trim: true)
    File.write!(ctx.reads, "")
    {failed, reads}
  end

  test "one session with no subagents is sized exactly", ctx do
    one = [{_, _, path}] = [session(ctx.dir, "s1")]
    assert read(ctx, one) == {[], [path]}
    assert read(ctx, one) == {[], []}
    File.write!(path, prompt("more"), [:append])
    assert read(ctx, one) == {[], [path]}
  end

  test "paths with spaces, quotes and a dollar sign are sized exactly, past the ninth too", ctx do
    dir = Path.join(ctx.dir, ~S(a "b" 'c' $1 `d`))
    sessions = for n <- 1..12, do: session(dir, "s #{n}")
    file = subagent(Enum.at(sessions, 10), "g 1")

    assert {[], reads} = read(ctx, sessions)
    assert file in reads
    assert read(ctx, sessions) == {[], []}
  end

  test "a subagent's file that grows is read, though its directory did not move", ctx do
    s = {_, _, path} = session(ctx.dir, "s1")
    file = subagent(s, "g1")
    assert {[], _} = read(ctx, [s])
    assert read(ctx, [s]) == {[], []}

    moved = File.stat!(Path.dirname(file)).mtime
    File.write!(file, side("b"), [:append])
    assert File.stat!(Path.dirname(file)).mtime == moved

    assert {[], reads} = read(ctx, [s])
    assert Enum.sort(reads) == Enum.sort([path, file])
    assert read(ctx, [s]) == {[], []}
  end

  test "a file that goes between the listing and wc is left out, and the others are sized", ctx do
    sessions = [a, {_, _, main}] = [session(ctx.dir, "s1"), session(ctx.dir, "s2")]
    file = subagent(a, "g1")
    assert {[], _} = read(ctx, sessions)

    File.write!(Path.join(ctx.dir, "remove"), main <> "\n")
    assert read(ctx, sessions) == {[{"work", "s2", {:unsized, :no_size}}], []}
    # The next read finds it gone.
    assert read(ctx, sessions) == {[], []}
    assert {:ok, %{problem: "no_file"}} = Transcripts.session(ctx.t, "work", "s2")

    File.write!(Path.join(ctx.dir, "remove"), file <> "\n")
    assert {[], _} = read(ctx, sessions)
    assert {:ok, s1} = Transcripts.session(ctx.t, "work", "s1")
    assert s1.files["g1"].problem == "no_file"
  end

  test "a wc that did not end well sizes no session, whatever it printed", ctx do
    sessions = [session(ctx.dir, "s1"), session(ctx.dir, "s2")]
    assert {[], [_, _]} = read(ctx, sessions)

    File.write!(Path.join(ctx.dir, "status"), "137\n")
    assert {failed, []} = read(ctx, sessions)
    assert [{"work", "s1", {:unsized, {:sh, 137, _}}}, {"work", "s2", _}] = Enum.sort(failed)

    # A status of 1 is a file wc could not size: the others' sizes stand.
    File.write!(Path.join(ctx.dir, "status"), "1\n")
    assert read(ctx, sessions) == {[], []}
  end

  # More bytes of names than any host here takes for one program.
  test "a list past the argument limit names its sessions unsized", ctx do
    s = session(ctx.dir, "s1")
    dir = ctx.dir |> Path.join("s1/subagents") |> tap(&File.mkdir_p!/1)
    assert {[], [_]} = read(ctx, [s])

    long = String.duplicate("x", 200)
    for n <- 1..5_000, do: File.touch!(Path.join(dir, "agent-#{n}#{long}.jsonl"))
    File.touch!(Path.join(ctx.dir, "small"))

    assert {[{"work", "s1", {:unsized, {:sh, status, _}}}], []} = read(ctx, [s])
    assert status not in [0, 1]
  end
end
