defmodule CodingAgentFramework.Copies.GitEnvTest do
  # F-339: the VM's environment names another repository for git (`GIT_DIR` and
  # `GIT_INDEX_FILE`, as inside a git hook), and a sync still acts on its own worktree and copy.
  # It sets the VM's environment, which every test of this VM would see, so it runs alone.
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Programs}

  # The test's own git never reads the variables the test sets, nor the person's config.
  @clean [
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_DIR", nil},
    {"GIT_INDEX_FILE", nil}
  ]

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    other = Path.join(dir, "other")
    for repo <- [wt, other], do: repository(repo, Path.basename(repo))

    # The ssh stand-in runs the host side here, with this VM's environment, as an sshd that
    # passes `GIT_DIR` on would.
    ssh = Path.join(dir, "ssh")

    File.write!(ssh <> ".new", """
    #!#{program!(:sh)}
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh <> ".new", 0o755)
    File.rename!(ssh <> ".new", ssh)
    {:ok, remote} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), programs().paths)
    copies = start_supervised!({Copies, dir: Path.join(dir, "local"), programs: programs()})
    copy = fn programs -> %{programs: programs, dir: Path.join(dir, programs.host.name)} end

    for name <- ["GIT_DIR", "GIT_INDEX_FILE"] do
      before = System.get_env(name)

      on_exit(fn ->
        if before, do: System.put_env(name, before), else: System.delete_env(name)
      end)
    end

    System.put_env("GIT_DIR", Path.join(other, ".git"))
    System.put_env("GIT_INDEX_FILE", Path.join([other, ".git", "index"]))

    %{
      wt: wt,
      other: other,
      copies: copies,
      local: Map.merge(copy.(programs()), %{project: "p", name: "w", tree: "p"}),
      remote: Map.merge(copy.(remote), %{project: "p", name: "w", tree: "p"})
    }
  end

  for reach <- [:local, :remote] do
    test "a #{reach} copy's sync pushes and resets its own repository, not the VM's GIT_DIR", c do
      copy = c[unquote(reach)]
      before = state(c.other)

      assert {:ok, :taken} = Copies.take(c.copies, copy, "r1")
      assert {:ok, %{files: 1}} = sync(c, copy, "r1")
      assert {:ok, :given} = Copies.give_back(c.copies, copy, "r1")

      {:ok, {path, _}} = Copies.tree(copy)
      assert git(path, ["rev-parse", "HEAD"]) == git(c.wt, ["rev-parse", "HEAD"])
      assert git(path, ["status", "--porcelain"]) == ""
      assert File.read!(Path.join(path, "wt.txt")) == "wt\n"
      refute File.exists?(Path.join(path, "other.txt"))
      assert state(c.other) == before
    end
  end

  defp sync(c, copy, run),
    do: Copies.sync(c.copies, copy, run, c.wt, timeout: scaled(10_000), lock_wait: scaled(5_000))

  defp repository(repo, name) do
    File.mkdir_p!(repo)
    git(repo, ["init", "-q"])
    File.write!(Path.join(repo, name <> ".txt"), name <> "\n")
    git(repo, ["add", "."])
    git(repo, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", name])
  end

  # What a sync acting on the other repository would change: its refs, HEAD, index and status.
  defp state(repo) do
    {git(repo, ["show-ref", "--head"]), File.read!(Path.join([repo, ".git", "index"])),
     git(repo, ["status", "--porcelain"]), File.ls!(Path.join([repo, ".git", "refs", "heads"]))}
  end

  defp git(dir, args) do
    {out, 0} = System.cmd(program!(:git), ["-C", dir | args], env: @clean)
    out
  end
end
