defmodule CodingAgentFramework.IntakeOwedCallsTest do
  @moduledoc """
  F-1031: a call whose row is not in the table is in the file beside the store, from before its hook
  is answered until its row is written, or, when it never will be, until the call has ended
  (`Intake.OwedCalls`; `model/tla/Menu.tla`'s `Owes`).
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Intake, Store}
  alias CodingAgentFramework.Intake.OwedCalls

  doctest CodingAgentFramework.Intake.OwedCalls

  @moduletag :capture_log

  setup {CodingAgentFramework.IntakeSetup, :intake}

  # No repay runs unless the test sends it.
  setup %{db: db} do
    {:ok, owed: OwedCalls.path(db, "h"), quiet: [repay: 3_600_000]}
  end

  test "a call waits for its row: its entry is there, and goes with the row",
       %{db: db, start: start, owed: file, quiet: quiet} do
    deadline = scaled(60_000)
    intake = start.([pre_tool_use: fn _ -> :pass end, tool_deadline: deadline] ++ quiet)
    held = hold(db)
    task = Task.async(fn -> post(intake, tool("t1", %{"command" => "a secret"})) end)
    assert {:ok, [%{"state" => "owed", "key" => "PreToolUse:s1:t1"} = entry]} = entries(file, 1)
    assert %{"account" => "work", "session" => "s1", "prompt" => "p1", "agent" => nil} = entry

    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    refute File.read!(file) =~ "secret"

    :ok = Store.let_go(held)
    send(intake, :repay)
    assert %{status: 200} = Task.await(task, scaled(10_000))
    settled(intake)
    refute File.exists?(file)
    assert [%{event: "PreToolUse"}] = rows(db)
  end

  test "a request is answered at once with its entry on disk, and a repay takes the entry out",
       %{db: db, start: start, owed: file, quiet: quiet} do
    intake = start.(quiet)
    held = hold(db)
    assert %{status: 200} = post(intake, request("t1"))
    assert {:ok, [entry]} = OwedCalls.read(file)
    assert %{"state" => "owed", "session" => "s1", "prompt" => "p1", "agent" => nil} = entry
    # An event that is no call has none.
    assert %{status: 200} = post(intake, body("Notification", %{"message" => "m"}))
    assert {:ok, [_one]} = OwedCalls.read(file)

    :ok = Store.let_go(held)
    send(intake, :repay)
    assert {:ok, []} = entries(file, 0)
    assert Enum.any?(rows(intake, db), &(&1.data =~ "PermissionRequest"))
  end

  test "a row dropped past the cap is lost until its call's turn has ended",
       %{db: db, start: start, owed: file, quiet: quiet} do
    intake = start.([owed_cap: 1] ++ quiet)
    held = hold(db)
    for id <- ["t1", "t2"], do: assert(%{status: 200} = post(intake, request(id)))
    assert {:ok, ["lost", "owed"]} = states(file)

    :ok = Store.let_go(held)
    send(intake, :repay)
    assert {:ok, [%{"state" => "lost"}]} = entries(file, 1)
    send(intake, :prune)
    settled(intake)
    assert {:ok, ["lost"]} = states(file)

    # Another turn's agent's end is not its end.
    assert %{status: 200} = post(intake, body("SubagentStop", %{"agent_id" => "a1"}))
    send(intake, :prune)
    settled(intake)
    assert {:ok, ["lost"]} = states(file)

    assert %{status: 200} = post(intake, body("Stop", %{"prompt_id" => "p1"}))
    send(intake, :prune)
    settled(intake)
    refute File.exists?(file)
  end

  test "a row owed as Intake ends is lost at the next start",
       %{db: db, start: start, owed: file, quiet: quiet} do
    intake = start.(quiet)
    held = hold(db)
    assert %{status: 200} = post(intake, request("t1"))
    :ok = stop_supervised!(Intake)
    :ok = Store.let_go(held)

    start.(quiet)
    assert {:ok, ["lost"]} = states(file)
    assert [] = rows(db)
  end

  test "an entry whose row a start finds in the table goes",
       %{db: db, start: start, owed: file, quiet: quiet} do
    intake = start.(quiet)
    task = Task.async(fn -> post(intake, request("t1")) end)
    assert_receive %{ids: [_id]}, scaled(5_000)
    :ok = stop_supervised!(Intake)
    Task.await(task, scaled(10_000))
    assert [%{key: key}] = rows(db)
    row = %{event: "PermissionRequest", session_id: "s1", key: key}
    :ok = OwedCalls.write(file, [OwedCalls.entry("work", row, 1, 0)])

    start.(quiet)
    refute File.exists?(file)
  end

  test "a lost call of a session with no live agent goes at a start",
       %{start: start, owed: file, quiet: quiet} do
    kept = OwedCalls.entry("work", row("s1"), 1, 0)
    gone = OwedCalls.entry("work", row("s2"), 1, 0)
    unknown = OwedCalls.entry("work", row("s3"), 1, 0)
    :ok = OwedCalls.write(file, [kept, gone, unknown])
    live = %{"s1" => true, "s2" => false}
    start.([live: fn "work", session -> live[session] end] ++ quiet)
    assert {:ok, [_, _] = left} = OwedCalls.read(file)
    assert ["s1", "s3"] = left |> Enum.map(& &1["session"]) |> Enum.sort()
  end

  test "a file that is none of Intake's is put aside at the start, with an error",
       %{start: start, owed: file, quiet: quiet} do
    File.write!(file, "[{")
    log = capture_log(fn -> start.(quiet) end)
    assert log =~ "goes on with none"
    refute File.exists?(file)
    assert File.read!(file <> ".unread") == "[{"
  end

  test "a hook is answered though its entry can't be written, with one error",
       %{db: db, start: start, owed: file, quiet: quiet} do
    intake = start.(quiet)
    held = hold(db)
    File.mkdir_p!(Path.join(file, "in the way"))

    log =
      capture_log(fn ->
        for id <- ["t1", "t2"], do: assert(%{status: 200} = post(intake, request(id)))
      end)

    assert [_, _] = String.split(log, "can't write the calls whose rows it owes")

    # The next change writes them all.
    File.rm_rf!(file)
    assert %{status: 200} = post(intake, request("t3"))
    assert {:ok, ["owed", "owed", "owed"]} = states(file)
    :ok = Store.let_go(held)
  end

  test "a file that could not be removed goes at a later prune, though no entry is left",
       %{db: db, start: start, owed: file, quiet: quiet} do
    intake = start.(quiet)
    held = hold(db)
    assert %{status: 200} = post(intake, request("t1"))
    text = File.read!(file)
    File.rm!(file)
    File.mkdir_p!(Path.join(file, "in the way"))

    :ok = Store.let_go(held)
    repay = fn -> send(intake, :repay) end
    state = fn -> {:ok, :sys.get_state(intake, scaled(10_000))} end
    assert {:ok, state} = await_cued(intake, repay, state, &(&1.owed == []), scaled(10_000))
    assert %{noted: none, unwritten: true} = state
    assert none == %{}

    File.rm_rf!(file)
    File.write!(file, text)
    send(intake, :prune)
    settled(intake)
    refute File.exists?(file)
  end

  defp row(session),
    do: %{
      event: "PreToolUse",
      session_id: session,
      key: "PreToolUse:#{session}:t",
      prompt_id: "p"
    }

  defp tool(id, input) do
    of = %{"tool_use_id" => id, "tool_name" => "Bash", "tool_input" => input, "prompt_id" => "p1"}
    body("PreToolUse", of)
  end

  defp request(id), do: body("PermissionRequest", %{"n" => id, "prompt_id" => "p1"})

  defp states(file) do
    with {:ok, entries} <- OwedCalls.read(file),
         do: {:ok, entries |> Enum.map(& &1["state"]) |> Enum.sort()}
  end

  defp entries(file, n) do
    count = fn ->
      {:ok, entries} = OwedCalls.read(file)
      if length(entries) == n, do: {:ok, entries}
    end

    await(count, scaled(10_000))
  end

  defp hold(db) do
    {:ok, held} = await(fn -> Store.hold(db) end, scaled(10_000))
    held
  end
end
