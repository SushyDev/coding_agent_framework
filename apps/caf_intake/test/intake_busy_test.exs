defmodule CodingAgentFramework.IntakeBusyTest do
  @moduledoc """
  A busy store never ends `Intake` (F-805, `model/tla/HoldBusy.tla`). Another connection holds
  the file's write lock, as on a loaded host, through each path that writes a hold's row: the
  response goes out, or a tool call's post waits at most its deadline, and the row is written
  once the lock is let go.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Intake, Store}
  alias CodingAgentFramework.Store.Skip

  @moduletag :capture_log

  setup {CodingAgentFramework.IntakeSetup, :intake}

  defp tool(id),
    do: body("PreToolUse", %{"tool_use_id" => id, "tool_name" => "Bash", "tool_input" => %{}})

  defp permission(id), do: body("PermissionRequest", %{"tool_use_id" => id})

  defp note(text), do: body("Notification", %{"message" => text})

  # A callback that tells the test it runs, then waits for the test's answer.
  defp waiting(me) do
    fn event ->
      send(me, {:asked, self(), event})

      receive do
        {:answer, answer} -> answer
      end
    end
  end

  test "a callback's pass meets the busy store: the pass goes out, and the row is written later",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), repay: 100)
    task = Task.async(fn -> post(intake, tool("t1")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)
    send(callback, {:answer, :pass})
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(10_000))
    assert {:ok, [{:owed_write, {:move, ^id, "held", "passed", _}}]} = owed(intake)

    :ok = Store.let_go(held)
    assert {:ok, %{hold: "passed"}} = row_when(db, &(&1.hold == "passed"))
    assert {:ok, []} = await(fn -> if owed_now(intake) == [], do: {:ok, []} end, scaled(10_000))
  end

  test "a carried pass, the answer that once ended Intake, is a pass on a busy store too",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), repay: 100)
    task = Task.async(fn -> post(intake, tool("t1")) end)
    assert_receive {:asked, _callback, _event}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)
    send(intake, {:tool_answer, id, {:carried, :pass, [], nil}})
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(10_000))
    assert Process.alive?(intake)

    :ok = Store.let_go(held)
    assert {:ok, %{hold: "passed"}} = row_when(db, &(&1.hold == "passed"))
  end

  test "a tool call's post waits for its row, and is judged once the store is free",
       %{db: db, start: start} do
    # The post's first try alone takes the store's busy bound, 2 s, of the deadline.
    deadline = scaled(10_000)
    intake = start.(pre_tool_use: fn _event -> :allow end, tool_deadline: deadline, repay: 100)
    held = hold(db)
    task = Task.async(fn -> post(intake, tool("t1")) end)
    assert {:ok, [{:owed_post, _ref}]} = owed(intake)

    :ok = Store.let_go(held)
    conn = Task.await(task, deadline + scaled(5_000))
    assert conn.status == 200
    assert %{"permissionDecision" => "allow"} = JSON.decode!(conn.resp_body)["hookSpecificOutput"]
    assert {:ok, %{problem: nil}} = row_when(db, &(&1.hold == "answered"))
  end

  test "a tool call's post whose row waits past its deadline goes unjudged, and says so",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: fn _event -> :allow end, tool_deadline: 3_000, repay: 100)
    held = hold(db)

    # The plug's own wait may end first; the log line comes once the post's bound has.
    log =
      capture_log(fn ->
        assert %{status: 200, resp_body: ""} = post(intake, tool("t1"))
        posts = fn -> if :sys.get_state(intake, scaled(10_000)).posts == %{}, do: {:ok, %{}} end
        assert {:ok, _none} = await(posts, scaled(10_000))
      end)

    assert log =~ "PreToolUse call of session s1 went unjudged"

    :ok = Store.let_go(held)
    assert {:ok, %{problem: "store_busy"}} = row_when(db, &(&1.hold == "expired"))
  end

  test "a Stop's post gets a pass at once, and an event not held is answered as stored",
       %{db: db, start: start} do
    intake = start.(stop: fn _event -> {:block, "go on"} end, repay: 100)
    held = hold(db)
    assert %{status: 200, resp_body: ""} = post(intake, body("Stop"))
    assert %{status: 200, resp_body: ""} = post(intake, note("n1"))

    :ok = Store.let_go(held)
    rows = fn -> if length(rows(db)) == 2, do: {:ok, rows(db)} end
    assert {:ok, [stop, note]} = await(rows, scaled(10_000))
    assert %{event: "Stop", hold: "passed", problem: "store_busy"} = stop
    assert %{event: "Notification", hold: nil} = note
  end

  test "between repays Intake is free: a post is answered without waiting out a try",
       %{db: db, start: start} do
    # A repay interval under the store's busy bound, as by default.
    intake = start.(repay: 1_500)
    held = hold(db)
    assert %{status: 200} = post(intake, note("n1"))
    assert %{status: 200} = post(intake, note("n2"))
    two = fn -> if length(owed_now(intake)) == 2, do: {:ok, 2} end
    assert {:ok, 2} = await(two, scaled(10_000))

    # The first repay's try met the lock. The state is read between messages, so once this
    # answers that try has ended, and the next repay is a whole interval away.
    tried = fn -> if Skip.count(state(intake)).skipped >= 2, do: {:ok, :tried} end
    assert {:ok, :tried} = await(tried, scaled(10_000))
    {took, conn} = :timer.tc(fn -> post(intake, note("n3")) end, :millisecond)
    assert conn.status == 200
    assert took < Store.busy_bound()

    :ok = Store.let_go(held)
    assert {:ok, [_, _, _]} = await(fn -> if length(rows(db)) == 3, do: {:ok, rows(db)} end)
  end

  test "a decision written while the mark meets the busy store: the mark is owed",
       %{db: db, start: start} do
    intake = start.(repay: 100)

    assert {:ok, {:held, id, ref, _wait}} = Intake.post(intake, "work", permission("t1"))
    answer = Task.async(fn -> Intake.answer(intake, id, :allow) end)
    assert_receive {^ref, {:decision, _body}}, scaled(5_000)

    held = hold(db)
    :ok = Intake.written(intake, id, ref)
    assert {:ok, :sent} = Task.await(answer, scaled(10_000))
    assert {:ok, [{:owed_write, {:move, ^id, "deciding", "answered", []}}]} = owed(intake)

    :ok = Store.let_go(held)
    assert {:ok, _row} = row_when(db, &(&1.hold == "answered"))
  end

  test "a request that closes while the store is busy settles lost later",
       %{db: db, start: start} do
    intake = start.(repay: 100)
    me = self()

    plug =
      spawn(fn ->
        send(me, Intake.post(intake, "work", permission("t1")))
        receive do: (:go -> :ok)
      end)

    assert_receive {:ok, {:held, id, _ref, _wait}}, scaled(5_000)
    held = hold(db)
    send(plug, :go)
    assert {:ok, [{:owed_write, {:move, ^id, "held", "lost", []}}]} = owed(intake)

    :ok = Store.let_go(held)
    assert {:ok, _row} = row_when(db, &(&1.hold == "lost"))
  end

  test "an answer or a pause on a busy store is unknown, and the hold stays held",
       %{db: db, start: start} do
    intake = start.(repay: 100)
    task = Task.async(fn -> post(intake, permission("t1")) end)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)
    assert {:unknown, :store_busy} = Intake.answer(intake, id, :allow)
    assert {:unknown, :store_busy} = Intake.pause(intake, {:agent, "a"}, :hold, "op")

    :ok = Store.let_go(held)
    # The busy window lasts one `repay:` past the try that met the store, so an answer in it is
    # still unknown, with nothing written; one after it is sent.
    deny = fn -> Intake.answer(intake, id, {:deny, "no"}) end
    assert {:ok, :sent} = await(deny, scaled(10_000))
    assert %{status: 200} = Task.await(task, scaled(10_000))
    assert {:ok, _row} = row_when(db, &(&1.hold == "answered"))
  end

  test "a callback's allow that meets the busy store is dropped and said, and the deadline answers",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: 3_000, repay: 100)
    task = Task.async(fn -> post(intake, tool("t1")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)

    log =
      capture_log(fn ->
        send(callback, {:answer, :allow})
        assert %{status: 200, resp_body: ""} = Task.await(task, scaled(10_000))
      end)

    assert log =~ "a decision for PreToolUse of session s1 (row #{id}) was not written"
    assert Process.alive?(intake)

    :ok = Store.let_go(held)
    assert {:ok, _row} = row_when(db, &(&1.hold == "expired"))
  end

  test "a Stop's block that meets the busy store is a pass, and its count ends at 0",
       %{db: db, start: start} do
    intake = start.(stop: waiting(self()), repay: 100)
    task = Task.async(fn -> post(intake, body("Stop")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)

    held = hold(db)
    send(callback, {:answer, {:block, "go on"}})
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(10_000))

    :ok = Store.let_go(held)
    assert {:ok, %{problem: "store_busy"}} = row_when(db, &(&1.hold == "passed"))
    assert {:ok, []} = await(fn -> if owed_now(intake) == [], do: {:ok, []} end, scaled(10_000))
    {:ok, table} = Intake.Table.open(db)
    assert Intake.Table.blocks(table, "h", "work", "s1") == 0
  end

  test "a drained pass whose row meets the busy store: the drain ends, the row later",
       %{db: db, start: start} do
    intake = start.(repay: 100)
    assert {:ok, {:held, id, ref, _wait}} = Intake.post(intake, "work", permission("t1"))

    held = hold(db)
    drain = Task.async(fn -> Intake.drain(intake, timeout: scaled(5_000)) end)
    assert_receive {^ref, :drain}, scaled(5_000)
    :ok = Intake.drained(intake, id, ref)
    assert {:ok, %{passed: 1, lost: 0}} = Task.await(drain, scaled(15_000))

    :ok = Store.let_go(held)
    assert {:ok, _row} = row_when(db, &(&1.hold == "passed"))
  end

  test "past the cap a write is dropped with an error, and the rest are written",
       %{db: db, start: start} do
    # No repay runs until the test sends one: the second write finds the first still owed.
    intake = start.(owed_cap: 1, repay: 60_000)
    held = hold(db)
    assert %{status: 200} = post(intake, note("n1"))

    log = capture_log(fn -> assert %{status: 200} = post(intake, note("n2")) end)
    assert log =~ "Intake dropped a write past 1 owed"
    assert %{dropped: 1, owed: [_one]} = state(intake)

    :ok = Store.let_go(held)
    send(intake, :repay)
    one = fn -> if length(rows = rows(db)) == 1, do: {:ok, rows} end
    assert {:ok, [%{event: "Notification"}]} = await(one, scaled(10_000))
  end

  # One try is a race with Intake's own writes, which take the lock for a moment too.
  defp hold(db) do
    {:ok, held} = await(fn -> Store.hold(db) end, scaled(10_000))
    held
  end

  defp state(intake), do: :sys.get_state(intake, scaled(10_000))

  defp owed(intake) do
    await(fn -> if (owed = owed_now(intake)) != [], do: {:ok, owed} end, scaled(10_000))
  end

  defp owed_now(intake), do: state(intake).owed

  defp row_when(db, ready?) do
    await(
      fn ->
        case rows(db) do
          [row] -> if ready?.(row), do: {:ok, row}
          _ -> nil
        end
      end,
      scaled(10_000)
    )
  end
end
