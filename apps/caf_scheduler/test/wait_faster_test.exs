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

    world = %{now: @t0, ended: MapSet.new(), vetoes: %{}, history: history}
    {:ok, world} = Agent.start_link(fn -> world end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => state},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: [
        hosts: ["host_a", "host_b", "host_c"],
        beats: fn -> Agent.get(world, &beats/1) end,
        history: fn "suite" -> Agent.get(world, &rows/1) end,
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
        key: "suite"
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
end
