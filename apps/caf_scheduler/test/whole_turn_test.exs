defmodule CodingAgentFramework.WholeTurnTest do
  @moduledoc """
  A whole run gets its turn (F-969, `model/tla/Pool.tla`'s shapes "turn", "turns" and "load"),
  against a real `Scheduler`. The beats, the owner of the work and the clock are the test's. The
  beats' times stay the same, so a pass that comes for the clock alone is the edge's.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Pool.Turn
  alias CodingAgentFramework.Scheduler

  doctest Turn

  @gb 1_000_000_000
  @min 60_000
  @t0 1_000 * @min
  @hour 60 * @min
  @bound 30 * @min

  setup do
    world = %{now: @t0, ended: MapSet.new(), vetoes: %{}, free: %{}, late: %{}, beat_at: @t0 - 1}
    {:ok, world} = Agent.start_link(fn -> world end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1, "lock" => 1},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: [
        hosts: ["host_a", "host_b"],
        beats: fn -> Agent.get(world, &beats/1) end,
        lost: @hour,
        has: %{"host_a" => ["a"], "host_b" => ["b"]}
      ],
      queue_bound: 20,
      max_wait: 24 * @hour
    ]

    %{opts: opts, world: world}
  end

  defp beats(w) do
    for host <- ["host_a", "host_b"] do
      %{
        host: host,
        os: :linux,
        cores: 8,
        memory: 64 * @gb,
        free_cores: Map.get(w.free, host, 8),
        free_memory: 64 * @gb,
        veto: Map.get(w.vetoes, host, []),
        beat_at: w.beat_at,
        late_at: Map.get(w.late, host, @t0 + 48 * @hour),
        expires_at: @t0 + 72 * @hour
      }
    end
  end

  defp run(id, more) do
    Map.merge(
      %{
        id: id,
        class: :heavy,
        module: "m",
        units: %{},
        holder: {"work", id},
        where: :pool,
        needs: %{},
        key: nil
      },
      Map.new(more)
    )
  end

  defp small(id, host), do: run(id, needs: %{host: host})
  defp whole(id, more \\ []), do: run(id, Keyword.merge([needs: %{whole: true}], more))
  defp start(opts), do: start_supervised!({Scheduler, opts})
  defp set(ctx, more), do: Agent.update(ctx.world, &Map.merge(&1, Map.new(more)))
  defp cue(s), do: Scheduler.cue(s, %{topic: "jobs:ws"})

  defp ended(ctx, s, id) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, id)})
    cue(s)
  end

  defp after_bound(ctx, s, more \\ 0) do
    set(ctx, now: @t0 + @bound + more)
    cue(s)
  end

  defp whys(s) do
    {:ok, %{waiting: waiting}} = Scheduler.view(s, [])
    for %{id: id, why: {:members, whys}} <- waiting, into: %{}, do: {id, Map.new(whys)}
  end

  # Both hosts busy, host_a's lease the older, and the whole run "w" waits.
  defp busy(ctx, opts \\ nil) do
    s = start(opts || ctx.opts)
    for h <- ["host_a", "host_b"], do: assert({:ok, %{host: ^h}} = ask(s, small("on_" <> h, h)))
    assert {:queued, _} = ask(s, whole("w"))
    s
  end

  defp ask(s, req), do: Scheduler.request(s, req)

  test "past the bound, and not before, a host takes no new run until the whole one starts",
       ctx do
    s = busy(ctx)
    after_bound(ctx, s, -1)
    assert {:ok, _} = ask(s, small("r1", "host_a"))
    ended(ctx, s, "r1")

    # That was the newest grant, so host_b is kept.
    after_bound(ctx, s)
    assert {:queued, %{members: members}} = ask(s, small("r2", "host_b"))
    assert {"host_b", {:kept, "w"}} in members
    assert %{"w" => %{"host_a" => :full, "host_b" => {:full, :kept}}} = whys(s)

    # The other host takes runs as before.
    assert {:ok, %{host: "host_a"}} = ask(s, run("r3", []))

    ended(ctx, s, "on_host_b")
    assert_receive {:lease, "w", {:ok, %{host: "host_b"}}}, scaled(5_000)
    refute_received {:lease, "r2", _}
    assert %{"r2" => %{"host_b" => :full}} = whys(s)
    ended(ctx, s, "w")
    assert_receive {:lease, "r2", {:ok, %{host: "host_b"}}}, scaled(5_000)
  end

  test "the text of both sides names the host and the request", ctx do
    s = busy(ctx)
    after_bound(ctx, s)
    assert {:queued, %{members: off}} = ask(s, small("r1", "host_a"))
    cue(s)
    assert {:ok, {:members, own}} = Scheduler.said(s, "w")

    assert Scheduler.Pool.line(own) ==
             "host_a full: takes no new run until this one starts; host_b full"

    assert Scheduler.Pool.line(off) ==
             "host_a kept for w, which needs the whole host; host_b lacks host"

    assert {:ok, {:members, ^off}} = Scheduler.said(s, "r1")
    assert {:ok, nil} = Scheduler.said(s, "none")
  end

  test "a landing goes to the kept host, which stays kept", ctx do
    s = busy(ctx)
    after_bound(ctx, s)
    assert {:ok, %{host: "host_a"}} = ask(s, Map.put(small("l1", "host_a"), :class, :landing))
    assert %{"w" => %{"host_a" => {:full, :kept}}} = whys(s)
    # A minute on, its turn has not begun again.
    after_bound(ctx, s, @min)
    ended(ctx, s, "on_host_a")
    assert %{"w" => %{"host_a" => {:full, :kept_landing}} = own} = whys(s)

    assert Scheduler.Pool.line(Map.take(own, ["host_a"])) ==
             "host_a full: takes no new run until this one starts, but a landing runs there"

    assert {:queued, _} = ask(s, small("r1", "host_a"))
    ended(ctx, s, "l1")
    assert_receive {:lease, "w", {:ok, %{host: "host_a"}}}, scaled(5_000)
  end

  test "the turn comes at its time with no other event", ctx do
    # The whole run leaves the free host_b for the faster host_a, until it has its turn.
    times = [%{host: "host_a", duration: @min}, %{host: "host_b", duration: @hour}]
    pool = Keyword.merge(ctx.opts[:pool], history: fn _key -> times end, whole_after: 50)
    s = start(Keyword.put(ctx.opts, :pool, pool))
    assert {:ok, _} = ask(s, %{small("on_a", "host_a") | key: "k"})
    assert {:queued, %{members: members}} = ask(s, whole("w", key: "k"))
    assert {"host_b", {:slower, "host_a", _}} = List.keyfind(members, "host_b", 0)
    set(ctx, now: @t0 + 50)
    assert_receive {:lease, "w", {:ok, %{host: "host_b"}}}, scaled(5_000)
  end

  test "a request refused at its deadline, or whose caller died, keeps no host", ctx do
    s = start(ctx.opts)
    for h <- ["host_a", "host_b"], do: assert({:ok, _} = ask(s, small("on_" <> h, h)))
    first = [first: @t0 - @bound]

    assert {:queued, _} = ask(s, whole("w1", [wait: scaled(500)] ++ first))
    assert {:queued, _} = ask(s, small("r1", "host_a"))
    assert_receive {:lease, "w1", {:refused, _}}, scaled(5_000)
    assert_receive {:lease, "r1", {:ok, %{host: "host_a"}}}, scaled(5_000)

    test = self()

    # A canceled run's caller ends too: that is how the queue hears of it.
    caller =
      spawn(fn ->
        send(test, {:asked, ask(s, whole("w2", first))})
        receive do: (:end -> :ok)
      end)

    assert_receive {:asked, {:queued, _}}, scaled(5_000)
    assert {:queued, _} = ask(s, small("r2", "host_b"))
    send(caller, :end)
    assert_receive {:lease, "r2", {:ok, %{host: "host_b"}}}, scaled(5_000)
  end

  test "a host that goes out is not kept, the next one is, and it is kept again once back", ctx do
    s = busy(ctx)
    after_bound(ctx, s)
    kept = fn -> for {host, {:full, :kept}} <- whys(s)["w"], do: host end
    assert kept.() == ["host_a"]

    set(ctx, vetoes: %{"host_a" => [{:cpu, 95.0, 90.0}]})
    assert kept.() == ["host_b"]
    set(ctx, vetoes: %{})
    assert kept.() == ["host_a"]

    set(ctx, late: %{"host_a" => @t0})
    assert kept.() == ["host_b"]
    set(ctx, late: %{})
    assert kept.() == ["host_a"]

    [%{id: id} | _] = for l <- Scheduler.leases(s), l.host == "host_a", do: l
    Scheduler.away(s, id)
    assert kept.() == ["host_b"]
    set(ctx, beat_at: @t0 + 2 * @bound)
    assert kept.() == ["host_a"]

    assert {:ok, :held} = Scheduler.hold_host(s, "host_a", "work on it")
    assert kept.() == ["host_b"]
  end

  test "a host that holds the request's own older job is not kept", ctx do
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, Map.put(small("on_a", "host_a"), :run, "own"))
    assert {:ok, _} = ask(s, small("on_b", "host_b"))
    assert {:queued, _} = ask(s, whole("w", run: "own", first: @t0 - @bound))
    assert %{"w" => %{"host_a" => :busy, "host_b" => {:full, :kept}}} = whys(s)
  end

  test "a quiet host is not kept", ctx do
    all_day = [%{from: "00:00", to: "23:59", tz: "Etc/UTC"}]
    opts = put_in(ctx.opts, [:pool, :quiet], %{"host_a" => all_day})
    s = start(Keyword.put(opts, :interval, @hour))
    assert {:ok, _} = ask(s, small("on_b", "host_b"))
    assert {:queued, _} = ask(s, whole("w", first: @t0 - @bound))
    assert %{"w" => %{"host_a" => {:quiet, _}, "host_b" => {:full, :kept}}} = whys(s)
  end

  test "of two whole runs the older one has the turn, and the younger one when it cannot", ctx do
    s = busy(ctx)
    set(ctx, now: @t0 + 1)
    assert {:queued, _} = ask(s, whole("w2"))
    after_bound(ctx, s, 1)
    assert %{"w" => own, "w2" => other} = whys(s)
    assert own == %{"host_a" => {:full, :kept}, "host_b" => :full}
    assert other == %{"host_a" => {:kept, "w"}, "host_b" => :full}

    # The older one needs host_a's label, and host_a is vetoed.
    needs = %{whole: true, has: ["a"]}
    assert {:queued, _} = ask(s, run("w3", needs: needs, first: @t0 - @hour))
    set(ctx, vetoes: %{"host_a" => [{:cpu, 95.0, 90.0}]})
    assert %{"w3" => %{"host_b" => {:lacks, ["a"]}}, "w" => own, "w2" => other} = whys(s)
    assert {own["host_b"], other["host_b"]} == {{:full, :kept}, {:kept, "w"}}
  end

  test "the kept host does not change as leases come and go on the other", ctx do
    s = busy(ctx)
    after_bound(ctx, s)

    for n <- 1..3 do
      id = "r#{n}"
      assert {:ok, %{host: "host_b"}} = ask(s, small(id, "host_b"))
      ended(ctx, s, if(n == 1, do: "on_host_b", else: "r#{n - 1}"))
      assert %{"w" => %{"host_a" => {:full, :kept}, "host_b" => :full}} = whys(s)
    end
  end

  test "a host with no lease that stays full by its measure is kept 10 minutes, no longer",
       ctx do
    s = start(ctx.opts)
    for h <- ["host_a", "host_b"], do: assert({:ok, _} = ask(s, small("on_" <> h, h)))
    # The last beat still shows the run that ended.
    set(ctx, free: %{"host_a" => 2, "host_b" => 2})
    needs = %{whole: true, cores: 4}
    assert {:queued, _} = ask(s, run("w", needs: needs, first: @t0 - @bound))
    ended(ctx, s, "on_host_a")
    assert %{"w" => %{"host_a" => {:full, :kept}}} = whys(s)

    due = @t0 + 10 * @min
    set(ctx, now: due - 50)
    assert {:queued, _} = ask(s, small("r1", "host_a"))
    # No cue: the pass's own timer ends it.
    set(ctx, now: due)
    assert_receive {:lease, "r1", {:ok, %{host: "host_a"}}}, scaled(5_000)
    assert %{"w" => %{"host_b" => {:full, :kept}}} = whys(s)

    # A small run that ends on the loaded host does not bring the turn back there.
    ended(ctx, s, "r1")
    assert %{"w" => %{"host_a" => :full, "host_b" => {:full, :kept}}} = whys(s)
  end

  test "a whole run whose own units are taken keeps no host", ctx do
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, small("on_a", "host_a"))
    assert {:ok, _} = ask(s, %{small("on_b", "host_b") | units: %{"lock" => 1}})
    assert {:queued, _} = ask(s, whole("w", units: %{"lock" => 1}, first: @t0 - @bound))
    assert {:ok, %{host: "host_a"}} = ask(s, small("r1", "host_a"))
  end

  test "a whole run held off by the units kept for landings keeps no host", ctx do
    more = [
      resources: %{"slot" => 1, "lock" => 2},
      landing_reserve: %{resource: "lock", reserve: 1}
    ]

    s = start(Keyword.merge(ctx.opts, more))
    assert {:ok, _} = ask(s, small("on_a", "host_a"))
    assert {:ok, _} = ask(s, %{small("on_b", "host_b") | units: %{"lock" => 1}})
    assert {:queued, _} = ask(s, whole("w", units: %{"lock" => 1}, first: @t0 - @bound))
    assert {:ok, %{host: "host_a"}} = ask(s, small("r1", "host_a"))
  end

  test "with its turn it takes the kept host, and waits for no faster one", ctx do
    times = [%{host: "host_a", duration: @hour}, %{host: "host_b", duration: @min}]
    opts = put_in(ctx.opts, [:pool, :history], fn _key -> times end)
    s = start(opts)
    assert {:ok, _} = ask(s, small("on_a", "host_a"))
    assert {:ok, _} = ask(s, %{small("on_b", "host_b") | key: "k"})
    assert {:queued, _} = ask(s, whole("w", key: "k", first: @t0 - @bound))
    ended(ctx, s, "on_a")
    assert_receive {:lease, "w", {:ok, %{host: "host_a"}}}, scaled(5_000)
  end

  test "after a restart the request asked again with its first ask's time has its turn", ctx do
    s = busy(ctx)
    after_bound(ctx, s)
    :ok = stop_supervised(Scheduler)
    s2 = start(ctx.opts)
    assert s2 != s
    assert {:queued, _} = ask(s2, whole("w", first: @t0))
    assert {:queued, %{members: members}} = ask(s2, small("r1", "host_a"))
    assert {"host_a", {:kept, "w"}} in members
  end

  test "a bound out of shape stops the start", ctx do
    Process.flag(:trap_exit, true)

    for bad <- [0, nil, :infinity] do
      opts = put_in(ctx.opts, [:pool, :whole_after], bad)
      assert {:error, {:bad, :pool}} = Scheduler.start_link(opts)
    end
  end
end
