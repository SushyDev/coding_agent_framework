defmodule CodingAgentFramework.TranscriptsPassTest do
  # A read of every known session sizes the files first and reads only the ones that changed
  # (F-743, `model/tla/TranscriptPass.tla`). The host's sh and tail are wrapped: each sh run
  # adds a line to `runs`, and each tail names the file it reads in `reads`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Store, Transcripts}
  alias CodingAgentFramework.Transcripts.Table

  # More than one sizing run's worth (200), so the pass sizes in two runs.
  @sessions 250

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp prompt(id), do: line(%{type: "user", promptId: id, message: %{content: "go #{id}"}})

  defp side(id),
    do: line(%{type: "user", isSidechain: true, agentId: "g1", message: %{content: id}})

  defp wrap(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!#{program!(:sh)}\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  defp logged(path) do
    lines = path |> File.read!() |> String.split("\n", trim: true)
    File.write!(path, "")
    lines
  end

  setup do
    dir = test_dir()
    runs = Path.join(dir, "runs")
    reads = Path.join(dir, "reads")
    File.write!(runs, "")
    File.write!(reads, "")

    sh = wrap(dir, "sh", "printf 'run\\n' >> #{runs}\nexec #{program!(:sh)} \"$@\"\n")

    # An armed `swap` file replaces the next file tail reads, just before it reads it: a file
    # rewritten between its sizing and its read.
    tail =
      wrap(dir, "tail", """
      for a; do f="$a"; done
      printf '%s\\n' "$f" >> #{reads}
      if [ -f #{dir}/swap ]; then mv #{dir}/swap "$f"; fi
      exec #{program!(:tail)} "$@"
      """)

    sessions =
      for n <- 1..@sessions do
        path = Path.join(dir, "s#{n}.jsonl")
        File.write!(path, prompt("p#{n}"))
        {"work", "s#{n}", path}
      end

    # One session has a subagent's own file beside it.
    sub = Path.join([dir, "s2", "subagents"])
    File.mkdir_p!(sub)
    File.write!(Path.join(sub, "agent-g1.meta.json"), line(%{toolUseId: "t1"}))
    File.write!(Path.join(sub, "agent-g1.jsonl"), side("a"))

    db = Path.join(dir, "t.db")
    opts = [programs: programs(host(), %{sh: sh, tail: tail}), accounts: ["work"], db: db]
    t = start_supervised!({Transcripts, opts})

    {:ok, %{failed: []}} = Transcripts.read(t, sessions, timeout: scaled(300_000))
    logged(runs)
    logged(reads)
    %{t: t, dir: dir, runs: runs, reads: reads, db: db, opts: opts}
  end

  defp pass(ctx) do
    {:ok, result} = Transcripts.read(ctx.t, :known, timeout: scaled(60_000))
    {result, logged(ctx.runs), logged(ctx.reads)}
  end

  test "a pass reads only the files that changed, and never an ended unchanged one", ctx do
    # Nothing changed: the pass is its two sizing runs and reads no file.
    assert {%{failed: [], ids: []}, ["run", "run"], []} = pass(ctx)

    grown = Path.join(ctx.dir, "s1.jsonl")
    File.write!(grown, prompt("p1b"), [:append])
    sub = Path.join([ctx.dir, "s2", "subagents", "agent-g1.jsonl"])
    File.write!(sub, side("b"), [:append])
    shrunk = Path.join(ctx.dir, "s3.jsonl")
    File.write!(shrunk, "")
    gone = Path.join(ctx.dir, "s4.jsonl")
    File.rm!(gone)

    {%{failed: []}, runs, reads} = pass(ctx)

    # Only the sessions that changed are read: s1's file, s2's main file and its subagent's,
    # s3's file. s4's is gone: its read finds no file before tail runs.
    assert Enum.sort(Enum.uniq(reads)) ==
             Enum.sort([grown, Path.join(ctx.dir, "s2.jsonl"), sub, shrunk])

    # The pass is bounded: two sizing runs, and one run per read and for the gone file.
    assert length(runs) == 2 + length(reads) + 1

    {:ok, s1} = Transcripts.session(ctx.t, "work", "s1")
    assert "p1b" in Enum.map(s1.prompts, & &1.prompt_id)
    {:ok, s3} = Transcripts.session(ctx.t, "work", "s3")
    assert s3.problem == "rewritten"
    {:ok, s4} = Transcripts.session(ctx.t, "work", "s4")
    assert s4.problem == "no_file"

    # Once read, each is unchanged again, the gone file too.
    assert {%{failed: []}, ["run", "run"], []} = pass(ctx)
  end

  # Stops the reader, takes `:meta_size` out of s2's stored entry, as a fold stored before F-594
  # has it, and starts the reader on it.
  defp restart_on_old_entry(ctx) do
    stop_supervised!(Transcripts)
    {:ok, db} = Table.open(ctx.db)
    [%{fold: bytes}] = Store.select(db, "transcripts_sessions", [:fold], "session_id = 's2'", [])
    fold = :erlang.binary_to_term(bytes)
    old = update_in(fold.files["g1"], &Map.delete(&1, :meta_size))
    assert map_size(old.files["g1"]) == map_size(fold.files["g1"]) - 1

    Store.query(db, "UPDATE transcripts_sessions SET fold = ?1 WHERE session_id = 's2'", [
      {:blob, :erlang.term_to_binary(old)}
    ])

    %{ctx | t: start_supervised!({Transcripts, ctx.opts})}
  end

  test "an entry stored before its meta's size was kept is read once more, then unchanged",
       ctx do
    ctx = restart_on_old_entry(ctx)
    meta = Path.join([ctx.dir, "s2", "subagents", "agent-g1.meta.json"])

    assert {%{failed: []}, _, reads} = pass(ctx)
    assert meta in reads
    refute Path.join([ctx.dir, "s2", "subagents", "agent-g1.jsonl"]) in reads
    assert {%{failed: []}, ["run", "run"], []} = pass(ctx)
  end

  test "an entry stored before its meta's size was kept is read again when its file shrank",
       ctx do
    ctx = restart_on_old_entry(ctx)
    File.write!(Path.join([ctx.dir, "s2", "subagents", "agent-g1.jsonl"]), "")

    assert {%{failed: []}, _, _} = pass(ctx)
    {:ok, s2} = Transcripts.session(ctx.t, "work", "s2")
    assert s2.files["g1"].problem == "rewritten"
    assert {%{failed: []}, ["run", "run"], []} = pass(ctx)
  end

  # F-758 (`TurnKept.tla`'s NoRewrites): a file rewritten after its sizing, back to the size its
  # fold read to, is folded anew at the same offset. Only the count of rewrites moves.
  test "a rewrite folded to the same offset moves the reader's count", ctx do
    file = Path.join(ctx.dir, "s6.jsonl")
    assert {:ok, %{offset: at, rewrites: 0}} = Transcripts.reached(ctx.t, "work", "s6")
    File.write!(file, prompt("p6b"), [:append])
    swap = Path.join(ctx.dir, "swap")
    # The same size as the first line, with other bytes in the fold's seam.
    File.write!(swap, prompt("q6"))
    assert byte_size(prompt("q6")) == at

    {%{failed: []}, _runs, _reads} = pass(ctx)
    refute File.exists?(swap)
    assert {:ok, %{offset: ^at, rewrites: 1}} = Transcripts.reached(ctx.t, "work", "s6")
    assert {:ok, ^at} = Transcripts.offset(ctx.t, "work", "s6")
  end

  # F-758: a text says whether it is of the file the reader folded, by the fold's seam.
  test "a text of a file rewritten at its fold's size is not folded", ctx do
    assert {:ok, %{bytes: bytes, from: 0, folded: true}} =
             Transcripts.text(ctx.t, "work", "s8", 0)

    assert bytes == prompt("p8")
    # From inside the seam: the 10 bytes asked for, and the seam read before them.
    assert {:ok, %{bytes: last, folded: true}} =
             Transcripts.text(ctx.t, "work", "s8", {:last, 10})

    assert last == binary_part(bytes, byte_size(bytes) - 10, 10)
    File.write!(Path.join(ctx.dir, "s8.jsonl"), prompt("q8"))
    assert {:ok, %{bytes: bytes, folded: false}} = Transcripts.text(ctx.t, "work", "s8", 0)
    assert bytes == prompt("q8")

    # A fold at offset 0 has no seam: a text of its file, grown since, is never folded.
    empty = Path.join(ctx.dir, "s9.jsonl")
    File.write!(empty, "")
    {%{failed: []}, _runs, _reads} = pass(ctx)
    assert {:ok, 0} = Transcripts.offset(ctx.t, "work", "s9")
    File.write!(empty, prompt("p9b"))
    assert {:ok, %{bytes: bytes, folded: false}} = Transcripts.text(ctx.t, "work", "s9", 0)
    assert bytes == prompt("p9b")
  end

  # F-758: a call the reader takes after its caller's deadline reads nothing.
  test "a call past its caller's deadline is not run", ctx do
    File.write!(Path.join(ctx.dir, "s7.jsonl"), prompt("p7b"), [:append])
    :ok = :sys.suspend(ctx.t)
    late = Task.async(fn -> Transcripts.read(ctx.t, :known, timeout: 50) end)
    assert {:unknown, {:timeout, 50}} = Task.await(late, scaled(5_000))
    :ok = :sys.resume(ctx.t)

    # The reader took the late call before this one, and ran no shell for it.
    assert {:ok, %{}} = Transcripts.rows(ctx.t, "work")
    assert {[], []} = {logged(ctx.runs), logged(ctx.reads)}

    # The next call in time reads the file.
    assert {%{failed: []}, _runs, [_]} = pass(ctx)
  end

  test "a file that cannot be sized is named in failed, never passed over", ctx do
    locked = Path.join(ctx.dir, "s5.jsonl")
    File.chmod!(locked, 0o000)

    assert {%{failed: [{"work", "s5", {:unsized, :no_size}}]}, ["run", "run"], []} = pass(ctx)
    assert {%{failed: [{"work", "s5", {:unsized, :no_size}}]}, _, []} = pass(ctx)

    File.chmod!(locked, 0o644)
    File.write!(locked, prompt("p5b"), [:append])
    assert {%{failed: []}, _, [^locked]} = pass(ctx)
  end
end
