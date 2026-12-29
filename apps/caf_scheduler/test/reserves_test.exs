defmodule CodingAgentFramework.ReservesTest do
  @moduledoc """
  Both reserves on one resource (F-680, `Schedule.tla`'s shapes `Reserves` and `ReservesLand`),
  against a real `Scheduler`: three slots, one kept for short runs and one for landings. A
  short run finds a slot while the short runs hold fewer than their reserve (`ShortFindsSlot`),
  a landing does while the landings hold fewer than theirs (`LandingFindsSlot`), and the short
  units hold only short runs and the landing units only landings (`ReservesApart`). The owner
  of the work is a stand-in the test sets.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @min 60_000
  @short %{resource: "slot", reserve: 1, under: 30 * @min}
  @keep %{resource: "slot", reserve: 1}

  setup do
    {:ok, work} = Agent.start_link(fn -> %{} end)
    test = self()

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 3},
      holders: %{"work" => each_key(fn key -> Agent.get(work, &Map.get(&1, key, :live)) end)},
      notify: &send(test, {:cue, &1}),
      queue_bound: 8,
      max_wait: scaled(60_000),
      short: @short,
      landing_reserve: @keep
    ]

    %{opts: opts, work: work}
  end

  # A long run has no history and no bound; a short one declares a bound of 13 minutes.
  defp long(id, class), do: req(id, class, key: id)
  defp short(id, class), do: req(id, class, key: id, bound: 13 * @min)

  defp req(id, class, more) do
    Map.merge(
      %{id: id, class: class, module: "m", units: %{"slot" => 1}, holder: {"work", id}},
      Map.new(more)
    )
  end

  # The work ends, and the release's cue is waited for: a lease's grant and its release each
  # announce its id once.
  defp ended(ctx, s, %{id: id}) do
    assert_receive {:cue, %{ids: [^id]}}
    Agent.update(ctx.work, &Map.put(&1, row(s, id).request_id, :ended))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:cue, %{ids: [^id]}}
  end

  defp row(s, id), do: Enum.find(Scheduler.leases(s), &(&1.id == id))

  # The slots the unreleased leases hold, by whether each is short and a landing.
  defp held(s) do
    for %{released_at: nil, outcome: "granted"} = l <- Scheduler.leases(s),
        do: {l.short == true, to_string(l.class) == "landing"}
  end

  test "Reserves: one long heavy run, then a short run and a landing at once", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, h1} = Scheduler.request(s, long("h1", :heavy))

    # Two slots are free, but each is kept: a second long heavy run waits (the third check,
    # `TwoChecks` its break).
    assert {:queued, _} = Scheduler.request(s, long("h2", :heavy))

    # A short heavy run and a long landing are each granted at once.
    assert {:ok, %{short: true}} = Scheduler.request(s, short("s1", :heavy))
    assert {:ok, %{in_reserve: true}} = Scheduler.request(s, long("l1", :landing))
    assert Enum.sort(held(s)) == [{false, false}, {false, true}, {true, false}]

    # The long heavy run ends: its slot goes to the long heavy run that waits.
    ended(ctx, s, h1)
    assert_receive {:lease, "h2", {:ok, _}}
  end

  test "ReservesLand: a second long landing never takes the short slot", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, _} = Scheduler.request(s, long("h1", :heavy))
    assert {:ok, %{in_reserve: true} = l1} = Scheduler.request(s, long("l1", :landing))

    # The one free slot is the short runs': a long landing waits (`LandingTakesShort` its
    # break), and holds no unit while the long runs' share is full, so a short heavy run, of a
    # lower class, takes the slot past it.
    assert {:queued, _} = Scheduler.request(s, long("l2", :landing))
    assert {:ok, %{short: true}} = Scheduler.request(s, short("s1", :heavy))

    # The kept landing's slot frees: the waiting landing takes it.
    ended(ctx, s, l1)
    assert_receive {:lease, "l2", {:ok, _}}
  end

  test "a short landing takes any free slot, the short runs' among them", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, _} = Scheduler.request(s, long("h1", :heavy))
    assert {:ok, %{in_reserve: true}} = Scheduler.request(s, long("l1", :landing))
    assert {:ok, %{short: true}} = Scheduler.request(s, short("l2", :landing))
    assert {:queued, _} = Scheduler.request(s, short("s1", :heavy))
  end

  test "the two reserves must leave a slot for a long heavy run (RoomLeft)", ctx do
    Process.flag(:trap_exit, true)

    for {resources, short} <- [
          {%{"slot" => 2}, @short},
          {%{"slot" => 3}, %{@short | reserve: 2}}
        ] do
      opts = Keyword.merge(ctx.opts, resources: resources, short: short)
      assert {:error, {:bad, :landing_reserve}} = Scheduler.start_link(opts)
    end
  end
end
