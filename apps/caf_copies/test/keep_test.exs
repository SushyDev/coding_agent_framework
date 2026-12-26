defmodule CodingAgentFramework.Copies.KeepTest do
  # What a copy loses when it changes worktrees (F-923, CopyPick.tla). The host's ssh is a
  # stand-in that runs the command here.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Programs}
  alias CodingAgentFramework.Copies.Keep

  doctest Keep

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
  @keep %{
    own: ["_build", ".x", ".x/state/hex", "node_modules"],
    drop: [".x/state"],
    beside: %{"lib_beta" => ["deps"]}
  }
  @stays ~w(_build/a apps/one/_build/b .x/profile .x/state/hex/h web/node_modules/m/index.js)
  @goes ~w(cover/c tmp/t apps/one/tmp/t states/s new.txt .x/state/pg/data .x/state/log)

  setup do
    dir = test_dir()
    ssh = Path.join(dir, "ssh")

    File.write!(ssh <> ".new", """
    #!#{program!(:bash)}
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    # A command that names the text in `cut-at` never reaches the host.
    if [ -e "#{dir}/cut-at" ]; then
      case "$*" in *"$(#{program!(:cat)} "#{dir}/cut-at")"*) exit 255 ;; esac
    fi
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh <> ".new", 0o755)
    File.rename!(ssh <> ".new", ssh)
    {:ok, remote} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), programs().paths)
    opts = [dir: Path.join(dir, "local"), programs: programs(), checkouts: %{"p" => "/src/p"}]
    copies = start_supervised!({Copies, opts ++ [keeps: %{"p" => @keep}]})

    copy = %{
      programs: remote,
      dir: Path.join(dir, "box"),
      project: "p",
      name: "+copy-1",
      tree: "p"
    }

    c = %{dir: dir, copies: copies, copy: copy}
    Map.merge(c, %{one: worktree(c, "one"), two: worktree(c, "two")})
  end

  test "another worktree finds the declared paths and nothing else, at any depth", c do
    sync(c, c.copy, c.one)
    fill(c.copy, @stays ++ @goes)

    # The same worktree finds all of it again.
    sync(c, c.copy, c.one)
    assert left(c.copy, @stays ++ @goes) == @stays ++ @goes

    sync(c, c.copy, c.two)
    assert left(c.copy, @stays ++ @goes) == @stays
    assert File.read!(Path.join(path(c.copy), "a.txt")) == "two\n"
  end

  test "a tree beside the project's own has a list of its own", c do
    beta = %{c.copy | tree: "lib_beta"}
    sync(c, beta, c.one)
    fill(beta, ["deps/d", "_build/b"])
    sync(c, beta, c.two)
    assert left(beta, ["deps/d", "_build/b"]) == ["deps/d"]
  end

  test "a setup step's marker goes, as what the step made may be gone", c do
    sync(c, c.copy, c.one)
    marker = Path.join([Path.dirname(path(c.copy)), ".caf-setup", "p", "0"])
    File.mkdir_p!(Path.dirname(marker))
    File.write!(marker, "done\n")
    sync(c, c.copy, c.one)
    assert File.exists?(marker)
    sync(c, c.copy, c.two)
    refute File.exists?(marker)
  end

  test "a cut sync leaves no worktree's name, so the next one cleans, the first one too", c do
    sync(c, c.copy, c.one)
    cut(c, c.two)
    fill(c.copy, ["tmp/t", "_build/a"])
    sync_after_cut(c, c.one)
    assert left(c.copy, ["tmp/t", "_build/a"]) == ["_build/a"]

    # A cut sync of the copy's own worktree leaves no name either.
    cut(c, c.one)
    fill(c.copy, ["tmp/t"])
    sync_after_cut(c, c.one)
    assert left(c.copy, ["tmp/t", "_build/a"]) == ["_build/a"]
  end

  test "after a job that did not end by itself nothing stays, once", c do
    assert {:refused, :never_synced} = Copies.mark_cut(c.copies, c.copy)
    sync(c, c.copy, c.one)
    fill(c.copy, @stays)
    assert {:ok, :marked} = Copies.mark_cut(c.copies, c.copy)

    # A sync that is cut before it is whole leaves the mark for the next.
    cut(c, c.one)
    fill(c.copy, @stays)
    sync_after_cut(c, c.one)
    assert left(c.copy, @stays) == []

    fill(c.copy, @stays)
    sync(c, c.copy, c.one)
    assert left(c.copy, @stays) == @stays
  end

  # A service of an older release uses the copy its worktree names, while this release starts.
  test "a copy with no number is never cleaned, whoever syncs into it", c do
    for name <- ["fix-1", "+checkout", "+checkout+web", "fix-1+web", "follow-app-1", "caf.node"] do
      copy = %{c.copy | name: name}
      sync(c, copy, c.one)
      fill(copy, @goes)
      sync(c, copy, c.two)
      assert left(copy, @goes) == @goes

      assert {:ok, :taken} = Copies.take(c.copies, copy, "r")
      opts = opts() ++ [clean_on_link: true]
      answer = Copies.sync(c.copies, copy, "r", c.one, opts)
      assert answer == {:refused, {:clean, {:not_numbered, name}}}
      assert {:ok, :given} = Copies.give_back(c.copies, copy, "r")
      assert Copies.mark_cut(c.copies, copy) == {:refused, {:not_numbered, name}}
      assert left(copy, @goes) == @goes
    end
  end

  defp opts, do: [timeout: scaled(30_000), lock_wait: scaled(5_000)]

  defp sync(c, copy, wt) do
    run = "r#{System.unique_integer([:positive])}"
    assert {:ok, :taken} = Copies.take(c.copies, copy, run)
    assert {:ok, _} = Copies.sync(c.copies, copy, run, wt, opts())
    assert {:ok, :given} = Copies.give_back(c.copies, copy, run)
  end

  # A sync whose comparison never reaches the host.
  defp cut(c, wt) do
    File.write!(Path.join(c.dir, "cut-at"), "--server")
    assert {:ok, :taken} = Copies.take(c.copies, c.copy, "cut")
    opts = [timeout: scaled(5_000), lock_wait: scaled(200)]
    assert {:refused, _} = Copies.sync(c.copies, c.copy, "cut", wt, opts)
    File.rm!(Path.join(c.dir, "cut-at"))
  end

  # The cut sync keeps the turn until its host side can no longer begin.
  defp sync_after_cut(c, wt) do
    take = fn -> Copies.take(c.copies, c.copy, "next") end
    assert {:ok, :taken} = await(take, scaled(20_000))
    assert {:ok, _} = Copies.sync(c.copies, c.copy, "next", wt, opts())
    assert {:ok, :given} = Copies.give_back(c.copies, c.copy, "next")
  end

  defp path(copy) do
    {:ok, {path, _lock}} = Copies.tree(copy)
    path
  end

  defp fill(copy, files) do
    for file <- files, at = Path.join(path(copy), file) do
      File.mkdir_p!(Path.dirname(at))
      File.write!(at, "x")
    end
  end

  defp left(copy, files), do: Enum.filter(files, &File.exists?(Path.join(path(copy), &1)))

  defp worktree(c, name) do
    wt = Path.join(c.dir, name)
    File.mkdir_p!(wt)
    File.write!(Path.join(wt, "a.txt"), name <> "\n")
    File.write!(Path.join(wt, ".gitignore"), "_build/\ncover/\n.x/\nnode_modules/\ntmp/\n")
    git = fn args -> {_, 0} = System.cmd(program!(:git), ["-C", wt | args], env: @git_env) end
    git.(["init", "-q"])
    git.(["add", "-A"])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "c"])
    wt
  end
end
