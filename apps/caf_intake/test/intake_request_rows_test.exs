defmodule CodingAgentFramework.IntakeRequestRowsTest do
  @moduledoc """
  Claude Code's own `PermissionRequest` has no `tool_use_id` (F-994), and equal calls of one turn
  post requests with equal bodies. Each post is a row of its own (F-1014), so the menu of the
  second call has its request too.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Intake, Store}
  alias CodingAgentFramework.Intake.OwedCalls

  @moduletag :capture_log

  setup {CodingAgentFramework.IntakeSetup, :intake}

  @call %{"tool_name" => "Bash", "tool_input" => %{"command" => "make"}, "prompt_id" => "p1"}

  test "the request of the second of two equal calls is stored", %{db: db, start: start} do
    intake = start.(pre_tool_use: fn _event -> :pass end)

    for {event, id} <- [
          {"PreToolUse", "t1"},
          {"PermissionRequest", nil},
          {"PostToolUse", "t1"},
          {"PreToolUse", "t2"},
          {"PermissionRequest", nil}
        ],
        do: assert(%{status: 200} = post(intake, call(event, id)))

    rows = rows(intake, db)
    second = Enum.find(rows, &(&1.key == "PreToolUse:s1:t2"))
    assert [first, own] = requests(rows)
    assert first.id < second.id and own.id > second.id
    assert first.data == own.data and first.key != own.key
  end

  # An id that is there but is none may be any event's fault, and its row stays one for each body.
  test "equal requests whose id is null stay one row", %{db: db, start: start} do
    intake = start.([])
    body = body("PermissionRequest", Map.put(@call, "tool_use_id", nil))
    for _ <- 1..2, do: assert(%{status: 200} = post(intake, body))
    assert [_one] = requests(rows(intake, db))
  end

  # F-1031: `Intake` may end after it wrote the row and before it took the entry out.
  test "a row that was owed has its entry's key at the next start", %{db: db, start: start} do
    file = OwedCalls.path(db, "h")
    intake = start.(repay: 3_600_000)
    {:ok, held} = await(fn -> Store.hold(db) end, scaled(10_000))
    for _ <- 1..2, do: assert(%{status: 200} = post(intake, call("PermissionRequest", nil)))
    {:ok, entries} = OwedCalls.read(file)

    :ok = Store.let_go(held)
    owed = fn -> {:ok, :sys.get_state(intake, scaled(10_000)).owed} end
    repay = fn -> send(intake, :repay) end
    assert {:ok, []} = await_cued(intake, repay, owed, &(&1 == []), scaled(10_000))

    keys = Enum.map(requests(rows(db)), & &1.key)
    assert [one, two] = keys
    assert one != two
    assert Enum.sort(keys) == entries |> Enum.map(& &1["key"]) |> Enum.sort()

    :ok = stop_supervised!(Intake)
    :ok = OwedCalls.write(file, entries)
    start.(repay: 3_600_000)
    refute File.exists?(file)
  end

  defp call(event, nil), do: body(event, @call)
  defp call(event, id), do: body(event, Map.put(@call, "tool_use_id", id))

  defp requests(rows), do: Enum.filter(rows, &(&1.problem != nil))
end
