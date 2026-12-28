defmodule CodingAgentFramework.RefusalsOnceTest do
  @moduledoc """
  The operator's allow once of a held classifier's denial (F-660, `BlockedCall.tla`'s
  `AllowOnce`, `GrantAsk`, `GrantSpend` and `GrantExpire`) over its real sources: a real
  `Intake`, which holds each hook post as Claude Code sends it, real `Acts`, the agent rows
  `Sessions` keeps, and the test's own git checkout. The test plays Claude Code's posts: the
  denial, then the retried call's `PreToolUse` and `PermissionRequest`, as F-659 measured them
  on 2.1.322 in an interactive auto mode session. Each step waits on an announced event: an
  intake cue or the hook's response.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Acts, Intake, Refusals}
  alias CodingAgentFramework.Refusals.{Rule, Settings}
  alias CodingAgentFramework.Sessions

  @secret "s3cr3t"
  # A command no rule names: `Refusals.Rule.text/1` refuses it `{:no_narrow_rule, :star}`.
  @star "rm -f build/*.log"

  defmodule Box do
    @moduledoc false
    # A `Mailbox` whose `notify/4` tells the test of every notice and stores it as row 7, and
    # whose `status/3` answers the status the test set, `queued` until it says otherwise.
    def notify({test, _status}, to, text, opts) do
      send(test, {:notice, to, text, opts[:key]})
      {:ok, {:queued, 7}}
    end

    def status({_test, status}, 7, _opts), do: {:ok, %{status: Agent.get(status, & &1)}}
  end

  # Tags: `pre_tool_use: false` starts `Intake` with no `PreToolUse` callback; `grant_deadline:`
  # (ms) bounds each armed grant; `grant_wait:` (ms) bounds the message's delivery; `bound:`
  # cuts a held call's input at that many bytes.
  setup ctx do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    me = self()
    db = Path.join(dir, "caf.db")
    {:ok, sdb} = Sessions.Table.open(db)
    {:ok, idb} = Intake.Table.open(db)
    {:ok, relay} = Agent.start_link(fn -> nil end)
    {:ok, status} = Agent.start_link(fn -> "queued" end)

    notify = fn cue ->
      send(me, cue)
      if refusals = Agent.get(relay, & &1), do: Refusals.cue(refusals, cue)
    end

    acts =
      start_supervised!({Acts, db: db, start_id: "s1", host: "h", instance: "o", notify: notify})

    # The app's callback passes every call, as a callback with nothing to say does.
    pre = if ctx[:pre_tool_use] == false, do: [], else: [pre_tool_use: fn _ -> :pass end]
    grant = List.wrap(ctx[:grant_deadline] && [grant_deadline: ctx.grant_deadline])
    intake = start_supervised!({Intake, [db: db, host: "h", notify: notify] ++ pre ++ grant})
    bound = List.wrap(ctx[:bound] && [tool_input_bound: ctx.bound])
    bound = bound ++ List.wrap(ctx[:grant_wait] && [grant_wait: ctx.grant_wait])
    on = [host: "h", db: db, transcripts_db: db, intake_db: db, sessions_db: db]

    refusals =
      start_supervised!(
        {Refusals, on ++ bound ++ [acts: acts, intake: intake, mailbox: {Box, {me, status}}]}
      )

    Agent.update(relay, fn _ -> refusals end)
    work = Path.join(dir, "work")
    {_, 0} = System.cmd("git", ["init", "-q", work])
    id = Sessions.Table.declare(sdb, "h", "app-unit", "app")

    Sessions.Table.update(sdb, id,
      account: "work",
      session_id: "s1",
      status: "running",
      cwd: work
    )

    %{
      db: db,
      idb: idb,
      sdb: sdb,
      row: id,
      acts: acts,
      intake: intake,
      refusals: refusals,
      status: status,
      work: work
    }
  end

  # Mailbox settles the allow once's message delivered and cues it, as the agent read it.
  # `Refusals.allowed/1` after the cue returns once the cue was handled: both go from this
  # process, so they arrive in order.
  defp deliver(c) do
    Agent.update(c.status, fn _ -> "delivered" end)
    Refusals.cue(c.refusals, %{topic: "mailbox", ids: [7]})
    {:ok, _} = Refusals.allowed(c.refusals)
  end

  # How the grant ended, once `Refusals` wrote it: the `grant_end` fact's `end`, read on each
  # cue of `Acts`.
  defp grant_end(c) do
    case Acts.rows(c.acts, act: "grant_end") do
      {:ok, [%{detail: detail}]} ->
        JSON.decode!(detail)["end"]

      {:ok, []} ->
        receive do
          %{topic: "acts:" <> _} -> grant_end(c)
        after
          scaled(10_000) -> flunk("no grant_end")
        end
    end
  end

  # One hook post of the session `s1` for a `Bash` call of `command`, as Claude Code sends it:
  # answers the task that waits on the hook's response.
  defp post(c, event, tool_use_id, command, more \\ %{}) do
    body =
      JSON.encode!(
        Map.merge(
          %{
            "hook_event_name" => event,
            "session_id" => "s1",
            "tool_use_id" => tool_use_id,
            "tool_name" => "Bash",
            "tool_input" => %{"command" => command}
          },
          more
        )
      )

    Task.async(fn ->
      Plug.Test.conn(:post, "/hooks/work", body)
      |> Plug.Conn.put_req_header("x-caf-secret", @secret)
      |> Intake.Plug.call(Intake.Plug.init(intake: c.intake, secret: @secret))
    end)
  end

  # The classifier's denial, held: the task and the held row's id.
  defp deny(c, tool_use_id, command, more \\ %{}) do
    reason = %{"reason" => "It deletes files the task did not name."}
    task = post(c, "PermissionDenied", tool_use_id, command, Map.merge(reason, more))
    {task, held(c, tool_use_id)}
  end

  defp held(c, tool_use_id) do
    receive do
      %{topic: "intake:h:work"} ->
        case Enum.find(Intake.Table.waiting(c.idb, "h"), &(&1.data =~ tool_use_id)) do
          %{id: id} -> id
          nil -> held(c, tool_use_id)
        end
    after
      scaled(10_000) -> flunk("no hold of #{tool_use_id}")
    end
  end

  # The hook's response, which Claude Code reads: the decoded body, or "" for none.
  defp output(task) do
    case Task.await(task, scaled(15_000)).resp_body do
      "" -> ""
      body -> JSON.decode!(body)["hookSpecificOutput"]
    end
  end

  defp allow_once(c, hold),
    do: Refusals.decide_held(c.refusals, "op", "app-unit", hold, :allow_once)

  # F-995. That the main agent's own repeat takes nothing of this grant is `Intake`'s, in
  # `intake_once_request_test.exs`.
  test "allow once of a subagent's call retries it, and tells the main agent whose it was", c do
    sub = %{"agent_id" => "a1"}
    {task, hold} = deny(c, "toolu_1", @star, sub)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    # The hook's answer goes to the call that waits, the subagent's.
    assert output(task) == %{"hookEventName" => "PermissionDenied", "retry" => true}

    assert_receive {:notice, "app-unit", text, "once:refusal:work:s1:toolu_1"}
    assert text =~ "call of your subagent a1 once"
    assert text =~ "Do not make this call yourself"
    deliver(c)

    # The subagent repeats it, by itself or because the main agent passed the word on.
    assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_2", @star, sub))

    assert %{"decision" => %{"behavior" => "allow"}} =
             output(post(c, "PermissionRequest", "toolu_2", @star, sub))

    assert grant_end(c) == "ran"

    # Asked again after a late relay: the grant is spent, so the call is checked as usual.
    assert output(post(c, "PreToolUse", "toolu_3", @star, sub)) == ""
  end

  test "allow once retries a call no rule names, asks its PreToolUse and allows its request, once",
       c do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task) == %{"hookEventName" => "PermissionDenied", "retry" => true}

    # F-691: the agent is told to repeat the call, which the message names.
    assert_receive {:notice, "app-unit", text, "once:refusal:work:s1:toolu_1"}
    assert text =~ "allowed once: repeat the exact call now"
    assert text =~ @star
    deliver(c)

    # The call made again: its PreToolUse is asked, which sends it to the permission prompt in
    # place of the classifier, and its PermissionRequest is allowed.
    assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_2", @star))

    assert output(post(c, "PermissionRequest", "toolu_2", @star)) == %{
             "hookEventName" => "PermissionRequest",
             "decision" => %{"behavior" => "allow"}
           }

    # The grant ended as `ran`, which the closed prompt shows.
    assert grant_end(c) == "ran"
    assert {:refused, :no_grant} = Intake.grant(c.intake, hold, :read)

    # No rule was written, or listed.
    refute File.exists?(Settings.path(c.work))
    assert {:ok, []} = Refusals.allowed(c.refusals)

    # The same call a third time finds no grant: its PreToolUse goes as the app's callback said
    # (a pass, so the classifier checks it again), and a request of it is held for a person.
    assert output(post(c, "PreToolUse", "toolu_3", @star)) == ""
    request = post(c, "PermissionRequest", "toolu_3", @star)
    third = held(c, "toolu_3")
    assert {:ok, :sent} = Intake.answer(c.intake, third, {:deny, "No."})
    assert %{"decision" => %{"behavior" => "deny"}} = output(request)

    # The call was decided once: its hold is answered, and its key, which an allow of its
    # refusal row claims too, is taken.
    assert {:refused, :not_held} = allow_once(c, hold)
    assert {:ok, [%{outcome: "verified", actor: "op"}]} = Acts.rows(c.acts, act: "allow_once")
    key = "allow:refusal:work:s1:toolu_1"
    assert {:refused, {:already_claimed, "op"}} = Acts.claim(c.acts, "op", "app-unit", key, "x")
  end

  test "a grant asked for one call is not given to another call of the same input", c do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task)["retry"] == true
    assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_2", @star))
    # A second identical call while the first waits on its request: the classifier's.
    assert output(post(c, "PreToolUse", "toolu_3", @star)) == ""
    allowed = %{"behavior" => "allow"}
    assert %{"decision" => ^allowed} = output(post(c, "PermissionRequest", "toolu_2", @star))
  end

  test "a different call is still denied, and the grant waits for the allowed one", c do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task)["retry"] == true
    deliver(c)

    # Another command, and the same command with one more flag, meet the classifier.
    assert output(post(c, "PreToolUse", "toolu_2", "rm -f dist/*.log")) == ""
    assert output(post(c, "PreToolUse", "toolu_3", @star <> " -v")) == ""
    assert {:ok, %{spent: false}} = Intake.grant(c.intake, hold, :read)

    assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_4", @star))
    allowed = %{"behavior" => "allow"}
    assert %{"decision" => ^allowed} = output(post(c, "PermissionRequest", "toolu_4", @star))
    assert grant_end(c) == "ran"
  end

  # `Intake` drops a grant one window after its end, and then nobody knows how it ended. So with a
  # short real window a slow host reads `unknown` (F-919). The test sends the timer's message.
  test "a grant not spent in its window ends expired_unused, and the call meets the classifier",
       c do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task)["retry"] == true
    assert %{armed: false, ref: undelivered} = state_of(c.refusals).grants[hold]
    deliver(c)
    assert %{armed: true, ref: window} = state_of(c.refusals).grants[hold]
    assert window != undelivered

    # No repeat: the window passes, and Refusals ends the grant. The delivery bound's own timer,
    # which the delivery replaced, ends nothing.
    send(c.refusals, {:grant, hold, undelivered})
    assert %{armed: true} = state_of(c.refusals).grants[hold]

    log =
      capture_log(fn ->
        send(c.refusals, {:grant, hold, window})
        assert grant_end(c) == "expired_unused"
        # The line is written after the fact, in the same step.
        state_of(c.refusals)
      end)

    assert log =~
             ~r/allow once of refusal:work:\S+:toolu_1 ended expired_unused, \d+ ms after its message/

    assert output(post(c, "PreToolUse", "toolu_2", @star)) == ""
    assert state_of(c.intake).grants == %{}
    refute File.exists?(Settings.path(c.work))
  end

  @tag grant_wait: 50
  test "a message not delivered by its bound ends the grant expired_unused", c do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task)["retry"] == true

    assert grant_end(c) == "expired_unused"
    assert {:refused, :no_grant} = Intake.grant(c.intake, hold, :read)
  end

  # The agent is mid-turn when the operator presses: it reads the message late. The window is
  # counted from the delivery, not the press.
  @tag grant_deadline: 60_000, grant_wait: 600_000
  test "allowed while the agent is mid-turn, the window starts at delivery", c do
    {task, hold} = deny(c, "toolu_1", @star)
    pressed = System.os_time(:millisecond)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task)["retry"] == true

    # Undelivered, the deadline is the backstop: the delivery bound and one window.
    assert {:ok, %{spent: false, deadline: backstop}} = Intake.grant(c.intake, hold, :read)
    assert backstop >= pressed + 660_000

    delivered = System.os_time(:millisecond)
    deliver(c)
    assert {:ok, %{spent: false, deadline: deadline}} = Intake.grant(c.intake, hold, :read)
    assert deadline >= delivered + 60_000
    assert deadline <= System.os_time(:millisecond) + 60_000

    assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_2", @star))
    allowed = %{"behavior" => "allow"}
    assert %{"decision" => ^allowed} = output(post(c, "PermissionRequest", "toolu_2", @star))
    assert grant_end(c) == "ran"
  end

  # Allow once refuses a cut input (`Rule.once/1`), as the allow does, so the hold is deny-only
  # (F-665) and the framework denies it before any press; allow once finds nothing held.
  @tag bound: 16
  test "a call whose input was cut is not allowed once: it is denied at once", c do
    assert Rule.once(%{tool_name: "Bash", tool_input: "{}", tool_input_cut: true}) ==
             {:refused, :input_cut}

    {task, hold} = deny(c, "toolu_1", @star)
    assert output(task)["retry"] == false
    assert_receive {:notice, "app-unit", text, "deny:refusal:work:s1:toolu_1"}, scaled(10_000)
    assert text =~ "its input is too long to show whole"
    assert {:refused, :not_held} = allow_once(c, hold)
    assert {:ok, []} = Acts.rows(c.acts, act: "allow_once")
  end

  @tag pre_tool_use: false
  test "with no PreToolUse held, allow once is refused and its claim freed", c do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:refused, :pre_tool_use_not_held} = allow_once(c, hold)
    assert {:ok, [%{outcome: "not_verified"}]} = Acts.rows(c.acts, act: "allow_once")

    assert {:ok, :denied} =
             Refusals.decide_held(c.refusals, "op", "app-unit", hold, {:deny, "No."})

    assert output(task)["retry"] == false
  end

  # A delegate's call an allow can answer stays held, and allow once is refused for it. Its
  # call no rule names has neither, so the framework denies it at once (F-665).
  test "a delegate's headless session is not allowed once: it reads a hook's ask as a deny", c do
    Sessions.Table.update(c.sdb, c.row, role: "delegate")
    {task, hold} = deny(c, "toolu_1", "ls")
    assert {:refused, :headless} = allow_once(c, hold)

    assert {:ok, :denied} =
             Refusals.decide_held(c.refusals, "op", "app-unit", hold, {:deny, "No."})

    assert output(task)["retry"] == false

    {star_task, star} = deny(c, "toolu_2", @star)
    assert output(star_task)["retry"] == false
    assert_receive {:notice, "app-unit", text, "deny:refusal:work:s1:toolu_2"}, scaled(10_000)
    assert text =~ "no exact rule names it (star)"
    assert {:refused, :not_held} = allow_once(c, star)
  end
end
