defmodule CodingAgentFramework.DelegatesInteractiveStartTest do
  @moduledoc """
  Its starts, its limits and dialogs, and the stops of one with no report.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  @subject_idle_bound 60_000

  alias CodingAgentFramework.DelegatesInteractiveSetup
  alias CodingAgentFramework.{Accounts, Delegates, Intake, Mailbox}
  alias CodingAgentFramework.ScreenStandIn
  alias CodingAgentFramework.{Sessions, SessionsSetup, Tmux, Transcripts}
  alias CodingAgentFramework.Delegates.{Table, Turn}
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Sessions.Turn, as: SessionsTurn

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

  # F-454, `Delegate.tla`'s StopUnreported: the brief's turn ended with no reply text, so the
  # delegate has no report and never will by that turn. Its parent's stop ends it, its row
  # `finished` with report `unreported`, instead of refusing `{:report, "none"}` for ever.
  test "a parent's stop ends an interactive delegate idle with no report", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert :ok = Delegates.fix_check(:end, state)

    # The session file reads idle, but no later turn has closed the brief's: its reply may
    # still come, so the stop is refused as before. A refusal means it still runs (F-461).
    assert {:refused, {:report, "none", %{why: "reply"}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    # Its work went on in a later turn (a message, a run's notice), which closed the brief's
    # with no reply. Now the stop ends it.
    lines(path, [user("Is it green?"), reply("m1", "Green.")])
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)

    assert {:ok, _} =
             await(fn -> if Agents.free?(Agents.get(ctx.agents, name)), do: {:ok, 1} end)

    # F-461: a second stop answers that it is already stopped, and writes nothing.
    assert_already_stopped(ctx, id, name)

    # Its process gone, a cue reads the row again: it is not resumed, and stays as it ended.
    cue_read(ctx)
    state_of(ctx.delegates)
    assert %{status: "finished", report: "unreported", resumes: 0} = Table.get(ctx.dtable, id)

    # Its agent row ends, so it no longer holds its parent's place under the cap.
    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Agents.ended?(Agents.get(ctx.agents, name)), do: {:ok, true}
      end)

    # F-461: a stop after it ended is answered the same way.
    assert_already_stopped(ctx, id, name)
  end

  # F-622, `Delegate.tla`'s EndedStays: a settle serves a stop between two of its rows (F-344),
  # and the stop of a delegate with no report writes its row `finished` there. The settle then
  # walked the row as it read it at its start, `running`; its process gone, it read as killed,
  # and the delegate its parent had ended was resumed. Here two starts a restart cut come first
  # in the walk: the stop is served after the first, and the second's step is held until the
  # stop has answered and the process is gone.
  test "a parent's stop served within a settle is not resumed by that settle", ctx do
    standin = start_supervised!({DelegatesInteractiveSetup.HeldCut, {ctx.mailbox, self()}})
    :ok = stop_supervised(Delegates)
    opts = Keyword.merge(ctx.dopts, mailbox: standin, start_id: "now")
    child = Supervisor.child_spec({Delegates, opts}, id: :held_cut, restart: :temporary)
    ctx = Map.put(ctx, :delegates, start_supervised!(child))

    for name <- ["cut-1", "cut-2"] do
      start = %{host: "test", name: name, branch: "unit/" <> name, model: "opus"}

      start =
        Map.merge(start, %{
          brief_uuid: CodingAgentFramework.Stream.uuid(),
          # An hour past the test's clock, which moves only when the test moves it: the deadline
          # never comes. A deadline past the 2^32 - 1 ms a timer takes stopped the new process
          # whenever its first settle read these rows.
          deadline: ctx.dopts[:clock].() + 3_600_000,
          start_id: "then"
        })

      Table.starting(ctx.dtable, start)
    end

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text), user("Is it green?"), reply("m1", "Green.")])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert :ok = Delegates.fix_check(:end, state)

    # The cue first, then the stop, so the stop waits in the settle's queue.
    :ok = DelegatesInteractiveSetup.HeldCut.arm(standin, "cut-2")
    :ok = :sys.suspend(ctx.delegates)
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    {:ok, _} = await(fn -> queued(ctx.delegates, 1) end)
    stop = Task.async(fn -> Delegates.fix(ctx.delegates, "main", name, :end, state) end)
    {:ok, _} = await(fn -> queued(ctx.delegates, 2) end)
    :ok = :sys.resume(ctx.delegates)

    assert_receive {:holding, "cut-2"}, scaled(10_000)
    assert {:ok, {:stopped, :unreported}} = Task.await(stop, scaled(60_000))
    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)

    assert {:ok, _} =
             await(fn -> if Agents.free?(Agents.get(ctx.agents, name)), do: {:ok, 1} end)

    # The settle walks the delegate's row next, its process gone: it is not resumed.
    :ok = DelegatesInteractiveSetup.HeldCut.release(standin)
    state_of(ctx.delegates)
    assert %{status: "finished", report: "unreported", resumes: 0} = Table.get(ctx.dtable, id)
    assert Agents.free?(Agents.get(ctx.agents, name))
    assert {:ok, [^text]} = {:ok, ScreenStandIn.prompts(ctx.dir)}
  end

  # F-627, `Delegate.tla`'s IdleToldRunning: the idle pass after the walk serves a stop between
  # two of its rows (F-360), and the stop of a delegate with no report writes its row `finished`
  # there while its process still runs idle. The pass stepped the row as it read it at its
  # start, `running`, and told the parent that its ended delegate was idle with no report.
  # Here the pass is held at an earlier delegate's row until the stop is queued, and the stop's
  # end of the process is held until the pass is done.
  test "a parent's stop served within the idle pass is not told idle by that pass", ctx do
    alias DelegatesInteractiveSetup.Hold
    mailbox = start_supervised!({Hold, {ctx.mailbox, self()}}, id: :hold_mailbox)
    sessions = start_supervised!({Hold, {ctx.dopts[:sessions], self()}}, id: :hold_sessions)
    :ok = stop_supervised(Delegates)
    projects = %{"app" => %{ctx.dopts[:projects]["app"] | cap: 2}}

    held = [
      mailbox: mailbox,
      sessions: sessions,
      idle_bound: @subject_idle_bound,
      projects: projects
    ]

    child =
      Supervisor.child_spec({Delegates, Keyword.merge(ctx.dopts, held)},
        id: :held,
        restart: :temporary
      )

    delegates = start_supervised!(child)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")

    # The first only idles; the second's brief turn was closed by a prompt's, with no report.
    [first, last] =
      for {branch, later} <- [
            {"unit/one", []},
            {"unit/two", [user("Green?"), reply("m1", "Yes.")]}
          ] do
        assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
                 Delegates.start_delegate(delegates, "main", "app", branch, "opus", "Look.",
                   interactive: true
                 )

        text = "Look.\n\n[delivery #{u}]"
        {:ok, _} = await(fn -> if text in ScreenStandIn.prompts(ctx.dir), do: {:ok, text} end)
        {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
        lines(path, [user(text) | later])
        {:ok, _} = await(fn -> delivered_among(ctx, u) end)
        %{id: id, name: name}
      end

    {:ok, _} =
      await(fn ->
        cue_read(ctx, delegates)
        idle = state_of(delegates).idle
        if idle[first.id] && idle[last.id], do: {:ok, idle}
      end)

    {:ok, state} = Delegates.fix_state(delegates, "main", last.name)
    assert :ok = Delegates.fix_check(:end, state)

    # Past the idle bound, the pass reaches the first row and is held there.
    {one, two} = {first.name, last.name}
    :ok = Hold.arm(mailbox, &match?({:open_to, ^one, _}, &1))
    Agent.update(ctx.clock, &(&1 + 60_000))
    Delegates.cue(delegates, %{topic: "transcripts:test:work"})
    assert_receive {:holding, {:open_to, ^one, _}}, scaled(10_000)

    # The stop waits in the pass's queue; served after the first row, its end is held.
    :ok = Hold.arm(sessions, &match?({{:stop, ^two, _, _, _, _, _}, _}, &1))
    stop = Task.async(fn -> Delegates.fix(delegates, "main", two, :end, state) end)
    {:ok, _} = await(fn -> queued_stop(delegates, two) end)
    :ok = Hold.release(mailbox)
    assert_receive {:holding, {{:stop, ^two, _, _, _, _, _}, _}}, scaled(10_000)

    # The pass steps the second row with its process still idle: it was ended, so no notice.
    state_of(delegates)
    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, last.id)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    told = for %{from_agent: "framework", kind: "msg", text: text} <- rows, do: text
    assert Enum.any?(told, &(&1 =~ "Delegate #{one} is idle with no report"))
    refute Enum.any?(told, &(&1 =~ "Delegate #{two} is idle"))

    :ok = Hold.release(sessions)
    assert {:ok, {:stopped, :unreported}} = Task.await(stop, scaled(60_000))
  end

  defp queued_stop(pid, name) do
    {:messages, messages} = Process.info(pid, :messages)

    if Enum.any?(messages, &match?({:"$gen_call", _, {:fix, _, ^name, :end, _, _}}, &1)),
      do: {:ok, name}
  end

  defp queued(pid, n) do
    with {:message_queue_len, len} when len >= n <- Process.info(pid, :message_queue_len),
         do: {:ok, len}
  end

  # F-516, `StopClaim.tla`'s ForcedStops and StopChecks: the brief's turn holds no reply and no
  # later turn closed it, so the delegate may never report. A parent's stop is still refused
  # report `none`; the operator's forced stop ends it, its row `finished` and `unreported`.
  test "the operator's forced stop ends an interactive delegate with report none", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:refused, {:report, "none", %{why: "reply"}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert :ok = Delegates.fix_check({:end, :force}, state)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, {:end, :force}, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)

    # Its process gone, it is not resumed, and its agent row ends: its place under the cap is
    # free.
    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Agents.ended?(Agents.get(ctx.agents, name)), do: {:ok, true}
      end)

    assert %{status: "finished", report: "unreported", resumes: 0} = Table.get(ctx.dtable, id)
  end

  # F-503b, fact 1 (`Stall.tla`'s Stop at an unreadable screen): a delegate with no report
  # whose screen no fixture matches cannot be told idle, so its brief's turn is never closed
  # and the stop was refused `{:report, "none"}` for hours. Its parent's stop now ends it; its
  # branch and worktree stay.
  test "a parent's stop ends a delegate with no report whose screen is unreadable", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    cwd = Agents.get(ctx.agents, name).cwd
    {:ok, path} = Transcripts.path(dir, cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    # Ctrl-G makes the stand-in draw its garbled pane, which no fixture matches.
    {:ok, panes} = Tmux.list_panes(ctx.server)
    %{pane: pane} = Enum.find(panes, &match?(%{tag: ^name}, &1))
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, name, {:keys, ["C-g"]})

    {:ok, _} =
      await(fn ->
        case Tmux.capture(ctx.server, pane, name) do
          {:ok, %{text: screen}} -> if screen =~ "Background shell command", do: {:ok, screen}
          _ -> nil
        end
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
    assert File.dir?(cwd)
    assert {_, 0} = System.cmd("git", ["-C", cwd, "rev-parse", "--verify", "unit/one"])
  end

  # F-180: a builder waiting on a startup dialog that nothing answers is `dialog` by its turn,
  # never idle with no report, past its idle bound too: no session file exists while the dialog
  # is shown, and its row is the evidence. (The prompt and its parent's one notice are
  # `Prompts`', F-179.)
  test "an interactive delegate on a dialog is `dialog`, never idle with no report", ctx do
    Process.exit(ctx.delegates, :kill)
    # A Sessions whose app answers no dialog, so a person must: a start's menu (F-203) after
    # the trust dialog, which the operator's rule presses in the worktree (F-286; the imports
    # dialog too, F-313).
    asking =
      Supervisor.child_spec({Sessions, ctx.opts ++ [inlet: ctx.dopts[:inlet]]}, id: :asking)

    sessions = start_supervised!(asking)

    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust, :menu])

    launch = Keyword.put(ctx.dopts[:launch], :claude, claude)

    opts =
      Keyword.merge(ctx.dopts,
        sessions: sessions,
        idle_bound: @subject_idle_bound,
        launch: launch
      )

    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)

    started =
      Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Look.",
        interactive: true
      )

    # The start answers unknown while the dialog waits, and the delegate row stays starting: its
    # turn has not begun, so nothing reads it idle.
    assert started == {:unknown, {:dialog, :start_menu}}

    {:ok, %{name: name} = row} =
      await(fn ->
        case Agents.read_tree(ctx.agents) do
          [%{name: name}] ->
            with %{status: "dialog"} = row <- Agents.get(ctx.agents, name), do: {:ok, row}

          _ ->
            :none
        end
      end)

    assert SessionsTurn.of(row, %{files: [], waiter: false, now: 0}) == :dialog

    # Past the bound, nothing tells the parent it is idle.
    for _ <- 1..2 do
      cue_read(ctx, delegates)
      state_of(delegates)
      Agent.update(ctx.clock, &(&1 + 60_000))
    end

    Delegates.cue(delegates, %{topic: "registry:test:work"})
    assert state_of(delegates).idle == %{}
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    refute Enum.any?(rows, &(&1.text =~ "idle with no report"))
    assert ScreenStandIn.prompts(ctx.dir) == []
    assert Agents.get(ctx.agents, name).status == "dialog"
    assert [%{status: "starting", report: "none"}] = Table.latest(ctx.dtable, "test")
  end

  # A brief longer than a launch carries goes as a pointer to its file in the due directory
  # (F-155); a Mailbox with no home has nowhere to write it, so the start is refused and
  # nothing starts.
  test "a brief longer than a launch carries, with no home for its file, starts nothing", ctx do
    long = String.duplicate("a", 600_000)

    assert {:refused, {:launch, {:refused, {:too_long, :no_home}}}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", long,
               interactive: true
             )

    assert [%{status: "refused"}] = Table.latest(ctx.dtable, "test")
    assert ScreenStandIn.prompts(ctx.dir) == []
  end

  # Limit.tla's Report and Deliver for an interactive delegate (F-187's new-2): a turn whose
  # transcript ends with the limit's line is neither a finish nor a kill, its process gone or
  # not; the healer's word is its word to go on (`go_on/5`), its resume by launch with the word
  # as its prompt, not counted, and its report the reply of the word's turn.
  test "an interactive delegate's limit is no kill; its word resumes it, and its reply reports",
       ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)

    hit = %{
      "type" => "assistant",
      "uuid" => "a-limit",
      "isApiErrorMessage" => true,
      "apiError" => "usage_limit_reached",
      "quotaLimits" => %{"status" => "rejected", "resetsAt" => 1_800_000_000},
      "message" => %{"id" => "m0", "stop_reason" => "stop_sequence", "content" => []}
    }

    lines(path, [user(text), hit])
    # The process ends at its limit (a person's exit, say): no kill, no report.
    settled!(ctx, name)
    assert {:ok, :stopped} = Sessions.stop(ctx.dopts[:sessions], name, press: @press)

    for _ <- 1..3, do: cue_until(ctx, id, fn _ -> true end)
    assert %{status: "running", resumes: 0, report: "none"} = Table.get(ctx.dtable, id)
    assert length(ScreenStandIn.prompts(ctx.dir)) == 1

    key = "limit:#{name}:1800000000"
    w = Turn.word_uuid(key)
    assert {:ok, %{session_id: ^sid}} = Delegates.go_on(ctx.delegates, name, "Go on.", key)
    word = "Go on.\n\n[delivery #{w}]"

    assert {:ok, prompts} =
             await(fn ->
               if length(ScreenStandIn.prompts(ctx.dir)) == 2,
                 do: {:ok, ScreenStandIn.prompts(ctx.dir)}
             end)

    assert word in prompts

    lines(path, [user(word), reply("m1", "Done after the limit.")])

    assert {:ok, %{text: "Done after the limit.", resumes: 0, resume_uuid: ^w}} =
             cue_until(ctx, id, &(&1.status == "finished"))

    # The resume's row, launched into the same session, settles by its line too (F-282).
    assert {:ok, %{status: "delivered", via: "launch"}} = settled(ctx, w)
  end

  # Limit.tla's Hold (F-415): an interactive delegate whose report was taken keeps its session,
  # and a later turn of it stops at a limit. Its word to go on before a move is stored, as a
  # notice under the limit's key, once: the row stays finished, its report and its turn as they
  # were. At the reset a live session takes it; a gone one is not resumed for it.
  test "a finished interactive delegate's later turn at a limit takes its word, once", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text), reply("m1", "Done.")])
    assert {:ok, finished} = cue_until(ctx, id, &(&1.status == "finished"))

    hit = %{
      "type" => "assistant",
      "uuid" => "a-limit",
      "isApiErrorMessage" => true,
      "apiError" => "usage_limit_reached",
      "quotaLimits" => %{"status" => "rejected", "resetsAt" => 1_800_000_000},
      "message" => %{"id" => "m2", "stop_reason" => "stop_sequence", "content" => []}
    }

    lines(path, [user("One more thing."), hit])
    Transcripts.read(ctx.dopts[:transcripts])
    key = "limit:#{name}:1800000000"

    assert {:ok, :stored} = Delegates.go_on(ctx.delegates, name, "Go on.", key, resume: false)
    assert {:ok, :live} = Delegates.go_on(ctx.delegates, name, "Go on.", key)

    # Its report goes to its parent as any report does; the word moves no turn to it.
    assert %{status: "finished", text: "Done.", resume_uuid: resume_uuid} =
             Table.get(ctx.dtable, id)

    assert resume_uuid == finished.resume_uuid

    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    under = "key:" <> key

    assert [%{kind: "notice", to_agent: ^name, reply_to: ^under}] =
             Enum.filter(rows, &(&1.text == "Go on."))

    assert {:ok, :stopped} = Sessions.stop(ctx.dopts[:sessions], name, press: @press)
    assert {:refused, {:finished, :gone}} = Delegates.go_on(ctx.delegates, name, "Go on.", key)
  end

  # F-927: a start right after a stop is refused until the settle's step that ends the stopped
  # session. That settle's reads for all its rows come first, and the start is not served between
  # them. Here the first of them is held until the start is asked.
  test "a start right after a stop is served once the stopped session has ended", ctx do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    assert {:ok, row} = cue_until(ctx, id, &(&1.report == "taken"))
    %{name: name, brief_uuid: u} = row
    assert {:ok, %{status: "delivered"}} = settled(ctx, u)
    parent_takes(ctx, u)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    reader = GenServer.whereis(ctx.dopts[:transcripts])
    :ok = :sys.suspend(reader)
    on_exit(fn -> if Process.alive?(reader), do: :sys.resume(reader) end)
    assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
    {:ok, _} = await(fn -> if asked(ctx, reader) > 0, do: {:ok, :held} end)

    again =
      Task.async(fn ->
        Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Again.",
          interactive: true
        )
      end)

    {:ok, _} = await(fn -> queued(ctx.delegates, 1) end)
    :ok = :sys.resume(reader)
    assert {:ok, %{id: two, name: ^name}} = Task.await(again, scaled(60_000))
    assert two != id
  end

  # F-282: a branch's second delegate, started once its first is stopped. Its agent row named the
  # first's session, whose transcript is long by then, when its brief was marked; its start
  # made a new session, whose first line is the brief's. The brief settles delivered by it, and
  # the parent's stop is not refused for a row still open.
  test "a branch's second interactive delegate has its brief settled, and its stop goes", ctx do
    start = fn brief ->
      Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", brief,
        interactive: true
      )
    end

    assert {:ok, %{id: one, name: name, brief_uuid: u1, session_id: sid1}} = start.("First.")
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    cwd = Agents.get(ctx.agents, name).cwd
    {:ok, path1} = Transcripts.path(dir, cwd, sid1)
    pad = %{"type" => "summary", "summary" => String.duplicate("x", 4_000)}
    lines(path1, [user("First.\n\n[delivery #{u1}]"), reply("m1", "Done.")])
    lines(path1, List.duplicate(pad, 50))
    assert {:ok, %{report: "taken"}} = cue_until(ctx, one, &(&1.report == "taken"))
    assert {:ok, %{status: "delivered"}} = settled(ctx, u1)
    parent_takes(ctx, u1)

    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert {:ok, %{id: two, name: ^name, brief_uuid: u2, session_id: sid2}} = start.("Again.")
    assert two != one and sid2 != sid1
    {:ok, path2} = Transcripts.path(dir, cwd, sid2)
    lines(path2, [user("Again.\n\n[delivery #{u2}]"), reply("m2", "Done again.")])

    assert {:ok, %{report: "taken", text: "Done again."}} =
             cue_until(ctx, two, &(&1.report == "taken"))

    assert {:ok, %{status: "delivered"}} = settled(ctx, u2)
    parent_takes(ctx, u2)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
  end

  # F-513, StopClaim.tla's InteractiveStops: a finished delegate whose report was taken still
  # gets writes, such as a hook's row or a relayed notice. Its parent's stop, claimed before
  # them, is not refused moved: an interactive stop compares its state without the offset.
  test "a stop of a finished interactive delegate goes though its log grew since the claim",
       ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user("Go.\n\n[delivery #{u}]"), reply("m1", "Done.")])
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, &(&1.report == "taken"))
    assert {:ok, %{status: "delivered"}} = settled(ctx, u)
    parent_takes(ctx, u)

    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert %{status: "finished", report: "taken", held: [], moving: false} = state

    lines(path, [%{"type" => "system", "subtype" => "away_summary", "content" => "Idle."}])
    body = %{"hook_event_name" => "Notification", "session_id" => sid, "message" => "Idle."}
    assert {:ok, :stored} = Intake.post(ctx.intake, "work", JSON.encode!(body))

    {:ok, now} = Delegates.fix_state(ctx.delegates, "main", name)
    assert now.offset > state.offset
    assert Map.delete(now, :offset) == Map.delete(state, :offset)

    assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
  end

  # F-284, Delivery.tla's MarkLost: the Mailbox makes the brief's mark later than the start's
  # call waits for it (a loaded host). The start is refused, and starts nothing; the mark is
  # undone and the brief ended before its answer, so the branch's next start goes, its own brief
  # its prompt.
  test "a start whose mark outlived its call leaves no row sending, and starts again", ctx do
    {delegates, mtable} = slow_mark(ctx, 6_000)

    start = fn brief ->
      Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", brief,
        interactive: true
      )
    end

    assert {:refused, {:launch, {:unknown, {:timeout, 5_000}}}} = start.("First.")
    assert [%{status: "refused", name: name, brief_uuid: u1}] = Table.rows(ctx.dtable, "test")
    assert Agents.get(ctx.agents, name) == nil
    assert %{status: "ended"} = Mailbox.Table.by_uuid(mtable, u1)
    assert ScreenStandIn.argvs(ctx.dir) == []

    assert {:ok, %{name: ^name, brief_uuid: u2, session_id: sid}} = start.("Again.")
    assert is_binary(sid)
    text = "Again.\n\n[delivery #{u2}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    assert %{status: "ended"} = Mailbox.Table.by_uuid(mtable, u1)
  end

  # F-284: a brief left queued to a name no process of which runs (an earlier start's, made due
  # again by a restart after that start was refused) is ended by the name's next start, which
  # carries its own brief, never the old one.
  test "a new start ends an earlier start's brief left queued, and carries its own", ctx do
    name = Turn.name(ctx.dopts[:projects]["app"], "unit/one")
    old = CodingAgentFramework.Stream.uuid()
    {:ok, {:queued, id}} = Mailbox.brief(ctx.mailbox, "main", name, "Stale.", old)
    Mailbox.cue(ctx.mailbox, %{topic: "sessions", ids: []})
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))

    # The cue's pass reads in a task, so its mark comes after the cast, not with the next call.
    assert {:ok, %{status: "queued"}} =
             await(fn ->
               case Mailbox.Table.get(mtable, id) do
                 %{attempt: "no_delivery"} = row -> {:ok, row}
                 _ -> nil
               end
             end)

    assert {:ok, %{name: ^name, brief_uuid: u}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    assert %{status: "ended"} = Mailbox.Table.get(mtable, id)
  end

  # A start whose own work outlives its caller's bound goes on, and its brief follows it: the
  # caller is answered unknown, the start runs, and its brief settles delivered by its line.
  test "a start that outlives its caller's bound runs, and its brief settles by its line", ctx do
    assert {:unknown, {:timeout, 1}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true,
               timeout: 1
             )

    assert {:ok, [%{id: id, brief_uuid: u}]} =
             await(
               fn ->
                 with [%{status: "running"}] = rows <- Table.rows(ctx.dtable, "test"),
                      do: {:ok, rows}
               end,
               scaled(30_000)
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    %{name: name} = Table.get(ctx.dtable, id)
    %{session_id: sid, cwd: cwd} = Agents.get(ctx.agents, name)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, cwd, sid)
    lines(path, [user(text)])
    assert {:ok, %{status: "delivered", via: "launch"}} = settled(ctx, u)
  end

  # A Delegates over a Mailbox whose write of a launch's mark is slow: its notify of the first
  # mark waits `ms` in the Mailbox's process, past the 5 s its caller waits for the mark.
  defp slow_mark(ctx, ms) do
    Process.exit(ctx.delegates, :kill)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    once = :atomics.new(1, [])

    notify = fn %{ids: [id]} ->
      with %{status: "sending", via: "launch"} <- Mailbox.Table.get(mtable, id),
           :ok <- :atomics.compare_exchange(once, 1, 0, 1),
           do: Process.sleep(ms)

      :ok
    end

    mopts = Keyword.put(ctx.mopts, :notify, notify)
    mailbox = quiet_stream(ctx, fn -> start_supervised!(mailbox_spec(mopts)) end)
    opts = Keyword.put(ctx.dopts, :mailbox, mailbox)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    {start_supervised!(child), mtable}
  end
end
