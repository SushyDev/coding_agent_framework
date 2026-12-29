defmodule CodingAgentFramework.LanderTest do
  @moduledoc """
  Lander rows (F-668, `model/tla/Lander.tla`): a landing that batches units asks with a lander
  id, and its row is durable. Each test names the model's property it shows. A lander is a
  process of the test: the test itself, or one it spawns and stops to play a lander that exits.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Scheduler, Store}
  alias CodingAgentFramework.Scheduler.Landers

  setup do
    dir = test_dir()
    {:ok, work} = Agent.start_link(fn -> %{} end)
    test = self()

    opts = [
      db: Path.join(dir, "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => each_key(fn key -> Agent.get(work, &Map.get(&1, key, :live)) end)},
      notify: &send(test, {:cue, &1}),
      max_wait: scaled(60_000)
    ]

    %{opts: opts, work: work}
  end

  defp lander(id, more \\ []) do
    Map.merge(
      %{
        id: "ask:" <> id,
        class: :landing,
        module: "lander",
        account: nil,
        units: %{"slot" => 1},
        holder: {"lander", id},
        lander: id,
        members: ["unit-" <> id]
      },
      Map.new(more)
    )
  end

  defp plain(id, class \\ :landing),
    do: %{
      id: id,
      class: class,
      module: "m",
      account: nil,
      units: %{"slot" => 1},
      holder: {"work", id}
    }

  # A plain request granted now; its grant's cue is taken, so the next cue of its id is its end.
  defp held(s, id) do
    assert {:ok, %{id: lease}} = Scheduler.request(s, plain(id))
    assert_receive {:cue, %{ids: [^lease]}}
    lease
  end

  # Its owner says it ended; answers once the `Scheduler` released it.
  defp ended(ctx, s, key, lease) do
    Agent.update(ctx.work, &Map.put(&1, key, :ended))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:cue, %{ids: [^lease]}}
  end

  # A lander in its own process: it asks, answers the test, hands on what it is told, and lives
  # until `leave/1`.
  defp asker(s, req) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:asked, self(), Scheduler.request(s, req)})
        relay(test)
      end)

    assert_receive {:asked, ^pid, answer}
    {pid, answer}
  end

  defp relay(test) do
    receive do
      :leave ->
        :ok

      told ->
        send(test, {:via, self(), told})
        relay(test)
    end
  end

  defp leave(pid) do
    ref = Process.monitor(pid)
    send(pid, :leave)
    assert_receive {:DOWN, ^ref, :process, _, _}
  end

  defp lease_row(s, id), do: Enum.find(Scheduler.leases(s), &(&1.id == id))

  test "NeverLost: a row outlives its caller's exit, and an attach is granted at once", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    p1 = held(s, "p1")

    {pid, answer} = asker(s, lander("b1"))
    assert {:ok, {:queued, %{place: 1, row: %{state: "queued", members: ["unit-b1"]}}}} = answer
    leave(pid)

    # The slot frees while the holder is gone (`WaiterServed`'s guard): no grant, no refusal.
    ended(ctx, s, "p1", p1)
    assert [%{id: ^p1}] = Scheduler.leases(s)

    # new-9: the attach serves the queue, so this call is the grant.
    assert {:ok, {:granted, %{lease: lease, host: "ws", hold_until: until}}} =
             Scheduler.attach(s, "b1")

    assert %{released_at: nil, request_id: "lander:b1:1:1", decided_at: at} = lease_row(s, lease)
    assert until - at == 5_400_000
    refute_received {:lander, "b1", _}
  end

  test "KeepsFirstAsk and MembersLatest: an ask again answers the same row", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    held(s, "p1")

    assert {:ok, {:queued, %{row: first}}} = Scheduler.request(s, lander("b1"))
    assert {:ok, {:queued, %{row: again}}} = Scheduler.request(s, lander("b1", members: ~w(a b)))
    assert {again.asked_at, again.ins, again.members} == {first.asked_at, first.ins, ~w(a b)}
    assert {:ok, {:queued, %{members: ~w(a b)}}} = Scheduler.attach(s, "b1")
  end

  test "LeaseStable: an ask again while granted is refused lander_busy", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, {:granted, %{lease: lease}}} = Scheduler.request(s, lander("b1"))
    assert {:refused, {:lander_busy, ^lease}} = Scheduler.request(s, lander("b1"))
    assert [%{id: ^lease}] = Scheduler.leases(s)
  end

  test "a row ends by a cancel or a release, and is kept for show", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, {:granted, %{lease: l1}}} = Scheduler.request(s, lander("b1"))
    assert {:ok, {:queued, _}} = Scheduler.request(s, lander("b2"))

    assert {:refused, {:bad, :outcome}} = Scheduler.release(s, l1, outcome: :done)
    assert {:ok, :released} = Scheduler.release(s, l1, outcome: :landed)
    assert {:refused, {:no_lease, ^l1}} = Scheduler.release(s, l1, outcome: :landed)
    assert %{released_by: "landed"} = lease_row(s, l1)
    assert_receive {:lander, "b2", {:granted, %{lease: l2}}}

    assert {:ok, :canceled} = Scheduler.cancel(s, "b2")
    assert %{released_by: "canceled"} = lease_row(s, l2)

    for id <- ~w(b1 b2 nope),
        do: assert({:refused, {:no_lander, ^id}} = Scheduler.attach(s, id))

    assert {:refused, {:no_lander, "b2"}} = Scheduler.cancel(s, "b2")

    # An ended id asked again is a new row.
    assert {:ok, {:granted, %{lease: l3}}} = Scheduler.request(s, lander("b1"))
    assert %{request_id: "lander:b1:3:1"} = lease_row(s, l3)
  end

  test "a lander's fields out of bounds are refused by name", ctx do
    s = start_supervised!({Scheduler, ctx.opts})

    for {more, bad} <- [
          {[lander: ""], :lander},
          {[class: :heavy], :lander},
          {[members: []], :members},
          {[members: [1]], :members},
          {[hold_ms: 10_800_001], :hold_ms},
          {[from: 7], :from},
          {[where: :pool], :where}
        ] do
      assert {:refused, {:bad, ^bad}} = Scheduler.request(s, lander("b1", more))
    end

    Process.flag(:trap_exit, true)

    for {key, bad} <- [hold_grace: 0, landing_run: 0, landing_run: :two] do
      assert {:error, {:bad, ^key}} = Scheduler.start_link(Keyword.put(ctx.opts, key, bad))
    end
  end

  # F-1003: a lander's row has no deadline, so it waits out a hold of the host it names.
  test "a lander that names a held host waits, and is granted at the release", ctx do
    resources = %{"slot" => 1, {"slot", "mac"} => 1}
    s = start_supervised!({Scheduler, Keyword.put(ctx.opts, :resources, resources)})
    assert {:ok, :held} = Scheduler.hold_host(s, "mac", "hot")

    assert {:ok, {:queued, _}} = Scheduler.request(s, lander("b1", where: %{host: "mac"}))
    assert {:ok, %{waiting: [%{why: {:held, "hot"}}]}} = Scheduler.view(s)

    # The same pass grants this host's own lease, though this host is held as well.
    assert {:ok, :held} = Scheduler.hold_host(s, "ws", "hot")
    assert {:ok, %{units: %{"slot" => 1}}} = Scheduler.request(s, plain("p1"))

    assert {:ok, :released} = Scheduler.release_host(s, "mac")
    assert_receive {:lander, "b1", {:granted, %{host: "mac"}}}, scaled(5_000)
  end

  test "rows survive a restart; a live holder keeps its lease and its grace never runs", ctx do
    opts = Keyword.put(ctx.opts, :hold_grace, 1)
    s = start_supervised!({Scheduler, opts})
    assert {:ok, {:granted, %{lease: lease}}} = Scheduler.request(s, lander("b1"))
    assert {:ok, {:queued, %{row: queued}}} = Scheduler.request(s, lander("b2"))

    stop_supervised!(Scheduler)
    s = start_supervised!({Scheduler, opts})

    # A check reads every row's hold and grace (`GraceOnlyDead`): the holder lives.
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert %{released_at: nil} = lease_row(s, lease)
    assert {:ok, {:granted, %{lease: ^lease}}} = Scheduler.attach(s, "b1")
    assert {:ok, {:queued, %{place: 1, row: ^queued}}} = Scheduler.attach(s, "b2")

    # The lease is the row's alone: no owner's answer releases it after a restart.
    assert {:ok, :released} = Scheduler.release(s, lease, outcome: :red)
    assert_receive {:lander, "b2", {:granted, _}}
  end

  test "ReturnFirst and GraceOnlyDead: a dead holder's row goes back to place 1", ctx do
    opts = Keyword.merge(ctx.opts, hold_grace: 50, resources: %{"slot" => 2})
    s = start_supervised!({Scheduler, opts})
    p1 = held(s, "p1")
    held(s, "p2")

    # b0 asks first, and its lander exits; b1 asks after it, and is granted as b0 has no holder.
    {p0, _} = asker(s, lander("b0"))
    leave(p0)
    {pb, {:ok, {:queued, _}}} = asker(s, lander("b1"))
    ended(ctx, s, "p1", p1)
    assert_receive {:via, ^pb, {:lander, "b1", {:granted, %{lease: lease}}}}
    assert_receive {:cue, %{ids: [^lease]}}

    # b1's lander exits: after the grace its lease is released and its row is at place 1.
    leave(pb)
    assert_receive {:cue, %{ids: [^lease]}}, scaled(2_000)
    assert %{released_by: "hold_grace"} = lease_row(s, lease)
    p3 = held(s, "p3")

    assert {:ok, {:queued, %{place: 2}}} = Scheduler.attach(s, "b0")
    assert {:ok, {:queued, %{place: 1, row: %{front: true}}}} = Scheduler.attach(s, "b1")

    ended(ctx, s, "p3", p3)
    assert_receive {:lander, "b1", {:granted, %{lease: again}}}
    assert %{request_id: "lander:b1:2:2"} = lease_row(s, again)
    refute_received {:lander, "b0", _}
  end

  test "HoldBounded and HolderTold: at hold_ms the lease is released and the holder told", ctx do
    # The test moves the clock, so the hold ends only when the test says, however slow the host.
    {:ok, clock} = Agent.start_link(fn -> 1_000 end)
    opts = Keyword.put(ctx.opts, :clock, fn -> Agent.get(clock, & &1) end)
    s = start_supervised!({Scheduler, opts})
    assert {:ok, {:granted, %{lease: lease}}} = Scheduler.request(s, lander("b1", hold_ms: 50))
    assert {:ok, {:queued, _}} = Scheduler.request(s, lander("b2"))

    Agent.update(clock, &(&1 + 50))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lander, "b1", {:released, :hold_expired}}, scaled(2_000)
    assert %{released_by: "hold_expired"} = lease_row(s, lease)
    assert {:refused, {:no_lander, "b1"}} = Scheduler.attach(s, "b1")
    assert_receive {:lander, "b2", {:granted, _}}
  end

  test "FirstAskedFirst: bisect children keep their parent's place", ctx do
    {:ok, clock} = Agent.start_link(fn -> 1_000 end)
    later = fn -> Agent.update(clock, &(&1 + 10)) end

    s =
      start_supervised!(
        {Scheduler, Keyword.put(ctx.opts, :clock, fn -> Agent.get(clock, & &1) end)}
      )

    assert {:ok, {:granted, %{lease: parent}}} = Scheduler.request(s, lander("b1"))
    later.()
    assert {:ok, {:queued, %{row: b2}}} = Scheduler.request(s, lander("b2"))
    later.()

    assert {:refused, {:no_lander, "nope"}} = Scheduler.request(s, lander("b1.1", from: "nope"))

    assert {:ok, {:queued, %{place: 1, row: half}}} =
             Scheduler.request(s, lander("b1.1", from: "b1"))

    assert half.asked_at == 1_000 and b2.asked_at == 1_010

    # The parent ends `bisected`; a half asked after that takes its time too (new-4).
    assert {:ok, :released} = Scheduler.release(s, parent, outcome: :bisected)
    assert_receive {:lander, "b1.1", {:granted, %{lease: l11}}}
    assert {:ok, {:queued, %{place: 1}}} = Scheduler.request(s, lander("b1.2", from: "b1"))

    assert {:ok, :released} = Scheduler.release(s, l11, outcome: :landed)
    assert_receive {:lander, "b1.2", {:granted, _}}
    refute_received {:lander, "b2", _}
  end

  test "a lander row goes first in its class, outside the modules' rotation", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    p1 = held(s, "p1")
    assert {:queued, _} = Scheduler.request(s, plain("p2"))
    assert {:queued, _} = Scheduler.request(s, plain("h", :heavy))
    assert {:ok, {:queued, %{place: 1}}} = Scheduler.request(s, lander("b1"))

    ended(ctx, s, "p1", p1)
    assert_receive {:lander, "b1", {:granted, _}}
    refute_received {:lease, _, _}
  end

  test "a row stays queued through a stop's drain and is granted at the reopen", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    p1 = held(s, "p1")
    assert {:queued, _} = Scheduler.request(s, plain("p2"))
    assert {:ok, {:queued, _}} = Scheduler.request(s, lander("b1"))

    assert {:ok, %{refused: 1}} = Scheduler.drain(s)
    assert_receive {:lease, "p2", {:refused, {:stopping, nil}}}
    ended(ctx, s, "p1", p1)
    assert {:ok, {:queued, _}} = Scheduler.attach(s, "b1")

    assert {:ok, :open} = Scheduler.reopen(s)
    assert_receive {:lander, "b1", {:granted, _}}
  end

  # F-756, `Schedule.tla`'s ReopenOpens: another connection holds the store's write lock while
  # the drain's child reopens. The grant the reopen's serve owes meets the lock, but the drain
  # is memory alone and ends all the same: the reopen answers open, the next event grants, and
  # requests queue again, with no restart of any part.
  test "a reopen while the store is busy opens the queue, and the next event serves", ctx do
    test = self()
    s = start_supervised!({Scheduler, ctx.opts})
    p1 = held(s, "p1")
    assert {:ok, {:queued, _}} = Scheduler.request(s, lander("b1"))
    assert {:ok, %{refused: 0}} = Scheduler.drain(s)
    ended(ctx, s, "p1", p1)
    assert {:ok, {:queued, _}} = Scheduler.attach(s, "b1")

    {:ok, lock} = await(fn -> CodingAgentFramework.Store.hold(ctx.opts[:db]) end)

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        drain = [scheduler: s, timeout: scaled(30_000), notify: &send(test, &1)]
        start_supervised!({Scheduler.Drain, drain})
        assert_receive {:reopen, {:ok, :open}}, scaled(30_000)
      end)

    assert log =~ "Scheduler skipped a tick"
    refute_received {:lander, "b1", _}

    :ok = CodingAgentFramework.Store.let_go(lock)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lander, "b1", {:granted, _}}, scaled(10_000)
    assert {:queued, _} = Scheduler.request(s, plain("p3"))
  end

  # F-810, `Lander.tla`'s Release as one step: the store refuses the row's write after the
  # lease's release, inside one finish. A trigger on the test's own connection plays that
  # refusal: it aborts the row's update with SQLite's busy text, which `Store` waits out as a
  # held lock. The release goes back with the row: the lease stands, its row `granted`, and no
  # second lander is granted the slot.
  test "a release whose row write meets a busy store leaves the lease and its row", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, {:granted, %{lease: lease}}} = Scheduler.request(s, lander("b1"))
    assert {:ok, {:queued, _}} = Scheduler.request(s, lander("b2"))

    {:ok, db} =
      Store.open(ctx.opts[:db], """
      CREATE TRIGGER cut BEFORE UPDATE OF state ON landers WHEN NEW.state = 'ended'
      BEGIN SELECT RAISE(ABORT, 'database is locked'); END;
      """)

    assert {:unknown, :store_busy} =
             Scheduler.release(s, lease, outcome: :landed, timeout: scaled(10_000))

    assert %{released_at: nil} = lease_row(s, lease)
    assert %{state: "granted", lease: ^lease} = Landers.get(db, "b1")
    refute_received {:lander, "b2", _}

    Store.query(db, "DROP TRIGGER cut", [])
    assert {:ok, :released} = Scheduler.release(s, lease, outcome: :landed)
    assert %{state: "ended", lease: nil} = Landers.get(db, "b1")
    assert_receive {:lander, "b2", {:granted, _}}
  end

  # F-810: another connection holds the store through a holder's DOWN and past its grace. The
  # row's return meets the lock and is skipped whole, so the lease and its row stay as they
  # were; once the lock is gone, the next check returns the row and grants the next lander,
  # and the table never holds two granted rows.
  test "a busy store through a holder's DOWN and its grace, then the next is granted", ctx do
    {:ok, clock} = Agent.start_link(fn -> 1_000 end)
    opts = Keyword.merge(ctx.opts, hold_grace: 50, clock: fn -> Agent.get(clock, & &1) end)
    s = start_supervised!({Scheduler, opts})
    {p1, {:ok, {:granted, %{lease: lease}}}} = asker(s, lander("b1"))
    assert {:ok, {:queued, _}} = Scheduler.request(s, lander("b2"))
    {:ok, lock} = await(fn -> Store.hold(ctx.opts[:db]) end, scaled(10_000))

    log =
      capture_log(fn ->
        leave(p1)

        assert {:ok, _} =
                 await(fn -> if g = state(s).landers["b1"].gone, do: {:ok, g} end, scaled(10_000))

        Agent.update(clock, &(&1 + 50))
        Scheduler.cue(s, %{topic: "jobs:ws"})
        assert %{released_at: nil} = lease_row(s, lease, timeout: scaled(20_000))
      end)

    assert log =~ "Scheduler skipped a tick"
    refute_received {:lander, "b2", _}
    {:ok, db} = Store.open(ctx.opts[:db], "SELECT 1;")
    assert %{state: "granted", lease: ^lease} = Landers.get(db, "b1")

    :ok = Store.let_go(lock)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lander, "b2", {:granted, %{lease: next}}}, scaled(10_000)
    assert %{released_by: "hold_grace"} = lease_row(s, lease)
    assert [%{id: "b2", lease: ^next}] = for(%{state: "granted"} = r <- Landers.live(db), do: r)
    assert %{state: "queued", front: true} = Landers.get(db, "b1")
  end

  # F-810, `Skip.owe/4`: a waiting caller's DOWN comes once. It meets the held lock, so it is
  # owed with its entry still queued. While it is owed, p1's lease frees: the serve refuses p2
  # `caller_gone` (`expire_gone`) and never grants it. The repaid DOWN at `:tick` finds no entry,
  # so the refusal is written once.
  test "a waiting caller's DOWN that meets a busy store is owed, and its caller never granted",
       ctx do
    s = start_supervised!({Scheduler, Keyword.put(ctx.opts, :interval, 60_000)})
    p1 = held(s, "p1")
    {pid, {:queued, _}} = asker(s, plain("p2"))
    {:ok, lock} = await(fn -> Store.hold(ctx.opts[:db]) end, scaled(10_000))

    capture_log(fn ->
      leave(pid)
      assert {:ok, [{:DOWN, _, :process, ^pid, _}]} = await(fn -> owed(s) end, scaled(10_000))
    end)

    :ok = Store.let_go(lock)
    ended(ctx, s, "p1", p1)
    assert {:ok, [_]} = owed(s)
    refused = [%{outcome: "refused", reason: "caller_gone"}]

    assert ^refused =
             for(
               r <- Scheduler.leases(s),
               r.request_id == "p2",
               do: Map.take(r, [:outcome, :reason])
             )

    send(s, :tick)
    assert {:ok, []} = await(fn -> if owed(s) == [], do: {:ok, []} end, scaled(10_000))

    assert ^refused =
             for(
               r <- Scheduler.leases(s),
               r.request_id == "p2",
               do: Map.take(r, [:outcome, :reason])
             )
  end

  # F-810: a serve after a committed release or cancel is a guard of its own. A trigger on the
  # test's own connection aborts the next grant's lease insert with SQLite's busy text, which
  # `Store` waits out as a held lock. The release or cancel answers ok and stands, its lander
  # leaves the Scheduler's memory, and once the trigger is gone the `:serve` timer grants the
  # queued lander, with no cue sent.
  test "a release whose serve meets a busy store stands, and the next is granted after", ctx do
    served_after(ctx, {:ok, :released}, &Scheduler.release(&1, &2, outcome: :landed, timeout: &3))
  end

  test "a cancel whose serve meets a busy store stands, and the next is granted after", ctx do
    served_after(ctx, {:ok, :canceled}, fn s, _lease, t ->
      Scheduler.cancel(s, "b1", timeout: t)
    end)
  end

  defp served_after(ctx, answer, act) do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, {:granted, %{lease: lease}}} = Scheduler.request(s, lander("b1"))
    assert {:ok, {:queued, _}} = Scheduler.request(s, lander("b2"))

    {:ok, db} =
      Store.open(ctx.opts[:db], """
      CREATE TRIGGER cut BEFORE INSERT ON leases WHEN NEW.request_id LIKE 'lander:b2:%'
      BEGIN SELECT RAISE(ABORT, 'database is locked'); END;
      """)

    {got, log} = with_log(fn -> act.(s, lease, scaled(10_000)) end)
    assert got == answer
    assert log =~ "Scheduler skipped a tick"
    assert %{state: "ended", lease: nil} = Landers.get(db, "b1")
    refute Map.has_key?(state(s).landers, "b1")
    refute_received {:lander, "b2", {:granted, _}}

    Store.query(db, "DROP TRIGGER cut", [])
    assert_receive {:lander, "b2", {:granted, _}}, scaled(10_000)
  end

  defp lease_row(s, id, opts),
    do: Enum.find(Scheduler.leases(s, opts), &(&1.id == id))

  defp state(s), do: :sys.get_state(s, scaled(10_000))

  defp owed(s) do
    case Store.Skip.owed(state(s)) do
      [] -> []
      owed -> {:ok, owed}
    end
  end
end
