defmodule CodingAgentFramework.IntakeKeptDenyTest do
  @moduledoc """
  A `PreToolUse` deny the app's callback gives before the deadline reaches Claude Code as the
  deny, however long one step holds `Intake`, and when `Intake` ends (F-851,
  `model/tla/HoldBusy.tla`). The callback's own process gives the deny to the plug too, which
  keeps it for its own bound and for `Intake`'s end. `:sys.suspend/1` holds `Intake` past the
  plug's bound, as a write that meets the busy store does, but on every run. One test holds the
  store itself (F-1029).
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Store

  @moduletag :capture_log

  setup {CodingAgentFramework.IntakeSetup, :intake}

  defp tool(id),
    do: body("PreToolUse", %{"tool_use_id" => id, "tool_name" => "Bash", "tool_input" => %{}})

  # A callback that tells the test it runs, then waits for the test's answer.
  defp waiting(me) do
    fn event ->
      send(me, {:asked, self(), event})

      receive do
        {:answer, answer} -> answer
      end
    end
  end

  # A post held, with its callback asked: the post's task, the callback and the row's id.
  defp held(intake, call) do
    task = Task.async(fn -> post(intake, tool(call)) end)
    assert_receive {:asked, callback, %{tool_use_id: ^call}}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)
    {task, callback, id}
  end

  # The callback's process ends once it sent what it sends: to the plug first, then to `Intake`.
  defp answer(callback, answer) do
    mon = Process.monitor(callback)
    send(callback, {:answer, answer})
    assert_receive {:DOWN, ^mon, :process, _, :normal}, scaled(5_000)
  end

  defp output(conn), do: JSON.decode!(conn.resp_body)["hookSpecificOutput"]

  # The deny must come before the deadline, so the deadline is scaled as the waits before it are;
  # each await is longer than the scaled deadline plus the plug's 1.5 s margin.
  test "a deny given in time goes out as the deny while Intake is held past the plug's bound",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: scaled(3_000), repay: 60_000)
    {task, callback, id} = held(intake, "t1")

    :ok = :sys.suspend(intake)
    answer(callback, {:deny, "not here"})
    conn = Task.await(task, scaled(10_000))

    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "not here"} =
             output(conn)

    # `Intake` reads the deny, then the plug's mark: the row says answered, with that deny.
    :ok = :sys.resume(intake)
    assert [%{id: ^id, hold: "answered", decision: decision}] = rows(intake, db)
    assert decision == conn.resp_body
  end

  # The path a loaded host takes: the deny's row move meets the busy store and is owed, and a
  # later step holds `Intake` past the plug's bound.
  test "an owed deny goes out as the deny while Intake is held past the plug's bound",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: scaled(6_000), repay: 60_000)
    {task, callback, id} = held(intake, "t1")

    {:ok, held} = await(fn -> Store.hold(db) end, scaled(10_000))
    answer(callback, {:deny, "not here"})
    owed = fn -> if (owed = state_of(intake).owed) != [], do: {:ok, owed} end
    assert {:ok, [{:owed_decision, ^id}]} = await(owed, scaled(10_000))

    :ok = :sys.suspend(intake)
    conn = Task.await(task, scaled(20_000))

    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "not here"} =
             output(conn)

    # The deadline's end of the owed deny owes the row's end, as the store is still taken as
    # busy, and the plug's mark is owed after it. The repay writes both: answered, then nothing.
    :ok = Store.let_go(held)
    :ok = :sys.resume(intake)
    send(intake, :repay)
    answered = fn -> with [%{hold: "answered"} = row] <- rows(db), do: {:ok, row} end
    assert {:ok, %{id: ^id, decision: decision}} = await(answered, scaled(10_000))
    assert decision == conn.resp_body
  end

  # F-1029: no suspend here, only the store. Each try of the owed deny waits out the store's
  # busy bound, and enough of them are queued that the deadline is read after the plug's bound.
  test "an owed deny goes out as the deny when its deadline falls inside a try on a held store",
       %{db: db, start: start} do
    deadline = scaled(3_000)
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: deadline, repay: 60_000)
    {task, callback, id} = held(intake, "t1")

    {:ok, held} = await(fn -> Store.hold(db) end, scaled(10_000))
    answer(callback, {:deny, "not here"})
    tries = div(deadline + 1_500, Store.busy_bound()) + 2
    for _ <- 1..tries, do: send(intake, {:owed_decision, id})
    conn = Task.await(task, scaled(10_000))

    # The deadline's timer fired and `Intake` has not read it: the plug's own bound answered.
    {:messages, unread} = Process.info(intake, :messages)
    assert {:expire, id} in unread

    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "not here"} =
             output(conn)

    # The row says what the agent got.
    :ok = Store.let_go(held)
    answered = fn -> with [%{hold: "answered"} = row] <- rows(db), do: {:ok, row} end
    assert {:ok, %{id: ^id, decision: decision}} = await(answered, scaled(10_000))
    assert decision == conn.resp_body
  end

  test "Intake ends while the plug keeps a deny: it goes out; with none, the empty body",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: scaled(3_000), repay: 60_000)
    {denied, callback, first} = held(intake, "t1")
    {open, unanswered, second} = held(intake, "t2")

    :ok = :sys.suspend(intake)
    answer(callback, {:deny, "not here"})
    Process.exit(intake, :kill)

    conn = Task.await(denied, scaled(10_000))

    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "not here"} =
             output(conn)

    assert %{status: 200, resp_body: ""} = Task.await(open, scaled(10_000))
    Process.exit(unanswered, :kill)

    # The test's supervisor starts `Intake` again, and its settle finds both rows held: lost
    # says its holder ended before it wrote the row's end, though the deny went out.
    lost = fn ->
      case Enum.sort_by(rows(db), & &1.id) do
        [%{id: ^first, hold: "lost"}, %{id: ^second, hold: "lost"}] = rows -> {:ok, rows}
        _ -> nil
      end
    end

    assert {:ok, _rows} = await(lost, scaled(10_000))
  end

  test "a deny given after the deadline is not kept: the plug's bound sends the empty body",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: 1_000, repay: 60_000)
    {task, callback, id} = held(intake, "t1")

    :ok = :sys.suspend(intake)
    # The deadline's timer has fired: its message waits in the held `Intake`'s queue.
    expired = fn ->
      {:messages, messages} = Process.info(intake, :messages)
      if {:expire, id} in messages, do: {:ok, :past}
    end

    assert {:ok, :past} = await(expired, scaled(5_000))
    answer(callback, {:deny, "too late"})
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(10_000))

    :ok = :sys.resume(intake)
    assert [%{id: ^id, hold: "expired", decision: nil}] = rows(intake, db)
  end

  test "an allow or a context is never kept: the plug's bound sends the empty body",
       %{start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: 3_000, repay: 60_000)
    {allowed, allow, _} = held(intake, "t1")
    {told, context, _} = held(intake, "t2")

    :ok = :sys.suspend(intake)
    answer(allow, :allow)
    answer(context, {:pass, additional_context: "read the notes first"})
    assert %{status: 200, resp_body: ""} = Task.await(allowed, scaled(10_000))
    assert %{status: 200, resp_body: ""} = Task.await(told, scaled(10_000))
    :ok = :sys.resume(intake)
  end
end
