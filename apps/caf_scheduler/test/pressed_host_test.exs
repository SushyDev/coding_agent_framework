defmodule CodingAgentFramework.PressedHostTest do
  @moduledoc """
  The workstation under pressure comes last for a pool run (F-1035, `Pool.tla`'s shape
  "pressed"), against a real `Scheduler`. The workstation is a member with the most cores, so it
  ranks first while it is quiet. fast and slow are the pool hosts, and fast takes one run. The
  tests set the beats, the clock, the pressure and which holders ended.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @gb 1_000_000_000
  @min 60_000
  @hour 60 * @min
  @levels %{ok: 1, high: 2, severe: 4}

  setup do
    world = %{now: 1_000 * @min, level: 1, ended: MapSet.new(), beats: %{}}
    {:ok, world} = Agent.start_link(fn -> world end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end
    test = self()

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1, "seat" => 1},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(world, & &1.now) end,
      notify: &send(test, {:cue, &1}),
      pressure: [
        source: {:level, fn -> {:ok, Agent.get(world, & &1.level)} end},
        interval: 5,
        window: 0
      ],
      pool: [
        hosts: ["fast", "slow"],
        beats: fn -> Agent.get(world, &beats/1) end,
        history: fn "suite" ->
          [%{host: "fast", duration: 2 * @min}, %{host: "slow", duration: 24 * @min}]
        end,
        lost: @hour,
        runs: %{"fast" => 1},
        workstation: %{
          os: "linux",
          cores: 64,
          mem: 64 * @gb,
          has: ["postgres"],
          units: %{"slot" => 1}
        }
      ],
      max_wait: 24 * @hour
    ]

    %{world: world, s: start_supervised!({Scheduler, opts})}
  end

  defp beats(w) do
    for host <- ["fast", "slow"] do
      Map.merge(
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
        },
        Map.get(w.beats, host, %{})
      )
    end
  end

  # A landing's part, which any member may take.
  defp run(id, more \\ %{}) do
    Map.merge(
      %{
        id: id,
        class: :landing,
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

  defp on(host), do: %{needs: %{host: host}}

  # A run on this host, asked with no pool.
  defp here(id),
    do: %{
      id: id,
      class: :landing,
      module: "m",
      units: %{"slot" => 1},
      holder: {"work", id},
      key: "suite"
    }

  # The workstation's pressure is `level`, and the Scheduler has served its queue by it.
  defp pressed(ctx, level) do
    Agent.update(ctx.world, &%{&1 | level: @levels[level]})
    assert_receive {:cue, %{pressure: ^level}}, scaled(5_000)
    assert %{level: ^level} = Scheduler.pressure(ctx.s)
  end

  defp beat(ctx, host, more), do: Agent.update(ctx.world, &put_in(&1.beats[host], more))

  defp ended(ctx, id) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, id)})
    Scheduler.cue(ctx.s, %{topic: "jobs:ws"})
  end

  for level <- [:high, :severe] do
    test "PressedIsLast: at #{level} a landing takes another host, and at ok this one", ctx do
      pressed(ctx, unquote(level))
      assert {:ok, %{host: "fast"}} = Scheduler.request(ctx.s, run("r1"))

      pressed(ctx, :ok)
      assert {:ok, %{host: "ws"}} = Scheduler.request(ctx.s, run("r2"))
    end
  end

  test "PressedIsLast: so does a run of any class that the level does not bar", ctx do
    pressed(ctx, :high)
    assert {:ok, %{host: "fast"}} = Scheduler.request(ctx.s, run("r1", %{class: :delegate}))
  end

  describe "PressedIsTaken: with no other member that can take the run now, this one does:" do
    test "the others are full", ctx do
      beat(ctx, "slow", %{free_cores: 0})
      assert {:ok, %{host: "fast"}} = Scheduler.request(ctx.s, run("r1", on("fast")))
      taken_here(ctx)
    end

    test "one is held, one says it is under pressure itself", ctx do
      assert {:ok, :held} = Scheduler.hold_host(ctx.s, "fast", "the operator's")
      beat(ctx, "slow", %{veto: [{:cpu, 95.0, 90.0}]})
      taken_here(ctx)
    end

    test "their beats are late", ctx do
      for host <- ["fast", "slow"], do: beat(ctx, host, %{late_at: 0})
      taken_here(ctx)
    end

    test "another run has the copy there", ctx do
      beat(ctx, "fast", %{veto: [{:cpu, 95.0, 90.0}]})
      copy = %{copy: "c", alone: true}
      first = Map.merge(on("slow"), Map.put(copy, :run, "one"))
      assert {:ok, %{host: "slow"}} = Scheduler.request(ctx.s, run("r1", first))
      taken_here(ctx, Map.put(copy, :run, "two"))
    end

    test "they lack a label", ctx do
      taken_here(ctx, %{needs: %{has: ["postgres"]}})
    end

    defp taken_here(ctx, more \\ %{}) do
      pressed(ctx, :high)
      assert {:ok, %{host: "ws"}} = Scheduler.request(ctx.s, run("last", more))
    end
  end

  describe "a faster host that is full," do
    setup ctx do
      assert {:ok, %{host: "fast"}} = Scheduler.request(ctx.s, run("r1", on("fast")))
      :ok
    end

    test "PassedOverIsGranted: is not waited for by a run that passes this one over", ctx do
      pressed(ctx, :high)
      assert {:ok, %{host: "slow"}} = Scheduler.request(ctx.s, run("r2"))
    end

    test "is waited for as before by a run this one could not take", ctx do
      pressed(ctx, :high)

      # One names no holder here, and one finds the slot taken.
      assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r2", %{local: nil}))
      assert {"slow", {:slower, "fast", _}} = List.keyfind(members, "slow", 0)

      assert {:ok, %{host: nil}} = Scheduler.request(ctx.s, here("l1"))
      assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r3"))
      assert {"ws", :full} in members
      assert {"slow", {:slower, "fast", _}} = List.keyfind(members, "slow", 0)
    end
  end

  test "PassedOverIsGranted: a run that waits for a faster host goes on when the pressure rises",
       ctx do
    # This host's own time of the key makes it the slowest.
    assert {:ok, _} = Scheduler.request(ctx.s, here("past"))
    Agent.update(ctx.world, &%{&1 | now: &1.now + 47 * @min})
    ended(ctx, "past")

    assert {:ok, %{host: "fast"}} = Scheduler.request(ctx.s, run("r1"))
    assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r2"))
    assert {"ws", {:slower, "fast", _}} = List.keyfind(members, "ws", 0)

    pressed(ctx, :high)
    assert_receive {:lease, "r2", {:ok, %{host: "slow"}}}, scaled(5_000)
  end
end
