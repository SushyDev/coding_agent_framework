defmodule CodingAgentFramework.QuietLiftTest do
  @moduledoc """
  The operator lifts a host's running quiet window, sets it back, and holds a host past its windows
  (F-1003, `model/tla/HostQuiet.tla`), against a real `Scheduler` whose clock the test sets. The
  workstation "ws" is the one member, so a request waits for it alone. No tick comes in a test:
  the `interval:` is an hour. Each test is named for the rule of the model it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Pool.Quiet
  alias CodingAgentFramework.Scheduler

  @hour 3_600_000
  @day 24 * @hour

  # 22:00 to 06:00 UTC, across midnight.
  @night %{from: "22:00", to: "06:00", tz: "Etc/UTC"}

  defmodule Changes do
    @moduledoc """
    A stand-in zone database with one clock change a zone: `Test/Autumn` goes from two hours ahead
    of UTC to one at 01:00 UTC on 2026-10-25, so 02:00 to 03:00 comes twice. `Test/Spring` goes from
    one to two at 01:00 UTC on 2026-03-29, so 02:00 to 03:00 is skipped.
    """
    @behaviour Calendar.TimeZoneDatabase

    @zones %{
      "Test/Autumn" => {~N[2026-10-25 01:00:00], 7_200, 3_600},
      "Test/Spring" => {~N[2026-03-29 01:00:00], 3_600, 7_200}
    }

    @impl true
    def time_zone_period_from_utc_iso_days(days, zone) do
      with {:ok, {change, before, later}} <- zone(zone) do
        {y, m, d, h, min, s, _} = Calendar.ISO.naive_datetime_from_iso_days(days)
        utc = NaiveDateTime.new!(y, m, d, h, min, s)
        {:ok, period(if(NaiveDateTime.before?(utc, change), do: before, else: later))}
      end
    end

    @impl true
    def time_zone_periods_from_wall_datetime(wall, zone) do
      with {:ok, {change, before, later}} <- zone(zone) do
        ends = NaiveDateTime.add(change, before)
        starts = NaiveDateTime.add(change, later)
        wall = NaiveDateTime.new!(wall.year, wall.month, wall.day, wall.hour, wall.minute, 0)

        case {NaiveDateTime.before?(wall, ends), NaiveDateTime.before?(wall, starts)} do
          {true, true} -> {:ok, period(before)}
          {false, false} -> {:ok, period(later)}
          {true, false} -> {:ambiguous, period(before), period(later)}
          {false, true} -> {:gap, {period(before), ends}, {period(later), starts}}
        end
      end
    end

    defp zone(zone),
      do: with(:error <- Map.fetch(@zones, zone), do: {:error, :time_zone_not_found})

    defp period(offset), do: %{utc_offset: offset, std_offset: 0, zone_abbr: "T"}
  end

  setup do
    {:ok, clock} = Agent.start_link(fn -> at("2026-12-14T23:00") end)
    test = self()

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 2, {"slot", "mac"} => 1},
      holders: %{"work" => each_key(fn _ -> :live end), "run" => each_key(fn _ -> :live end)},
      notify: &send(test, {:cue, &1}),
      clock: fn -> Agent.get(clock, & &1) end,
      pool: [
        hosts: [],
        beats: fn -> [] end,
        workstation: %{os: "linux", cores: 8, mem: 32, has: [], units: %{"slot" => 1}},
        quiet: %{"ws" => [@night]},
        time_zone_database: Changes
      ],
      interval: @hour,
      max_wait: @day
    ]

    %{opts: opts, clock: clock}
  end

  # Wall-clock ms of a UTC time.
  defp at(text) do
    {:ok, t, 0} = DateTime.from_iso8601(text <> ":00Z")
    DateTime.to_unix(t, :millisecond)
  end

  defp now(ctx, text), do: now_ms(ctx, at(text))
  defp now_ms(ctx, ms), do: Agent.update(ctx.clock, fn _ -> ms end)

  defp start(ctx, opts \\ []), do: start_supervised!({Scheduler, Keyword.merge(ctx.opts, opts)})

  defp restart(ctx, opts \\ []) do
    :ok = stop_supervised(Scheduler)
    start(ctx, opts)
  end

  defp quiet(ctx, windows),
    do: Keyword.update!(ctx.opts, :pool, &Keyword.put(&1, :quiet, %{"ws" => windows}))

  defp ask(s, id, more \\ %{}) do
    req = %{
      id: id,
      class: :heavy,
      module: "m",
      units: %{},
      holder: {"work", id},
      where: :pool,
      needs: %{},
      key: nil,
      local: {"run", id}
    }

    Scheduler.request(s, Map.merge(req, more))
  end

  defp state(s) do
    {:ok, %{hosts: hosts}} = Scheduler.view(s)
    Enum.find(hosts, &(&1.host == "ws"))
  end

  test "WakeAfterLift: a lift serves a waiting request at once, cues, and shows until when",
       ctx do
    s = start(ctx)
    until = at("2026-12-15T06:00")
    assert {:queued, _} = ask(s, "w1")

    assert {:ok, [%{host: "ws", why: :quiet, until: ^until, since: nil}]} =
             Scheduler.held_hosts(s)

    assert %{state: :quiet, quiet: ^until, lifted: nil} = state(s)

    assert {:ok, {:lifted, ^until}} = Scheduler.release_host(s, "ws")
    assert_receive {:lease, "w1", {:ok, %{host: "ws"}}}, scaled(5_000)
    assert_receive {:cue, %{topic: "scheduler:ws", host: "ws", ids: []}}, scaled(5_000)

    since = at("2026-12-14T23:00")

    assert {:ok, [%{host: "ws", why: :lifted, until: ^until, since: ^since, end_work: false}]} =
             Scheduler.held_hosts(s)

    assert %{state: :lifted, quiet: nil, lifted: ^until} = state(s)

    # A second press changes nothing.
    assert {:ok, {:lifted, ^until}} = Scheduler.release_host(s, "ws")
  end

  test "LiftEnds: past the window's end the lift is gone, and the next window holds again", ctx do
    s = start(ctx)
    assert {:ok, {:lifted, _}} = Scheduler.release_host(s, "ws")

    now(ctx, "2026-12-15T05:59")
    assert {:ok, %{host: "ws"}} = ask(s, "w1")

    now(ctx, "2026-12-15T06:00")
    assert {:ok, []} = Scheduler.held_hosts(s)
    assert {:refused, :not_lifted} = Scheduler.resume_quiet(s, "ws")
    assert {:ok, :not_held} = Scheduler.release_host(s, "ws")

    now(ctx, "2026-12-15T22:00")
    assert {:ok, [%{why: :quiet}]} = Scheduler.held_hosts(s)
    assert {:queued, _} = ask(s, "w2")
  end

  test "a press as the window ends lifts its last moment, or finds no window", ctx do
    s = start(ctx)
    until = at("2026-12-15T06:00")

    now_ms(ctx, until - 1)
    assert {:ok, {:lifted, ^until}} = Scheduler.release_host(s, "ws")
    now_ms(ctx, until)
    assert {:ok, :not_held} = Scheduler.release_host(s, "ws")

    now(ctx, "2026-12-15T22:00")
    assert {:ok, [%{why: :quiet}]} = Scheduler.held_hosts(s)
  end

  test "HoldOutlasts: a hold stays past the window's end, until it is released", ctx do
    s = start(ctx)
    assert {:ok, :held} = Scheduler.hold_host(s, "ws", "hot")
    assert_receive {:cue, %{topic: "scheduler:ws", host: "ws", ids: []}}, scaled(5_000)

    now(ctx, "2026-12-15T12:00")
    assert {:ok, [%{why: "hot"}]} = Scheduler.held_hosts(s)
    assert {:refused, {:no_member, [{"ws", {:held, "hot"}}]}} = ask(s, "w1")

    assert {:ok, :released} = Scheduler.release_host(s, "ws")
    assert {:ok, %{host: "ws"}} = ask(s, "w2")
  end

  test "one release takes a hold away and lifts the window", ctx do
    s = start(ctx)
    until = at("2026-12-15T06:00")
    assert {:ok, :held} = Scheduler.hold_host(s, "ws", "hot")
    assert {:ok, {:lifted, ^until}} = Scheduler.release_host(s, "ws")
    assert {:ok, [%{why: :lifted}]} = Scheduler.held_hosts(s)
    assert {:ok, %{host: "ws"}} = ask(s, "w1")
  end

  test "HoldTakesLift: a hold takes the lift away, so a resume finds none", ctx do
    s = start(ctx)
    assert {:ok, {:lifted, _}} = Scheduler.release_host(s, "ws")
    assert {:ok, :held} = Scheduler.hold_host(s, "ws", "hot")
    assert {:refused, :not_lifted} = Scheduler.resume_quiet(s, "ws")
    assert {:ok, [%{why: "hot"}]} = Scheduler.held_hosts(s)
    assert {:refused, {:no_member, _}} = ask(s, "w1")
  end

  test "a resume sets the window back, and is refused where none is lifted", ctx do
    s = start(ctx)
    until = at("2026-12-15T06:00")
    assert {:refused, :not_lifted} = Scheduler.resume_quiet(s, "ws")
    assert {:refused, :not_lifted} = Scheduler.resume_quiet(s, "mac")
    assert {:refused, {:unknown_host, "zz"}} = Scheduler.resume_quiet(s, "zz")

    assert {:ok, {:lifted, ^until}} = Scheduler.release_host(s, "ws")
    assert_receive {:cue, %{host: "ws"}}, scaled(5_000)
    assert {:ok, {:quiet, ^until}} = Scheduler.resume_quiet(s, "ws")
    assert_receive {:cue, %{topic: "scheduler:ws", host: "ws", ids: []}}, scaled(5_000)
    assert {:ok, [%{why: :quiet}]} = Scheduler.held_hosts(s)
    assert {:queued, _} = ask(s, "w1")
  end

  test "LiftKept: a restart keeps a lift until its window ends, and no longer", ctx do
    s = start(ctx)
    assert {:ok, {:lifted, until}} = Scheduler.release_host(s, "ws")

    s = restart(ctx)
    assert {:ok, [%{why: :lifted, until: ^until}]} = Scheduler.held_hosts(s)
    assert {:ok, %{host: "ws"}} = ask(s, "w1")

    now(ctx, "2026-12-15T22:00")
    s = restart(ctx)
    assert {:ok, [%{why: :quiet}]} = Scheduler.held_hosts(s)
  end

  test "a lift never reaches past its own end when the config makes the window longer", ctx do
    s = start(ctx)
    assert {:ok, {:lifted, _}} = Scheduler.release_host(s, "ws")

    s = restart(ctx, quiet(ctx, [%{@night | to: "09:00"}]))
    assert {:ok, [%{why: :lifted}]} = Scheduler.held_hosts(s)

    now(ctx, "2026-12-15T06:00")
    until = at("2026-12-15T09:00")
    assert {:ok, [%{why: :quiet, until: ^until}]} = Scheduler.held_hosts(s)
    assert {:queued, _} = ask(s, "w1")
  end

  test "a window that never ends is not lifted, and a hold in it is released into it", ctx do
    all_day = [%{@night | from: "00:00", to: "12:00"}, %{@night | from: "12:00", to: "00:00"}]
    s = start(ctx, quiet(ctx, all_day))

    assert {:refused, {:endless, "ws"}} = Scheduler.release_host(s, "ws")
    assert {:ok, :held} = Scheduler.hold_host(s, "ws", "hot")
    assert {:ok, {:quiet, nil}} = Scheduler.release_host(s, "ws")
    assert {:ok, [%{why: :quiet, until: nil}]} = Scheduler.held_hosts(s)
  end

  describe "open, for work that may last" do
    test "counts the window it is in, one that comes, and a hold before both", ctx do
      s = start(ctx)
      until = at("2026-12-15T06:00")
      assert {:refused, {:quiet, ^until}} = Scheduler.open(s, "ws", 0)

      now(ctx, "2026-12-15T20:00")
      until = at("2026-12-16T06:00")
      assert :ok = Scheduler.open(s, "ws", 2 * @hour - 1)
      assert {:refused, {:quiet, ^until}} = Scheduler.open(s, "ws", 2 * @hour)

      assert {:ok, :held} = Scheduler.hold_host(s, "ws", "hot")
      assert {:refused, {:held, "hot"}} = Scheduler.open(s, "ws", 2 * @hour)
    end

    test "takes a lifted window as open, and the next one as closed", ctx do
      s = start(ctx)
      assert {:ok, {:lifted, _}} = Scheduler.release_host(s, "ws")
      assert :ok = Scheduler.open(s, "ws", 23 * @hour - 1)
      until = at("2026-12-16T06:00")
      assert {:refused, {:quiet, ^until}} = Scheduler.open(s, "ws", 23 * @hour)
    end

    test "counts the rest of a window that the config made longer than its lift", ctx do
      s = start(ctx)
      assert {:ok, {:lifted, _}} = Scheduler.release_host(s, "ws")
      s = restart(ctx, quiet(ctx, [%{@night | to: "09:00"}]))
      until = at("2026-12-15T09:00")
      assert :ok = Scheduler.open(s, "ws", 7 * @hour - 1)
      assert {:refused, {:quiet, ^until}} = Scheduler.open(s, "ws", 7 * @hour)
    end

    test "takes two windows end to end as one, lifted to the end of the second", ctx do
      s = start(ctx, quiet(ctx, [%{@night | to: "02:00"}, %{@night | from: "02:00"}]))
      until = at("2026-12-15T06:00")
      assert {:ok, {:lifted, ^until}} = Scheduler.release_host(s, "ws")
      assert :ok = Scheduler.open(s, "ws", 8 * @hour)
    end

    test "a host with no window is open; an unknown one and a time out of shape are refused",
         ctx do
      s = start(ctx)
      assert :ok = Scheduler.open(s, "mac", @day)
      assert {:refused, {:unknown_host, "zz"}} = Scheduler.open(s, "zz", 0)
      assert {:refused, {:bad, :ms}} = Scheduler.open(s, "ws", -1)
    end
  end

  test "two instances in one VM: a lift in one leaves the other's window", ctx do
    s = start(ctx)
    db = Path.join(test_dir(), "other.db")
    other = start_supervised!({Scheduler, Keyword.put(ctx.opts, :db, db)}, id: :other)

    assert {:ok, {:lifted, _}} = Scheduler.release_host(s, "ws")
    assert {:ok, [%{why: :lifted}]} = Scheduler.held_hosts(s)
    assert {:ok, [%{why: :quiet}]} = Scheduler.held_hosts(other)
    assert {:queued, _} = ask(other, "w1")
  end

  describe "over a clock change" do
    test "in both halves of the hour that comes twice, a lift ends at the window's next end",
         ctx do
      window = [%{from: "22:00", to: "02:30", tz: "Test/Autumn"}]
      s = start(ctx, quiet(ctx, window))
      {first, second} = {at("2026-10-25T00:30"), at("2026-10-25T01:30")}

      # 02:10 the first time: the window ends at the first 02:30.
      now(ctx, "2026-10-25T00:10")
      assert {:ok, {:lifted, ^first}} = Scheduler.release_host(s, "ws")
      now_ms(ctx, first)
      assert {:ok, []} = Scheduler.held_hosts(s)

      # 02:10 the second time: the window holds again, and ends at the second 02:30.
      now(ctx, "2026-10-25T01:10")
      assert {:ok, [%{why: :quiet, until: ^second}]} = Scheduler.held_hosts(s)
      assert {:ok, {:lifted, ^second}} = Scheduler.release_host(s, "ws")
      assert {:ok, %{host: "ws"}} = ask(s, "w1")
      now_ms(ctx, second)
      assert {:ok, []} = Scheduler.held_hosts(s)
    end

    test "a window whose end is skipped ends as the clock jumps, and its lift too", ctx do
      window = [%{from: "22:00", to: "02:30", tz: "Test/Spring"}]
      s = start(ctx, quiet(ctx, window))
      jump = at("2026-03-29T01:00")

      now(ctx, "2026-03-29T00:30")
      assert {:ok, {:lifted, ^jump}} = Scheduler.release_host(s, "ws")
      now_ms(ctx, jump)
      assert {:ok, []} = Scheduler.held_hosts(s)
    end

    test "a start in the hour that comes twice is the next one" do
      window = [%{from: "02:30", to: "08:00", tz: "Test/Autumn"}]
      second = at("2026-10-25T01:30")
      assert Quiet.starts(window, at("2026-10-25T01:10"), Changes) == second
    end
  end
end
