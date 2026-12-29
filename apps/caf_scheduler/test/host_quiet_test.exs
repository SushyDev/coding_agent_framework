defmodule CodingAgentFramework.HostQuietTest do
  @moduledoc """
  A pool member's quiet window (F-621, `model/tla/HostQuiet.tla`), against a real `Scheduler`
  whose clock the test sets: the workstation is a member, and host_b a stand-in remote member
  whose beat the test sets. The window's zone is resolved by a stand-in database, one hour
  ahead of UTC all year, so no zone package is needed here. Each test is named for the rule of
  the model it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_max_wait 60_000

  @gb 1_000_000_000

  defmodule PlusOne do
    @moduledoc "A stand-in zone database: `Test/PlusOne`, one hour ahead of UTC all year."
    @behaviour Calendar.TimeZoneDatabase

    @period %{utc_offset: 3_600, std_offset: 0, zone_abbr: "T1"}

    @impl true
    def time_zone_period_from_utc_iso_days(_days, "Test/PlusOne"), do: {:ok, @period}
    def time_zone_period_from_utc_iso_days(_days, _zone), do: {:error, :time_zone_not_found}

    @impl true
    def time_zone_periods_from_wall_datetime(_time, "Test/PlusOne"), do: {:ok, @period}
    def time_zone_periods_from_wall_datetime(_time, _zone), do: {:error, :time_zone_not_found}
  end

  # 00:00 to 08:30 local time, one hour ahead of UTC: 23:00 to 07:30 UTC, across midnight.
  @night %{from: "00:00", to: "08:30", tz: "Test/PlusOne"}

  setup do
    {:ok, world} =
      Agent.start_link(fn -> %{beats: %{}, now: at("12:00"), ended: MapSet.new()} end)

    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end

    workstation = %{os: "linux", cores: 8, mem: 32 * @gb, has: [], units: %{"slot" => 1}}

    pool = [
      hosts: ["host_b"],
      beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
      lost: 10_000,
      workstation: workstation,
      quiet: %{"ws" => [@night]},
      time_zone_database: PlusOne
    ]

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: pool,
      interval: 3_600_000,
      max_wait: @subject_max_wait
    ]

    %{opts: opts, world: world}
  end

  # Wall-clock ms of a UTC time of day on 2026-12-14, or of the next day with `next: true`.
  defp at(time, next \\ false) do
    {:ok, t, 0} = DateTime.from_iso8601("2026-12-14T#{time}:00Z")
    DateTime.to_unix(t, :millisecond) + if(next, do: 86_400_000, else: 0)
  end

  defp now(ctx, ms), do: Agent.update(ctx.world, &%{&1 | now: ms})

  # A fresh beat of host_b at the clock's time: 4 free cores, fewer than the workstation's 8.
  defp beat(ctx) do
    Agent.update(ctx.world, fn w ->
      row = %{
        host: "host_b",
        os: :linux,
        cores: 4,
        memory: 16 * @gb,
        free_cores: 4,
        free_memory: 16 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + 1_000,
        expires_at: w.now + 2_000
      }

      put_in(w.beats["host_b"], row)
    end)
  end

  defp pool(id) do
    %{
      id: id,
      class: :heavy,
      module: "m",
      units: %{},
      holder: {"work", "job-" <> id},
      where: :pool,
      needs: %{},
      key: nil,
      local: {"run", id}
    }
  end

  defp start(ctx, opts \\ []), do: start_supervised!({Scheduler, Keyword.merge(ctx.opts, opts)})

  # The context with `changes` made to its pool's options.
  defp pool_with(ctx, changes),
    do: %{ctx | opts: Keyword.update!(ctx.opts, :pool, &Keyword.merge(&1, changes))}

  test "NoGrantClosed: inside its window the workstation is passed over, and used again outside",
       ctx do
    beat(ctx)
    s = start(ctx)

    # 12:00 UTC is 13:00 local, outside: the workstation ranks first by its free cores.
    assert {:ok, %{host: "ws"}} = Scheduler.request(s, pool("w1"))
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, "w1")})
    Scheduler.cue(s, %{topic: "jobs:ws"})

    # 23:30 UTC is 00:30 local, inside: the run goes to host_b, and the view says why.
    now(ctx, at("23:30"))
    beat(ctx)
    assert {:ok, %{host: "host_b"}} = Scheduler.request(s, pool("w2"))

    assert {:ok, [%{host: "ws", why: :quiet, since: nil, end_work: false}]} =
             Scheduler.held_hosts(s)
  end

  test "NoGrantClosed: a remote member inside its window is passed over, as one held is", ctx do
    s = start(pool_with(ctx, workstation: nil, quiet: %{"host_b" => [@night]}))

    # Its wait is 60 s and runs from its ask (F-874), so it ends 30 s past the window's end.
    now(ctx, at("07:29") + 30_000)
    beat(ctx)
    assert {:queued, _} = Scheduler.request(s, pool("w1"))
    assert {:ok, [%{host: "host_b", why: :quiet}]} = Scheduler.held_hosts(s)

    # 07:30 UTC is 08:30 local, the window's end, which it does not hold: a cue serves the queue.
    now(ctx, at("07:30"))
    beat(ctx)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "w1", {:ok, %{host: "host_b"}}}, scaled(5_000)
    assert {:ok, []} = Scheduler.held_hosts(s)
  end

  test "a window that crosses midnight holds both sides of it, in UTC with no database", ctx do
    night = [%{from: "22:00", to: "06:00", tz: "Etc/UTC"}]
    s = start(pool_with(ctx, quiet: %{"ws" => night}, time_zone_database: nil))

    for {time, next} <- [{"22:00", false}, {"23:59", false}, {"00:00", true}, {"05:59", true}] do
      now(ctx, at(time, next))
      assert {:ok, [%{host: "ws", why: :quiet}]} = Scheduler.held_hosts(s), time
    end

    for time <- ["06:00", "21:59", "12:00"] do
      now(ctx, at(time))
      assert {:ok, []} = Scheduler.held_hosts(s), time
    end

    # No beat of host_b: at 06:00 the workstation alone takes the run.
    now(ctx, at("06:00", true))
    assert {:ok, %{host: "ws"}} = Scheduler.request(s, pool("w1"))
  end

  test "WakeAfterWindow: a request waiting only on a window is granted at the first tick after it",
       ctx do
    # No beat of host_b: the workstation is the one member, and it is in its window, which
    # opens before the request's deadline, so it waits (F-635).
    now(ctx, at("07:00"))
    s = start(ctx, interval: 50, max_wait: 3_600_000)
    assert {:queued, _} = Scheduler.request(s, pool("w1"))

    # Nothing cues the window's end: the `interval:` tick serves the queue.
    now(ctx, at("07:30"))
    assert_receive {:lease, "w1", {:ok, %{host: "ws", holder: {"run", "w1"}}}}, scaled(5_000)
  end

  test "WindowKeepsWork: work granted before a window starts runs on through it", ctx do
    s = start(ctx)
    assert {:ok, %{id: id, host: "ws"}} = Scheduler.request(s, pool("w1"))

    now(ctx, at("23:00"))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert [%{id: ^id, released_at: nil}] = Scheduler.leases(s)
  end

  test "a quiet window out of shape stops the Scheduler, naming its member and why", ctx do
    Process.flag(:trap_exit, true)

    cases = [
      {%{"ws" => %{from: "00:00"}}, {"ws", :shape}},
      {%{"ws" => [%{from: "00:00", to: "08:30"}]}, {"ws", :shape}},
      {%{"ws" => [%{@night | to: "8:30"}]}, {"ws", :time}},
      {%{"ws" => [%{@night | to: "24:00"}]}, {"ws", :time}},
      {%{"ws" => [%{@night | to: "00:00"}]}, {"ws", :empty}},
      {%{"ws" => [%{@night | tz: "Nowhere/Zone"}]}, {"ws", {:unknown_tz, "Nowhere/Zone"}}},
      {%{"host_c" => [@night]}, {"host_c", :not_member}}
    ]

    for {quiet, why} <- cases do
      assert {:error, {:bad, :quiet, ^why}} =
               Scheduler.start_link(pool_with(ctx, quiet: quiet).opts)
    end

    no_database = put_in(ctx.opts, [:pool, :time_zone_database], nil)
    assert {:error, {:bad, :quiet, {"ws", :no_tz_database}}} = Scheduler.start_link(no_database)

    no_interval = Keyword.delete(ctx.opts, :interval)
    assert {:error, {:bad, :quiet, {"ws", :no_interval}}} = Scheduler.start_link(no_interval)
  end
end
