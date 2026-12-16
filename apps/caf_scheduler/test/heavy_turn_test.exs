defmodule CodingAgentFramework.HeavyTurnTest do
  @moduledoc """
  A heavy run's turn between landings, and the gates a heavy run meets (F-648, `Schedule.tla`'s
  shapes `Turn` and `TurnFree`): a stream of landings passes a waiting heavy run once at most;
  the cpu line does not hold a heavy run that waited half its wait, while free memory under
  20% still does, and never holds a landing. Pressure is a stand-in: the stall files and
  `meminfo` in the test's own directory, read on a clock the test moves.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  setup do
    dir = test_dir()
    {:ok, work} = Agent.start_link(fn -> %{} end)
    test = self()

    opts = [
      db: Path.join(dir, "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => &owner(work, &1)},
      notify: &send(test, {:cue, &1}),
      queue_bound: 4,
      max_wait: 60_000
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

  test "a heavy run waiting among a stream of landings is granted after one landing at most",
       ctx do
    s = start_supervised!({Scheduler, ctx.opts})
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

  test "no landing joins another's lease while a heavy run waits, though a slot is free", ctx do
    s = start_supervised!({Scheduler, Keyword.put(ctx.opts, :resources, %{"slot" => 2})})
    slot = %{"slot" => 1}

    # The heavy run takes a slot; a second heavy run waits for the other behind a landing.
    assert {:ok, _} = Scheduler.request(s, req("h0", :heavy, slot))
    assert {:ok, _} = Scheduler.request(s, req("l1", :landing, slot))
    assert {:queued, _} = Scheduler.request(s, req("h1", :heavy, slot))
    assert {:queued, _} = Scheduler.request(s, req("l2", :landing, slot))

    # h0's slot goes to h1, not to l2, which would hold the host's slots beside l1.
    ended(ctx, s, "h0")
    assert_receive {:lease, "h1", {:ok, _}}
    refute_received {:lease, "l2", _}

    ended(ctx, s, "l1")
    assert_receive {:lease, "l2", {:ok, _}}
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
        clock: fn -> Agent.get(g.clock, & &1.now) end,
        max_wait: %{main: 60_000, landing: 60_000, delegate: 60_000, heavy: 2_000}
      )

    s = start_supervised!({Scheduler, opts})
    slot = %{"slot" => 1}

    # The landings' suites stall the CPU: `high`, from the cpu line alone.
    busy_cpu(s, g, 1_000)
    assert_receive {:cue, %{topic: "scheduler:ws", pressure: :high}}, 2_000
    assert %{level: :high, reading: %{file: :cpu}, aged: %{level: :ok}} = Scheduler.pressure(s)

    assert {:queued, %{barred: {:pressure, :high, %{file: :cpu, share: share}}}} =
             Scheduler.request(s, req("h1", :heavy, slot))

    assert share > 0.9

    # Half its wait later, by the clock, the cpu is as busy, and the heavy run is granted when
    # its timer fires.
    busy_cpu(s, g, 1_000)
    assert_receive {:lease, "h1", {:ok, _}}, 3_000
    assert %{level: :high} = Scheduler.pressure(s)

    # Free memory under 20% holds the next heavy run, aged or not, and is not a landing's gate.
    free(s, g, 15)
    assert {:queued, _} = Scheduler.request(s, req("h2", :heavy, slot))
    busy_cpu(s, g, 1_000)
    assert {:ok, _} = Scheduler.request(s, req("l", :landing, slot))

    assert_receive {:lease, "h2", {:refused, {{:memory, reading}, _retry_at}}}, 4_000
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

    assert_receive {:lease, "h2", {:refused, {{:memory, %{threshold: 0.4}}, _}}}, 2_000
  end
end
