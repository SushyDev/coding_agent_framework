defmodule CodingAgentFramework.IntakeSteerTest do
  @moduledoc """
  `steer:` (F-458, `model/tla/Delivery.tla`'s SteerTake, SteerSettle and SteerPutBack) with
  stand-ins for `Mailbox`'s take and settle: which answers take steer rows, with what room,
  and how each end of the hold settles them. `MailboxSteerTest` runs them against `Mailbox`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup

  alias CodingAgentFramework.Intake

  setup {CodingAgentFramework.IntakeSetup, :intake}

  defp agent, do: [agent: fn "work", _session -> "builder-1" end]

  # A take that tells the test each ask and answers `take`, by default row 1 for session s1;
  # a settle that tells the test what it settled.
  defp steer(me, take \\ &taken/1) do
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

  defp call(id, extra \\ %{}) do
    fields = %{"tool_use_id" => id, "tool_name" => "Bash", "tool_input" => %{}}
    body("PreToolUse", Map.merge(fields, extra))
  end

  defp output(conn) do
    assert conn.status == 200
    JSON.decode!(conn.resp_body)["hookSpecificOutput"]
  end

  test "a pass or an allow carries the rows within the room left, and its write settles them",
       %{start: start} do
    answers = %{"t1" => {:allow, additional_context: "Ten chars."}, "t2" => :pass}
    intake = start.([pre_tool_use: &answers[&1.tool_use_id], steer: steer(self())] ++ agent())

    assert %{"permissionDecision" => "allow", "additionalContext" => "Ten chars.\n\nStop."} =
             output(post(intake, call("t1")))

    assert_receive {:take, %{agent: "builder-1", session_id: "s1", room: 9_988} = ask}, 5_000
    assert is_integer(ask.until) and ask.timeout > 0
    assert_receive {:settle, [1], :delivered}, 5_000

    # A pass carries the text and leaves the decision to Claude Code.
    assert %{"additionalContext" => "Stop."} = pass = output(post(intake, call("t2")))
    refute Map.has_key?(pass, "permissionDecision")
    assert_receive {:take, %{room: 10_000}}, 5_000
    assert_receive {:settle, [1], :delivered}, 5_000

    # Another session: nothing to take, so the pass stays empty, and nothing settles.
    other = Map.merge(%{"session_id" => "s2"}, %{"tool_use_id" => "t3", "tool_name" => "Bash"})
    assert %{status: 200, resp_body: ""} = post(intake, body("PreToolUse", other))
    assert_receive {:take, %{session_id: "s2"}}, 5_000
    refute_received {:settle, _, _}
  end

  test "an ask, a deny, a subagent's call and an answer out of shape take nothing",
       %{db: db, start: start} do
    answers = %{
      "t1" => :ask,
      "t2" => {:deny, "not here", additional_context: "Ten chars."},
      "t3" => :allow,
      "t4" => {:allow, nope: 1}
    }

    intake = start.([pre_tool_use: &answers[&1.tool_use_id], steer: steer(self())] ++ agent())

    assert %{"permissionDecision" => "ask"} = ask = output(post(intake, call("t1")))
    refute Map.has_key?(ask, "additionalContext")

    assert %{"permissionDecisionReason" => "not here", "additionalContext" => "Ten chars."} =
             output(post(intake, call("t2")))

    # A subagent's tool call names it; its context would go to the subagent.
    assert %{"permissionDecision" => "allow"} =
             sub = output(post(intake, call("t3", %{"agent_id" => "a1"})))

    refute Map.has_key?(sub, "additionalContext")
    assert %{status: 200, resp_body: ""} = post(intake, call("t4"))
    :sys.get_state(intake)
    refute_received {:take, _}
    assert [_, _, _, %{hold: "passed", problem: ~s(["bad_answer","nope"])}] = rows(db)
  end

  test "a take that raises or does not answer ok is the row's problem, and the answer goes",
       %{db: db, start: start} do
    take = fn
      %{session_id: "s1"} -> raise "down"
      _ask -> {:unknown, {:timeout, 1}}
    end

    intake = start.([pre_tool_use: fn _ -> :allow end, steer: steer(self(), take)] ++ agent())
    assert %{"permissionDecision" => "allow"} = output(post(intake, call("t1")))
    other = %{"session_id" => "s2", "tool_use_id" => "t2", "tool_name" => "Bash"}
    assert %{"permissionDecision" => "allow"} = output(post(intake, body("PreToolUse", other)))
    :sys.get_state(intake)

    assert [%{hold: "answered", problem: raised}, %{hold: "answered", problem: unknown}] =
             rows(db)

    assert raised == ~s(["steer",["raised","Elixir.RuntimeError"]])
    assert unknown == ~s(["steer",["unknown",["timeout",1]]])
    refute_received {:settle, _, _}
  end

  # SteerPutBack: the take answered after the hold's deadline released the request, so
  # nothing of its rows was written.
  test "an answer that comes after the deadline puts its rows back", %{db: db, start: start} do
    me = self()
    intake = start.([steer: steer(me, waiting_take(me)), tool_deadline: 1_000] ++ agent())
    task = Task.async(fn -> post(intake, call("t1")) end)
    assert_receive {:taking, taker}, 5_000
    assert %{status: 200, resp_body: ""} = Task.await(task)
    assert [%{hold: "expired"}] = rows(db)

    send(taker, :go)
    assert_receive {:settle, [1], :put_back}, 5_000
  end

  # SteerPutBack: a drain passes the request while the take runs; its answer finds no hold.
  test "a drain while the take runs puts its rows back", %{start: start} do
    me = self()
    intake = start.([steer: steer(me, waiting_take(me))] ++ agent())

    spawn_link(fn ->
      {:ok, {:held, id, ref, _wait}} = Intake.post(intake, "work", call("t1"))

      receive do
        {^ref, :drain} -> Intake.drained(intake, id, ref)
      end
    end)

    assert_receive {:taking, taker}, 5_000
    assert {:ok, %{passed: 1, lost: 0}} = Intake.drain(intake)
    send(taker, :go)
    assert_receive {:settle, [1], :put_back}, 5_000
  end

  # SteerPlugGone: the plug ends after the decision came, before it said it was written. The
  # answer may have gone in, so its rows are unknown, never put back.
  test "a plug that ends before its write is confirmed leaves its rows unknown",
       %{db: db, start: start} do
    me = self()
    intake = start.([steer: steer(me)] ++ agent())

    spawn(fn ->
      {:ok, {:held, _id, ref, _wait}} = Intake.post(intake, "work", call("t1"))

      receive do
        {^ref, {:decision, response}} -> send(me, {:decided, response})
      end
    end)

    assert_receive {:decided, response}, 5_000
    assert JSON.decode!(response)["hookSpecificOutput"]["additionalContext"] == "Stop."
    assert_receive {:settle, [1], :unknown}, 5_000
    assert [%{hold: "unknown"}] = rows(db)
  end
end
