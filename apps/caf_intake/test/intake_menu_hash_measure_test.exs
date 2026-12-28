defmodule CodingAgentFramework.IntakeMenuHashMeasureTest do
  # What the menu hash (F-1011) adds to one post, beside the parse of its body, for a small
  # command, the longest one hashed, a Bash command of 1 MB and a Write of 1 MB; and what the open
  # that adds its column costs on a large file.
  # Not a gate: `mix test --only measure test/intake_menu_hash_measure_test.exs`.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Intake.{Event, MenuHash, Table}

  @moduletag :measure
  @moduletag timeout: 3_600_000

  @runs 200

  test "one post, small and large" do
    for {name, tool, input} <- [
          {"a command of 5 bytes", "Bash", %{"command" => "ls -a"}},
          {"a command of 11,000", "Bash", %{"command" => String.duplicate("some text\n", 1_100)}},
          {"a command of 1 MB", "Bash", %{"command" => String.duplicate("some text\n", 100_000)}},
          {"a Write of 1 MB", "Write", %{"content" => String.duplicate("some text\n", 100_000)}}
        ] do
      map = %{
        "tool_name" => tool,
        "tool_input" => input,
        "tool_use_id" => "t",
        "session_id" => "s"
      }

      body = JSON.encode!(Map.put(map, "hook_event_name", "PreToolUse"))

      IO.puts(
        "#{name}: the parse with the hash #{median(fn -> Event.parse(body) end)} us, " <>
          "the hash alone #{median(fn -> MenuHash.of(map) end)} us"
      )
    end
  end

  test "the open that adds the column to 500,000 rows" do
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

    Store.query(db, "ALTER TABLE intake_events DROP COLUMN menu_hash", [])
    {add, {:ok, _}} = :timer.tc(fn -> Table.open(path) end)
    {again, {:ok, _}} = :timer.tc(fn -> Table.open(path) end)
    IO.puts("the open that adds it #{div(add, 1000)} ms, the next open #{div(again, 1000)} ms")
  end

  defp median(fun) do
    times = for _ <- 1..@runs, do: fun |> :timer.tc() |> elem(0)
    times |> Enum.sort() |> Enum.at(div(@runs, 2))
  end
end
