defmodule CodingAgentFramework.Sessions.CallsTest do
  @moduledoc """
  F-1011: which posted calls say that a menu is another one, over `Intake`'s own table.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Intake.{Event, OwedCalls, Table}
  alias CodingAgentFramework.Sessions.{Calls, Fit}

  @session {"laptop", "work", "s1"}

  setup do
    path = Path.join(test_dir(), "calls.db")
    {:ok, db} = Table.open(path)
    {:ok, path: path, db: db}
  end

  test "an equal call posted since the read says so, a subagent's other call does not", ctx do
    first = post(ctx, "a", "ls")
    place = {first, first}
    assert {:ok, false} = Calls.another(ctx.path, @session, place)

    other = post(ctx, "b", "pwd")
    assert {:ok, false} = Calls.another(ctx.path, @session, place)

    post(ctx, "c", "ls")
    assert {:ok, true} = Calls.another(ctx.path, @session, place)
    # Up to a row before it, it is not there yet; another session's posts say nothing.
    assert {:ok, false} = Calls.another(ctx.path, @session, place, other)
    assert {:ok, false} = Calls.another(ctx.path, {"laptop", "work", "s2"}, place)
  end

  # F-1014: a menu taller than its pane, over the rows that Claude Code's own posts make.
  test "a cut menu's request is found by the end that shows, for its own session", ctx do
    long = String.duplicate("a", 90)
    post(ctx, "a", "echo " <> long)
    post(ctx, "b", "ls b")

    body = %{
      "hook_event_name" => "PermissionRequest",
      "session_id" => "s1",
      "tool_name" => "Bash",
      "tool_input" => %{"command" => "echo " <> long}
    }

    {:new, id} = Table.insert(ctx.db, "laptop", "work", Event.parse(JSON.encode!(body)), 9)
    menu = %{rows: [" │ " <> long], question: "Do you want to proceed?"}
    assert {:ok, fit} = Calls.fit(ctx.path, @session, menu)
    assert {:ok, %{id: ^id, input: %{"command" => "echo " <> ^long}}} = Fit.one(fit)

    assert {:ok, none} = Calls.fit(ctx.path, {"laptop", "work", "s2"}, menu)
    assert none == Map.put(Fit.of(menu, [], []), :over, [])
  end

  # F-1014: what a No refused is kept only while a later read needs it.
  test "a refused call is needed until its row says it ended, or it is gone", ctx do
    menu = %{rows: [" │ ls"], question: "Do you want to proceed?"}
    one = post(ctx, "a", "ls")
    post(ctx, "b", "pwd")

    needed = fn ids ->
      with {:ok, fit} <- Calls.fit(ctx.path, @session, menu, ids), do: fit.over
    end

    assert needed.([one, 900]) == [one]
    ran(ctx, "a", "PostToolUseFailure")
    assert needed.([one, 900]) == []
  end

  # `Menu.tla`'s MarkLast: a mark on another call than the menu's lets a press go to a menu nobody
  # read.
  test "a refused call is told only when the menu could be of it alone", ctx do
    refused = &Calls.refused(ctx.path, @session, &1, &2)
    assert refused.({0, 0}, nil) == :none

    one = post(ctx, "a", "ls")
    # One that is posted after the read was not on the pane that was read.
    two = post(ctx, "b", "ls")
    assert refused.({one, one}, nil) == {:ok, "a"}
    assert refused.({one, two}, nil) == :none
    # A cut menu's card names its call.
    assert refused.({one, two}, two) == {:ok, "b"}
    assert refused.({one, two}, 900) == :none

    # One that ended while the pane was read may have been on it.
    ended = ran(ctx, "a", "PostToolUse")
    assert refused.({two, ended}, nil) == :none
    assert refused.({ended, ended}, nil) == {:ok, "b"}
    assert {:unread, _} = Calls.refused(ctx.path <> ".none", @session, {one, one}, nil)
  end

  # F-1031: the file that says which calls have no row.
  test "a call whose row is owed or lost is told for its own session alone", ctx do
    file = OwedCalls.path(ctx.path, "laptop")
    row = %{event: "PreToolUse", session_id: "s1", key: "PreToolUse:s1:x", prompt_id: "p1"}
    owed = OwedCalls.entry("work", row, 5, Table.last_id(ctx.db))
    lost = %{owed | "state" => "lost"}
    assert :ok = Calls.stored(ctx.path, @session)

    :ok = OwedCalls.write(file, [lost, owed])
    assert {:unread, :store_busy} = Calls.stored(ctx.path, @session)

    for other <- [{"laptop", "work", "s2"}, {"laptop", "home", "s1"}, {"pc", "work", "s1"}],
        do: assert(:ok = Calls.stored(ctx.path, other))

    :ok = OwedCalls.write(file, [lost])
    assert {:unread, :call_not_stored} = Calls.stored(ctx.path, @session)
    stop = %{"hook_event_name" => "Stop", "session_id" => "s1", "prompt_id" => "p1"}
    {:new, _id} = Table.insert(ctx.db, "laptop", "work", Event.parse(JSON.encode!(stop)), 9)
    assert :ok = Calls.stored(ctx.path, @session)

    File.write!(file, "[{")
    assert {:unread, {:owed_calls, _reason}} = Calls.stored(ctx.path, @session)
  end

  # The post came after the look read the last id and before it read the pane.
  test "the card's own call may be posted during its read", ctx do
    before = post(ctx, "a", "pwd")
    own = post(ctx, "b", "ls")
    assert {:ok, false} = Calls.another(ctx.path, @session, {before, own})
    post(ctx, "c", "ls")
    assert {:ok, true} = Calls.another(ctx.path, @session, {before, own})
  end

  # The pane may have been read while the call's menu still stood.
  test "a call that ran during the card's read is still one the menu may be of", ctx do
    before = post(ctx, "a", "ls")
    read = ran(ctx, "a", "PostToolUse")
    post(ctx, "b", "pwd")
    assert {:ok, false} = Calls.another(ctx.path, @session, {before, read})
    post(ctx, "c", "ls")
    assert {:ok, true} = Calls.another(ctx.path, @session, {before, read})
  end

  test "a call that had run before the read is not the menu's, one that ran since may be", ctx do
    post(ctx, "a", "pwd")
    ran(ctx, "a", "PostToolUse")
    post(ctx, "b", "date")
    ran(ctx, "b", "PostToolUseFailure")
    own = post(ctx, "c", "ls")
    place = {own, own}

    post(ctx, "d", "pwd")
    post(ctx, "e", "date")
    assert {:ok, false} = Calls.another(ctx.path, @session, place)

    # The card's call was allowed at the viewer and ran; the next equal one asks.
    ran(ctx, "c", "PostToolUse")
    post(ctx, "f", "ls")
    assert {:ok, true} = Calls.another(ctx.path, @session, place)
  end

  # A denied call posts no PostToolUse, so an equal call that ran before it does not hide it.
  test "an equal call after a denied one says so", ctx do
    post(ctx, "a", "ls")
    ran(ctx, "a", "PostToolUse")
    denied = post(ctx, "b", "ls")
    post(ctx, "c", "pwd")
    assert {:ok, false} = Calls.another(ctx.path, @session, {denied, denied})
    post(ctx, "d", "ls")
    assert {:ok, true} = Calls.another(ctx.path, @session, {denied, denied})
  end

  # F-1011's new-4: without this an equal call refused once counts against each later card.
  test "an equal call whose turn ended is not the menu's, one of a running turn may be", ctx do
    turn = fn id, prompt -> post(ctx, id, "ls", %{"prompt_id" => prompt}) end
    turn.("a", "p1")
    turn.("b", "p2")
    own = post(ctx, "c", "pwd", %{"prompt_id" => "p2"})

    # The card is of `pwd`. The first `ls` ended with its turn, the second may stand.
    post(ctx, "d", "pwd", %{"prompt_id" => "p2", "agent_id" => "a1"})
    assert {:ok, true} = Calls.another(ctx.path, @session, {own, own})

    stop = row(ctx, "x", "Stop", %{"prompt_id" => "p2"})
    card = turn.("e", "p3")
    assert {:ok, false} = Calls.another(ctx.path, @session, {stop, card}, card)
    turn.("f", "p3")
    assert {:ok, true} = Calls.another(ctx.path, @session, {stop, card})
  end

  # A command longer than any recording shows drawn is left out of the hash (`Intake.MenuHash`), so two
  # such commands are equal when their descriptions are, and neither equals a short command.
  test "two commands too long for the hash are equal, a short one is not", ctx do
    first = post(ctx, "a", String.duplicate("é", 100_000))
    post(ctx, "b", "ls")
    assert {:ok, false} = Calls.another(ctx.path, @session, {first, first})
    post(ctx, "c", String.duplicate("x", 100_000))
    assert {:ok, true} = Calls.another(ctx.path, @session, {first, first})
  end

  # A menu draws nothing of either command, so a person sees the same menu.
  test "an empty command is equal to one that is not drawn", ctx do
    first = post(ctx, "a", "")
    post(ctx, "b", "ls")
    assert {:ok, false} = Calls.another(ctx.path, @session, {first, first})
    post(ctx, "c", String.duplicate("x", 5_002))
    assert {:ok, true} = Calls.another(ctx.path, @session, {first, first})
  end

  test "what is not known counts: a call with no input yet, and no call before it", ctx do
    first = post(ctx, "a", "ls")
    post(ctx, "b", nil)
    assert {:ok, true} = Calls.another(ctx.path, @session, {first, first})
    assert {:ok, true} = Calls.another(ctx.path, @session, {0, 0})
  end

  test "with no card, no table or no file nothing is said, or it is unread", ctx do
    assert {:ok, false} = Calls.another(ctx.path, @session, nil)
    {:ok, _} = CodingAgentFramework.Sessions.Table.open(ctx.path <> ".sessions")
    assert {:ok, 0} = Calls.last(ctx.path <> ".sessions")
    assert {:ok, false} = Calls.another(ctx.path <> ".sessions", @session, {0, 0})
    assert {:unread, {:sqlite, _}} = Calls.last(ctx.path <> ".none")
    assert {:unread, {:sqlite, _}} = Calls.another(ctx.path <> ".none", @session, {0, 0})
  end

  defp post(ctx, id, command, more \\ %{}) do
    input = if command, do: %{"tool_input" => %{"command" => command}}, else: %{}
    row(ctx, id, "PreToolUse", Map.merge(input, more))
  end

  defp ran(ctx, id, event), do: row(ctx, id, event, %{})

  # The row `Intake` stores for a call that is passed: with its hash, and without its input. Each
  # post comes a millisecond after the one before.
  defp row(ctx, id, event, input) do
    body = %{"hook_event_name" => event, "session_id" => "s1", "tool_name" => "Bash"}

    row =
      body |> Map.put("tool_use_id", id) |> Map.merge(input) |> JSON.encode!() |> Event.parse()

    {:new, id} =
      Table.insert(ctx.db, "laptop", "work", %{row | data: nil}, Table.last_id(ctx.db) + 1)

    id
  end
end
