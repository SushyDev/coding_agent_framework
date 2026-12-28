defmodule CodingAgentFramework.Runs.RunFolderTest do
  # The rules are those of `RunFolder.tla`'s header. The git is real. The agent's host is a second repository.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  # Shorter than the lock is held, which is until the test ends it.
  @subject_wait 50

  alias CodingAgentFramework.Runs.{RunFolder, RunTree}

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    [repo, there, tree] = for name <- ~w(repo there agent), do: Path.join(dir, name)
    File.mkdir!(repo)
    git(repo, ["init", "-q", "-b", "main"])
    write(repo, %{".gitignore" => "_build/\n", "a.txt" => "one\n", "b.txt" => "two\n"})
    git(repo, ["add", "-A"])
    git(repo, ["commit", "-qm", "first"])
    git(dir, ["clone", "-q", "--bare", "--no-hardlinks", repo, there])
    git(there, ["worktree", "add", "-q", "-b", "app/fix", tree])
    trees = %{dir: Path.join(dir, "run-trees"), programs: programs()}
    at = %{dir: Path.join(dir, "run-folders"), repo: repo, programs: programs()}
    %{dir: dir, repo: repo, tree: tree, trees: trees, at: at, opts: [timeout: scaled(30_000)]}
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

  # A run of the agent with its worktree as it is now, and where its commit is.
  defp run(c, id, folder \\ 1) do
    {:ok, commit} = RunTree.snap(c.trees, id, c.tree, c.opts)
    run = %{agent: "app-fix", folder: folder, key: "mac " <> id, commit: commit}

    {run,
     %{url: RunTree.repo(c.trees, id), upload_pack: "#{program!(:git)} upload-pack", env: []}}
  end

  defp fill(c, {run, from}, opts \\ []), do: RunFolder.fill(c.at, run, from, c.opts ++ opts)
  defp folder(c, number \\ 1), do: Path.join([c.at.dir, "app-fix", "#{number}"])
  defp status(tree), do: git(tree, ["status", "--porcelain", "-uall"])

  test "the folder has the agent's tree and HEAD, and the project's repository stays as it was",
       c do
    # A commit that the instance does not have, a staged file, and what is not committed.
    write(c.tree, %{"far.txt" => "far\n"})
    git(c.tree, ["add", "-A"])
    git(c.tree, ["commit", "-qm", "far"])
    write(c.tree, %{"a.txt" => "changed\n", "new/d.txt" => "new\n", "_build/x" => "built\n"})
    git(c.tree, ["add", "a.txt"])
    File.rm!(Path.join(c.tree, "b.txt"))
    seen = fn -> {git(c.repo, ["count-objects", "-v"]), git(c.repo, ["for-each-ref"])} end
    before = seen.()

    assert {:ok, tree} = fill(c, run(c, "toolu_1"))
    assert tree == Path.join(folder(c), "tree")
    assert git(tree, ["rev-parse", "HEAD"]) == git(c.tree, ["rev-parse", "HEAD"])
    # `git/2` trims the end alone, so the first line keeps its space.
    assert status(tree) == " M a.txt\n D b.txt\n?? new/d.txt"
    assert File.read!(Path.join(tree, "a.txt")) == "changed\n"
    refute File.exists?(Path.join(tree, "_build"))
    assert seen.() == before
    assert %{mode: mode} = File.stat!(c.at.dir)
    assert Bitwise.band(mode, 0o777) == 0o700
  end

  test "the next run of the folder finds nothing of the one before", c do
    write(c.tree, %{"new.txt" => "new\n", "a.txt" => "first\n"})
    {:ok, tree} = fill(c, run(c, "toolu_1"))
    write(tree, %{"_build/x" => "fetched\n", "b.txt" => "written here\n"})
    File.rm!(Path.join(c.tree, "new.txt"))
    write(c.tree, %{"a.txt" => "second\n"})

    assert {:ok, ^tree} = fill(c, run(c, "toolu_2"))
    assert status(tree) == " M a.txt"
    assert File.read!(Path.join(tree, "a.txt")) == "second\n"
    assert Enum.sort(File.ls!(tree)) == ~w(.git .gitignore a.txt b.txt)
  end

  test "a whole folder is left as it is for its own run, and one that was cut is made afresh (PartIsWhole)",
       c do
    first = run(c, "toolu_1")
    {:ok, tree} = fill(c, first)
    write(tree, %{"kept.txt" => "kept\n"})
    assert {:ok, ^tree} = fill(c, first)
    assert status(tree) == "?? kept.txt"

    # What a step leaves that was cut: no mark, and a lock of git's.
    File.rm!(Path.join(folder(c), "mark"))
    File.write!(Path.join(tree, ".git/index.lock"), "")
    assert {:ok, ^tree} = fill(c, first)
    assert status(tree) == ""
  end

  test "a run whose commit can't be fetched is refused, and the same call goes on later", c do
    {run, from} = run(c, "toolu_1")
    gone = %{from | url: Path.join(c.dir, "nowhere")}
    assert {:refused, {:git, "fetch", _}} = fill(c, {run, gone})
    refute File.exists?(Path.join(folder(c), "mark"))
    assert {:ok, _} = fill(c, {run, from})

    for {key, bad} <- [agent: "../x", folder: 0, commit: "HEAD", key: "a\nb"],
        do: assert(fill(c, {Map.put(run, key, bad), from}) == {:refused, {:bad, key}})
  end

  test "a folder that a run took after the look stays (LateRemoval, SameMark)", c do
    first = run(c, "toolu_1")
    {:ok, tree} = fill(c, first)

    # Each comes after the rows were read as free: another run, and the same one, told again.
    for next <- [run(c, "toolu_2"), run(c, "toolu_2")] do
      free? = fn "app-fix", 1 -> match?({:ok, _}, fill(c, next)) end
      assert RunFolder.sweep(c.at, free?, c.opts) == {:ok, %{removed: [], left: []}}
      assert File.exists?(Path.join(tree, "a.txt"))
    end

    all = fn _, _ -> true end
    assert RunFolder.sweep(c.at, all, c.opts) == {:ok, %{removed: [{"app-fix", 1}], left: []}}
    assert File.ls!(c.at.dir) == []
  end

  test "a removal waits for the lock, and a part goes too (NoLock)", c do
    {:ok, _} = fill(c, run(c, "toolu_1"))
    File.rm!(Path.join(folder(c), "mark"))
    # Another step in the folder, which ends once its input does.
    args = [Path.join(folder(c), "lock"), program!(:sh), "-c", "echo held; read x"]
    port = Port.open({:spawn_executable, program!(:flock)}, [:binary, args: args])
    assert_receive {^port, {:data, "held\n"}}, scaled(5_000)
    all = fn _, _ -> true end
    short = c.opts ++ [lock_wait: @subject_wait]

    assert RunFolder.sweep(c.at, all, short) ==
             {:ok, %{removed: [], left: [{{"app-fix", 1}, {:refused, :busy}}]}}

    assert fill(c, run(c, "toolu_2"), lock_wait: @subject_wait) == {:refused, :busy}
    Port.close(port)
    assert {:ok, %{removed: [{"app-fix", 1}]}} = RunFolder.sweep(c.at, all, c.opts)
  end

  test "the look takes the folders of runs alone, and only those that are free (RemoveOpen)", c do
    assert RunFolder.sweep(c.at, fn _, _ -> true end, c.opts) == {:ok, %{removed: [], left: []}}
    for n <- [1, 2], do: {:ok, _} = fill(c, run(c, "toolu_#{n}", n))
    beside = Path.join(c.dir, "beside")
    write(beside, %{"1/kept" => "kept\n"})
    File.ln_s!(beside, Path.join(c.at.dir, "linked"))
    File.ln_s!(beside, Path.join(c.at.dir, "app-fix/3"))
    write(c.at.dir, %{"app-fix/x/kept" => "kept\n", "a file" => "kept\n"})

    free? = fn "app-fix", number -> number == 1 end

    assert RunFolder.sweep(c.at, free?, c.opts) ==
             {:ok, %{removed: [{"app-fix", 1}], left: []}}

    assert Enum.sort(File.ls!(Path.dirname(folder(c)))) == ~w(2 3 x)
    assert Enum.sort(File.ls!(c.at.dir)) == ["a file", "app-fix", "linked"]
    # An answer that is not `true` removes nothing.
    assert {:ok, %{removed: []}} = RunFolder.sweep(c.at, fn _, _ -> :busy end, c.opts)
    assert File.read!(Path.join(beside, "1/kept")) == "kept\n"
  end
end
