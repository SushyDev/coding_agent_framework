defmodule CodingAgentFramework.WholeWorkstationTest do
  @moduledoc """
  A whole run on the workstation (F-959, `Pool.tla`'s shape "wswhole"), against a real
  `Scheduler`: it takes every one of the three slots, so it is alone among the leases that take
  one, and it goes there only when host_b, the remote member, cannot take it now.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_max_wait 60_000

  @gb 1_000_000_000
  @min 60_000

  setup ctx do
    {:ok, world} = Agent.start_link(fn -> %{beats: [], ended: MapSet.new()} end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end

    workstation = %{os: "linux", cores: 8, mem: 32 * @gb, has: [], units: %{"slot" => 1}}

    pool = [
      hosts: ["host_b"],
      beats: fn -> Agent.get(world, & &1.beats) end,
      lost: 10_000,
      workstation: workstation
    ]

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 3, "land:web" => 1, "light" => 1},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> 0 end,
      pool: pool,
      max_wait: @subject_max_wait
    ]

    %{s: start_supervised!({Scheduler, opts ++ (ctx[:kept] || [])}), world: world}
  end

  # A fresh beat of host_b, which has fewer free cores than the workstation.
  defp beat(ctx) do
    row = %{
      host: "host_b",
      os: :linux,
      cores: 4,
      memory: 16 * @gb,
      free_cores: 4,
      free_memory: 16 * @gb,
      veto: [],
      beat_at: 0,
      late_at: 1_000,
      expires_at: 2_000
    }

    Agent.update(ctx.world, &%{&1 | beats: [row]})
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
      local: {"run", id}
    }
  end

  defp whole(id, needs \\ %{}), do: pool(id, Map.put(needs, :whole, true))

  defp local(id, class, units \\ %{"slot" => 1}),
    do: %{id: id, class: class, module: "m", units: units, holder: {"work", id}}

  defp ask(:pool_run, id), do: pool(id)
  defp ask(:build, id), do: local(id, :heavy)
  defp ask(:landing, id), do: local(id, :landing)

  defp ended(%{s: s} = ctx, ids) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.union(&1.ended, MapSet.new(ids))})
    Scheduler.cue(s, %{topic: "jobs:ws"})
  end

  for kind <- [:pool_run, :build, :landing] do
    test "WsWholeJoins: a whole run waits while a #{kind} has a slot", %{s: s} = ctx do
      assert {:ok, _} = Scheduler.request(s, ask(unquote(kind), "first"))
      assert {:queued, %{members: members}} = Scheduler.request(s, whole("w"))
      assert {"ws", :full} in members

      ended(ctx, ["first"])
      assert_receive {:lease, "w", {:ok, %{host: "ws", units: %{"slot" => 3}}}}, scaled(5_000)
    end

    test "WsJoinsWhole: a #{kind} waits while a whole run is there", %{s: s} = ctx do
      assert {:ok, %{host: "ws", holder: {"run", "w"}}} = Scheduler.request(s, whole("w"))
      assert {:queued, _} = Scheduler.request(s, ask(unquote(kind), "next"))

      ended(ctx, ["w"])
      assert_receive {:lease, "next", {:ok, %{units: %{"slot" => 1}}}}, scaled(5_000)
    end
  end

  test "a whole run that waits only for a waiting landing holds off neither it nor a small run",
       %{s: s} = ctx do
    # The landing waits for its lock, whose lease takes no slot: all three slots are free.
    assert {:ok, _} = Scheduler.request(s, local("lock", :landing, %{"land:web" => 1}))
    landing = local("land", :landing, %{"slot" => 1, "land:web" => 1})
    assert {:queued, _} = Scheduler.request(s, landing)
    assert {:queued, _} = Scheduler.request(s, whole("w"))

    assert {:ok, %{host: "ws"}} = Scheduler.request(s, pool("p1"))
    assert {:ok, %{host: nil}} = Scheduler.request(s, local("h1", :heavy))

    ended(ctx, ["lock"])
    assert_receive {:lease, "land", {:ok, _}}, scaled(5_000)

    ended(ctx, ["p1", "h1"])
    # The view is answered after the pass that read both ends: the landing still has its slot.
    assert {:ok, %{waiting: [%{id: "w"}]}} = Scheduler.view(s, [])
    refute_received {:lease, "w", _}

    ended(ctx, ["land"])
    assert_receive {:lease, "w", {:ok, %{host: "ws"}}}, scaled(5_000)
  end

  @tag kept: [
         short: %{resource: "slot", reserve: 1, under: 30 * @min},
         landing_reserve: %{resource: "slot", reserve: 1}
       ]
  test "a whole run takes the slots kept for landings and short runs too", %{s: s} = ctx do
    assert {:ok, %{host: "ws", units: %{"slot" => 3}}} = Scheduler.request(s, whole("w"))
    assert {:queued, _} = Scheduler.request(s, Map.put(pool("short"), :bound, @min))
    assert {:queued, _} = Scheduler.request(s, local("land", :landing))

    ended(ctx, ["w"])
    assert_receive {:lease, "land", {:ok, _}}, scaled(5_000)
    assert_receive {:lease, "short", {:ok, _}}, scaled(5_000)
  end

  test "a lease that takes no slot neither bars a whole run nor waits for one", %{s: s} do
    assert {:ok, _} = Scheduler.request(s, local("lock", :landing, %{"land:web" => 1}))
    assert {:ok, %{host: "ws"}} = Scheduler.request(s, whole("w"))
    assert {:ok, _} = Scheduler.request(s, local("light", :heavy, %{"light" => 1}))
  end

  test "WsIsLast: a whole run takes a free remote host first, and any other run does not",
       %{s: s} = ctx do
    beat(ctx)
    # The workstation's 8 cores rank it before host_b's 4.
    assert {:ok, %{host: "ws"}} = Scheduler.request(s, pool("p1"))
    ended(ctx, ["p1"])
    assert {:ok, %{host: "host_b", units: units}} = Scheduler.request(s, whole("w1"))
    assert units == %{}

    # host_b is full now: the next one takes the workstation.
    assert {:ok, %{host: "ws"}} = Scheduler.request(s, whole("w2"))
  end

  test "a whole run that names the workstation gets it, though a remote host is free",
       %{s: s} = ctx do
    beat(ctx)
    assert {:ok, %{host: "ws"}} = Scheduler.request(s, whole("w", %{host: "ws"}))
  end
end
