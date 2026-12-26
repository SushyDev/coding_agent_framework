defmodule CodingAgentFramework.Copies.StaleTest do
  # Nothing stale is built (F-923): two worktrees are synced, one after the other, into one copy,
  # and a real `mix compile` runs in it after each sync. The second must see the second worktree's
  # text. The host's ssh is a stand-in that runs the command here.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Programs}

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
  # The older of the two times a worktree's files get, long before any build of a test.
  @new 1_750_000_000
  @old 1_600_000_000
  # Text of the send's host side, and of no other command.
  @send "0.05"
  @expr ~S'IO.puts("#{A.v()} #{D.v()} #{:e.v()} #{Code.ensure_loaded?(B)}")'

  setup do
    dir = test_dir()
    ssh = Path.join(dir, "ssh")

    File.write!(ssh <> ".new", """
    #!#{program!(:bash)}
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    # Each command is kept, and one that names the text in `cut-at` never reaches the host.
    printf '%s\\n' "$*" >> "#{dir}/sent"
    if [ -e "#{dir}/cut-at" ]; then
      case "$*" in *"$(#{program!(:cat)} "#{dir}/cut-at")"*) exit 255 ;; esac
    fi
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh <> ".new", 0o755)
    File.rename!(ssh <> ".new", ssh)
    {:ok, remote} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), programs().paths)
    # What a build makes stays when the copy changes worktrees, so each second build is on it.
    keeps = [checkouts: %{"p" => "/src/p"}, keeps: %{"p" => %{own: ["_build", "deps"]}}]

    copies =
      start_supervised!({Copies, [dir: Path.join(dir, "local"), programs: programs()] ++ keeps})

    copy = %{
      programs: remote,
      dir: Path.join(dir, "box"),
      project: "p",
      name: "+copy-1",
      tree: "p"
    }

    {:ok, {path, _}} = Copies.tree(copy)
    %{dir: dir, copies: copies, copy: copy, path: path}
  end

  test "an older text of a module, of mix.exs and of an Erlang module is built, and back", c do
    keep = %{"lib/keep.ex" => "defmodule Keep do\nend\n"}
    one = worktree(c, "one", @new, Map.merge(keep, project("one", %{"lib/b.ex" => gone()})))
    two = worktree(c, "two", @old, Map.merge(keep, project("two")))

    assert built(c, one) == "one one one true"
    kept = File.stat!(Path.join(c.path, "lib/keep.ex"))
    # The outputs are of the second the next sync begins in: a tool that compares whole seconds
    # sees a new text only when the sync writes it in a later one.
    begin_second()
    for f <- Path.wildcard(Path.join(c.path, "_build/**"), match_dot: true), do: File.touch!(f)
    assert built(c, two) == "two two two false"
    assert built(c, one) == "one one one true"
    # The file both have was not written again, so what it built stays.
    assert File.stat!(Path.join(c.path, "lib/keep.ex")).mtime == kept.mtime
  end

  test "a link that points to another file builds that file", c do
    texts = %{"src/x.txt" => module("one"), "src/y.txt" => module("two")}
    files = Map.merge(project("one"), texts) |> Map.delete("lib/a.ex")
    one = worktree(c, "one", @old, files, %{"lib/a.ex" => "../src/x.txt"})
    two = worktree(c, "two", @old, files, %{"lib/a.ex" => "../src/y.txt"})
    marker = Path.join([Path.dirname(c.path), ".caf-setup", "p", "0"])

    assert built(c, one, [], @expr, clean_on_link: true) == "one one one false"
    # The two files get one time, as they have when one sync wrote both within a second.
    for f <- ["x", "y"], do: File.touch!(Path.join(c.path, "src/#{f}.txt"), @old)
    assert built(c, one, [], @expr, clean_on_link: true) == "one one one false"
    File.mkdir_p!(Path.dirname(marker))
    File.write!(marker, "done\n")

    assert built(c, two, [], @expr, clean_on_link: true) == "two one one false"
    refute File.exists?(marker)
  end

  test "a changed lock builds the dependency it names", c do
    dep = Path.join(c.dir, "dep")
    first = dependency(dep, "one")
    second = dependency(dep, "two")

    files = fn rev ->
      lock = ~s(%{\n  "q": {:git, "#{dep}", "#{rev}", []},\n}\n)
      Map.merge(project("one", %{}, ~s({:q, git: "#{dep}"})), %{"mix.lock" => lock})
    end

    one = worktree(c, "one", @new, files.(first))
    two = worktree(c, "two", @old, files.(second))
    expr = "IO.puts(Q.v())"
    assert built(c, one, ["deps.get"], expr) == "one"
    assert built(c, two, ["deps.get"], expr) == "two"
  end

  test "a removal for a link, cut before the link is written, is done again", c do
    files = %{".gitignore" => "_build/\n", "x" => "x", "y" => "y"}
    one = worktree(c, "one", @new, files, %{"l" => "x"})
    two = worktree(c, "two", @new, files, %{"l" => "y"})
    sync(c, one)
    output = output(c)

    # The removal is done on the host, and the send never gets there.
    File.write!(Path.join(c.dir, "cut-at"), @send)
    assert {:ok, :taken} = Copies.take(c.copies, c.copy, "cut")
    opts = [timeout: scaled(5_000), lock_wait: scaled(200), clean_on_link: true]
    assert {:refused, {:sync, _}} = Copies.sync(c.copies, c.copy, "cut", two, opts)
    refute File.exists?(output)
    assert File.read_link!(Path.join(c.path, "l")) == "x"

    # What is built there since goes too, as the link still differs. The cut sync keeps the turn
    # until its host side can no longer begin.
    output(c)
    File.rm!(Path.join(c.dir, "cut-at"))
    take = fn -> Copies.take(c.copies, c.copy, "next") end
    assert {:ok, :taken} = await(take, scaled(20_000))
    assert {:ok, _} = Copies.sync(c.copies, c.copy, "next", two, opts)
    refute File.exists?(output)
    assert File.read_link!(Path.join(c.path, "l")) == "y"
  end

  test "a sync with nothing to write sends nothing, so it waits for no second", c do
    sent = Path.join(c.dir, "sent")
    wt = worktree(c, "one", @new, %{"a.txt" => "one\n"})
    sync(c, wt)
    assert File.read!(sent) =~ @send
    File.rm!(sent)
    File.touch!(Path.join(wt, "a.txt"), @old)
    sync(c, wt)
    refute File.read!(sent) =~ @send
  end

  test "what a sync writes is of a later second than what ran before it", c do
    for n <- 1..2 do
      wt = worktree(c, "wt#{n}", @old, %{"a.txt" => "#{n}\n"})
      begin_second()
      output = output(c)
      sync(c, wt)
      assert seconds(Path.join(c.path, "a.txt")) > seconds(output)
    end
  end

  # Answers as a second of the clock begins, so what follows at once is of that second.
  defp begin_second(from \\ System.os_time(:second)),
    do: if(System.os_time(:second) == from, do: begin_second(from), else: :ok)

  # A stand-in for what a build leaves in the copy.
  defp output(c) do
    output = Path.join(c.path, "_build/out")
    File.mkdir_p!(Path.dirname(output))
    File.write!(output, "built")
    output
  end

  defp seconds(file), do: File.stat!(file, time: :posix).mtime

  defp sync(c, wt, opts \\ []) do
    run = "r#{System.unique_integer([:positive])}"
    opts = opts ++ [timeout: scaled(30_000), lock_wait: scaled(5_000)]
    assert {:ok, :taken} = Copies.take(c.copies, c.copy, run)
    assert {:ok, _} = Copies.sync(c.copies, c.copy, run, wt, opts)
    assert {:ok, :given} = Copies.give_back(c.copies, c.copy, run)
  end

  defp built(c, wt, before \\ [], expr \\ @expr, opts \\ []) do
    sync(c, wt, opts)
    for task <- before ++ ["compile"], do: mix(c, [task])
    c |> mix(["run", "--no-compile", "-e", expr]) |> String.split("\n", trim: true) |> List.last()
  end

  # A project of its own: none of this test run's Mix variables reach it.
  defp mix(c, args) do
    mine = for {name, _} <- System.get_env(), name =~ ~r/^MIX_/, do: {name, nil}
    opts = [cd: c.path, env: mine ++ [{"MIX_ENV", "dev"} | @git_env], stderr_to_stdout: true]
    {out, status} = System.cmd(System.find_executable("mix"), args, opts)
    assert status == 0, out
    out
  end

  defp gone, do: "defmodule B do\nend\n"
  defp module(text), do: "defmodule A do\n  def v, do: \"#{text}\"\nend\n"

  # A, an Elixir module; D, which reads mix.exs as it compiles; and e, an Erlang module.
  defp project(text, more \\ %{}, deps \\ "") do
    Map.merge(
      %{
        ".gitignore" => "_build/\ndeps/\n",
        "mix.exs" => """
        defmodule P.MixProject do
          use Mix.Project
          def project, do: [app: :p, version: "0.1.0", description: "#{text}", deps: [#{deps}]]
        end
        """,
        "lib/a.ex" => module(text),
        "lib/d.ex" => """
        defmodule D do
          @v Mix.Project.config()[:description]
          def v, do: @v
        end
        """,
        "src/e.erl" => "-module(e).\n-export([v/0]).\nv() -> #{text}.\n"
      },
      more
    )
  end

  defp dependency(dir, text) do
    File.mkdir_p!(Path.join(dir, "lib"))

    mix_exs =
      ~s(defmodule Q.MixProject do\n  use Mix.Project\n  def project, do: ) <>
        ~s([app: :q, version: "0.1.0"]\nend\n)

    File.write!(Path.join(dir, "mix.exs"), mix_exs)
    File.write!(Path.join(dir, "lib/q.ex"), "defmodule Q do\n  def v, do: \"#{text}\"\nend\n")
    commit(dir)
  end

  defp worktree(c, name, time, files, links \\ %{}) do
    wt = Path.join(c.dir, name)

    for {file, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(wt, file)))
      File.write!(Path.join(wt, file), text)
      File.touch!(Path.join(wt, file), time)
    end

    for {link, target} <- links do
      File.mkdir_p!(Path.dirname(Path.join(wt, link)))
      File.ln_s!(target, Path.join(wt, link))
    end

    commit(wt)
    wt
  end

  # Commits all of `dir`, a repository made here if it is none, and answers the commit.
  defp commit(dir) do
    git = fn args ->
      {out, 0} = System.cmd(program!(:git), ["-C", dir | args], env: @git_env)
      String.trim(out)
    end

    git.(["init", "-q"])
    git.(["add", "-A"])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "c"])
    git.(["rev-parse", "HEAD"])
  end
end
