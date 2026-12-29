defmodule CodingAgentFramework.WorkstationPoolTest do
  @moduledoc """
  The workstation as a pool member (F-619, `Pool.tla`'s shape "ws"), against a real
  `Scheduler`: a pool request that names its wrapper's holder (`local:`) may be granted the
  workstation, whose one heavy slot it shares with the local leases; host_b is a stand-in
  remote member whose beat the test sets. Each test is named for the rule of the model it
  checks. A lease's holder ends when the test marks it ended and cues the `Scheduler`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_max_wait 60_000

  @gb 1_000_000_000

  setup do
    {:ok, world} = Agent.start_link(fn -> %{beats: %{}, now: 1_000_000, ended: MapSet.new()} end)
    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end

    workstation = %{
      os: "linux",
      cores: 8,
      mem: 32 * @gb,
      has: ["postgres"],
      units: %{"slot" => 1}
    }

    pool = [
      hosts: ["host_b"],
      beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
      lost: 10_000,
      has: %{"host_b" => ["browser"]},
      workstation: workstation
    ]

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1, "land:web" => 1},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: pool,
      max_wait: @subject_max_wait
    ]

    %{opts: opts, world: world}
  end

  # A fresh beat of host_b, a Linux host of 4 free cores, or `more`.
  defp beat(ctx, more \\ []) do
    Agent.update(ctx.world, fn w ->
      row = %{
        host: "host_b",
        os: :linux,
        cores: 4,
        memory: 16 * @gb,
        free_cores: 4,
        free_memory: 16 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + 1_000,
        expires_at: w.now + 2_000
      }

      put_in(w.beats["host_b"], Map.merge(row, Map.new(more)))
    end)
  end

  # A pool run's request, held by its job's row, that its wrapper `id` may run here.
  defp pool(id, needs \\ %{}) do
    %{
      id: id,
      class: :heavy,
      module: "m",
      units: %{},
      holder: {"work", "job-" <> id},
      where: :pool,
      needs: needs,
      key: nil,
      local: {"run", id}
    }
  end

  # A request of this host's own, as a local run's wrapper asks: `class` and the slot.
  defp local(id, class, units \\ %{"slot" => 1}),
    do: %{id: id, class: class, module: "m", units: units, holder: {"work", id}}

  defp ended(ctx, s, key) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, key)})
    Scheduler.cue(s, %{topic: "jobs:ws"})
  end

  defp start(ctx), do: start_supervised!({Scheduler, ctx.opts})

  # The slot units the unreleased leases hold.
  defp slots(s) do
    for %{released_at: nil, outcome: "granted", units: units} <- Scheduler.leases(s),
        reduce: 0,
        do: (n -> n + Map.get(units, "slot", 0))
  end

  test "GrantWs: a pool run is granted the workstation with room, under its wrapper's holder",
       ctx do
    beat(ctx)
    s = start(ctx)

    # The workstation's 8 free cores rank it before host_b's 4; the lease takes its slot.
    assert {:ok, %{host: "ws", holder: {"run", "w1"}, units: %{"slot" => 1}}} =
             Scheduler.request(s, pool("w1"))

    # A request that names no wrapper's holder is never granted the workstation.
    assert {:ok, %{host: "host_b", holder: {"work", "job-w2"}, units: %{}}} =
             Scheduler.request(s, %{pool("w2") | local: nil})

    assert {:refused, {:bad, :local}} = Scheduler.request(s, %{pool("w3") | local: "w3"})
  end

  test "a full workstation sends the pool run to the remote member", ctx do
    beat(ctx)
    s = start(ctx)

    assert {:ok, %{host: nil}} = Scheduler.request(s, local("l1", :heavy))
    assert {:ok, %{host: "host_b", holder: {"work", "job-w1"}}} = Scheduler.request(s, pool("w1"))
  end

  # The workstation's own time of key "suite": one local run of it, `ms` long.
  defp own_time(ctx, s, ms) do
    assert {:ok, _} = Scheduler.request(s, Map.put(local("past", :heavy), :key, "suite"))
    Agent.update(ctx.world, &%{&1 | now: &1.now + ms})
    ended(ctx, s, "past")
    beat(ctx)
  end

  defp history(ctx, rows), do: put_in(ctx.opts[:pool][:history], fn "suite" -> rows end)

  test "a full workstation is not waited for, though its own time is the faster one", ctx do
    s = start(history(ctx, [%{host: "host_b", duration: 50_000}]))
    own_time(ctx, s, 1_000)

    assert {:ok, %{host: nil}} = Scheduler.request(s, local("l1", :heavy))
    assert {:ok, %{host: "host_b"}} = Scheduler.request(s, %{pool("w1") | key: "suite"})
  end

  test "the ranking reads the workstation's own time, not one scaled by its cores", ctx do
    s = start(history(ctx, [%{host: "host_b", duration: 2_000}]))
    beat(ctx)

    # With no time of its own, its 8 cores against host_b's 4 make it twice as fast.
    assert {:ok, %{host: "ws"}} = Scheduler.request(s, %{pool("w1") | key: "suite"})
    ended(ctx, s, "w1")

    own_time(ctx, s, 24_000)
    assert {:ok, %{host: "host_b"}} = Scheduler.request(s, %{pool("w2") | key: "suite"})
  end

  test "WsRoomHolds: a local heavy lease and a pool grant never pass the workstation's room",
       ctx do
    s = start(ctx)

    # No beat of host_b: the workstation is the only member.
    assert {:ok, %{host: "ws"}} = Scheduler.request(s, pool("w1"))
    assert {:queued, %{id: "l1"}} = Scheduler.request(s, local("l1", :heavy))
    assert {:queued, %{id: "w2"}} = Scheduler.request(s, pool("w2"))
    assert slots(s) == 1

    # The pool run's wrapper ends: one of the two waiting takes the slot, never both.
    ended(ctx, s, "w1")
    assert_receive {:lease, first, {:ok, _}} when first in ["l1", "w2"]
    # A call answers after the pass that granted: any second grant was sent before it.
    assert slots(s) == 1
    refute_received {:lease, _, {:ok, _}}
  end

  test "LandingNotPassed: a landing goes ahead of a pool run asked after it", ctx do
    s = start(ctx)

    assert {:ok, %{}} = Scheduler.request(s, local("l1", :heavy))
    landing = local("land", :landing, %{"slot" => 1, "land:web" => 1})
    assert {:queued, %{id: "land"}} = Scheduler.request(s, landing)
    assert {:queued, %{id: "w1"}} = Scheduler.request(s, pool("w1"))

    # The heavy run ends: its slot goes to the landing, which the pool run never passes.
    ended(ctx, s, "l1")
    assert_receive {:lease, "land", {:ok, %{host: nil}}}
    assert slots(s) == 1
    refute_received {:lease, "w1", _}

    # The landing ends: the pool run takes the slot.
    ended(ctx, s, "land")
    assert_receive {:lease, "w1", {:ok, %{host: "ws"}}}
  end

  # F-661, `Schedule.tla`'s shape "TurnPool": the pool places a landing on host_b while a heavy
  # run waits here, then a landing here waits for the slot. A landing on host_b takes no unit
  # here, so it gives the heavy run here no turn: the landing here goes first.
  defp landing_elsewhere(ctx, s) do
    beat(ctx)
    assert {:ok, %{host: nil}} = Scheduler.request(s, local("g1", :heavy))
    assert {:queued, %{id: "h1"}} = Scheduler.request(s, local("h1", :heavy))

    pool_landing = %{pool("pl") | class: :landing, local: nil}
    assert {:ok, %{host: "host_b"}} = Scheduler.request(s, pool_landing)

    landing = local("land", :landing, %{"slot" => 1, "land:web" => 1})
    assert {:queued, %{id: "land"}} = Scheduler.request(s, landing)
  end

  test "TurnFromHere: a landing's lease on another host gives a heavy run here no turn", ctx do
    s = start(ctx)
    landing_elsewhere(ctx, s)

    # host_b's landing still holds its lease when the slot here frees.
    ended(ctx, s, "g1")
    assert_receive {:lease, "land", {:ok, %{host: nil}}}
    refute_received {:lease, "h1", _}

    # The landing here passed h1: its turn comes next.
    ended(ctx, s, "land")
    assert_receive {:lease, "h1", {:ok, _}}
  end

  test "TurnFromHere: a landing granted on another host passes no heavy run here", ctx do
    s = start(ctx)
    landing_elsewhere(ctx, s)

    # host_b's landing ends first; then the slot here frees.
    ended(ctx, s, "job-pl")
    ended(ctx, s, "g1")
    assert_receive {:lease, "land", {:ok, %{host: nil}}}
    refute_received {:lease, "h1", _}
  end

  test "labels choose the workstation when only it declares them", ctx do
    # host_b has more free cores, so it ranks first for a run that needs no label.
    beat(ctx, cores: 16, free_cores: 16)
    s = start(ctx)

    assert {:ok, %{host: "ws"}} = Scheduler.request(s, pool("w1", %{has: ["postgres"]}))
    assert {:ok, %{host: "host_b"}} = Scheduler.request(s, pool("w2"))
  end

  test "a member out of shape, or whose units are not this host's, stops the Scheduler", ctx do
    Process.flag(:trap_exit, true)

    for {key, value} <- [os: "plan9", units: %{"gpu" => 1}, units: %{}] do
      opts = put_in(ctx.opts, [:pool, :workstation, key], value)
      assert {:error, {:bad, :pool}} = Scheduler.start_link(opts)
    end
  end

  test "NoPlaceOnHeld: a held workstation is passed over by the pool, and taken again once released",
       ctx do
    beat(ctx)
    s = start(ctx)

    # F-624: this host is one the operator may hold; its end mark is a pool host's alone.
    assert {:refused, {:no_end, "ws"}} = Scheduler.hold_host(s, "ws", "the operator's", end: true)
    assert {:ok, :held} = Scheduler.hold_host(s, "ws", "the operator's")
    assert {:ok, [%{host: "ws", why: "the operator's"}]} = Scheduler.held_hosts(s)

    # The workstation ranks first, but held: the run goes to host_b.
    assert {:ok, %{host: "host_b", id: on_b}} = Scheduler.request(s, pool("h1"))

    # host_b held too: no member takes the run, so it is refused at once, naming each hold
    # (F-635), and is not queued.
    assert {:ok, :held} = Scheduler.hold_host(s, "host_b", "the operator's")

    assert {:refused, {:no_member, reasons}} = Scheduler.request(s, pool("h2"))

    assert Enum.sort(reasons) == [
             {"host_b", {:held, "the operator's"}},
             {"ws", {:held, "the operator's"}}
           ]

    # Once the workstation is released, the pool takes it again.
    assert {:ok, :released} = Scheduler.release_host(s, "ws")
    assert {:ok, %{host: "ws", holder: {"run", "h2"}}} = Scheduler.request(s, pool("h2"))

    # A local run of this host's own is no host order: the hold never kept it off.
    ended(ctx, s, "h2")
    assert {:ok, :held} = Scheduler.hold_host(s, "ws", "again")
    assert {:ok, %{host: nil}} = Scheduler.request(s, local("l1", :heavy))
    assert %{released_at: nil} = Enum.find(Scheduler.leases(s), &(&1.id == on_b))
  end
end
