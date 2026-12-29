defmodule CodingAgentFramework.IntakeEndedCallsTest do
  @moduledoc """
  F-1011's new-4: which posts say that a call which never ran has ended, over `Intake`'s table
  (`Intake.Table.not_ended/5`; `model/tla/Menu.tla`'s TurnEnds, SubEnds and LateEnds).
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Intake.{Event, Table}
  alias CodingAgentFramework.TestHost

  setup do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "ended.db"))
    {:ok, db: db}
  end

  test "a call is told with its agent, its tool and its hash, until it ran", %{db: db} do
    ls = %{"tool_name" => "Bash", "tool_input" => %{"command" => "ls"}}
    main = put(db, 1, "PreToolUse", "p1", Map.put(ls, "tool_use_id", "t1"))
    call = %{"tool_use_id" => "t2", "tool_name" => "Read", "agent_id" => "a1"}
    sub = put(db, 2, "PreToolUse", "p1", call)

    assert [
             %{
               id: ^main,
               tool_use_id: "t1",
               agent: "main",
               tool_name: "Bash",
               menu_hash: "" <> _
             },
             %{id: ^sub, tool_use_id: "t2", agent: "a1", tool_name: "Read"}
           ] = not_ended(db)

    ran = put(db, 3, "PostToolUse", "p1", %{"tool_use_id" => "t1"})
    assert ["t2"] = open(db)
    # As of a row before it, it had not run yet; another session has none.
    assert [%{tool_use_id: "t1"}, _] = Table.not_ended(db, "h", "work", "s1", ran - 1)
    assert [] = Table.not_ended(db, "h", "work", "s2", ran)
  end

  test "a main agent's call ends with a Stop or its session, a subagent's does not", %{db: db} do
    for {event, n} <- [{"Stop", 10}, {"SessionEnd", 20}] do
      call(db, n, "p1", "main#{n}")
      call(db, n + 1, "p1", "sub#{n}", "a#{n}")
      put(db, n + 2, event, "p1", %{"n" => n})
      refute "main#{n}" in open(db)
      assert "sub#{n}" in open(db)
    end
  end

  test "a subagent's call ends with that subagent alone", %{db: db} do
    call(db, 1, "p1", "main")
    call(db, 2, "p1", "one", "a1")
    call(db, 3, "p1", "two", "a2")
    put(db, 4, "SubagentStop", "p1", %{"agent_id" => "a1"})
    assert ["main", "two"] = open(db)
  end

  # `Intake` may hold a Stop, and block it: the turn then goes on.
  test "a Stop held or blocked ends nothing, one that passed does", %{db: db} do
    call(db, 1, "p1", "t1")
    stop = put(db, 2, "Stop", "p1", %{}, true)
    assert ["t1"] = open(db)
    assert Table.move(db, stop, "held", "deciding", ~s({"decision":"block","reason":"go"}), 3)
    assert ["t1"] = open(db)
    assert Table.move(db, stop, "deciding", "answered", nil, 4)
    assert ["t1"] = open(db)

    passed = put(db, 5, "Stop", "p1", %{"n" => 2}, true)
    assert Table.move(db, passed, "held", "passed", nil, 6)
    assert [] = open(db)
  end

  test "another turn's first call or prompt ends a call, one queued into its turn does not",
       %{db: db} do
    call(db, 1, "p1", "t1")
    # A prompt queued into the running turn posts at once, with that turn's id.
    put(db, 2, "UserPromptSubmit", "p1", %{})
    call(db, 3, "p1", "t2")
    assert ["t1", "t2"] = open(db)
    # A subagent's posts keep the id of the turn that started it: they end nothing.
    call(db, 4, "p0", "sub", "a1")
    assert ["t1", "t2", "sub"] = open(db)

    call(db, 5, "p2", "t3")
    assert ["sub", "t3"] = open(db)
    put(db, 6, "UserPromptSubmit", "p3", %{})
    assert ["sub"] = open(db)
  end

  test "a post without its turn's id ends no call by another id, nor is it ended", %{db: db} do
    call(db, 1, nil, "t1")
    call(db, 2, "p1", "t2")
    call(db, 3, nil, "t3")
    put(db, 4, "Stop", "p1", %{})
    assert ["t1", "t3"] = open(db)
    assert [%{agent: nil}, %{agent: nil}] = not_ended(db)
  end

  # The other id is not new when any post of it was stored, or came, before the call.
  test "a late post of an older turn ends nothing", %{db: db} do
    put(db, 1, "UserPromptSubmit", "p1", %{})
    call(db, 3, "p2", "new")
    call(db, 5, "p1", "old")
    assert ["new", "old"] = open(db)
  end

  # `at` is when the post came; the rows are stored in the order below.
  test "a post stored after a call that came after it ends nothing", %{db: db} do
    call(db, 10, "p2", "new")
    put(db, 8, "Stop", "p1", %{"n" => 1})
    put(db, 8, "SessionEnd", "p1", %{"n" => 1})
    call(db, 9, "p1", "old")
    call(db, 8, "p1", "sub", "a1")
    put(db, 7, "SubagentStop", "p1", %{"agent_id" => "a1"})
    # Neither is one that came in the same millisecond.
    put(db, 10, "Stop", "p1", %{"n" => 2})
    assert ["new", "sub"] = open(db)

    put(db, 11, "Stop", "p2", %{})
    assert ["sub"] = open(db)
  end

  # A clock set back gives a later post an earlier time: the two orders disagree.
  test "a post with a later time stored before the call ends nothing", %{db: db} do
    put(db, 20, "Stop", "p1", %{})
    call(db, 10, "p2", "t1")
    assert ["t1"] = open(db)
  end

  # A held end's `written_at` moves as its hold ends; its arrival stays.
  test "a Stop that passes after a later call came does not end that call", %{db: db} do
    call(db, 10, "p2", "new")
    stop = put(db, 8, "Stop", "p1", %{}, true)
    assert Table.move(db, stop, "held", "passed", nil, 30)
    assert ["new"] = open(db)
  end

  test "a call the callback denied draws no menu, one it asked for may", %{db: db} do
    for {id, word, n} <- [{"no", "deny", 1}, {"may", "ask", 2}] do
      row = call(db, n, "p1", id)
      decision = JSON.encode!(%{"hookSpecificOutput" => %{"permissionDecision" => word}})
      assert Table.move(db, row, "held", "deciding", decision, 3)
      assert id in open(db)
      assert Table.move(db, row, "deciding", "answered", nil, 4)
    end

    assert ["may"] = open(db)
  end

  # `Menu.tla`'s MarkRefused, and its EndAfter: a read that began before the mark counts the call.
  test "a call a press refused has ended for a read that began at a later row", %{db: db} do
    call(db, 1, "p1", "t1")
    other = call(db, 2, "p1", "t2")
    refute Table.refused(db, "h", "work", "s1", "none")
    refute Table.refused(db, "h", "work", "s2", "t1")
    assert Table.refused(db, "h", "work", "s1", "t1")
    assert ["t1", "t2"] = open(db)

    # An equal call comes: its menu's read begins at its row or later.
    last = call(db, 3, "p1", "t3")
    assert ["t2", "t3"] = open(db)
    assert [_, _] = Table.not_ended(db, "h", "work", "s1", other)
    assert %{posted: [{^last, _}], asked: [_, _]} = calls(db, {other, other}, last)
    fourth = call(db, 4, "p1", "t4")

    assert %{posted: [{^fourth, _}], asked: [{^other, _}, {^last, _}]} =
             calls(db, {last, last}, fourth)

    # Marked again, the first mark stays.
    assert Table.refused(db, "h", "work", "s1", "t1")
    assert ["t2", "t3", "t4"] = open(db)
  end

  defp calls(db, place, upto), do: Table.calls(db, "h", "work", "s1", place, upto)

  defp call(db, at, prompt, id, agent \\ nil) do
    extra = if agent, do: %{"agent_id" => agent}, else: %{}
    put(db, at, "PreToolUse", prompt, Map.put(extra, "tool_use_id", id))
  end

  defp put(db, at, event, prompt, extra, hold \\ nil) do
    turn = if prompt, do: %{"prompt_id" => prompt}, else: %{}

    row =
      %{"hook_event_name" => event, "session_id" => "s1"}
      |> Map.merge(turn)
      |> Map.merge(extra)
      |> JSON.encode!()
      |> Event.parse()

    # Two prompts of one turn have one key.
    {_new, id} =
      case Table.insert(db, "h", "work", %{row | hold: hold || row.hold}, at) do
        {:new, id} -> {:new, id}
        {:seen, id, _hold, _decision} -> {:seen, id}
      end

    id
  end

  defp not_ended(db), do: Table.not_ended(db, "h", "work", "s1", Table.last_id(db))
  defp open(db), do: for(call <- not_ended(db), do: call.tool_use_id)
end
