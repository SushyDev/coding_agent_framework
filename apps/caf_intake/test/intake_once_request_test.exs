defmodule CodingAgentFramework.IntakeOnceRequestTest do
  @moduledoc """
  A `PermissionRequest` with no `tool_use_id`, as Claude Code posts it, against an allow once's
  grant (F-994, `model/tla/AllowOnce.tla`'s `Request`). A real `Intake` holds each post; the test
  plays Claude Code. An `Agent` tool's subagent posts under its main agent's session, with an
  `agent_id`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost, only: [scaled: 1, state_of: 1]

  alias CodingAgentFramework.Intake

  @input %{"command" => "rm -rf build/*", "description" => "Clean"}

  setup {CodingAgentFramework.IntakeSetup, :intake}

  setup %{start: start} do
    {:ok, intake: start.(pre_tool_use: fn _ -> :pass end)}
  end

  # The hook's output that Claude Code reads for one post, or "" for an empty body.
  defp out(intake, event, more \\ %{}) do
    case post(intake, call(event, more)).resp_body do
      "" -> ""
      body -> JSON.decode!(body)["hookSpecificOutput"]
    end
  end

  defp call(event, more),
    do: body(event, Map.merge(%{"tool_name" => "Bash", "tool_input" => @input}, more))

  # Claude Code's denial of the call, which a person allows once: the grant's id.
  defp allow_once(intake, more \\ %{}) do
    denied =
      call("PermissionDenied", Map.merge(%{"tool_use_id" => "t1", "reason" => "No."}, more))

    task = Task.async(fn -> post(intake, denied) end)
    hold = held(intake, :denied)
    assert {:ok, :sent} = Intake.answer(intake, hold, {:retry_once, 600_000}, by: "op")
    Task.await(task, scaled(5_000))
    hold
  end

  # The decision for the call's `PreToolUse`, or nil for an empty body.
  defp ask(intake, id, more \\ %{}) do
    case out(intake, "PreToolUse", Map.put(more, "tool_use_id", id)) do
      "" -> nil
      output -> output["permissionDecision"]
    end
  end

  defp allowed?(output), do: match?(%{"decision" => %{"behavior" => "allow"}}, output)

  defp spent?(intake, hold) do
    {:ok, %{spent: spent}} = Intake.grant(intake, hold, :read)
    spent
  end

  # What a request with no grant leaves: a problem row that nobody holds, so no card shows.
  defp unheld(db) do
    for %{hold: nil, event: nil} = row <- rows(db), row.problem =~ "tool_use_id", do: row.id
  end

  test "the asked call's request runs it with no second question, and once",
       %{db: db, intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"
    assert allowed?(out(intake, "PermissionRequest"))
    assert spent?(intake, hold)

    assert [%{hold: "answered", actor: "once", problem: nil}] =
             Enum.filter(rows(intake, db), &(&1.event == "PermissionRequest"))

    # The hook posted twice, or a second menu of the same input: the grant is spent.
    assert out(intake, "PermissionRequest") == ""
    assert [_] = unheld(db)
  end

  test "of two identical calls up at once, one runs", %{db: db, intake: intake} do
    allow_once(intake)
    assert ask(intake, "t2") == "ask"
    assert ask(intake, "t3") == nil
    assert allowed?(out(intake, "PermissionRequest"))
    assert out(intake, "PermissionRequest") == ""
    assert [_] = unheld(db)
  end

  test "a request before any call was asked spends nothing", %{db: db, intake: intake} do
    hold = allow_once(intake)
    assert out(intake, "PermissionRequest") == ""
    refute spent?(intake, hold)
    assert [_] = unheld(db)
  end

  test "a request of another input, tool or session spends nothing", %{intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"

    for more <- [
          %{"tool_input" => Map.put(@input, "command", "rm -rf /")},
          %{"tool_input" => Map.put(@input, "timeout", 5)},
          %{"tool_input" => Map.delete(@input, "description")},
          %{"tool_name" => "Monitor"},
          %{"session_id" => "s2"}
        ] do
      assert out(intake, "PermissionRequest", more) == ""
      refute spent?(intake, hold)
    end

    assert allowed?(out(intake, "PermissionRequest"))
  end

  test "a subagent's request takes no grant of its main agent, nor the other way round",
       %{intake: intake} do
    sub = %{"agent_id" => "a1"}

    for {owner, other} <- [{%{}, sub}, {sub, %{}}] do
      hold = allow_once(intake, Map.put(owner, "tool_use_id", "d#{map_size(owner)}"))
      assert ask(intake, "c#{map_size(owner)}", owner) == "ask"
      assert out(intake, "PermissionRequest", other) == ""
      refute spent?(intake, hold)
      assert allowed?(out(intake, "PermissionRequest", owner))
      assert spent?(intake, hold)
    end
  end

  test "a request past the grant's deadline spends nothing", %{intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"
    # The window passed, and neither the timer nor `Refusals` ended the grant yet.
    :sys.replace_state(intake, &put_in(&1.grants[hold].deadline, 0), scaled(5_000))
    assert out(intake, "PermissionRequest") == ""
    refute spent?(intake, hold)
  end

  test "a request that names another call takes no grant, and is held for a person",
       %{intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"
    other = call("PermissionRequest", %{"tool_use_id" => "t3"})
    task = Task.async(fn -> post(intake, other) end)
    id = held(intake, :permission)
    refute spent?(intake, hold)
    assert {:ok, :sent} = Intake.answer(intake, id, {:deny, "No."})
    Task.await(task, scaled(5_000))
    assert allowed?(out(intake, "PermissionRequest", %{"tool_use_id" => "t2"}))
  end

  test "an id that is there but not text is no missing id", %{db: db, intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"

    for id <- [nil, "", 7],
        do: assert(out(intake, "PermissionRequest", %{"tool_use_id" => id}) == "")

    refute spent?(intake, hold)
    assert [_, _, _] = unheld(db)
  end

  # The row of the one hold of `kind`. The cues of the posts before it may come first.
  defp held(intake, kind) do
    receive do
      %{topic: "intake:h:work", ids: [id]} ->
        if match?(%{kind: ^kind}, state_of(intake).holds[id]),
          do: id,
          else: held(intake, kind)
    after
      scaled(5_000) -> flunk("no hold of kind #{kind}")
    end
  end
end
