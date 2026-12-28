defmodule CodingAgentFramework.StreamInterruptTest do
  @moduledoc """
  F-891 (`HostInterrupt.tla`): what a fold says before an interrupt's line is written, and what the log
  says after it. The events have the shapes that Claude Code 2.1.322 and 2.1.354 wrote.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Stream.{Fold, Interrupt}

  doctest Interrupt

  @init %{"type" => "system", "subtype" => "init", "session_id" => "s1"}
  @answer %{
    "type" => "control_response",
    "response" => %{"subtype" => "success", "request_id" => "i1"}
  }

  describe "the look" do
    test "takes the turn of the message, and the agent's own while its chain is open" do
      assert {:ok, _} = ask(runs("u1"))
      waits = runs("u1") |> events([started("t1"), result(["u1"])])
      assert ask(waits) == {:refused, :turn_ended}
      # The command ended, and the turn that this begins is coming.
      woken = events(waits, [ended("t1", "completed")])
      assert ask(woken) == {:refused, :turn_ended}
      assert {:ok, _} = ask(events(woken, [@init]))
    end

    test "refuses another turn, one that ended, and a message with no turn yet" do
      over = events(runs("u1"), [result(["u1"])])
      assert ask(over) == {:refused, :turn_ended}
      assert ask(events(over, [@init])) == {:refused, :other_turn}
      assert ask(runs(over, "u2")) == {:refused, :other_turn}
      assert ask(runs("u2")) == {:refused, :no_message}
      assert ask(Fold.mark(Fold.new(), message("u1"), "", 0)) == {:refused, :message_waiting}
      waits = Fold.mark(runs("u1"), message("u2"), "", 0)
      assert ask(waits) == {:refused, :message_waiting}
      assert ask(%{over | gone: true}) == {:refused, :gone}
    end

    test "a process that ended in the turn, and runs again, has no turn of that message" do
      again = runs("u1") |> Fold.exit_seen(fn _ -> true end) |> Fold.again()
      assert ask(again) == {:refused, :turn_ended}
      assert ask(runs(again, "u2")) == {:refused, :other_turn}
    end

    test "NoCommands: refuses while what another turn left is open, or its end begins a turn" do
      left = runs("u0") |> events([started("t0"), result(["u0"])]) |> runs("u1")
      assert ask(left) == {:refused, {:commands_open, %{names: ["Work t0"], count: 1}}}
      # Its end came in this turn. The turn that it begins may be the next.
      woken = events(left, [ended("t0", "completed")])
      assert ask(woken) == {:refused, {:commands_open, %{names: [], count: 0}}}
      # What the turn itself has open is its own.
      assert {:ok, _} = ask(events(runs("u1"), [started("t1")]))
      # A turn of the agent's own, of no message, left it.
      own = events(Fold.new(), [@init, started("t9"), result([])])
      assert {:refused, {:commands_open, %{count: 1}}} = ask(runs(own, "u1"))
    end

    test "a second one waits for the outcome of the first" do
      {:ok, fold} = ask(runs("u1"))
      assert Interrupt.ask(fold, "i2", "u1") == {:refused, :interrupt_open}
      assert {:ok, _} = Interrupt.ask(Interrupt.back(fold, "i1"), "i2", "u1")
    end
  end

  describe "the outcome" do
    test "AnswerIsDone: is open at the answer, and known at the turn's result" do
      fold = asked(runs("u1"))
      assert Interrupt.outcome(events(fold, [@answer]), "i1") == :open

      for text <- ["", " for tool use"] do
        stopped = events(fold, [@answer, interrupted(text), result(["u1"])])
        assert Interrupt.outcome(stopped, "i1") == done(:turn)
      end
    end

    test "ReasonAlone: a turn that a hook stopped was not interrupted" do
      by_hook = Map.put(result(["u1"]), "terminal_reason", "stop_hook_prevented")
      # The line of a subagent, and what a person wrote, say nothing of the turn.
      subagent = Map.put(interrupted(""), "parent_tool_use_id", "toolu_1")
      written = Map.merge(interrupted(""), %{"isReplay" => true, "uuid" => "u7"})
      fold = events(asked(runs("u1")), [@answer, subagent, written, by_hook])
      assert Interrupt.outcome(fold, "i1") == {:refused, :turn_ended}
    end

    test "a user line of another shape is no such line, with an interrupt answered and with none" do
      said = "[Request interrupted by user]"
      blocks = [[], [said], [nil, 1, [said]], [%{"text" => 1}, %{"text" => [said]}, %{}]]
      contents = for c <- [nil, 1, %{"text" => said}] ++ blocks, do: %{"content" => c}
      answered = events(asked(runs("u1")), [@answer])

      for message <- [nil, said, 1, [said], %{}] ++ contents, fold <- [runs("u1"), answered] do
        event = %{"type" => "user", "parent_tool_use_id" => nil, "message" => message}
        assert events(fold, [event]).interrupt == fold.interrupt
      end

      assert events(answered, [%{"type" => "user"}]).interrupt == answered.interrupt
      # One such block among others still tells.
      event = put_in(interrupted(""), ["message", "content"], ["x", nil, %{"text" => said}])
      assert events(answered, [event]).interrupt.line
    end

    test "HitRefused: a turn of the agent's own after the named one is told as that" do
      fold = events(asked(runs("u1")), [result(["u1"]), @init, @answer, interrupted("")])
      assert Interrupt.outcome(events(fold, [result([])]), "i1") == done(:own_turn)
      # One that a command of the named turn began is the named turn.
      fold = events(asked(runs("u1")), [started("t1"), result(["u1"]), ended("t1", "completed")])
      fold = events(fold, [@init, @answer, interrupted(""), result([])])
      assert Interrupt.outcome(fold, "i1") == done(:turn)
    end

    test "a message that was marked before the answer has no turn open there" do
      fold = asked(runs("u1")) |> events([result(["u1"])]) |> Fold.mark(message("u2"), "", 0)
      assert Interrupt.outcome(events(fold, [@answer]), "i1") == {:refused, :turn_ended}
    end

    test "SubsRefused, AnyNote: names the subagents that it ended, and no other" do
      fold = events(runs("u1"), [started("t1"), started("t2"), started("t3")])
      # Before the line, by itself in between, and by the line.
      fold = events(fold, [ended("t3", "stopped")]) |> asked()
      both = [ended("t2", "completed"), ended("t1", "stopped"), @answer]

      assert events(fold, both ++ [result(["u1"])]) |> Interrupt.outcome("i1") ==
               subagents(["t1"])

      stopped = events(fold, both ++ [interrupted(""), result(["u1"])])
      assert {:done, %{interrupted: :turn, names: ["Work t1"]}} = Interrupt.outcome(stopped, "i1")
    end

    test "keeps at most 20 names, and counts them all" do
      ids = for n <- 1..25, do: "t#{n}"
      fold = events(runs("u1"), Enum.map(ids, &started/1)) |> asked()
      fold = events(fold, Enum.map(ids, &ended(&1, "stopped")) ++ [result(["u1"]), @answer])
      assert {:done, %{names: names, count: 25}} = Interrupt.outcome(fold, "i1")
      assert length(names) == 20
    end

    test "is unknown when the process ended first, and stays what it was after that" do
      fold = asked(runs("u1"))
      gone = &Fold.exit_seen(&1, fn _ -> true end)
      assert Interrupt.outcome(gone.(fold), "i1") == {:unknown, :exited}
      assert Interrupt.outcome(gone.(events(fold, [@answer])), "i1") == {:unknown, :exited}
      over = events(fold, [@answer, interrupted(""), result(["u1"])])
      assert Interrupt.outcome(Fold.again(gone.(over)), "i1") == done(:turn)
    end
  end

  # No turn follows the end of a subagent that was stopped, so `Stream`'s bound ends the wait.
  test "after the word subagents the message's chain closes, and the next goes in, at the bound" do
    fold = events(runs("u1"), [started("t1")]) |> asked() |> events([result(["u1"])])
    assert %{closed: false} = fold.messages["u1"].chain

    fold = fold |> events([ended("t1", "stopped"), @answer]) |> Fold.stamp(1_000)
    assert Interrupt.outcome(fold, "i1") == subagents(["t1"])
    assert Fold.check(fold, message("u2")) == {:refused, :turn_running}
    assert Fold.unwake(fold, 30_999, 30_000) == fold

    fold = Fold.unwake(fold, 31_000, 30_000)
    assert %{closed: true} = fold.messages["u1"].chain
    assert Fold.check(fold, message("u2")) == :ok
  end

  defp ask(fold), do: Interrupt.ask(fold, "i1", "u1")

  defp asked(fold) do
    {:ok, fold} = ask(fold)
    fold
  end

  defp done(what), do: {:done, %{interrupted: what, names: [], count: 0}}

  defp subagents(ids) do
    names = Enum.map(ids, &"Work #{&1}")
    {:done, %{interrupted: :subagents, names: names, count: length(ids)}}
  end

  defp message(uuid), do: {:message, uuid, "hi"}

  # The turn of `uuid` runs.
  defp runs(fold \\ Fold.new(), uuid) do
    replay = %{"type" => "user", "isReplay" => true, "uuid" => uuid}
    fold |> Fold.mark(message(uuid), "", 0) |> events([@init, replay])
  end

  defp events(fold, events), do: Enum.reduce(events, fold, &Fold.event(&2, &1))

  defp started(id) do
    %{"type" => "system", "subtype" => "task_started", "task_id" => id}
    |> Map.put("description", "Work #{id}")
  end

  defp ended(id, status),
    do: %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => id,
      "status" => status
    }

  defp interrupted(more) do
    text = %{"type" => "text", "text" => "[Request interrupted by user#{more}]"}
    message = %{"role" => "user", "content" => [text]}
    %{"type" => "user", "parent_tool_use_id" => nil, "message" => message}
  end

  defp result(uuids),
    do: %{"type" => "result", "result" => "ok", "uuid" => "r1", "user_message_uuids" => uuids}
end
