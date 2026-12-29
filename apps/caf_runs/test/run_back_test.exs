defmodule CodingAgentFramework.Runs.RunBackTest do
  # The rules are those of `RunBack.tla`'s header. git, rsync and the test sshd are real.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Programs, TestSshd}
  alias CodingAgentFramework.Runs.{RunBack, RunTree}

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    tree = Path.join(dir, "agent's tree")
    File.mkdir!(tree)
    git(tree, ["init", "-q", "-b", "main"])
    write(tree, %{".gitignore" => "_build/\n", "a.txt" => "one\n", "b.txt" => "two\n"})
    git(tree, ["add", "-A"])
    git(tree, ["commit", "-qm", "first"])
    here = Path.join(dir, "here")
    File.mkdir!(here)
    trees = Path.join(dir, "run-trees")
    at = %{dir: trees, programs: programs(), here: programs(), out: Path.join(dir, "out")}
    %{dir: dir, tree: tree, here: here, at: at}
  end

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    who = ["-c", "user.name=t", "-c", "user.email=t@t"]

    {out, 0} =
      System.cmd(program!(:git), ["-C", dir | who ++ args], env: env, stderr_to_stdout: true)

    out
  end

  defp write(dir, files) do
    for {name, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, name)))
      File.write!(Path.join(dir, name), text)
    end
  end

  defp opts, do: [timeout: scaled(30_000)]
  defp snap(c, paths), do: {:ok, _} = RunTree.snap(c.at, "r1", c.tree, [fetch: paths] ++ opts())
  defp bring(c, paths), do: RunBack.bring(c.at, "r1", {c.here, paths}, opts())
  defp read(c, path), do: File.read(Path.join(c.tree, path))
  defp temp(c), do: c.tree |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".caf-fetch-"))

  for reach <- [:local, :ssh] do
    test "files, a mode and a link come to the worktree of a host: #{reach}", c do
      c =
        if unquote(reach) == :ssh do
          sshd = TestSshd.start(Path.join(c.dir, "sshd"), name: "mac")
          {:ok, there} = Programs.new(sshd.host, programs().paths)
          put_in(c.at.programs, there)
        else
          c
        end

      paths = ["a.txt", "_build/out/x y.json", "tool", "link", "nowhere", "none.txt"]
      snap(c, paths)
      write(c.here, %{"a.txt" => "run\n", "_build/out/x y.json" => "{}\n", "tool" => "#!\n"})
      File.chmod!(Path.join(c.here, "tool"), 0o755)
      File.ln_s!("a.txt", Path.join(c.here, "link"))
      File.ln_s!("no/such", Path.join(c.here, "nowhere"))
      write(c.here, %{"not-named.txt" => "no\n"})

      assert bring(c, paths) == :done
      assert read(c, "a.txt") == {:ok, "run\n"}
      assert read(c, "_build/out/x y.json") == {:ok, "{}\n"}
      assert Bitwise.band(File.stat!(Path.join(c.tree, "tool")).mode, 0o777) == 0o755
      assert File.read_link(Path.join(c.tree, "link")) == {:ok, "a.txt"}
      assert File.read_link(Path.join(c.tree, "nowhere")) == {:ok, "no/such"}
      assert read(c, "none.txt") == {:error, :enoent}
      assert read(c, "not-named.txt") == {:error, :enoent}
      assert temp(c) == []

      # Its answer was not heard, and it is made again.
      assert bring(c, paths) == :done
      assert File.ls!(c.at.out) == []
    end
  end

  test "a path that the agent changed is a conflict and stays, and the others come", c do
    paths = ["a.txt", "b.txt", "gone.txt", "l", "folder"]
    write(c.tree, %{"gone.txt" => "old\n"})
    snap(c, paths)
    write(c.here, Map.new(paths, &{&1, "run\n"}))
    write(c.tree, %{"a.txt" => "mine\n", "folder/x" => "mine\n"})
    File.rm!(Path.join(c.tree, "gone.txt"))
    File.ln_s!("nowhere", Path.join(c.tree, "l"))

    assert bring(c, paths) == :conflict
    assert read(c, "a.txt") == {:ok, "mine\n"}
    assert read(c, "b.txt") == {:ok, "run\n"}
    assert read(c, "gone.txt") == {:error, :enoent}
    assert File.read_link(Path.join(c.tree, "l")) == {:ok, "nowhere"}
    assert read(c, "folder/x") == {:ok, "mine\n"}
    assert temp(c) == []
  end

  test "nothing goes through a linked folder that leads out, and one that stays in is used", c do
    outside = Path.join(c.dir, "outside")
    File.mkdir!(outside)
    write(c.tree, %{"lib/x" => "x\n"})
    File.ln_s!("lib", Path.join(c.tree, "in"))
    snap(c, ["in/new", "way/deep/x"])
    write(c.here, %{"in/new" => "run\n", "way/deep/x" => "run\n"})
    File.ln_s!(outside, Path.join(c.tree, "way"))

    assert bring(c, ["way/deep/x"]) == {:refused, {:unfit, "link"}}
    assert File.ls!(outside) == []
    assert bring(c, ["in/new"]) == :done
    assert read(c, "lib/new") == {:ok, "run\n"}
  end

  test "a folder that is a link in the snapshot and in the run's folder is written through", c do
    for dir <- [c.tree, c.here] do
      write(dir, %{"lib/x" => "x\n"})
      File.ln_s!("lib", Path.join(dir, "in"))
    end

    snap(c, ["in/new"])
    write(c.here, %{"lib/new" => "run\n"})
    assert bring(c, ["in/new"]) == :done
    assert read(c, "lib/new") == {:ok, "run\n"}
    assert File.read_link(Path.join(c.tree, "in")) == {:ok, "lib"}
  end

  test "a link that was there before is replaced, also one that names a folder", c do
    write(c.tree, %{"lib/x" => "x\n"})

    for {name, to} <- [{"l1", "a.txt"}, {"l2", "lib"}],
        do: File.ln_s!(to, Path.join(c.tree, name))

    snap(c, ["l1", "l2"])
    write(c.here, %{"l1" => "run\n", "l2" => "run\n"})
    assert bring(c, ["l1", "l2"]) == :done
    for name <- ["l1", "l2"], do: assert(File.lstat!(Path.join(c.tree, name)).type == :regular)
    assert read(c, "a.txt") == {:ok, "one\n"}
    assert File.ls!(Path.join(c.tree, "lib")) == ["x"]
  end

  test "a run's folder that is not there is refused, and never a fetch that is done", c do
    snap(c, ["a.txt"])
    away = Path.join(c.dir, "away")
    assert bring(%{c | here: away}, ["a.txt"]) == {:refused, {:no_folder, away}}
  end

  test "a path in a repository of its own is refused, as git can't say its file system", c do
    git(c.tree, ["init", "-q", "inner"])
    snap(c, ["inner/x"])
    write(c.here, %{"inner/x" => "run\n"})
    assert bring(c, ["inner/x"]) == {:refused, {:unfit, "mount"}}
    assert read(c, "inner/x") == {:error, :enoent}
  end

  test "a folder is refused", c do
    snap(c, ["out"])
    write(c.here, %{"out/x" => "run\n"})
    assert bring(c, ["out"]) == {:refused, {:unfit, "folder"}}
    assert read(c, "out") == {:error, :enoent}
  end

  test "what a cut rsync left is in no snapshot and no status, and goes with the run", c do
    snap(c, ["a.txt"])
    write(c.here, %{"a.txt" => "run\n"})

    # The host's rsync brings its files, and ends as one that was cut.
    cut = Path.join(c.dir, "rsync")
    File.write!(cut, ~s(#!#{program!(:sh)}\n"#{program!(:rsync)}" "$@"\nexit 12\n))
    File.chmod!(cut, 0o755)
    broken = put_in(c.at.programs.paths[:rsync], cut)
    assert {:unknown, {:rsync, _}} = bring(broken, ["a.txt"])
    assert [temp] = temp(c)
    assert read(c, "a.txt") == {:ok, "one\n"}
    assert git(c.tree, ["status", "--porcelain"]) == ""

    {:ok, commit} = RunTree.snap(c.at, "r2", c.tree, opts())
    names = git(RunTree.repo(c.at, "r2"), ["ls-tree", "-r", "--name-only", commit])
    refute names =~ temp

    # The same call goes on.
    assert bring(c, ["a.txt"]) == :done
    assert temp(c) == []

    assert {:unknown, _} = bring(broken, ["a.txt"])
    assert [_] = temp(c)
    :ok = RunTree.remove(c.at, "r1", opts())
    assert temp(c) == []
    assert bring(c, ["a.txt"]) == {:refused, :gone}
    assert temp(c) == []
  end
end
