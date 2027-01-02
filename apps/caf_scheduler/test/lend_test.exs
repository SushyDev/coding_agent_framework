defmodule CodingAgentFramework.LendTest do
  @moduledoc """
  The slot kept for landings, lent to a short heavy run (F-1101, `Schedule.tla`'s shapes `Lend`,
  `LendLong`, `LendTurn` and `LendBoth`), against a real `Scheduler`: two slots, one kept. The
  owner of the work and the clock are stand-ins the test sets.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler
  alias CodingAgentFramework.Scheduler.{Queue, Reserve, Table}

  # The clock stands still until a test moves it, so no wait ends by itself.
  @subject_max_wait 86_400_000
  @min 60_000
  @gb 1_000_000_000
  @keep %{resource: "slot", reserve: 1, lend: %{under: 10 * @min}}

  setup do
    {:ok, work} = Agent.start_link(fn -> MapSet.new() end)
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    state = fn key -> if key in Agent.get(work, & &1), do: :ended, else: :live end
    test = self()

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 2},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(clock, & &1) end,
      notify: &send(test, {:cue, &1}),
      queue_bound: 8,
      max_wait: @subject_max_wait,
      landing_reserve: @keep,
      landing_run: 1
    ]

    %{opts: opts, work: work, clock: clock}
  end

  defp start(ctx, more \\ []),
    do: start_supervised!({Scheduler, Keyword.merge(ctx.opts, more)})

  defp req(id, class, more \\ []) do
    Map.merge(
      %{id: id, class: class, module: "m", units: %{"slot" => 1}, holder: {"work", id}},
      Map.new(more)
    )
  end

  # A heavy run whose declared bound is under the loan's, and one with no estimate.
  defp short(id, more \\ []), do: req(id, :heavy, [bound: 5 * @min] ++ more)
  defp long(id, more \\ []), do: req(id, :heavy, more)

  # A pool run that its wrapper may run on this host.
  defp pool(id, more) do
    more = [units: %{}, where: :pool, needs: %{}, local: {"run", id}] ++ more
    req(id, :heavy, more)
  end

  defp member(more \\ %{}) do
    ws = %{os: "linux", cores: 8, mem: 32 * @gb, has: [], units: %{"slot" => 1}}
    [hosts: ["host_b"], beats: fn -> [] end, lost: 10_000, workstation: Map.merge(ws, more)]
  end

  # The work ends, and the cue of its lease's release is waited for.
  defp ended(ctx, s, %{id: id, holder: {_kind, key}}) do
    flush(id)
    Agent.update(ctx.work, &MapSet.put(&1, key))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:cue, %{ids: [^id]}}, scaled(5_000)
  end

  defp flush(id) do
    receive do
      {:cue, %{ids: [^id]}} -> flush(id)
    after
      0 -> :ok
    end
  end

  defp granted!(s, req) do
    assert {:ok, lease} = Scheduler.request(s, req)
    lease
  end

  defp why(s, id) do
    {:ok, %{waiting: waiting}} = Scheduler.view(s)
    Enum.find(waiting, &(&1.id == id)).why
  end

  defp told(id) do
    assert_receive {:lease, ^id, {:ok, lease}}, scaled(5_000)
    lease
  end

  test "a short run is lent the free kept slot; an ordinary slot comes first, a long run waits",
       ctx do
    s = start(ctx)
    # It fits an ordinary slot, so it takes that one.
    assert %{lent: false, estimate: 300_000} = granted!(s, short("s1"))
    assert {:queued, _} = Scheduler.request(s, long("h1"))
    assert why(s, "h1") == {:full, :long}

    # The short run passes the long one for the lent slot alone.
    assert %{lent: true, id: lent} = granted!(s, short("s2"))
    {:ok, %{leases: leases}} = Scheduler.view(s)
    assert [%{lent: false}, %{fence: ^lent, lent: true}] = leases

    # No second loan, and no free kept slot to be refused.
    assert {:queued, _} = Scheduler.request(s, short("s3"))
    assert {:full, keys} = why(s, "s3")
    assert "slot" in keys
  end

  test "without `lend:` the kept slot stays free, and the reason names the share", ctx do
    s = start(ctx, landing_reserve: Map.delete(@keep, :lend))
    assert %{lent: nil} = granted!(s, short("s1"))
    assert {:queued, _} = Scheduler.request(s, short("s2"))
    assert why(s, "s2") == {:full, [{:not_landing, "slot"}]}
  end

  test "LandingNext: a landing waits for the lease lent, and takes the first slot that ends",
       ctx do
    s = start(ctx)
    h1 = granted!(s, long("h1"))
    s1 = granted!(s, short("s1"))
    assert {:queued, _} = Scheduler.request(s, long("h2"))
    assert {:queued, _} = Scheduler.request(s, req("l1", :landing))
    assert why(s, "l1") == {:full, {:lent, [s1.id]}}

    # The long run's slot ends first: it is the landing's, not h2's, and it passed no heavy run.
    ended(ctx, s, h1)
    assert %{in_reserve: true} = told("l1")
    refute_received {:lease, "h2", _}

    # The loan ends: h2 finds the ordinary room it always had.
    ended(ctx, s, s1)
    assert %{lent: false} = told("h2")
  end

  test "NoLoanWhileWaits: no slot is lent while a landing waits, whatever holds it", ctx do
    s = start(ctx, resources: %{"slot" => 2, "lock" => 1})
    lock = granted!(s, req("d", :delegate, units: %{"lock" => 1}))
    granted!(s, long("h1"))
    units = %{"slot" => 1, "lock" => 1}
    assert {:queued, _} = Scheduler.request(s, req("l1", :landing, units: units))
    assert {:queued, _} = Scheduler.request(s, short("s1"))
    assert why(s, "s1") == {:full, {:waits, "l1"}}

    ended(ctx, s, lock)
    l1 = told("l1")
    refute_received {:lease, "s1", _}

    # No landing waits any more, and the kept slot is free: it is lent.
    ended(ctx, s, l1)
    assert %{lent: true} = told("s1")
  end

  test "NoLoanWhileWaits with classes: a served delegate that waits keeps the slot too", ctx do
    keep = Map.put(@keep, :classes, [:landing, :delegate])
    s = start(ctx, landing_reserve: keep, resources: %{"slot" => 2, "lock" => 1})
    granted!(s, req("x", :delegate, units: %{"lock" => 1}))
    granted!(s, long("h1"))
    units = %{"slot" => 1, "lock" => 1}
    assert {:queued, _} = Scheduler.request(s, req("d1", :delegate, units: units))
    assert {:queued, _} = Scheduler.request(s, short("s1"))
    assert why(s, "s1") == {:full, {:waits, "d1"}}
  end

  test "a lander row whose holder is gone keeps no slot from a loan", ctx do
    s = start(ctx)
    h1 = granted!(s, long("h1"))
    s1 = granted!(s, short("s1"))
    lander = req("ask", :landing, lander: "a", members: ["u"], holder: {"lander", "a"})

    {pid, ref} = spawn_monitor(fn -> {:ok, {:queued, _}} = Scheduler.request(s, lander) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, scaled(5_000)

    ended(ctx, s, s1)
    assert %{lent: true} = granted!(s, short("s2"))
    {:ok, %{waiting: [%{why: :no_holder}]}} = Scheduler.view(s)
    assert {:ok, %{leases: [%{fence: id}, _]}} = Scheduler.view(s)
    assert id == h1.id
  end

  test "LoanTakesNoTurn: a loan past a run that has its turn leaves it the turn", ctx do
    more = [resources: %{"slot" => 2, "db" => 1}]
    s = start(ctx, more)
    granted!(s, req("d", :delegate, units: %{"db" => 1}))
    b = long("b", units: %{"slot" => 1, "db" => 1})
    assert {:queued, _} = Scheduler.request(s, b)
    l0 = granted!(s, req("l0", :landing))
    # It is past the kept slot, so it passes b: `landing_run: 1` gives b the turn.
    assert %{in_reserve: nil} = l1 = granted!(s, req("l1", :landing))
    ended(ctx, s, l0)
    ended(ctx, s, l1)

    # b waits for its `db` and holds the ordinary slot: the short run gets the lent one alone.
    assert %{lent: true} = granted!(s, short("s1"))
    # A landing in the kept units takes the free slot before the run with the turn.
    assert %{in_reserve: true} = granted!(s, req("l2", :landing))
    assert {:queued, _} = Scheduler.request(s, req("l3", :landing))
    assert why(s, "l3") == {:turn, "b"}

    # The same by the rows alone, after a restart.
    stop_supervised!(Scheduler)
    s = start(ctx, more)
    assert {:queued, _} = Scheduler.request(s, Map.put(b, :first, 0))
    assert {:queued, _} = Scheduler.request(s, req("l3", :landing))
    assert why(s, "l3") == {:turn, "b"}
  end

  test "LandingNext: beside a loan the free slot is the landing's, not the turn's run's" do
    capacity = Reserve.capacity(%{"slot" => 2}, @keep)
    slot = %{"slot" => 1}
    check = Reserve.check(slot, :heavy, @keep)
    heavy = %{class: :heavy, module: "m", units: slot, check: check}
    turn = %{seq: 1, asked_at: 0, req: heavy}
    landing = %{seq: 2, asked_at: 1, req: %{class: :landing, module: "m", units: slot}}
    held = %{"slot" => 1, {:lent, "slot"} => 1}
    free = fn _entry -> nil end

    assert {:grant, ^landing, _} =
             Queue.next([turn, landing], %{}, held, capacity, free, 2, nil, 1)

    assert {:full, _} = Queue.why_not(turn, [turn, landing], held, capacity, free, 1)
  end

  test "a loan moves neither the modules' turns nor the queue of a long run", ctx do
    s = start(ctx)
    h0 = granted!(s, long("h0", module: "a"))
    assert {:queued, _} = Scheduler.request(s, long("b1", module: "b"))
    assert {:queued, _} = Scheduler.request(s, long("c1", module: "c"))

    # Two loans to module b, one after the other: the next turn is still b's, after a.
    for id <- ["s1", "s2"] do
      assert %{lent: true} = lease = granted!(s, short(id, module: "b"))
      ended(ctx, s, lease)
    end

    ended(ctx, s, h0)
    assert %{lent: false} = told("b1")
    refute_received {:lease, "c1", _}
  end

  test "an overrun never ends the run, and makes its key long at once", ctx do
    s = start(ctx)
    # The key's first run has no time yet, so it is long; it took 5 minutes.
    k1 = granted!(s, long("k1", key: "k"))
    Agent.update(ctx.clock, fn _ -> 5 * @min end)
    ended(ctx, s, k1)

    granted!(s, long("h1"))
    assert %{lent: true, estimate: 300_000} = k2 = granted!(s, long("k2", key: "k"))
    assert {:queued, _} = Scheduler.request(s, long("k3", key: "k"))

    # k2 is past the bound: it holds the slot on, and k3, which waited as short, is long.
    Agent.update(ctx.clock, fn _ -> 20 * @min end)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert {:queued, _} = Scheduler.request(s, req("l1", :landing))
    assert why(s, "l1") == {:full, {:lent, [k2.id]}}

    ended(ctx, s, k2)
    l1 = told("l1")
    ended(ctx, s, l1)
    assert why(s, "k3") == {:full, :long}
    assert %{overrun: 600_000} = Enum.find(Scheduler.leases(s), &(&1.id == k2.id))
  end

  test "lent survives a restart: no second loan, and the landing still waits for it", ctx do
    s = start(ctx)
    granted!(s, long("h1"))
    s1 = granted!(s, short("s1"))
    stop_supervised!(Scheduler)

    s = start(ctx)
    assert {:queued, _} = Scheduler.request(s, req("l1", :landing))
    assert why(s, "l1") == {:full, {:lent, [s1.id]}}
    ended(ctx, s, s1)
    assert %{in_reserve: true} = told("l1")
  end

  test "a lent lease counts as any other once the option is gone" do
    lease = %{class: "heavy", short: nil, lent: true, units: %{"slot" => 1}}
    capacity = Reserve.capacity(%{"slot" => 2}, @keep)
    assert Table.units([lease], capacity, [:landing]) == %{"slot" => 1, {:lent, "slot"} => 1}

    capacity = Reserve.capacity(%{"slot" => 2}, Map.delete(@keep, :lend))
    held = %{"slot" => 1, {:not_landing, "slot"} => 1}
    assert Table.units([lease], capacity, [:landing]) == held
  end

  test "beside `short:` a run long by it leaves the short slot, as a loan too", ctx do
    short = %{resource: "slot", reserve: 1, under: 2 * @min}
    s = start(ctx, resources: %{"slot" => 3}, short: short)
    granted!(s, long("h1"))
    # Five minutes is long for the short slot and short for a loan.
    assert %{lent: true, short: false} = granted!(s, short("s1"))
    assert {:queued, _} = Scheduler.request(s, short("s2"))

    # The short slot is still a short run's.
    assert %{lent: false, short: true} = granted!(s, req("q", :heavy, bound: @min))
  end

  describe "a pool run on this host" do
    test "is lent the kept slot, and its member's reasons say the rest", ctx do
      s = start(ctx, pool: member())
      granted!(s, long("h1"))
      assert {:queued, %{members: members}} = Scheduler.request(s, pool("p1", key: "p1"))
      assert {"ws", {:full, :long}} in members

      assert %{host: "ws", lent: true} = p2 = granted!(s, pool("p2", bound: 5 * @min))
      assert {:queued, _} = Scheduler.request(s, req("l1", :landing))
      assert why(s, "l1") == {:full, {:lent, [p2.id]}}

      assert {:queued, %{members: members}} =
               Scheduler.request(s, pool("p3", bound: 5 * @min))

      assert {"ws", :full} in members
      ended(ctx, s, p2)
      told("l1")
    end

    test "takes an ordinary slot first", ctx do
      s = start(ctx, pool: member())
      assert %{host: "ws", lent: false} = granted!(s, pool("p1", bound: 5 * @min))
      assert %{host: "ws", lent: true} = granted!(s, pool("p2", bound: 5 * @min))
    end
  end

  test "`lend:` out of shape stops the start", ctx do
    Process.flag(:trap_exit, true)

    for bad <- [%{}, %{under: 0}, %{under: 1, more: 1}, 600_000, nil] do
      opts = Keyword.put(ctx.opts, :landing_reserve, %{@keep | lend: bad})
      assert {:error, {:bad, :landing_reserve}} = Scheduler.start_link(opts)
    end

    served = Map.put(@keep, :classes, [:landing, :heavy])
    opts = Keyword.put(ctx.opts, :landing_reserve, served)
    assert {:error, {:bad, :landing_reserve}} = Scheduler.start_link(opts)
  end
end
