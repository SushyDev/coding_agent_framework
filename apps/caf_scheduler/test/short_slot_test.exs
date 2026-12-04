defmodule CodingAgentFramework.ShortSlotTest do
  @moduledoc """
  One heavy slot a long run cannot take (F-438), against `ShortSlot.tla`: three slots, one
  kept for runs estimated under 30 minutes. The owner of the work and the clock are stand-ins
  the test sets.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler
  alias CodingAgentFramework.Scheduler.Short

  doctest Short

  @min 60_000
  @short %{resource: "slot", reserve: 1, under: 30 * @min}

  setup do
    {:ok, work} = Agent.start_link(fn -> %{} end)
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    test = self()

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 3},
      holders: %{"work" => fn key -> Agent.get(work, &Map.get(&1, key, :live)) end},
      clock: fn -> Agent.get(clock, & &1) end,
      notify: &send(test, {:cue, &1}),
      queue_bound: 4,
      max_wait: 60_000,
      short: @short
    ]

    %{opts: opts, work: work, clock: clock}
  end

  defp req(id, more \\ []) do
    Map.merge(
      %{id: id, class: :heavy, module: "m", units: %{"slot" => 1}, holder: {"work", id}},
      Map.new(more)
    )
  end

  defp at(ctx, ms), do: Agent.update(ctx.clock, fn _ -> ms end)

  # The work ends, and the release's cue is waited for: a lease's grant and its release each
  # announce its id once.
  defp ended(ctx, s, %{id: id}) do
    assert_receive {:cue, %{ids: [^id]}}
    Agent.update(ctx.work, &Map.put(&1, "#{row(s, id).request_id}", :ended))
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:cue, %{ids: [^id]}}
  end

  defp row(s, id), do: Enum.find(Scheduler.leases(s), &(&1.id == id))

  test "a short run takes the kept slot while two long runs hold the others; a long one waits",
       ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    assert {:ok, full1} = Scheduler.request(s, req("full-1", key: "full"))
    assert {:ok, _} = Scheduler.request(s, req("full-2", key: "full"))

    # A slot is free, but it is the kept one: a long run waits for it.
    assert {:queued, _} = Scheduler.request(s, req("full-3", key: "full"))
    assert %{"slot" => 1} = Scheduler.waiting(s)

    # A declared bound of 13 minutes is short: it takes the kept slot at once.
    assert {:ok, %{short: true, estimate: 780_000} = land} =
             Scheduler.request(s, req("land", key: "land", bound: 13 * @min))

    # The short run ends: the kept slot is free again, and stays free while only long runs wait.
    ended(ctx, s, land)
    # A call after the cue: the check that released it has served the queue too.
    assert %{"slot" => 1} = Scheduler.waiting(s)
    refute_received {:lease, "full-3", _}

    # A long run ends: its slot goes to the waiting long run.
    ended(ctx, s, full1)
    assert_receive {:lease, "full-3", {:ok, %{short: false}}}
  end

  test "a run with no history is long", ctx do
    s = start_supervised!({Scheduler, ctx.opts})
    {:ok, a} = Scheduler.request(s, req("a", key: "full"))
    {:ok, _} = Scheduler.request(s, req("b"))

    assert {:queued, _} = Scheduler.request(s, req("new", key: "new"))
    ended(ctx, s, a)
    assert_receive {:lease, "new", {:ok, %{key: "new", estimate: nil, short: false}}}
  end

  test "an overrun is recorded, never ended, and the key's next estimate is longer", ctx do
    s = start_supervised!({Scheduler, ctx.opts})

    # The key's first run has no history: long. It takes 10 minutes.
    {:ok, %{short: false} = first} = Scheduler.request(s, req("land-1", key: "land"))
    at(ctx, 10 * @min)
    ended(ctx, s, first)

    # Its next is short by that time, and runs an hour.
    assert {:ok, %{short: true, estimate: 600_000} = second} =
             Scheduler.request(s, req("land-2", key: "land"))

    at(ctx, 70 * @min)

    # Still held, past its estimate: the next ask reads its time so far, and is long.
    assert {:ok, %{short: false, estimate: 3_600_000}} =
             Scheduler.request(s, req("land-3", key: "land"))

    assert %{released_at: nil, overrun: nil} = row(s, second.id)

    # Released at its own end, never before: 50 minutes past its estimate of 10.
    ended(ctx, s, second)
    assert %{overrun: 3_000_000, short: true} = row(s, second.id)
  end

  test "a short option out of shape, naming no resource, or keeping every slot stops it", ctx do
    Process.flag(:trap_exit, true)

    for bad <- [
          %{resource: "slot", reserve: 3, under: 1},
          %{resource: "seat", reserve: 1, under: 1},
          %{resource: "slot"}
        ] do
      assert {:error, {:bad, :short}} = Scheduler.start_link(Keyword.put(ctx.opts, :short, bad))
    end
  end
end
