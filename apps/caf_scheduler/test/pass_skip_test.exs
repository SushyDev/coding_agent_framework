defmodule CodingAgentFramework.PassSkipTest do
  @moduledoc """
  A check skips a pass that would decide the same (F-941, `PassSkip.tla`), against a real
  `Scheduler`. The heal is off but where a test is about it, so a fact or a time the mark forgets
  fails its test. A pass and a statement are counted by a trace of the `Scheduler`'s own calls:
  `Queue.next/8` decides once a pass. The beats, the history, the owners, the rooms and the clock
  are the test's; every time is minutes ahead, so no timer of the `Scheduler` fires by itself.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Scheduler, Store}
  alias CodingAgentFramework.Scheduler.{Mark, Queue}

  doctest Mark

  @gb 1_000_000_000
  @min 60_000
  @hour 60 * @min
  # 2026-12-14T00:00:00Z.
  @t0 1_797_206_400_000

  setup do
    world = %{now: @t0, beats: %{}, history: %{}, work: %{}, rooms: %{}, level: 0}
    {:ok, world} = Agent.start_link(fn -> world end)
    get = fn key, id, default -> Agent.get(world, &Map.get(Map.fetch!(&1, key), id, default)) end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"seat" => 1},
      holders: %{"work" => each_key(&get.(:work, &1, :live))},
      allowance: &get.(:rooms, &1, :room),
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: [
        hosts: ["a", "b"],
        beats: fn ->
          Agent.get(world, &if(is_map(&1.beats), do: Map.values(&1.beats), else: &1.beats))
        end,
        history: &get.(:history, &1, []),
        lost: 100 * @hour
      ],
      queue_bound: 10,
      age: nil,
      max_wait: 100 * @hour,
      heal: nil
    ]

    %{opts: opts, world: world}
  end

  defp set(ctx, key, value), do: Agent.update(ctx.world, &Map.put(&1, key, value))
  defp put(ctx, key, id, v), do: Agent.update(ctx.world, &put_in(&1, [key, id], v))

  defp beat(ctx, host, more \\ []) do
    row = %{
      host: host,
      os: :linux,
      cores: 4,
      memory: 16 * @gb,
      free_cores: 4,
      free_memory: 16 * @gb,
      veto: [],
      beat_at: @t0,
      late_at: @t0 + 50 * @hour,
      expires_at: @t0 + 60 * @hour
    }

    put(ctx, :beats, host, Map.merge(row, Map.new(more)))
  end

  defp pool(id, more \\ []) do
    Map.merge(
      %{id: id, class: :heavy, module: "m", units: %{}, holder: {"work", id}, where: :pool},
      Map.new([needs: %{cores: 4}, key: "suite"] ++ more)
    )
  end

  defp seat(id, more \\ []) do
    Map.merge(
      %{id: id, class: :delegate, module: "m", units: %{"seat" => 1}, holder: {"work", id}},
      Map.new(more)
    )
  end

  # The `Scheduler` with its calls traced, by this test's own session.
  defp start(ctx, more) do
    s = start_supervised!({Scheduler, Keyword.merge(ctx.opts, more)})
    # A module not loaded yet has no function to trace.
    Enum.each([Queue, Store], &Code.ensure_loaded!/1)
    session = :trace.session_create(:pass_skip, self(), [])
    :trace.process(session, s, true, [:call])
    :trace.function(session, {Queue, :next, 8}, true, [:local])
    :trace.function(session, {Store, :query, 4}, true, [:local])
    on_exit(fn -> :trace.session_destroy(session) end)
    {s, session}
  end

  # What the `Scheduler` did since the last look, once every message before this one was served.
  defp calls({s, session}) do
    :sys.get_state(s, scaled(10_000))
    ref = :trace.delivered(session, s)
    assert_receive {:trace_delivered, ^s, ^ref}, scaled(5_000)
    Enum.group_by(traced(s, []), &elem(&1, 0), &elem(&1, 1))
  end

  defp traced(s, calls) do
    receive do
      {:trace, ^s, :call, {Queue, :next, _}} -> traced(s, [{:pass, 1} | calls])
      {:trace, ^s, :call, {Store, :query, [_, sql | _]}} -> traced(s, [{:sql, sql} | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end

  # One check: `:skipped`, or `:passed`.
  defp check({s, _} = traced) do
    calls(traced)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    if calls(traced)[:pass], do: :passed, else: :skipped
  end

  # An ask is served before its caller is written to its entry, a fact of its own: the first check
  # after it passes, and the next ones find nothing new.
  defp settled(traced) do
    check(traced)
    assert check(traced) == :skipped
  end

  # No fact changes from here: the check just before `time` skips its pass, the one at it passes.
  defp edge(ctx, traced, time) do
    settled(traced)
    set(ctx, :now, time - 1)
    assert check(traced) == :skipped
    set(ctx, :now, time)
    assert check(traced) == :passed
  end

  # A pool request that waits, as `a`'s only lease takes all its cores, and a mark kept.
  defp waiting(ctx, more \\ []) do
    beat(ctx, "a")
    {s, _} = traced = start(ctx, more)
    assert {:ok, %{host: "a"} = lease} = Scheduler.request(s, pool("held"))
    assert {:queued, _} = Scheduler.request(s, pool("r1"))
    if Keyword.get(more, :heal) == nil, do: settled(traced)
    {traced, lease}
  end

  describe "the reads" do
    test "a pass reads the same with one and with six requests waiting", ctx do
      {{s, _} = traced, _} = waiting(ctx)

      sql = fn time ->
        calls(traced)
        beat(ctx, "a", beat_at: time, free_cores: 1)
        Scheduler.cue(s, %{topic: "jobs:ws"})
        assert %{pass: [1], sql: sql} = calls(traced)
        sql
      end

      one = sql.(@t0 + 1)
      for n <- 2..6, do: assert({:queued, _} = Scheduler.request(s, pool("r#{n}")))
      assert length(state_of(s).entries) == 6
      assert sql.(@t0 + 2) == one

      # The whole check reads the leases once.
      assert [_] = Enum.filter(one, &(&1 =~ "FROM leases WHERE" and &1 =~ "released_at IS NULL"))
    end

    test "a check with nothing new passes nothing, and neither does one with nobody waiting",
         ctx do
      {{s, _} = traced, _} = waiting(ctx)
      assert for(_ <- 1..3, do: check(traced)) == [:skipped, :skipped, :skipped]

      put(ctx, :work, "r1", :ended)
      put(ctx, :work, "held", :ended)
      assert check(traced) == :passed
      assert_receive {:lease, "r1", {:ok, _}}
      assert state_of(s).entries == []
      assert check(traced) == :skipped
    end

    test "a write of the check itself is read again before its pass", ctx do
      {{s, _}, %{id: id}} = waiting(ctx)
      put(ctx, :work, "held", :ended)
      Scheduler.cue(s, %{topic: "jobs:ws"})
      assert_receive {:lease, "r1", {:ok, %{host: "a"}}}, scaled(5_000)
      assert %{released_at: at} = Enum.find(Scheduler.leases(s), &(&1.id == id))
      assert is_integer(at)
    end
  end

  describe "a fact that changed brings a pass" do
    test "a beat, which frees a host", ctx do
      {traced, _} = waiting(ctx)
      beat(ctx, "b")
      assert check(traced) == :passed
      assert_receive {:lease, "r1", {:ok, %{host: "b"}}}
    end

    test "a history", ctx do
      {traced, _} = waiting(ctx)
      put(ctx, :history, "suite", [%{host: "a", duration: @min}])
      assert check(traced) == :passed
      assert check(traced) == :skipped
    end

    test "an account with no room left", ctx do
      {{s, _} = traced, _} = waiting(ctx)
      assert {:ok, _} = Scheduler.request(s, seat("s1"))
      assert {:queued, _} = Scheduler.request(s, seat("s2", account: "one"))
      settled(traced)
      put(ctx, :rooms, "one", {:spent, @t0 + @hour})
      assert check(traced) == :passed
      assert_receive {:lease, "s2", {:refused, {:allowance, _}}}
    end

    test "a host marked away, which is no pass of its own", ctx do
      {{s, _} = traced, %{id: id}} = waiting(ctx)
      assert {:ok, "a"} = Scheduler.away(s, id)
      assert check(traced) == :passed
      assert check(traced) == :skipped
    end

    test "a lease's start and end, a host held and freed: each passes at once", ctx do
      {{s, _} = traced, _} = waiting(ctx)
      now? = fn -> calls(traced)[:pass] != nil end
      now?.()

      assert {:ok, _} = Scheduler.request(s, seat("s1"))
      assert now?.()
      assert {:ok, :held} = Scheduler.hold_host(s, "b", "hand")
      assert now?.()
      assert {:ok, :released} = Scheduler.release_host(s, "b")
      assert now?.()
      refute now?.()

      # The end of a lease is read by the check that asks its owner.
      put(ctx, :work, "s1", :ended)
      assert check(traced) == :passed
      assert check(traced) == :skipped
    end

    test "a deadline, which passes at once", ctx do
      {{s, _} = traced, _} = waiting(ctx)
      assert {:queued, _} = Scheduler.request(s, pool("late", wait: scaled(500)))
      calls(traced)
      assert_receive {:lease, "late", {:refused, _}}, scaled(5_000)
      assert calls(traced)[:pass]
      assert check(traced) == :skipped
      assert [%{req: %{id: "r1"}}] = state_of(s).entries
    end

    test "a gate of the pressure", ctx do
      test = self()

      read = fn ->
        send(test, :read)
        {:ok, Agent.get(ctx.world, & &1.level)}
      end

      pressure = [source: {:level, read}, name: "kernel", interval: 5, window: 0]
      {{_, _} = traced, _} = waiting(ctx, pressure: pressure, notify: &send(test, {:cue, &1}))
      assert_receive :read
      assert check(traced) == :skipped
      set(ctx, :level, 4)
      assert_receive {:cue, %{pressure: :severe}}, scaled(5_000)
      assert calls(traced)[:pass]
      assert check(traced) == :skipped
    end
  end

  describe "a time that comes brings a pass, by the test's clock and with no heal" do
    test "a beat goes late", ctx do
      {traced, _} = waiting(ctx)
      beat(ctx, "b", free_cores: 1, late_at: @t0 + @hour)
      assert check(traced) == :passed
      edge(ctx, traced, @t0 + @hour)
    end

    test "a quiet window starts, and ends", ctx do
      quiet = %{"b" => [%{from: "01:00", to: "02:00", tz: "Etc/UTC"}]}
      pool = Keyword.put(ctx.opts[:pool], :quiet, quiet)
      {traced, _} = waiting(ctx, pool: pool, interval: 100 * @hour)
      edge(ctx, traced, @t0 + @hour)

      # Free now, but for the window.
      beat(ctx, "b")
      assert check(traced) == :passed
      edge(ctx, traced, @t0 + 2 * @hour)
      assert_receive {:lease, "r1", {:ok, %{host: "b"}}}
    end

    # F-1003: a lift keeps its own end when the config makes its window longer.
    test "a lift ends in a window that goes on", ctx do
      quiet = fn to ->
        windows = %{"b" => [%{from: "00:00", to: to, tz: "Etc/UTC"}]}
        [pool: Keyword.put(ctx.opts[:pool], :quiet, windows), interval: 100 * @hour]
      end

      s = start_supervised!({Scheduler, Keyword.merge(ctx.opts, quiet.("01:00"))})
      assert {:ok, {:lifted, until}} = Scheduler.release_host(s, "b")
      assert until == @t0 + @hour
      :ok = stop_supervised(Scheduler)

      {{s, _} = traced, _} = waiting(ctx, quiet.("03:00"))
      # The pass's timer goes off at the lift's end, not at the window's.
      assert :sys.get_state(s, scaled(5_000)).mark.edge == @t0 + @hour
      edge(ctx, traced, @t0 + @hour)
    end

    test "a request's age puts it first in its class", ctx do
      {s, _} = traced = start(ctx, age: @hour)
      assert {:ok, _} = Scheduler.request(s, seat("s1"))
      assert {:queued, _} = Scheduler.request(s, seat("s2"))
      edge(ctx, traced, @t0 + @hour)
    end

    test "a heavy run waited half its class's wait", ctx do
      {traced, _} = waiting(ctx, max_wait: 2 * @hour)
      edge(ctx, traced, @t0 + @hour)
    end

    test "a wait for a faster host is worth it no more", ctx do
      rows = for {host, d} <- [{"a", 10 * @min}, {"b", 50 * @min}], do: %{host: host, duration: d}
      put(ctx, :history, "suite", rows)
      {{s, _} = traced, _} = waiting(ctx)
      beat(ctx, "b")
      assert check(traced) == :passed

      assert {:ok, %{waiting: [%{why: {:members, whys}}]}} = Scheduler.view(s, [])
      assert {"b", {:slower, "a", _until}} = List.keyfind(whys, "b", 0)
      # The lease on a is expected to end after 10 minutes.
      edge(ctx, traced, @t0 + 10 * @min)
    end

    test "a lease outlasts its estimate, and its time so far grows from then", ctx do
      short = %{resource: "slot", reserve: 1, under: @hour}
      {s, _} = traced = start(ctx, resources: %{"slot" => 2}, short: short)
      run = &seat(&1, class: :heavy, units: %{"slot" => 1}, key: "land", bound: 30 * @min)
      assert {:ok, %{short: true}} = Scheduler.request(s, run.("s1"))
      assert {:ok, %{short: true}} = Scheduler.request(s, run.("s2"))
      assert {:queued, _} = Scheduler.request(s, run.("s3"))

      edge(ctx, traced, @t0 + 30 * @min + 1)
      # Its estimate is another at every check: no mark.
      assert check(traced) == :passed
    end
  end

  describe "no mark is kept" do
    for {what, key, no_answer} <- [
          {"the beats", :beats, {:unknown, :busy}},
          {"a history", :history, %{"suite" => {:unknown, :busy}}},
          {"an account", :rooms, %{"one" => {:unknown, :unread}}},
          {"an owner", :work, %{"s1" => {:unknown, :timeout}}}
        ] do
      test "from #{what} that gave no answer", ctx do
        {{s, _} = traced, _} = waiting(ctx)
        assert {:ok, _} = Scheduler.request(s, seat("s1"))
        assert {:queued, _} = Scheduler.request(s, seat("s2", account: "one"))
        settled(traced)
        answers = Agent.get(ctx.world, &Map.fetch!(&1, unquote(key)))

        set(ctx, unquote(key), unquote(Macro.escape(no_answer)))
        assert [check(traced), check(traced)] == [:passed, :passed]
        assert state_of(s).mark == nil
        set(ctx, unquote(key), answers)
        assert [check(traced), check(traced)] == [:passed, :skipped]
      end
    end

    test "from an owner's fixed answer a mark is, as it decides nothing", ctx do
      {traced, _} = waiting(ctx)

      capture_log(fn ->
        put(ctx, :work, "held", {:unknown, :not_mine})
        assert check(traced) == :skipped
      end)
    end

    test "while a request held back for a faster host has others ahead of it", ctx do
      rows = for {host, d} <- [{"a", 10 * @min}, {"b", 50 * @min}], do: %{host: host, duration: d}
      put(ctx, :history, "suite", rows)
      {{s, _} = traced, _} = waiting(ctx)
      beat(ctx, "b")
      assert check(traced) == :passed
      assert check(traced) == :skipped
      assert {:queued, _} = Scheduler.request(s, pool("r2"))
      assert [check(traced), check(traced)] == [:passed, :passed]
    end

    test "by a pass that met a busy store, and the next check grants", ctx do
      {{s, _}, _} = waiting(ctx)
      assert state_of(s).mark != nil
      {:ok, held} = Store.hold(ctx.opts[:db])
      beat(ctx, "b")

      capture_log(fn ->
        Scheduler.cue(s, %{topic: "jobs:ws"})
        assert %{mark: nil, busy: %{skipped: n}} = :sys.get_state(s, scaled(30_000))
        assert n > 0
      end)

      Store.let_go(held)
      Scheduler.cue(s, %{topic: "jobs:ws"})
      assert_receive {:lease, "r1", {:ok, %{host: "b"}}}, scaled(10_000)
    end
  end

  describe "the heal" do
    test "passes whatever the check read, and says nothing when nothing was missed", ctx do
      {{_, _} = traced, _} = waiting(ctx, heal: 0)
      log = capture_log(fn -> assert [check(traced), check(traced)] == [:passed, :passed] end)
      refute log =~ "checks missed"
    end

    test "logs what it changed when a time was missed, and grants", ctx do
      quiet = %{"b" => [%{from: "00:00", to: "01:00", tz: "Etc/UTC"}]}
      pool = Keyword.put(ctx.opts[:pool], :quiet, quiet)
      beat(ctx, "b")
      {{s, _} = traced, _} = waiting(ctx, pool: pool, interval: 100 * @hour, heal: @hour)

      settled(traced)
      # The mark forgets its edge, as one with a time nobody named would.
      :sys.replace_state(s, &put_in(&1.mark.edge, nil), scaled(5_000))
      set(ctx, :now, @t0 + @hour)
      assert check(traced) == :skipped

      :sys.replace_state(
        s,
        &put_in(&1.mark.heal_at, System.monotonic_time(:millisecond)),
        scaled(5_000)
      )

      log = capture_log(fn -> assert check(traced) == :passed end)
      assert log =~ "the scheduler's checks missed: r1 left the queue"
      assert_receive {:lease, "r1", {:ok, %{host: "b"}}}
    end

    test "a heal out of shape stops the start", ctx do
      Process.flag(:trap_exit, true)
      assert {:error, {:bad, :heal}} = Scheduler.start_link(Keyword.put(ctx.opts, :heal, -1))
    end
  end
end
