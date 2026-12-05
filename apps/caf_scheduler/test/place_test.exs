defmodule CodingAgentFramework.Scheduler.PlaceTest do
  @moduledoc """
  A place kept after a wait ran out (F-451, `Schedule.tla`'s shapes `Place` and `Chain`): a
  request under a place key refused `caller_gone` at its own wait keeps its first ask's time for
  the grace, and a new request under that key takes it once. The clock is the test's, so the
  grace passes when the test says; the waits are real timers of a few ms.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  setup do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    {:ok, work} = Agent.start_link(fn -> %{} end)

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => fn key -> Agent.get(work, &Map.get(&1, key, :live)) end},
      clock: fn -> Agent.get(clock, & &1) end,
      queue_bound: 4,
      max_wait: 60_000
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
    {:queued, _} = Scheduler.request(s, req("a1", place: "fix-1.run-42", wait: 30))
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
             Scheduler.request(s, req("a2", place: "fix-1.run-42", wait: 30))

    assert_receive {:lease, "a2", {:refused, {:caller_gone, _}}}
    assert {:queued, %{position: 2}} = Scheduler.request(s, req("a3", place: "fix-1.run-42"))
  end

  test "a chain at the default place_keeps keeps a place twice, and the third re-ask is new",
       ctx do
    s = start(ctx)
    ended_wait(ctx, s)

    # a2 takes a1's place and keeps it again when its wait ends; a3 takes it a second time.
    assert {:queued, %{position: 1}} =
             Scheduler.request(s, req("a2", place: "fix-1.run-42", wait: 30))

    assert_receive {:lease, "a2", {:refused, {:caller_gone, _, %{place: "fix-1.run-42"}}}}

    assert {:queued, %{position: 1}} =
             Scheduler.request(s, req("a3", place: "fix-1.run-42", wait: 30))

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

  test "a caller seen dead keeps no place", ctx do
    s = start(ctx)
    {:ok, _} = Scheduler.request(s, req("held"))
    caller = Task.async(fn -> Scheduler.request(s, req("a1", place: "fix-1.run-42")) end)
    {:queued, _} = Task.await(caller)
    later(ctx, 10)
    {:queued, _} = Scheduler.request(s, req("b"))

    {:ok, _} =
      await(fn ->
        case Enum.find(Scheduler.leases(s), &(&1.request_id == "a1")) do
          %{reason: "caller_gone"} = row -> {:ok, row}
          other -> {:no, other}
        end
      end)

    assert {:queued, %{position: 2}} = Scheduler.request(s, req("a2", place: "fix-1.run-42"))
  end

  test "a place key out of shape is refused by name", ctx do
    s = start(ctx)

    for key <- ["", String.duplicate("k", 65), 7] do
      assert {:refused, {:bad, :place}} = Scheduler.request(s, req("x", place: key))
    end
  end
end
