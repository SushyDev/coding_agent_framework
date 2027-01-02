defmodule CodingAgentFramework.MailboxWithdrawTest do
  @moduledoc """
  A message its sender takes back (F-1099, `Delivery.tla`'s `Withdraw`), over a real `Sessions`,
  `Intake`, `Transcripts`, real dtach and tmux in this test's own directory, the interactive
  stand-in for Claude Code, and `WaiterStandIn` for its waiter. The test plays `Intake`'s hold of
  a tool call, and `Mains`' start. A delegate's seat is in `mailbox_held_test.exs`, a wake line in
  `mailbox_restart_test.exs`, and an agent on another host in `mailbox_hosts_test.exs`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Grants, Intake, Mailbox, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.{Transcripts, WaiterStandIn}
  alias CodingAgentFramework.Mailbox.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    test = self()
    route = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: :route))

    cue = fn cue ->
      with pid when is_pid(pid) <- Agent.get(route, & &1), do: Mailbox.cue(pid, cue)
    end

    secret_file = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.secret")
    {:ok, secret} = Intake.secret(secret_file)
    intake = start_supervised!({Intake, db: db, host: "test", notify: cue})
    plug = {Intake.Plug, intake: intake, secret: secret}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    opts = ctx.opts ++ [waiter: %{port: port, secret_file: secret_file}]
    sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :waiting))
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end, operator: "op"),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      intake: intake,
      transcripts: transcripts,
      accounts: accounts,
      notify: &send(test, {:cue, &1}),
      take_bound: scaled(1_000)
    ]

    {:ok, mtable} = Table.open(db)
    ctx = Map.merge(ctx, %{route: route, mopts: mopts, mtable: mtable, waiting: sessions})
    {:ok, Map.put(ctx, :mailbox, restart(ctx))}
  end

  # WithdrawnStays and WithdrawnNotIn: the text comes back byte for byte, twice and after a
  # restart of the Mailbox, and the row reads `withdrawn`, which is no wait and no failure.
  test "a withdrawn message answers its text as sent, again and after a restart", ctx do
    file = Path.join(ctx.dir, "a b.png")
    File.write!(file, "png")
    text = "'#{file}' Look at this.\n\n  Two lines, ends with a space. "
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "op", "main", text)
    back = {:ok, %{id: id, to: "main", text: text}}

    flush()
    assert Mailbox.withdraw_message(ctx.mailbox, "op", id) == back
    assert_received {:cue, %{topic: "mailbox", ids: [^id]}}
    assert Mailbox.withdraw_message(ctx.mailbox, "op", id) == back
    assert {:ok, %{status: "withdrawn", kind: "msg"}} = Mailbox.status(ctx.mailbox, id)

    :ok = stop_supervised(:mailbox)
    ctx = %{ctx | mailbox: restart(ctx)}
    assert Mailbox.withdraw_message(ctx.mailbox, "op", id) == back
    assert {:ok, :none} = Mailbox.launch(ctx.mailbox, "main", later())
    assert {:ok, []} = Mailbox.open_to(ctx.mailbox, "main")
    assert Table.not_delivered_rows(ctx.mtable) == []
    assert %{status: "withdrawn", text: ^text} = Table.get(ctx.mtable, id)
    assert for(%{kind: "notice"} = m <- Table.rows(ctx.mtable), do: m) == []
    assert File.read!(file) == "png"
  end

  test "only a waiting message of its own sender is taken back", ctx do
    m = ctx.mailbox
    {:ok, {:queued, agents}} = Mailbox.message(m, "d1", "main", "From an agent.")
    assert Mailbox.withdraw_message(m, "op", agents) == {:refused, :not_yours}
    assert Mailbox.withdraw_message(m, "op", agents + 1_000) == {:refused, :unknown_message}

    row = %{from: "op", to: "main", text: "Yes", uuid: "u-answer", kind: "answer"}
    answer = Table.store(ctx.mtable, row)
    assert Mailbox.withdraw_message(m, "op", answer) == {:refused, :not_a_message}

    # A `sending` row needs a real mark, as in the start's test below: a pass puts one that nothing
    # hands on back to `queued`.
    for {status, refused} <- [
          {"delivered", {:already_sent, "delivered"}},
          {"unknown", {:already_sent, "unknown"}},
          {"undelivered", {:not_waiting, "undelivered"}},
          {"ended", {:not_waiting, "ended"}}
        ] do
      row = %{from: "op", to: "main", text: status, uuid: "u-#{status}", kind: "msg"}
      id = Table.store(ctx.mtable, Map.put(row, :status, status))
      before = Table.get(ctx.mtable, id)
      assert Mailbox.withdraw_message(m, "op", id) == {:refused, refused}
      assert Table.get(ctx.mtable, id) == before
    end

    assert %{status: "queued"} = Table.get(ctx.mtable, agents)
  end

  # No turn has ended, so no waiter is there: a tool call's context and the turn's end are the two
  # ways in. Neither has the withdrawn row, quiet or not, and the next message goes in without it.
  test "one that waits for a busy turn goes in by no tool call and no waiter", ctx do
    main = main(ctx)

    for wake <- [true, false] do
      id = sent(ctx, "Taken back.", mode: :now, wake: wake)
      assert {:ok, _} = Mailbox.withdraw_message(ctx.mailbox, "op", id)
      assert {:ok, :none} = took(ctx, main)
    end

    id = sent(ctx, "Kept.")
    assert only(ctx, main, id) =~ ~r/\AFrom op \(message\): Kept\.\n\n\[delivery \S+\]\z/
  end

  # The hold is over after the withdrawal, and an open waiter gets only the message that came later.
  for hold <- [:move, :usage_limit] do
    test "one that a #{hold} holds does not go in once the hold is over", ctx do
      main = main(ctx)
      held(ctx, unquote(hold), true)
      id = sent(ctx, "Taken back.")
      passed(ctx)
      assert %{status: "queued"} = Table.get(ctx.mtable, id)
      assert {:ok, _} = Mailbox.withdraw_message(ctx.mailbox, "op", id)
      held(ctx, unquote(hold), false)
      next = sent(ctx, "Kept.")
      refute only(ctx, main, next) =~ "Taken back."
      assert %{status: "withdrawn", via: nil} = Table.get(ctx.mtable, id)
    end
  end

  # A start's mark comes first: refused. Its start is refused, so the row waits again, and is taken back.
  test "a start that marked it first keeps it, and one that comes later has nothing", ctx do
    m = ctx.mailbox
    id = sent(ctx, "First.")
    assert {:ok, %{id: ^id}} = Mailbox.launch(m, "main", later())
    assert Mailbox.withdraw_message(m, "op", id) == {:refused, {:already_sent, "sending"}}
    assert {:ok, "queued"} = Mailbox.launched(m, id, {:refused, :setup})
    assert {:ok, %{text: "First."}} = Mailbox.withdraw_message(m, "op", id)
    assert {:ok, :none} = Mailbox.launch(m, "main", later())

    next = sent(ctx, "Second.")
    assert {:ok, %{id: ^next, text: text}} = Mailbox.launch(m, "main", later())
    refute text =~ "First."
  end

  # WithdrawnNotIn, with the two acts called at the same time: one of them has the message, never
  # both and never none.
  test "a withdrawal and a tool call's take race to one of the two", ctx do
    main = main(ctx)

    for n <- 1..30 do
      id = sent(ctx, "Race #{n}.", mode: :now)
      # Each comes first in half of the rounds, when nothing else delays them.
      acts = [
        fn -> Mailbox.withdraw_message(ctx.mailbox, "op", id) end,
        fn -> took(ctx, main) end
      ]

      acts = if rem(n, 2) == 0, do: acts, else: Enum.reverse(acts)
      answers = acts |> Enum.map(&Task.async/1) |> Task.await_many(scaled(10_000))
      [back, took] = if rem(n, 2) == 0, do: answers, else: Enum.reverse(answers)

      case back do
        {:ok, %{id: ^id}} ->
          assert took == {:ok, :none}
          assert %{status: "withdrawn"} = Table.get(ctx.mtable, id)

        refused ->
          assert refused == {:refused, {:already_sent, "sending"}}
          assert {:ok, %{ids: [^id]}} = took
          {:ok, [^id]} = Mailbox.settle_tool_context(ctx.mailbox, [id], :delivered)

          assert Mailbox.withdraw_message(ctx.mailbox, "op", id) ==
                   {:refused, {:already_sent, "delivered"}}
      end
    end
  end

  defp restart(ctx) do
    spec = Supervisor.child_spec({Mailbox, ctx.mopts}, id: :mailbox, restart: :temporary)
    pid = start_supervised!(spec)
    Agent.update(ctx.route, fn _ -> pid end)
    pid
  end

  defp main(ctx) do
    {:ok, %{session_id: sid}} =
      Sessions.start(ctx.waiting, "main", ctx.account, SessionsSetup.launch(ctx, :at_start))

    settings = Path.join(ctx.account.config_dir, "framework/agents/main.settings.json")
    {:ok, transcript} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    %{sid: sid, settings: settings, transcript: transcript}
  end

  defp sent(ctx, text, opts \\ []) do
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "op", "main", text, opts)
    id
  end

  defp took(ctx, main),
    do: Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())

  # The text the waiter gets at the turn's end, once it is row `id`'s alone.
  defp only(ctx, main, id) do
    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)
    assert {2, text} = Task.await(turn, scaled(10_000))
    assert text =~ Table.get(ctx.mtable, id).uuid
    assert length(String.split(text, "[delivery ")) == 2
    text
  end

  defp held(ctx, :move, on?), do: agent(ctx, move: if(on?, do: "draining"))

  defp held(ctx, :usage_limit, on?) do
    until = System.os_time(:second) + 3_600
    limit = %{"until" => until, "window" => "five_hour", "step" => "idle"}
    {:ok, _} = Sessions.put_limit(ctx.waiting, "main", if(on?, do: limit))
  end

  defp agent(ctx, fields) do
    {:ok, db} = Store.open(ctx.mopts[:db], "")
    [[id]] = Store.query(db, "SELECT id FROM agents WHERE name = 'main'", [])
    :ok = Store.update(db, "agents", id, fields)
  end

  # A whole pass ran after this call.
  defp passed(ctx) do
    Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
    {:ok, _} = await(fn -> if state_of(ctx.mailbox).pass == nil, do: {:ok, :passed} end)
  end

  defp later, do: System.os_time(:millisecond) + 60_000

  defp flush do
    receive do
      {:cue, _} -> flush()
    after
      0 -> :ok
    end
  end
end
