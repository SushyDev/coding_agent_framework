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
    checkouts = %{"p" => "/src/app_alpha"}

    copies =
      start_supervised!(
        {Copies, dir: Path.join(dir, "local"), programs: programs(), checkouts: checkouts}
      )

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

  # Ready, then the start marked, as a caller does once its row says `starting`.
  defp ready(c, ctx) do
    test = self()
    opts = [sync_timeout: scaled(10_000), lock_wait: scaled(5_000)]

    with {:ok, _} = ready <- Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1})),
         :ok <- Held.starting(ctx, write()),
         do: ready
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

  # F-746: the field's turn stayed `starting` for days, its job interrupted before its row left
  # `asked`. Ready leaves the turn `synced`, so a caller that ends before marking it frees it.
  test "StartingBeforeRow: a caller that ends after ready, before its start, frees the turn", c do
    ctx = context(c, "box", "s6")
    me = self()
    opts = [sync_timeout: scaled(10_000), lock_wait: scaled(5_000)]

    caller =
      spawn(fn ->
        send(me, {:ready, Held.ready(ctx, c.wt, opts, fn _ -> :ok end)})
        receive do: (:never -> :ok)
      end)

    assert_receive {:ready, {:ok, _}}, scaled(15_000)
    assert %{state: "synced", holder: "run:s6"} = turn(c)
    Process.exit(caller, :kill)
    where = %{host: "box", project: "p", name: "w"}
    assert {:ok, :free} = Copies.await_free(c.copies, where, scaled(5_000))
    assert {:ok, :taken} = Copies.take(c.copies, ctx.copy, "next")
  end

  test "a mark refused settles the start as refused, and the turn goes back", c do
    ctx = context(c, "box", "s7")

    assert {:ok, _} =
             Held.ready(ctx, c.wt, [sync_timeout: scaled(10_000), lock_wait: scaled(5_000)], & &1)

    assert :ok = Held.starting(ctx, write())
    # Marked twice: the turn no longer reads `synced`, so nothing is sent.
    assert {:ok, :settled} = Held.starting(ctx, write())
    assert_received {:wrote, {:refused, {:start, {:turn, {:turn, "run:s7", "starting"}}}}}
    assert %{state: "free"} = turn(c)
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
    assert {:refused, {:turn_held, "run:s3", nil}} = Copies.take(c.copies, ctx.copy, "other")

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

  describe "a run's group of trees (F-611, F-615, Beside.tla)" do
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

    # The context of a run in the group `copy`, the copy of one worktree of project "p".
    defp in_group(c, copy, name) do
      where = %{
        host: "box",
        project: "p",
        copy: copy,
        kind: "held",
        name: name,
        run: "run:" <> name
      }

      {:ok, ctx} = Held.context(c.config, where, 2_000)
      ctx
    end

    defp ready_beside(c, ctx, paths) do
      test = self()
      {:ok, own} = Copies.own_tree(c.copies, "p")
      {:ok, beside} = Copies.beside(paths, own)
      opts = [sync_timeout: scaled(10_000), lock_wait: scaled(5_000), beside: beside]
      Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1}))
    end

    defp row(c, name), do: Enum.find(Copies.turns(c.copies), &(&1.name == name))

    defp head(path) do
      env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
      {out, 0} = System.cmd(program!(:git), ["-C", path, "rev-parse", "HEAD"], env: env)
      String.trim(out)
    end

    test "ResolvesInGroup: the own tree sits at its checkout's name, each sibling beside it", c do
      a = checkout(c, "lib_beta", "beta\n")
      b = checkout(c, "lib_gamma", "gamma\n")
      ctx = context(c, "box", "b1")

      assert {:ok, %{files: 1}} = ready_beside(c, ctx, [a, b])
      # The job runs in the own tree, named as the project's checkout, in the group `w`.
      group = Path.join([c.dir, "box", "copies", "p", "w"])
      assert ctx.path == Path.join(group, "app_alpha")
      assert File.read!(Path.join(ctx.path, "a.txt")) == "one\n"
      assert File.read!(Path.join([ctx.path, "..", "lib_beta", "lib.txt"])) == "beta\n"
      assert File.read!(Path.join([ctx.path, "..", "lib_gamma", "lib.txt"])) == "gamma\n"
      assert head(Path.join(group, "lib_beta")) == head(a)
      # A sibling's build finds the own tree by the project's checkout name.
      sibling = Path.join(group, "lib_beta")
      assert File.read!(Path.join([sibling, "..", "app_alpha", "a.txt"])) == "one\n"
      assert File.ls!(group) |> Enum.sort() == ["app_alpha", "lib_beta", "lib_gamma"]
      # One turn for the group, the run's until its start is settled; no row per sibling.
      assert %{state: "synced", holder: "run:b1"} = turn(c)
      assert Enum.map(Copies.turns(c.copies), & &1.name) == ["w"]
      refute_received {:refused, _}
    end

    test "OneRunPerGroup: two runs of one project get two groups, each with its sibling", c do
      a = checkout(c, "lib_beta", "beta\n")
      one = in_group(c, "w1", "b2")
      two = in_group(c, "w2", "b3")

      # The first still holds its group's turn when the second syncs the same sibling.
      assert {:ok, _} = ready_beside(c, one, [a])
      assert {:ok, _} = ready_beside(c, two, [a])
      assert %{state: "synced", holder: "run:b2"} = row(c, "w1")
      assert %{state: "synced", holder: "run:b3"} = row(c, "w2")
      refute Path.dirname(one.path) == Path.dirname(two.path)

      for ctx <- [one, two] do
        assert File.read!(Path.join([ctx.path, "..", "lib_beta", "lib.txt"])) == "beta\n"
      end

      # A second run in one group is refused while the first holds its turn.
      assert {:refused, {:turn_held, "run:b2", nil}} =
               ready_beside(c, in_group(c, "w1", "b4"), [a])
    end

    test "a later run's sync brings a sibling's edits into its tree", c do
      a = checkout(c, "lib_beta", "beta\n")
      assert {:ok, _} = ready_beside(c, context(c, "box", "b5"), [a])
      File.write!(Path.join(a, "lib.txt"), "edited\n")
      File.write!(Path.join(a, "new.txt"), "untracked\n")
      File.rm!(Path.join(c.wt, "a.txt"))

      ctx = context(c, "box", "b6")
      assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "run:b5")
      assert {:ok, _} = ready_beside(c, ctx, [a])
      sibling = Path.join([ctx.path, "..", "lib_beta"])
      assert File.read!(Path.join(sibling, "lib.txt")) == "edited\n"
      assert File.read!(Path.join(sibling, "new.txt")) == "untracked\n"
      # Each tree's sync deletes only what it sent: the own tree's removed file goes, the
      # sibling's files stay.
      refute File.exists?(Path.join(ctx.path, "a.txt"))
      assert File.exists?(Path.join(sibling, "lib.txt"))
    end

    test "TurnsGoBack: a sibling refused before its sync began gives the group's turn back", c do
      plain = Path.join([c.dir, "checkouts", "plain"])
      File.mkdir_p!(plain)
      File.write!(Path.join(plain, "x.txt"), "x\n")
      ctx = context(c, "box", "b7")

      assert {:refused, {:beside, "plain", {:git, _}}} = refused = ready_beside(c, ctx, [plain])
      assert_received {:refused, ^refused}
      assert %{state: "free", holder: nil} = turn(c)

      # The group is free for the next run, once the folder is a checkout.
      File.rm_rf!(plain)
      plain = checkout(c, "plain", "p\n")
      assert {:ok, _} = ready_beside(c, context(c, "box", "b8"), [plain])
    end

    test "WritesUnderTurn: a cut sibling sync keeps the group's turn, and the run is refused",
         c do
      a = checkout(c, "lib_beta", "beta\n")
      ctx = context(c, "box", "b9")
      File.write!(Path.join(c.dir, "down"), "")

      assert {:refused, {:beside, "lib_beta", {:sync, _}}} = refused = ready_beside(c, ctx, [a])
      assert_received {:refused, ^refused}
      assert %{state: "cut", holder: "run:b9", until: until} = turn(c)
      assert until > now()
    end

    # F-711: the sync's bound is its `until` less the lock wait, which the row keeps.
    test "a first sync to the host has the first bound, a later one the usual", c do
      test = self()
      opts = [sync_timeout: scaled(10_000), first_sync_timeout: 600_000, lock_wait: scaled(5_000)]
      ctx = context(c, "box", "b11")
      assert {:ok, true} = Copies.first?(c.copies, ctx.copy)
      before = now()
      assert {:ok, %{record: _}} = Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1}))
      assert %{until: until} = turn(c)
      assert until >= before + 600_000 + scaled(5_000)
      assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, ctx.run)
      assert {:ok, false} = Copies.first?(c.copies, ctx.copy)

      ctx = context(c, "box", "b12")
      assert {:ok, %{record: _}} = Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1}))
      after_ready = now()
      assert %{until: until} = turn(c)
      assert until <= after_ready + scaled(10_000) + scaled(5_000)
      refute_received {:refused, _}
    end

    test "a cut first sync leaves the next sync first", c do
      ctx = context(c, "box", "b13")
      File.write!(Path.join(c.dir, "down"), "")
      assert {:refused, _} = ready(c, ctx)
      assert {:ok, true} = Copies.first?(c.copies, ctx.copy)
    end

    test "a project with no checkout has no group", c do
      where = %{host: "box", project: "q", copy: "w", kind: "held", name: "b10", run: "run:b10"}
      assert {:refused, {:no_checkout, "q"}} = Held.context(c.config, where, 2_000)
    end
  end
end
