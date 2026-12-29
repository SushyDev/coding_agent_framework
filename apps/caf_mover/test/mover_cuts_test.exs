defmodule CodingAgentFramework.MoverCutsTest do
  @moduledoc """
  What a move does with the commands that only wait, in which order, and what it takes back
  (F-888, `ScriptCut.tla`, `HeldWait.tla`). The parts are functions that tell the test each call.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Mover.Cuts

  doctest Cuts

  @on %{"run" => "run-7"}
  @other %{"run" => "run-8"}
  @ended {:ok, %{stopped: true, runs: [], spared: []}}

  # Each part answers from `more`, and the wait of `run-7` has the id 7.
  defp parts(more \\ []) do
    me = self()
    says = Keyword.get(more, :says, %{"b1" => {:waits, @on}, "b2" => {:waits, @other}})
    cut = Keyword.get(more, :cut, fn _task, look -> if look.() == :waits, do: @ended end)

    %{
      waiting: fn "main", tasks, ms ->
        send(me, {:waiting, Enum.sort(tasks), ms})
        if is_map(says), do: {:ok, Map.take(says, tasks)}, else: says
      end,
      hold: fn "main", %{on: %{"run" => "run-" <> id}, holder: "mover"} = ask ->
        send(me, {:hold, String.to_integer(id), ask.note})
        held = {:ok, {:held, %{id: String.to_integer(id), on: ask.on, until: 1}}}
        Keyword.get(more, :hold, %{})[id] || held
      end,
      open: fn "main" -> Keyword.get(more, :open, {:ok, [%{id: 7}, %{id: 8}]}) end,
      drop: fn id, "mover" ->
        send(me, {:drop, id})
        Keyword.get(more, :drop, {:ok, {:canceled, id}})
      end,
      cut: fn "main", task, "mover:test", look ->
        send(me, {:cut, task})
        cut.(task, fn -> look.(%{processes: [], clients: []}) end)
      end
    }
  end

  defp run(parts, tasks \\ ["b1", "b2"], told \\ {:ok, {:queued, 1}}) do
    me = self()

    tell = fn text ->
      send(me, {:tell, text})
      told
    end

    Cuts.run(parts, "main", tasks, "mover:test", tell)
  end

  defp calls do
    receive do
      call -> [call | calls()]
    after
      0 -> []
    end
  end

  defp names(calls), do: Enum.map(calls, &elem(&1, 0))

  test "commands that all wait are held, told of, and only then cut" do
    assert run(parts()) == {:cut, %{"b1" => @ended, "b2" => @ended}}
    calls = calls()

    assert [{:waiting, ["b1", "b2"], ms}, {:hold, 7, note}, {:hold, 8, _}, {:tell, text} | cuts] =
             calls

    assert ms > 0 and note =~ "b1"
    assert Enum.sort(names(cuts)) == [:cut, :cut, :waiting, :waiting]
    assert text =~ "b1 (waits for run run-7); b2 (waits for run run-8)"
    assert text =~ "failed 137" and text =~ "Do not start it again" and text =~ "you are woken"
  end

  test "with one that works or is not known, nothing is held, told or cut" do
    for says <- [{:works, :undeclared}, {:unknown, {:cut, :timeout}}] do
      all = %{"b1" => {:waits, @on}, "b2" => says}
      assert run(parts(says: all)) == {:none, all}
      assert names(calls()) == [:waiting]
    end

    # One left out of the answer, and no answer at all.
    assert {:none, %{"b2" => {:unknown, :not_answered}}} =
             run(parts(says: %{"b1" => {:waits, @on}}))

    assert run(parts(says: {:refused, :no_backgrounds}), ["b1"]) ==
             {:none, %{"b1" => {:unknown, :no_backgrounds}}}
  end

  test "with a wait that is not held, or a word that is not stored, the waits are taken back" do
    ended = {:ok, {:ended, %{on: @other, text: "Exit 0."}}}

    for {answer, word} <- [
          {ended, "unknown: hold ok"},
          {{:refused, {:too_many, 20}}, "unknown: hold too_many"}
        ] do
      assert {:none, says} = run(parts(hold: %{"8" => answer}))
      assert says["b1"] == {:waits, @on}
      assert Cuts.word(says["b2"]) == word
      assert [_, {:hold, 7, _}, {:hold, 8, _}, {:drop, 7}] = calls()
    end

    assert {:none, %{"b1" => {:unknown, {:tell, _}}}} = run(parts(), ["b1"], {:unknown, :timeout})
    assert [_, _, {:tell, _}, {:drop, 7}] = calls()
  end

  test "a refused cut takes its wait back, and one with no known end does not" do
    cut = fn
      "b1", _look -> {:refused, {:works, {:not_stopped, []}}}
      "b2", _look -> {:unknown, {:still, :timeout}}
      "b3", _look -> {:refused, {:stop, "cut"}}
    end

    says = %{
      "b1" => {:waits, @on},
      "b2" => {:waits, @other},
      "b3" => {:waits, %{"run" => "run-9"}}
    }

    assert {:cut, answers} = run(parts(says: says, cut: cut), ["b1", "b2", "b3"])

    assert Map.new(answers, fn {task, a} -> {task, Cuts.word(a)} end) ==
             %{"b1" => "works: not_stopped", "b2" => "unknown: still", "b3" => "stopping: cut"}

    assert [7] = for({:drop, id} <- calls(), do: id)
  end

  test "a wait that an ended command needs too stays held" do
    cut = fn
      "b1", _look -> {:refused, {:works, :declared}}
      "b2", _look -> @ended
    end

    assert {:cut, _} =
             run(parts(says: %{"b1" => {:waits, @on}, "b2" => {:waits, @on}}, cut: cut))

    assert [] = for({:drop, id} <- calls(), do: id)
  end

  test "a wait that the agent asked for too is left, and one not taken back is logged" do
    cut = fn _task, _look -> {:refused, {:works, :declared}} end
    quiet = parts(cut: cut, drop: {:refused, :not_yours})
    refute capture_log(fn -> run(quiet, ["b1"]) end) =~ "stays held"

    assert capture_log(fn -> run(parts(cut: cut, drop: {:unknown, :timeout}), ["b1"]) end) =~
             "wait 7 stays held"
  end

  # Spec action Look, while the command stands still.
  test "the look asks again, and needs the same thing and the open wait" do
    me = self()

    looked = fn now, open ->
      {:ok, asked} = Agent.start_link(fn -> 0 end)

      waiting = fn "main", ["b1"], _ms ->
        case Agent.get_and_update(asked, &{&1, &1 + 1}) do
          0 -> {:ok, %{"b1" => {:waits, @on}}}
          _ -> now
        end
      end

      cut = fn _task, look ->
        send(me, {:look, look.()})
        @ended
      end

      run(%{parts(cut: cut, open: open) | waiting: waiting}, ["b1"])
      assert_received {:look, says}
      says
    end

    same = {:ok, %{"b1" => {:waits, @on}}}
    open = {:ok, [%{id: 7}]}
    assert looked.(same, open) == :waits
    assert looked.({:ok, %{"b1" => {:waits, @other}}}, open) == {:works, :other}
    assert looked.({:ok, %{"b1" => {:works, {:run, "ended"}}}}, open) == {:works, {:run, "ended"}}
    assert looked.({:unknown, :timeout}, open) == {:unknown, :timeout}
    assert looked.(same, {:ok, [%{id: 8}]}) == {:works, :wait_ended}
    assert looked.(same, {:unknown, :timeout}) == {:unknown, :timeout}
  end
end
