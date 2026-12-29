defmodule CodingAgentFramework.SchedulerTest do
  @moduledoc """
  The `Scheduler` on a SQLite file in the test's own directory, against `Schedule.tla`: the
  grant within capacity, the one more answer after `queued`, the release by the owner's word,
  the reclaimer after a restart, the classes, the hold, the turns and aging, the four refusals,
  the gates and the telemetry. Owners and gates are stand-ins the test sets.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_call_timeout 30_000
  @subject_drain_timeout 1_000
  @subject_cut_timeout 100
  @subject_unknown_bound 1_000
  @subject_class_wait 3_000
  @subject_caller_wait 2_000
  alias CodingAgentFramework.Scheduler.{Pressure, Queue, Table}

  doctest Scheduler, only: [key: 1]
  doctest Table
  doctest Queue
  doctest Pressure

  setup do
    dir = test_dir()
    # The work rows' owner: key to :live, :ended or :starting (live too) in an Agent.
    {:ok, work} = Agent.start_link(fn -> %{} end)
    {:ok, gates} = Agent.start_link(fn -> %{spent: %{}, level: 0} end)
    test = self()

    opts = [
      db: Path.join(dir, "leases.db"),
      host: "ws",
      resources: %{"seat" => 1, "slot" => 2, "lock" => 1},
      holders: %{"work" => each_key(&owner(work, &1))},
      allowance: fn a -> Agent.get(gates, &Map.get(&1.spent, a, :room)) end,
      notify: &send(test, {:cue, &1}),
      queue_bound: 2,
      max_wait: scaled(60_000)
    ]

    %{opts: opts, work: work, gates: gates}
  end

  defp owner(work, key) do
    case Agent.get(work, &Map.get(&1, key, :starting)) do
      :starting -> :live
      state -> state
    end
  end

  defp start(opts, more \\ []), do: start_supervised!({Scheduler, Keyword.merge(opts, more)})

  defp req(id, class, units, more \\ []) do
    Map.merge(
      %{id: id, class: class, module: "m", account: "a", units: units, holder: {"work", id}},
      Map.new(more)
    )
  end

  defp ended(ctx, s, key) do
    Agent.update(ctx.work, &Map.put(&1, key, :ended))
    Scheduler.cue(s, %{topic: "sessions:ws"})
  end

  test "a grant within capacity, a queued request answered once, idempotent by id", ctx do
    s = start(ctx.opts)
    assert {:ok, %{id: first}} = Scheduler.request(s, req("r1", :delegate, %{"seat" => 1}))
    # Granted at once: the reply is the answer, and no message follows.
    refute_received {:lease, "r1", _}

    assert {:queued, %{id: "r2", position: 1}} =
             Scheduler.request(s, req("r2", :delegate, %{"seat" => 1}))

    # Asked again: the same lease, never a second.
    assert {:ok, %{id: ^first}} = Scheduler.request(s, req("r1", :delegate, %{"seat" => 1}))

    ended(ctx, s, "r1")
    assert_receive {:lease, "r2", {:ok, %{id: second, waited: waited}}}
    assert second > first and waited >= 0
    refute_received {:lease, "r2", _}

    assert [%{id: ^first, released_by: "monitor"}, %{id: ^second, released_at: nil}] =
             Enum.filter(Scheduler.leases(s), &(&1.outcome == "granted"))
  end

  # F-722, F-918: a run is open while its request is queued or its lease held. Work of another
  # holder kind is no run, and another module's is not the agent's.
  test "the open runs are the queued ones and the held ones, and the last one's end", ctx do
    owner = each_key(&owner(ctx.work, &1))
    holders = %{"work" => owner, "run" => owner}
    s = start(ctx.opts, queue_bound: 4, holders: holders)

    run = fn id, module ->
      req(id, :heavy, %{"slot" => 2}, module: module, holder: {"run", id})
    end

    assert {:ok, _} = Scheduler.request(s, req("w", :heavy, %{"slot" => 2}))
    assert {:queued, _} = Scheduler.request(s, req("x", :heavy, %{"slot" => 2}, module: "fix-1"))
    assert {:queued, _} = Scheduler.request(s, run.("run:a", "fix-1"))
    assert {:queued, _} = Scheduler.request(s, run.("run:b", "fix-2"))

    a = %{id: "run:a", module: "fix-1", state: :queued, caller: "run:a"}
    assert Scheduler.open_runs(s, module: "fix-1") == {:ok, %{open: [a], ended: nil}}
    assert {:ok, %{open: [_, _], ended: nil}} = Scheduler.open_runs(s)

    ended(ctx, s, "w")
    assert_receive {:lease, "x", {:ok, _}}
    ended(ctx, s, "x")
    # The queue rotates between modules, so either run may be granted first.
    assert_receive {:lease, first, {:ok, _}} when first in ["run:a", "run:b"]
    [second] = ["run:a", "run:b"] -- [first]
    module = %{"run:a" => "fix-1", "run:b" => "fix-2"}
    open = &Scheduler.open_runs(s, module: module[&1])
    assert {:ok, %{open: [%{id: ^first, state: :held}], ended: nil}} = open.(first)
    assert {:ok, %{open: [%{id: ^second, state: :queued}], ended: nil}} = open.(second)

    ended(ctx, s, first)
    assert_receive {:lease, ^second, {:ok, _}}
    assert %{released_at: at} = Enum.find(Scheduler.leases(s), &(&1.request_id == first))
    assert open.(first) == {:ok, %{open: [], ended: at}}
    assert {:ok, %{open: [%{id: ^second, state: :held}]}} = open.(second)
  end

  test "after a restart the reclaimer releases only ended work; starting work is live", ctx do
    s = start(ctx.opts)
    {:ok, %{id: a}} = Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))
    {:ok, %{id: b}} = Scheduler.request(s, req("b", :heavy, %{"slot" => 1}))
    stop_supervised!(Scheduler)

    Agent.update(ctx.work, &Map.put(&1, "a", :ended))
    s = start(ctx.opts)
    assert_receive {:cue, %{topic: "scheduler:ws", ids: [^a]}}
    rows = Map.new(Scheduler.leases(s), &{&1.id, &1})
    assert %{released_by: "reclaim"} = rows[a]
    # "b" never left `starting`: live, and monitored from now on.
    assert %{released_at: nil} = rows[b]

    ended(ctx, s, "b")
    assert_receive {:cue, %{topic: "scheduler:ws", ids: [^b]}}
    assert %{released_by: "monitor"} = Enum.find(Scheduler.leases(s), &(&1.id == b))
  end

  describe "the sweep (F-442)" do
    setup ctx do
      {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
      opts = Keyword.merge(ctx.opts, clock: fn -> Agent.get(clock, & &1) end)
      %{clock: clock, opts: opts}
    end

    defp at(ctx, ms), do: Agent.update(ctx.clock, &(&1 + ms))
    defp answers(ctx, key, answer), do: Agent.update(ctx.work, &Map.put(&1, key, answer))

    # A cue, then a call: the call is read after the check the cue started.
    defp checked(s) do
      Scheduler.cue(s, %{topic: "sessions:ws"})
      Map.new(Scheduler.leases(s), &{&1.id, &1})
    end

    test "a holder that died with no cue is read gone on the interval", ctx do
      s = start(ctx.opts, interval: 20)
      {:ok, %{id: a}} = Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))
      # The grant's own cue; the next one for this lease is its release.
      assert_receive {:cue, %{topic: "scheduler:ws", ids: [^a]}}

      answers(ctx, "a", :ended)
      assert_receive {:cue, %{topic: "scheduler:ws", ids: [^a]}}
      assert %{released_by: "monitor"} = Enum.find(Scheduler.leases(s), &(&1.id == a))
    end

    # F-706, the field case: a heavy run's lease was granted, its run exited 0, and the lease
    # stayed held for hours with no restart. A busy store met after the grant's commit put the
    # Scheduler's state back to before the call (`Store.Skip.call/2`): the row stays, the call
    # answers `store_busy`, the wrapper asks again under its id and is handed the lease from its
    # row, and no monitor of it is in memory. The busy store is raised from `notify:`, which
    # the grant calls after its write, where the real code reads the store next.
    test "a lease granted with no monitor in memory is swept from its row", ctx do
      {:ok, arm} = Agent.start_link(fn -> :armed end)
      test = self()

      notify = fn cue ->
        if match?(%{ids: [_ | _]}, cue) and Agent.get_and_update(arm, &{&1, :done}) == :armed,
          do: raise(CodingAgentFramework.Store.Busy, waited: 2_001)

        send(test, {:cue, cue})
      end

      s = start(ctx.opts, interval: 20, notify: notify)

      CodingAgentFramework.TestLog.capture_log(fn ->
        assert {:unknown, :store_busy} =
                 Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))
      end)

      # Asked again under its id: handed the lease its row holds, never a second.
      assert {:ok, %{id: a, released_at: nil}} =
               Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))

      # Its run exits; no restart follows. The sweep reads the row, which it found live and
      # monitors from then on, or finds ended now, and releases it either way. Before F-706 no
      # check asked about it, and this wait ran out.
      answers(ctx, "a", :ended)
      assert_receive {:cue, %{topic: "scheduler:ws", ids: [^a]}}, scaled(5_000)
      assert %{released_by: by} = Enum.find(Scheduler.leases(s), &(&1.id == a))
      assert by in ["reclaim", "monitor"]
    end

    test "an owner answering unknown past the bound counts the holder gone, once", ctx do
      s = start(ctx.opts, unknown_bound: @subject_unknown_bound)
      {:ok, %{id: a}} = Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))
      assert_receive {:cue, %{ids: [^a]}}

      # The row's `unknown_since` is written and cued once, at the line's first answer.
      answers(ctx, "a", {:unknown, :ps})
      assert %{released_at: nil} = checked(s)[a]
      assert_received {:cue, %{ids: [^a]}}
      at(ctx, 999)
      assert %{released_at: nil} = checked(s)[a]
      refute_received {:cue, %{ids: [^a]}}

      at(ctx, 1)
      assert %{released_by: "holder_gone", released_at: 1_001_000} = checked(s)[a]
      assert_received {:cue, %{ids: [^a]}}

      # Released once: a later check, and a restart's reclaimer, find nothing to release.
      at(ctx, 5_000)
      assert %{released_at: 1_001_000} = checked(s)[a]
      stop_supervised!(Scheduler)
      s = start(ctx.opts, unknown_bound: @subject_unknown_bound)
      assert %{released_by: "holder_gone", released_at: 1_001_000} = checked(s)[a]
      refute_received {:cue, %{ids: [^a]}}
    end

    test "a restart keeps the line of unknown answers, which is in the row", ctx do
      s = start(ctx.opts, unknown_bound: @subject_unknown_bound)
      {:ok, %{id: a}} = Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))

      answers(ctx, "a", {:unknown, :ps})
      assert %{unknown_since: 1_000_000, released_at: nil} = checked(s)[a]

      # A deploy's restart: the new Scheduler reads the line's first time from the row.
      stop_supervised!(Scheduler)
      at(ctx, 1_000)
      s = start(ctx.opts, unknown_bound: @subject_unknown_bound)
      assert %{released_by: "holder_gone", released_at: 1_001_000} = checked(s)[a]
    end

    test "a live answer ends the line in the row", ctx do
      s = start(ctx.opts, unknown_bound: @subject_unknown_bound)
      {:ok, %{id: a}} = Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))

      answers(ctx, "a", {:unknown, :ps})
      assert %{unknown_since: 1_000_000} = checked(s)[a]
      answers(ctx, "a", :live)
      assert %{unknown_since: nil, released_at: nil} = checked(s)[a]
    end

    test "a fixed answer counts toward no bound, and is logged once", ctx do
      s = start(ctx.opts, unknown_bound: @subject_unknown_bound)
      {:ok, %{id: a}} = Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))

      # A key of another host, as after its name changed in the config: the work may still run.
      answers(ctx, "a", {:unknown, {:not_mine, "old-host:12"}})

      log =
        CodingAgentFramework.TestLog.capture_log(fn ->
          assert %{unknown_since: nil, released_at: nil} = checked(s)[a]
          at(ctx, 5_000)
          assert %{unknown_since: nil, released_at: nil} = checked(s)[a]
        end)

      assert [_once] = Regex.scan(~r/keeps lease #{a}: .*not_mine/, log)
    end

    test "Table.unknown leaves a released row alone", ctx do
      s = start(ctx.opts, unknown_bound: @subject_unknown_bound)
      {:ok, %{id: a}} = Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))
      answers(ctx, "a", :ended)
      assert %{released_by: "monitor"} = checked(s)[a]

      {:ok, db} = Table.open(ctx.opts[:db])
      assert Table.unknown(db, a, 1_000_000) == :already
      assert %{unknown_since: nil} = checked(s)[a]
    end

    test "a live run answering unknown under the bound keeps its lease", ctx do
      s = start(ctx.opts, unknown_bound: @subject_unknown_bound)
      {:ok, %{id: a}} = Scheduler.request(s, req("a", :heavy, %{"slot" => 1}))

      answers(ctx, "a", {:unknown, :ps})
      checked(s)
      at(ctx, 900)
      # One read in the bound says live: the line of unknown answers starts again after it.
      answers(ctx, "a", :live)
      checked(s)
      answers(ctx, "a", {:unknown, :ps})
      at(ctx, 200)
      assert %{released_at: nil} = checked(s)[a]
      at(ctx, 999)
      assert %{released_at: nil} = checked(s)[a]

      # With no bound an unknown answer never releases.
      stop_supervised!(Scheduler)
      s = start(ctx.opts, unknown_bound: nil)
      checked(s)
      at(ctx, 100_000_000)
      assert %{released_at: nil} = checked(s)[a]
    end

    test "a bound that is not a positive integer or nil stops it", ctx do
      Process.flag(:trap_exit, true)

      for bad <- [0, -1, 1.5, :hour] do
        assert {:error, {:bad, :unknown_bound}} =
                 Scheduler.start_link(Keyword.put(ctx.opts, :unknown_bound, bad))
      end
    end
  end

  test "a waiting landing holds the free slot; a higher class goes first", ctx do
    s = start(ctx.opts)
    {:ok, _} = Scheduler.request(s, req("l1", :landing, %{"slot" => 1, "lock" => 1}))
    # The lock is held: l2 waits, and the other slot is held for it.
    {:queued, _} = Scheduler.request(s, req("l2", :landing, %{"slot" => 1, "lock" => 1}))
    {:queued, _} = Scheduler.request(s, req("d", :delegate, %{"slot" => 1}))

    ended(ctx, s, "l1")
    assert_receive {:lease, "l2", {:ok, _}}
    refute_received {:lease, "d", _}

    ended(ctx, s, "l2")
    assert_receive {:lease, "d", {:ok, _}}
  end

  test "inside a class the modules take turns, and an aged request goes first", ctx do
    s = start(ctx.opts, queue_bound: 4, age: nil)
    {:ok, _} = Scheduler.request(s, req("hold", :delegate, %{"seat" => 1}))

    for id <- ~w(x1 x2),
        do: {:queued, _} = Scheduler.request(s, req(id, :delegate, %{"seat" => 1}, module: "x"))

    {:queued, _} = Scheduler.request(s, req("y1", :delegate, %{"seat" => 1}, module: "y"))

    for {done, next} <- [{"hold", "x1"}, {"x1", "y1"}, {"y1", "x2"}] do
      ended(ctx, s, done)
      assert_receive {:lease, ^next, {:ok, _}}
    end

    entry = fn seq, at, module ->
      %{seq: seq, asked_at: at, req: %{class: :delegate, module: module, units: %{"seat" => 1}}}
    end

    [old, young] = [entry.(1, 0, "x"), entry.(2, 900, "y")]
    yes = fn _ -> nil end
    # The rotation would serve "y" after "x"; "x"'s request has waited past the age.
    assert {:grant, ^old, _} =
             Queue.next([old, young], %{delegate: "x"}, %{}, %{"seat" => 1}, yes, 1_000, 500)

    assert {:grant, ^young, _} =
             Queue.next([old, young], %{delegate: "x"}, %{}, %{"seat" => 1}, yes, 1_000, nil)
  end

  test "the four refusals, each final, holding nothing, and counted", ctx do
    events = [
      [:coding_agent_framework, :scheduler, :refusal],
      [:coding_agent_framework, :scheduler, :grant]
    ]

    # Handlers are global: other tests' events reach this one too, so each assert names its own.
    handler = "refusals-#{inspect(self())}"
    :telemetry.attach_many(handler, events, &__MODULE__.handle_event/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    s = start(ctx.opts, max_wait: %{main: 60_000, landing: 60_000, delegate: 60_000, heavy: 50})
    Agent.update(ctx.gates, &put_in(&1.spent["spent"], {:spent, 1_900_000_000_000}))

    assert {:refused, {:allowance, 1_900_000_000_000}} =
             Scheduler.request(s, req("s", :delegate, %{"seat" => 1}, account: "spent"))

    {:ok, _} = Scheduler.request(s, req("b1", :delegate, %{"seat" => 1}))
    {:queued, _} = Scheduler.request(s, req("b2", :delegate, %{"seat" => 1}, account: "late"))
    {:queued, _} = Scheduler.request(s, req("b3", :delegate, %{"seat" => 1}))

    assert {:refused, {:queue_full, _}} =
             Scheduler.request(s, req("b4", :delegate, %{"seat" => 1}))

    {:ok, _} = Scheduler.request(s, req("h1", :heavy, %{"slot" => 2}))
    {:queued, _} = Scheduler.request(s, req("h2", :heavy, %{"slot" => 1}))
    assert_receive {:lease, "h2", {:refused, {:deadline, _}}}

    # A queued request whose account runs out of room is refused then.
    Agent.update(ctx.gates, &put_in(&1.spent["late"], {:spent, 1_900_000_000_000}))
    Scheduler.cue(s, %{topic: "usage:ws:late"})
    assert_receive {:lease, "b2", {:refused, {:allowance, 1_900_000_000_000}}}

    refused = for %{outcome: "refused"} = r <- Scheduler.leases(s), do: {r.request_id, r.reason}

    assert Enum.sort(refused) ==
             Enum.sort([
               {"s", "allowance"},
               {"b4", "queue_full"},
               {"h2", "deadline"},
               {"b2", "allowance"}
             ])

    # None of them holds a lease.
    assert Enum.all?(
             ~w(s h2 h3 h4 b2),
             &(Table.lease(Table.open(ctx.opts[:db]) |> elem(1), &1) == nil)
           )

    assert_receive {:telemetry, [_, _, :refusal], %{count: 1},
                    %{reason: :allowance, class: :delegate}}

    assert_receive {:telemetry, [_, _, :grant], %{wait: _}, %{class: :heavy, module: "m"}}
  end

  # A Scheduler whose pressure is the level in `gates`, read every 5 ms and taken at once, and a
  # function that sets the level and returns once it is folded.
  defp leveled(ctx, more \\ []) do
    test = self()

    read = fn ->
      send(test, :read)

      case Agent.get(ctx.gates, & &1.level) do
        :unread -> {:unknown, {:level, "3"}}
        n -> {:ok, n}
      end
    end

    pressure = [source: {:level, read}, name: "kernel", interval: 5, window: 0]
    s = start(ctx.opts, [pressure: pressure] ++ more)

    set = fn level ->
      Agent.update(ctx.gates, &%{&1 | level: level})
      # Two reads after the change: the level is folded.
      flush_reads()
      assert_receive :read
      assert_receive :read
    end

    {s, set}
  end

  test "pressure: severe admits only a person's main session; high bars heavy runs", ctx do
    {s, set} =
      leveled(ctx, max_wait: %{main: 60_000, landing: 60_000, delegate: 50, heavy: 60_000})

    set.(4)
    assert %{level: :severe, source: "kernel", at: at, unread: nil} = Scheduler.pressure(s)
    assert is_integer(at)
    # Each change of the level is cued once.
    assert_received {:cue, %{topic: "scheduler:ws", pressure: :severe}}

    assert %{reading: %{file: :level, line: :level, share: 4, threshold: 4}} =
             Scheduler.pressure(s)

    # The kernel's level alone, held to each threshold (F-300).
    assert %{
             shares: [
               %{file: :level, share: 4, threshold: 4, asks: :severe},
               %{file: :level, share: 4, threshold: 2, asks: :high}
             ]
           } = Scheduler.pressure(s)

    # Barred, the request queues and says why (F-276).
    assert {:queued, %{position: 1, barred: {:pressure, :severe, %{share: 4}}}} =
             Scheduler.request(s, req("b", :delegate, %{"seat" => 1}))

    # At its deadline, still barred, the refusal names the reading that set the level, in the
    # answer and in the row. Samples go on every 5 ms, so the reading is the latest.
    assert_receive {:lease, "b", {:refused, {{:pressure, :severe, reading}, _}}}
    assert %{file: :level, share: 4, threshold: 4, at: read_at} = reading
    assert read_at >= at
    assert [%{reason: row}] = for(%{request_id: "b"} = r <- Scheduler.leases(s), do: r)

    assert {:ok, ["pressure", "severe", %{"file" => "level", "share" => 4, "at" => ^read_at}]} =
             JSON.decode(row)

    assert {:ok, _} = Scheduler.request(s, req("main", :main, %{"seat" => 1}))

    set.(2)
    assert %{level: :high} = Scheduler.pressure(s)
    assert_received {:cue, %{topic: "scheduler:ws", pressure: :high}}
    refute_received {:cue, %{pressure: _}}

    assert {:queued, %{barred: {:pressure, :high, %{threshold: 2}}}} =
             Scheduler.request(s, req("h", :heavy, %{"slot" => 1}))

    assert {:ok, _} = Scheduler.request(s, req("l", :landing, %{"slot" => 1, "lock" => 1}))

    # A value nobody knows changes nothing and is named, never read as ok.
    set.(:unread)
    assert %{level: :high, unread: {:level, "3"}} = Scheduler.pressure(s)
    refute_received {:cue, %{pressure: _}}
  end

  test "a barred request waits, keeps its place against a later one, and is granted once pressure eases",
       ctx do
    {s, set} = leveled(ctx)
    {:ok, _} = Scheduler.request(s, req("x", :heavy, %{"slot" => 2}))

    set.(2)

    assert {:queued, %{position: 1, barred: {:pressure, :high, _}}} =
             Scheduler.request(s, req("h1", :heavy, %{"slot" => 2}))

    # Pressure eases while the slots are still held; a later request queues behind h1.
    set.(0)

    assert {:queued, %{position: 2, barred: nil}} =
             Scheduler.request(s, req("h2", :heavy, %{"slot" => 2}))

    ended(ctx, s, "x")
    assert_receive {:lease, "h1", {:ok, _}}
    refute_received {:lease, "h2", _}

    ended(ctx, s, "h1")
    assert_receive {:lease, "h2", {:ok, _}}
  end

  test "a barred request whose caller dies is refused caller_gone, and its place frees", ctx do
    {s, set} = leveled(ctx)
    set.(2)

    {pid, ref} =
      spawn_monitor(fn ->
        {:queued, %{barred: {:pressure, :high, _}}} =
          Scheduler.request(s, req("gone", :heavy, %{"slot" => 1}))
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert_receive {:cue, %{topic: "scheduler:ws", ids: [id]}}

    assert %{request_id: "gone", outcome: "refused", reason: "caller_gone"} =
             Enum.find(Scheduler.leases(s), &(&1.id == id))

    assert {:queued, %{position: 1}} = Scheduler.request(s, req("next", :heavy, %{"slot" => 1}))
    set.(0)
    assert_receive {:lease, "next", {:ok, _}}
    assert Table.lease(elem(Table.open(ctx.opts[:db]), 1), "gone") == nil
  end

  test "a request past its deadline is never granted, though its timer has not fired", ctx do
    s = start(ctx.opts, max_wait: @subject_class_wait)
    {:ok, _} = Scheduler.request(s, req("x", :delegate, %{"seat" => 1}))

    # One carries its caller's wait, one only its class's.
    {:queued, _} =
      Scheduler.request(s, req("late", :delegate, %{"seat" => 1}, wait: @subject_caller_wait))

    {:queued, _} = Scheduler.request(s, req("slow", :delegate, %{"seat" => 1}))

    # The seat frees while the Scheduler is held; it reads that cue only once the timers are in
    # its mailbox behind it, so the grant's own check is what refuses them. Every request has a
    # timer, the granted "x"'s too: three, the last "slow"'s.
    :sys.suspend(s)
    ended(ctx, s, "x")

    {:ok, _} =
      await(
        fn ->
          {:messages, m} = Process.info(s, :messages)
          if Enum.count(m, &match?({:deadline, _}, &1)) == 3, do: {:ok, m}, else: {:no, m}
        end,
        scaled(10_000)
      )

    :sys.resume(s)
    assert_receive {:lease, "late", {:refused, {:caller_gone, _}}}
    assert_receive {:lease, "slow", {:refused, {:deadline, _}}}

    db = elem(Table.open(ctx.opts[:db]), 1)
    assert Table.lease(db, "late") == nil and Table.lease(db, "slow") == nil
    assert {:ok, _} = Scheduler.request(s, req("fresh", :delegate, %{"seat" => 1}))
  end

  test "a request names declared resources and a holder", ctx do
    s = start(ctx.opts)

    assert {:refused, {:unknown_resource, "gpu"}} =
             Scheduler.request(s, req("x", :heavy, %{"gpu" => 1}))

    assert {:refused, {:bad, :class}} = Scheduler.request(s, req("x", :urgent, %{"seat" => 1}))
    # F-552: the old class `builder` has no alias.
    assert {:refused, {:bad, :class}} = Scheduler.request(s, req("x", :builder, %{"seat" => 1}))
    assert {:refused, {:bad, :request}} = Scheduler.request(s, %{id: "x"})

    assert {:refused, {:bad, :wait}} =
             Scheduler.request(s, req("x", :heavy, %{"seat" => 1}, wait: 0))
  end

  # HostSlots.tla (F-292): the workstation's one slot and another host's two.
  defp hosted(ctx, more \\ []) do
    resources = %{"seat" => 1, "slot" => 1, {"slot", "mac"} => 2, "lock" => 1}
    start(ctx.opts, [resources: resources] ++ more)
  end

  defp on(host, id, units \\ %{"slot" => 1}),
    do: req(id, :heavy, units, where: %{host: host})

  test "CapacityHolds, OwnHost: two heavy runs on a two-slot host run while a third queues, and the workstation's slot is its own",
       ctx do
    s = hosted(ctx)
    assert {:ok, %{units: %{"slot@mac" => 1}}} = Scheduler.request(s, on("mac", "m1"))
    assert {:ok, %{units: %{"slot@mac" => 1}}} = Scheduler.request(s, on("mac", "m2"))
    assert {:queued, %{position: 1}} = Scheduler.request(s, on("mac", "m3"))

    # HostUnaffected: the other host's runs hold none of the workstation's slot.
    assert {:ok, %{units: %{"slot" => 1}}} =
             Scheduler.request(s, req("w1", :heavy, %{"slot" => 1}))

    assert {:queued, _} = Scheduler.request(s, on("ws", "w2"))

    # A slot freed on the workstation goes to its own queue, not to the other host's.
    ended(ctx, s, "w1")
    assert_receive {:lease, "w2", {:ok, %{units: %{"slot" => 1}}}}
    refute_received {:lease, "m3", _}

    ended(ctx, s, "m1")
    assert_receive {:lease, "m3", {:ok, %{units: %{"slot@mac" => 1}}}}
    refute_received {:lease, "w2", _}

    # A landing there takes that host's slot and the shared lock in one lease.
    ended(ctx, s, "m2")
    landing = req("l", :landing, %{"slot" => 1, "lock" => 1}, where: %{host: "mac"})
    assert {:ok, %{units: %{"slot@mac" => 1, "lock" => 1}}} = Scheduler.request(s, landing)
  end

  test "a request on another host never falls back on the workstation's resources", ctx do
    s = hosted(ctx)

    assert {:refused, {:unknown_host, "pi"}} =
             Scheduler.request(s, on("pi", "p1", %{"lock" => 1}))

    assert {:refused, {:unknown_resource, {"slot", "pi"}}} =
             Scheduler.request(s, on("pi", "p2"))

    assert {:refused, {:bad, :where}} =
             Scheduler.request(s, req("x", :heavy, %{"slot" => 1}, where: %{}))

    assert {:refused, {:bad, :units}} = Scheduler.request(s, on("ws", "x", %{"slot@mac" => 1}))
    assert Scheduler.leases(s) == []

    Process.flag(:trap_exit, true)

    assert {:error, {:bad, :resources}} =
             Scheduler.start_link(Keyword.put(ctx.opts, :resources, %{"a@b" => 1}))
  end

  test "pressure is the workstation's: it bars no heavy run on another host", ctx do
    {s, set} = leveled(ctx, resources: %{"slot" => 1, {"slot", "mac"} => 2})
    set.(2)
    assert %{level: :high} = Scheduler.pressure(s)
    assert {:ok, _} = Scheduler.request(s, on("mac", "m1"))
    assert {:queued, %{barred: {:pressure, :high, _}}} = Scheduler.request(s, on("ws", "w1"))
  end

  # F-300: the numbers behind the level, at ok too, from the sample it already took.
  test "pressure at ok answers each line's share and threshold, and another host's as unread",
       ctx do
    dir = test_dir()
    line = "some avg10=0.00 avg60=0.00 avg300=0.00 total=100\n"
    full = "full avg10=0.00 avg60=0.00 avg300=0.00 total=7\n"
    File.write!(Path.join(dir, "cpu"), line)
    File.write!(Path.join(dir, "memory"), line <> full)
    File.write!(Path.join(dir, "io"), line <> full)
    # Free memory from the test's own file: without `meminfo:` a `:psi` source reads the
    # host's `/proc/meminfo`, which another host may not have (F-703).
    meminfo = Path.join(dir, "meminfo")
    File.write!(meminfo, "MemTotal: 1000 kB\nMemAvailable: 600 kB\n")

    s =
      start(ctx.opts,
        pressure: [source: :psi, dir: dir, meminfo: meminfo, interval: 5],
        resources: %{"seat" => 1, {"slot", "mac"} => 2}
      )

    # The first sample only starts a span; the answer has shares once a second one was read.
    {:ok, p} =
      await(
        fn ->
          case Scheduler.pressure(s) do
            %{shares: [_ | _]} = p -> {:ok, p}
            p -> {:no, p}
          end
        end,
        scaled(20_000)
      )

    assert %{level: :ok, reading: nil, source: :psi, unread: nil, at: at} = p
    assert is_integer(at)
    assert %{share: 0.6, available: 600, total: 1000} = p.free

    assert [
             %{file: :memory, line: :full, share: +0.0, threshold: 0.01, asks: :severe},
             %{file: :cpu, line: :some, share: +0.0, threshold: 0.25, asks: :high},
             %{file: :memory, line: :some, share: +0.0, threshold: 0.10, asks: :high},
             %{file: :io, line: :some, share: +0.0, threshold: 0.20, asks: :high}
           ] = p.shares

    assert p.hosts == %{
             "mac" => %{
               level: :ok,
               reading: nil,
               source: :none,
               at: nil,
               unread: :not_sampled,
               shares: nil,
               aged: nil,
               free: nil
             }
           }
  end

  # F-1027: `/proc/pressure/memory` counts another program's group at its own limit.
  test "a stall outside the group its runs are in bars nothing, one inside it does", ctx do
    dir = test_dir()
    own = Path.join(dir, "own.pressure")

    # Renamed into place, so a sample never reads half a file and loses the growth.
    write = fn path, total ->
      File.write!(path <> ".new", "some total=#{total}\nfull total=#{total}\n")
      File.rename!(path <> ".new", path)
    end

    for f <- ~w(cpu memory io), do: write.(Path.join(dir, f), 0)
    write.(own, 0)
    meminfo = Path.join(dir, "meminfo")
    File.write!(meminfo, "MemTotal: 1000 kB\nMemAvailable: 900 kB\n")

    # The window never ends here, so a level once taken stays to be seen.
    s =
      start(ctx.opts,
        pressure: [
          source: :psi,
          dir: dir,
          files: %{memory: own},
          meminfo: meminfo,
          interval: 5,
          window: 86_400_000
        ]
      )

    sampled = fn after_ms ->
      await(fn ->
        case Scheduler.pressure(s) do
          %{shares: [_ | _], at: at} = p when at > after_ms -> {:ok, p}
          p -> {:no, p}
        end
      end)
    end

    {:ok, %{level: :ok}} = sampled.(0)
    write.(Path.join(dir, "memory"), 900_000_000_000)
    {:ok, %{at: at}} = sampled.(System.os_time(:millisecond))
    assert {:ok, %{level: :ok, unread: nil}} = sampled.(at)
    assert {:ok, _} = Scheduler.request(s, req("h1", :heavy, %{"slot" => 1}))

    write.(own, 900_000_000_000)

    {:ok, p} =
      await(fn ->
        case Scheduler.pressure(s) do
          %{level: :severe} = p -> {:ok, p}
          p -> {:no, p}
        end
      end)

    assert %{file: :memory, line: :full} = p.reading
    assert {:queued, _} = Scheduler.request(s, req("d1", :delegate, %{"seat" => 1}))
  end

  test "`files:` out of shape stops the start", ctx do
    Process.flag(:trap_exit, true)

    for bad <- [%{swap: "/x"}, %{memory: nil}, %{memory: "own"}, ["/x"]] do
      assert {:error, {:bad, :pressure}} =
               Scheduler.start_link(Keyword.put(ctx.opts, :pressure, source: :psi, files: bad))
    end
  end

  test "each queue's length: a full resource with two waiting reads 2, the others 0", ctx do
    s = start(ctx.opts)
    assert Scheduler.waiting(s) == %{"seat" => 0, "slot" => 0, "lock" => 0}

    {:ok, _} = Scheduler.request(s, req("x", :delegate, %{"seat" => 1}))
    {:queued, _} = Scheduler.request(s, req("w1", :delegate, %{"seat" => 1}))
    {:queued, _} = Scheduler.request(s, req("w2", :delegate, %{"seat" => 1}))
    assert Scheduler.waiting(s) == %{"seat" => 2, "slot" => 0, "lock" => 0}

    ended(ctx, s, "x")
    assert_receive {:lease, "w1", {:ok, _}}
    assert %{"seat" => 1} = Scheduler.waiting(s)
  end

  test "pressure from stall times: deltas of total, severe at once, down after a quiet window" do
    dir = test_dir()

    write = fn cpu, full ->
      File.write!(Path.join(dir, "cpu"), "some avg10=0 avg60=0 avg300=0 total=#{cpu}\n")
      mem = "some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=#{full}\n"
      File.write!(Path.join(dir, "memory"), mem)
      File.write!(Path.join(dir, "io"), mem)
    end

    step = fn p, at ->
      {:ok, sample} = Pressure.psi(dir)
      Pressure.step(p, sample, at)
    end

    write.(0, 0)
    p = step.(Pressure.new(window: 2_000), 0)
    write.(0, 20_000)
    p = step.(p, 1_000)
    assert p.level == :severe
    write.(0, 20_000)
    p = step.(p, 2_000)
    assert p.level == :severe
    p = step.(p, 4_000)
    assert p.level == :ok
    assert {:unknown, {:psi, :cpu, :enoent}} = Pressure.psi(Path.join(dir, "none"))
  end

  # A sample as `Pressure.psi/1` reads it: each line's cumulative `total` in µs.
  defp psi(cpu, mem_full, mem_some \\ 0) do
    {:psi,
     %{
       cpu: %{some: cpu, full: 0},
       memory: %{some: mem_some, full: mem_full},
       io: %{some: 0, full: 0}
     }}
  end

  test "memory full: background growth reads ok, a stall over the threshold severe, the app's own threshold first" do
    # 30 µs in a 2 s span, the most the workstation's background grew `full` by (F-273).
    p = Pressure.new() |> Pressure.step(psi(0, 0), 0) |> Pressure.step(psi(0, 30), 2_000)
    assert %{level: :ok, reading: nil} = p

    # 2% of the span is past the default 1%.
    p = Pressure.step(p, psi(0, 40_030), 4_000)
    assert %{level: :severe, reading: %{file: :memory, line: :full, threshold: 0.01} = r} = p
    assert_in_delta r.share, 0.02, 1.0e-9
    assert r.at == 4_000

    # The app's threshold is read over the default: 2% is under its 5%, 6% over it.
    app = Pressure.new(full: 0.05) |> Pressure.step(psi(0, 0), 0)
    assert %{level: :ok} = Pressure.step(app, psi(0, 40_000), 2_000)

    assert %{level: :severe, reading: %{threshold: 0.05}} =
             Pressure.step(app, psi(0, 120_000), 2_000)
  end

  test "a first sample, a span of 0, a counter that went back and a clock set back read nothing" do
    # A first sample only starts a span, whatever its totals.
    p = Pressure.step(Pressure.new(), psi(0, 999_999_999), 10_000)
    assert %{level: :ok, at: 10_000} = p

    # A span of 0 ms, and a clock set back, start the next span from this sample.
    p = Pressure.step(p, psi(0, 999_999_999 + 5_000), 10_000)
    assert %{level: :ok, at: 10_000} = p
    p = Pressure.step(p, psi(0, 999_999_999 + 9_000), 1_000)
    assert %{level: :ok, at: 1_000} = p

    # So the growth before the clock went back is never divided by a span of 1 ms.
    p = Pressure.step(p, psi(0, 999_999_999 + 9_000), 10_001)
    assert %{level: :ok} = p

    # A counter that went back (a reboot) reads 0.
    p = Pressure.step(p, psi(0, 3), 12_001)
    assert %{level: :ok} = p
  end

  test "samples that flip between ok and high take severe down to high after a quiet window" do
    p = Pressure.new(window: 4_000) |> Pressure.step(psi(0, 0), 0)
    p = Pressure.step(p, psi(0, 100_000), 2_000)
    assert p.level == :severe

    # cpu `some` 40% of a span asks for high, 10% for ok, in turn: neither holds a window alone.
    {p, _} =
      Enum.reduce(1..4, {p, 0}, fn i, {p, cpu} ->
        cpu = cpu + if(rem(i, 2) == 1, do: 800_000, else: 200_000)
        {Pressure.step(p, psi(cpu, 100_000), 2_000 + i * 2_000), cpu}
      end)

    assert %{level: :high, reading: %{file: :cpu, line: :some, threshold: 0.25}} = p
  end

  # An owner that counts its asks, and holds the `Scheduler` in the first ask after `block/1`
  # until the test sends `:go` to the pid it is told of.
  defp counting_owner(test) do
    asks = :counters.new(1, [])
    {:ok, gate} = Agent.start_link(fn -> :open end)

    owner = fn _key ->
      :counters.add(asks, 1, 1)

      if Agent.get_and_update(gate, &{&1, :open}) == :block do
        send(test, {:held, self()})
        receive do: (:go -> :ok)
      end

      :live
    end

    {owner, asks, fn -> Agent.update(gate, fn _ -> :block end) end}
  end

  test "cues queued while a check runs are answered by one more check, not one each (F-299)",
       ctx do
    {owner, asks, block} = counting_owner(self())
    s = start(ctx.opts, holders: %{"work" => each_key(owner)}, resources: %{"seat" => 3})
    for id <- ~w(a b c), do: {:ok, _} = Scheduler.request(s, req(id, :delegate, %{"seat" => 1}))
    Scheduler.leases(s)
    before = :counters.get(asks, 1)

    block.()
    Scheduler.cue(s, %{topic: "sessions:ws"})
    assert_receive {:held, scheduler}
    for _ <- 1..20, do: Scheduler.cue(s, %{topic: "sessions:ws"})
    send(scheduler, :go)
    Scheduler.leases(s)

    # The held check asks the three owners, and the twenty cues behind it one check more.
    assert :counters.get(asks, 1) - before == 2 * 3
  end

  # A scheduler with one lease granted and its check held by a stand-in owner, so calls wait in
  # its mailbox until the test sends `:go` to the returned pid.
  defp held(ctx) do
    {owner, _asks, block} = counting_owner(self())
    s = start(ctx.opts, holders: %{"work" => each_key(owner)}, resources: %{"seat" => 2})
    {:ok, %{id: a}} = Scheduler.request(s, req("a", :delegate, %{"seat" => 1}))
    assert_receive {:cue, %{topic: "scheduler:ws", ids: [^a]}}

    block.()
    Scheduler.cue(s, %{topic: "sessions:ws"})
    assert_receive {:held, scheduler}
    {s, scheduler}
  end

  test "a request read after its caller's bound is refused caller_gone, with no row (F-306)",
       ctx do
    # F-299's new-1: a call waits in the mailbox past its caller's bound. Its caller was
    # answered unknown; the call carries that bound, so it is refused when read, not granted.
    {s, scheduler} = held(ctx)
    late = req("late", :delegate, %{"seat" => 1})
    assert {:unknown, {:timeout, 50}} = Scheduler.request(s, late, timeout: 50)
    send(scheduler, :go)

    # `leases/1` is read after the late call, so the late call has been read by then.
    assert [%{request_id: "a", outcome: "granted"}] = Scheduler.leases(s)
    refute_received {:lease, "late", _}
    refute_received {:cue, %{topic: "scheduler:ws", ids: [_]}}

    # The seat stayed free: the next request takes it at once.
    assert {:ok, %{request_id: "next"}} =
             Scheduler.request(s, req("next", :delegate, %{"seat" => 1}))
  end

  test "a request's wait runs from its ask, not from its read (F-874)", ctx do
    {s, scheduler} = held(ctx)
    req = Map.put(req("late", :delegate, %{"seat" => 1}), :wait, 300)
    call = Task.async(fn -> Scheduler.request(s, req, timeout: scaled(60_000)) end)

    # Its call is in the mailbox, and its own wait has passed while its caller waits on.
    unread = fn ->
      {:messages, calls} = Process.info(scheduler, :messages)
      asked = for {:"$gen_call", _, {:request, _, _, {asked, _by}}} <- calls, do: asked
      now = System.monotonic_time(:millisecond)
      if match?([at] when now - at > 300, asked), do: {:ok, :passed}, else: {:waiting, asked}
    end

    assert {:ok, :passed} = await(unread, scaled(10_000))
    send(scheduler, :go)
    assert {:refused, {:caller_gone, _at}} = Task.await(call, scaled(10_000))

    # The seat was free all along: nothing was granted, and the next request takes it.
    refute Enum.any?(Scheduler.leases(s), &(&1.request_id == "late" and &1.outcome == "granted"))

    assert {:ok, %{request_id: "next"}} =
             Scheduler.request(s, req("next", :delegate, %{"seat" => 1}))
  end

  test "a late refusal its caller still reads is the unknown its timer gives (F-832)", ctx do
    # The refusal of a call read past its bound, come before the caller's own timer fired.
    late = fn answer ->
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:request, _req, _pid, _by}} -> GenServer.reply(from, answer)
        end
      end)
    end

    ask =
      &Scheduler.request(late.(&1), req("late", :delegate, %{"seat" => 1}),
        timeout: @subject_call_timeout
      )

    assert {:unknown, {:timeout, 30_000}} = ask.({:refused, :caller_gone})

    # A wait that passed in the queue names its time and stays a refusal.
    assert {:refused, {:caller_gone, 5}} = ask.({:refused, {:caller_gone, 5}})

    s = start(ctx.opts)
    assert {:ok, _lease} = Scheduler.request(s, req("next", :delegate, %{"seat" => 1}))
  end

  test "a request read within its caller's bound is granted, or queued, as before (F-306)",
       ctx do
    {s, scheduler} = held(ctx)
    test = self()

    ask = fn id, class, seats ->
      Task.async(fn ->
        send(test, {:asking, id})
        Scheduler.request(s, req(id, class, %{"seat" => seats}), timeout: scaled(30_000))
      end)
    end

    # The heavy run needs both seats, so it queues whichever call is read first.
    granted = ask.("in-time", :delegate, 1)
    queued = ask.("queued", :heavy, 2)
    assert_receive {:asking, "in-time"}
    assert_receive {:asking, "queued"}
    send(scheduler, :go)

    assert {:ok, %{request_id: "in-time"}} = Task.await(granted, scaled(30_000))
    assert {:queued, %{id: "queued"}} = Task.await(queued, scaled(30_000))
    # The queued request's task has ended, so its caller is gone and it is refused later; only
    # the two read in time hold leases.
    granted = Enum.filter(Scheduler.leases(s), &(&1.outcome == "granted"))
    assert ~w(a in-time) == Enum.map(granted, & &1.request_id)
  end

  # F-340, `Schedule.tla`'s DrainStarts: a stop's drain refuses what waits, and nothing new
  # queues until it reopens; a lease granted before is untouched.
  test "a stop's drain refuses each queued request stopping, and nothing queues until reopen",
       ctx do
    s = start(ctx.opts)
    assert {:ok, %{id: first}} = Scheduler.request(s, req("r1", :delegate, %{"seat" => 1}))
    assert {:queued, %{id: "r2"}} = Scheduler.request(s, req("r2", :delegate, %{"seat" => 1}))

    assert {:ok, %{refused: 1}} = Scheduler.drain(s)
    assert_receive {:lease, "r2", {:refused, {:stopping, nil}}}

    assert [%{outcome: "refused", reason: "stopping", retry_at: nil}] =
             Enum.filter(Scheduler.leases(s), &(&1.request_id == "r2"))

    # Draining: a new request is refused at once, one that would be granted too; a lease asked
    # again is still its own.
    assert {:refused, {:stopping, nil}} =
             Scheduler.request(s, req("r3", :heavy, %{"slot" => 1}))

    assert {:ok, %{id: ^first, released_at: nil}} =
             Scheduler.request(s, req("r1", :delegate, %{"seat" => 1}))

    assert %{"seat" => 0} = Scheduler.waiting(s)
    assert {:ok, %{refused: 0}} = Scheduler.drain(s)

    assert {:ok, :open} = Scheduler.reopen(s)
    assert {:queued, %{id: "r4"}} = Scheduler.request(s, req("r4", :delegate, %{"seat" => 1}))
    refute_received {:lease, "r2", _}
  end

  test "the drain's child drains when its supervisor stops it, and reopens when it starts",
       ctx do
    s = start(ctx.opts)
    start_supervised!({Scheduler.Drain, scheduler: s, timeout: @subject_drain_timeout})
    {:ok, _} = Scheduler.request(s, req("r1", :delegate, %{"seat" => 1}))
    assert {:queued, _} = Scheduler.request(s, req("r2", :delegate, %{"seat" => 1}))

    :ok = stop_supervised(Scheduler.Drain)
    assert_receive {:lease, "r2", {:refused, {:stopping, nil}}}

    assert {:refused, {:stopping, nil}} =
             Scheduler.request(s, req("r3", :delegate, %{"seat" => 1}))

    test = self()

    start_supervised!(
      {Scheduler.Drain, scheduler: s, timeout: @subject_drain_timeout, notify: &send(test, &1)}
    )

    assert_receive {:reopen, {:ok, :open}}, scaled(5_000)
    assert {:queued, _} = Scheduler.request(s, req("r4", :delegate, %{"seat" => 1}))
  end

  # F-721: at a start under load the `Scheduler`'s first check asks each lease's owner, and the
  # drain's reopen waits behind it. The drain's child starts anyway, and the tree with it: its
  # reopen runs after its start, a caller meanwhile reads an explicit timeout, and once the
  # check ends the `Scheduler` answers and the reopen has run.
  test "the drain's child starts while its Scheduler's first check outlasts the reopen's bound",
       ctx do
    test = self()
    first = start(ctx.opts)
    {:ok, _} = Scheduler.request(first, req("held", :delegate, %{"seat" => 1}))
    :ok = stop_supervised(Scheduler)

    # Only the first ask stalls: the check asks a reclaimed live lease again as monitored.
    {:ok, gate} = Agent.start_link(fn -> :stall end)

    stalled = fn key ->
      case Agent.get_and_update(gate, &{&1, :pass}) do
        :pass ->
          :live

        :stall ->
          send(test, {:asked, key, self()})

          receive do
            :go -> :live
          after
            10_000 -> :live
          end
      end
    end

    s = start(ctx.opts, holders: %{"work" => each_key(stalled)})
    assert_receive {:asked, "held", ^s}, scaled(5_000)

    drain =
      start_supervised!(
        {Scheduler.Drain, scheduler: s, timeout: @subject_cut_timeout, notify: &send(test, &1)}
      )

    assert_receive {:reopen, {:unknown, {:timeout, 100}}}, scaled(5_000)
    assert Process.alive?(drain)

    assert {:unknown, {:timeout, 100}} =
             Scheduler.request(s, req("r1", :delegate, %{"seat" => 1}),
               timeout: @subject_cut_timeout
             )

    send(s, :go)
    # The late ask is answered `caller_gone` and writes no row; a new one queues behind "held".
    assert {:queued, %{id: "r2"}} = Scheduler.request(s, req("r2", :delegate, %{"seat" => 1}))
    assert [] = Enum.filter(Scheduler.leases(s), &(&1.request_id == "r1"))
  end

  # F-412, `Schedule.tla`'s Place and KeepsOrder: a request asked again after a stop carries
  # its first ask's time, and goes before its module's requests first asked after it, though
  # it came later.
  test "a request asked with its first ask's time keeps its place in its module", ctx do
    s = start(ctx.opts)
    {:ok, _} = Scheduler.request(s, req("held", :delegate, %{"seat" => 1}))
    first = System.os_time(:millisecond) - 10_000
    assert {:queued, %{position: 1}} = Scheduler.request(s, req("b", :delegate, %{"seat" => 1}))

    assert {:queued, %{position: 1}} =
             Scheduler.request(s, req("a", :delegate, %{"seat" => 1}, first: first))

    assert {:refused, {:bad, :first}} =
             Scheduler.request(s, req("c", :delegate, %{"seat" => 1}, first: "x"))

    ended(ctx, s, "held")
    assert_receive {:lease, "a", {:ok, _}}
    refute_received {:lease, "b", _}
  end

  @doc false
  def handle_event(event, measurements, meta, test),
    do: send(test, {:telemetry, event, measurements, meta})

  describe "a busy store (F-469)" do
    # Another connection holds the leases file's write lock past `Store.busy_bound/0`: the
    # pressure's serve, the interval's check and a cue's check are each skipped and counted, the
    # Scheduler lives on, a refusal's call answers `store_busy`, a request whose grant is
    # skipped queues, and the next check grants as usual.
    test "the pressure's serve and each check are skipped, and the next check grants", ctx do
      {s, set} = leveled(ctx, interval: 60_000)
      set.(4)
      req = req("b", :delegate, %{"seat" => 1})

      assert {:queued, %{position: 1, barred: {:pressure, :severe, _}}} =
               Scheduler.request(s, req)

      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(ctx.opts[:db]) end)

      # Each event below is skipped and counted. A check's skipped serve also arms the `:serve`
      # timer (F-810), which meets the held lock again while it lasts, so a count is a floor: at
      # least one more than before, and the streak unbroken.
      more = fn before ->
        assert %{busy: %{skipped: n, streak: n}} = :sys.get_state(s, scaled(30_000))
        assert n > before
        n
      end

      {three, log} =
        CodingAgentFramework.TestLog.with_log(
          [format: "$metadata$message\n", metadata: [:pid]],
          fn ->
            # The level falls: the pressure's serve would grant "b", and meets the held lock.
            Agent.update(ctx.gates, &%{&1 | level: 0})
            assert_receive {:cue, %{topic: "scheduler:ws", pressure: :ok}}, scaled(10_000)
            one = more.(0)
            send(s, :tick)
            two = more.(one)
            Scheduler.cue(s, %{topic: "sessions:ws"})
            more.(two)
          end
        )

      # The capture holds every process's lines, and `lander_test.exs` holds a store's lock of its
      # own at the same time, so only this Scheduler's lines are counted.
      from = "pid=#{:erlang.pid_to_list(s)}"
      lines = String.split(log, "\n")
      assert Enum.count(lines, &(&1 =~ from and &1 =~ "Scheduler skipped a tick")) == 1
      refute_received {:lease, "b", _}

      # The refusal's row is the call's one write: the caller is told the store was busy.
      Agent.update(ctx.gates, &put_in(&1, [:spent, "x"], {:spent, 99}))

      assert {:unknown, :store_busy} =
               Scheduler.request(s, req("x", :delegate, %{"seat" => 1}, account: "x"))

      # The queue's serve meets the held lock after the request queued: it waits as queued.
      assert {:queued, %{id: "main"}} = Scheduler.request(s, req("main", :main, %{"lock" => 1}))
      four = more.(three)

      :ok = CodingAgentFramework.Store.let_go(held)
      Scheduler.cue(s, %{topic: "sessions:ws"})
      assert_receive {:lease, "b", {:ok, %{id: _}}}, scaled(10_000)
      assert_receive {:lease, "main", {:ok, %{id: _}}}, scaled(10_000)
      assert %{busy: %{skipped: n, streak: 0}} = state_of(s)
      assert n >= four
    end

    # The first grant commits, is told and monitored; the lock is taken before the second
    # grant's write. The serve stops there and keeps the first grant: it is never queued
    # again, and the second is granted at the next serve.
    test "a busy grant stops the serve and keeps the grants before it", ctx do
      test = self()
      {:ok, arm} = Agent.start_link(fn -> :off end)

      notify = fn cue ->
        # Called in the Scheduler as the first grant is announced, after its write.
        if match?(%{ids: [_ | _]}, cue) and Agent.get_and_update(arm, &{&1, :done}) == :armed do
          {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(ctx.opts[:db]) end)
          send(test, {:held, held})
        end

        send(test, {:cue, cue})
      end

      {s, set} = leveled(ctx, interval: 60_000, notify: notify)
      set.(4)

      assert {:queued, _} = Scheduler.request(s, req("r1", :delegate, %{"slot" => 1}))
      assert {:queued, _} = Scheduler.request(s, req("r2", :delegate, %{"slot" => 1}))
      Agent.update(arm, fn _ -> :armed end)

      CodingAgentFramework.TestLog.capture_log(fn ->
        Agent.update(ctx.gates, &%{&1 | level: 0})
        assert_receive {:held, held}, scaled(10_000)
        assert_receive {:lease, first, {:ok, %{id: id}}}, scaled(10_000)
        state = :sys.get_state(s, scaled(30_000))
        assert %{busy: %{skipped: 1, streak: 1}} = state
        assert MapSet.member?(state.monitored, id)
        assert [%{req: %{id: second}}] = state.entries
        assert Enum.sort([first, second]) == ["r1", "r2"]
        refute_received {:lease, ^second, _}
        send(test, {:taken, held, first, second})
      end)

      assert_received {:taken, held, first, second}
      :ok = CodingAgentFramework.Store.let_go(held)
      Scheduler.cue(s, %{topic: "sessions:ws"})
      assert_receive {:lease, ^second, {:ok, %{id: _}}}, scaled(10_000)
      assert %{entries: [], busy: %{streak: 0}} = state_of(s)
      refute_received {:lease, ^first, _}
    end
  end

  defp flush_reads do
    receive do
      :read -> flush_reads()
    after
      0 -> :ok
    end
  end

  # F-860 (`CueMerge.tla`): the cues queued before a check are that one check, and it asks the
  # owners as they answer at the last cue: a holder ended before the last cue is released.
  test "a thousand queued cues are one check, which reads the last cue's owner", ctx do
    asks = :counters.new(1, [])

    counted = fn key ->
      :counters.add(asks, 1, 1)
      owner(ctx.work, key)
    end

    s = start(ctx.opts, holders: %{"work" => each_key(counted)}, resources: %{"seat" => 3})
    for id <- ~w(a b), do: {:ok, _} = Scheduler.request(s, req(id, :delegate, %{"seat" => 1}))
    Scheduler.leases(s)
    before = :counters.get(asks, 1)

    :sys.suspend(s)
    for _ <- 1..999, do: Scheduler.cue(s, %{topic: "sessions:ws"})
    Agent.update(ctx.work, &Map.put(&1, "a", :ended))
    Scheduler.cue(s, %{topic: "sessions:ws"})
    :sys.resume(s)

    leases = Scheduler.leases(s)
    assert :counters.get(asks, 1) - before == 2
    assert %{released_by: by} = Enum.find(leases, &(&1.request_id == "a"))
    assert is_binary(by)
  end

  # F-860: the cue is taken, so a check a busy store skipped is brought again by a bounded
  # timer (`again_after:`), with no cue and no `interval:`. Its release meets the held store.
  test "a check a busy store skipped is checked again by a timer, with no cue", ctx do
    s = start(ctx.opts, again_after: 50)
    {:ok, _} = Scheduler.request(s, req("a", :delegate, %{"seat" => 1}))
    Scheduler.leases(s)
    Agent.update(ctx.work, &Map.put(&1, "a", :ended))
    db = ctx.opts[:db]
    {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(db) end, scaled(10_000))

    CodingAgentFramework.TestLog.capture_log(fn ->
      Scheduler.cue(s, %{topic: "sessions:ws"})
      assert {:ok, _} = await(fn -> streak(s) end, scaled(20_000))
    end)

    :ok = CodingAgentFramework.Store.let_go(held)

    assert {:ok, _} =
             await(fn ->
               case Enum.find(Scheduler.leases(s), &(&1.request_id == "a")) do
                 %{released_by: by} = lease when is_binary(by) -> {:ok, lease}
                 other -> {:not_yet, other}
               end
             end)
  end

  defp streak(pid) do
    case :sys.get_state(pid, scaled(10_000)) do
      %{busy: %{streak: n}} when n >= 1 -> {:ok, n}
      other -> {:not_yet, Map.get(other, :busy)}
    end
  end
end
