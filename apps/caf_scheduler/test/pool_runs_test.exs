defmodule CodingAgentFramework.PoolRunsTest do
  @moduledoc """
  A pool host's most runs at once (F-820, `Pool.tla`'s shape "runs" and `RunsHold`), against a
  real `Scheduler`: host a's entry names `runs: 2`, and its one beat measures room for many
  more. So only its unreleased leases, read from the rows, keep it from a third run. The beats,
  the owner of the work and the clock are stand-ins the test sets.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_max_wait 60_000

  @gb 1_000_000_000

  setup do
    {:ok, world} = Agent.start_link(fn -> %{beats: %{}, ended: MapSet.new(), now: 1_000_000} end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end
    test = self()

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => each_key(state)},
      notify: &send(test, {:cue, &1}),
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: [
        hosts: ["a"],
        beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
        lost: 10_000,
        runs: %{"a" => 2}
      ],
      max_wait: @subject_max_wait
    ]

    %{opts: opts, world: world}
  end

  # One beat of host a: 16 cores, all of them measured free unless `fields` says otherwise.
  defp beat(ctx, fields \\ %{}) do
    Agent.update(ctx.world, fn w ->
      row = %{
        host: "a",
        os: :linux,
        cores: 16,
        memory: 64 * @gb,
        free_cores: 16,
        free_memory: 64 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + 1_000,
        expires_at: w.now + 2_000
      }

      put_in(w.beats["a"], Map.merge(row, fields))
    end)
  end

  defp pool(id, needs \\ %{}) do
    %{
      id: id,
      class: :heavy,
      module: "m",
      units: %{},
      holder: {"work", id},
      where: :pool,
      needs: needs,
      key: nil
    }
  end

  defp ended(ctx, s, id) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, id)})
    Scheduler.cue(s, %{topic: "jobs:ws"})
  end

  defp start(opts, id \\ :scheduler), do: start_supervised!({Scheduler, opts}, id: id)

  test "a burst between two beats is granted the limit, and the rest wait for a release", ctx do
    beat(ctx)
    s = start(ctx.opts)

    assert {:ok, %{host: "a"}} = Scheduler.request(s, pool("r1"))
    assert {:ok, %{host: "a"}} = Scheduler.request(s, pool("r2"))

    # Fourteen cores are still measured free, but a holds as many leases as its `runs`.
    assert {:queued, %{members: [{"a", :full}]}} = Scheduler.request(s, pool("r3"))
    assert {:queued, %{members: [{"a", :full}]}} = Scheduler.request(s, pool("r4"))

    # One run ends and its lease is released: the next waiting run takes its place, alone.
    ended(ctx, s, "r1")
    assert_receive {:lease, "r3", {:ok, %{host: "a"}}}, scaled(5_000)

    # A call after the whole pass: a is full again, and r4 was not granted in it.
    assert {:queued, %{members: [{"a", :full}]}} = Scheduler.request(s, pool("r5"))
    refute_received {:lease, "r4", _}
  end

  # F-902: one suite's load left no core free by the measure while the host was mostly idle.
  test "a load over its cores bars no run under the limit, and a pressure veto does", ctx do
    beat(ctx, %{free_cores: 0})
    s = start(ctx.opts)
    assert {:ok, %{host: "a"}} = Scheduler.request(s, pool("r1"))

    veto = [{:cpu, 95.0, 90.0}]
    beat(ctx, %{free_cores: 0, veto: veto})

    assert {:queued, %{members: [{"a", {:pressure, ^veto}}]}} = Scheduler.request(s, pool("r2"))

    beat(ctx, %{free_cores: 0})
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r2", {:ok, %{host: "a"}}}, scaled(5_000)
    assert {:queued, %{members: [{"a", :full}]}} = Scheduler.request(s, pool("r3"))
  end

  test "a restart reads the count from the rows", ctx do
    beat(ctx)
    s = start(ctx.opts)
    assert {:ok, _} = Scheduler.request(s, pool("r1"))
    assert {:ok, _} = Scheduler.request(s, pool("r2"))
    stop_supervised!(:scheduler)

    # A new Scheduler over the same rows: the two leases are unreleased, so a is full.
    s = start(ctx.opts, :again)
    assert {:queued, %{members: [{"a", :full}]}} = Scheduler.request(s, pool("r3"))
  end

  test "a run that names the host waits at the limit too", ctx do
    beat(ctx)
    s = start(ctx.opts)
    assert {:ok, _} = Scheduler.request(s, pool("r1", %{host: "a"}))
    assert {:ok, _} = Scheduler.request(s, pool("r2"))
    assert {:queued, %{members: [{"a", :full}]}} = Scheduler.request(s, pool("r3", %{host: "a"}))
  end

  test "a host with no runs is not limited, as before", ctx do
    beat(ctx)
    s = start(put_in(ctx.opts, [:pool, :runs], %{}))

    for id <- ["r1", "r2", "r3", "r4"],
        do: assert({:ok, %{host: "a"}} = Scheduler.request(s, pool(id)))
  end

  test "a lease on the host with no needs counts as one run with the default needs" do
    beat = %{
      host: "a",
      os: :linux,
      cores: 4,
      memory: 8,
      free_cores: 4,
      free_memory: 8,
      veto: [],
      beat_at: 100,
      late_at: 200,
      expires_at: 300
    }

    named = %{host: "a", decided_at: 50, needs: nil}
    pooled = %{host: "a", decided_at: 150, needs: %{cores: 2, mem_per_core: 1, whole: false}}

    assert %{granted: %{cores: 3, mem: 2, runs: 2, whole: false}, since: %{cores: 2, mem: 2}} =
             CodingAgentFramework.Scheduler.Pool.host(beat, [named, pooled])
  end

  test "a runs out of shape stops the Scheduler", ctx do
    Process.flag(:trap_exit, true)

    for runs <- [%{"a" => 0}, %{"a" => "2"}, [a: 2]] do
      assert {:error, {:bad, :pool}} =
               Scheduler.start_link(put_in(ctx.opts, [:pool, :runs], runs))
    end
  end
end
