defmodule CodingAgentFramework.PoolUnitsTest do
  @moduledoc """
  A pool run's units (F-623, `Pool.tla`'s `WsUnitsOwn`): the tree asks with
  `CodingAgentFramework.pool_units/3`, which holds no unit of a host's room, against a real
  `Scheduler`. A grant on a remote member then takes none of the workstation's slots, a tree
  that declares its slots per host grants the request, and a grant on the workstation still
  takes its `job_lease.heavy`, as F-619 built. host_a is a stand-in remote member whose beat
  the test sets; ws is the workstation.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  @subject_max_wait 60_000

  alias CodingAgentFramework.{Config, Scheduler}

  @gb 1_000_000_000

  setup do
    {:ok, c} =
      Config.new(
        home: "/srv/caf",
        instance: "a",
        programs: %{},
        accounts: [],
        ports: %{intake: 1, mcp: 2},
        claude: "/bin/claude",
        env: %{path: "/bin"},
        user: "me",
        projects: %{"web" => %{}}
      )

    {:ok, world} = Agent.start_link(fn -> %{beats: %{}, now: 1_000_000} end)

    workstation = %{os: "linux", cores: 2, mem: 8 * @gb, has: [], units: c.job_lease.heavy}

    pool = [
      hosts: ["host_a"],
      beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
      lost: 10_000,
      workstation: workstation
    ]

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: CodingAgentFramework.resources(c),
      holders: %{"job" => each_key(fn _ -> :live end), "run" => each_key(fn _ -> :live end)},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: pool,
      max_wait: @subject_max_wait
    ]

    %{c: c, opts: opts, world: world}
  end

  # A fresh beat of host_a: a Linux host of 16 free cores, so the ranking puts it first.
  defp beat(ctx) do
    Agent.update(ctx.world, fn w ->
      row = %{
        host: "host_a",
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

      put_in(w.beats["host_a"], row)
    end)
  end

  # A heavy pool run's request with the tree's pool units, held by its job's row; its wrapper
  # `local` may run it on the workstation.
  defp pool(ctx, id, local) do
    {:ok, units} = CodingAgentFramework.pool_units(ctx.c, :heavy, "web")

    %{
      id: id,
      class: :heavy,
      module: "m",
      units: units,
      holder: {"job", id},
      where: :pool,
      needs: %{},
      key: nil,
      local: local
    }
  end

  # A local heavy run's request with the tree's job units: one workstation slot.
  defp local(ctx, id) do
    {:ok, units} = CodingAgentFramework.job_units(ctx.c, :heavy, "web")
    %{id: id, class: :heavy, module: "m", units: units, holder: {"run", id}}
  end

  test "WsUnitsOwn: a pool run granted a remote member leaves every workstation slot free",
       ctx do
    beat(ctx)
    s = start_supervised!({Scheduler, ctx.opts})
    assert ctx.opts[:resources]["slot"] == 2

    assert {:ok, %{host: "host_a", units: units}} = Scheduler.request(s, pool(ctx, "p1", nil))
    assert units == %{}

    # Both of the workstation's slots are still free: two local heavy runs take them at once.
    assert {:ok, %{host: nil, units: %{"slot" => 1}}} = Scheduler.request(s, local(ctx, "l1"))
    assert {:ok, %{host: nil, units: %{"slot" => 1}}} = Scheduler.request(s, local(ctx, "l2"))
  end

  test "under per-host slots a pool request is granted, not refused", ctx do
    beat(ctx)
    resources = %{"slot" => 2, {"slot", "host_b"} => 1}
    s = start_supervised!({Scheduler, Keyword.put(ctx.opts, :resources, resources)})

    # A job's units name the slot, which is a host's here, so the pool takes none of it.
    {:ok, slot} = CodingAgentFramework.job_units(ctx.c, :heavy, "web")

    assert {:refused, {:unknown_resource, "slot"}} =
             Scheduler.request(s, %{pool(ctx, "p0", nil) | units: slot})

    assert {:ok, %{host: "host_a", units: units}} = Scheduler.request(s, pool(ctx, "p1", nil))
    assert units == %{}
  end

  test "GrantWs: a pool run granted the workstation takes its local heavy unit", ctx do
    # No beat of host_a: the workstation is the only member, and its wrapper may run it.
    s = start_supervised!({Scheduler, ctx.opts})

    assert {:ok, %{host: "ws", holder: {"run", "w1"}, units: %{"slot" => 1}}} =
             Scheduler.request(s, pool(ctx, "p1", {"run", "w1"}))

    # One slot of two is left: a local heavy run takes it, and the next waits.
    assert {:ok, %{host: nil}} = Scheduler.request(s, local(ctx, "l1"))
    assert {:queued, %{id: "l2"}} = Scheduler.request(s, local(ctx, "l2"))
  end
end
