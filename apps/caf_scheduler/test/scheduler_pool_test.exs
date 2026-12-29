defmodule CodingAgentFramework.SchedulerPoolTest do
  @moduledoc """
  The `Scheduler`'s pool grant (F-370) against `Pool.tla`: a `where: :pool` request goes to the
  host `Pool.Place.rank/3` ranks first among the fresh pool beats, with its host and fence on
  the row; a vetoed, late or full host is passed over; with none it waits, then a beat that
  frees room grants it, or it is refused at its deadline; a host where the request's run or its
  copy holds a lease is passed over until that lease is released; a lease on a host that expired is
  lost, keeps its room and is released `host_lost` past the bound; a slot request is as before.
  The beats, the history and the clock are stand-ins the test sets.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Pool.Place

  @subject_max_wait 60_000
  alias CodingAgentFramework.Scheduler
  alias CodingAgentFramework.Scheduler.Pool

  doctest Pool

  @gb 1_000_000_000

  setup do
    {:ok, world} = Agent.start_link(fn -> %{beats: %{}, history: %{}, now: 1_000_000} end)
    test = self()

    pool = [
      hosts: ["a", "b", "c", "d"],
      beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
      history: fn key -> Agent.get(world, &Map.get(&1.history, key, [])) end,
      lost: 10_000
    ]

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"seat" => 1, {"slot", "mac"} => 1, "slot" => 1},
      holders: %{"work" => each_key(fn _ -> :live end)},
      notify: &send(test, {:cue, &1}),
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: pool,
      max_wait: @subject_max_wait
    ]

    %{opts: opts, world: world}
  end

  # A fresh beat of `host` at the world's now, with `more` over a Linux host of 4 free cores.
  defp beat(ctx, host, more \\ []) do
    Agent.update(ctx.world, fn w ->
      row =
        Map.merge(
          %{
            host: host,
            os: :linux,
            cores: 4,
            memory: 16 * @gb,
            free_cores: 4,
            free_memory: 16 * @gb,
            veto: [],
            beat_at: w.now,
            late_at: w.now + 1_000,
            expires_at: w.now + 2_000
          },
          Map.new(more)
        )

      put_in(w.beats[host], row)
    end)
  end

  defp at(ctx, now), do: Agent.update(ctx.world, &%{&1 | now: now})
  defp now(ctx), do: Agent.get(ctx.world, & &1.now)

  defp pool(id, needs, more \\ []) do
    Map.merge(
      %{
        id: id,
        class: :heavy,
        module: "m",
        units: %{},
        holder: {"work", id},
        where: :pool,
        needs: needs,
        key: "suite"
      },
      Map.new(more)
    )
  end

  defp start(ctx, more \\ []), do: start_supervised!({Scheduler, Keyword.merge(ctx.opts, more)})

  defp row(s, id), do: Enum.find(Scheduler.leases(s), &(&1.id == id))

  test "a request goes to the host the ranking puts first, with its host and fence", ctx do
    beat(ctx, "a", free_cores: 4)
    beat(ctx, "b", free_cores: 2)
    history = [%{host: "a", duration: 800}, %{host: "b", duration: 300}]
    Agent.update(ctx.world, &put_in(&1.history["suite"], history))
    s = start(ctx)

    # By free cores alone a comes first; by its history b does, and the grant takes b.
    hosts = Pool.members(Agent.get(ctx.world, &Map.values(&1.beats)), [], ["a", "b"], now(ctx))
    {:ok, needs} = Place.needs(%{cores: 2})
    assert [{"b", 300}, {"a", 800}] = Place.rank(needs, hosts, history)

    assert {:ok, %{id: fence, host: "b", needs: %{cores: 2}} = lease} =
             Scheduler.request(s, pool("r1", %{cores: 2}))

    assert %{outcome: "granted", host: "b", lost_at: nil} = row(s, fence)
    assert lease.units == %{}

    # Without history, by free cores: the next goes to a, under a greater fence.
    assert {:ok, %{id: next, host: "a"}} =
             Scheduler.request(s, pool("r2", %{cores: 1}, key: nil))

    assert next > fence
  end

  # F-613, Pool.tla's GrantCoversLabels: the grant reads each host's labels from the pool's `has`.
  test "a request that needs a label goes only to the host that declares it", ctx do
    beat(ctx, "a", free_cores: 4)
    beat(ctx, "b", free_cores: 1)
    pool = Keyword.put(ctx.opts[:pool], :has, %{"b" => ["browser"], "a" => []})
    s = start(ctx, pool: pool)

    # By free cores a comes first; only b declares the label, so the grant takes b.
    assert {:ok, %{host: "b", needs: %{has: ["browser"]}}} =
             Scheduler.request(s, pool("r1", %{has: ["browser"]}, key: nil))

    # b's one core is taken: the next run that needs the label waits, though a has room.
    assert {:queued, %{id: "r2"}} = Scheduler.request(s, pool("r2", %{has: ["browser"]}))
    assert {:ok, %{host: "a"}} = Scheduler.request(s, pool("r3", %{}, key: nil))

    # b beats again with room, and the waiting run is granted there.
    beat(ctx, "b", free_cores: 2, cores: 2)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r2", {:ok, %{host: "b"}}}
  end

  test "a pool's labels out of shape stop it", ctx do
    Process.flag(:trap_exit, true)

    for has <- [%{"a" => [""]}, %{"a" => "browser"}, ["browser"]] do
      pool = Keyword.put(ctx.opts[:pool], :has, has)
      opts = Keyword.put(ctx.opts, :pool, pool)
      assert {:error, {:bad, :pool}} = Scheduler.start_link(opts)
    end
  end

  test "a vetoed, a late and a full host are passed over", ctx do
    beat(ctx, "a", free_cores: 4, veto: [{:cpu, 80.0, 50.0}])
    beat(ctx, "b", free_cores: 4, late_at: now(ctx))
    beat(ctx, "c", cores: 2, free_cores: 2)
    beat(ctx, "d", free_cores: 1)
    s = start(ctx)

    # c's two cores taken by a lease granted since its beat, not yet running.
    assert {:ok, %{host: "c"}} = Scheduler.request(s, pool("r1", %{host: "c", cores: 2}))
    assert {:ok, %{host: "d"}} = Scheduler.request(s, pool("r2", %{cores: 1}))
    # d's measure is spent too; a, b and c take nothing: the request waits.
    assert {:queued, %{id: "r3", barred: nil}} = Scheduler.request(s, pool("r3", %{cores: 1}))
  end

  test "with no fitting host it waits, a beat that frees room grants it, a deadline refuses",
       ctx do
    beat(ctx, "a", free_cores: 0)
    s = start(ctx, max_wait: %{main: 60_000, landing: 60_000, delegate: 300, heavy: 60_000})

    assert {:queued, %{id: "r1"}} = Scheduler.request(s, pool("r1", %{cores: 2}))
    beat(ctx, "a", free_cores: 3)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r1", {:ok, %{host: "a"}}}

    # A host's whole room is asked for and never frees: refused at the class's deadline.
    assert {:queued, %{id: "r2"}} =
             Scheduler.request(s, pool("r2", %{cores: 4}, class: :delegate))

    assert_receive {:lease, "r2", {:refused, {:deadline, _}}}, scaled(2_000)
  end

  test "a host marked away takes no grant until a beat after the mark (Pool.tla's away)", ctx do
    beat(ctx, "a", free_cores: 4)
    beat(ctx, "b", free_cores: 1)
    s = start(ctx)

    assert {:ok, %{id: id, host: "a"}} = Scheduler.request(s, pool("r1", %{cores: 1}))
    assert {:ok, "a"} = Scheduler.away(s, id)

    # a's beat is still fresh and ranks first, but the mark passes it over: b takes the next.
    assert {:ok, %{host: "b"}} = Scheduler.request(s, pool("r2", %{cores: 1}))
    assert {:queued, %{id: "r3"}} = Scheduler.request(s, pool("r3", %{cores: 1}))

    # A beat written at the mark's own ms is not after it; one later is.
    beat(ctx, "a", free_cores: 4)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert Scheduler.leases(s) |> Enum.all?(&(&1.request_id != "r3"))
    at(ctx, now(ctx) + 1)
    beat(ctx, "a", free_cores: 4)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r3", {:ok, %{host: "a"}}}

    assert {:refused, {:no_lease, 999}} = Scheduler.away(s, 999)
    slot = %{pool("s1", nil) | where: %{host: "ws"}, units: %{"slot" => 1}}
    assert {:ok, %{id: slot_id}} = Scheduler.request(s, Map.drop(slot, [:needs, :key]))
    assert {:refused, {:not_pool, ^slot_id}} = Scheduler.away(s, slot_id)
  end

  test "a run that a host refused is not granted it before its next beat, and another run is",
       ctx do
    {:ok, ended} = Agent.start_link(fn -> [] end)
    state = fn key -> if key in Agent.get(ended, & &1), do: :ended, else: :live end
    beat(ctx, "a")
    s = start(ctx, holders: %{"work" => each_key(state)})
    ask = fn id, run -> Scheduler.request(s, Map.put(pool(id, %{cores: 1}), :run, run)) end

    assert {:ok, %{id: id, host: "a"}} = ask.("r1", "one")
    assert {:ok, %{host: "a"}} = ask.("r2", "two")
    assert {:ok, "a"} = Scheduler.bar(s, id)
    Agent.update(ended, &["r1" | &1])
    Scheduler.cue(s, %{topic: "jobs:ws"})

    # a's beat is still fresh, and it has room for both.
    assert {:queued, %{members: members}} = ask.("r3", "one")
    assert {"a", :refused} in members
    assert {:ok, %{host: "a"}} = ask.("r4", "three")

    at(ctx, now(ctx) + 1)
    beat(ctx, "a")
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r3", {:ok, %{host: "a"}}}

    assert {:refused, {:no_lease, 999}} = Scheduler.bar(s, 999)
    assert {:ok, %{id: unnamed}} = Scheduler.request(s, pool("r5", %{cores: 1}))
    assert {:refused, {:no_run, ^unnamed}} = Scheduler.bar(s, unnamed)
  end

  test "a refusal on a host that never beats again is kept for the pool's `lost`, then forgotten",
       ctx do
    beat(ctx, "a")
    s = start(ctx)
    r1 = Map.put(pool("r1", %{cores: 1}), :run, "one")
    assert {:ok, %{id: id, host: "a"}} = Scheduler.request(s, r1)
    assert {:ok, "a"} = Scheduler.bar(s, id)
    Agent.update(ctx.world, &%{&1 | beats: %{}})
    marked = now(ctx)

    # A request that waits brings a pass at each cue.
    assert {:queued, _} = Scheduler.request(s, pool("r2", %{cores: 1}))
    at(ctx, marked + 9_999)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert %{refusals: %{{"a", "one"} => ^marked}} = state_of(s)

    at(ctx, marked + 10_000)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert state_of(s).refusals == %{}
  end

  test "a run is granted no host where its own lease is unreleased (Pool.tla's NoGrantBesideOwn)",
       ctx do
    beat(ctx, "a", free_cores: 4)
    beat(ctx, "b", free_cores: 1)
    {:ok, ended} = Agent.start_link(fn -> MapSet.new() end)
    state = fn key -> if key in Agent.get(ended, & &1), do: :ended, else: :live end
    s = start(ctx, holders: %{"work" => each_key(state)})

    assert {:ok, %{id: old, host: "a", run: "r"}} =
             Scheduler.request(s, pool("r-1", %{}, run: "r"))

    # a ranks first and has room, but the run's lease there passes it over; another run takes a.
    assert {:ok, %{host: "b", run: "r"}} = Scheduler.request(s, pool("r-2", %{}, run: "r"))
    assert {:ok, %{host: "a", run: "q"}} = Scheduler.request(s, pool("q-1", %{}, run: "q"))
    assert {:queued, %{id: "r-3"}} = Scheduler.request(s, pool("r-3", %{}, run: "r"))

    # The old lease's work ends and it is released: a takes the run again.
    Agent.update(ended, &MapSet.put(&1, "r-1"))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r-3", {:ok, %{host: "a", run: "r"}}}
    assert row(s, old).released_at

    # Without a run, only the room is read; a run out of shape is refused.
    assert {:ok, %{run: nil}} = Scheduler.request(s, pool("n-1", %{}))
    assert {:refused, {:bad, :run}} = Scheduler.request(s, pool("x-1", %{}, run: ""))
  end

  test "a run alone is granted no host where a lease of its copy is unreleased (F-400, F-402)",
       ctx do
    beat(ctx, "a", free_cores: 4)
    beat(ctx, "b", free_cores: 1)
    {:ok, ended} = Agent.start_link(fn -> MapSet.new() end)
    state = fn key -> if key in Agent.get(ended, & &1), do: :ended, else: :live end
    s = start(ctx, holders: %{"work" => each_key(state)})
    k = ~s(["p","w"])
    alone = [copy: k, alone: true]

    # A run not alone writes its copy on its lease too.
    assert {:ok, %{id: old, host: "a", copy: ^k}} =
             Scheduler.request(s, pool("c-1", %{}, run: "c", copy: k))

    # A run alone of the copy passes a over; a run of the copy not alone reads no copy, and
    # takes a; a run of no copy takes it too.
    assert {:ok, %{host: "b"}} = Scheduler.request(s, pool("d-1", %{}, [run: "d"] ++ alone))

    assert {:ok, %{id: next, host: "a"}} =
             Scheduler.request(s, pool("e-1", %{}, run: "e", copy: k))

    assert {:ok, %{host: "a", copy: nil}} = Scheduler.request(s, pool("g-1", %{}, run: "g"))
    assert {:queued, %{id: "f-1"}} = Scheduler.request(s, pool("f-1", %{}, [run: "f"] ++ alone))

    # a takes the run alone once both leases of its copy there are released.
    Agent.update(ended, &MapSet.put(&1, "c-1"))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    # The call is answered after the cue's check: c-1 is released, and e-1's lease still holds a.
    assert row(s, old).released_at
    refute Enum.any?(Scheduler.leases(s), &(&1.request_id == "f-1"))
    Agent.update(ended, &MapSet.put(&1, "e-1"))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "f-1", {:ok, %{host: "a", copy: ^k}}}
    assert row(s, next).released_at

    assert {:refused, {:bad, :copy}} = Scheduler.request(s, pool("x-1", %{}, copy: ""))
    assert {:refused, {:bad, :alone}} = Scheduler.request(s, pool("x-2", %{}, alone: "yes"))
  end

  test "a lease on an expired host is lost, keeps its room, and is released past the bound",
       ctx do
    beat(ctx, "a", cores: 2, free_cores: 2)
    s = start(ctx, holders: Map.put(ctx.opts[:holders], "job", each_key(fn _ -> :live end)))
    job = pool("r1", %{cores: 2}, holder: {"job", "r1"})
    assert {:ok, %{id: id, host: "a"}} = Scheduler.request(s, job)
    # The grant's own cue.
    assert_received {:cue, %{ids: [^id]}}
    assert {:ok, %{open: [%{id: "r1", state: :held, caller: nil}]}} = Scheduler.open_runs(s)

    # Expired: the lease is marked lost, and announced.
    at(ctx, now(ctx) + 2_000)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:cue, %{ids: [^id]}}
    assert %{lost_at: lost, released_at: nil} = row(s, id)
    assert lost == now(ctx)
    # F-918: its run asks again or has its end, so a lost lease is no open run.
    assert {:ok, %{open: []}} = Scheduler.open_runs(s)

    # The host answers again with its cores free: the lease still holds them, and a good beat
    # clears its mark (F-913, `LostJob.tla`'s Clear), announced once.
    beat(ctx, "a", cores: 2, free_cores: 2)
    assert {:queued, %{id: "r2"}} = Scheduler.request(s, pool("r2", %{cores: 2}))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert %{lost_at: nil, released_at: nil} = row(s, id)
    assert_receive {:cue, %{ids: [^id]}}
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert %{lost_at: nil} = row(s, id)
    refute_received {:cue, %{ids: [^id]}}

    # It expires again: marked again, and past the bound its lease is released `host_lost`.
    at(ctx, now(ctx) + 2_000)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert %{lost_at: again, released_at: nil} = row(s, id)
    assert again == now(ctx)
    assert_receive {:cue, %{ids: [^id]}}
    at(ctx, now(ctx) + 10_000)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:cue, %{ids: [^id]}}
    assert %{released_by: "host_lost"} = row(s, id)

    # Its next beat grants the request that waited.
    beat(ctx, "a", cores: 2, free_cores: 2)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r2", {:ok, %{host: "a"}}}
  end

  test "a slot request is as before; a pool host takes no slot request; pressure is the host's",
       ctx do
    beat(ctx, "a")
    s = start(ctx, pressure: [source: {:level, fn -> {:ok, 4} end}, interval: 5, window: 0])
    assert_receive {:cue, %{pressure: :severe}}

    slot = %{id: "m1", class: :heavy, module: "m", units: %{"slot" => 1}, holder: {"work", "m1"}}

    assert {:ok, %{units: %{"slot@mac" => 1}, host: nil}} =
             Scheduler.request(s, Map.put(slot, :where, %{host: "mac"}))

    assert {:refused, {:pool_host, "a"}} =
             Scheduler.request(s, %{slot | id: "m2"} |> Map.put(:where, %{host: "a"}))

    # The workstation's severe pressure bars its own heavy run, not a pool one.
    assert {:queued, %{barred: {:pressure, :severe, _}}} =
             Scheduler.request(s, %{slot | id: "w1"})

    assert {:ok, %{host: "a"}} = Scheduler.request(s, pool("p1", %{}))

    # A pool request takes no host's slot, and needs out of shape are refused.
    assert {:refused, {:unknown_resource, "slot"}} =
             Scheduler.request(s, pool("p2", %{}, units: %{"slot" => 1}))

    assert {:refused, {:bad, :needs}} = Scheduler.request(s, pool("p3", %{gpu: 1}))
  end

  test "a Scheduler without a pool refuses a pool request", ctx do
    s = start(ctx, pool: nil)
    assert {:refused, :no_pool} = Scheduler.request(s, pool("r1", %{}))
  end

  describe "an operator's hold of a pool host (F-465, Pool.tla's Hold and NoGrantWhileHeld)" do
    test "a held host gets no grant while another host does, and a release lets grants go back",
         ctx do
      beat(ctx, "a", free_cores: 4)
      beat(ctx, "b", free_cores: 1)
      s = start(ctx)

      assert {:ok, :held} = Scheduler.hold_host(s, "a", "the operator works on it")
      assert {:ok, :already_held} = Scheduler.hold_host(s, "a", "again", end: true)

      assert {:ok, [%{host: "a", why: "the operator works on it", end_work: false, since: since}]} =
               Scheduler.held_hosts(s)

      assert since == now(ctx)

      # a ranks first by its free cores, but the hold passes it over: b takes the request.
      assert {:ok, %{host: "b"}} = Scheduler.request(s, pool("r1", %{cores: 1}))
      # b is full now; a is held, so the next waits, of any class.
      assert {:queued, %{id: "r2"}} =
               Scheduler.request(s, pool("r2", %{cores: 1}, class: :main))

      # The release serves the queue at once: r2 goes to a.
      assert {:ok, :released} = Scheduler.release_host(s, "a")
      assert_receive {:lease, "r2", {:ok, %{host: "a"}}}
      assert {:ok, :not_held} = Scheduler.release_host(s, "a")
      assert {:ok, []} = Scheduler.held_hosts(s)
    end

    test "a hold survives a restart of the Scheduler", ctx do
      beat(ctx, "a", free_cores: 4)
      s = start(ctx)
      assert {:ok, :held} = Scheduler.hold_host(s, "a", "too hot")
      :ok = stop_supervised(Scheduler)

      s = start(ctx)
      assert {:ok, [%{host: "a", why: "too hot"}]} = Scheduler.held_hosts(s)
      assert {:queued, %{id: "r1"}} = Scheduler.request(s, pool("r1", %{cores: 1}))
      assert {:ok, :released} = Scheduler.release_host(s, "a")
      assert_receive {:lease, "r1", {:ok, %{host: "a"}}}
    end

    test "a hold that keeps the work marks no lease; one that ends it marks each on the host",
         ctx do
      beat(ctx, "a", free_cores: 4)
      beat(ctx, "b", free_cores: 4)
      s = start(ctx)

      assert {:ok, %{id: on_a, host: "a"}} = Scheduler.request(s, pool("r1", %{host: "a"}))
      assert {:ok, %{id: on_b, host: "b"}} = Scheduler.request(s, pool("r2", %{host: "b"}))

      assert {:ok, :held} = Scheduler.hold_host(s, "b", "keep")
      assert %{end_asked: nil, released_at: nil} = row(s, on_b)

      assert {:ok, :held} = Scheduler.hold_host(s, "a", "end", end: true)
      assert_receive {:cue, %{ids: [^on_a]}}
      # The lease stays held until its job's end is read: only its mark is new.
      assert %{end_asked: "held", released_at: nil} = row(s, on_a)
      assert %{end_asked: nil} = row(s, on_b)
    end

    # F-716, `Pool.tla`'s Drained and DrainedIsIdle: a held pool host reads draining with its
    # open leases, and drained once none is left; notify is told so once.
    test "a held host drains: draining with its open count, then drained once", ctx do
      beat(ctx, "a", free_cores: 4)
      {:ok, ended} = Agent.start_link(fn -> MapSet.new() end)
      state = fn key -> if key in Agent.get(ended, & &1), do: :ended, else: :live end
      s = start(ctx, holders: %{"work" => each_key(state)})
      assert {:ok, %{id: one, host: "a"}} = Scheduler.request(s, pool("d-1", %{host: "a"}))
      assert {:ok, %{id: two, host: "a"}} = Scheduler.request(s, pool("d-2", %{host: "a"}))

      assert {:ok, :held} = Scheduler.hold_host(s, "a", "power off")
      assert {:ok, [%{host: "a", state: :draining, open: 2}]} = Scheduler.held_hosts(s)

      Agent.update(ended, &MapSet.put(&1, "d-1"))
      Scheduler.cue(s, %{topic: "jobs:ws"})
      assert_receive {:cue, %{ids: [^one]}}
      assert {:ok, [%{host: "a", state: :draining, open: 1}]} = Scheduler.held_hosts(s)
      refute_received {:cue, %{drained: _}}

      Agent.update(ended, &MapSet.put(&1, "d-2"))
      Scheduler.cue(s, %{topic: "jobs:ws"})
      assert_receive {:cue, %{ids: [^two]}}
      assert_receive {:cue, %{topic: "scheduler:ws", drained: "a"}}
      assert {:ok, [%{host: "a", state: :drained, open: 0}]} = Scheduler.held_hosts(s)

      # Said once: later checks say nothing more. The held host is granted nothing: a request
      # only it could take is refused `no_member` at once (`Pool.tla`'s InTime, F-635).
      Scheduler.cue(s, %{topic: "jobs:ws"})

      assert {:refused, {:no_member, [{"a", {:held, "power off"}} | _]}} =
               Scheduler.request(s, pool("d-3", %{host: "a"}))

      assert {:ok, [%{host: "a", state: :drained, open: 0}]} = Scheduler.held_hosts(s)
      refute_received {:cue, %{drained: _}}

      # A pool host held with no lease is drained at its hold; a host outside the pool takes
      # the requests that name it, so it has no drain state.
      assert {:ok, :held} = Scheduler.hold_host(s, "b", "power off")
      assert_receive {:cue, %{drained: "b"}}
      assert {:ok, :held} = Scheduler.hold_host(s, "mac", "the operator's")
      refute_received {:cue, %{drained: "mac"}}

      assert {:ok, [_a, %{host: "b", state: :drained}, %{host: "mac", state: nil, open: nil}]} =
               Scheduler.held_hosts(s)
    end

    test "a host it leases for is held, any other refused, and so is a why out of shape", ctx do
      s = start(ctx)
      # F-624: this host and a host a resource names are held too; only a pool host's leases
      # are read for the end mark.
      assert {:ok, :held} = Scheduler.hold_host(s, "ws", "the operator's")
      assert {:ok, :held} = Scheduler.hold_host(s, "mac", "the operator's")
      assert {:refused, {:no_end, "mac"}} = Scheduler.hold_host(s, "mac", "x", end: true)
      assert {:refused, {:unknown_host, "zz"}} = Scheduler.hold_host(s, "zz", "no")
      assert {:refused, {:bad, :why}} = Scheduler.hold_host(s, "a", "")
      assert {:refused, {:bad, :end}} = Scheduler.hold_host(s, "a", "x", end: :yes)

      assert {:ok, [%{host: "mac"}, %{host: "ws"}]} = Scheduler.held_hosts(s)

      # F-1003: a request that names the held host is refused, and this host's own is granted.
      slot = %{
        id: "m1",
        class: :heavy,
        module: "m",
        units: %{"slot" => 1},
        holder: {"work", "m1"}
      }

      assert {:refused, {:held, "the operator's"}} =
               Scheduler.request(s, Map.put(slot, :where, %{host: "mac"}))

      assert {:ok, %{units: %{"slot" => 1}}} = Scheduler.request(s, %{slot | id: "m2"})

      other = [pool: nil, db: Path.join(test_dir(), "other.db")]
      s2 = start_supervised!({Scheduler, Keyword.merge(ctx.opts, other)}, id: :no_pool)
      assert {:refused, {:unknown_host, "a"}} = Scheduler.hold_host(s2, "a", "no pool")
      assert {:ok, :held} = Scheduler.hold_host(s2, "ws", "no pool")
    end
  end
end
