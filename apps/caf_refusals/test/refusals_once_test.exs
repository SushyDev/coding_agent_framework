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
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Acts, Grants, Intake, Mailbox, Refusals, Store}
  alias CodingAgentFramework.Refusals.{Rule, Settings}
  alias CodingAgentFramework.Sessions

  @secret "s3cr3t"
  # A command no rule names: `Refusals.Rule.text/1` refuses it `{:no_narrow_rule, :star}`.
  @star "rm -f build/*.log"

  defmodule Box do
    @moduledoc false
    # A `Mailbox` whose `notify/4` tells the test of every notice and stores it as row 7, and
    # whose `status/3` answers the status the test set, `queued` until it says otherwise. A message
    # is taken back as `Mailbox` does it, by that status.
    def notify({test, _status}, to, text, opts) do
      :now = Keyword.fetch!(opts, :mode)
      send(test, {:notice, to, text, opts[:key]})
      {:ok, {:queued, 7}}
    end

    def status({_test, status}, 7, _opts) do
      case Agent.get(status, & &1) do
        "silent" -> {:unknown, {:timeout, 1}}
        status -> {:ok, %{status: status}}
      end
    end

    def take_back({test, status}, key, _reason, _opts) do
      was = Agent.get_and_update(status, &{&1, if(&1 == "queued", do: "undelivered", else: &1)})
      send(test, {:take_back, key, was})

      case was do
        "silent" -> {:unknown, {:timeout, 1}}
        "sending" -> {:refused, :on_its_way}
        "delivered" -> {:refused, :delivered}
        _ -> {:ok, :taken_back}
      end
    end
  end

  defmodule Lossy do
    @moduledoc false
    # Stands between `Refusals` and `Intake`, and loses the answers that the test names, in order:
    # `{call, :before}`, `Intake` never had the call; `{call, :after}`, `Intake` handled it;
    # `{call, :late}`, it is on its way until the test calls `:arrive`, which hands it on.
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init({intake, losses}), do: {:ok, %{intake: intake, losses: losses}}

    @impl true
    def handle_call(:arrive, _from, s), do: {:reply, GenServer.call(s.intake, s.late), s}

    def handle_call(message, from, %{losses: losses} = s) do
      name = name(message)

      case losses do
        [{^name, moment} | rest] ->
          if moment == :after, do: GenServer.call(s.intake, message)
          s = if moment == :late, do: Map.put(s, :late, message), else: s
          {:reply, {:unknown, :lost}, %{s | losses: rest}}

        _ ->
          send(s.intake, {:"$gen_call", from, message})
          {:noreply, s}
      end
    end

    defp name({:grant, _hold, {:again, _act, _wait}}), do: :again
    defp name({:grant, _hold, action}), do: action
    defp name(message) when is_tuple(message), do: elem(message, 0)
    defp name(message), do: message
  end

  # Tags: `pre_tool_use: false` starts `Intake` with no `PreToolUse` callback; `grant_deadline:`
  # (ms) bounds each armed grant; `grant_wait:` (ms) bounds the message's delivery; `bound:`
  # cuts a held call's input at that many bytes; `tree:` (agent names) gives `Refusals` a real
  # `Mailbox`, whose tree holds those agents, in place of `Box`; `lost:` puts `Lossy` before
  # `Intake`.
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
    iopts = [db: db, host: "h", notify: notify] ++ pre ++ grant
    intake = start_supervised!({Intake, iopts})
    bound = List.wrap(ctx[:bound] && [tool_input_bound: ctx.bound])
    bound = bound ++ List.wrap(ctx[:grant_wait] && [grant_wait: ctx.grant_wait])
    on = [host: "h", db: db, transcripts_db: db, intake_db: db, sessions_db: db]

    mailbox = if ctx[:tree], do: {Mailbox, real_mailbox(ctx.tree, db)}, else: {Box, {me, status}}
    ropts = on ++ bound ++ [acts: acts, mailbox: mailbox]
    via = if ctx[:lost], do: start_supervised!({Lossy, {intake, ctx.lost}}), else: intake
    refusals = start_supervised!({Refusals, [intake: via] ++ ropts})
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
      via: via,
      refusals: refusals,
      status: status,
      work: work,
      iopts: iopts,
      ropts: ropts,
      relay: relay
    }
  end

  # It delivers nothing: a stored message stays as it is.
  defp real_mailbox(tree, db) do
    entries = for name <- tree, do: %{name: name, project: "app", parent: nil}
    grants = Grants.new(fn -> entries end)
    opts = [db: db, grants: grants, stream: nil, sessions_db: db, host: "h"]
    start_supervised!({Mailbox, opts})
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
      Plug.Test.conn(:post, "/hooks/#{c[:account] || "work"}", body)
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

  # `Refusals` has the same cue, and may have answered the hold before the test reads its row.
  defp held(c, tool_use_id) do
    receive do
      %{topic: "intake:h:work"} ->
        {:ok, %{rows: rows}} = Intake.Table.rows(c.idb, "h", "work")

        holds =
          for %{event: "Permission" <> _, data: data} = row <- rows, is_binary(data), do: row

        case Enum.find(holds, &(&1.data =~ tool_use_id)) do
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
    assert {:ok, [%{detail: detail}]} = Acts.rows(c.acts, act: "grant_end")
    assert %{"why" => "not_delivered"} = JSON.decode!(detail)
    assert_received {:take_back, "once:refusal:work:s1:toolu_1", "queued"}
    assert {:refused, :no_grant} = Intake.grant(c.intake, hold, :read)
  end

  # `AllowOnce.tla`'s TakeBack by its key, with the real `Mailbox`: also after a restart, which
  # forgot the message's row.
  @tag tree: ["app-unit"]
  test "the message goes into the running turn, and is taken back before the grant ends", c do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task)["retry"] == true
    assert [%{status: "queued", mode: "now", id: id}] = once_mail(c)

    c = restart(c)
    watched(c, hold)
    due(c, hold)
    assert grant_end(c) == "expired_unused"
    assert [%{id: ^id, status: "undelivered"}] = once_mail(c)
  end

  # Tick's move of the deadline, then Arm: the message is going in as the bound comes.
  test "a message that is going in at the bound keeps the grant, which its delivery arms", c do
    {_task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    Agent.update(c.status, fn _ -> "sending" end)
    due(c, hold)
    assert %{armed: false} = state_of(c.refusals).grants[hold]
    assert_received {:take_back, _, "sending"}
    assert {:ok, %{spent: false}} = Intake.grant(c.intake, hold, :read)

    # Due again, it is taken back at the next look; delivered, it arms the grant.
    deliver(c)
    assert %{armed: true} = state_of(c.refusals).grants[hold]
    assert {:ok, []} = Acts.rows(c.acts, act: "grant_end")
    due(c, hold)
    assert grant_end(c) == "expired_unused"
    assert {:ok, [%{detail: detail}]} = Acts.rows(c.acts, act: "grant_end")
    refute Map.has_key?(JSON.decode!(detail), "why")
  end

  # The take-back finds the message delivered, though its cue has not come: the grant is armed.
  test "a message delivered just before the bound arms the grant in place of its end", c do
    {_task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    Agent.update(c.status, fn _ -> "delivered" end)
    due(c, hold)
    assert %{armed: true} = state_of(c.refusals).grants[hold]
    assert {:ok, []} = Acts.rows(c.acts, act: "grant_end")
  end

  test "a grant spent before its message arrived takes the message back, and ends ran", c do
    {_task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    repeat(c)
    assert grant_end(c) == "ran"
    assert_received {:take_back, "once:refusal:work:s1:toolu_1", "queued"}
  end

  # `AllowOnce.tla`'s NoLateMessage: a message that was going as the grant was spent may be due again.
  test "a grant spent while its message is going in ends once the message went in or is back",
       c do
    {_task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    Agent.update(c.status, fn _ -> "sending" end)
    repeat(c)
    over = fn -> with %{over: true} <- state_of(c.refusals).grants[hold], do: {:ok, :over} end
    assert {:ok, :over} = await(over, scaled(10_000))
    assert {:ok, []} = Acts.rows(c.acts, act: "grant_end")

    Agent.update(c.status, fn _ -> "queued" end)
    Refusals.cue(c.refusals, %{topic: "mailbox", ids: [7]})
    assert grant_end(c) == "ran"
    assert_received {:take_back, _, "queued"}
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

  # F-1020, `AllowOnce.tla`'s Close, TellLast and Write. What the person is told of a call that may
  # not have run: one message to a main session, stored under the grant's own key.
  describe "a call that may not have run" do
    @told "The call of Bash that you allowed once for app-unit may not have run: nobody can " <>
            "tell whether its answer was read. Look at the agent to see whether it did."

    @tag tree: ~w(app-unit app-main)
    test "ends unknown, and the agent, a main session, is asked to push it", c do
      hold = unread_allow(c)
      assert grant_end(c) == "unknown"
      assert [%{to_agent: "app-unit", from_agent: "framework", text: text} = row] = told(c)
      assert row.reply_to == "key:once_unknown:refusal:work:s1:toolu_1"
      assert row.mode == "now"
      assert text =~ "<<#{@told}>>"
      refute text =~ "build"
      assert {:ok, [%{outcome: "unknown", detail: detail}]} = Acts.rows(c.acts, act: "grant_end")
      assert %{"prompt" => "denied:" <> id, "end" => "unknown"} = JSON.decode!(detail)
      assert id == "#{hold}"
    end

    @tag tree: ~w(app-unit app-main)
    test "of a delegate goes to the main session above it", c do
      Sessions.Table.update(c.sdb, c.row, kind: "delegate", parent: "app-main")
      Sessions.Table.declare(c.sdb, "h", "app-main", "app")
      unread_allow(c)
      assert grant_end(c) == "unknown"
      assert [%{to_agent: "app-main", text: text}] = told(c)
      assert text =~ "<<#{@told}>>"
    end

    # Its main session is not in the tree that `Mailbox` checks.
    @tag tree: ~w(app-unit)
    test "that no main session takes is told by the closed prompt alone, and one log line", c do
      Sessions.Table.update(c.sdb, c.row, kind: "delegate", parent: "app-main")

      log =
        capture_log(fn ->
          unread_allow(c)
          assert grant_end(c) == "unknown"
          assert state_of(c.refusals).grants == %{}
        end)

      line =
        "no main session was told that the allow once of refusal:work:s1:toolu_1 ended unknown"

      assert [_] = Regex.scan(~r/#{line}/, log)
      assert told(c) == []
    end

    @tag tree: ~w(app-unit)
    test "is not one whose allow is on its way: the grant waits, and ends ran", c do
      {hold, task} = allow_on_its_way(c)
      watched(c, hold)
      assert {:ok, []} = Acts.rows(c.acts, act: "grant_end")
      true = :erlang.resume_process(task.pid)
      assert %{"decision" => %{"behavior" => "allow"}} = output(task)
      assert grant_end(c) == "ran"
      assert told(c) == []
    end

    @tag tree: ~w(app-unit)
    test "is one whose allow is still on its way at the deadline", c do
      {hold, _task} = allow_on_its_way(c)
      watched(c, hold)
      :sys.replace_state(c.intake, &put_in(&1.grants[hold].deadline, 0), scaled(5_000))
      due(c, hold)
      assert grant_end(c) == "unknown"
      assert [_] = told(c)
    end

    @tag tree: ~w(app-unit)
    test "is one whose ask may not have been read, at its deadline", c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      kill!(unread!(c, "PreToolUse", "toolu_2"))
      due(c, hold)
      assert grant_end(c) == "unknown"
      assert [_] = told(c)
    end
  end

  # `AllowOnce.tla`'s RefusalsRestarts and IntakeRestarts (F-1020).
  describe "after a restart of Refusals" do
    @tag tree: ~w(app-unit)
    test "a grant not used yet is watched to the deadline Intake has", c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      {:ok, before} = Intake.grant(c.intake, hold, :read)
      c = restart(c)
      watched(c, hold)
      assert {:ok, ^before} = Intake.grant(c.intake, hold, :read)
      due(c, hold)
      assert grant_end(c) == "expired_unused"
      assert told(c) == []
    end

    @tag tree: ~w(app-unit)
    test "a grant that Intake ended before the restart ends with the word Intake kept", c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      :ok = stop_supervised(Refusals)
      assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_2", @star))
      assert %{"decision" => _} = output(post(c, "PermissionRequest", "toolu_2", @star))
      ran = fn -> if Intake.grant(c.intake, hold, :end) == {:ok, :ran}, do: {:ok, :ran} end
      assert {:ok, :ran} = await(ran, scaled(10_000))
      c = start_again(c)
      assert grant_end(c) == "ran"
      assert told(c) == []
    end

    @tag tree: ~w(app-unit)
    test "between the notice and the end, there is one notice and one end", c do
      {_hold, task} = allow_on_its_way(c)
      %{refusals: refusals, acts: acts} = c
      :ok = :sys.suspend(acts)
      kill!(task)

      ends = fn ->
        {:messages, messages} = Process.info(acts, :messages)
        if Enum.any?(messages, &match?({:"$gen_call", {^refusals, _}, _}, &1)), do: {:ok, :ends}
      end

      # The end is not written yet, and the notice is stored.
      assert {:ok, :ends} = await(ends, scaled(10_000))
      assert [_] = told(c)
      :ok = :sys.resume(acts)
      assert grant_end(c) == "unknown"
      :ok = stop_supervised(Refusals)
      # As if the restart had come before the end was written.
      {:ok, db} = Acts.Table.open(c.db)
      Store.query(db, "DELETE FROM acts WHERE act = 'grant_end'", [])
      c = start_again(c)
      assert grant_end(c) == "unknown"
      assert [_] = told(c)
      # The next one finds nothing left to end.
      c = restart(c)
      assert state_of(c.refusals).grants == %{}
      assert [_] = told(c)
      assert {:ok, [_]} = Acts.rows(c.acts, act: "grant_end")
    end

    @tag tree: ~w(app-unit)
    test "with Intake, the grant is lost: it ends unknown, and a row that names no hold is passed",
         c do
      {:ok, bad} = Acts.claim(c.acts, "op", "app-unit", "allow:bad", "allow_once")
      {:ok, _} = Acts.answered(c.acts, bad, {:ok, :allowed_once})
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      :ok = stop_supervised(Refusals)
      :ok = stop_supervised(Intake)

      log =
        capture_log(fn ->
          c = start_again(%{c | intake: start_supervised!({Intake, c.iopts})})
          assert grant_end(c) == "unknown"
          assert [%{reply_to: "key:once_unknown:refusal:work:s1:toolu_1"}] = told(c)
        end)

      assert log =~ "allow once act #{bad} names no hold"
    end
  end

  # `AllowOnce.tla`'s Look and FreesUnderWay (F-1020).
  describe "a press whose answer Refusals did not hear" do
    @tag tree: ~w(app-unit), lost: [answer: :late]
    test "and that gave nothing frees its key: it is refused when it arrives, the next press counts",
         c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:unknown, {:retry, :lost}} = allow_once(c, hold)
      assert settled(c) == "not_verified"
      assert ends(c) == []
      assert {:refused, {:void, _act}} = GenServer.call(c.via, :arrive)

      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      repeat(c)
      assert grant_end(c) == "ran"
      assert told(c) == []
    end

    @tag tree: ~w(app-unit), lost: [answer: :before, void: :before]
    test "is settled at the next intake cue, and until then a press is refused `press_again`",
         c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:unknown, {:retry, :lost}} = allow_once(c, hold)
      asked = fn -> if state_of(c.via).losses == [], do: {:ok, :asked} end
      assert {:ok, :asked} = await(asked, scaled(10_000))

      for choice <- [:allow, :allow_once, {:deny, "No."}] do
        pressed = Refusals.decide_held(c.refusals, "op", "app-unit", hold, choice)
        assert pressed == {:refused, :press_again}
      end

      Refusals.cue(c.refusals, %{topic: "intake:h:work", ids: [hold]})
      assert settled(c) == "not_verified"
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
    end

    @tag tree: ~w(app-unit), lost: [answer: :after]
    test "and that gave the grant is watched, with no message sent for it", c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:unknown, {:retry, :lost}} = allow_once(c, hold)
      assert output(task)["retry"] == true
      assert settled(c) == "verified"
      assert mail(c) == []
      repeat(c)
      assert grant_end(c) == "ran"
      assert told(c) == []
    end

    # The answer is still under way as the next `Refusals` starts.
    @tag tree: ~w(app-unit)
    test "since it was restarted is watched, once Intake handled the answer", c do
      {task, hold} = deny(c, "toolu_1", @star)
      %{refusals: refusals, intake: intake} = c
      :ok = :sys.suspend(intake)
      press = Task.async(fn -> allow_once(c, hold) end)

      asked = fn ->
        {:messages, messages} = Process.info(intake, :messages)
        if Enum.any?(messages, &match?({:"$gen_call", {^refusals, _}, _}, &1)), do: {:ok, :asked}
      end

      assert {:ok, :asked} = await(asked, scaled(10_000))
      c = restart(c)
      assert {:unknown, {:exit, _}} = Task.await(press, scaled(5_000))
      :ok = :sys.resume(intake)
      assert output(task)["retry"] == true
      assert settled(c) == "verified"
      repeat(c)
      assert grant_end(c) == "ran"
    end

    @tag tree: ~w(app-unit)
    test "since it was cut before it was sent frees its key at the next start", c do
      {task, hold} = deny(c, "toolu_1", @star)
      c = cut(c, hold)
      assert settled(c) == "not_verified"
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      repeat(c)
      assert grant_end(c) == "ran"
    end

    @tag tree: ~w(app-unit)
    test "of a hold that is over has no end and tells nobody", c do
      {task, hold} = deny(c, "toolu_1", @star)
      kill!(task)
      c = cut(c, hold)
      assert settled(c) == "not_verified"
      assert state_of(c.refusals).grants == %{}
      assert ends(c) == []
      assert told(c) == []
    end

    @tag tree: ~w(app-unit), lost: [answer: :after, void: :before]
    test "and whose grant Intake lost in a restart ends unknown, with one notice", c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:unknown, {:retry, :lost}} = allow_once(c, hold)
      assert output(task)["retry"] == true
      :ok = stop_supervised(Refusals)
      :ok = stop_supervised(Intake)
      c = start_again(%{c | intake: start_supervised!({Intake, c.iopts})})
      assert grant_end(c) == "unknown"
      assert settled(c) == "verified"
      assert [%{reply_to: "key:once_unknown:refusal:work:s1:toolu_1"}] = told(c)
    end
  end

  # `AllowOnce.tla`'s Unheard and EndGivesUp (F-1020's new-4).
  describe "an end that Intake did not answer" do
    @tag tree: ~w(app-unit), lost: [end: :after]
    test "is asked again, and the card says the word that Intake kept", c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      due(c, hold)
      assert %{until: _} = state_of(c.refusals).grants[hold]
      assert state_of(c.via).losses == []
      assert ends(c) == []
      due(c, hold)
      assert grant_end(c) == "expired_unused"
      assert told(c) == []
    end

    # Two asks, and no third.
    @tag grant_deadline: 1, lost: [end: :after, end: :after, end: :after]
    test "is unknown once the last ask before the backstop is not answered", c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      deliver(c)
      assert grant_end(c) == "unknown"
      assert state_of(c.via).losses == [end: :after]
    end
  end

  # F-1078, `AllowOnce.tla`'s Again.
  describe "a call allowed once again" do
    test "after its grant ended unused runs once, on a new grant with its own message", c do
      hold = unused(c)
      assert {:ok, :allowed_once} = again(c)
      assert_receive {:notice, "app-unit", text, "once:refusal:work:s1:toolu_1:2"}
      assert text =~ "allowed once: repeat the exact call now"
      # Given twice, it is one grant.
      assert {:refused, :grant_open} = again(c)
      deliver(c)
      repeat(c)
      assert ["expired_unused", "ran"] = words(c, 2)
      assert output(post(c, "PreToolUse", "toolu_4", @star)) == ""
      assert {:refused, {:grant_ended, "ran"}} = again(c)

      # The first grant's end, which the closed prompt shows, is as it was.
      assert [%{detail: first, state: "grant:refusal:work:s1:toolu_1"}, %{detail: second}] =
               ends(c)

      assert %{"end" => "expired_unused", "prompt" => "denied:" <> _} = JSON.decode!(first)
      refute Map.has_key?(JSON.decode!(second), "prompt")
      assert {:refused, :no_grant} = Intake.grant(c.intake, hold, :read)
    end

    # The old call was asked under the first grant, and its menu is still up.
    test "is not run by the old call's request until a call is asked under the new grant", c do
      {task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert output(task)["retry"] == true
      deliver(c)
      assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_8", @star))
      due(c, hold)
      assert grant_end(c) == "expired_unused"
      assert {:ok, :allowed_once} = again(c)

      old = post(c, "PermissionRequest", "toolu_8", @star)
      held = held(c, "toolu_8")
      assert {:ok, %{spent: false}} = Intake.grant(c.intake, hold, :read)
      assert {:ok, :sent} = Intake.answer(c.intake, held, {:deny, "No."})
      assert %{"decision" => %{"behavior" => "deny"}} = output(old)
      repeat(c)
      assert ["expired_unused", "ran"] = words(c, 2)
    end

    test "is refused while its grant is open, when it ran, and with no allow once before", c do
      assert {:refused, :not_allowed_once} = again(c)
      {_task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      assert {:refused, :grant_open} = again(c)
      repeat(c)
      assert grant_end(c) == "ran"
      assert {:refused, {:grant_ended, "ran"}} = again(c)
      assert {:refused, :not_allowed_once} = again(c, "app-other")
    end

    test "is refused in a new session, and for a call that was denied", c do
      unused(c)
      Sessions.Table.update(c.sdb, c.row, session_id: "s2")
      assert {:refused, :ended} = again(c)
      Sessions.Table.update(c.sdb, c.row, session_id: "s1")
      {_task, hold} = deny(c, "toolu_5", @star)
      deny = {:deny, "No."}
      assert {:ok, :denied} = Refusals.decide_held(c.refusals, "op", "app-unit", hold, deny)
      assert {:refused, {:already_claimed, "op"}} = again(c, "app-unit", "toolu_5")
      assert {:refused, :no_call} = Intake.grant(c.intake, hold, {:again, 99, 1_000})
    end

    @tag tree: ~w(app-unit)
    test "after a restart of both is given, and one more restart watches it", c do
      hold = unused(c)
      :ok = stop_supervised(Refusals)
      :ok = stop_supervised(Intake)
      c = start_again(%{c | intake: start_supervised!({Intake, c.iopts})})
      assert {:ok, :allowed_once} = again(c)
      c = restart(c)
      watched(c, hold)
      repeat(c)
      assert ["expired_unused", "ran"] = words(c, 2)
      assert {:refused, {:grant_ended, "ran"}} = again(c)
    end

    # `AllowOnce.tla`'s AgainUnderWay: the press comes to Intake after its grant was given up.
    @tag tree: ~w(app-unit), lost: [again: :late]
    test "whose press was lost gives nothing when it arrives, and can be pressed again", c do
      hold = unused(c)
      assert {:unknown, {:retry, :lost}} = again(c)
      assert ["expired_unused", "expired_unused"] = words(c, 2)
      assert settled(c) == "unknown"
      assert {:refused, {:void, _act}} = GenServer.call(c.via, :arrive)
      assert {:refused, :no_grant} = Intake.grant(c.intake, hold, :read)
      assert {:ok, :allowed_once} = again(c)
      repeat(c)
      assert ["expired_unused", "expired_unused", "ran"] = words(c, 3)
    end

    # `AllowOnce.tla`'s AgainReasks: the grant was given, and only its answer was lost.
    @tag tree: ~w(app-unit), lost: [again: :after]
    test "whose answer was lost is watched, and runs once", c do
      hold = unused(c)
      assert {:unknown, {:retry, :lost}} = again(c)
      watched(c, hold)
      assert settled(c) == "verified"
      repeat(c)
      assert ["expired_unused", "ran"] = words(c, 2)
    end
  end

  # F-1078, `AllowOnce.tla`'s SessionEnds and Moves.
  describe "a grant and its session" do
    for {how, fields} <- [replaced: [session_id: "s2"], ended: [status: "ended"]] do
      test "ends with it once it is #{how}, its message taken back", c do
        {_task, hold} = deny(c, "toolu_1", @star)
        assert {:ok, :allowed_once} = allow_once(c, hold)
        Sessions.Table.update(c.sdb, c.row, unquote(fields))
        Refusals.cue(c.refusals, %{topic: "sessions:h", ids: [c.row]})
        assert grant_end(c) == "expired_unused"
        assert [%{detail: detail}] = ends(c)
        assert %{"why" => "session_ended"} = JSON.decode!(detail)
        assert_received {:take_back, _, "queued"}
        assert output(post(c, "PreToolUse", "toolu_2", @star)) == ""
      end
    end

    test "goes on over a resume and a move to another account, and runs the call there", c do
      {_task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)

      for fields <- [[status: "stopped"], [account: "spare"], [status: "running"]] do
        Sessions.Table.update(c.sdb, c.row, fields)
        Refusals.cue(c.refusals, %{topic: "sessions:h", ids: [c.row]})
      end

      assert %{armed: false} = grant = state_of(c.refusals).grants[hold]
      refute Map.has_key?(grant, :over)
      repeat(Map.put(c, :account, "spare"))
      assert grant_end(c) == "ran"
    end

    @tag tree: ~w(app-unit)
    test "that was replaced while Refusals was down ends at its start", c do
      {_task, hold} = deny(c, "toolu_1", @star)
      assert {:ok, :allowed_once} = allow_once(c, hold)
      :ok = stop_supervised(Refusals)
      Sessions.Table.update(c.sdb, c.row, session_id: "s2")
      c = start_again(c)
      assert grant_end(c) == "expired_unused"
      assert [%{detail: detail}] = ends(c)
      assert %{"why" => "session_ended"} = JSON.decode!(detail)
    end
  end

  # F-1078, `AllowOnce.tla`'s Mute.
  test "a grant whose Mailbox never answers keeps its deadline, and ends there by name", c do
    {_task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    Agent.update(c.status, fn _ -> "silent" end)
    {:ok, before} = Intake.grant(c.intake, hold, :read)
    due(c, hold)
    assert %{armed: false} = state_of(c.refusals).grants[hold]
    assert {:ok, ^before} = Intake.grant(c.intake, hold, :read)

    :sys.replace_state(c.intake, &put_in(&1.grants[hold].deadline, 0), scaled(5_000))
    due(c, hold)
    assert grant_end(c) == "expired_unused"
    assert [%{detail: detail}] = ends(c)
    assert %{"why" => "mailbox_silent"} = JSON.decode!(detail)
    assert output(post(c, "PreToolUse", "toolu_2", @star)) == ""
  end

  # An allow once of `toolu_1` that nobody used, and that ended.
  defp unused(c) do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task)["retry"] == true
    due(c, hold)
    assert grant_end(c) == "expired_unused"
    hold
  end

  defp again(c, agent \\ "app-unit", call \\ "toolu_1"),
    do: Refusals.allow_action(c.refusals, "op", agent, "refusal:work:s1:" <> call, once: true)

  # How each grant ended, once `n` have.
  defp words(c, n) do
    ended = fn -> if length(ends(c)) >= n, do: {:ok, ends(c)} end
    assert {:ok, ends} = await(ended, scaled(10_000))
    for %{detail: detail} <- ends, do: JSON.decode!(detail)["end"]
  end

  # An act that `Refusals` claimed and ended before it sent the answer, then its restart.
  defp cut(c, hold) do
    :ok = stop_supervised(Refusals)
    refusal = "refusal:work:s1:toolu_1"
    detail = %{refusal_id: refusal, hold: hold, tool: "Bash"}
    state = "allow:" <> refusal
    {:ok, _} = Acts.claim(c.acts, "op", "app-unit", state, "allow_once", detail: detail)
    start_again(c)
  end

  # The outcome of the newest allow once, once `Refusals` settled it.
  defp settled(c) do
    outcome = fn ->
      {:ok, rows} = Acts.rows(c.acts, act: "allow_once")
      with %{outcome: "" <> outcome} <- Enum.max_by(rows, & &1.id), do: {:ok, outcome}
    end

    {:ok, outcome} = await(outcome, scaled(10_000))
    outcome
  end

  defp ends(c) do
    {:ok, rows} = Acts.rows(c.acts, act: "grant_end")
    rows
  end

  # The allowed call, made again and run.
  defp repeat(c) do
    assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_2", @star))

    assert %{"decision" => %{"behavior" => "allow"}} =
             output(post(c, "PermissionRequest", "toolu_2", @star))
  end

  # `Refusals` handled the cue or the act, and watches the grant to its deadline.
  defp watched(c, hold) do
    watched = fn ->
      with %{armed: true, tool: "Bash"} <- state_of(c.refusals).grants[hold], do: {:ok, :watched}
    end

    assert {:ok, :watched} = await(watched, scaled(10_000))
  end

  # The grant's own timer comes, with no wait for it.
  defp due(c, hold), do: send(c.refusals, {:grant, hold, state_of(c.refusals).grants[hold].ref})

  # What `Mailbox` stored for a person to be told.
  defp told(c), do: for(%{kind: "notify"} = row <- mail(c), do: row)

  defp once_mail(c), do: for(%{reply_to: "key:once:" <> _} = row <- mail(c), do: row)

  defp mail(c) do
    {:ok, db} = Mailbox.Table.open(c.db)
    Mailbox.Table.rows(db)
  end

  defp restart(c) do
    :ok = stop_supervised(Refusals)
    start_again(c)
  end

  defp start_again(c) do
    refusals = start_supervised!({Refusals, [intake: c.intake] ++ c.ropts})
    Agent.update(c.relay, fn _ -> refusals end)
    %{c | refusals: refusals}
  end

  # The allowed call's request, its process ended with the `allow` unread: the denial's hold.
  defp unread_allow(c) do
    {hold, task} = allow_on_its_way(c)
    kill!(task)
    hold
  end

  defp allow_on_its_way(c) do
    {task, hold} = deny(c, "toolu_1", @star)
    assert {:ok, :allowed_once} = allow_once(c, hold)
    assert output(task)["retry"] == true
    assert %{"permissionDecision" => "ask"} = output(post(c, "PreToolUse", "toolu_2", @star))
    {hold, unread!(c, "PermissionRequest", "toolu_2")}
  end

  # The post of the allowed call, its process stopped with the answer unread.
  defp unread!(c, event, id) do
    :ok = :sys.suspend(c.intake)
    %{pid: pid} = task = post(c, event, id, @star)

    asked = fn ->
      {:messages, messages} = Process.info(c.intake, :messages)
      if Enum.any?(messages, &match?({:"$gen_call", {^pid, _}, _}, &1)), do: {:ok, :asked}
    end

    assert {:ok, :asked} = await(asked, scaled(10_000))
    true = :erlang.suspend_process(pid)
    :ok = :sys.resume(c.intake)
    held = &match?({_, %{pid: ^pid, deciding: true}}, &1)
    out = fn -> if Enum.any?(state_of(c.intake).holds, held), do: {:ok, :out} end
    assert {:ok, :out} = await(out, scaled(10_000))
    task
  end

  # Ends the process of a request, as a web server's ends with its connection.
  defp kill!(task) do
    Process.unlink(task.pid)
    mon = Process.monitor(task.pid)
    Process.exit(task.pid, :kill)
    assert_receive {:DOWN, ^mon, :process, _, :killed}, scaled(5_000)
  end
end
