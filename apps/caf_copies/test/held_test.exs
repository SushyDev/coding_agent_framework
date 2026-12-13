defmodule CodingAgentFramework.Copies.HeldTest do
  # Each test is named for the Copy.tla property it checks. No remote machine: the ssh host's
  # ssh is a stand-in that drops ssh's own arguments and runs the command here, or, while the
  # test's `down` file exists, exits 255 as a dropped connection does.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Copies.Held

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Holder, Host, Programs}
  alias CodingAgentFramework.Copies.Held

  # $1 the pids folder, $2 the copy; then argv. The wrapper records its pid, which exec keeps.
  @wrapper ~S"""
  p=$1 c=$2; shift 2
  : > "$p/$$"
  cd "$c" && exec "$@"
  """

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: env)
    File.write!(Path.join(wt, "a.txt"), "one\n")
    File.mkdir_p!(Path.join(dir, "pids"))

    ssh = Path.join(dir, "ssh")

    File.write!(ssh <> ".new", """
    #!#{program!(:bash)}
    [ -e "#{dir}/down" ] && exit 255
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh <> ".new", 0o755)
    File.rename!(ssh <> ".new", ssh)
    {:ok, remote} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), programs().paths)
    copies = start_supervised!({Copies, dir: Path.join(dir, "local"), programs: programs()})

    hosts = %{
      "test" => %{programs: programs(), dir: Path.join(dir, "ws")},
      "box" => %{programs: remote, dir: Path.join(dir, "box")}
    }

    %{dir: dir, wt: wt, copies: copies, config: %{hosts: hosts, copies: copies}}
  end

  defp context(c, host, name) do
    where = %{host: host, project: "p", copy: "w", kind: "held", name: name, run: "run:" <> name}
    {:ok, ctx} = Held.context(c.config, where, 2_000)
    ctx
  end

  defp ready(c, ctx) do
    test = self()
    opts = [sync_timeout: 10_000, lock_wait: 5_000]
    Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1}))
  end

  # The program prints the synced file into the copy, then waits. Its `$0` names the test's own
  # directory, so the test's end, which signals a recorded pid only while its command line names
  # that directory, ends it (F-66; it was left until its idle bound, F-94).
  defp hold(c, ctx) do
    seen = "#{program!(:cat)} a.txt > seen.new && #{program!(:mv)} seen.new seen"
    me = Path.join(c.dir, "held-program")
    argv = [program!(:bash), "-c", "#{seen}; read -r -t #{stand_in_idle()} l", me]
    Held.hold(ctx, @wrapper, ["caf-held", Path.join(c.dir, "pids"), ctx.path], argv, [])
  end

  # Holder's read of the socket, as a caller's read of its program.
  defp read(ctx) do
    test = self()

    fn how ->
      send(test, {:read, how, now()})

      case Holder.state(ctx.holder, ctx.name) do
        {:ok, :live} -> {:ok, :held}
        {:ok, other} -> {:ok, other}
        unknown -> unknown
      end
    end
  end

  defp write do
    test = self()

    fn seen ->
      send(test, {:wrote, seen})
      {:ok, :settled}
    end
  end

  defp turn(c), do: Enum.find(Copies.turns(c.copies), &(&1.name == "w"))

  defp now, do: System.os_time(:millisecond)

  for host <- ["test", "box"] do
    test "StartsOnSyncedCopy: a start held by dtach's reply runs on the synced copy on #{host}",
         c do
      ctx = context(c, unquote(host), "s1")
      assert {:ok, %{record: %{}, files: 1}} = ready(c, ctx)
      assert %{state: "starting", holder: "run:s1"} = turn(c)
      assert {:ok, _socket} = reply = hold(c, ctx)

      assert {:ok, :settled} = Held.settle(ctx, reply, now() + 2_000, read(ctx), write())
      assert_received {:read, :reply, _}
      assert_received {:wrote, {:ok, :held}}
      assert {:ok, "one\n"} = read_when(Path.join(ctx.path, "seen"), "one\n")
      assert %{state: "free", holder: nil} = turn(c)
      refute_received {:refused, _}
    end
  end

  test "NoUntrackedProcess: a start whose reply was cut is read on the host after its deadline",
       c do
    ctx = context(c, "box", "s2")
    assert {:ok, _} = ready(c, ctx)
    assert {:ok, _} = hold(c, ctx)
    # The start landed, but its reply was lost: only a read of the host can say so.
    until = now() + 300

    assert {:ok, :settled} = Held.settle(ctx, {:unknown, :cut}, until, read(ctx), write())
    assert_received {:read, :cut, at}
    assert at >= until
    assert_received {:wrote, {:ok, :held}}
    assert %{state: "free"} = turn(c)
  end

  test "OneSyncWrites: an unread start keeps the copy's turn until a later read settles it", c do
    ctx = context(c, "box", "s3")
    assert {:ok, _} = ready(c, ctx)
    assert {:ok, _} = hold(c, ctx)
    File.write!(Path.join(c.dir, "down"), "")

    assert {:unknown, {:sh, 255, _}} =
             Held.settle(ctx, {:unknown, :cut}, now(), read(ctx), write())

    assert_received {:read, :cut, _}
    refute_received {:wrote, _}
    assert %{state: "starting", holder: "run:s3"} = turn(c)
    assert {:refused, {:turn_held, "run:s3"}} = Copies.take(c.copies, ctx.copy, "other")

    File.rm!(Path.join(c.dir, "down"))
    later = now() + 60_000
    assert {:unknown, {:starting_until, ^later}} = Held.settle_cut(ctx, later, read(ctx), write())
    refute_received {:read, _, _}

    assert {:ok, :settled} = Held.settle_cut(ctx, now(), read(ctx), write())
    assert_received {:wrote, {:ok, :held}}
    assert %{state: "free"} = turn(c)
  end

  test "OneProcess: a second hold of a live name is refused as a start, and the turn goes back",
       c do
    ctx = context(c, "test", "s4")
    assert {:ok, _} = ready(c, ctx)
    assert {:ok, :settled} = Held.settle(ctx, hold(c, ctx), now(), read(ctx), write())
    assert_received {:wrote, {:ok, :held}}

    assert {:ok, _} = ready(c, ctx)
    assert {:refused, {:live, "s4"}} = reply = hold(c, ctx)
    assert {:ok, :settled} = Held.settle(ctx, reply, now(), read(ctx), write())
    refute_received {:read, :cut, _}
    assert_received {:wrote, {:refused, {:start, {:live, "s4"}}}}
    assert %{state: "free"} = turn(c)
    assert {:ok, [_one]} = File.ls(Path.join(c.dir, "pids"))
  end

  test "a worktree's copies are its own and its nested trees', never another name's (F-460)",
       c do
    for name <- ["w", "w+vendor", "w+vendor+lib", "w2", "x+w", "+checkout+w"] do
      copy = %{programs: programs(), dir: Path.join(c.dir, "ws"), project: "p", name: name}
      assert {:ok, :taken} = Copies.take(c.copies, copy, "run")
      assert {:ok, :given} = Copies.give_back(c.copies, copy, "run")
    end

    assert {:ok, found} = Held.of_worktree(c.config, "p", "w", 2_000)
    assert ["w", "w+vendor", "w+vendor+lib"] == found |> Enum.map(& &1.name) |> Enum.sort()
    assert {:ok, []} = Held.of_worktree(c.config, "other", "w", 2_000)
  end

  test "a checkout's nested copy is listed once its folder is gone from the workstation", c do
    checkout = Path.join(c.dir, "checkout")
    File.mkdir_p!(Path.join(checkout, ".claude/worktrees/kept"))

    for name <- [
          "+checkout",
          "+checkout+.claude+worktrees+kept",
          "+checkout+.claude+worktrees+gone"
        ] do
      copy = %{programs: programs(), dir: Path.join(c.dir, "ws"), project: "p", name: name}
      assert {:ok, :taken} = Copies.take(c.copies, copy, "run")
      assert {:ok, :given} = Copies.give_back(c.copies, copy, "run")
    end

    assert {:ok, [%{host: "test", name: "+checkout+.claude+worktrees+gone", path: path}]} =
             Held.gone_nested(c.config, "p", checkout, 2_000)

    assert path == Path.join([c.dir, "ws", "copies", "p", "+checkout+.claude+worktrees+gone"])

    # The checkout's own copy is never listed, even with the checkout gone.
    File.rm_rf!(checkout)
    assert {:ok, gone} = Held.gone_nested(c.config, "p", checkout, 2_000)

    assert ["+checkout+.claude+worktrees+gone", "+checkout+.claude+worktrees+kept"] ==
             gone |> Enum.map(& &1.name) |> Enum.sort()
  end

  test "StartsOnSyncedCopy: a refused sync is handed to the caller, and nothing is held", c do
    ctx = context(c, "box", "s5")
    File.write!(Path.join(c.dir, "down"), "")

    assert {:refused, {:sync, _}} = refused = ready(c, ctx)
    assert_received {:refused, ^refused}
    refute File.exists?(ctx.dir)
    assert File.ls!(Path.join(c.dir, "pids")) == []
  end

  describe "siblings beside the copy (F-611, Beside.tla)" do
    # A sibling checkout of the test's own, with one commit and one file.
    defp checkout(c, name, text) do
      path = Path.join([c.dir, "checkouts", name])
      env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
      File.mkdir_p!(path)
      {_, 0} = System.cmd(program!(:git), ["-C", path, "init", "-q"], env: env)
      File.write!(Path.join(path, "lib.txt"), text)
      {_, 0} = System.cmd(program!(:git), ["-C", path, "add", "lib.txt"], env: env)
      ident = ["-c", "user.name=t", "-c", "user.email=t@invalid", "-c", "commit.gpgsign=false"]
      {_, 0} = System.cmd(program!(:git), ident ++ ["-C", path, "commit", "-qm", "one"], env: env)
      path
    end

    defp ready_beside(c, ctx, paths) do
      test = self()
      {:ok, beside} = Copies.beside(paths, ctx.copy.name)
      opts = [sync_timeout: 10_000, lock_wait: 5_000, beside: beside]
      Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1}))
    end

    defp row(c, name), do: Enum.find(Copies.turns(c.copies), &(&1.name == name))

    defp head(path) do
      env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
      {out, 0} = System.cmd(program!(:git), ["-C", path, "rev-parse", "HEAD"], env: env)
      String.trim(out)
    end

    test "StartsAfterSiblings: each sibling is a checkout beside the run's copy on the host",
         c do
      a = checkout(c, "lib_a", "a\n")
      b = checkout(c, "lib_b", "b\n")
      ctx = context(c, "box", "b1")

      assert {:ok, %{files: 1}} = ready_beside(c, ctx, [a, b])
      # A build resolves a sibling as the copy's top level's parent and the sibling's name.
      beside = Path.dirname(ctx.path)
      assert File.read!(Path.join([beside, "lib_a", "lib.txt"])) == "a\n"
      assert File.read!(Path.join([beside, "lib_b", "lib.txt"])) == "b\n"
      assert head(Path.join(beside, "lib_a")) == head(a)
      # Each sibling's turn went back once synced; the run holds its own copy's alone.
      assert %{state: "free", holder: nil} = row(c, "lib_a")
      assert %{state: "free", holder: nil} = row(c, "lib_b")
      assert %{state: "starting", holder: "run:b1"} = turn(c)
      refute_received {:refused, _}
    end

    test "a later run's sync brings a sibling's edits, under its own turn", c do
      a = checkout(c, "lib_a", "a\n")
      assert {:ok, _} = ready_beside(c, context(c, "box", "b2"), [a])
      File.write!(Path.join(a, "lib.txt"), "edited\n")
      File.write!(Path.join(a, "new.txt"), "untracked\n")

      ctx = context(c, "box", "b3")
      assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "run:b2")
      assert {:ok, _} = ready_beside(c, ctx, [a])
      beside = Path.dirname(ctx.path)
      assert File.read!(Path.join([beside, "lib_a", "lib.txt"])) == "edited\n"
      assert File.read!(Path.join([beside, "lib_a", "new.txt"])) == "untracked\n"
    end

    test "a sibling whose turn is held refuses the run, named, before its own copy is taken",
         c do
      a = checkout(c, "lib_a", "a\n")
      ctx = context(c, "box", "b4")
      sibling = %{ctx.copy | name: "lib_a"}
      assert {:ok, :taken} = Copies.take(c.copies, sibling, "other")

      assert {:refused, {:beside, "lib_a", {:turn_held, "other"}}} =
               refused = ready_beside(c, ctx, [a])

      assert_received {:refused, ^refused}
      assert turn(c) == nil
      assert %{state: "taken", holder: "other"} = row(c, "lib_a")
    end

    test "TurnsGoBack: a sibling refused before its sync began gives its turn back", c do
      plain = Path.join([c.dir, "checkouts", "plain"])
      File.mkdir_p!(plain)
      File.write!(Path.join(plain, "x.txt"), "x\n")
      ctx = context(c, "box", "b5")

      assert {:refused, {:beside, "plain", {:git, _}}} = refused = ready_beside(c, ctx, [plain])
      assert_received {:refused, ^refused}
      assert %{state: "free", holder: nil} = row(c, "plain")
      assert turn(c) == nil

      # The copy is free for the next run, once the folder is a checkout.
      File.rm_rf!(plain)
      plain = checkout(c, "plain", "p\n")
      assert {:ok, _} = ready_beside(c, context(c, "box", "b6"), [plain])
    end

    test "WritesUnderTurn: a cut sibling sync keeps its turn, and the run is refused", c do
      a = checkout(c, "lib_a", "a\n")
      ctx = context(c, "box", "b7")
      File.write!(Path.join(c.dir, "down"), "")

      assert {:refused, {:beside, "lib_a", {:sync, _}}} = refused = ready_beside(c, ctx, [a])
      assert_received {:refused, ^refused}
      assert %{state: "cut", holder: "run:b7", until: until} = row(c, "lib_a")
      assert until > now()
      assert turn(c) == nil
    end
  end
end
