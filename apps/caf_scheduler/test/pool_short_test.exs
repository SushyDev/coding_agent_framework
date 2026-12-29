defmodule CodingAgentFramework.PoolShortTest do
  @moduledoc """
  A pool grant on the workstation is estimated as a local heavy run is (F-747, `Schedule.tla`'s
  shape `ReservesPool`), against a real `Scheduler`: three slots, one kept for short runs and
  one for landings, and this host a pool member whose room is one slot. host_b is a remote
  member with no beat, so only the workstation can take a pool run. The owner of the work and
  the clock are stand-ins the test sets.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_max_wait 60_000

  @min 60_000
  @gb 1_000_000_000

  setup do
    {:ok, work} = Agent.start_link(fn -> %{} end)
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    state = fn key -> Agent.get(work, &Map.get(&1, key, :live)) end
    test = self()

    workstation = %{os: "linux", cores: 8, mem: 32 * @gb, has: [], units: %{"slot" => 1}}

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 3},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(clock, & &1) end,
      notify: &send(test, {:cue, &1}),
      queue_bound: 8,
      max_wait: @subject_max_wait,
      short: %{resource: "slot", reserve: 1, under: 30 * @min},
      landing_reserve: %{resource: "slot", reserve: 1},
      pool: [hosts: ["host_b"], beats: fn -> [] end, lost: 10_000, workstation: workstation]
    ]

    %{opts: opts, work: work, clock: clock}
  end

  # A pool run's request that its wrapper may run here; `more` gives its key and bound.
  defp pool(id, more) do
    Map.merge(
      %{
        id: id,
        class: :heavy,
        module: "p",
        units: %{},
        holder: {"work", "job-" <> id},
        where: :pool,
        needs: %{},
        local: {"run", id}
      },
      Map.new(more)
    )
  end

  defp local(id, class, more),
    do:
      Map.merge(
        %{id: id, class: class, module: "m", units: %{"slot" => 1}, holder: {"work", id}},
        Map.new(more)
      )

  # The work ends, and the release's cue is waited for: a lease's grant and its release each
  # announce its id once. A pool lease on this host is held by its wrapper's holder.
  defp ended(ctx, s, %{id: id}) do
    assert_receive {:cue, %{ids: [^id]}}
    {_kind, key} = row(s, id).holder
    Agent.update(ctx.work, &Map.put(&1, key, :ended))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:cue, %{ids: [^id]}}
  end

  defp row(s, id), do: Enum.find(Scheduler.leases(s), &(&1.id == id))

  # The slots the unreleased leases hold, by whether each is short and a landing.
  defp held(s) do
    for %{released_at: nil, outcome: "granted"} = l <- Scheduler.leases(s),
        do: {l.short == true, to_string(l.class) == "landing"}
  end

  test "a short pool grant takes the short slot beside a long run; one with no estimate waits",
       ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, %{short: false}} = Scheduler.request(s, local("h1", :heavy, key: "h1"))

    # The long runs' one slot is held: a pool run with no estimate is long, and waits though
    # the short slot is free (`NoEstimateShort` its break).
    assert {:queued, %{members: members}} = Scheduler.request(s, pool("p1", key: "p1"))
    assert {"ws", :full} in members

    # A pool run declaring 13 minutes is short: the workstation takes it in the short slot
    # (`PoolAlwaysLong` its break), and its row keeps the estimate.
    assert {:ok, %{host: "ws", short: true, estimate: 780_000}} =
             Scheduler.request(s, pool("p2", key: "p2", bound: 13 * @min))

    # The landing still finds its kept slot.
    assert {:ok, %{in_reserve: true}} = Scheduler.request(s, local("l1", :landing, key: "l1"))
    assert Enum.sort(held(s)) == [{false, false}, {false, true}, {true, false}]
  end

  test "a pool run's key is estimated by its times on this host, a local run's among them",
       ctx do
    s = start_supervised!({Scheduler, ctx.opts})

    # A local run of key "k" took 10 minutes.
    assert {:ok, k1} = Scheduler.request(s, local("k1", :heavy, key: "k"))
    Agent.update(ctx.clock, fn _ -> 10 * @min end)
    ended(ctx, s, k1)

    # A long run holds the long runs' slot: the pool run of key "k" is short by that time.
    assert {:ok, %{short: false}} = Scheduler.request(s, local("h1", :heavy, key: "h1"))

    assert {:ok, %{host: "ws", short: true, estimate: 600_000} = p1} =
             Scheduler.request(s, pool("p1", key: "k"))

    # It runs 50 minutes: its own time joins the key's, so the next ask of "k" is long.
    Agent.update(ctx.clock, fn _ -> 60 * @min end)
    ended(ctx, s, p1)
    assert {:queued, _} = Scheduler.request(s, local("k2", :heavy, key: "k"))
  end
end
