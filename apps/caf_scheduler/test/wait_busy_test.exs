defmodule CodingAgentFramework.WaitBusyTest do
  @moduledoc """
  A pool run waits for a faster host that is busy with a lease of its copy (F-908,
  `model/tla/Pool.tla`'s shape "busy"), against a real `Scheduler`. The parts of one landing share
  one copy per host: host_a is fast, host_c slow, and each has room for every run asked here, so
  only the copy, or a part's cores, keeps a part off host_a. The beats, the history, the owner of
  the work and the clock are the test's.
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
      "suite" => %{"host_a" => [2 * @min], "host_c" => [24 * @min]},
      "long" => %{"host_a" => [10 * @min], "host_c" => [60 * @min]}
    }

    world = %{now: @t0, ended: MapSet.new(), history: history}
    {:ok, world} = Agent.start_link(fn -> world end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: [
        hosts: ["host_a", "host_c"],
        beats: fn -> Agent.get(world, &beats/1) end,
        history: fn key -> Agent.get(world, &rows(&1, key)) end,
        lost: @hour
      ],
      queue_bound: 10,
      max_wait: 24 * @hour
    ]

    %{opts: opts, world: world}
  end

  defp beats(w) do
    for host <- ["host_a", "host_c"] do
      %{
        host: host,
        os: :linux,
        cores: 8,
        memory: 64 * @gb,
        free_cores: 8,
        free_memory: 64 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + @hour,
        expires_at: w.now + 2 * @hour
      }
    end
  end

  defp rows(w, key),
    do: for({host, ds} <- Map.get(w.history, key, %{}), d <- ds, do: %{host: host, duration: d})

  # A part of the landing: its own run, in the copy "p/w", alone in it.
  defp part(id, more \\ %{}),
    do: run(id, Map.merge(%{run: id, copy: "p/w", alone: true}, more))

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
        key: "suite",
        local: {"run", id}
      },
      more
    )
  end

  defp start(opts), do: start_supervised!({Scheduler, opts})

  defp history(ctx, key, more),
    do: Agent.update(ctx.world, &put_in(&1, [:history, key], Map.merge(&1.history[key], more)))

  defp ended(ctx, s, id) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, id)})
    Scheduler.cue(s, %{topic: "jobs:ws"})
  end

  defp whys(s) do
    {:ok, %{waiting: waiting}} = Scheduler.view(s, [])
    for %{id: id, why: {:members, whys}} <- waiting, into: %{}, do: {id, Map.new(whys)}
  end

  test "of three parts of one copy, the second and third wait for the fast host in turn", ctx do
    s = start(ctx.opts)
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, part("p1"))
    due = @t0 + 2 * @min

    assert {:queued, %{members: members}} = Scheduler.request(s, part("p2"))
    assert [{"host_a", :busy}, {"host_c", {:slower, "host_a", ^due}}] = members

    assert Scheduler.Pool.line(members) ==
             "host_a busy; host_c free but slower: waiting for host_a until 16:42Z"

    # The third ends on host_a after the second there: at 4 + 2 minutes, before the slow 24.
    assert {:queued, %{members: [{"host_a", :busy}, {"host_c", {:slower, "host_a", ^due}}]}} =
             Scheduler.request(s, part("p3"))

    ended(ctx, s, "p1")
    assert_receive {:lease, "p2", {:ok, %{host: "host_a"}}}, scaled(5_000)
    assert %{"p3" => %{"host_a" => :busy, "host_c" => {:slower, "host_a", _}}} = whys(s)
    ended(ctx, s, "p2")
    assert_receive {:lease, "p3", {:ok, %{host: "host_a"}}}, scaled(5_000)
  end

  test "the third takes the slow host at once when its turn after the second is too late", ctx do
    # The second ends on host_a in 4 minutes, the third only in 6: the slow host takes 5.
    history(ctx, "suite", %{"host_c" => [5 * @min]})
    s = start(ctx.opts)
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, part("p1"))
    assert {:queued, _} = Scheduler.request(s, part("p2"))
    assert {:ok, %{host: "host_c"}} = Scheduler.request(s, part("p3"))
  end

  test "a part not alone, or of another copy, takes the fast host beside the copy", ctx do
    s = start(ctx.opts)
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, part("p1"))
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, part("q1", %{copy: "q/w"}))
    assert {:ok, %{host: "host_a"}} = Scheduler.request(s, part("p2", %{alone: false}))
  end

  describe "host_a both busy and full" do
    # Another run takes 6 of host_a's 8 cores for 10 minutes, the first part 2 for 2 minutes, and
    # the second part needs 4: host_a takes it at the later end, in 10 minutes.
    setup ctx do
      s = start(ctx.opts)
      long = run("o1", %{key: "long", needs: %{cores: 6}})
      assert {:ok, %{host: "host_a"}} = Scheduler.request(s, long)
      assert {:ok, %{host: "host_a"}} = Scheduler.request(s, part("p1", %{needs: %{cores: 2}}))
      %{s: s}
    end

    test "a part waits for the later of the two ends", %{s: s} = ctx do
      due = @t0 + 2 * @min

      assert {:queued, %{members: [{"host_a", :busy}, {"host_c", {:slower, "host_a", ^due}}]}} =
               Scheduler.request(s, part("p2", %{needs: %{cores: 4}}))

      ended(ctx, s, "p1")
      assert %{"p2" => %{"host_a" => :full, "host_c" => {:slower, "host_a", _}}} = whys(s)
      ended(ctx, s, "o1")
      assert_receive {:lease, "p2", {:ok, %{host: "host_a"}}}, scaled(5_000)
    end

    test "a part takes the slow host at once when only the earlier end is soon enough", ctx do
      # Busy alone it would end in 4 minutes; full too, in 12. The slow host takes 11.
      history(ctx, "suite", %{"host_c" => [11 * @min]})

      assert {:ok, %{host: "host_c"}} =
               Scheduler.request(ctx.s, part("p2", %{needs: %{cores: 4}}))
    end
  end
end
