defmodule CodingAgentFramework.Runs.RunTreeTest do
  # The rules are those of `RunTree.tla`'s header. The git is real, and all is under the test's own folder.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  # Shorter than the lock is held, which is until the test ends it.
  @subject_wait 50

  alias CodingAgentFramework.Runs.RunTree

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    repo = Path.join(dir, "repo")
    File.mkdir!(repo)
    git(repo, ["init", "-q", "-b", "main"])
    write(repo, %{".gitignore" => "_build/\n*.log\n", "a.txt" => "one\n", "b.txt" => "two\n"})
    git(repo, ["add", "-A"])
    git(repo, ["commit", "-qm", "first"])
    tree = Path.join(dir, "agent")
    git(repo, ["worktree", "add", "-q", "-b", "app/fix", tree])
    at = %{dir: Path.join(dir, "run-trees"), programs: programs()}
    %{dir: dir, repo: repo, tree: tree, at: at, opts: [timeout: scaled(30_000)]}
  end

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    who = ["-c", "user.name=t", "-c", "user.email=t@t"]

    {out, 0} =
      System.cmd(program!(:git), ["-C", dir | who ++ args], env: env, stderr_to_stdout: true)

    String.trim_trailing(out)
  end

  defp write(dir, files) do
    for {name, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, name)))
      File.write!(Path.join(dir, name), text)
    end
  end

  defp objects(c), do: git(c.repo, ["count-objects", "-v"])

  test "a snapshot has what is not committed, and leaves the agent's repository as it was", c do
    write(c.tree, %{"c.txt" => "staged\n"})
    git(c.tree, ["add", "c.txt"])
    write(c.tree, %{"a.txt" => "changed\n", "new/d.txt" => "new\n", ".env" => "stray\n"})
    write(c.tree, %{"_build/x" => "built\n", "e.log" => "log\n", ".caf-fetch-12/f" => "half\n"})
    File.rm!(Path.join(c.tree, "b.txt"))

    seen = fn ->
      {git(c.tree, ["--no-optional-locks", "status", "--porcelain", "-uall"]), objects(c)}
    end

    before = {seen.(), git(c.repo, ["for-each-ref"])}

    assert {:ok, commit} = RunTree.snap(c.at, "toolu_1", c.tree, c.opts)

    assert {seen.(), git(c.repo, ["for-each-ref"])} == before
    bare = RunTree.repo(c.at, "toolu_1")
    assert git(bare, ["rev-parse", commit <> "^"]) == git(c.tree, ["rev-parse", "HEAD"])
    names = String.split(git(bare, ["ls-tree", "-r", "--name-only", commit]), "\n")
    assert names == ~w(.env .gitignore a.txt c.txt new/d.txt)

    # The set that `Copies` lists, but for a fetch's folder, which it leaves out by its name.
    listed = git(c.tree, ["ls-files", "--cached", "--others", "--exclude-standard"])
    gone = git(c.tree, ["ls-files", "--deleted"])
    listed = String.split(listed, "\n") -- [".caf-fetch-12/f" | String.split(gone, "\n")]
    assert Enum.sort(listed) == names
    assert git(bare, ["show", commit <> ":a.txt"]) == "changed"
    assert Bitwise.band(File.stat!(c.at.dir).mode, 0o777) == 0o700
  end

  test "another repository fetches the commit by its id, also one it never had", c do
    other = Path.join(c.dir, "other")
    git(c.dir, ["clone", "-q", c.repo, other])
    write(c.tree, %{"own.txt" => "own\n"})
    git(c.tree, ["add", "-A"])
    git(c.tree, ["commit", "-qm", "own"])
    write(c.tree, %{"a.txt" => "changed\n"})
    {:ok, commit} = RunTree.snap(c.at, "toolu_1", c.tree, c.opts)
    git(other, ["fetch", "-q", "--no-tags", "file://" <> RunTree.repo(c.at, "toolu_1"), commit])
    assert git(other, ["show", commit <> ":a.txt"]) == "changed"
    assert git(other, ["show", commit <> "^:own.txt"]) == "own"
  end

  test "a whole snapshot is never made again (SnapAgain)", c do
    {:ok, commit} = RunTree.snap(c.at, "toolu_1", c.tree, c.opts)
    write(c.tree, %{"a.txt" => "later\n"})
    assert RunTree.snap(c.at, "toolu_1", c.tree, c.opts) == {:ok, commit}
    assert {:ok, other} = RunTree.snap(c.at, "toolu_2", c.tree, c.opts)
    assert other != commit
  end

  test "a part of a snapshot is made again", c do
    {:ok, _} = RunTree.snap(c.at, "toolu_1", c.tree, c.opts)
    bare = RunTree.repo(c.at, "toolu_1")
    # Cut before its last write.
    git(bare, ["update-ref", "-d", "refs/caf/run"])
    write(c.tree, %{"a.txt" => "later\n"})
    assert {:ok, commit} = RunTree.snap(c.at, "toolu_1", c.tree, c.opts)
    assert git(bare, ["show", commit <> ":a.txt"]) == "later"
  end

  test "a failed step says which, and leaves no whole snapshot", c do
    File.rm!(Path.join(c.tree, ".git"))
    assert {:refused, {:git, "index", text}} = RunTree.snap(c.at, "toolu_1", c.tree, c.opts)
    assert text =~ "not a git repository"
    refute File.exists?(RunTree.repo(c.at, "toolu_1"))
    assert RunTree.snap(c.at, "../x", c.tree, c.opts) == {:refused, {:bad, :run}}
  end

  test "a snapshot is there until its folder or its commit is gone, and no answer is none", c do
    {:ok, commit} = RunTree.snap(c.at, "toolu_1", c.tree, c.opts)
    assert RunTree.there?(c.at, "toolu_1", commit, c.opts) == {:ok, true}
    other = String.duplicate("1", 40)
    assert RunTree.there?(c.at, "toolu_1", other, c.opts) == {:ok, false}
    assert RunTree.there?(c.at, "toolu_2", commit, c.opts) == {:ok, false}
    # As ssh ends when the way there is cut.
    cut = Path.join(c.dir, "cut")
    write(c.dir, %{"cut" => "#!#{program!(:sh)}\nexit 255\n"})
    File.chmod!(cut, 0o755)
    at = put_in(c.at.programs.paths[:git], cut).at
    assert {:unknown, {:ok, %{status: 255}}} = RunTree.there?(at, "toolu_1", commit, c.opts)
  end

  test "a removal waits for the lock, and leaves nothing (RemoveUnderWriter)", c do
    {:ok, _} = RunTree.snap(c.at, "toolu_1", c.tree, c.opts)
    folder = Path.join(c.at.dir, "toolu_1")
    # Another step of the run, which ends once its input does.
    args = [Path.join(folder, "lock"), program!(:sh), "-c", "echo held; read x"]
    port = Port.open({:spawn_executable, program!(:flock)}, [:binary, args: args])
    assert_receive {^port, {:data, "held\n"}}, scaled(5_000)

    assert RunTree.remove(c.at, "toolu_1", c.opts ++ [lock_wait: @subject_wait]) ==
             {:refused, :busy}

    assert File.exists?(RunTree.repo(c.at, "toolu_1"))
    Port.close(port)
    assert RunTree.remove(c.at, "toolu_1", c.opts) == :ok
    refute File.exists?(folder)
    assert RunTree.remove(c.at, "toolu_1", c.opts) == :ok
  end

  test "the sweep removes the folders of runs that no row names, and nothing else (SweepAll)",
       c do
    assert RunTree.sweep(c.at, [], c.opts) == {:ok, %{removed: [], left: []}}
    for run <- ~w(toolu_1 toolu_2), do: {:ok, _} = RunTree.snap(c.at, run, c.tree, c.opts)
    beside = Path.join(c.dir, "beside")
    write(beside, %{"kept" => "kept\n"})
    File.ln_s!(beside, Path.join(c.at.dir, "toolu_3"))
    write(c.at.dir, %{"a.name/kept" => "kept\n", "toolu_4" => "a file\n"})

    assert RunTree.sweep(c.at, ["toolu_1"], c.opts) == {:ok, %{removed: ["toolu_2"], left: []}}
    assert Enum.sort(File.ls!(c.at.dir)) == ~w(a.name toolu_1 toolu_3 toolu_4)
    assert RunTree.remove(c.at, "toolu_3", c.opts) == {:refused, {:bad, :folder}}
    assert File.ls!(beside) == ["kept"]
  end
end
