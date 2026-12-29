defmodule CodingAgentFramework.HeavyTurnTest do
  @moduledoc """
  A heavy run's turn between landings, and the gates a heavy run meets (F-648 and F-668,
  `Schedule.tla`'s shapes `Turn`, `TurnFree` and `Streak`): a stream of landings passes a
  waiting heavy run `landing_run` times at most (`HeavyServed` at 1 and 2), and a waiting
  landing goes before a heavy run until then, beside a landing's lease too (`LandingFirst`);
  the streak is read from the lease rows, so it holds through a restart and a stop (F-675,
  `StreakRestart`); the cpu line does not hold a heavy run that waited half its wait, while free memory under
  20% still does, and never holds a landing. Pressure is a stand-in: the stall files and
  `meminfo` in the test's own directory, read on a clock the test moves.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  # A heavy run waited half of this when the cpu line stops holding it. The tests move their own clock.
  @subject_max_wait 60_000

  setup do
    dir = test_dir()
    {:ok, work} = Agent.start_link(fn -> %{} end)
    test = self()

    opts = [
      db: Path.join(dir, "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => each_key(&owner(work, &1))},
      notify: &send(test, {:cue, &1}),
      queue_bound: 4,
      max_wait: @subject_max_wait
    ]

    %{opts: opts, work: work, dir: dir}
  end

  defp owner(work, key) do
    case Agent.get(work, &Map.get(&1, key, :live)) do
      :live -> :live
      state -> state
    end
  end

  defp req(id, class, units),
    do: %{id: id, class: class, module: "m", account: nil, units: units, holder: {"work", id}}

  defp ended(ctx, s, key) do
    Agent.update(ctx.work, &Map.put(&1, key, :ended))
    Scheduler.cue(s, %{topic: "jobs:ws"})
  end

  test "HeavyServed at landing_run 1: a heavy run waits one landing grant at most", ctx do
    s = start_supervised!({Scheduler, Keyword.put(ctx.opts, :landing_run, 1)})
    slot = %{"slot" => 1}

    assert {:ok, _} = Scheduler.request(s, req("l1", :landing, slot))
    assert {:queued, _} = Scheduler.request(s, req("h", :heavy, slot))
    assert {:queued, _} = Scheduler.request(s, req("l2", :landing, slot))
    assert {:queued, _} = Scheduler.request(s, req("l3", :landing, slot))

    # The heavy run asked once l1 held the slot, so l2, the next landing, goes first: one
    # landing grant passes it.
    ended(ctx, s, "l1")
    assert_receive {:lease, "l2", {:ok, _}}
    refute_received {:lease, "h", _}

    # Its turn: the next grant is the heavy run's, before l3, which asked before its turn came.
    ended(ctx, s, "l2")
    assert_receive {:lease, "h", {:ok, _}}
    refute_received {:lease, "l3", _}

    ended(ctx, s, "h")
    assert_receive {:lease, "l3", {:ok, _}}

    granted =
      for %{outcome: "granted", request_id: id} <- Scheduler.leases(s), do: id

    assert granted == ["l1", "l2", "h", "l3"]
  end

  test "HeavyServed at landing_run 2: two landing grants in a row, then the heavy run", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    slot = %{"slot" => 1}

    assert {:ok, _} = Scheduler.request(s, req("l1", :landing, slot))
    assert {:queued, _} = Scheduler.request(s, req("h", :heavy, slot))

    for id <- ~w(l2 l3 l4),
        do: assert({:queued, _} = Scheduler.request(s, req(id, :landing, slot)))

    # l1 was granted before h asked: no streak. l2 and l3 pass h, the bound's two.
    ended(ctx, s, "l1")
    assert_receive {:lease, "l2", {:ok, _}}
    ended(ctx, s, "l2")
    assert_receive {:lease, "l3", {:ok, _}}
    refute_received {:lease, "h", _}

    ended(ctx, s, "l3")
    assert_receive {:lease, "h", {:ok, _}}
    refute_received {:lease, "l4", _}

    ended(ctx, s, "h")
    assert_receive {:lease, "l4", {:ok, _}}
  end

  # F-668 drops F-648's turn beside a landing's lease (Break `TurnBeside`).
  test "LandingFirst: a waiting landing goes before a heavy run beside a landing's lease", ctx do
    s = start_supervised!({Scheduler, Keyword.put(ctx.opts, :resources, %{"slot" => 2})})
    slot = %{"slot" => 1}

    assert {:ok, _} = Scheduler.request(s, req("h0", :heavy, slot))
    assert {:ok, _} = Scheduler.request(s, req("l1", :landing, slot))
    assert {:queued, _} = Scheduler.request(s, req("h1", :heavy, slot))
    assert {:queued, _} = Scheduler.request(s, req("l2", :landing, slot))

    # h0's slot goes to l2 though l1 holds a lease: no landing grant passed h1 yet.
    ended(ctx, s, "h0")
    assert_receive {:lease, "l2", {:ok, _}}
    refute_received {:lease, "h1", _}

    ended(ctx, s, "l1")
    assert_receive {:lease, "h1", {:ok, _}}
  end

  # F-661: heavy runs first asked before a landing ask again after a stop, each with its first
  # ask's time and one in a kept place, and so does the landing. With no landing's lease here,
  # the landing still ranks first: the heavy runs' older times order them only among themselves.
  test "after a stop a landing asked again still goes before older heavy runs", ctx do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    at = fn -> Agent.get(clock, & &1) end
    later = fn -> Agent.update(clock, &(&1 + 10)) end

    opts =
      Keyword.merge(ctx.opts,
        resources: %{"slot" => 1, "land:b" => 1},
        clock: at,
        queue_bound: 8,
        place_grace: 120_000
      )

    s = start_supervised!({Scheduler, opts})
    slot = %{"slot" => 1}
    heavy = fn id, more -> Map.merge(req(id, :heavy, slot), Map.new(more)) end
    landing = fn more -> Map.merge(req("l1", :landing, %{"slot" => 1, "land:b" => 1}), more) end
    assert {:ok, _} = Scheduler.request(s, req("g1", :heavy, slot))

    # h1's wait ends and keeps its place; h1-1 takes it, so it is ordered by h1's first ask.
    first = at.()
    assert {:queued, _} = Scheduler.request(s, heavy.("h1", place: "k1", wait: scaled(200)))
    assert_receive {:lease, "h1", {:refused, {:caller_gone, _, %{place: "k1"}}}}, scaled(5_000)
    later.()
    assert {:queued, _} = Scheduler.request(s, heavy.("h1-1", place: "k1"))
    # h1's row is cued as it is refused and again as its place is taken (F-905).
    assert %{id: h1} = Enum.find(Scheduler.leases(s), &(&1.taken_by == "h1-1"))
    assert_received {:cue, %{ids: [^h1]}}
    assert_received {:cue, %{ids: [^h1]}}
    later.()
    h2 = at.()
    assert {:queued, _} = Scheduler.request(s, heavy.("h2", []))
    later.()
    l1 = at.()
    assert {:queued, _} = Scheduler.request(s, landing.(%{}))

    # A stop drains first: each queued request is refused `stopping` and asks again with its
    # first ask.
    assert {:ok, %{refused: 3}} = Scheduler.drain(s)
    stop_supervised!(Scheduler)
    for id <- ~w(h1-1 h2 l1), do: assert_receive({:lease, ^id, {:refused, {:stopping, nil}}})
    s = start_supervised!({Scheduler, opts})
    later.()

    assert {:queued, _} = Scheduler.request(s, heavy.("h1-1", place: "k1", first: first))
    assert {:queued, _} = Scheduler.request(s, heavy.("h2", first: h2))
    assert {:queued, _} = Scheduler.request(s, landing.(%{first: l1}))

    # The slot frees: the landing goes first, then the oldest heavy run it passed.
    ended(ctx, s, "g1")
    assert_receive {:lease, "l1", {:ok, _}}, scaled(2_000)
    refute_received {:lease, "h1-1", _}
    ended(ctx, s, "l1")
    assert_receive {:lease, "h1-1", {:ok, _}}, scaled(2_000)
    refute_received {:lease, "h2", _}
  end

  # F-675, `Schedule.tla`'s `StreakRestart`: the streak is read from the lease rows, so a restart
  # keeps it. Two landing grants pass the heavy run, the Scheduler restarts (stopped alone, or
  # after a stop's drain), and the heavy run asking again with its first ask goes before the
  # landing that asks again with it.
  for stop <- [:restart, :drain] do
    test "StreakRestart: a heavy run passed twice is next after a #{stop}", ctx do
      {s, opts, slot, h, later} = passed_twice(ctx)

      if unquote(stop) == :drain do
        assert {:ok, %{refused: 2}} = Scheduler.drain(s)
        for id <- ~w(h l4), do: assert_receive({:lease, ^id, {:refused, {:stopping, nil}}})
      end

      stop_supervised!(Scheduler)
      s = start_supervised!({Scheduler, opts})
      later.()

      assert {:queued, _} = Scheduler.request(s, Map.put(req("h", :heavy, slot), :first, h))
      assert {:queued, _} = Scheduler.request(s, req("l4", :landing, slot))

      ended(ctx, s, "l3")
      assert_receive {:lease, "h", {:ok, _}}
      refute_received {:lease, "l4", _}
    end
  end

  # A landing granted after a restart but before the heavy run asks again passes it: the
  # Scheduler does not know of it yet. It counts in the heavy run's streak, so the heavy run is
  # next once it asks again.
  test "StreakRestart: a landing granted before the heavy run asks again counts", ctx do
    {_s, opts, slot, h, later} = passed_twice(ctx)
    stop_supervised!(Scheduler)
    s = start_supervised!({Scheduler, opts})
    later.()

    assert {:queued, _} = Scheduler.request(s, req("l4", :landing, slot))
    ended(ctx, s, "l3")
    assert_receive {:lease, "l4", {:ok, _}}

    assert {:queued, _} = Scheduler.request(s, Map.put(req("h", :heavy, slot), :first, h))
    assert {:queued, _} = Scheduler.request(s, req("l5", :landing, slot))
    ended(ctx, s, "l4")
    assert_receive {:lease, "h", {:ok, _}}
    refute_received {:lease, "l5", _}
  end

  # On one slot at `landing_run` 2 and a clock the test moves: l1 is granted, then h asks, and
  # l2 and l3 pass it; l3 holds the slot and l4 waits. Answers the Scheduler, its options, the
  # slot, h's first ask and `later`, which moves the clock.
  defp passed_twice(ctx) do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    at = fn -> Agent.get(clock, & &1) end
    later = fn -> Agent.update(clock, &(&1 + 10)) end
    opts = Keyword.put(ctx.opts, :clock, at)
    s = start_supervised!({Scheduler, opts})
    slot = %{"slot" => 1}

    assert {:ok, _} = Scheduler.request(s, req("l1", :landing, slot))
    later.()
    h = at.()
    assert {:queued, _} = Scheduler.request(s, req("h", :heavy, slot))

    for id <- ~w(l2 l3 l4),
        do: assert({:queued, _} = Scheduler.request(s, req(id, :landing, slot)))

    later.()
    ended(ctx, s, "l1")
    assert_receive {:lease, "l2", {:ok, _}}
    later.()
    ended(ctx, s, "l2")
    assert_receive {:lease, "l3", {:ok, _}}
    refute_received {:lease, "h", _}
    {s, opts, slot, h, later}
  end

  # The stall files and `meminfo` under the test's directory, and a clock the test moves. The
  # `Scheduler` is suspended while they change and handed one sample to take on resuming; the
  # call after it answers once that sample is read, so the test goes on from a known reading.
  defp gauges(ctx) do
    psi = Path.join(ctx.dir, "pressure")
    File.mkdir_p!(psi)
    meminfo = Path.join(ctx.dir, "meminfo")
    {:ok, clock} = Agent.start_link(fn -> %{now: 0, cpu: 0} end)
    write_psi(psi, 0)
    write_free(meminfo, 50)

    pressure = [
      source: :psi,
      dir: psi,
      meminfo: meminfo,
      interval: 5,
      window: 0,
      cpu: 0.9
    ]

    %{psi: psi, meminfo: meminfo, clock: clock, pressure: pressure}
  end

  defp write_psi(dir, cpu) do
    File.write!(Path.join(dir, "cpu"), "some avg10=0.00 avg60=0.00 avg300=0.00 total=#{cpu}\n")

    for file <- ["memory", "io"] do
      File.write!(
        Path.join(dir, file),
        "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"
      )
    end
  end

  defp write_free(path, percent),
    do: File.write!(path, "MemTotal: 1000 kB\nMemFree: 1 kB\nMemAvailable: #{percent * 10} kB\n")

  # Moves the clock by `ms`, the cpu line stalled 95% of it, while the `Scheduler` reads nothing.
  defp busy_cpu(s, g, ms) do
    :sys.suspend(s)

    %{cpu: cpu} =
      Agent.get_and_update(g.clock, fn c ->
        c = %{now: c.now + ms, cpu: c.cpu + div(ms * 1000 * 95, 100)}
        {c, c}
      end)

    write_psi(g.psi, cpu)
    read_now(s)
  end

  defp free(s, g, percent) do
    :sys.suspend(s)
    write_free(g.meminfo, percent)
    read_now(s)
  end

  defp read_now(s) do
    send(s, :pressure)
    :sys.resume(s)
    Scheduler.pressure(s)
  end

  test "the cpu line does not hold a heavy run past half its wait; free memory under 20% does",
       ctx do
    g = gauges(ctx)

    opts =
      Keyword.merge(ctx.opts,
        resources: %{"slot" => 3},
        pressure: g.pressure,
        clock: fn -> Agent.get(g.clock, & &1.now) end
      )

    s = start_supervised!({Scheduler, opts})
    slot = %{"slot" => 1}

    # The landings' suites stall the CPU: `high`, from the cpu line alone.
    busy_cpu(s, g, 1_000)
    assert_receive {:cue, %{topic: "scheduler:ws", pressure: :high}}, scaled(2_000)
    assert %{level: :high, reading: %{file: :cpu}, aged: %{level: :ok}} = Scheduler.pressure(s)

    assert {:queued, %{barred: {:pressure, :high, %{file: :cpu, share: share}}}} =
             Scheduler.request(s, req("h1", :heavy, slot))

    assert share > 0.9

    # Half its wait later, by the clock, the cpu is as busy, and the heavy run is granted when
    # its timer fires. The timers run on real time, which this test does not wait for: it sends
    # the message of each at the time of its own clock.
    assert Process.read_timer(state_of(s).edge_timer) in 1..30_000
    busy_cpu(s, g, 30_000)
    send(s, :edge)
    assert_receive {:lease, "h1", {:ok, _}}, scaled(3_000)
    assert %{level: :high} = Scheduler.pressure(s)

    # Free memory under 20% holds the next heavy run, aged or not, and is not a landing's gate.
    free(s, g, 15)
    assert {:queued, _} = Scheduler.request(s, req("h2", :heavy, slot))
    busy_cpu(s, g, 30_000)
    assert {:ok, _} = Scheduler.request(s, req("l", :landing, slot))
    assert %{seq: seq} = Enum.find(state_of(s).entries, &(&1.req.id == "h2"))
    send(s, {:deadline, seq})

    assert_receive {:lease, "h2", {:refused, {{:memory, reading}, _retry_at}}}, scaled(4_000)
    assert %{file: :meminfo, share: 0.15, threshold: 0.2, landing: true} = reading

    assert [%{reason: row}] = for(%{request_id: "h2"} = r <- Scheduler.leases(s), do: r)
    assert {:ok, ["memory", %{"threshold" => 0.2, "share" => 0.15}]} = JSON.decode(row)
  end

  test "beside a landing's lease, free memory under 40% holds a heavy run and says so", ctx do
    g = gauges(ctx)

    opts =
      Keyword.merge(ctx.opts,
        resources: %{"slot" => 2},
        pressure: g.pressure,
        clock: fn -> Agent.get(g.clock, & &1.now) end,
        max_wait: %{main: 60_000, landing: 60_000, delegate: 60_000, heavy: 300}
      )

    s = start_supervised!({Scheduler, opts})
    slot = %{"slot" => 1}
    assert %{free: %{share: 0.3}} = free(s, g, 30)

    # 30% free and no landing: the heavy run runs.
    assert {:ok, _} = Scheduler.request(s, req("h1", :heavy, slot))
    ended(ctx, s, "h1")
    assert {:ok, _} = Scheduler.request(s, req("l", :landing, slot))

    assert {:queued, %{barred: {:memory, %{threshold: 0.4, landing: true}}}} =
             Scheduler.request(s, req("h2", :heavy, slot))

    assert_receive {:lease, "h2", {:refused, {{:memory, %{threshold: 0.4}}, _}}}, scaled(2_000)
  end
end
