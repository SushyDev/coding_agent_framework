defmodule CodingAgentFramework.Copies.KeepTest do
  # What a copy loses when it changes worktrees (F-923, CopyPick.tla). The host's ssh is a
  # stand-in that runs the command here.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Programs, Shell}
  alias CodingAgentFramework.Copies.{Held, Keep, Pick}

  doctest Keep
  doctest Pick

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

  # The sweep comes while a run still holds the copy, and the new worktree has the old one's path.
  test "a worktree made again at a removed one's path finds a cleaned copy", c do
    beta = %{c.copy | tree: "lib_beta"}
    sync(c, beta, c.one)
    sync(c, c.copy, c.one)
    fill(c.copy, ["tmp/t", "_build/a"])
    fill(beta, ["tmp/t"])
    assert {:ok, 0} = Copies.forget(c.copies, c.two)
    assert {:ok, 0} = Copies.forget(c.copies, String.trim_trailing(c.one, "e"))

    assert {:ok, :taken} = Copies.take(c.copies, c.copy, "held")
    assert {:ok, 1} = Copies.forget(c.copies, c.one)
    assert {:ok, :given} = Copies.give_back(c.copies, c.copy, "held")
    assert left(c.copy, ["tmp/t", "_build/a"]) == ["tmp/t", "_build/a"]

    sync(c, beta, c.one)
    sync(c, c.copy, c.one)
    assert left(c.copy, ["tmp/t", "_build/a"]) == ["_build/a"]
    assert left(beta, ["tmp/t"]) == []

    # A git worktree in the removed one goes with it.
    fill(c.copy, ["tmp/t"])
    assert {:ok, 1} = Copies.forget(c.copies, Path.dirname(c.one))
    sync(c, c.copy, c.one)
    assert left(c.copy, ["tmp/t"]) == []
  end

  test "a sync that ends after the sweep of its worktree writes no name", c do
    sync(c, c.copy, c.one)
    {:ok, {_path, lock}} = Copies.place(c.copy)
    holder = Path.join(c.dir, "holder")
    File.mkdir_p!(holder)
    held = Path.join(holder, "held")
    args = [lock, program!(:sh), "-c", ~s(echo held > "$0"; ) <> echo_tail!(holder), held]
    Task.start(fn -> Shell.run(host(), program!(:flock), args, timeout: scaled(30_000)) end)
    assert {:ok, _} = read_when(held, "held")

    sync = Task.async(fn -> sync(c, c.copy, c.one, scaled(20_000)) end)

    syncing = fn ->
      if match?([%{state: "syncing"}], Copies.turns(c.copies)), do: {:ok, :syncing}
    end

    assert {:ok, :syncing} = await(syncing)
    assert {:ok, 1} = Copies.forget(c.copies, c.one)
    end_recorded(holder)
    Task.await(sync, scaled(30_000))
    assert {:ok, [%{worktree: nil}]} = Copies.numbered(c.copies, "box", "p")

    fill(c.copy, ["tmp/t"])
    sync(c, c.copy, c.one)
    assert left(c.copy, ["tmp/t"]) == []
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

  test "a run finds no sibling tree that it does not name", c do
    beta = %{c.copy | tree: "lib_beta"}
    sync(c, beta, c.one)
    sync(c, c.copy, c.one)
    marker = Path.join([Path.dirname(path(beta)), ".caf-setup", "lib_beta", "0"])
    File.mkdir_p!(Path.dirname(marker))
    File.write!(marker, "done\n")

    assert {:ok, _} = ready(c, "r-1", c.one, [%{name: "lib_beta", path: c.one}])
    assert left(beta, ["a.txt"]) == ["a.txt"]
    assert {:ok, :given} = Copies.give_back(c.copies, c.copy, "r-1")

    assert {:ok, _} = ready(c, "r-2", c.one, [])
    refute File.exists?(path(beta))
    refute File.exists?(marker)
    assert left(c.copy, ["a.txt"]) == ["a.txt"]
    assert {:ok, :given} = Copies.give_back(c.copies, c.copy, "r-2")
  end

  test "a sibling tree whose removal was cut goes at the next run", c do
    beta = %{c.copy | tree: "lib_beta"}
    sync(c, beta, c.one)
    File.write!(Path.join(c.dir, "cut-at"), "shift 2; r=")
    assert {:ok, :taken} = Copies.take(c.copies, c.copy, "cut")
    opts = [timeout: scaled(5_000), lock_wait: scaled(200)]
    assert {:refused, {:sync, _}} = Copies.only_trees(c.copies, c.copy, "cut", ["p"], opts)
    File.rm!(Path.join(c.dir, "cut-at"))
    assert left(beta, ["a.txt"]) == ["a.txt"]

    take = fn -> Copies.take(c.copies, c.copy, "next") end
    assert {:ok, :taken} = await(take, scaled(20_000))
    assert {:ok, ["lib_beta"]} = Copies.only_trees(c.copies, c.copy, "next", ["p"], opts())
    refute File.exists?(path(beta))
  end

  test "a run's order: its own worktree, the fewest changed files, then what is not known", c do
    far = for n <- 1..3, do: {"f#{n}", "x"}
    near = commit(c.one, [{"n", "x"}])
    here = commit(c.one, far)
    copy = fn n, worktree, commit -> %{name: n, worktree: worktree, commit: commit} end
    gone = String.duplicate("0", 40)

    copies = [
      copy.("none", nil, nil),
      copy.("gone", "/other", gone),
      copy.("near", "/other", near),
      copy.("same", "/other", here),
      copy.("own", c.one, nil)
    ]

    order = &Pick.order(copies, c.one, programs(), timeout: &1)
    assert order.(scaled(10_000)) == ~w(own same near none gone)
    # With no time left only what the rows say is known.
    assert order.(0) == ~w(own none gone near same)
  end

  test "the numbered copies say what they hold, and which is free", c do
    sync(c, c.copy, c.one)
    sync(c, %{c.copy | name: "fix-1"}, c.one)
    {head, 0} = System.cmd(program!(:git), ["-C", c.one, "rev-parse", "HEAD"], env: @git_env)
    row = %{name: "+copy-1", worktree: c.one, commit: String.trim(head), free: true}
    assert Copies.numbered(c.copies, "box", "p") == {:ok, [row]}

    # A cut leaves nothing to be near to.
    assert {:ok, :marked} = Copies.mark_cut(c.copies, c.copy)
    assert {:ok, :taken} = Copies.take(c.copies, c.copy, "r")
    held = %{row | worktree: nil, commit: nil, free: false}
    assert Copies.numbered(c.copies, "box", "p") == {:ok, [held]}
  end

  # The step holds the copy's lock for its whole length, whoever waits for it. So no sync writes
  # under it, and the build it leaves half done is not kept.
  test "a caller that dies in a setup step leaves the copy locked, then built from nothing", c do
    go = Path.join(c.dir, "go")
    {_, 0} = System.cmd(program!(:mkfifo), [go])

    script =
      "echo half > _build/half.new && \"$1\" _build/half.new _build/half; read -r x < \"$0\"; exit 1"

    step = %{
      tree: "p",
      n: 0,
      dir: ".",
      argv: [program!(:sh), "-c", script, go, program!(:mv)],
      key: ["a.txt"]
    }

    opts = [timeout: scaled(1_500), lock_wait: scaled(200)]
    assert {:ok, :taken} = Copies.take(c.copies, c.copy, "r-1")
    assert {:ok, _} = Copies.sync(c.copies, c.copy, "r-1", c.one, opts())
    fill(c.copy, ["_build/a"])

    # The turn is the run's, not a process's, so the caller of the step is the one that dies.
    {caller, ref} = spawn_monitor(fn -> Copies.setup(c.copies, c.copy, "r-1", step, opts) end)
    half = Path.join(path(c.copy), "_build/half")
    assert {:ok, _} = await(fn -> File.read(half) end, scaled(20_000))
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    assert {:refused, {:turn_held, "r-1", _until}} = Copies.take(c.copies, c.copy, "r-2")

    # The turn's bound passes, and the step still runs.
    take = fn -> Copies.take(c.copies, c.copy, "r-2") end
    assert {:ok, :taken} = await(take, scaled(20_000))
    short = [timeout: scaled(5_000), lock_wait: scaled(200)]
    refused = Copies.sync(c.copies, c.copy, "r-2", c.one, short)
    assert {:refused, {:sync, {:lock, _}}} = refused
    assert left(c.copy, ["_build/a", "_build/half"]) == ["_build/a", "_build/half"]

    write_pipe!(go, "end\n")
    sync(c, c.copy, c.one)
    assert left(c.copy, ["_build/a", "_build/half"]) == []
  end

  test "a setup step that ended by itself leaves the build trusted, whatever its status", c do
    for {status, run} <- [{0, "r-1"}, {7, "r-2"}] do
      argv = [program!(:sh), "-c", "exit #{status}"]
      step = %{tree: "p", n: status, dir: ".", argv: argv, key: ["a.txt"]}
      assert {:ok, :taken} = Copies.take(c.copies, c.copy, run)
      assert {:ok, _} = Copies.sync(c.copies, c.copy, run, c.one, opts())
      fill(c.copy, ["_build/a"])
      Copies.setup(c.copies, c.copy, run, step, opts())
      Copies.give_back(c.copies, c.copy, run)
      sync(c, c.copy, c.one)
      assert left(c.copy, ["_build/a"]) == ["_build/a"]
    end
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

  defp sync(c, copy, wt, lock_wait \\ scaled(5_000)) do
    run = "r#{System.unique_integer([:positive])}"
    assert {:ok, :taken} = Copies.take(c.copies, copy, run)
    opts = Keyword.put(opts(), :lock_wait, lock_wait)
    assert {:ok, _} = Copies.sync(c.copies, copy, run, wt, opts)
    assert {:ok, :given} = Copies.give_back(c.copies, copy, run)
  end

  defp ready(c, run, wt, beside) do
    ctx = %{copies: c.copies, copy: c.copy, programs: c.copy.programs, run: run, env: []}
    ctx = Map.merge(ctx, %{dir: Path.join(c.dir, "held"), evict: nil})
    opts = [sync_timeout: scaled(30_000), lock_wait: scaled(5_000), beside: beside]
    Held.ready(ctx, wt, opts, fn _why -> :ok end)
  end

  defp commit(wt, files) do
    for {file, text} <- files, do: File.write!(Path.join(wt, file), text)
    git = fn args -> System.cmd(program!(:git), ["-C", wt | args], env: @git_env) end
    {_, 0} = git.(["add", "-A"])
    {_, 0} = git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "c"])
    {head, 0} = git.(["rev-parse", "HEAD"])
    String.trim(head)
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
