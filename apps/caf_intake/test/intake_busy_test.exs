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
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Intake, Store}

  # How long a call is watched for an answer that must not come.
  @subject_silent 200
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

  test "a callback's allow waits for its row: nothing goes out until the row says deciding",
       %{db: db, start: start} do
    deadline = scaled(10_000)
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: deadline, repay: 100)
    task = Task.async(fn -> post(intake, tool("t1")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)
    send(callback, {:answer, :allow})
    assert {:ok, [{:owed_decision, ^id}]} = owed(intake)
    assert Task.yield(task, @subject_silent) == nil

    :ok = Store.let_go(held)
    conn = Task.await(task, deadline + scaled(5_000))
    assert %{"permissionDecision" => "allow"} = JSON.decode!(conn.resp_body)["hookSpecificOutput"]
    assert {:ok, %{actor: "app"}} = row_when(db, &(&1.hold == "answered"))
  end

  test "an owed allow at its deadline is dropped and said: the call goes unjudged",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: scaled(3_000), repay: 100)
    task = Task.async(fn -> post(intake, tool("t1")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)

    log =
      capture_log(fn ->
        send(callback, {:answer, :allow})
        assert %{status: 200, resp_body: ""} = Task.await(task, scaled(10_000))
        # A try at the busy store can outlast the plug, which then answers first.
        state(intake)
      end)

    assert log =~
             "a decision for PreToolUse of session s1 (row #{id}) was dropped at its deadline"

    assert Process.alive?(intake)

    :ok = Store.let_go(held)
    assert {:ok, %{decision: nil}} = row_when(db, &(&1.hold == "expired"))
  end

  test "an owed deny at its deadline goes out as the deny, and its row follows",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: scaled(3_000), repay: 100)
    task = Task.async(fn -> post(intake, tool("t1")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)
    assert_receive %{ids: [_id]}, scaled(5_000)

    held = hold(db)
    send(callback, {:answer, {:deny, "not here"}})
    conn = Task.await(task, scaled(10_000))
    output = JSON.decode!(conn.resp_body)["hookSpecificOutput"]
    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "not here"} = output

    :ok = Store.let_go(held)
    assert {:ok, %{decision: decision}} = row_when(db, &(&1.hold == "answered"))
    assert decision == conn.resp_body
  end

  test "a Stop's block waits for its row, and its count is written with it",
       %{db: db, start: start} do
    intake = start.(stop: waiting(self()), repay: 100)
    task = Task.async(fn -> post(intake, body("Stop")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)
    send(callback, {:answer, {:block, "go on"}})
    assert {:ok, [{:owed_decision, ^id}]} = owed(intake)
    assert blocks(db) == 0

    :ok = Store.let_go(held)
    conn = Task.await(task, scaled(10_000))
    assert %{"decision" => "block", "reason" => "go on"} = JSON.decode!(conn.resp_body)
    assert {:ok, _row} = row_when(db, &(&1.hold == "answered"))
    assert blocks(db) == 1
  end

  test "a Stop's cap prompt waits for its row, and a go on whose count is busy is unknown",
       %{db: db, start: start} do
    intake = start.(stop: waiting(self()), stop_cap: 1, repay: 100)
    task = Task.async(fn -> post(intake, body("Stop")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)
    send(callback, {:answer, {:block, "go on"}})
    assert {:ok, [{:owed_decision, ^id}]} = owed(intake)

    :ok = Store.let_go(held)
    assert {:ok, %{prompt: "stop_cap"}} = row_when(db, &(&1.prompt == "stop_cap"))

    # The count and the row's move are one transaction: a busy store writes neither.
    held = hold(db)
    assert {:unknown, :store_busy} = Intake.answer(intake, id, :go_on)
    :ok = Store.let_go(held)
    assert blocks(db) == 0

    assert {:ok, :sent} = await(fn -> Intake.answer(intake, id, :go_on) end, scaled(10_000))
    assert %{"decision" => "block"} = JSON.decode!(Task.await(task, scaled(10_000)).resp_body)
    assert blocks(db) == 1
  end

  test "an answer to a hold whose decision is owed is unknown, not refused, while its row is held",
       %{db: db, start: start} do
    intake = start.(stop: waiting(self()), stop_cap: 1, repay: 100)
    task = Task.async(fn -> post(intake, body("Stop")) end)
    assert_receive {:asked, callback, _event}, scaled(5_000)
    assert_receive %{ids: [id]}, scaled(5_000)

    held = hold(db)
    send(callback, {:answer, {:block, "go on"}})
    assert {:ok, [{:owed_decision, ^id}]} = owed(intake)
    assert {:unknown, :store_busy} = Intake.answer(intake, id, :go_on)
    assert {:unknown, :store_busy} = Intake.answer(intake, id, :end)

    :ok = Store.let_go(held)
    assert {:ok, %{hold: "held"}} = row_when(db, &(&1.prompt == "stop_cap"))
    assert {:ok, :sent} = await(fn -> Intake.answer(intake, id, :end) end, scaled(10_000))
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(10_000))
  end

  test "the start's settle on a busy store is owed, and settles only the rows from before",
       %{db: db, start: start} do
    intake = start.([])
    me = self()

    plug =
      spawn(fn ->
        send(me, Intake.post(intake, "work", permission("t1")))
        receive do: (:go -> :ok)
      end)

    assert_receive {:ok, {:held, old, _ref, _wait}}, scaled(5_000)
    stop_supervised!(Intake)

    held = hold(db)
    intake = start.(repay: 100)
    assert {:ok, [{:owed_write, {:start, ^old}}]} = owed(intake)

    :ok = Store.let_go(held)
    assert {:ok, _row} = row_when(db, &(&1.hold == "lost"))
    send(plug, :go)
  end

  test "a start settles only rows up to its bound", %{db: db, start: start} do
    intake = start.([])
    me = self()

    for call <- ["t1", "t2"] do
      spawn(fn ->
        send(me, Intake.post(intake, "work", permission(call)))
        receive do: (:go -> :ok)
      end)
    end

    assert_receive {:ok, {:held, first, _, _}}, scaled(5_000)
    assert_receive {:ok, {:held, second, _, _}}, scaled(5_000)
    stop_supervised!(Intake)

    {:ok, table} = Intake.Table.open(db)
    {low, high} = {min(first, second), max(first, second)}
    assert Intake.Table.start(table, "h", 1, low) == [{low, "work"}]
    assert [%{id: ^low, hold: "lost"}, %{id: ^high, hold: "held"}] = rows(db)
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

  test "a mark that a press refused a call is written or told as not written",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: fn _event -> :pass end)
    mark = &Intake.refused_by_press(intake, "work", "s1", &1, timeout: scaled(30_000))
    assert %{status: 200} = post(intake, tool("t1"))
    assert {:refused, :no_call} = mark.("t2")

    held = hold(db)
    assert {:unknown, :store_busy} = mark.("t1")
    :ok = Store.let_go(held)
    assert {:ok, :marked} = mark.("t1")
    assert {:ok, :marked} = mark.("t1")
  end

  # F-1011: a post may be stored after one that came later, so `Table.not_ended/5` takes a post for a
  # call's end only when both its row and its arrival are later than the call's.
  describe "a post stored after a later turn's call does not end that call:" do
    test "a Stop still owed as the busy window ends", %{db: db, start: start} do
      intake = start.(pre_tool_use: fn _event -> :pass end, repay: 100)
      held = hold(db)
      assert %{status: 200} = post(intake, body("Stop", %{"prompt_id" => "p1"}))
      assert %{status: 200} = post_as_the_window_ends(intake, held, tool("t2", "p2"))
      assert ["PreToolUse", "Stop"] = events_by_id(db)
      assert ["t2"] = not_ended(db)
    end

    test "the older turn's first post, a call, as the busy window ends", %{db: db, start: start} do
      deadline = scaled(60_000)
      intake = start.(pre_tool_use: fn _event -> :pass end, tool_deadline: deadline, repay: 100)
      held = hold(db)
      old = Task.async(fn -> post(intake, tool("t1", "p1")) end)
      assert {:ok, [{:owed_post, _ref}]} = owed(intake)
      assert %{status: 200} = post_as_the_window_ends(intake, held, tool("t2", "p2"))
      assert %{status: 200} = Task.await(old, scaled(10_000))
      assert ["PreToolUse:s1:t2", "PreToolUse:s1:t1"] = by_id(db, :key)
      assert ["t2", "t1"] = not_ended(db)
    end

    test "the older turn's first post, a call whose deadline came", %{db: db, start: start} do
      # The test sends the deadline and the repay itself.
      opts = [tool_deadline: scaled(60_000), repay: scaled(60_000)]
      intake = start.([pre_tool_use: fn _event -> :pass end] ++ opts)
      held = hold(db)
      old = Task.async(fn -> post(intake, tool("t1", "p1")) end)
      assert {:ok, [{:owed_post, ref}]} = owed(intake)
      new = Task.async(fn -> post(intake, tool("t2", "p2")) end)
      two = fn -> if length(owed_now(intake)) == 2, do: {:ok, 2} end
      assert {:ok, 2} = await(two, scaled(10_000))

      send(intake, {:post_bound, ref})
      assert %{status: 200, resp_body: ""} = Task.await(old, scaled(10_000))
      :ok = Store.let_go(held)
      send(intake, :repay)
      assert %{status: 200} = Task.await(new, scaled(10_000))
      assert ["PreToolUse:s1:t2", "PreToolUse:s1:t1"] = by_id(db, :key)
      assert ["t2", "t1"] = not_ended(db)
    end
  end

  defp tool(id, prompt),
    do: tool(id) |> JSON.decode!() |> Map.put("prompt_id", prompt) |> JSON.encode!()

  # Posts `body` so that it waits in Intake's queue, before the owed writes, as the store is free and
  # the busy window has ended: the repay's timer fires after the window.
  defp post_as_the_window_ends(intake, held, body) do
    :ok = :sys.suspend(intake, scaled(10_000))
    :ok = Store.let_go(held)
    task = Task.async(fn -> post(intake, body) end)

    queued = fn ->
      {:messages, all} = Process.info(intake, :messages)
      if :repay in all and Enum.any?(all, &match?({:"$gen_call", _, _}, &1)), do: {:ok, all}
    end

    assert {:ok, _all} = await(queued, scaled(10_000))
    :ok = :sys.resume(intake, scaled(10_000))
    Task.await(task, scaled(10_000))
  end

  defp events_by_id(db), do: by_id(db, :event)

  # A column of the two rows by id, once both are stored.
  defp by_id(db, column) do
    two = fn -> if length(rows = rows(db)) == 2, do: {:ok, rows} end
    {:ok, rows} = await(two, scaled(10_000))
    rows |> Enum.sort_by(& &1.id) |> Enum.map(&Map.fetch!(&1, column))
  end

  defp not_ended(db) do
    {:ok, table} = Intake.Table.open(db)
    calls = Intake.Table.not_ended(table, "h", "work", "s1", Intake.Table.last_id(table))
    Enum.map(calls, & &1.tool_use_id)
  end

  # One try is a race with Intake's own writes, which take the lock for a moment too.
  defp hold(db) do
    {:ok, held} = await(fn -> Store.hold(db) end, scaled(10_000))
    held
  end

  defp state(intake), do: :sys.get_state(intake, scaled(10_000))

  defp blocks(db) do
    {:ok, table} = Intake.Table.open(db)
    Intake.Table.blocks(table, "h", "work", "s1")
  end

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
