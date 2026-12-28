defmodule CodingAgentFramework.WorktreeFileTest do
  # Reads of real files. caf_shell is below caf_test, so each test makes its own directory.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{PhysicalPath, WorktreeFile}

  setup do
    {:ok, tmp} = PhysicalPath.resolve(System.tmp_dir!())
    dir = Path.join(tmp, "caf-tree-#{System.pid()}-#{System.unique_integer([:positive])}")
    tree = Path.join(dir, "tree")
    File.mkdir_p!(Path.join(tree, "lib"))
    File.write!(Path.join(tree, "lib/a.txt"), "hello")
    File.write!(Path.join(dir, "secret.txt"), "secret")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, tree: tree}
  end

  test "a file is read in parts, with its size and the time of its change", %{tree: tree} do
    file = Path.join(tree, "lib/a.txt")
    File.touch!(file, 1_700_000_000)
    assert WorktreeFile.read(tree, "lib/a.txt") == part("hello", 5)
    assert WorktreeFile.read(tree, file, offset: 3) == part("lo", 5)
    assert WorktreeFile.read(tree, "lib/a.txt", offset: 1, limit: 2) == part("el", 5)
    assert WorktreeFile.read(tree, "lib/a.txt", offset: 5) == part("", 5)

    # One read answers no more than its bound, and the size says that there is more.
    long = WorktreeFile.longest()
    File.write!(file, String.duplicate("a", long + 1))
    assert {:ok, %{bytes: bytes, size: size}} = WorktreeFile.read(tree, "lib/a.txt")
    assert {byte_size(bytes), size} == {long, long + 1}
  end

  defp part(bytes, size), do: {:ok, %{bytes: bytes, size: size, at: 1_700_000_000_000}}

  test "a path that leads outside is refused, and nothing says where it led", ctx do
    %{dir: dir, tree: tree} = ctx
    File.ln_s!("../../secret.txt", Path.join(tree, "lib/link"))
    File.ln_s!("..", Path.join(tree, "up"))
    # Its name begins as the worktree's does.
    File.mkdir_p!(tree <> "-2")
    File.write!(tree <> "-2/a.txt", "other")

    outside = ["../secret.txt", Path.join(dir, "secret.txt"), "lib/link", "up/secret.txt"]
    # `up/..` is the folder above the one that `up` names.
    outside =
      outside ++ ["../tree-2/a.txt", "../no-such-file", "/etc/passwd", "up/../tree/lib/a.txt"]

    for path <- outside,
        do: assert({path, WorktreeFile.read(tree, path)} == {path, {:refused, :outside_worktree}})

    # A link that stays inside is followed, and so is one on the way to the worktree.
    File.ln_s!("a.txt", Path.join(tree, "lib/same"))
    File.ln_s!("tree", Path.join(dir, "named"))
    assert {:ok, %{bytes: "hello"}} = WorktreeFile.read(tree, "lib/same")

    assert {:ok, %{bytes: "hello"}} =
             WorktreeFile.read(Path.join(dir, "named"), "up/tree/lib/a.txt")
  end

  test "a worktree's .git is read, and the folder that it names is not", %{dir: dir, tree: tree} do
    git = Path.join(dir, "repo/.git/worktrees/tree")
    File.mkdir_p!(git)
    File.write!(Path.join(git, "HEAD"), "ref: refs/heads/a\n")
    File.write!(Path.join(tree, ".git"), "gitdir: #{git}\n")

    assert {:ok, %{bytes: "gitdir: " <> named}} = WorktreeFile.read(tree, ".git")
    followed = Path.join(String.trim(named), "HEAD")
    assert File.regular?(followed)
    assert WorktreeFile.read(tree, followed) == {:refused, :outside_worktree}
  end

  test "only a regular file is opened, and each other end has its own word", ctx do
    %{dir: dir, tree: tree} = ctx
    # The open of a pipe would wait for a writer that never comes.
    {_, 0} = System.cmd("mkfifo", [Path.join(tree, "pipe")])
    File.ln_s!("loop", Path.join(tree, "loop"))

    for {path, why} <- [
          {"pipe", :not_a_file},
          {"lib", :not_a_file},
          {".", :not_a_file},
          {"none", :no_file},
          {"lib/a.txt/b", :no_file},
          {"loop", :no_file},
          {"", {:bad, :path}},
          {"a\0b", {:bad, :path}}
        ],
        do: assert({path, WorktreeFile.read(tree, path)} == {path, {:refused, why}})

    for {opts, key} <- [{[offset: -1], :offset}, {[limit: 0], :limit}, {[limit: 131_073], :limit}],
        do: assert(WorktreeFile.read(tree, "lib/a.txt", opts) == {:refused, {:bad, key}})

    # With the worktree gone, no path of it is one that leads outside.
    File.rm_rf!(tree)

    for path <- ["lib/a.txt", "../secret.txt", Path.join(dir, "secret.txt")],
        do: assert(WorktreeFile.read(tree, path) == {:refused, :no_worktree})
  end
end
