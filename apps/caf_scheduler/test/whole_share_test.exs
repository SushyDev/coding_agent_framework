defmodule CodingAgentFramework.WholeShareTest do
  @moduledoc """
  A whole run that accepts a share (F-1030, `model/tla/Pool.tla`'s shapes "share" and "shares"),
  against a real `Scheduler`. The beats, the owner of the work and the clock are the test's.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Pool.{Place, Turn}
  alias CodingAgentFramework.Scheduler
  alias CodingAgentFramework.Store

  @gb 1_000_000_000
  @min 60_000
  @t0 1_000 * @min
  @hour 60 * @min
  @bound 30 * @min

  # A run of the whole host's eight cores, which takes four of them instead.
  @share %{cores: 4, mem_per_core: @gb}
  @either %{whole: true, cores: 8, mem_per_core: @gb, share: @share}

  setup do
    world = %{now: @t0, ended: MapSet.new(), beat_at: @t0 - 1}
    world = Map.merge(world, %{vetoes: %{}, free: %{}, late: %{}, cores: %{}})
    {:ok, world} = Agent.start_link(fn -> world end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 2},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: [
        hosts: ["host_a", "host_b"],
        beats: fn -> Agent.get(world, &beats/1) end,
        lost: 72 * @hour,
        has: %{"host_a" => ["a"]}
      ],
      queue_bound: 20,
      max_wait: 24 * @hour
    ]

    %{opts: opts, world: world}
  end

  defp beats(w) do
    for host <- ["host_a", "host_b", "host_c"] do
      %{
        host: host,
        os: :linux,
        cores: Map.get(w.cores, host, 8),
        memory: 64 * @gb,
        free_cores: Map.get(w.free, host, 8),
        free_memory: 64 * @gb,
        veto: Map.get(w.vetoes, host, []),
        beat_at: w.beat_at,
        late_at: Map.get(w.late, host, @t0 + 48 * @hour),
        expires_at: @t0 + 96 * @hour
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
  defp either(id, more \\ []), do: run(id, Keyword.merge([needs: @either], more))
  defp strict(id, more \\ []), do: run(id, Keyword.merge([needs: %{whole: true, cores: 8}], more))
  defp start(opts), do: start_supervised!({Scheduler, opts})
  defp set(ctx, more), do: Agent.update(ctx.world, &Map.merge(&1, Map.new(more)))
  defp cue(s), do: Scheduler.cue(s, %{topic: "jobs:ws"})
  defp ask(s, req), do: Scheduler.request(s, req)
  defp gone(host), do: %{late: %{host => @t0}}

  defp ended(ctx, s, id) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, id)})
    cue(s)
  end

  defp after_bound(ctx, s) do
    set(ctx, now: @t0 + @bound)
    cue(s)
  end

  defp whys(s) do
    {:ok, %{waiting: waiting}} = Scheduler.view(s, [])
    for %{id: id, why: {:members, whys}} <- waiting, into: %{}, do: {id, Map.new(whys)}
  end

  # What the lease of `id` says was granted: its host, whether whole, and its cores.
  defp got(s, id) do
    [%{host: host, needs: needs}] = for l <- Scheduler.leases(s), l.holder == {"work", id}, do: l
    {host, needs.whole, needs.cores}
  end

  # The pool hosts busy, host_a's lease the oldest, and the run "w" waits for a whole one.
  defp busy(ctx, opts \\ nil) do
    s = start(opts || ctx.opts)

    for h <- (opts || ctx.opts)[:pool][:hosts],
        do: assert({:ok, %{host: ^h}} = ask(s, small("on_" <> h, h)))

    assert {:queued, %{members: members}} = ask(s, either("w"))
    assert Enum.all?(members, &match?({_host, :full}, &1))
    s
  end

  defp assert_share(s, id, host) do
    assert_receive {:lease, ^id, {:ok, %{host: ^host}}}, scaled(5_000)
    assert got(s, id) == {host, false, 4}
  end

  test "a share out of shape, larger than the whole need or without one is refused by name",
       ctx do
    s = start(ctx.opts)

    for needs <- [
          %{@either | whole: false},
          %{@either | cores: 2},
          %{@either | mem_per_core: 1},
          %{@either | share: %{cores: 4}},
          %{@either | share: Map.put(@share, :has, [])},
          %{@either | share: %{@share | cores: 0}},
          %{@either | share: %{@share | mem_per_core: -1}},
          %{@either | share: 4}
        ],
        do: assert({:refused, {:bad, :share}} = ask(s, run("w", needs: needs)))
  end

  test "with one host up the share is granted at once, and a strict run waits as before", ctx do
    set(ctx, gone("host_b"))
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, small("on_a", "host_a"))
    assert {:ok, %{host: "host_a"}} = ask(s, either("w"))
    assert got(s, "w") == {"host_a", false, 4}

    assert {:queued, _} = ask(s, strict("s"))
    after_bound(ctx, s)
    assert %{"s" => %{"host_a" => {:full, :kept}}} = whys(s)
    assert {:queued, _} = ask(s, small("r", "host_a"))
    for id <- ["w", "on_a"], do: ended(ctx, s, id)
    assert_receive {:lease, "s", {:ok, %{host: "host_a"}}}, scaled(5_000)
    assert got(s, "s") == {"host_a", true, 8}
  end

  test "an idle host that is the only one is not taken whole", ctx do
    set(ctx, gone("host_b"))
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, either("w"))
    assert got(s, "w") == {"host_a", false, 4}
  end

  test "with two hosts it takes a free one whole, and keeps it when the other goes", ctx do
    s = start(ctx.opts)
    assert {:ok, %{host: host}} = ask(s, either("w"))
    assert got(s, "w") == {host, true, 8}

    other = if host == "host_a", do: "host_b", else: "host_a"
    set(ctx, gone(other))
    assert {:queued, _} = ask(s, run("r", []))
    assert got(s, "w") == {host, true, 8}
    set(ctx, late: %{})
    cue(s)
    assert_receive {:lease, "r", {:ok, %{host: ^other}}}, scaled(5_000)
  end

  defp out(ctx, _s, :late), do: set(ctx, gone("host_b"))
  defp out(_ctx, s, :held), do: {:ok, :held} = Scheduler.hold_host(s, "host_b", "work on it")
  defp out(ctx, _s, :behind), do: set(ctx, vetoes: %{"host_b" => [{:revision, "x", "y"}]})

  defp out(_ctx, s, :away) do
    [on_b | _] = for l <- Scheduler.leases(s), l.host == "host_b", do: l.id
    Scheduler.away(s, on_b)
  end

  for what <- [:late, :held, :behind, :away] do
    test "the kept host is freed and the share placed when the other host is #{what}", ctx do
      s = busy(ctx)
      after_bound(ctx, s)
      assert %{"w" => %{"host_a" => {:full, :kept}}} = whys(s)
      # "r" fits both hosts, and host_b has no room.
      assert {:ok, _} = ask(s, run("fill", needs: %{host: "host_b", cores: 7}))
      assert {:queued, %{members: members}} = ask(s, run("r", []))
      assert {"host_a", {:kept, "w"}} in members
      out(ctx, s, unquote(what))
      cue(s)
      assert_share(s, "w", "host_a")
      assert_receive {:lease, "r", {:ok, %{host: "host_a"}}}, scaled(5_000)

      # The other host's return changes no lease.
      set(ctx, late: %{}, vetoes: %{}, beat_at: @t0 + 2 * @bound)
      cue(s)
      assert got(s, "w") == {"host_a", false, 4}
    end
  end

  test "a quiet host is no other host", ctx do
    all_day = [%{from: "00:00", to: "23:59", tz: "Etc/UTC"}]
    opts = put_in(ctx.opts, [:pool, :quiet], %{"host_b" => all_day})
    s = start(Keyword.put(opts, :interval, @hour))
    assert {:ok, _} = ask(s, either("w"))
    assert got(s, "w") == {"host_a", false, 4}
  end

  test "a host under pressure or full counts while its load may be the pool's", ctx do
    s = busy(ctx)

    for world <- [%{vetoes: %{"host_b" => [{:cpu, 95.0, 90.0}]}}, %{free: %{"host_b" => 0}}] do
      set(ctx, Map.merge(%{vetoes: %{}, free: %{}}, world))
      cue(s)
      assert %{"w" => %{"host_a" => :full}} = whys(s)
    end

    # Its last run ended: the load counts as the pool's for ten minutes, and the timer ends that.
    ended(ctx, s, "on_host_b")
    # Read before the clock moves, so the lease ended at @t0.
    assert [@t0] = for(%{host: "host_b", released_at: at} <- Scheduler.leases(s), do: at)
    set(ctx, now: @t0 + 10 * @min - 50)
    cue(s)
    assert %{"w" => %{"host_a" => :full}} = whys(s)
    set(ctx, now: @t0 + 10 * @min)
    assert_share(s, "w", "host_a")
  end

  test "a host under pressure with no lease is no other host", ctx do
    set(ctx, vetoes: %{"host_b" => [{:cpu, 95.0, 90.0}]})
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, either("w"))
    assert got(s, "w") == {"host_a", false, 4}
  end

  test "an ask with no wait reads that a loaded host's last run has just ended", ctx do
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, small("on_b", "host_b"))
    ended(ctx, s, "on_b")
    assert [@t0] = for(%{released_at: at} <- Scheduler.leases(s), do: at)
    set(ctx, vetoes: %{"host_b" => [{:cpu, 95.0, 90.0}]})
    assert {:ok, _} = ask(s, either("w", now: true))
    assert got(s, "w") == {"host_a", true, 8}
  end

  test "a host that a whole run has, or that is kept for another, is no other host", ctx do
    s = busy(ctx)
    # The older strict run has the turn on host_a, so host_b alone takes runs.
    assert {:queued, _} = ask(s, strict("s", first: @t0 - @bound))
    assert_share(s, "w", "host_b")
    assert %{"s" => %{"host_a" => {:full, :kept}}} = whys(s)

    ended(ctx, s, "on_host_a")
    assert_receive {:lease, "s", {:ok, %{host: "host_a"}}}, scaled(5_000)
    for id <- ["w", "on_host_b"], do: ended(ctx, s, id)

    # host_b is free, and the only one that takes runs: it stays open, and "w2" waits for host_a,
    # which it may close, as host_b takes runs.
    assert {:queued, %{members: members}} = ask(s, either("w2"))
    assert members == [{"host_a", :full}, {"host_b", :last}]
    ended(ctx, s, "s")
    assert_receive {:lease, "w2", {:ok, %{host: "host_a"}}}, scaled(5_000)
    assert got(s, "w2") == {"host_a", true, 8}
  end

  test "no host is closed that a waiting run has no other for", ctx do
    s = busy(ctx)
    after_bound(ctx, s)
    assert %{"w" => %{"host_a" => {:full, :kept}}} = whys(s)

    # Only host_a has the label, and "r" waits for all its cores: so host_b is kept instead.
    assert {:ok, _} = ask(s, run("big", needs: %{cores: 7}, first: @t0))
    assert {:queued, _} = ask(s, run("r", needs: %{has: ["a"], cores: 8}))
    assert %{"w" => w} = whys(s)
    assert w == %{"host_a" => :needed, "host_b" => {:full, :kept}}

    assert Scheduler.Pool.line(Enum.sort(w)) ==
             "host_a is kept for a run that no other host takes; " <>
               "host_b full: takes no new run until this one starts"
  end

  test "a waiting run that the host cannot take itself does not keep it open" do
    [a, b] = for n <- ["a", "b"], do: %{name: n, os: "linux", cores: 2, mem: 8}
    {:ok, large} = Place.needs(%{cores: 4})
    {:ok, on_a} = Place.needs(%{host: "a"})
    assert Turn.stays(a, [a, b], [large], 1) == nil
    assert Turn.stays(a, [a, b], [large, on_a], 1) == :needed
  end

  test "a waiting run that accepts a share has another host where its share fits", ctx do
    set(ctx, cores: %{"host_b" => 4})
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, small("on_a", "host_a"))
    assert {:queued, _} = ask(s, either("w"))
    assert {:queued, _} = ask(s, either("w2"))
    assert %{"w" => %{"host_a" => :full}, "w2" => %{"host_a" => :full}} = whys(s)
  end

  test "a run that names its host waits for it whole, and is not itself one that needs it", ctx do
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, small("on_a", "host_a"))

    assert {:queued, %{members: members}} =
             ask(s, run("w", needs: Map.put(@either, :host, "host_a")))

    assert {"host_a", :full} in members
  end

  test "a host with this run's own copy still takes the others", ctx do
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, run("first", needs: %{host: "host_b"}, run: "r"))
    assert {:ok, %{host: "host_a"}} = ask(s, either("w", run: "r"))
    assert got(s, "w") == {"host_a", true, 8}
  end

  # F-904: "w" waits for the faster host_a by its share, and the run behind it reads that.
  test "the wait for a faster host counts the share", ctx do
    on_b = %{"k" => @hour, "r" => 150_000}

    history = fn key ->
      for {host, d} <- [{"host_a", @min}, {"host_b", on_b[key]}],
          is_map_key(on_b, key),
          do: %{host: host, duration: d}
    end

    s = start(put_in(ctx.opts, [:pool, :history], history))
    assert {:ok, _} = ask(s, run("k1", needs: %{host: "host_a", cores: 5}, key: "k"))
    for h <- ["host_a", "host_b"], do: assert({:ok, _} = ask(s, small("on_" <> h, h)))
    assert {:queued, _} = ask(s, either("w", key: "k"))

    # Each host is one that a waiting run needs, so "w" takes its share.
    for h <- ["host_a", "host_b"],
        do: assert({:queued, _} = ask(s, run("only_" <> h, needs: %{host: h, cores: 8})))

    assert %{"w" => %{"host_a" => {:full, :share}, "host_b" => {:slower, "host_a", _}}} = whys(s)
    # "k1" ends in a minute, and then the share of "w" takes host_a for one more. So "r" would end
    # there in three, and on host_b in two and a half.
    assert {:ok, %{host: "host_b"}} = ask(s, run("r", needs: %{cores: 4}, key: "r"))
    ended(ctx, s, "k1")
    assert_share(s, "w", "host_a")
  end

  test "past the bound without the turn it takes its share, and not before", ctx do
    opts = put_in(ctx.opts, [:pool, :hosts], ["host_a", "host_b", "host_c"])
    s = busy(ctx, opts)
    assert {:queued, _} = ask(s, strict("s", first: @t0 - @bound))
    assert %{"w" => %{"host_a" => {:kept, "s"}, "host_b" => :full, "host_c" => :full}} = whys(s)
    after_bound(ctx, s)
    assert_receive {:lease, "w", {:ok, %{host: host}}}, scaled(5_000)
    assert got(s, "w") == {host, false, 4}
  end

  test "a share waits for its room, by the share's cores, and says so", ctx do
    set(ctx, gone("host_b"))
    s = start(ctx.opts)
    assert {:ok, _} = ask(s, run("r1", needs: %{cores: 5}))
    assert {:queued, %{members: members}} = ask(s, either("w"))
    assert {"host_a", {:full, :share}} in members

    assert Scheduler.Pool.line([{"host_a", {:full, :share}}]) ==
             "host_a full: this run waits for its share there"

    ended(ctx, s, "r1")
    assert_share(s, "w", "host_a")
    assert {:queued, _} = ask(s, run("r2", needs: %{cores: 5}))
    assert {:ok, %{host: "host_a"}} = ask(s, run("r3", needs: %{cores: 4}))
  end

  # Pool.tla takes this order as fair: the older request is asked first (`ShareIsServed`).
  test "small runs that keep asking do not pass a share that waits", ctx do
    set(ctx, gone("host_b"))
    s = start(ctx.opts)
    for n <- 1..2, do: assert({:ok, _} = ask(s, run("r#{n}", needs: %{cores: 4})))
    assert {:queued, _} = ask(s, either("w"))
    set(ctx, now: @t0 + 1)
    for n <- 3..5, do: assert({:queued, _} = ask(s, run("r#{n}", needs: %{cores: 4})))
    ended(ctx, s, "r1")
    assert_share(s, "w", "host_a")
    refute_received {:lease, _, _}
    ended(ctx, s, "r2")
    assert_receive {:lease, "r3", {:ok, _}}, scaled(5_000)
  end

  describe "on the workstation" do
    setup ctx do
      ws = %{os: "linux", cores: 8, mem: 64 * @gb, has: [], units: %{"slot" => 1}}
      %{opts: put_in(ctx.opts, [:pool, :workstation], ws)}
    end

    defp slots(s, id) do
      [%{units: units}] = for l <- Scheduler.leases(s), l.holder == {"run", id}, do: l
      units
    end

    test "it takes one slot when one pool host is left, and all while two take runs", ctx do
      s = start(ctx.opts)
      for h <- ["host_a", "host_b"], do: ask(s, run("on_" <> h, needs: %{host: h, cores: 8}))
      assert {:ok, %{host: "ws"}} = ask(s, either("w1", local: {"run", "w1"}))
      assert slots(s, "w1") == %{"slot" => 2}
      ended(ctx, s, "w1")

      set(ctx, gone("host_b"))
      assert {:ok, %{host: "ws"}} = ask(s, either("w2", local: {"run", "w2"}))
      assert slots(s, "w2") == %{"slot" => 1}
    end
  end

  test "the lease's row says what was granted, to this build and to one that knows no share",
       ctx do
    set(ctx, gone("host_b"))
    s = start(ctx.opts)
    assert {:ok, %{id: id}} = ask(s, either("w"))
    {:ok, db} = Store.open(ctx.opts[:db], "SELECT 1;")
    sql = "SELECT needs FROM leases WHERE id = ?1"
    [[text]] = Store.query(db, sql, [id])
    # An older build reads the keys it knows, and those are the share's.
    assert %{"whole" => false, "cores" => 4, "mem_per_core" => @gb} = JSON.decode!(text)

    :ok = stop_supervised(Scheduler)
    s = start(ctx.opts)
    assert [%{needs: %{whole: false, cores: 4, share: @share}}] = Scheduler.leases(s)

    # A row that an older build wrote names no share.
    Store.query(db, "UPDATE leases SET needs = json_remove(needs, '$.share') WHERE id = ?1", [id])
    assert [%{needs: %{whole: false, cores: 4, share: nil}}] = Scheduler.leases(s)
  end
end
