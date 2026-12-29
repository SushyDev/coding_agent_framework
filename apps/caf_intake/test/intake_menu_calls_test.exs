defmodule CodingAgentFramework.IntakeMenuCallsTest do
  @moduledoc """
  F-1014: the calls and the stored requests that a menu taller than its pane may be of, over
  `Intake`'s table (`Intake.Table.menu_calls/5`; `model/tla/Menu.tla`'s `Tall`).
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Intake.{Event, MenuEnd, Table}
  alias CodingAgentFramework.{Store, TestHost}

  setup do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "menu_calls.db"))
    {:ok, db: db}
  end

  test "the open calls, the ended ones of their turn, and the requests of both", %{db: db} do
    call(db, 1, "p1", "old", "ls old")
    request(db, 2, "p1", "ls old")
    put(db, 3, "Stop", "p1", %{})
    put(db, 4, "UserPromptSubmit", "p2", %{"prompt" => "go"})
    ran = call(db, 5, "p2", "ran", "ls ran")
    asked = request(db, 6, "p2", "ls ran")
    put(db, 7, "PostToolUse", "p2", %{"tool_use_id" => "ran"})
    open = call(db, 8, "p2", "open", "ls open")
    own = request(db, 9, "p2", "ls open")

    made = MenuEnd.of(bash("ls ran"))
    assert %{calls: [first, second], requests: requests, all?: true} = read(db)

    assert first == %{
             id: ran,
             tool_use_id: "ran",
             agent: nil,
             tool: "Bash",
             end: made,
             ended: true
           }

    assert %{id: ^open, tool_use_id: "open", ended: false} = second

    assert requests == [
             %{id: asked, agent: nil, tool: "Bash", input: %{"command" => "ls ran"}},
             %{id: own, agent: nil, tool: "Bash", input: %{"command" => "ls open"}}
           ]

    # As of the row before the call, nothing was open, so nothing is read.
    assert read(db, open - 1) == %{calls: [], requests: [], all?: true}
  end

  test "a call that ended while the pane was read had not, and one posted meanwhile counts", %{
    db: db
  } do
    first = call(db, 1, "p1", "t1", "ls 1")
    request(db, 2, "p1", "ls 1")
    ran = put(db, 3, "PostToolUse", "p1", %{"tool_use_id" => "t1"})
    second = call(db, 4, "p1", "t2", "ls 2")
    assert %{calls: calls} = read_in(db, ran - 1, second)
    assert [%{id: ^first, ended: false}, %{id: ^second, ended: false}] = calls
    assert %{calls: [%{id: ^first, ended: true}, _]} = read_in(db, second, second)
  end

  test "another session's, account's and host's posts are not told, a subagent's are", %{db: db} do
    call(db, 1, "p1", "t1", "ls")
    request(db, 2, "p1", "ls", %{"session_id" => "s2"})
    request(db, 3, "p1", "ls", %{}, {"h", "home"})
    request(db, 4, "p1", "ls", %{}, {"h2", "work"})
    sub = request(db, 5, "p1", "ls", %{"agent_id" => "a1"})
    assert %{requests: [%{id: ^sub, agent: "a1"}], all?: true} = read(db)
  end

  test "a request with an id is told, and a body that is no JSON is passed over", %{db: db} do
    call(db, 1, "p1", "t1", "ls")
    named = request(db, 2, "p1", "ls", %{"tool_use_id" => "t1"})
    {:new, _} = Table.insert(db, "h", "work", Event.parse("{"), 3)
    assert %{requests: [%{id: ^named}], all?: true} = read(db)
  end

  test "a request with no input, or more rows than are read, is not all", %{db: db} do
    call(db, 1, "p1", "t1", "ls")
    for n <- 1..200, do: request(db, n + 1, "p1", "ls", %{"session_id" => "s2"})
    assert %{requests: [], all?: true} = read(db)
    last = request(db, 300, "p1", "ls")
    assert %{requests: [%{id: ^last}], all?: false} = read(db)

    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "no_input.db"))
    call(db, 1, "p1", "t1", "ls")
    request(db, 2, "p1", "ls", %{"tool_input" => nil})
    assert %{requests: [], all?: false} = read(db)
  end

  test "of more calls than are read, the newest are told, and it is not all", %{db: db} do
    ids = for n <- 1..2_001, do: call(db, n, "p1", "t#{n}", "ls #{n}")
    assert %{calls: calls, all?: false} = read(db)
    assert Enum.map(calls, & &1.id) == tl(ids)
  end

  test "both statements read by an index", %{db: db} do
    for {sql, values} <- [
          {Table.menu_calls_statement(), ["h", "work", "s1", 9, 5, 9]},
          {Table.requests_statement(), ["h", "work", "s1", 9, 1, 5]}
        ] do
      plan = Enum.map(Store.query(db, "EXPLAIN QUERY PLAN " <> sql, values), &List.last/1)
      assert Enum.any?(plan, &(&1 =~ "USING INDEX")), inspect(plan)

      refute Enum.any?(plan, &(&1 =~ "SCAN intake_events" or &1 =~ ~r/^SCAN [def]\b/)),
             inspect(plan)
    end
  end

  defp read(db, upto \\ nil),
    do: read_in(db, upto || Table.last_id(db), upto || Table.last_id(db))

  defp read_in(db, from, upto), do: Table.menu_calls(db, "h", "work", "s1", {from, upto})

  defp bash(command), do: %{"tool_name" => "Bash", "tool_input" => %{"command" => command}}

  defp call(db, at, prompt, id, command),
    do: put(db, at, "PreToolUse", prompt, Map.put(bash(command), "tool_use_id", id))

  # Each has another body, as each has a key of its own in `Intake`.
  defp request(db, at, prompt, command, extra \\ %{}, whose \\ {"h", "work"}) do
    extra = bash(command) |> Map.put("n", at) |> Map.merge(extra)
    put(db, at, "PermissionRequest", prompt, extra, whose)
  end

  defp put(db, at, event, prompt, extra, {host, account} \\ {"h", "work"}) do
    row =
      %{"hook_event_name" => event, "session_id" => "s1", "prompt_id" => prompt}
      |> Map.merge(extra)
      |> JSON.encode!()
      |> Event.parse()

    {:new, id} = Table.insert(db, host, account, row, at)
    id
  end
end
