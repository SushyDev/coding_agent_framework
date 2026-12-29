defmodule CodingAgentFramework.MailboxSwitchTest do
  @moduledoc """
  F-356: the operator's switch of an interactive session's model or effort (`Reload.tla`'s
  switch). A real `Sessions` (one with the waiter hook in a main session's overlay), `Intake`
  behind Bandit, `Registry`, `Transcripts` and `Inlet`, real dtach and tmux in this test's own
  directory, `ScreenStandIn` in place of Claude Code's screen, drawing its status line through
  the account's real `statusline.sh`, and `WaiterStandIn` for its side of the waiter. Each test
  names the `Reload.tla` property it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.TestHost
  @subject_wait 500

  alias CodingAgentFramework.{Accounts, Grants, Inlet, Intake, Mailbox, ScreenStandIn}
  alias CodingAgentFramework.{Sessions, SessionsSetup, Store, Transcripts, WaiterStandIn}
  alias CodingAgentFramework.Sessions.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    # The account's status line command, which the stand-in draws through (F-347).
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, _} = Accounts.prepare(accounts, "work", %{programs: programs()})
    # The waiter's command reads the secret from its file (F-863).
    secret_file = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.secret")
    {:ok, secret} = Intake.secret(secret_file)
    intake = start_supervised!({Intake, db: db, host: "test"})
    plug = {Intake.Plug, intake: intake, secret: secret}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    opts = ctx.opts ++ [waiter: %{port: port, secret_file: secret_file}]
    waiting = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :waiting))

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      intake: intake,
      inlet: inlet,
      registry: ctx.registry,
      transcripts: transcripts,
      accounts: accounts,
      home: ctx.dir
    ]

    {:ok, mopts: mopts, intake: intake, waiting: waiting, inlet: inlet}
  end

  # IntoIdleTurn, RowReadBack, SwitchAnsweredOnce: into an idle session whose waiter holds its
  # turn, the waiter is passed, the command typed once, and the row moves once a draw since the
  # Enter names the value. No turn ran, so no waiter holds after: the next switch types at once.
  test "an idle session switches its effort, then its model, and the row moves", ctx do
    main = main(ctx, ctx.waiting, status_line: :draw)
    m = mailbox(ctx, ctx.waiting)
    hook = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)
    assert {:ok, true} = await_waiter(ctx, main)

    assert {:ok, %{effort: "high"}} = Mailbox.set_effort(m, "main", "high")
    assert {0, ""} = Task.await(hook, scaled(10_000))
    assert %{effort: "high", effort_source: "status_line", model: "opus"} = row(ctx)

    assert {:ok, %{model: "sonnet"}} = Mailbox.set_model(m, "main", "sonnet")
    # F-357: the row keeps the reading's id beside the word.
    assert %{effort: "high", model: "sonnet", model_id: "claude-sonnet-0"} = row(ctx)

    assert ScreenStandIn.submitted(ctx.dir) ==
             ["/effort high", "/model sonnet"]
  end

  # PassedHasWayIn: a release no screen reading is for does not change while the session runs, so
  # the switch is refused at once, and the waiter kept.
  test "a release that can't be typed into is refused, with the waiter kept", ctx do
    main = main(ctx, ctx.waiting, status_line: :draw)
    m = mailbox(ctx, ctx.waiting)
    hook = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)
    assert {:ok, true} = await_waiter(ctx, main)
    Store.query(ctx.table, "UPDATE agents SET release = '0.0.1', claude = NULL", [])

    assert {:refused, {:unknown_release, "0.0.1"}} = Mailbox.set_effort(m, "main", "high")
    assert {:ok, true} = Intake.waiter?(ctx.intake, "work", main.sid)
    assert {:ok, :passed} = Intake.pass_waiter(ctx.intake, "work", main.sid)
    assert {0, ""} = Task.await(hook, scaled(10_000))
  end

  # F-986: a start whose `--version` read failed leaves the row running with no release until it
  # is read again. The switch waits for it, and passes no waiter while it does.
  test "a release not read yet is waited for; past the bound the refusal names it", ctx do
    main = main(ctx, ctx.waiting, status_line: :draw)
    m = mailbox(ctx, ctx.waiting)
    hook = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)
    assert {:ok, true} = await_waiter(ctx, main)
    # With no `claude` path no look reads the release again.
    Store.query(ctx.table, "UPDATE agents SET release = NULL, claude = NULL", [])

    assert {:refused, :no_release} = Mailbox.set_effort(m, "main", "high", wait: @subject_wait)
    assert {:ok, true} = Intake.waiter?(ctx.intake, "work", main.sid)

    # The release is read once the switch waits, long after its checks read the row.
    test = self()

    waits = fn
      nil, {:in, {:"$gen_call", _from, {:switch_pass, _, _}}}, _ ->
        send(test, :waits)
        :done

      nil, _event, _ ->
        nil
    end

    :ok = :sys.install(m, {waits, nil})
    switch = Task.async(fn -> Mailbox.set_effort(m, "main", "high") end)
    assert_receive :waits, scaled(5_000)
    Store.query(ctx.table, "UPDATE agents SET release = '2.1.322'", [])

    assert {:ok, %{effort: "high"}} = Task.await(switch, scaled(30_000))
    assert {0, ""} = Task.await(hook, scaled(10_000))
  end

  # SwitchPass waits for a turn under way: nothing is typed until it ends, then the switch goes.
  # BusyTypedNothing: past the wait's bound with the turn still running, busy, nothing typed.
  test "a turn under way is waited for; past the bound the switch is busy", ctx do
    main(ctx, ctx.sessions, status_line: :draw, screen: "running")
    m = mailbox(ctx, ctx.sessions)

    assert {:refused, :busy} = Mailbox.set_effort(m, "main", "low", wait: @subject_wait)
    assert ScreenStandIn.submitted(ctx.dir) == []

    switch = Task.async(fn -> Mailbox.set_effort(m, "main", "low") end)
    assert {:ok, :sent} = Inlet.interrupt(ctx.inlet, "main", release: "2.1.322")
    assert {:ok, %{effort: "low"}} = Task.await(switch, scaled(30_000))
    assert ScreenStandIn.submitted(ctx.dir) == ["/effort low"]
    assert %{effort: "low", effort_source: "status_line"} = row(ctx)
  end

  # RowReadBack (and `Break_Reload_OldDraw`): with no draw since the Enter the switch is unknown
  # and the row unchanged, though the last draw, from before the Enter, names the value asked.
  test "with no draw since the Enter the switch is unknown and the row unchanged", ctx do
    main(ctx, ctx.sessions, status_line: :still, effort: "high")
    m = mailbox(ctx, ctx.sessions)
    assert {:ok, "high"} = drawn(ctx, "high")

    assert {:unknown, :no_read_back} =
             Mailbox.set_effort(m, "main", "high", fresh: 0, read_back: 1_000)

    assert ScreenStandIn.submitted(ctx.dir) == ["/effort high"]
    assert %{effort: "high", effort_source: "launch"} = row(ctx)

    assert {:unknown, :no_read_back} =
             Mailbox.set_model(m, "main", "sonnet", read_back: 1_000)

    assert %{model: "opus"} = row(ctx)
  end

  # F-796, PressNamesAsked: on 2.1.354 a `/model` into a warm cache draws "Switch model?". The
  # dialog that names the model asked for is pressed once and the switch reads back; one that
  # names another model is never pressed, the answer names it, and the row is unchanged.
  test "a /model's Switch model? dialog is pressed only for the model asked", ctx do
    main(ctx, ctx.sessions, status_line: :draw, release: "2.1.354", switch_asks: true)
    m = mailbox(ctx, ctx.sessions)

    assert {:ok, %{model: "haiku"}} = Mailbox.set_model(m, "main", "haiku")
    assert ScreenStandIn.switch_answers(ctx.dir) == ["yes"]
    assert %{model: "haiku"} = row(ctx)

    assert {:unknown, {:model_switch, "Haiku 5.5"}} = Mailbox.set_model(m, "main", "sonnet")
    assert ScreenStandIn.switch_answers(ctx.dir) == ["yes"]
    assert ScreenStandIn.submitted(ctx.dir) == ["/model haiku", "/model sonnet"]
    assert %{model: "haiku"} = row(ctx)
  end

  # F-353's new-3: a switch to the value a fresh reading names types nothing, and the row is
  # written as a confirmed switch writes it.
  test "a switch to the value in force answers ok with nothing typed", ctx do
    main(ctx, ctx.sessions, status_line: :draw, effort: "high")
    m = mailbox(ctx, ctx.sessions)
    assert {:ok, "high"} = drawn(ctx, "high")

    assert {:ok, %{effort: "high"}} = Mailbox.set_effort(m, "main", "high")
    assert {:ok, %{model: "opus"}} = Mailbox.set_model(m, "main", "opus")
    assert ScreenStandIn.submitted(ctx.dir) == []

    assert %{
             effort: "high",
             effort_source: "status_line",
             model: "opus",
             model_id: "claude-opus-0"
           } =
             row(ctx)
  end

  # F-357 (F-356's new-3, `Reload.tla`'s `SwitchInForce`): the account's status line setting
  # redraws every `refreshInterval`, so an idle session keeps a fresh reading with no key and no
  # change, and a switch to its value in force answers ok with nothing typed, though the start's
  # draw is older than the fresh bound. The account writes 10 s; the test's copy says 1 s.
  test "an idle session redraws at the refresh interval, and its value in force types nothing",
       ctx do
    settings = Path.join(ctx.account.config_dir, "framework/parent.settings.json")
    json = JSON.decode!(File.read!(settings))
    assert %{"statusLine" => %{"refreshInterval" => 10}} = json
    File.write!(settings, JSON.encode!(put_in(json, ["statusLine", "refreshInterval"], 1)))

    main(ctx, ctx.sessions, status_line: :draw, effort: "high")
    m = mailbox(ctx, ctx.sessions)
    assert {:ok, first} = digest(ctx, nil)

    # Two draws more with nothing typed: the session redraws while idle. The interval is read
    # from the draws' own times, not from when this test saw them: on a loaded host the first
    # can be seen late and the third at once (F-401).
    assert {:ok, second} = digest(ctx, first.digest)
    assert {:ok, third} = digest(ctx, second.digest)

    assert third.at - first.at >= 1_500

    assert {:ok, %{effort: "high"}} = Mailbox.set_effort(m, "main", "high", fresh: 1_500)
    assert ScreenStandIn.submitted(ctx.dir) == []
    assert %{effort: "high", effort_source: "status_line"} = row(ctx)
    assert {:ok, _} = digest(ctx, third.digest)
  end

  # F-915: no check of the session comes first, so an agent it does not know gets it too.
  test "a switch to a refused model is refused by name, with nothing typed", ctx do
    opts = Keyword.merge(ctx.mopts, sessions: ctx.sessions, refused_models: ["fable"])
    m = start_supervised!({Mailbox, opts})
    main(ctx, ctx.sessions, [])
    refused = {:refused, {:model_refused, "claude-fable-5-2[1m]"}}
    assert Mailbox.set_model(m, "main", "claude-fable-5-2[1m]") == refused
    assert ScreenStandIn.submitted(ctx.dir) == []
    assert %{model: "opus"} = row(ctx)
  end

  # F-1054
  test "a switch to a replaced model is refused with the one to use, with nothing typed", ctx do
    replaced = %{"claude-opus-5-5" => "claude-opus-5-6"}
    opts = Keyword.merge(ctx.mopts, sessions: ctx.sessions, replaced_models: replaced)
    m = start_supervised!({Mailbox, opts})
    main(ctx, ctx.sessions, [])

    assert Mailbox.set_model(m, "main", "claude-opus-5-5[1m]") ==
             {:refused, {:model_replaced, "claude-opus-5-5[1m]", "claude-opus-5-6[1m]"}}

    assert ScreenStandIn.submitted(ctx.dir) == []
  end

  test "the checks refuse before anything is typed", ctx do
    m = mailbox(ctx, ctx.sessions)
    assert {:refused, :bad_effort} = Mailbox.set_effort(m, "main", "extreme")
    assert {:refused, :unknown_model} = Mailbox.set_model(m, "main", "opus now")
    assert {:refused, :unknown_model} = Mailbox.set_model(m, "main", "--help")
    assert {:refused, {:no_agent, "main"}} = Mailbox.set_effort(m, "main", "high")

    # A session that draws no status line has nothing to read the switch back by.
    %{pid: pid} = main(ctx, ctx.sessions, [])
    assert {:refused, :no_status_line} = Mailbox.set_effort(m, "main", "high")

    # A headless delegate has no screen.
    assert {:ok, _} =
             Sessions.start(
               ctx.sessions,
               "d1",
               ctx.account,
               SessionsSetup.headless(ctx, :at_start)
             )

    assert {:refused, :headless} = Mailbox.set_model(m, "d1", "sonnet")

    # A stop is refused while the turn of the start's prompt still runs.
    SessionsSetup.stored_idle(ctx, pid)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "main", press: @press)
    assert {:refused, :ended} = Mailbox.set_effort(m, "main", "high")
    assert ScreenStandIn.submitted(ctx.dir) == []
  end

  defp main(ctx, sessions, opts) do
    claude =
      ScreenStandIn.write!(
        ctx.dir,
        Keyword.get(opts, :release, "2.1.322"),
        stand_in_idle(),
        Keyword.take(opts, [:status_line, :switch_asks])
      )

    claude =
      case opts[:screen] do
        nil ->
          claude

        screen ->
          wrapper = Path.join(ctx.dir, "claude-#{screen}")
          File.write!(wrapper, "#!#{program!(:bash)}\nexec #{claude} --screen #{screen} \"$@\"\n")
          File.chmod!(wrapper, 0o755)
          wrapper
      end

    launch = Keyword.put(SessionsSetup.launch(ctx, :at_start), :claude, claude)
    launch = if opts[:effort], do: Keyword.put(launch, :effort, opts[:effort]), else: launch
    {:ok, %{pid: pid, session_id: sid}} = Sessions.start(sessions, "main", ctx.account, launch)
    settings = Path.join(ctx.account.config_dir, "framework/agents/main.settings.json")
    {:ok, transcript} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    %{pid: pid, sid: sid, settings: settings, transcript: transcript}
  end

  defp mailbox(ctx, sessions),
    do: start_supervised!({Mailbox, Keyword.put(ctx.mopts, :sessions, sessions)})

  defp row(ctx), do: Table.get(ctx.table, "test", "main")

  # The session's reading, once the Registry reads one that names `effort`.
  defp drawn(ctx, effort) do
    await(fn ->
      {:ok, _} = CodingAgentFramework.Registry.read(ctx.registry)
      {:ok, %{rows: rows}} = CodingAgentFramework.Registry.rows(ctx.registry, "work")
      if Enum.any?(rows, &(&1.line_effort == effort)), do: {:ok, effort}
    end)
  end

  # The session's reading once the Registry reads one whose digest is not `before`: its digest,
  # and the draw's own time, its input's `total_duration_ms` (the stand-in's time since its
  # start as it drew), from the status file whose bytes the digest is of. A file that moved on
  # since the read is taken with the next read.
  defp digest(ctx, before) do
    await(fn ->
      {:ok, _} = CodingAgentFramework.Registry.read(ctx.registry)
      {:ok, %{rows: rows}} = CodingAgentFramework.Registry.rows(ctx.registry, "work")

      with %{line_digest: digest, session_id: sid} <-
             Enum.find(rows, &(&1.line_digest not in [nil, before])),
           file = Path.join(Accounts.status_dir(ctx.account.config_dir), "#{sid}.json"),
           {:ok, bytes} <- File.read(file),
           ^digest <-
             :crypto.hash(:sha256, bytes) |> binary_part(0, 16) |> Base.encode16(case: :lower),
           {:ok, %{"cost" => %{"total_duration_ms" => at}}} <- JSON.decode(bytes) do
        {:ok, %{digest: digest, at: at}}
      else
        _ -> nil
      end
    end)
  end

  defp await_waiter(ctx, main) do
    await(fn ->
      if Intake.waiter?(ctx.intake, "work", main.sid) == {:ok, true}, do: {:ok, true}
    end)
  end
end
