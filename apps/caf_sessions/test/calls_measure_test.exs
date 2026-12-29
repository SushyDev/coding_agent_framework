defmodule CodingAgentFramework.Sessions.CallsMeasureTest do
  # What a look at a menu taller than its pane costs (F-1014): `Calls.fit/3` over one turn with as
  # many calls and requests as are read, each with some 2 KB of text.
  # Not a gate: `mix test --only measure test/calls_measure_test.exs`.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.Intake.{Event, Table}
  alias CodingAgentFramework.Sessions.{Calls, Fit}
  alias CodingAgentFramework.{Store, TestHost}

  @moduletag :measure
  @runs 50

  test "a cut menu in one turn" do
    for {calls, requests} <- [{20, 5}, {500, 20}, {2_000, 20}, {2_000, 200}, {5_000, 20}] do
      path = Path.join(TestHost.test_dir(), "fit_#{calls}_#{requests}.db")
      {:ok, db} = Table.open(path)

      Store.transaction(db, fn ->
        for n <- 1..calls do
          post(db, n, "PreToolUse", n)
          if n > calls - requests, do: post(db, n, "PermissionRequest", n)
          if n < calls, do: post(db, n, "PostToolUse", n)
        end
      end)

      menu = %{rows: [" │ " <> text(calls)], question: "Do you want to proceed?"}
      fit = fn -> Calls.fit(path, {"h", "work", "s"}, menu) end
      {:ok, found} = fit.()

      times = for _ <- 1..@runs, do: fit |> :timer.tc() |> elem(0)
      median = times |> Enum.sort() |> Enum.at(div(@runs, 2))
      answer = with {:ok, _request} <- Fit.one(found), do: :one
      IO.puts("fit of #{calls} calls, #{requests} requests: #{answer} in #{median} us")
    end
  end

  defp text(n), do: String.duplicate("x", 2_000) <> " #{n} " <> String.duplicate("y", 90)

  defp post(db, at, event, n) do
    id = if event != "PermissionRequest", do: %{"tool_use_id" => "t#{n}"}, else: %{}

    body = %{
      "hook_event_name" => event,
      "session_id" => "s",
      "prompt_id" => "p",
      "tool_name" => "Bash",
      "tool_input" => %{"command" => text(n)}
    }

    row = body |> Map.merge(id) |> JSON.encode!() |> Event.parse()
    {:new, _} = Table.insert(db, "h", "work", row, at)
  end
end
