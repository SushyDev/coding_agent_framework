defmodule CodingAgentFramework.IntakeToolContextTest do
  @moduledoc """
  `tool_context:` (F-458, `model/tla/Delivery.tla`'s ToolContextTake, ToolContextSettle and
  ToolContextPutBack) on a held `PostToolUse`, with stand-ins for `Mailbox`'s take and settle: which answers take `now`
  rows, with what room, and how each end of the hold settles them. `MailboxNowTest` runs them
  against `Mailbox`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost, only: [scaled: 1, state_of: 1]

  alias CodingAgentFramework.Intake

  setup {CodingAgentFramework.IntakeSetup, :intake}

  defp agent, do: [agent: fn "work", _session -> "builder-1" end]

  # A take that tells the test each ask and answers `take`, by default row 1 for session s1;
  # a settle that tells the test what it settled.
  defp tool_context(me, take \\ &taken/1) do
    %{
      take: fn ask ->
        send(me, {:take, ask})
        take.(ask)
      end,
      settle: fn ids, outcome -> send(me, {:settle, ids, outcome}) end
    }
  end

  defp taken(%{session_id: "s1"}), do: {:ok, %{text: "Stop.", ids: [1]}}
  defp taken(_ask), do: {:ok, :none}

  # A take that tells the test it runs, then waits for the test's word before it answers.
  defp waiting_take(me) do
    fn _ask ->
      send(me, {:taking, self()})

      receive do
        :go -> {:ok, %{text: "Stop.", ids: [1]}}
      end
    end
  end

  # A PostToolUse of a Bash call that ran: `now` rows go with its answer (F-458).
  defp call(id, extra \\ %{}) do
    response = %{"stdout" => "ran", "stderr" => "", "interrupted" => false, "isImage" => false}
    fields = %{"tool_use_id" => id, "tool_name" => "Bash", "tool_input" => %{}}
    body("PostToolUse", fields |> Map.put("tool_response", response) |> Map.merge(extra))
  end

  defp output(conn) do
    assert conn.status == 200
    JSON.decode!(conn.resp_body)["hookSpecificOutput"]
  end

  test "a pass, a context or a replacement carries the rows within the room left, and its write settles them",
       %{start: start} do
    out = %{"stdout" => "new", "stderr" => "", "interrupted" => false, "isImage" => false}
    answers = %{"t1" => {:context, "Ten chars."}, "t2" => :pass, "t4" => {:replace, out}}

    intake =
      start.(
        [post_tool_use: &answers[&1.tool_use_id], tool_context: tool_context(self())] ++ agent()
      )

    assert %{"hookEventName" => "PostToolUse", "additionalContext" => "Ten chars.\n\nStop."} =
             output(post(intake, call("t1")))

    assert_receive {:take, %{agent: "builder-1", session_id: "s1", room: 9_988} = ask},
                   scaled(5_000)

    assert is_integer(ask.until) and ask.timeout > 0
    assert_receive {:settle, [1], :delivered}, scaled(5_000)

    # A pass carries the text alone: the tool's output stays as it ran.
    assert %{"additionalContext" => "Stop."} = pass = output(post(intake, call("t2")))
    refute Map.has_key?(pass, "updatedToolOutput")
    assert_receive {:take, %{room: 10_000}}, scaled(5_000)
    assert_receive {:settle, [1], :delivered}, scaled(5_000)

    # A replacement keeps its output and carries the text beside it.
    assert %{"updatedToolOutput" => ^out, "additionalContext" => "Stop."} =
             output(post(intake, call("t4")))

    assert_receive {:settle, [1], :delivered}, scaled(5_000)

    # Another session: nothing to take, so the pass stays empty, and nothing settles.
    assert %{status: 200, resp_body: ""} = post(intake, call("t3", %{"session_id" => "s2"}))
    assert_receive {:take, %{session_id: "s2"}}, scaled(5_000)
    refute_received {:settle, _, _}
  end

  test "a subagent's call, an answer out of shape and a PreToolUse take nothing",
       %{db: db, start: start} do
    answers = %{"t1" => :pass, "t2" => {:replace, "a string"}}

    intake =
      start.(
        [post_tool_use: &answers[&1.tool_use_id], tool_context: tool_context(self())] ++ agent()
      )

    # A subagent's tool call names it; its context would go to the subagent.
    assert %{status: 200, resp_body: ""} = post(intake, call("t1", %{"agent_id" => "a1"}))
    assert %{status: 200, resp_body: ""} = post(intake, call("t2"))

    # With `tool_context:` alone a PreToolUse is not held: the take is the PostToolUse's.
    pre = %{"tool_use_id" => "t3", "tool_name" => "Bash", "tool_input" => %{}}
    assert %{status: 200, resp_body: ""} = post(intake, body("PreToolUse", pre))
    state_of(intake)
    refute_received {:take, _}
    assert [_, %{hold: "passed", problem: ~s(["bad_answer","replace"])}] = rows(db)
  end

  test "a take that raises or does not answer ok is the row's problem, and the answer goes",
       %{db: db, start: start} do
    take = fn
      %{session_id: "s1"} -> raise "down"
      _ask -> {:unknown, {:timeout, 1}}
    end

    note = fn _ -> {:context, "Note."} end
    intake = start.([post_tool_use: note, tool_context: tool_context(self(), take)] ++ agent())
    assert %{"additionalContext" => "Note."} = output(post(intake, call("t1")))
    other = call("t2", %{"session_id" => "s2"})
    assert %{"additionalContext" => "Note."} = output(post(intake, other))
    state_of(intake)

    assert [%{hold: "answered", problem: raised}, %{hold: "answered", problem: unknown}] =
             rows(db)

    assert raised == ~s(["tool_context",["raised","Elixir.RuntimeError"]])
    assert unknown == ~s(["tool_context",["unknown",["timeout",1]]])
    refute_received {:settle, _, _}
  end

  # ToolContextPutBack: the take answered after the hold's deadline released the request, so
  # nothing of its rows was written.
  test "an answer that comes after the deadline puts its rows back", %{db: db, start: start} do
    me = self()

    intake =
      start.([tool_context: tool_context(me, waiting_take(me)), tool_deadline: 1_000] ++ agent())

    task = Task.async(fn -> post(intake, call("t1")) end)
    assert_receive {:taking, taker}, scaled(5_000)
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(5_000))
    assert [%{hold: "expired"}] = rows(intake, db)

    send(taker, :go)
    assert_receive {:settle, [1], :put_back}, scaled(5_000)
  end

  # HostNow.tla, rule 4: whoever gave the rows calls them unknown some time past the deadline.
  test "an Intake that comes to an answer past the hold's deadline hands no text on",
       %{db: db, start: start} do
    me = self()
    context = tool_context(me, waiting_take(me))
    intake = start.([tool_context: context, tool_deadline: 1_000] ++ agent())
    task = Task.async(fn -> post(intake, call("t1")) end)
    assert_receive {:taking, taker}, scaled(5_000)
    [%{deadline: deadline}] = rows(db)

    # The answer is in its mailbox before the deadline's own message, and it reads both late.
    :sys.suspend(intake)
    mon = Process.monitor(taker)
    send(taker, :go)
    assert_receive {:DOWN, ^mon, :process, _, _}, scaled(5_000)
    Process.send_after(me, :past, max(deadline - System.os_time(:millisecond), 0) + 5)
    assert_receive :past, scaled(5_000)
    :sys.resume(intake)

    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(5_000))
    assert_receive {:settle, [1], :put_back}, scaled(5_000)
    assert [%{hold: "expired"}] = rows(intake, db)
  end

  test "with waits? a call is held only while it answers true", %{db: db, start: start} do
    waiting = :atomics.new(1, [])
    context = Map.put(tool_context(self()), :waits?, fn -> :atomics.get(waiting, 1) > 0 end)
    intake = start.([tool_context: context] ++ agent())

    assert %{status: 200, resp_body: ""} = post(intake, call("t1"))
    state_of(intake)
    refute_received {:take, _}
    assert [%{hold: nil}] = rows(db)

    :atomics.put(waiting, 1, 1)
    # A subagent's call names it, and takes nothing though a row waits.
    assert %{status: 200, resp_body: ""} = post(intake, call("t2", %{"agent_id" => "a1"}))
    refute_received {:take, _}
    assert %{"additionalContext" => "Stop."} = output(post(intake, call("t3")))
    assert_receive {:settle, [1], :delivered}, scaled(5_000)
  end

  # ToolContextPutBack: a drain passes the request while the take runs; its answer finds no hold.
  test "a drain while the take runs puts its rows back", %{start: start} do
    me = self()
    intake = start.([tool_context: tool_context(me, waiting_take(me))] ++ agent())

    spawn_link(fn ->
      {:ok, {:held, id, ref, _wait}} = Intake.post(intake, "work", call("t1"))

      receive do
        {^ref, :drain} -> Intake.drained(intake, id, ref)
      end
    end)

    assert_receive {:taking, taker}, scaled(5_000)
    assert {:ok, %{passed: 1, lost: 0}} = Intake.drain(intake)
    send(taker, :go)
    assert_receive {:settle, [1], :put_back}, scaled(5_000)
  end

  # ToolContextPlugGone: the plug ends after the decision came, before it said it was written. The
  # answer may have gone in, so its rows are unknown, never put back.
  test "a plug that ends before its write is confirmed leaves its rows unknown",
       %{db: db, start: start} do
    me = self()
    intake = start.([tool_context: tool_context(me)] ++ agent())

    spawn(fn ->
      {:ok, {:held, _id, ref, _wait}} = Intake.post(intake, "work", call("t1"))

      receive do
        {^ref, {:decision, response}} -> send(me, {:decided, response})
      end
    end)

    assert_receive {:decided, response}, scaled(5_000)
    assert JSON.decode!(response)["hookSpecificOutput"]["additionalContext"] == "Stop."
    assert_receive {:settle, [1], :unknown}, scaled(5_000)
    assert [%{hold: "unknown"}] = rows(intake, db)
  end
end
