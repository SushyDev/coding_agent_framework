defmodule CodingAgentFramework.IntakeOwedCallsMeasureTest do
  # What the file of owed calls (F-1031) costs a pass over 30 cards with no file and with one, a
  # post on a busy store, and the end of a lost call in a session of 20,000 rows.
  # Not a gate: `mix test --only measure test/intake_owed_calls_measure_test.exs`.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.Intake.{Event, OwedCalls, Table}
  alias CodingAgentFramework.{Store, TestHost}

  @moduletag :measure

  @runs 200

  test "the reads of a pass, and one write" do
    path = OwedCalls.path(Path.join(TestHost.test_dir(), "caf.db"), "h")
    pass = fn -> for _ <- 1..30, do: {:ok, _} = OwedCalls.read(path) end
    IO.puts("30 reads with no file: #{median(pass)} us")

    for n <- [1, 100, 1_000] do
      entries = for i <- 1..n, do: entry(i)
      write = median(fn -> :ok = OwedCalls.write(path, entries) end)
      size = File.stat!(path).size
      IO.puts("#{n} entries, #{size} bytes: a write #{write} us, 30 reads #{median(pass)} us")
    end

    IO.puts("the entry of a post: #{median(fn -> entry(1) end)} us")
  end

  test "whether a lost call has ended" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "calls.db"))

    # Half calls and half their ends, 100 turns of one session.
    Store.query(
      db,
      "WITH RECURSIVE c(n) AS (SELECT 0 UNION ALL SELECT n + 1 FROM c WHERE n < 19999) " <>
        "INSERT INTO intake_events (host, account, key, event, session_id, prompt_id, " <>
        "written_at) SELECT 'h', 'work', " <>
        "CASE n % 2 WHEN 0 THEN 'PreToolUse:' ELSE 'PostToolUse:' END || ?1 || ':t' || (n / 2), " <>
        "CASE n % 2 WHEN 0 THEN 'PreToolUse' ELSE 'PostToolUse' END, ?1, " <>
        "'p' || (n / 200), n FROM c",
      [call(1).session_id]
    )

    last = Table.last_id(db)
    entry = OwedCalls.entry("work", call(1), 30_000, last)
    false = Table.entry_over?(db, "h", entry, last)
    IO.puts("#{last} rows: #{median(fn -> Table.entry_over?(db, "h", entry, last) end)} us")
  end

  defp entry(i), do: OwedCalls.entry("work", call(i), 1_798_000_000_000, i)

  defp call(i) do
    Event.parse(
      JSON.encode!(%{
        "hook_event_name" => "PreToolUse",
        "session_id" => "6f9b0c1e-0000-4000-8000-000000000000",
        "prompt_id" => "3d2a7f10-0000-4000-8000-000000000000",
        "tool_use_id" => "toolu_#{String.pad_leading("#{i}", 24, "0")}",
        "tool_name" => "Bash",
        "tool_input" => %{"command" => "ls"}
      })
    )
  end

  defp median(fun) do
    times = for _ <- 1..@runs, do: fun |> :timer.tc() |> elem(0)
    times |> Enum.sort() |> Enum.at(div(@runs, 2))
  end
end
