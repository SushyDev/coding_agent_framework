defmodule CodingAgentFramework.Scheduler.PlaceTest do
  @moduledoc """
  A place kept after a wait ran out (F-451, `Schedule.tla`'s shapes `Place` and `Chain`): a
  request under a place key refused `caller_gone` at its own wait, or `deadline` at its class's
  (F-452), keeps its first ask's time for the grace, and a new request under that key takes it
  once. A taken place survives a stop and a lost answer (F-452, shapes `PlaceStop` and
  `PlaceCrash`). A caller that died keeps its place for an ask again by the same unit, and a
  kept place is a row, so a restart keeps it (F-607, shape `Requeue`). A kept place passes a full
  queue (F-765, shape `PlaceBound`). The clock is the test's, so
  the grace passes when the test says; the waits are real timers, short but
  sized to the load: one that passes before its request is queued is refused at once.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_max_wait 60_000

  setup do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    {:ok, work} = Agent.start_link(fn -> %{} end)

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => each_key(fn key -> Agent.get(work, &Map.get(&1, key, :live)) end)},
      clock: fn -> Agent.get(clock, & &1) end,
      queue_bound: 4,
      max_wait: @subject_max_wait,
      place_grace: 120_000,
      place_keeps: 2
    ]

    %{opts: opts, clock: clock, work: work}
  end

  defp start(ctx, more \\ []), do: start_supervised!({Scheduler, Keyword.merge(ctx.opts, more)})

  defp req(id, more \\ []) do
    %{id: id, class: :heavy, module: "m", account: nil, units: %{"slot" => 1}}
    |> Map.put(:holder, {"work", id})
    |> Map.merge(Map.new(more))
  end

  defp later(ctx, ms), do: Agent.update(ctx.clock, &(&1 + ms))

  defp ended(ctx, s, key) do
    Agent.update(ctx.work, &Map.put(&1, key, :ended))
    Scheduler.cue(s, %{topic: "sessions:ws"})
  end

  # "a1" asks under the key and its wait ends; "b" asked after it, with no key.
  defp ended_wait(ctx, s) do
    {:ok, _} = Scheduler.request(s, req("held"))
    {:queued, _} = Scheduler.request(s, req("a1", place: "fix-1.run-42", wait: scaled(200)))
    later(ctx, 10)
    {:queued, _} = Scheduler.request(s, req("b"))

    assert_receive {:lease, "a1",
                    {:refused, {:caller_gone, at, %{place: "fix-1.run-42", until: until}}}}

    assert until == at + 120_000
  end

  test "a request asked again under its key within the grace is granted before a later one",
       ctx do
    s = start(ctx)
    ended_wait(ctx, s)
    later(ctx, 60_000)

    assert {:queued, %{position: 1}} = Scheduler.request(s, req("a2", place: "fix-1.run-42"))
    # The place is kept once: a third ask under the key is new.
    assert {:queued, %{position: 3}} = Scheduler.request(s, req("a3", place: "fix-1.run-42"))

    ended(ctx, s, "held")
    assert_receive {:lease, "a2", {:ok, _}}
    refute_received {:lease, "b", _}
  end

  test "an ask after the grace, or under another key, is new", ctx do
    s = start(ctx)
    ended_wait(ctx, s)
    assert {:queued, %{position: 2}} = Scheduler.request(s, req("other", place: "lint"))
    later(ctx, 120_001)
    assert {:queued, %{position: 3}} = Scheduler.request(s, req("a2", place: "fix-1.run-42"))

    ended(ctx, s, "held")
    assert_receive {:lease, "b", {:ok, _}}
  end

  test "a chain keeps a place at most place_keeps times", ctx do
    s = start(ctx, place_keeps: 1)
    ended_wait(ctx, s)

    # The kept place, its wait ending too: its time was kept once, so it keeps no place.
    assert {:queued, %{position: 1}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42", wait: scaled(200)))

    assert_receive {:lease, "a2", {:refused, {:caller_gone, _}}}
    assert {:queued, %{position: 2}} = Scheduler.request(s, req("a3", place: "fix-1.run-42"))
  end

  test "a chain at place_keeps 2 keeps a place twice, and the third re-ask is new", ctx do
    s = start(ctx)
    ended_wait(ctx, s)

    # a2 takes a1's place and keeps it again when its wait ends; a3 takes it a second time.
    assert {:queued, %{position: 1}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42", wait: scaled(200)))

    assert_receive {:lease, "a2", {:refused, {:caller_gone, _, %{place: "fix-1.run-42"}}}}

    assert {:queued, %{position: 1}} =
             Scheduler.request(s, req("a3", place: "fix-1.run-42", wait: scaled(200)))

    # Its time was kept twice, so its ended wait keeps none, and the next ask is new.
    assert_receive {:lease, "a3", {:refused, {:caller_gone, _}}}
    assert {:queued, %{position: 2}} = Scheduler.request(s, req("a4", place: "fix-1.run-42"))
  end

  test "place_grace and place_keeps out of shape stop the Scheduler by name", ctx do
    Process.flag(:trap_exit, true)

    for {opt, bad} <- [place_grace: 0, place_grace: nil, place_keeps: -1, place_keeps: 1.5] do
      assert {:error, {:bad, ^opt}} =
               Scheduler.start_link(Keyword.put(ctx.opts, opt, bad))
    end
  end

  test "the defaults keep a place 24 times for half an hour", ctx do
    s = start_supervised!({Scheduler, Keyword.drop(ctx.opts, [:place_grace, :place_keeps])})
    {:ok, _} = Scheduler.request(s, req("held"))

    # Each ask takes the place the last one's ended wait kept, 30 minutes less 1 ms later.
    for n <- 0..23 do
      id = "a#{n}"

      assert {:queued, %{position: 1, taken: taken}} =
               Scheduler.request(s, req(id, place: "fix-1.run-42", wait: scaled(200)))

      assert taken == if(n > 0, do: %{at: 1_000_000, kept: n})
      assert_receive {:lease, ^id, {:refused, {:caller_gone, _, place}}}
      assert place == %{place: "fix-1.run-42", until: Agent.get(ctx.clock, & &1) + 1_800_000}
      later(ctx, 1_799_999)
    end

    # The 24th ask again takes the place a 24th time, and its ended wait keeps none.
    assert {:queued, %{taken: %{kept: 24}}} =
             Scheduler.request(s, req("a24", place: "fix-1.run-42", wait: scaled(200)))

    assert_receive {:lease, "a24", {:refused, {:caller_gone, _}}}
    assert {:queued, %{taken: nil}} = Scheduler.request(s, req("a25", place: "fix-1.run-42"))
  end

  # F-607, `Schedule.tla`'s shape "Requeue": a builder stops its queued run to merge its trunk,
  # and asks again from the same worktree, under the same key, at a new head.
  test "a caller seen dead keeps its place for an ask again by the same unit", ctx do
    s = start(ctx)
    {:ok, _} = Scheduler.request(s, req("held"))
    caller = Task.async(fn -> Scheduler.request(s, req("a1", place: "fix-1.run-42")) end)
    {:queued, _} = Task.await(caller, scaled(5_000))
    later(ctx, 10)
    {:queued, _} = Scheduler.request(s, req("b"))

    {:ok, _} =
      await(fn ->
        case Enum.find(Scheduler.leases(s), &(&1.request_id == "a1")) do
          %{reason: "caller_gone", place: "fix-1.run-42"} = row -> {:ok, row}
          other -> {:no, other}
        end
      end)

    later(ctx, 60_000)

    # Another class under the key is another unit: it takes no place.
    assert {:queued, %{taken: nil}} =
             Scheduler.request(s, req("d", class: :delegate, place: "fix-1.run-42"))

    assert {:queued, %{position: 1, taken: %{at: 1_000_000, kept: 1}}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42"))

    ended(ctx, s, "held")
    assert_receive {:lease, "d", {:ok, %{id: d}}}
    ended(ctx, s, "d")
    assert_receive {:lease, "a2", {:ok, %{id: a2}}}
    assert a2 > d
    refute_received {:lease, "b", {:ok, _}}
  end

  # F-607, `Schedule.tla`'s RestartKeepsPlace: the kept place is the ended wait's row.
  test "a kept place not yet taken survives a restart", ctx do
    s = start(ctx)
    ended_wait(ctx, s)
    stop_supervised!(Scheduler)
    s = start(ctx)

    assert {:queued, %{position: 1}} = Scheduler.request(s, req("held2", first: 999_000))
    assert {:queued, %{position: 2}} = Scheduler.request(s, req("b", first: 1_000_010))

    assert {:queued, %{position: 2, taken: %{at: 1_000_000, kept: 1}}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42"))

    ended(ctx, s, "held")
    assert_receive {:lease, "held2", {:ok, _}}
    ended(ctx, s, "held2")
    assert_receive {:lease, "a2", {:ok, _}}
    refute_received {:lease, "b", {:ok, _}}
  end

  # F-412, F-607: a waiter the drain refused `stopping` asks again after the restart with its
  # first ask's time, and keeps its place before a request first asked after it, though that
  # one asked again first.
  test "a waiter refused stopping keeps its place when it asks again after the restart", ctx do
    s = start(ctx)
    {:ok, _} = Scheduler.request(s, req("held"))
    first = Agent.get(ctx.clock, & &1)
    {:queued, _} = Scheduler.request(s, req("a", place: "fix-1.run-42", first: first))
    later(ctx, 10)
    {:queued, _} = Scheduler.request(s, req("b", first: first + 10))

    assert {:ok, %{refused: 2}} = Scheduler.drain(s)
    assert_receive {:lease, "a", {:refused, {:stopping, nil}}}
    stop_supervised!(Scheduler)
    s = start(ctx)

    assert {:queued, %{position: 1}} = Scheduler.request(s, req("b", first: first + 10))

    assert {:queued, %{position: 1, taken: nil}} =
             Scheduler.request(s, req("a", place: "fix-1.run-42", first: first))

    ended(ctx, s, "held")
    assert_receive {:lease, "a", {:ok, _}}
    refute_received {:lease, "b", {:ok, _}}
  end

  test "a place key out of shape is refused by name", ctx do
    s = start(ctx)

    for key <- ["", String.duplicate("k", 65), 7] do
      assert {:refused, {:bad, :place}} = Scheduler.request(s, req("x", place: key))
    end
  end

  # F-452, `Schedule.tla`'s shape "PlaceStop": a2 took a1's place and is queued in it when the
  # node stops. Answers the new Scheduler, b and a2 asked again in that order.
  defp through_stop(ctx, more \\ []) do
    s = start(ctx, more)
    ended_wait(ctx, s)
    later(ctx, 60_000)
    first = Agent.get(ctx.clock, & &1)

    assert {:queued, %{position: 1, taken: %{at: 1_000_000, kept: 1} = taken}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42", first: first))

    assert {:ok, %{refused: 2}} = Scheduler.drain(s)
    stop_supervised!(Scheduler)
    s = start(ctx, more)

    assert {:queued, %{position: 1, taken: nil}} =
             Scheduler.request(s, req("b", first: 1_000_010))

    %{s: s, first: first, taken: taken}
  end

  test "a request queued in a kept place keeps it through a stop, before a later first ask",
       ctx do
    %{s: s, first: first, taken: taken} = through_stop(ctx)
    a2 = req("a2", place: "fix-1.run-42", first: first, taken: taken)

    assert {:queued, %{position: 1, taken: ^taken}} = Scheduler.request(s, a2)

    ended(ctx, s, "held")
    assert_receive {:lease, "a2", {:ok, _}}
    refute_received {:lease, "b", {:ok, _}}
  end

  test "a kept place's count is not reset by a stop", ctx do
    %{s: s, first: first, taken: taken} = through_stop(ctx, place_keeps: 1)
    a2 = req("a2", place: "fix-1.run-42", first: first, taken: taken, wait: scaled(200))

    assert {:queued, %{position: 1}} = Scheduler.request(s, a2)

    # Its time was kept once, so at place_keeps 1 its ended wait keeps none.
    assert_receive {:lease, "a2", {:refused, {:caller_gone, _}}}
    assert {:queued, %{position: 2}} = Scheduler.request(s, req("a3", place: "fix-1.run-42"))
  end

  test "a taken place that is not the rows' is refused place_unknown", ctx do
    %{s: s, first: first, taken: taken} = through_stop(ctx)
    a2 = req("a2", place: "fix-1.run-42", first: first, taken: taken)

    for bad <- [
          # Earlier than the place it kept, or with another count.
          %{a2 | taken: %{taken | at: taken.at - 1}},
          %{a2 | taken: %{taken | kept: 2}},
          # The place another id took.
          %{a2 | id: "x", holder: {"work", "x"}}
        ] do
      assert {:refused, {:place_unknown, nil}} = Scheduler.request(s, bad)
    end

    assert %{reason: "place_unknown", retry_at: nil} =
             Enum.find(Scheduler.leases(s), &(&1.request_id == "x"))

    # Those refusals' rows took nothing, so the honest pair is still the id's place.
    assert {:queued, %{position: 1, taken: ^taken}} = Scheduler.request(s, a2)
  end

  # `Schedule.tla`'s shape "PlaceCrash": the Scheduler ended after the take and before its
  # reply, so the plug asks again with no pair. The row its id took orders it.
  test "a request that carries no pair is ordered by the place its id took", ctx do
    %{s: s, first: first, taken: taken} = through_stop(ctx)

    assert {:queued, %{position: 1, taken: ^taken}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42", first: first))

    ended(ctx, s, "held")
    assert_receive {:lease, "a2", {:ok, _}}
    refute_received {:lease, "b", {:ok, _}}
  end

  # `Schedule.tla`'s TakenIsRow: a request asked again whose first ask came before the place
  # would be ordered by its own time, not the row's; the place stays for a later first ask.
  test "a request takes no place first asked after its own first ask", ctx do
    s = start(ctx)
    ended_wait(ctx, s)
    later(ctx, 60_000)

    assert {:queued, %{position: 1, taken: nil}} =
             Scheduler.request(s, req("w", place: "fix-1.run-42", first: 999_000))

    assert {:queued, %{taken: %{at: 1_000_000, kept: 1}}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42"))
  end

  test "a taken place out of shape is refused by name", ctx do
    s = start(ctx)

    for {taken, more} <- [
          {%{at: 1, kept: 1}, []},
          {%{at: 1, kept: 0}, [place: "k"]},
          {%{at: "1", kept: 1}, [place: "k"]},
          {1, [place: "k"]}
        ] do
      assert {:refused, {:bad, :taken}} = Scheduler.request(s, req("x", [taken: taken] ++ more))
    end
  end

  test "a wait that ends at its class's deadline keeps its place too", ctx do
    s = start(ctx, max_wait: scaled(200))
    {:ok, _} = Scheduler.request(s, req("held"))
    {:queued, _} = Scheduler.request(s, req("a1", place: "fix-1.run-42"))
    later(ctx, 10)

    assert_receive {:lease, "a1",
                    {:refused, {:deadline, at, %{place: "fix-1.run-42", until: until}}}}

    assert until == at + 120_000

    # Every heavy request waits that short time here, so the taken place shows in the answer itself.
    assert {:queued, %{taken: %{at: 1_000_000, kept: 1}}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42"))
  end

  # F-765, `Schedule.tla`'s shape "PlaceBound". At a bound of 2, a1's wait ends and frees its
  # spot, and "c" fills it. The ask again that takes a1's place is still queued, at its place.
  describe "a kept place passes a full queue" do
    setup ctx do
      s = start(ctx, queue_bound: 2)
      ended_wait(ctx, s)
      assert {:queued, _} = Scheduler.request(s, req("c"))
      %{s: s}
    end

    test "the ask again is queued ahead of the request that filled the spot", ctx do
      assert {:refused, {:queue_full, _}} = Scheduler.request(ctx.s, req("d"))

      assert {:queued, %{position: 1, taken: %{at: 1_000_000, kept: 1}}} =
               Scheduler.request(ctx.s, req("a2", place: "fix-1.run-42"))

      # The place was taken, so a second ask under the key is refused as before.
      assert {:refused, {:queue_full, _}} =
               Scheduler.request(ctx.s, req("a3", place: "fix-1.run-42"))

      ended(ctx, ctx.s, "held")
      assert_receive {:lease, "a2", {:ok, _}}
      refute_received {:lease, "b", {:ok, _}}
    end

    test "an ask after the grace is refused queue_full", ctx do
      later(ctx, 120_001)

      assert {:refused, {:queue_full, _}} =
               Scheduler.request(ctx.s, req("a2", place: "fix-1.run-42"))
    end
  end

  test "after a restart, the ask again takes its kept place past a full queue", ctx do
    s = start(ctx, queue_bound: 2)
    ended_wait(ctx, s)
    stop_supervised!(Scheduler)
    s = start(ctx, queue_bound: 2)
    assert {:queued, _} = Scheduler.request(s, req("b", first: 1_000_010))
    assert {:queued, _} = Scheduler.request(s, req("c"))

    assert {:queued, %{position: 1, taken: %{at: 1_000_000, kept: 1}}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42"))
  end

  # F-765: the place an id took passes a full queue for that id's current ask, which a stop's
  # `stopping` keeps current. Its wait ending ends it, so the same id asking later is refused.
  test "an id's taken place passes a full queue after a stop, until its wait ends", ctx do
    %{s: s, first: first, taken: taken} = through_stop(ctx, queue_bound: 2, place_keeps: 1)
    assert {:queued, _} = Scheduler.request(s, req("c"))
    a2 = req("a2", place: "fix-1.run-42", first: first, taken: taken)

    assert {:queued, %{position: 1, taken: ^taken}} =
             Scheduler.request(s, Map.put(a2, :wait, 30))

    # b and c fill the bound again.
    assert_receive {:lease, "a2", {:refused, {:caller_gone, _}}}
    assert {:refused, {:queue_full, _}} = Scheduler.request(s, a2)
  end
end
