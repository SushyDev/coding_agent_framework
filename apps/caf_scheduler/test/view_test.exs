defmodule CodingAgentFramework.SchedulerViewTest do
  @moduledoc """
  The leases view (F-729), against a real `Scheduler` whose clock the test sets: each reason a
  waiting request names is the one its grant waits on, so taking that reason away grants it.
  host_a, host_b and host_c are stand-in pool members whose beats the test sets; `ws` is this
  host, a member too.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Scheduler, Store}

  @gb 1_000_000_000
  @held "the operator works on it"
  @cpu [{:cpu, 40.0, 25.0}]

  setup do
    {:ok, clock} = Agent.start_link(fn -> 1_796_000_000_000 end)
    live = fn _key -> :live end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      holders: %{"run" => each_key(live), "work" => each_key(live)},
      clock: fn -> Agent.get(clock, & &1) end,
      interval: 3_600_000,
      max_wait: 3_600_000
    ]

    %{opts: opts, clock: clock}
  end

  defp beat(name, now, more) do
    Map.merge(
      %{
        host: name,
        os: :linux,
        cores: 4,
        memory: 16 * @gb,
        free_cores: 4,
        free_memory: 16 * @gb,
        veto: [],
        beat_at: now,
        late_at: now + 60_000,
        expires_at: now + 120_000
      },
      Map.new(more)
    )
  end

  defp local(id, class, holder),
    do: %{id: id, class: class, module: "app-main", units: %{"slot" => 1}, holder: holder}

  test "a held, a not proven, a pressed and a full member, each named; a release grants", ctx do
    now = Agent.get(ctx.clock, & &1)
    beats = [beat("host_a", now, []), beat("host_b", now, []), beat("host_c", now, veto: @cpu)]
    ws = %{os: "linux", cores: 8, mem: 32 * @gb, has: ["app"], units: %{"slot" => 1}}

    pool = [
      hosts: ["host_a", "host_b", "host_c"],
      beats: fn -> beats end,
      has: %{"host_a" => ["app"], "host_c" => ["app"]},
      workstation: ws
    ]

    s = start_supervised!({Scheduler, ctx.opts ++ [resources: %{"slot" => 1}, pool: pool]})
    assert {:ok, :held} = Scheduler.hold_host(s, "host_a", @held)

    # A local run holds this host's one slot.
    holder = {"run", "4242 Mon Dec 14 07:00:00 2026"}
    assert {:ok, %{id: fence}} = Scheduler.request(s, local("run:t1", :delegate, holder))

    run = %{
      id: "job:r1",
      class: :heavy,
      module: "app-fix",
      units: %{},
      holder: {"work", "r1"},
      where: :pool,
      needs: %{has: ["app"]},
      key: nil,
      local: {"run", "r1"},
      place: "app-fix/test"
    }

    assert {:queued, _} = Scheduler.request(s, run)
    Agent.update(ctx.clock, &(&1 + 5_000))

    assert {:ok, %{hosts: hosts, leases: [lease], waiting: [wait], left: left}} =
             Scheduler.view(s)

    whys = [
      {"host_a", {:held, @held}},
      {"host_b", {:lacks, ["app"]}},
      {"host_c", {:pressure, @cpu}},
      {"ws", :full}
    ]

    assert %{id: "job:r1", class: :heavy, owner: "app-fix", place: "app-fix/test"} = wait
    assert %{age: 5_000, to: ["host_a", "host_b", "host_c", "ws"], why: {:members, ^whys}} = wait

    assert %{fence: ^fence, request: "run:t1", class: :delegate, owner: "app-main"} = lease
    assert %{pid: 4242, host: "ws", units: %{"slot" => 1}, age: 5_000, lost_at: nil} = lease
    assert left == %{leases: 0, waiting: 0}

    by = Map.new(hosts, &{&1.host, &1})
    assert %{state: :ready, units: %{"slot" => %{declared: 1, taken: 1}}} = by["ws"]
    assert %{state: :held, held: @held, has: ["app"]} = by["host_a"]
    assert %{state: :ready, has: [], room: %{cores: 4, free_cores: 4}} = by["host_b"]
    assert %{state: :ready, veto: @cpu} = by["host_c"]

    # Filters: another owner's, another class's and another host's leave it out.
    assert {:ok, %{leases: [], waiting: [_]}} = Scheduler.view(s, owner: "app-fix")
    assert {:ok, %{leases: [_], waiting: []}} = Scheduler.view(s, class: :delegate)
    assert {:ok, %{hosts: [%{host: "host_b"}], leases: []}} = Scheduler.view(s, host: "host_b")
    assert {:ok, %{waiting: [], left: %{waiting: 0}}} = Scheduler.view(s, class: :main)
    assert {:refused, {:bad, :limit}} = Scheduler.view(s, limit: 0)

    # The hold was one reason among four, and the only one the release takes away.
    assert {:ok, :released} = Scheduler.release_host(s, "host_a")
    assert_receive {:lease, "job:r1", {:ok, %{host: "host_a"}}}, scaled(5_000)
    assert {:ok, %{waiting: [], leases: [_, _]}} = Scheduler.view(s)
  end

  test "a lease of a class a later build wrote is shown, and keeps its slot", ctx do
    s = start_supervised!({Scheduler, ctx.opts ++ [resources: %{"slot" => 1}]})
    holder = {"run", "4242 Mon Dec 14 07:00:00 2026"}
    assert {:ok, %{id: fence}} = Scheduler.request(s, local("run:t1", :delegate, holder))

    {:ok, db} = Scheduler.Table.open(ctx.opts[:db])
    Store.query(db, "UPDATE leases SET class = 'f982 nightly' WHERE id = ?1", [fence])

    assert {:queued, _} =
             Scheduler.request(
               s,
               local("run:t2", :delegate, {"run", "4243 Mon Dec 14 07:00:01 2026"})
             )

    assert {:ok, %{leases: [lease], waiting: [_]}} = Scheduler.view(s)
    assert %{fence: ^fence, class: {:unknown, "f982 nightly"}} = lease
  end

  test "a heavy run held by free memory says so; memory freed grants it", ctx do
    dir = Path.join(test_dir(), "pressure")
    File.mkdir_p!(dir)
    meminfo = Path.join(test_dir(), "meminfo")

    for file <- ["cpu", "memory", "io"] do
      line = "avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"
      File.write!(Path.join(dir, file), "some " <> line <> "full " <> line)
    end

    free = &File.write!(meminfo, "MemTotal: 1000 kB\nMemFree: 1 kB\nMemAvailable: #{&1} kB\n")
    free.(100)
    pressure = [source: :psi, dir: dir, meminfo: meminfo, interval: 5, window: 0]
    opts = [resources: %{"slot" => 2}, pressure: pressure]
    s = start_supervised!({Scheduler, ctx.opts ++ opts})

    assert {:queued, _} = Scheduler.request(s, local("run:h1", :heavy, {"run", "7 x"}))
    assert {:ok, %{waiting: [wait], hosts: [ws]}} = Scheduler.view(s)
    assert {:memory, %{share: 0.1, threshold: 0.2}} = wait.why
    assert %{pressure: %{level: :ok}, vetoes: %{heavy: {:memory, _}}} = ws
    assert ws.units == %{"slot" => %{declared: 2, taken: 0}}

    free.(500)
    assert_receive {:lease, "run:h1", {:ok, _}}, scaled(5_000)
  end
end
