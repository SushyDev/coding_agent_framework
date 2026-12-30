defmodule CodingAgentFramework.InterventionsTest do
  @moduledoc """
  The reader of a person's interventions (F-194) on real `Acts`, `Sessions`, `Intake`, `Mailbox`
  and `Transcripts` files in this test's own directory: agent rows as `Sessions` keeps an
  interactive and a headless one, `Intake` rows as `UserPromptSubmit` posts leave them, a
  `Mailbox` row the framework handed, and a transcript written as Claude Code writes a turn a key
  ended. The clocks are the test's, so no test sleeps.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Acts, Intake, Interventions, Sessions, Transcripts}
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.InjectedTurns
  alias CodingAgentFramework.Mailbox.Table, as: MailboxTable
  alias CodingAgentFramework.Mailbox.Transport

  doctest Interventions

  # 2026-11-21T09:00:00Z.
  @t0 1_795_251_600_000

  setup do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    clock = start_supervised!({Agent, fn -> @t0 end})
    now = fn -> Agent.get(clock, & &1) end

    acts =
      start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t", clock: now})

    {:ok, table} = Sessions.Table.open(db)
    {:ok, agents} = Sessions.Agents.open(db, "test")

    for {name, role, sid} <- [{"app-epic", "parent", "s1"}, {"app-unit", "delegate", "s2"}] do
      row = %{host: "test", name: name, socket: name, account: "work", cwd: dir}
      id = Sessions.Table.starting(table, Map.merge(row, %{role: role, resume: nil}))
      Sessions.Table.update(table, id, status: "running", session_id: sid)
    end

    {:ok, intake} = IntakeTable.open(db)
    {:ok, mailbox} = MailboxTable.open(db)
    # The host's `Intake`, which stores the reader's place; its prune waits an hour.
    owner = start_supervised!({Intake, db: db, host: "test", prune_every: 3_600_000})

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    path = Path.join(dir, "s1.jsonl")
    File.write!(path, "")
    {:ok, _} = Transcripts.read(transcripts, [{"work", "s1", path}])

    opts = [
      agents: agents,
      transcripts: transcripts,
      intake: owner,
      intake_db: db,
      mailbox_db: db,
      acts: acts,
      host: "test",
      person: "sam",
      clock: now
    ]

    # Its start ends with a check of its own, which may stand behind this call (F-739). It has run once
    # its state is read after the call, so only a test's own check reads the rows the test writes
    # after (F-203: the start's read once ran after a test's rows and before its check).
    reader = start_supervised!({Interventions, opts})
    {:ok, %{recorded: []}} = Interventions.check(reader)
    _ = state_of(reader)
    # A first start stores its place at once, so no prune passes a row it has not read.
    0 = IntakeTable.place(intake, "test", "interventions")

    %{
      acts: acts,
      intake: intake,
      mailbox: mailbox,
      transcripts: transcripts,
      path: path,
      clock: clock,
      opts: opts,
      reader: reader,
      owner: owner
    }
  end

  defp prompt(ctx, sid, key, text) do
    body = JSON.encode!(%{"hook_event_name" => "UserPromptSubmit", "prompt" => text})
    row = %{key: key, event: "UserPromptSubmit", session_id: sid, data: body, problem: nil}

    {:new, id} =
      IntakeTable.insert(ctx.intake, "test", "work", Map.put(row, :hold, nil), now(ctx))

    id
  end

  defp line(ctx, uuid, at, content, account \\ "work", sid \\ "s1") do
    stamp = DateTime.from_unix!(at, :millisecond) |> DateTime.to_iso8601()
    entry = %{"type" => "user", "uuid" => uuid, "timestamp" => stamp, "message" => content}
    File.write!(ctx.path, JSON.encode!(entry) <> "\n", [:append])
    {:ok, _} = Transcripts.read(ctx.transcripts, [{account, sid, ctx.path}])
  end

  defp interrupt(text), do: %{"content" => [%{"type" => "text", "text" => text}]}

  # F-351: an idle reader gives its place again each `place_every:`, though it has not moved,
  # so a place 20 days old (past Intake's default bound of 14) is fresh at the next tick, and
  # the prune never warns of it.
  @tag capture_log: true
  test "an idle reader writes its place again within place_every and is never warned of", ctx do
    stop_supervised!(Interventions)
    reader = start_supervised!({Interventions, Keyword.put(ctx.opts, :place_every, 50)})
    {:ok, %{recorded: []}} = Interventions.check(reader)
    _ = state_of(reader)

    day = 24 * 60 * 60 * 1000
    wall = System.os_time(:millisecond)

    IntakeTable.put_place(
      ctx.intake,
      "test",
      "interventions",
      "UserPromptSubmit",
      0,
      wall - 20 * day
    )

    # The next tick of its own timer, seen as it comes, then handled.
    :erlang.trace(reader, true, [:receive])
    assert_receive {:trace, ^reader, :receive, :place}, scaled(5_000)
    _ = state_of(reader)
    :erlang.trace(reader, false, [:receive])

    assert IntakeTable.stale(ctx.intake, "test", wall - 1) == []
    assert IntakeTable.place(ctx.intake, "test", "interventions") == 0

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        send(ctx.owner, :prune)
        _ = state_of(ctx.owner)
      end)

    refute log =~ "interventions"
  end

  # F-940: the reader reads its own rows after its start (F-739). `Acts` answers nothing, as while
  # it waits for a busy store, so each read ends at its 5 s bound. The reader stays up, and a
  # check says that it cannot tell, never that nothing was recorded.
  test "a reader started while Acts does not answer stays up, and reads once it does", ctx do
    :ok = :sys.suspend(ctx.acts)
    child = Supervisor.child_spec({Interventions, [again_after: 50] ++ ctx.opts}, id: :late)
    log_opts = [format: "$metadata$message\n", metadata: [:pid]]

    {reader, log} =
      CodingAgentFramework.TestLog.with_log(log_opts, fn ->
        reader = start_supervised!(child)
        ref = Process.monitor(reader)
        Interventions.cue(reader)
        assert Interventions.check(reader, timeout: scaled(20_000)) == {:unknown, :store_busy}

        # A second timer comes only after a second read met no answer.
        :erlang.trace(reader, true, [:receive])
        for _ <- 1..2, do: assert_receive({:trace, ^reader, :receive, :read}, scaled(20_000))
        :erlang.trace(reader, false, [:receive])
        :ok = :sys.resume(ctx.acts)

        read = fn -> Interventions.check(reader, timeout: scaled(20_000)) end
        assert {:ok, %{recorded: []}} = await(read, scaled(20_000))
        refute_received {:DOWN, ^ref, _, _, _}
        reader
      end)

    own = "pid=#{:erlang.pid_to_list(reader)} "
    said = log |> String.split("\n") |> Enum.filter(&(&1 =~ own))
    assert [line] = Enum.filter(said, &(&1 =~ "its start's read is not done"))
    assert line =~ "{:timeout, 5000}"
  end

  defp now(ctx), do: Agent.get(ctx.clock, & &1)
  defp at(ctx, ms), do: Agent.update(ctx.clock, fn _ -> ms end)

  describe "a busy store (F-469)" do
    # Another connection holds the file's write lock past `Store.busy_bound/0`. The reader writes
    # only through `Acts` and `Intake`, whose calls answer `{:unknown, :store_busy}`: its check
    # answers that and keeps its place, its ticks live on, and the next check records.
    test "a check, a tick and a place under a held lock live on, and the next check records",
         ctx do
      alias CodingAgentFramework.Store
      typed = prompt(ctx, "s1", "p1", "also look at the tests")
      reader = ctx.reader
      {:ok, held} = await(fn -> Store.hold(Path.join(Path.dirname(ctx.path), "caf.db")) end)

      assert Interventions.check(reader) == {:unknown, :store_busy}
      send(reader, :check)
      send(reader, :place)
      assert %{past: 0, stored: nil} = :sys.get_state(reader, scaled(20_000))
      assert {:ok, []} = Acts.rows(ctx.acts, act: "typed")

      :ok = Store.let_go(held)
      state = "typed:test:#{typed}"
      assert {:ok, %{recorded: [^state]}} = Interventions.check(reader)
      assert %{past: ^typed, stored: ^typed} = state_of(reader)
      assert IntakeTable.place(ctx.intake, "test", "interventions") == typed
    end
  end

  test "a prompt with no mark of a row the framework handed is a person's typed input", ctx do
    MailboxTable.store(ctx.mailbox, %{
      from: "operator",
      to: "app-epic",
      text: "Review it.",
      uuid: "u-1",
      kind: "msg"
    })

    _framework = prompt(ctx, "s1", "p1", "Review it. [delivery u-1]")
    # Claude Code's own turns (F-257): a background command's end, and the waiter's text.
    _wake = prompt(ctx, "s1", "p4", InjectedTurns.read("task_notification"))

    _waiter =
      prompt(ctx, "s1", "p5", InjectedTurns.read("stop_hook_feedback"))

    # A subagent's hand-back and a peer's message, as 2.1.322 writes them (F-430c).
    _handback = prompt(ctx, "s1", "p7", InjectedTurns.read("subagent_handback"))
    _bare = prompt(ctx, "s1", "p8", InjectedTurns.read("subagent_handback_bare"))
    _peer = prompt(ctx, "s1", "p9", InjectedTurns.read("cross_session_message"))

    # The wake line Mailbox types in a refused row's place, its wake mark naming that row
    # (F-430b).
    woken =
      MailboxTable.store(ctx.mailbox, %{
        from: "operator",
        to: "app-epic",
        text: "x",
        uuid: "u-2",
        kind: "msg"
      })

    MailboxTable.update(ctx.mailbox, woken, woke_at: now(ctx))
    _wake_line = prompt(ctx, "s1", "p6", Transport.Typed.wake("u-2"))

    typed = prompt(ctx, "s1", "p2", "also look at the tests")
    # A headless delegate has no box a person types in.
    headless = prompt(ctx, "s2", "p3", "never read")

    state = "typed:test:#{typed}"
    assert {:ok, %{recorded: [^state]}} = Interventions.check(ctx.reader)

    assert {:ok, [row]} = Acts.rows(ctx.acts, act: "typed")
    assert %{actor: "sam", target: "app-epic", status: "settled", outcome: "verified"} = row
    assert %{"intake" => ^typed, "session_id" => "s1", "chars" => 22} = JSON.decode!(row.detail)

    # Its place is stored once every fact before it is recorded (F-341), and a restart starts
    # there, not at the first row, and writes none twice.
    assert IntakeTable.place(ctx.intake, "test", "interventions") == headless
    :ok = stop_supervised(Interventions)
    reader = start_supervised!({Interventions, ctx.opts})
    assert state_of(reader).past == headless
    assert {:ok, %{recorded: []}} = Interventions.check(reader)
    assert {:ok, [_one]} = Acts.rows(ctx.acts, act: "typed")
  end

  test "a prompt of a session no agent row names waits, then is passed by", ctx do
    early = prompt(ctx, "s9", "p1", "whose?")
    later = prompt(ctx, "s1", "p2", "mine")
    assert {:ok, %{recorded: [_]}} = Interventions.check(ctx.reader)
    assert state_of(ctx.reader).past == early - 1
    # The place stored is the one before the row it has not decided, so no prune takes it.
    assert IntakeTable.place(ctx.intake, "test", "interventions") == early - 1

    at(ctx, @t0 + 60_000)
    assert {:ok, %{recorded: []}} = Interventions.check(ctx.reader)
    assert state_of(ctx.reader).past == later
    assert IntakeTable.place(ctx.intake, "test", "interventions") == later
  end

  test "an interrupt line on a turn the framework did not interrupt is a person's", ctx do
    line(ctx, "p-1", @t0, %{"content" => "go"})
    line(ctx, "i-1", @t0 + 5_000, interrupt("[Request interrupted by user]"))
    line(ctx, "p-2", @t0 + 10_000, %{"content" => "again"})

    # The framework's own interrupt of the next turn: a parent's fix, claimed before its Esc.
    at(ctx, @t0 + 12_000)
    {:ok, fix} = Acts.claim(ctx.acts, "app-main", "app-epic", "fix:1", :interrupt)
    {:ok, _} = Acts.settle(ctx.acts, fix, :verified)
    line(ctx, "i-2", @t0 + 13_000, interrupt("[Request interrupted by user for tool use]"))

    assert {:ok, %{recorded: ["interrupt:app-epic:i-1"]}} = Interventions.check(ctx.reader)
    assert {:ok, [row]} = Acts.rows(ctx.acts, act: "interrupt", actor: "sam")
    assert %{target: "app-epic", state: "interrupt:app-epic:i-1"} = row

    assert %{"uuid" => "i-1", "tool_use" => false, "at" => at, "turn_at" => @t0} =
             JSON.decode!(row.detail)

    assert at == @t0 + 5_000
    assert {:ok, %{recorded: []}} = Interventions.check(ctx.reader)
  end

  # F-860 (`CueMerge.tla`): the checks queued behind one are that one check, and it reads the
  # prompt posted before the last of them. A call trace on the reader counts its checks.
  test "a thousand queued checks are one check, which records the last check's prompt", ctx do
    reader = ctx.reader
    :erlang.trace_pattern({Interventions, :check_now, 1}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({Interventions, :check_now, 1}, false, [:local]) end)
    1 = :erlang.trace(reader, true, [:call])

    :ok = :sys.suspend(reader)
    for _ <- 1..999, do: send(reader, :check)
    typed = prompt(ctx, "s1", "p1", "also look at the tests")
    send(reader, :check)
    :ok = :sys.resume(reader)

    assert %{past: ^typed} = state_of(reader)
    assert checks(reader) == 1
    assert {:ok, [%{act: "typed"}]} = Acts.rows(ctx.acts, act: "typed")
  end

  # F-860: a check whose write a busy store refused keeps its place and checks again after
  # `again_after:`, with no cue; `:place` only stores the place.
  @tag capture_log: true
  test "a check whose write a busy store refused checks again by a timer, with no cue", ctx do
    stop_supervised!(Interventions)
    reader = start_supervised!({Interventions, Keyword.put(ctx.opts, :again_after, 50)})
    {:ok, %{recorded: []}} = Interventions.check(reader)
    _ = state_of(reader)
    typed = prompt(ctx, "s1", "p1", "also look at the tests")

    {:ok, held} =
      await(fn ->
        CodingAgentFramework.Store.hold(Path.join(Path.dirname(ctx.path), "caf.db"))
      end)

    send(reader, :check)
    assert %{past: 0} = :sys.get_state(reader, scaled(20_000))
    :ok = CodingAgentFramework.Store.let_go(held)

    assert {:ok, ^typed} =
             await(fn ->
               case state_of(reader) do
                 %{past: ^typed} -> {:ok, typed}
                 s -> {:not_yet, s.past}
               end
             end)

    assert {:ok, [%{act: "typed"}]} = Acts.rows(ctx.acts, act: "typed")
  end

  describe "a check reads only the transcripts that moved (F-870)" do
    test "an interrupt written just before its agent ended is recorded by a check after the end",
         ctx do
      stop_line(ctx, "i-1", 5_000)
      agent(ctx, "app-epic", status: "ended")

      {reply, sessions} = asked(ctx.transcripts, fn -> Interventions.check(ctx.reader) end)
      assert reply == {:ok, %{recorded: ["interrupt:app-epic:i-1"], unread: []}}
      assert sessions == 1

      # Unmoved since a check that recorded: not asked for again. A line after the end is.
      {reply, sessions} = asked(ctx.transcripts, fn -> Interventions.check(ctx.reader) end)
      assert {reply, sessions} == {{:ok, %{recorded: [], unread: []}}, 0}
      stop_line(ctx, "i-2", 9_000)
      assert {:ok, %{recorded: ["interrupt:app-epic:i-2"]}} = Interventions.check(ctx.reader)
    end

    test "a check whose interrupt was not written looks at its transcript again", ctx do
      looked = state_of(ctx.reader).looked
      stop_line(ctx, "i-1", 5_000)

      {:ok, held} =
        await(fn ->
          CodingAgentFramework.Store.hold(Path.join(Path.dirname(ctx.path), "caf.db"))
        end)

      assert Interventions.check(ctx.reader) == {:unknown, :store_busy}
      assert state_of(ctx.reader).looked == looked
      :ok = CodingAgentFramework.Store.let_go(held)

      assert {:ok, %{recorded: ["interrupt:app-epic:i-1"]}} = Interventions.check(ctx.reader)
      assert state_of(ctx.reader).looked != looked
    end

    test "after a restart no interrupt is missed and none is recorded twice", ctx do
      stop_line(ctx, "i-1", 5_000)
      assert {:ok, %{recorded: [_]}} = Interventions.check(ctx.reader)
      :ok = stop_supervised(Interventions)
      stop_line(ctx, "i-2", 9_000)

      reader = start_supervised!({Interventions, ctx.opts})
      # The start's own check or this one records it.
      assert {:ok, _} = Interventions.check(reader)
      assert states(ctx) == ["interrupt:app-epic:i-1", "interrupt:app-epic:i-2"]
    end

    test "a session moved to another account is read there, its copied lines recorded once",
         ctx do
      stop_line(ctx, "i-1", 5_000)
      assert {:ok, %{recorded: [_]}} = Interventions.check(ctx.reader)

      # The copy is read before the agent's row names its account.
      copy = Path.join(Path.dirname(ctx.path), "copy.jsonl")
      File.cp!(ctx.path, copy)
      stop_line(%{ctx | path: copy}, "i-2", 9_000, "spare")
      assert {:ok, %{recorded: []}} = Interventions.check(ctx.reader)

      agent(ctx, "app-epic", account: "spare")
      assert {:ok, %{recorded: ["interrupt:app-epic:i-2"]}} = Interventions.check(ctx.reader)
    end

    test "two agents with one session each have its interrupt", ctx do
      stop_line(ctx, "i-1", 5_000)
      assert {:ok, %{recorded: [_]}} = Interventions.check(ctx.reader)
      # The second names the session once its transcript was looked at for the first.
      agent(ctx, "app-unit", session_id: "s1", role: "parent")
      assert {:ok, %{recorded: ["interrupt:app-unit:i-1"]}} = Interventions.check(ctx.reader)
      assert states(ctx) == ["interrupt:app-epic:i-1", "interrupt:app-unit:i-1"]
    end

    test "a check with no Transcripts to read answers as before and checks again by its timer",
         ctx do
      name = {:global, {__MODULE__, ctx.path}}
      :yes = :global.register_name(elem(name, 1), ctx.transcripts)
      reader = restart(ctx, transcripts: name, again_after: 50)
      stop_line(ctx, "i-1", 5_000)
      :ok = stop_supervised(Transcripts)

      typed = "typed:test:#{prompt(ctx, "s1", "p1", "also look at the tests")}"
      assert {:ok, %{recorded: [^typed], unread: unread}} = Interventions.check(reader)
      assert unread == [%{agent: "app-epic", reason: {:refused, :no_transcripts}}]
      send(reader, :check)
      assert is_reference(state_of(reader).again)

      opts = [programs: programs(), accounts: ["work"], db: ctx.opts[:intake_db]]
      back = start_supervised!({Transcripts, opts})
      :yes = :global.register_name(elem(name, 1), back)
      assert {:ok, ["interrupt:app-epic:i-1"]} = await_states(ctx)
    end

    @tag capture_log: true
    test "a transcript whose reading failed is not taken for looked at, and is read again", ctx do
      reader = restart(ctx, again_after: 50)
      stop_line(ctx, "i-1", 5_000)
      # The framework's own interrupts cannot be read, so the line cannot be judged.
      :ok = :sys.suspend(ctx.acts)

      assert {:ok, %{recorded: [], unread: [%{agent: "app-epic", reason: {:unknown, _}}]}} =
               Interventions.check(reader)

      assert state_of(reader).looked == %{}
      send(reader, :check)
      assert is_reference(:sys.get_state(reader, scaled(20_000)).again)
      :ok = :sys.resume(ctx.acts)
      assert {:ok, ["interrupt:app-epic:i-1"]} = await_states(ctx)
    end
  end

  describe "a check names what it could not read (F-1071)" do
    setup ctx do
      agent(ctx, "app-unit", role: "parent")
      unit = %{ctx | path: Path.join(Path.dirname(ctx.path), "s2.jsonl")}
      stop_line(unit, "u-1", 1_000, "work", "s2")
      {:ok, %{recorded: [_], unread: []}} = Interventions.check(ctx.reader)
      remove(unit)
      %{unit: unit}
    end

    @tag capture_log: true
    test "a gone transcript is named beside one that is read, until it is read again", ctx do
      stop_line(ctx, "i-1", 5_000)
      gone = [%{agent: "app-unit", reason: {:refused, :no_file}}]

      assert Interventions.check(ctx.reader) ==
               {:ok, %{recorded: ["interrupt:app-epic:i-1"], unread: gone}}

      {reply, sessions} = asked(ctx.transcripts, fn -> Interventions.check(ctx.reader) end)
      assert {reply, sessions} == {{:ok, %{recorded: [], unread: gone}}, 1}
      # No timer: asking again cannot bring the file back.
      send(ctx.reader, :check)
      assert state_of(ctx.reader).again == nil

      stop_line(ctx.unit, "u-2", 9_000, "work", "s2")

      assert Interventions.check(ctx.reader) ==
               {:ok, %{recorded: ["interrupt:app-unit:u-2"], unread: []}}
    end

    test "it is logged once, and again only after it was read between", ctx do
      twice = fn -> for _ <- 1..2, do: {:ok, _} = Interventions.check(ctx.reader) end
      warning = "transcript of app-unit was not read: {:refused, :no_file}"
      count = fn log -> length(String.split(log, warning)) - 1 end
      assert count.(capture_log(twice)) == 1

      stop_line(ctx.unit, "u-2", 9_000, "work", "s2")
      assert count.(capture_log(twice)) == 0
      remove(ctx.unit)
      assert count.(capture_log(twice)) == 1
    end
  end

  test "a transcript not yet written is not named as unread", ctx do
    agent(ctx, "app-unit", role: "parent")
    path = Path.join(Path.dirname(ctx.path), "s2.jsonl")
    {:ok, _} = Transcripts.read(ctx.transcripts, [{"work", "s2", path}])

    assert Interventions.check(ctx.reader) == {:ok, %{recorded: [], unread: []}}
  end

  # The unit's transcript is deleted, and `Transcripts` sees that.
  defp remove(unit) do
    File.rm!(unit.path)
    {:ok, _} = Transcripts.read(unit.transcripts, [{"work", "s2", unit.path}])
  end

  # An interrupt line `after_ms` after the test's start, read by `Transcripts`.
  defp stop_line(ctx, uuid, after_ms, account \\ "work", sid \\ "s1") do
    line(ctx, uuid, @t0 + after_ms, interrupt("[Request interrupted by user]"), account, sid)
  end

  defp agent(ctx, name, fields) do
    {:ok, table} = Sessions.Table.open(ctx.opts[:intake_db])
    Sessions.Table.update(table, Sessions.Agents.get(ctx.opts[:agents], name).id, fields)
  end

  # The reader again, its start's check over.
  defp restart(ctx, opts) do
    :ok = stop_supervised(Interventions)
    reader = start_supervised!({Interventions, Keyword.merge(ctx.opts, opts)})
    {:ok, %{recorded: []}} = Interventions.check(reader)
    _ = state_of(reader)
    reader
  end

  defp states(ctx) do
    {:ok, rows} = Acts.rows(ctx.acts, act: "interrupt")
    rows |> Enum.map(& &1.state) |> Enum.sort()
  end

  defp await_states(ctx) do
    await(
      fn -> if (states = states(ctx)) == [], do: {:not_yet, []}, else: {:ok, states} end,
      scaled(20_000)
    )
  end

  # What `fun` answers, and how many calls `Transcripts` took meanwhile.
  defp asked(transcripts, fun) do
    1 = :erlang.trace(transcripts, true, [:receive])
    reply = fun.()
    :erlang.trace(transcripts, false, [:receive])
    ref = :erlang.trace_delivered(transcripts)
    assert_receive {:trace_delivered, ^transcripts, ^ref}, scaled(5_000)
    {reply, count_calls(0)}
  end

  defp count_calls(n) do
    receive do
      {:trace, _pid, :receive, {:"$gen_call", _from, _request}} -> count_calls(n + 1)
      {:trace, _pid, :receive, _other} -> count_calls(n)
    after
      0 -> n
    end
  end

  defp checks(pid) do
    :erlang.trace(pid, false, [:call])
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
    count_checks(0)
  end

  defp count_checks(n) do
    receive do
      {:trace, _pid, :call, {_m, :check_now, _a}} -> count_checks(n + 1)
    after
      0 -> n
    end
  end
end
