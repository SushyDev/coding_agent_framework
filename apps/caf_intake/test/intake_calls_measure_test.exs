defmodule CodingAgentFramework.IntakeCallsMeasureTest do
  # What the reads of a long session's calls cost (F-1011's new-4): `calls/6`, which each look at a
  # pane that shows a menu runs, and `not_ended/5`; and what the open that adds their columns and
  # index costs on a large file.
  # Not a gate: `mix test --only measure test/intake_calls_measure_test.exs`.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Intake.{Event, Table}

  @moduletag :measure
  @moduletag timeout: 3_600_000

  @runs 50

  test "a session of 5,000 calls" do
    # One call in `never` never ran; `turn` calls make a turn, the last of which has no end.
    for {name, never, turn} <- [
          {"turns of 50, 1 call in 20 never ran", 20, 50},
          {"turns of 1,000, 1 call in 20 never ran", 20, 1_000},
          {"one turn, 1 call in 20 never ran", 20, 10_000},
          {"one turn, no call ran", 1, 10_000}
        ] do
      {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "calls_#{never}_#{turn}.db"))
      Store.transaction(db, fn -> fill(db, never, turn) end)
      last = Table.last_id(db)
      calls = fn -> Table.calls(db, "h", "work", "s", {last - 1, last - 1}, last) end
      %{asked: asked} = calls.()

      not_ended =
        if function_exported?(Table, :not_ended, 5) do
          read = fn -> apply(Table, :not_ended, [db, "h", "work", "s", last]) end
          "not_ended #{length(read.())} in #{median(read)} us"
        end

      IO.puts("#{name}: calls asks #{length(asked)} in #{median(calls)} us; #{not_ended}")
    end
  end

  # F-1014: only a look at a menu taller than its pane reads this. The day's requests are of 20
  # other sessions, each with 2 KB of text; the last 20 are of the session with the menu.
  test "a cut menu's calls and requests, with 5,000 requests of the day" do
    for turn <- [50, 10_000] do
      {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "menu_#{turn}.db"))

      Store.transaction(db, fn ->
        for n <- 1..4_980, do: request(db, n, "o#{rem(n, 20)}")
        fill(db, 20, turn)
        for n <- 4_981..5_000, do: request(db, n, "s")
      end)

      last = Table.last_id(db)
      read = fn -> Table.menu_calls(db, "h", "work", "s", {last, last}) end
      %{calls: calls, requests: requests, all?: all?} = read.()

      IO.puts(
        "turns of #{turn}: #{length(calls)} calls, #{length(requests)} requests, " <>
          "all #{all?}, in #{median(read)} us"
      )
    end
  end

  test "the open that adds the columns to 500,000 rows" do
    path = Path.join(TestHost.test_dir(), "large.db")
    {:ok, db} = Table.open(path)

    Store.query(
      db,
      "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500000) " <>
        "INSERT INTO intake_events (host, account, key, event, session_id, data, written_at) " <>
        "SELECT 'h', 'work', 'k' || n, " <>
        "CASE n % 2 WHEN 0 THEN 'PreToolUse' ELSE 'PostToolUse' END, 's' || (n % 50), " <>
        "CASE n % 2 WHEN 1 THEN json_object('tool_use_id', 't' || n, 'duration_ms', 5) END, n FROM c",
      []
    )

    Store.query(db, "DROP INDEX intake_events_prompts", [])

    for column <- ~w(prompt_id agent_id tool_name),
        do: Store.query(db, "ALTER TABLE intake_events DROP COLUMN #{column}", [])

    {add, {:ok, _}} = :timer.tc(fn -> Table.open(path) end)
    {again, {:ok, _}} = :timer.tc(fn -> Table.open(path) end)
    IO.puts("the open that adds them #{div(add, 1000)} ms, the next open #{div(again, 1000)} ms")
  end

  # A post-tool row keeps its body, as `Intake` stores it: some 2 KB here.
  defp fill(db, never, turn) do
    body = JSON.encode!(%{"tool_use_id" => "t", "tool_response" => String.duplicate("x", 2_000)})

    for n <- 1..5_000 do
      p = "p#{div(n - 1, turn)}"
      at = n * 10

      if rem(n - 1, turn) == 0 do
        put(db, "UserPromptSubmit", "UserPromptSubmit:s:#{p}", ~s({"prompt":"go"}), p, at)
      end

      put(db, "PreToolUse", "PreToolUse:s:t#{n}", nil, p, at + 1)
      if rem(n, never) != 0, do: put(db, "PostToolUse", "PostToolUse:s:t#{n}", body, p, at + 2)
      if rem(n, turn) == 0, do: put(db, "Stop", "Stop:s:#{p}", "{}", p, at + 3)
    end

    put(db, "PreToolUse", "PreToolUse:s:last", nil, "p#{div(4_999, turn)}", 60_000)
  end

  defp request(db, n, session) do
    body = %{
      "hook_event_name" => "PermissionRequest",
      "session_id" => session,
      "tool_name" => "Bash",
      "tool_input" => %{"command" => "echo #{n} " <> String.duplicate("x", 2_000)}
    }

    {:new, _} = Table.insert(db, "h", "work", Event.parse(JSON.encode!(body)), 70_000 + n)
  end

  defp put(db, event, key, data, prompt, at) do
    row = %{key: key, event: event, session_id: "s", data: data, problem: nil, hold: nil}
    more = %{menu_hash: "1:aa", prompt_id: prompt, tool_name: "Bash"}
    {:new, _} = Table.insert(db, "h", "work", Map.merge(row, more), at)
  end

  defp median(fun) do
    times = for _ <- 1..@runs, do: fun |> :timer.tc() |> elem(0)
    times |> Enum.sort() |> Enum.at(div(@runs, 2))
  end
end
