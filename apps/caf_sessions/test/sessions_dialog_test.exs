defmodule CodingAgentFramework.SessionsDialogTest do
  @moduledoc """
  A start that stops on Claude Code's startup dialogs (F-140), over a real `Sessions`, `Inlet`,
  `Registry`, dtach and tmux, with the screen stand-in drawing 2.1.322's trust dialog and then
  its imports dialog, and writing no session file until both are answered. Each test names the
  `Dialog.tla` property it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  @subject_stop_timeout 300

  alias CodingAgentFramework.{Acts, Inlet, Registry, ScreenStandIn, Sessions, SessionsSetup}
  alias CodingAgentFramework.{Holder, Shell, Tmux}
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Sessions.{Agents, Dialog, Table}

  # The press bound a press's caller holds (F-828); the tree gives each caller the Inlet's.
  @press 60_000

  @trust "Yes, I trust this folder"
  @no_imports "No, disable external imports"

  setup {SessionsSetup, :sessions}

  setup ctx do
    # A press reads back the stand-in's redraw within `see:`. A loaded host redraws late, and
    # a late read back is an unknown press that leaves the start on its dialog (F-238).
    # `Sessions` asks the `Inlet` its press bound (F-245).
    see = scaled(2_000)
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: see})

    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust, :imports])

    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    {:ok, agents} = Agents.open(Path.join(ctx.dir, "caf.db"), "test")

    {:ok,
     inlet: inlet, launch: launch, agents: agents, opts: ctx.opts ++ [inlet: inlet, look: 50]}
  end

  defp sessions(ctx, extra \\ []) do
    spec =
      Supervisor.child_spec({Sessions, Keyword.merge(ctx.opts, extra)},
        id: make_ref(),
        restart: :temporary
      )

    start_supervised!(spec)
  end

  # OnlyAsked and DialogShown: nothing answers by default; the start answers at once, the row
  # shows each dialog in turn, with a cue, and the start goes on once a person answered both.
  test "a start on a dialog waits on a person, who answers each one by label", ctx do
    sessions = sessions(ctx)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    row = Agents.get(ctx.agents, "alpha")
    assert row.status == "dialog"
    assert_received {:cue, %{topic: "sessions:" <> _, ids: [id]}} when id == row.id

    assert %{kind: :trust, options: ["No, exit", @trust], selected: "No, exit", answers: %{}} =
             Agents.dialog(row)

    refute File.exists?(Path.join(ctx.dir, "trusted"))

    # An answer for another dialog, or with a label it does not show, presses nothing.
    assert {:refused, {:shown, :trust}} =
             Sessions.answer_dialog(sessions, "alpha", :imports, @no_imports, press: @press)

    assert {:refused, {:no_option, "Yes"}} =
             Sessions.answer_dialog(sessions, "alpha", :trust, "Yes", press: @press)

    assert {:refused, {:bad, :kind}} =
             Sessions.answer_dialog(sessions, "alpha", "permission", "Yes", press: @press)

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "alpha", "trust", @trust, press: @press)

    assert File.exists?(Path.join(ctx.dir, "trusted"))

    # The next dialog is the row's; the trust dialog's answer is never pressed again.
    assert {:ok, %{kind: :imports, paths: ["/work/outside.md"]} = shown} =
             await(fn -> shown(ctx, "alpha", :imports) end)

    assert shown.answers == %{trust: %{label: @trust, mark: "sent"}}

    assert {:refused, {:shown, :imports}} =
             Sessions.answer_dialog(sessions, "alpha", :trust, @trust, press: @press)

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "alpha", :imports, @no_imports, press: @press)

    assert File.read!(Path.join(ctx.dir, "imports")) == "no"

    # Past the dialogs the session file names the process: the row runs, and the prompt went.
    assert {:ok, %{status: "running", pid: pid}} =
             await(fn -> running(ctx, sessions, "alpha") end)

    assert is_integer(pid)
    assert {:ok, ["brief"]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    assert Agents.dialog(Agents.get(ctx.agents, "alpha")) == nil
  end

  # F-246's new-5 and F-252: Claude Code 2.1.322 on Linux writes `procStart` as a bare integer,
  # the process's start in clock ticks (`/proc/<pid>/stat` field 22). The `Registry` turns it
  # into the `ps` form as it reads the file, so the row's start is the one every check and
  # signal compares. The stand-in writes the ticks its stat file holds: the host's own `/proc`
  # where it has one, else a directory of the test's own, where the test writes that file.
  test "a session file whose start is in clock ticks confirms the row in the ps form", ctx do
    %{registry: registry, pid: pid} = ticks = ticks_main(ctx)
    assert {:ok, row} = await(fn -> running(ctx, ticks.sessions, registry, "alpha") end)
    refute Holder.Process.ticks?(row.proc_start)
    assert row.proc_start == lstart(pid)

    assert {:ok, %{rows: [%{proc_start: start, alive: :live}]}} = Registry.rows(registry, "work")
    assert start == row.proc_start
  end

  # F-252: before it, a Linux main's end found its start "gone" by `ps` and sent nothing, and
  # the process ran on. The end now signals it, and the row ends.
  test "an end of a main whose session file holds ticks signals it and ends it", ctx do
    %{sessions: sessions, registry: registry, pid: pid} = ticks = ticks_main(ctx, kind: :main)
    assert {:ok, _} = await(fn -> running(ctx, sessions, registry, "alpha") end)
    settled!(ticks)

    assert {:ok, :ended} =
             Sessions.end_main(sessions, "alpha", press: @press, timeout: scaled(30_000))

    assert %{status: "ended"} = Agents.get(ctx.agents, "alpha")
    assert {:ok, %{status: 1}} = kill(pid, "-0")
  end

  test "a stop of a row whose session file holds ticks signals it and stops it", ctx do
    %{sessions: sessions, registry: registry, pid: pid} = ticks = ticks_main(ctx)
    assert {:ok, _} = await(fn -> running(ctx, sessions, registry, "alpha") end)
    settled!(ticks)
    assert {:ok, :stopped} = Sessions.stop(sessions, "alpha", press: @press)
    assert %{status: "stopped"} = Agents.get(ctx.agents, "alpha")
    assert {:ok, %{status: 1}} = kill(pid, "-0")
  end

  # F-252: a pid whose stat file holds other ticks after the `ps` was taken by another process
  # between the reads. The file is `replaced` and its row has no start, so nothing signals by
  # it, and the row is never confirmed by it. The `Registry`'s `ps` rewrites the stat file, as
  # a process that took the pid would.
  test "a pid whose start in ticks changed between the reads is replaced, never signaled",
       ctx do
    proc = Path.join(ctx.dir, "proc")
    ps = Path.join(ctx.dir, "ps-replacing")

    File.write!(ps, """
    #!#{program!(:bash)}
    for a in "$@"; do q=$a; done
    f="#{proc}/$q/stat"
    if [ -e "$f" ]; then
      l=$(<"$f"); s=(${l##*)}); n=$((s[19] + 1))
      printf '%s (claude) S 1 %s %s 0 -1 0 1 0 0 0 0 0 0 0 20 0 1 0 %s 1\\n' "$q" "$q" "$q" "$n" > "$f"
    fi
    exec #{program!(:ps)} "$@"
    """)

    File.chmod!(ps, 0o755)
    ticks = ticks_main(ctx, proc: proc, ps: ps)

    assert {:ok, [file]} =
             await(fn ->
               {:ok, _} = Registry.read(ticks.registry)
               nonempty(elem(Registry.rows(ticks.registry, "work"), 1).rows)
             end)

    assert %{alive: :replaced, proc_start: nil} = file
    Sessions.cue(ticks.sessions, %{topic: "registry:test:work", ids: []})
    refute Agents.get(ctx.agents, "alpha").status == "running"
    assert {:ok, %{status: 0}} = kill(ticks.pid, "-0")
  end

  # A start past its trust dialog, with its own `Registry` that reads starts in ticks from
  # `proc`: the host's `/proc`, or the test's own directory. Options: `kind:`, `proc:` (always
  # the test's own directory) and `ps:` (the `Registry`'s ps).
  defp ticks_main(ctx, opts \\ []) do
    dir = Path.join(ctx.dir, "ticks")
    File.mkdir_p!(dir)
    own = File.exists?("/proc/self/stat") and not Keyword.has_key?(opts, :proc)
    proc = if own, do: "/proc", else: Keyword.get(opts, :proc, Path.join(dir, "proc"))
    host = host()
    programs = programs(host, Map.new(Keyword.take(opts, [:ps])))
    accounts = %{"work" => ctx.account.config_dir}

    spec =
      {Registry, programs: programs, accounts: accounts, db: Path.join(dir, "r.db"), proc: proc}

    registry = start_supervised!(Supervisor.child_spec(spec, id: :ticks_registry))

    claude =
      ScreenStandIn.write!(dir, "2.1.322", stand_in_idle(),
        trust: true,
        proc_start: {:stat, proc}
      )

    sessions = sessions(ctx, registry: registry)

    launch = Keyword.put(ctx.launch, :claude, claude)
    launch = if opts[:kind], do: Keyword.put(launch, :kind, opts[:kind]), else: launch

    assert {:unknown, {:dialog, :trust}} = Sessions.start(sessions, "alpha", ctx.account, launch)
    [pid] = File.ls!(Path.join(dir, "pids"))

    unless own do
      File.mkdir_p!(Path.join(proc, pid))
      line = "#{pid} (claude) (x) S 1 #{pid} #{pid} 0 -1 0 1 0 0 0 0 0 0 0 20 0 1 0 653385178 1\n"
      File.write!(Path.join([proc, pid, "stat"]), line)
    end

    assert {:ok, :sent} = Sessions.answer_dialog(sessions, "alpha", :trust, @trust, press: @press)
    %{sessions: sessions, registry: registry, pid: pid, dir: dir}
  end

  # A running row may still be inside its start prompt's turn, whose session file says `busy`,
  # and a stop or an end refuses that `{:not_idle, "busy"}`. One right after the start waits for
  # the stand-in's announce of that turn's end (`ScreenStandIn.settled/2`).
  defp settled!(%{dir: dir, pid: pid}),
    do: assert({:ok, _} = await(fn -> ScreenStandIn.settled(dir, pid) end, scaled(30_000)))

  defp lstart(pid) do
    {out, 0} =
      System.cmd(program!(:env), ["LC_ALL=C", "TZ=UTC", program!(:ps), "-o", "lstart=", "-p", pid])

    Holder.Process.normal(out)
  end

  # NotEndedOnDialog and LeaseWhileLive: past the start's deadline the row still waits, not
  # free, so its name is not started again and nothing ends it as an orphan.
  test "the start's deadline does not end a row on a dialog", ctx do
    sessions = sessions(ctx)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    Agent.update(ctx.clock, &(&1 + 3_600_000))
    send(sessions, :deadline)
    {:ok, []} = Sessions.ends_owed(sessions)

    row = Agents.get(ctx.agents, "alpha")
    assert row.status == "dialog"
    refute Agents.free?(row)

    assert {:refused, {:exists, "dialog"}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)
  end

  # AtMostOnce across a restart, and Clear (F-144): the row waits through it, an answer marked
  # pressing when the process ended is cut and not pressed again until a person who sees the
  # dialog unmoved clears it, once; then it may be answered once more.
  test "a restart keeps the row waiting, and a press it cut goes again only after a clear", ctx do
    first = sessions(ctx)
    assert {:unknown, {:dialog, :trust}} = Sessions.start(first, "alpha", ctx.account, ctx.launch)
    GenServer.stop(first)

    # A press marked before the restart, as if the process ended before its answer was known.
    row = Agents.get(ctx.agents, "alpha")
    Table.update(ctx.table, row.id, answers: %{trust: %{label: @trust, mark: "pressing"}})

    second = sessions(ctx)

    assert {:ok, %{answers: %{trust: %{mark: "cut"}}}} = await(fn -> marked(ctx, "cut") end)

    assert {:refused, {:answered, "cut"}} =
             Sessions.answer_dialog(second, "alpha", :trust, @trust, press: @press)

    refute File.exists?(Path.join(ctx.dir, "trusted"))
    assert Agents.get(ctx.agents, "alpha").status == "dialog"

    # The person's clear, once: the pane still shows the trust dialog, its first option selected.
    assert {:refused, :no_answer} = Sessions.clear_dialog(second, "alpha", :imports)
    assert {:ok, :cleared} = Sessions.clear_dialog(second, "alpha", "trust")
    assert {:refused, {:not_cut, "cleared"}} = Sessions.clear_dialog(second, "alpha", :trust)
    assert {:ok, :sent} = Sessions.answer_dialog(second, "alpha", :trust, @trust, press: @press)
    assert File.exists?(Path.join(ctx.dir, "trusted"))

    assert {:ok, %{answers: %{trust: %{mark: "sent", cleared: true}}}} =
             await(fn -> marked(ctx, "sent") end)
  end

  # Dialog.tla's Stop (F-144) and EndPress (F-231): a person gives up a start without answering;
  # the trust dialog's exit option is pressed, and the row is stopped and its name free.
  test "a stop of a row on a dialog ends its process", ctx do
    sessions = sessions(ctx)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    assert {:ok, :stopped} = Sessions.stop(sessions, "alpha", press: @press)
    row = Agents.get(ctx.agents, "alpha")
    assert row.status == "stopped"
    assert Agents.free?(row)
    refute File.exists?(Path.join(ctx.dir, "trusted"))
  end

  # F-248: a stop's bound is its steps plus the exit press's wait, derived from the `Inlet`'s
  # `see:` (F-245's table, with F-249's queue), never a number set apart from it.
  test "a stop's bound is its steps and the exit press's wait" do
    for {see, bound} <- [{10_000, 134_580}, {2_000, 102_580}] do
      press =
        see
        |> Inlet.press_bound_at(Shell.bound(5_000))
        |> Inlet.press_timeout()
        |> Sessions.press_wait()

      assert Sessions.stop_bound(30_000, press) == bound
    end
  end

  # The program stopped (SIGSTOP) as the stop's exit press goes, as a loaded host stops it. Its
  # keys wait in the pane and it redraws once it runs again.
  defp hold_program(ctx) do
    [pid] = File.ls!(Path.join(ctx.dir, "pids"))
    {_, 0} = System.cmd("kill", ["-STOP", pid])
    fn -> System.cmd("kill", ["-CONT", pid]) end
  end

  test "a stop whose exit press redraws late, within the press bound, is answered ok", ctx do
    sessions = sessions(ctx)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    release = hold_program(ctx)
    spawn(fn -> receive after: (1_500 -> release.()) end)

    # The stop's own steps, 300 ms, are shorter than the redraw: the press, not the steps,
    # bounds the exit.
    assert {:ok, :stopped} =
             Sessions.stop(sessions, "alpha", press: @press, timeout: @subject_stop_timeout)

    assert %{status: "stopped"} = Agents.get(ctx.agents, "alpha")
  end

  test "a stop given a shorter deadline answers unknown at it, never a caller exit", ctx do
    sessions = sessions(ctx)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    release = hold_program(ctx)
    on_exit(fn -> release.() end)

    {took, answer} =
      :timer.tc(fn ->
        Sessions.stop(sessions, "alpha",
          press: @press,
          timeout: @subject_stop_timeout,
          within: 300
        )
      end)

    assert {:unknown, {:cut, :end_press}} = answer
    assert div(took, 1_000) < 5_000
    # The row is not settled by a guess: it stays on its dialog until its process is seen gone.
    assert %{status: "dialog"} = Agents.get(ctx.agents, "alpha")
  end

  # Dialog.tla's AskEnd, EndPress and EndDone (F-231's new-3): the operator's end of a main
  # session waiting on its trust dialog presses the dialog's exit option, an act in Acts by the
  # operator, and the row is ended once its process is gone; it never ran a turn.
  test "an end of a main session on its trust dialog presses its exit and ends it", ctx do
    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
      )

    sessions = sessions(ctx, acts: acts)
    launch = Keyword.put(ctx.launch, :kind, :main)
    assert {:unknown, {:dialog, :trust}} = Sessions.start(sessions, "alpha", ctx.account, launch)

    assert {:ok, :ended} =
             Sessions.end_main(sessions, "alpha",
               press: @press,
               force: true,
               timeout: scaled(30_000)
             )

    row = Agents.get(ctx.agents, "alpha")
    assert row.status == "ended"
    assert Agents.ended?(row)
    refute File.exists?(Path.join(ctx.dir, "trusted"))
    assert ScreenStandIn.prompts(ctx.dir) == []

    # The press of "No, exit" is the operator's act: it went, and the pane gone with the
    # process is the dialog left (F-242).
    assert {:ok, [%{actor: "operator", target: "alpha", status: "settled"} = press]} =
             Acts.rows(acts, act: "answer_startup")

    assert press.outcome == "verified"
    assert %{trust: %{label: "No, exit", mark: "sent"}} = Dialog.answers(row)
    assert {:refused, {:ended, "alpha"}} = Sessions.start(sessions, "alpha", ctx.account, launch)
  end

  # Dialog.tla's EndTerm (F-231): the imports dialog has no exit option, so the end sends SIGTERM
  # to the held program's record, and the row is ended; the dialog is never answered.
  test "an end of a main session on a dialog with no exit option sends SIGTERM", ctx do
    dialog = fn kind, _options -> if kind == :trust, do: {:answer, @trust}, else: :ask end
    sessions = sessions(ctx, dialog: dialog)
    launch = Keyword.put(ctx.launch, :kind, :main)

    assert {:unknown, {:dialog, :imports}} =
             Sessions.start(sessions, "alpha", ctx.account, launch)

    assert {:ok, :ended} =
             Sessions.end_main(sessions, "alpha", press: @press, timeout: scaled(30_000))

    assert %{status: "ended"} = row = Agents.get(ctx.agents, "alpha")
    refute Map.has_key?(Dialog.answers(row), :imports)
    refute File.exists?(Path.join(ctx.dir, "imports"))
  end

  # The press goes in a task (F-144): while the Inlet is held up, the row is marked pressing and
  # Sessions answers other calls; each answer is a row in Acts, actor the person or the app.
  test "a press runs in a task, and each answer is an act in Acts", ctx do
    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
      )

    dialog = fn kind, _options -> if kind == :trust, do: {:answer, @trust}, else: :ask end
    # No periodic look while the Inlet is held up: one would wait on it (F-144's new-2).
    sessions = sessions(ctx, acts: acts, dialog: dialog, look: 600_000)

    assert {:unknown, {:dialog, :imports}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    :sys.suspend(ctx.inlet)

    answer =
      Task.async(fn ->
        Sessions.answer_dialog(sessions, "alpha", :imports, @no_imports,
          by: "operator",
          press: @press
        )
      end)

    # A look a cue started before the mark may wait on the held Inlet first, up to 5 s.
    assert {:ok, %{answers: %{imports: %{mark: "pressing"}}}} =
             await(fn -> marked(ctx, "pressing", :imports) end, scaled(30_000))

    assert {:ok, []} = Sessions.ends_owed(sessions)
    :sys.resume(ctx.inlet)
    assert {:ok, :sent} = Task.await(answer, scaled(30_000))
    # The act is answered after the caller is told (F-792): a call to Sessions comes after it.
    _ = :sys.get_state(sessions, scaled(10_000))

    assert {:ok, [trust, imports]} = Acts.rows(acts, act: "answer_startup")
    assert %{actor: "app", target: "alpha", status: "settled", outcome: "verified"} = trust
    assert %{actor: "operator", status: "settled", outcome: "verified"} = imports
    assert imports.state =~ "imports"

    # A second answer of the same state is refused, by the mark and by the act.
    assert {:refused, _} =
             Sessions.answer_dialog(sessions, "alpha", :imports, @no_imports,
               by: "operator",
               press: @press
             )
  end

  # An unknown main session's pane is read in a task (F-151's look, F-153): while the Inlet is
  # held up, Sessions answers other calls, and the dialog the look finds becomes the row's.
  test "an unknown row's look runs in a task, and its dialog becomes the row's", ctx do
    sessions = sessions(ctx, look: 600_000)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    # As a start that met a screen `Screen` does not read: unknown, no dialog shown.
    row = Agents.get(ctx.agents, "alpha")
    Table.update(ctx.table, row.id, status: "unknown", dialog: nil)

    :sys.suspend(ctx.inlet)
    send(sessions, :look)

    assert {:ok, _} =
             await(fn ->
               peeking = state_of(sessions).peeking
               if Map.has_key?(peeking, "alpha"), do: {:ok, peeking}, else: :none
             end)

    assert {:ok, []} = Sessions.ends_owed(sessions, timeout: scaled(1_000))
    assert Agents.get(ctx.agents, "alpha").status == "unknown"

    :sys.resume(ctx.inlet)
    assert {:ok, %{kind: :trust, answers: %{}}} = await(fn -> shown(ctx, "alpha", :trust) end)
    assert Agents.get(ctx.agents, "alpha").status == "dialog"
  end

  # The app's choice: a callback that answers the trust dialog presses it, marked first, and
  # leaves the imports dialog to a person.
  test "the app's callback answers the kinds it chooses, and asks for the rest", ctx do
    me = self()

    dialog = fn kind, options ->
      send(me, {:asked, kind, options})
      if kind == :trust, do: {:answer, @trust}, else: :ask
    end

    sessions = sessions(ctx, dialog: dialog)

    assert {:unknown, {:dialog, :imports}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    assert_received {:asked, :trust, ["No, exit", @trust]}
    assert_received {:asked, :imports, [@no_imports, "Yes, allow external imports"]}
    assert File.exists?(Path.join(ctx.dir, "trusted"))

    assert %{kind: :imports, answers: %{trust: %{mark: "sent"}}} =
             Agents.dialog(Agents.get(ctx.agents, "alpha"))
  end

  # "No, exit": the process ends on the dialog, and the row is stopped, its name free.
  test "an answer that exits stops the row", ctx do
    sessions = sessions(ctx)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    # The pane closes with the process: answered then, not at the end of its read (F-242).
    {took, answer} =
      :timer.tc(
        fn -> Sessions.answer_dialog(sessions, "alpha", :trust, "No, exit", press: @press) end,
        :millisecond
      )

    assert {{:ok, :sent}, true} = {answer, took < scaled(2_000)}

    assert {:ok, "stopped"} =
             await(fn ->
               case Agents.get(ctx.agents, "alpha").status do
                 "stopped" -> {:ok, "stopped"}
                 other -> other
               end
             end)
  end

  # F-245: each bound that waits on a press derives from the one below it, plus a stated
  # margin: a tmux command's (`Shell.bound/1` of the server's timeout), the `Inlet`'s (four
  # reads, two of them past a settle, F-246 and F-1094; seven commands; and 1 000), the press's timeout
  # (and the queue's 10 000 and the answer's 1 000, F-249), and `Sessions`' call (and 5 000).
  # F-828b: the tree computes the press's timeout from the options it starts the `Inlet` with,
  # and gives it to `Sessions` and every caller; no process asks another for it.
  test "the bounds that wait on a press derive from the Inlet's see, up to the caller", ctx do
    command = Shell.bound(5_000)
    assert command == 5_000 + 1_500
    assert Tmux.bound(ctx.server) == command

    for {see, inlet, press, call} <- [
          {10_000, 88_580, 99_580, 104_580},
          {2_000, 56_580, 67_580, 72_580}
        ] do
      assert Inlet.press_bound_at(see, command) ==
               4 * (see + 20) + 2 * Inlet.settle() + 7 * command + 1_000

      assert Inlet.press_bound_at(see, command) == inlet
      # F-249: up to 10 000 in the Inlet's queue, and 1 000 for the answer's way back.
      assert Inlet.press_timeout(inlet) == inlet + 10_000 + 1_000
      assert Inlet.press_timeout(inlet) == press
      assert Sessions.press_wait(press) == press + 5_000
      assert Sessions.press_wait(press) == call
    end

    inlet = start_supervised!({Inlet, tmux: ctx.server, see: 10_000}, id: :ten_seconds)
    assert {:ok, 88_580} = Inlet.press_bound(inlet)
    assert SessionsSetup.press(10_000, ctx.server) == 99_580
    # With an `Inlet` and no `press:`, `Sessions` does not start; with no `Inlet` it needs none.
    opts = Keyword.merge(ctx.opts, inlet: inlet, press: nil)
    assert {:error, {:bad, :press}} = GenServer.start(Sessions, opts)
    assert is_pid(sessions(ctx, inlet: nil, press: nil))
  end

  # F-245, from F-242's new-3: an `Inlet` whose `see:` (30 s) is past the old fixed caller bound
  # (25 s), the held program stopped (SIGSTOP) for 26 s as the press goes. Its redraw comes past
  # the old bound but within the instance's, and the caller, which names no bound, takes `sent`.
  test "a press past the old fixed caller bound is answered within the instance's", ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: 30_000}, id: :thirty_seconds)
    sessions = sessions(ctx, inlet: inlet, press: SessionsSetup.press(30_000, ctx.server))

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    stopped(ctx, 26_000)

    {took, answer} =
      :timer.tc(
        fn -> Sessions.answer_dialog(sessions, "alpha", :trust, @trust, press: @press) end,
        :millisecond
      )

    assert {{:ok, :sent}, true} = {answer, took >= 26_000}
    assert File.exists?(Path.join(ctx.dir, "trusted"))
  end

  # F-245: the held program stopped past every bound of the press. The innermost, the `Inlet`'s
  # read back, answers first: unknown, the keys gone and no Enter, never a caller's timeout.
  test "a press past all its bounds is unknown from the Inlet's read, not a caller's", ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: 500}, id: :half_second)
    sessions = sessions(ctx, inlet: inlet, press: SessionsSetup.press(500, ctx.server))

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    stopped(ctx, 3_000)

    assert {:unknown, {:not_selected, {:ok, %{selected: "No, exit"}}}} =
             Sessions.answer_dialog(sessions, "alpha", :trust, @trust, press: @press)

    # The caller is told before the mark is written (F-792): a call to Sessions comes after it.
    _ = :sys.get_state(sessions, scaled(10_000))

    assert %{answers: %{trust: %{mark: "unknown"}}} =
             Agents.dialog(Agents.get(ctx.agents, "alpha"))

    refute File.exists?(Path.join(ctx.dir, "trusted"))
  end

  # The held program stops for `ms`, as a loaded host stops it, and then runs again.
  defp stopped(ctx, ms) do
    [pid] = File.ls!(Path.join(ctx.dir, "pids"))
    {:ok, %{status: 0}} = kill(pid, "-STOP")
    spawn(fn -> receive after: (ms -> kill(pid, "-CONT")) end)
  end

  # Move.tla's IdleRead of a limited turn (F-191): Claude Code's own wait is a `limited` turn,
  # which only a move's stop takes as ended, read from the screen through the Inlet; its session
  # file says busy. A stop that is no move, or of a row with no limit, is refused.
  test "a move's stop ends Claude Code's own wait, read from the screen", ctx do
    sessions = sessions(ctx)
    claude = ScreenStandIn.write!(ctx.dir)
    wrapper = Path.join(ctx.dir, "claude-limit-wait")
    File.write!(wrapper, "#!#{program!(:bash)}\nexec #{claude} --screen limit_wait \"$@\"\n")
    File.chmod!(wrapper, 0o755)
    launch = ctx.launch |> Keyword.put(:claude, wrapper) |> Keyword.delete(:prompt)

    assert {:ok, %{pid: pid}} = Sessions.start(sessions, "alpha", ctx.account, launch)

    assert {:refused, {:not_idle, "busy"}} =
             Sessions.stop(sessions, "alpha", press: @press, for: :move)

    limit = %{"until" => System.os_time(:second) + 3600, "step" => "own", "line" => "l1"}
    assert {:ok, _} = Sessions.put_limit(sessions, "alpha", limit, from: nil)
    assert {:refused, {:not_idle, "busy"}} = Sessions.stop(sessions, "alpha", press: @press)
    assert {:ok, :stopped} = Sessions.stop(sessions, "alpha", press: @press, for: :move)
    refute alive?(pid)
  end

  # F-203, from F-198's new-4: a numbered menu no rule names before the session file (an
  # onboarding menu on a new account, say) is a startup dialog with no default: the app's
  # callback is never asked, and a person's press is the Inlet's read back of the menu.
  test "a start's menu is a startup dialog that only a person answers", ctx do
    me = self()
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:menu])
    launch = Keyword.put(ctx.launch, :claude, claude)

    dialog = fn kind, options ->
      send(me, {:asked, kind})
      {:answer, hd(options)}
    end

    sessions = sessions(ctx, dialog: dialog)

    assert {:unknown, {:dialog, :start_menu}} =
             Sessions.start(sessions, "alpha", ctx.account, launch)

    refute_received {:asked, _}
    options = ScreenStandIn.menu()

    assert %{kind: :start_menu, title: title, options: ^options, answers: %{}} =
             Agents.dialog(Agents.get(ctx.agents, "alpha"))

    assert is_binary(title)

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "alpha", "start_menu", "Not now", press: @press)

    assert ScreenStandIn.menu_answer(ctx.dir) == "Not now"
    assert {:ok, %{status: "running"}} = await(fn -> running(ctx, sessions, "alpha") end)
  end

  # F-206 (F-203's new-2), Dialog.tla's reads (Dialog_Menus): a start that shows two menus no
  # rule names one after the other asks a person each, as its own read. The first's answer is
  # none to the second, an answer naming the first's read presses nothing on the second, each
  # is pressed once under its own act, and the start goes on after the second.
  test "each menu of one start is its own read, answered in turn", ctx do
    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
      )

    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:menu, :menu2])
    launch = Keyword.put(ctx.launch, :claude, claude)
    sessions = sessions(ctx, acts: acts)
    [title, next] = ScreenStandIn.menu_titles()

    assert {:unknown, {:dialog, :start_menu}} =
             Sessions.start(sessions, "alpha", ctx.account, launch)

    assert %{title: ^title, at: first, answers: %{}} =
             Agents.dialog(Agents.get(ctx.agents, "alpha"))

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "alpha", :start_menu, "Not now",
               at: first,
               press: @press
             )

    # The second menu is a new read, open: the first's answer is not its answer.
    assert {:ok, %{at: second, answers: answers}} = await(fn -> titled(ctx, next) end)
    assert second > first and answers == %{}

    assert {:refused, {:read, ^second}} =
             Sessions.answer_dialog(sessions, "alpha", :start_menu, "Yes",
               at: first,
               press: @press
             )

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "alpha", :start_menu, "Yes",
               at: second,
               press: @press
             )

    assert ScreenStandIn.menu_answers(ctx.dir) == ["Not now", "Yes"]
    assert {:ok, %{status: "running"}} = await(fn -> running(ctx, sessions, "alpha") end)

    assert {:ok, [one, two]} = Acts.rows(acts, act: "answer_startup")
    assert %{status: "settled", outcome: "verified"} = one
    assert %{status: "settled", outcome: "verified"} = two
    assert one.state =~ "#{first}" and two.state =~ "#{second}"
  end

  # F-664 (`Menu.tla`'s OpenIsFree): a running menu's answer claims the menu in `Acts`, and a
  # press refused before any key went frees the claim with its mark, so the menu, open again,
  # is answered again. Before, each later answer was refused as already claimed. Ctrl-G
  # garbles the stand-in's pane, so each press finds it unrecognized and sends nothing.
  test "a running menu's answer refused before any key went may be answered again", ctx do
    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
      )

    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), menu: true)
    sessions = sessions(ctx, acts: acts)
    [yes, _, _] = ScreenStandIn.menu()
    [title | _] = ScreenStandIn.menu_titles()

    assert {:ok, _} =
             Sessions.start(
               sessions,
               "alpha",
               ctx.account,
               Keyword.put(ctx.launch, :claude, claude)
             )

    {:ok, %{"at" => at}} =
      await(fn ->
        case Agents.menu(Agents.get(ctx.agents, "alpha")) do
          %{"at" => _} = menu -> {:ok, menu}
          none -> none
        end
      end)

    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == "alpha" && &1.pane))
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:keys, ["C-g"]})

    {:ok, _} =
      await(fn ->
        with {:ok, %{text: text}} <- Tmux.capture(ctx.server, pane, "alpha"),
             {:drawn, false} <- {:drawn, String.contains?(text, title)},
             do: {:ok, :garbled}
      end)

    unread = {:refused, {:screen, :unrecognized}}
    assert ^unread = Sessions.answer_menu(sessions, "alpha", at, yes, by: "sam", press: @press)
    assert ^unread = Sessions.answer_menu(sessions, "alpha", at, yes, by: "sam", press: @press)

    assert {:ok, [_, _] = rows} = Acts.rows(acts, act: "answer_menu")
    assert Enum.all?(rows, &match?(%{status: "settled", outcome: "failed"}, &1))
    assert ScreenStandIn.menu_answer(ctx.dir) == nil
  end

  # F-681 (`Menu.tla`'s Again, AgainIsFree): the press's Down goes and the pane garbles, so the
  # marker is never read on the label and no Enter goes: unknown, `not_selected`. Once the pane
  # reads the same menu, its marker on the first option, a second answer is taken under its
  # own claim and pressed.
  test "a menu unknown before its Enter is answered again once the pane shows it unmoved", ctx do
    %{sessions: sessions, acts: acts, at: at, pane: pane} = running_menu(ctx, true)
    [_, two, _] = ScreenStandIn.menu()
    [title | _] = ScreenStandIn.menu_titles()

    assert {:unknown, {:not_selected, {:unknown, {:unrecognized, _}}}} =
             Sessions.answer_menu(sessions, "alpha", at, two, by: "sam", press: @press)

    assert %{"mark" => "unknown", "keys" => "marker"} =
             Agents.menu(Agents.get(ctx.agents, "alpha"))

    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:keys, ["C-o"]})
    {:ok, _} = await(fn -> pane_shows(ctx, pane, title) end)

    assert {:ok, :sent} =
             Sessions.answer_menu(sessions, "alpha", at, two, by: "sam", press: @press)

    assert ScreenStandIn.menu_answers(ctx.dir) == [two]

    assert {:ok, [first, again]} = Acts.rows(acts, act: "answer_menu")
    assert %{outcome: "unknown", reason: reason} = first
    assert reason =~ "not_selected"
    assert %{outcome: "verified", state: state} = again
    assert %{"after" => prior, "menu" => ^at} = JSON.decode!(state)
    assert prior == first.id
  end

  # F-997: the detail tells menus apart, and a countdown's clock in it is drawn again every
  # second (F-664). It is left out of the row's menu, so the menu keeps its `at` while it counts
  # and its answer is pressed. The marker, moved at the viewer, shows that the row was read again.
  test "a menu that counts down stays one menu, and is answered", ctx do
    %{sessions: sessions, at: at, pane: pane} = running_menu(ctx, nil, countdown: 120)
    [_, two, _] = ScreenStandIn.menu()
    clock = ~r/block this request in (\d:\d\d)/
    {:ok, %{text: text}} = Tmux.capture(ctx.server, pane, "alpha")
    [_, first] = Regex.run(clock, text)

    {:ok, _} =
      await(fn ->
        with {:ok, %{text: text}} <- Tmux.capture(ctx.server, pane, "alpha"),
             [_, now] when now != first <- Regex.run(clock, text),
             do: {:ok, now}
      end)

    Agent.update(ctx.clock, &(&1 + 1_000))
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:keys, ["Down"]})

    {:ok, field} =
      await(fn ->
        case Agents.menu(Agents.get(ctx.agents, "alpha")) do
          %{"selected" => ^two} = menu -> {:ok, menu}
          menu -> menu
        end
      end)

    assert %{"at" => ^at, "detail" => [_, still]} = field
    assert still =~ "block this request in …, to avoid"

    assert {:ok, :sent} =
             Sessions.answer_menu(sessions, "alpha", at, two, by: "sam", press: @press)

    assert ScreenStandIn.menu_answers(ctx.dir) == [two]
  end

  # F-681: the same unknown, but the pane then shows another menu: nothing is pressed again.
  test "a menu unknown before its Enter is not answered again over another menu", ctx do
    %{sessions: sessions, acts: acts, at: at, pane: pane} = running_menu(ctx, true)
    [_, two, _] = ScreenStandIn.menu()
    [_, other] = ScreenStandIn.menu_titles()

    assert {:unknown, {:not_selected, _}} =
             Sessions.answer_menu(sessions, "alpha", at, two, by: "sam", press: @press)

    # The test clock is still: moved, the other menu's read gets an `at` of its own, as it does
    # with a running clock.
    Agent.update(ctx.clock, &(&1 + 1_000))
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:keys, ["C-t"]})

    # Once the row's read takes the other menu, the unknown one is settled. Before that, the
    # answer's own read refuses it `{:shown, screen}` (`Menu.again/2`'s doctest), or `{:unread,
    # _}` on a loaded host, so the test waits for the row to take it.
    {:ok, _} =
      await(fn ->
        case Agents.menu(Agents.get(ctx.agents, "alpha")) do
          %{"title" => ^other} = menu -> {:ok, menu}
          menu -> menu
        end
      end)

    assert {:refused, :settled} =
             Sessions.answer_menu(sessions, "alpha", at, two, by: "sam", press: @press)

    assert ScreenStandIn.menu_answers(ctx.dir) == []
    assert {:ok, [%{outcome: "unknown"}]} = Acts.rows(acts, act: "answer_menu")
  end

  # F-681 (`Menu.tla`'s AtMostOnce, Break_Menu_RetryUnknown): the press's Enter goes and is
  # dropped, so the menu stays: unknown, `still_shown`. Its Enter may yet have answered, so it
  # is never answered again, even with the pane showing that menu, its marker on the first.
  test "a menu unknown after its Enter is never answered again", ctx do
    %{sessions: sessions, acts: acts, at: at, pane: pane} = running_menu(ctx, :enter)
    [yes, two, _] = ScreenStandIn.menu()

    assert {:unknown, {:still_shown, _}} =
             Sessions.answer_menu(sessions, "alpha", at, two, by: "sam", press: @press)

    field = Agents.menu(Agents.get(ctx.agents, "alpha"))
    assert %{"mark" => "unknown"} = field
    refute Map.has_key?(field, "keys")

    # A person moves the marker back at the viewer.
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:keys, ["Up"]})

    {:ok, _} =
      await(fn ->
        case Agents.menu(Agents.get(ctx.agents, "alpha")) do
          %{"selected" => ^yes} = menu -> {:ok, menu}
          other -> other
        end
      end)

    assert {:refused, {:answered, "unknown"}} =
             Sessions.answer_menu(sessions, "alpha", at, two, by: "sam", press: @press)

    assert ScreenStandIn.menu_answers(ctx.dir) == []
    assert {:ok, [%{outcome: "unknown"}]} = Acts.rows(acts, act: "answer_menu")
  end

  # F-1011 (`Menu.tla`'s OnRead, RefusedOnce, FreshCard): the menu reads the same all along, and
  # only the posts tell. A subagent's call says nothing; an equal one refuses the press, types
  # nothing, and brings a new card at once, with no look on the interval.
  test "a card is not pressed on the next equal call's menu", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), menu: true)
    sessions = sessions(ctx, look: 3_600_000)
    [yes, two, _] = ScreenStandIn.menu()
    launch = Keyword.put(ctx.launch, :claude, claude)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)

    {:ok, intake} = IntakeTable.open(ctx.opts[:db])
    session = Agents.get(ctx.agents, "alpha").session_id
    post(intake, session, "call-1", "ls")
    at = look_until(ctx, sessions, [1, 1])["at"]

    post(intake, session, "call-2", "pwd")
    Agent.update(ctx.clock, &(&1 + 1_000))
    assert %{"at" => ^at} = look_until(ctx, sessions, [1, 1])

    post(intake, session, "call-3", "ls")

    assert {:refused, :another_menu} =
             Sessions.answer_menu(sessions, "alpha", at, yes, by: "sam", press: @press)

    assert ScreenStandIn.menu_answers(ctx.dir) == []

    {:ok, next} = await(fn -> placed(ctx, [3, 3]) end)
    assert next > at

    assert {:refused, :settled} =
             Sessions.answer_menu(sessions, "alpha", at, yes, by: "sam", press: @press)

    assert {:ok, :sent} =
             Sessions.answer_menu(sessions, "alpha", next, two, by: "sam", press: @press)

    assert ScreenStandIn.menu_answers(ctx.dir) == [two]
  end

  defp post(intake, session, id, command) do
    body = %{"hook_event_name" => "PreToolUse", "session_id" => session, "tool_use_id" => id}
    body = Map.merge(body, %{"tool_name" => "Bash", "tool_input" => %{"command" => command}})
    row = %{CodingAgentFramework.Intake.Event.parse(JSON.encode!(body)) | data: nil}
    assert {:new, _} = IntakeTable.insert(intake, "test", "work", row, 1)
  end

  # Asks for looks until the card has that place and no look is under way.
  defp look_until(ctx, sessions, place) do
    {:ok, _} =
      await(fn ->
        send(sessions, :look)
        placed(ctx, place)
      end)

    {:ok, _} = await(fn -> if state_of(sessions).menus == %{}, do: {:ok, :quiet} end)
    menu = Agents.menu(Agents.get(ctx.agents, "alpha"))
    assert menu["place"] == place
    menu
  end

  defp placed(ctx, place) do
    case Agents.menu(Agents.get(ctx.agents, "alpha")) do
      %{"at" => at, "place" => ^place} -> {:ok, at}
      other -> other
    end
  end

  # A running row on the stand-in's menu, `menu_garbles:` as given, and its menu's read.
  defp running_menu(ctx, garbles, opts \\ []) do
    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
      )

    opts = [menu: true, menu_garbles: garbles] ++ opts
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), opts)

    sessions = sessions(ctx, acts: acts)
    launch = Keyword.put(ctx.launch, :claude, claude)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)

    {:ok, %{"at" => at}} =
      await(fn ->
        case Agents.menu(Agents.get(ctx.agents, "alpha")) do
          %{"at" => _} = menu -> {:ok, menu}
          none -> none
        end
      end)

    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == "alpha" && &1.pane))
    %{sessions: sessions, acts: acts, at: at, pane: pane}
  end

  defp pane_shows(ctx, pane, text) do
    with {:ok, %{text: screen}} <- Tmux.capture(ctx.server, pane, "alpha"),
         true <- String.contains?(screen, text),
         do: {:ok, screen}
  end

  # F-410 (Dialog.tla's ReadRelease, then Read; Offered): F-404's forced case, a `--version`
  # past `Sessions`' 5 s bound, but once. The start reads the release again at its next check,
  # and the trust dialog is offered, well before the caller's 60 s.
  test "a start whose release read timed out reads it again and offers its dialog", ctx do
    sessions = sessions(ctx)
    launch = Keyword.put(ctx.launch, :claude, version_fails(ctx, :sleep_once))
    started = System.monotonic_time(:millisecond)

    assert {:unknown, {:dialog, :trust}} =
             SessionsSetup.start_on_dialog(ctx, sessions, "alpha", launch)

    assert System.monotonic_time(:millisecond) - started < 30_000
    assert %{status: "dialog", release: "2.1.322"} = Agents.get(ctx.agents, "alpha")
  end

  test "a start whose release read failed once reads it again and offers its dialog", ctx do
    sessions = sessions(ctx)
    launch = Keyword.put(ctx.launch, :claude, version_fails(ctx, :fail_once))

    assert {:unknown, {:dialog, :trust}} =
             SessionsSetup.start_on_dialog(ctx, sessions, "alpha", launch)

    assert %{status: "dialog", release: "2.1.322"} = Agents.get(ctx.agents, "alpha")
  end

  # Deadline, UnknownNamed: a release never read reads no pane, so the dialog on it is never
  # offered; at the deadline the row is unknown, reason `release`, and the start names the
  # read's failure, never `no_session_file`. The test aid moves the still clock (F-404's new-2).
  test "a start whose release is never read is unknown at its deadline, by its release", ctx do
    sessions = sessions(ctx)
    launch = Keyword.put(ctx.launch, :claude, version_fails(ctx, :fail))

    assert {:late, {:unknown, {:release, {:exit, 1}}},
            %{status: "unknown", reason: "release", release: nil, viewer: "open"}} =
             SessionsSetup.start_on_dialog(ctx, sessions, "alpha", launch, scaled(5_000))
  end

  # F-424 (Dialog.tla's Deadline, ViewerUnread): a read of the pane that fails is not a screen
  # with no dialog. A tmux session of the start's name, untagged, is there first, so the viewer
  # does not open and no pane is the start's: the trust dialog is never read. At the deadline
  # the row is unknown, reason `viewer`, never `no_session_file` (nor, after a restart, orphan).
  test "a start whose viewer did not open is unknown at its deadline, by its viewer", ctx do
    sessions = sessions(ctx)
    {:ok, pane} = Tmux.new_session(ctx.server, "alpha", [program!(:sleep), "600"])
    args = ["-S", Path.join(ctx.dir, "tmux.sock"), "set-option", "-p", "-t", pane]
    server = ctx.server

    {:ok, %{status: 0}} =
      Shell.run(server.host, server.tmux, args ++ ["-u", server.tag], timeout: scaled(5_000))

    assert {:late, {:unknown, {:viewer, :no_pane}}, %{status: "unknown", reason: "viewer"} = row} =
             SessionsSetup.start_on_dialog(ctx, sessions, "alpha", ctx.launch, scaled(5_000))

    assert row.viewer != "open"
  end

  # F-424 (F-410's new-2): a start confirmed with no dialog while its release read failed runs
  # with a nil release, so the `Inlet` refuses to type to it. The row keeps the launch's path,
  # and a settle of the running row reads its release again; the write then goes.
  test "a running row whose release was never read reads it again at a settle", ctx do
    sessions = sessions(ctx)
    {launch, flag} = release_fails_until_removed(ctx)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)
    assert %{status: "running", release: nil} = row = Agents.get(ctx.agents, "alpha")
    assert {:refused, :no_release} = type(ctx, row)

    File.rm!(flag)
    assert {:ok, row} = await(fn -> release_read(ctx, sessions) end)
    assert {:ok, :sent} = type(ctx, row)
  end

  # The same after a restart of `Sessions`: the call's memory is gone, and the path is the
  # row's.
  test "after a restart, a running row whose release was never read reads it again", ctx do
    sessions = sessions(ctx)
    {launch, flag} = release_fails_until_removed(ctx)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)
    assert %{status: "running", release: nil, claude: "/" <> _} = Agents.get(ctx.agents, "alpha")

    :ok = GenServer.stop(sessions)
    File.rm!(flag)
    sessions = sessions(ctx)
    assert {:ok, row} = await(fn -> release_read(ctx, sessions) end)
    assert {:ok, :sent} = type(ctx, row)
  end

  # F-426 (Dialog.tla's Deadline, ScreenUnread): a screen `Screen` does not recognize, as a
  # startup dialog a new release draws differently, is not a screen with no dialog. The stand-in
  # draws such a screen and writes no session file: at the deadline the row is unknown, reason
  # `screen`, never `no_session_file` (nor, after a restart, orphan).
  test "a start whose pane shows an unrecognized screen is unknown at its deadline", ctx do
    sessions = sessions(ctx)
    launch = Keyword.put(ctx.launch, :claude, strange_screen(ctx))

    assert {:late, {:unknown, {:screen, {:unrecognized, "2.1.322"}}},
            %{status: "unknown", reason: "screen", release: "2.1.322", viewer: "open"}} =
             SessionsSetup.start_on_dialog(ctx, sessions, "alpha", launch, scaled(5_000))
  end

  # F-426 (F-424's new-3): a running row whose release was never read reads it again on the
  # look interval, with no cue.
  test "a quiet running row whose release was never read reads it on the look interval", ctx do
    sessions = sessions(ctx)
    {launch, flag} = release_fails_until_removed(ctx)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)
    assert %{status: "running", release: nil} = Agents.get(ctx.agents, "alpha")

    File.rm!(flag)

    assert {:ok, row} =
             await(fn ->
               case Agents.get(ctx.agents, "alpha") do
                 %{status: "running", release: "2.1.322"} = row -> {:ok, row}
                 row -> {row.status, row.release}
               end
             end)

    assert {:ok, :sent} = type(ctx, row)
  end

  # A program that answers `--version` as the stand-in does and draws a screen no reading of
  # 2.1.322 places, then waits, with no session file.
  defp strange_screen(ctx) do
    path = Path.join(ctx.dir, "claude-strange")

    File.write!(path, """
    #!#{program!(:bash)}
    if [ "$1" = --version ]; then exec #{Keyword.fetch!(ctx.launch, :claude)} "$@"; fi
    printf 'A screen drawn as no reading of this release knows\\n'
    exec #{program!(:sleep)} 600
    """)

    File.chmod!(path, 0o755)
    path
  end

  # A stand-in with no startup dialog whose `--version` fails while a flag file is there.
  defp release_fails_until_removed(ctx) do
    flag = Path.join(ctx.dir, "version-fails")
    File.write!(flag, "")
    idle = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle())
    claude = version_fails(ctx, {:while, flag}, idle)
    {Keyword.put(ctx.launch, :claude, claude), flag}
  end

  defp release_read(ctx, sessions) do
    {:ok, _} = Registry.read(ctx.registry)
    Sessions.cue(sessions, %{topic: "registry:test:work", ids: []})

    case Agents.get(ctx.agents, "alpha") do
      %{status: "running", release: "2.1.322"} = row -> {:ok, row}
      row -> {row.status, row.release}
    end
  end

  defp type(ctx, row) do
    opts = [release: row.release, buffer: "caf-f424", turn: fn -> :ok end, see: scaled(2_000)]
    Inlet.type(ctx.inlet, "alpha", "hello", opts)
  end

  # A stand-in whose `--version` fails: `:fail` always (exit 1), `:fail_once` its first time,
  # `:sleep_once` past `Sessions`' 5 s bound its first time, `{:while, flag}` while `flag` is
  # there; else the screen stand-in answers.
  defp version_fails(ctx, how, claude \\ nil) do
    claude = claude || Keyword.fetch!(ctx.launch, :claude)
    once = Path.join(ctx.dir, "version-once")

    fail =
      case how do
        :fail -> "exit 1"
        :fail_once -> "[ -e #{once} ] || { : > #{once}; exit 1; }"
        :sleep_once -> "[ -e #{once} ] || { : > #{once}; #{program!(:sleep)} 6; }"
        {:while, flag} -> "[ -e #{flag} ] && exit 1"
      end

    path = Path.join(ctx.dir, "claude-version-#{if is_atom(how), do: how, else: :while}")

    File.write!(path, """
    #!#{program!(:bash)}
    if [ "$1" = --version ]; then #{fail}; fi
    exec #{claude} "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp titled(ctx, title) do
    case Agents.dialog(Agents.get(ctx.agents, "alpha")) do
      %{title: ^title} = d -> {:ok, d}
      other -> other
    end
  end

  defp marked(ctx, mark, kind \\ :trust) do
    case Agents.dialog(Agents.get(ctx.agents, "alpha")) do
      %{answers: %{^kind => %{mark: ^mark}}} = d -> {:ok, d}
      other -> other
    end
  end

  defp nonempty([]), do: :none
  defp nonempty(list), do: {:ok, list}

  defp shown(ctx, name, kind) do
    case Agents.dialog(Agents.get(ctx.agents, name)) do
      %{kind: ^kind} = d -> {:ok, d}
      other -> other
    end
  end

  # The session file is read on the Registry's cue, as the app's Cues hands it.
  defp running(ctx, sessions, name), do: running(ctx, sessions, ctx.registry, name)

  defp running(ctx, sessions, registry, name) do
    {:ok, _} = Registry.read(registry)
    Sessions.cue(sessions, %{topic: "registry:test:work", ids: []})

    case Agents.get(ctx.agents, name) do
      %{status: "running"} = row -> {:ok, row}
      row -> row.status
    end
  end
end
