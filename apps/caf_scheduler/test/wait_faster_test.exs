defmodule CodingAgentFramework.WaitFasterTest do
  @moduledoc """
  A pool run waits for a faster host that is full (F-904, `model/tla/Pool.tla`'s shape
  "faster"), against a real `Scheduler`. host_a and host_b are fast and take one run each,
  host_c is slow. The beats, the history, the owner of the work and the clock are the test's.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @gb 1_000_000_000
  @min 60_000
  @t0 1_000 * @min
  @hour 60 * @min

  setup do
    history = %{
      "host_a" => [2 * @min],
      "host_b" => [3 * @min],
      "host_c" => [24 * @min, 24 * @min, 47 * @min]
    }

    world = %{now: @t0, ended: MapSet.new(), vetoes: %{}, history: history, reads: 0}
    {:ok, world} = Agent.start_link(fn -> world end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: [
        hosts: ["host_a", "host_b", "host_c"],
        beats: fn -> Agent.get(world, &beats/1) end,
        history: fn "suite" -> Agent.get_and_update(world, &read/1) end,
        lost: @hour,
        runs: %{"host_a" => 1, "host_b" => 1}
      ],
      queue_bound: 10,
      max_wait: 24 * @hour
    ]

    %{opts: opts, world: world}
  end

  defp beats(w) do
    for host <- ["host_a", "host_b", "host_c"] do
      %{
        host: host,
        os: :linux,
        cores: 8,
        memory: 64 * @gb,
        free_cores: 8,
        free_memory: 64 * @gb,
        veto: Map.get(w.vetoes, host, []),
        beat_at: w.now,
        late_at: w.now + @hour,
        expires_at: w.now + 2 * @hour
      }
    end
  end

  defp read(w), do: {rows(w), %{w | reads: w.reads + 1}}

  defp rows(w), do: for({host, ds} <- w.history, d <- ds, do: %{host: host, duration: d})

  defp run(id, more \\ %{}) do
    Map.merge(
      %{
        id: id,
        class: :heavy,
        module: "m",
        units: %{},
        holder: {"work", id},
        where: :pool,
        needs: %{},
        key: "suite",
        local: {"run", id}
      },
      more
    )
  end

  defp start(opts), do: start_supervised!({Scheduler, opts})
  defp set(ctx, more), do: Agent.update(ctx.world, &Map.merge(&1, Map.new(more)))
  defp cue(s), do: Scheduler.cue(s, %{topic: "jobs:ws"})
  defp veto(hosts), do: Map.new(hosts, &{&1, [{:cpu, 95.0, 90.0}]})

  defp history(ctx, more),
    do: Agent.update(ctx.world, &%{&1 | history: Map.merge(&1.history, more)})

  defp ended(ctx, s, id) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, id)})
    cue(s)
  end

  # Each waiting request's reasons, as the view gives them, read after every message before it.
  defp whys(s) do
    {:ok, %{waiting: waiting}} = Scheduler.view(s, [])
    for %{id: id, why: {:members, whys}} <- waiting, into: %{}, do: {id, Map.new(whys)}
  end

  test "of three equal runs asked at once, the third waits for a fast host", ctx do
    s = start(ctx.opts)
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, run("r1"))
    assert {:ok, %{host: "host_b"}} = Scheduler.request(s, run("r2"))
    due = @t0 + 2 * @min

    assert {:queued, %{members: members}} = Scheduler.request(s, run("r3"))

    assert [{"host_a", :full}, {"host_b", :full}, {"host_c", {:slower, "host_a", ^due}}] =
             members

    assert Scheduler.Pool.line(members) ==
             "host_a full; host_b full; host_c free but slower: waiting for host_a until 16:42Z"

    assert %{"r3" => %{"host_c" => {:slower, "host_a", ^due}}} = whys(s)

    ended(ctx, s, "r1")
    assert_receive {:lease, "r3", {:ok, %{host: "host_a"}}}, scaled(5_000)
  end

  test "a whole run held back for a faster remote host does not take the free workstation", ctx do
    # The workstation is free and, by its cores, the fastest of all; host_c is free and slow.
    set(ctx, vetoes: veto(["host_b"]))
    workstation = %{os: "linux", cores: 64, mem: 64 * @gb, has: [], units: %{"slot" => 1}}
    s = start(put_in(ctx.opts[:pool][:workstation], workstation).opts)
    whole = &run(&1, %{needs: %{whole: true}})

    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, whole.("r1"))
    assert {:queued, %{members: members}} = Scheduler.request(s, whole.("r2"))
    due = @t0 + 2 * @min
    assert %{"host_c" => {:slower, "host_a", ^due}, "ws" => {:slower, _, _}} = Map.new(members)

    # r1 outlasts every time of its key: nothing is worth the wait, and host_c takes r2.
    set(ctx, now: @t0 + 3 * @min)
    cue(s)
    assert_receive {:lease, "r2", {:ok, %{host: "host_c"}}}, scaled(5_000)
  end

  test "with one fast host out, the third counts the second ahead of it", ctx do
    set(ctx, vetoes: veto(["host_b"]))
    s = start(ctx.opts)
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, run("r1"))
    assert {:queued, _} = Scheduler.request(s, run("r2"))
    assert {:queued, _} = Scheduler.request(s, run("r3"))
    assert %{"r2" => r2, "r3" => r3} = whys(s)
    assert {:slower, "host_a", _} = r2["host_c"]
    assert {:slower, "host_a", _} = r3["host_c"]

    ended(ctx, s, "r1")
    assert_receive {:lease, "r2", {:ok, %{host: "host_a"}}}, scaled(5_000)
    assert %{"r3" => %{"host_c" => {:slower, "host_a", _}}} = whys(s)
    ended(ctx, s, "r2")
    assert_receive {:lease, "r3", {:ok, %{host: "host_a"}}}, scaled(5_000)
  end

  test "the third takes the slow host at once when its place on the fast one is too late", ctx do
    set(ctx, vetoes: veto(["host_b"]))
    # The second ends in 4 minutes on host_a, the third in 6.
    history(ctx, %{"host_c" => [5 * @min]})
    s = start(ctx.opts)
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, run("r1"))
    assert {:queued, _} = Scheduler.request(s, run("r2"))
    assert {:ok, %{host: "host_c"}} = Scheduler.request(s, run("r3"))
  end

  test "a fast host busy with the run's own copy is not waited for", ctx do
    set(ctx, vetoes: veto(["host_b"]))
    s = start(ctx.opts)
    build = &run(&1, %{run: &1, copy: "p/w", alone: true})
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, build.("r1"))
    assert {:ok, %{host: "host_c"}} = Scheduler.request(s, build.("r2"))
  end

  test "with the fast hosts vetoed it takes the slow one at once", ctx do
    s = start(ctx.opts)
    for id <- ["r1", "r2"], do: assert({:ok, _} = Scheduler.request(s, run(id)))
    set(ctx, vetoes: veto(["host_a", "host_b"]))
    assert {:ok, %{host: "host_c"}} = Scheduler.request(s, run("r3"))
  end

  test "a wait ends once its hosts are vetoed or held", ctx do
    s = start(ctx.opts)
    for id <- ["r1", "r2"], do: assert({:ok, _} = Scheduler.request(s, run(id)))
    assert {:queued, _} = Scheduler.request(s, run("r3"))
    set(ctx, vetoes: veto(["host_a"]))
    cue(s)
    assert %{"r3" => %{"host_c" => {:slower, "host_b", _}}} = whys(s)

    # The hold serves the queue itself.
    assert {:ok, :held} = Scheduler.hold_host(s, "host_b", "the operator works on it")
    assert_receive {:lease, "r3", {:ok, %{host: "host_c"}}}, scaled(5_000)
  end

  test "a request with no history, or one answered at once, passes the one held back", ctx do
    s = start(ctx.opts)
    for id <- ["r1", "r2", "r3"], do: Scheduler.request(s, run(id))
    assert {:ok, %{host: "host_c"}} = Scheduler.request(s, run("r4", %{key: nil}))
    assert {:ok, %{host: "host_c"}} = Scheduler.request(s, run("r5", %{now: true}))
    assert %{"r3" => %{"host_c" => {:slower, _, _}}} = whys(s)
  end

  test "a lease past its median is expected by the longer times, then not at all", ctx do
    set(ctx, vetoes: veto(["host_b"]))
    history(ctx, %{"host_a" => [2 * @min, 2 * @min, 4 * @min]})
    s = start(ctx.opts)
    assert {:ok, _} = Scheduler.request(s, run("r1"))
    assert {:queued, _} = Scheduler.request(s, run("r2"))
    set(ctx, now: @t0 + 3 * @min)
    due = @t0 + 4 * @min
    cue(s)
    assert %{"r2" => %{"host_c" => {:slower, "host_a", ^due}}} = whys(s)
    set(ctx, now: due)
    cue(s)
    assert_receive {:lease, "r2", {:ok, %{host: "host_c"}}}, scaled(5_000)
  end

  test "the bound runs from the first pass that held it back, and never starts again", ctx do
    set(ctx, vetoes: veto(["host_b"]))
    history(ctx, %{"host_c" => [5 * @min]})
    s = start(put_in(ctx.opts, [:pool, :runs, "host_c"], 1))
    landing = &run(&1, %{class: :landing, needs: %{host: "host_a"}})

    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, run("r1"))
    assert {:ok, %{host: "host_c"}} = Scheduler.request(s, run("r2", %{needs: %{host: "host_c"}}))
    assert {:queued, %{members: members}} = Scheduler.request(s, run("r3"))
    assert {"host_c", :full} in members

    # Half an hour on, host_a has a new lease and host_c frees: the bound starts now.
    held = @t0 + 30 * @min
    set(ctx, now: held)
    assert {:queued, _} = Scheduler.request(s, landing.("l1"))
    ended(ctx, s, "r1")
    assert_receive {:lease, "l1", {:ok, %{host: "host_a"}}}, scaled(5_000)
    ended(ctx, s, "r2")
    due = held + 2 * @min
    assert %{"r3" => %{"host_c" => {:slower, "host_a", ^due}}} = whys(s)

    # Another landing takes host_a: its end is expected past the bound, which stands.
    set(ctx, now: held + 90_000)
    assert {:queued, _} = Scheduler.request(s, landing.("l2"))
    ended(ctx, s, "l1")
    assert_receive {:lease, "l2", {:ok, %{host: "host_a"}}}, scaled(5_000)
    bound = held + 3 * @min
    assert %{"r3" => %{"host_c" => {:slower, "host_a", ^bound}}} = whys(s)

    set(ctx, now: bound)
    cue(s)
    assert_receive {:lease, "r3", {:ok, %{host: "host_c"}}}, scaled(5_000)
  end

  test "a timer decides again with no other event", ctx do
    set(ctx, vetoes: veto(["host_b"]))
    history(ctx, %{"host_a" => [50], "host_c" => [@min]})
    s = start(ctx.opts)
    assert {:ok, _} = Scheduler.request(s, run("r1"))
    assert {:queued, _} = Scheduler.request(s, run("r2"))
    set(ctx, now: @t0 + 50)
    assert_receive {:lease, "r2", {:ok, %{host: "host_c"}}}, scaled(5_000)
  end

  test "a serve reads a key's history once, however many of its runs wait", ctx do
    s = start(ctx.opts)
    for id <- ["r1", "r2"], do: assert({:ok, _} = Scheduler.request(s, run(id)))
    for id <- ["r3", "r4", "r5"], do: assert({:queued, _} = Scheduler.request(s, run(id)))
    set(ctx, reads: 0)
    cue(s)
    # The answer comes after the cue's serve.
    assert [_ | _] = Scheduler.leases(s)
    assert Agent.get(ctx.world, & &1.reads) == 1
  end

  describe "the workstation as the slow host, its times from the Scheduler's own leases" do
    setup ctx do
      workstation = %{os: "linux", cores: 8, mem: 64 * @gb, has: [], units: %{"slot" => 1}}
      pool = Keyword.merge(ctx.opts[:pool], hosts: ["host_a", "host_b"], workstation: workstation)
      Agent.update(ctx.world, &%{&1 | history: Map.delete(&1.history, "host_c")})
      s = start(Keyword.put(ctx.opts, :pool, pool))

      # Its past runs of the key, run here with no pool: 24, 24 and 47 minutes.
      for {id, minutes} <- [{"p1", 24}, {"p2", 24}, {"p3", 47}] do
        assert {:ok, _} = Scheduler.request(s, here(id, "suite"))
        Agent.update(ctx.world, &%{&1 | now: &1.now + minutes * @min})
        ended(ctx, s, id)
        assert %{released_by: "monitor"} = List.last(Scheduler.leases(s))
      end

      %{s: s, now: Agent.get(ctx.world, & &1.now)}
    end

    test "of three equal runs asked at once, the third waits for a fast host", ctx do
      assert {:ok, %{host: "host_a"}} = Scheduler.request(ctx.s, run("r1"))
      assert {:ok, %{host: "host_b"}} = Scheduler.request(ctx.s, run("r2"))
      due = ctx.now + 2 * @min
      assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r3"))
      assert {"ws", {:slower, "host_a", ^due}} = List.keyfind(members, "ws", 0)

      ended(ctx, ctx.s, "r1")
      assert_receive {:lease, "r3", {:ok, %{host: "host_a"}}}, scaled(5_000)
    end

    test "with the fast hosts vetoed it runs on the workstation at once", ctx do
      set(ctx, vetoes: veto(["host_a", "host_b"]))
      assert {:ok, %{host: "ws"}} = Scheduler.request(ctx.s, run("r1"))
    end

    test "a landing's part queued behind full hosts still waits when it frees", ctx do
      # A real case. host_a's median is 2 minutes, and one past run took 5.
      history(ctx, %{"host_a" => [2 * @min, 2 * @min, 5 * @min]})
      %{s: s, now: now} = ctx
      on = &run(&1, %{class: :landing, needs: %{host: &2}})

      for {id, host} <- [{"a", "host_a"}, {"b", "host_b"}],
          do: assert({:ok, %{host: ^host}} = Scheduler.request(s, on.(id, host)))

      assert {:ok, _} = Scheduler.request(s, here("c", nil))
      assert {:queued, _} = Scheduler.request(s, on.("other", "host_a"))

      assert {:queued, %{members: members}} =
               Scheduler.request(s, run("part", %{class: :landing}))

      assert {"ws", :full} in members

      # 7.5 minutes after the ask it frees, 1 min 46 s after host_a took the other part.
      free = now + 450_000
      set(ctx, now: free - 106_000)
      ended(ctx, s, "a")
      assert_receive {:lease, "other", {:ok, %{host: "host_a"}}}, scaled(5_000)
      set(ctx, now: free)
      ended(ctx, s, "c")
      due = free + 14_000
      assert %{"part" => %{"ws" => {:slower, "host_a", ^due}}} = whys(s)

      # The other part outlasts the median: it is expected at 5 minutes, and ends before.
      set(ctx, now: free + 2 * @min)
      cue(s)
      due = free - 106_000 + 5 * @min
      assert %{"part" => %{"ws" => {:slower, "host_a", ^due}}} = whys(s)
      set(ctx, now: free + 3 * @min)
      ended(ctx, s, "other")
      assert_receive {:lease, "part", {:ok, %{host: "host_a"}}}, scaled(5_000)
    end
  end

  # A run on this host asked with no pool, as a local run's wrapper asks.
  defp here(id, key) do
    %{id: id, class: :heavy, module: "m", units: %{"slot" => 1}, holder: {"work", id}, key: key}
  end
end
