defmodule CodingAgentFramework.BackgroundsTest do
  @moduledoc """
  The record of background commands on real `Sessions` and `Intake` files in this test's own
  directory. `Intake` rows are written as its hooks' posts leave them (recorded on 2.1.354), and
  each command is a real process that leads its own group and writes to its task's output file,
  as Claude Code runs one. The clock is the test's, so no test waits a bound out.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Backgrounds, Holder, Intake, Sessions}
  alias CodingAgentFramework.Backgrounds.{Processes, Table}
  alias CodingAgentFramework.Intake.Table, as: IntakeTable

  doctest Backgrounds
  doctest Table
  doctest Processes

  @t0 1_795_251_600_000
  @min 60_000

  setup do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    clock = start_supervised!({Agent, fn -> @t0 end}, id: :clock)
    answers = start_supervised!({Agent, fn -> {:ok, {:queued, 1}} end}, id: :answers)
    test = self()

    {:ok, table} = Sessions.Table.open(db)
    {:ok, agents} = Sessions.Agents.open(db, "test")
    row = %{host: "test", name: "app-main", socket: "app-main", account: "work", cwd: dir}
    id = Sessions.Table.starting(table, Map.merge(row, %{role: "parent", resume: nil}))
    Sessions.Table.update(table, id, status: "running", session_id: "s1")

    {:ok, intake} = IntakeTable.open(db)
    owner = start_supervised!({Intake, db: db, host: "test", prune_every: 3_600_000})
    hold_dir = Path.join(dir, "d")
    File.mkdir_p!(hold_dir)
    {:ok, holder} = Holder.new(programs(), hold_dir, timeout: scaled(5_000))

    opts = [
      intake: owner,
      intake_db: db,
      db: db,
      agents: agents,
      host: "test",
      programs: programs(),
      holder: holder,
      interval: 3_600_000,
      clock: fn -> Agent.get(clock, & &1) end,
      notify: &send(test, {:cue, &1}),
      tell: fn agent, text, opts ->
        send(test, {:told, agent, text, opts[:key], opts[:wake]})
        Agent.get(answers, & &1)
      end
    ]

    ctx = %{dir: dir, table: table, id: id, intake: intake, clock: clock, answers: answers}
    ctx = Map.merge(ctx, %{opts: opts, part: start_supervised!({Backgrounds, opts})})
    # The start's own read is behind this one, so only a test's check reads its rows.
    {:ok, %{read: 0}} = Backgrounds.check(ctx.part)
    ctx
  end

  # A process that leads its group, with `file` as its stdout. It ends when its port closes.
  defp command(file, name \\ "command") do
    script = ~S(exec 3>&1 >"$1"; echo up >&3; read -r _)
    args = ["-c", script, name, file]
    port = Port.open({:spawn_executable, program!(:sh)}, [:binary, args: args])
    assert_receive {^port, {:data, "up\n"}}, scaled(5_000)
    {:os_pid, pid} = Port.info(port, :os_pid)
    {port, pid}
  end

  defp output(ctx, task), do: Path.join(ctx.dir, task <> ".output")
  defp now(ctx), do: Agent.get(ctx.clock, & &1)
  defp pass(ctx, ms), do: Agent.update(ctx.clock, &(&1 + ms))

  defp hook(ctx, event, data, session \\ "s1") do
    key = "#{event}:#{System.unique_integer([:positive])}"
    row = %{key: key, event: event, session_id: session, data: JSON.encode!(data)}
    row = Map.merge(row, %{problem: nil, hold: nil})
    {:new, _} = IntakeTable.insert(ctx.intake, "test", "work", row, now(ctx))
  end

  defp started(ctx, task, owner, more \\ %{}) do
    kept = %{"task" => task, "kind" => "bash", "command" => "mix test"}
    kept = Map.merge(kept, %{"output" => output(ctx, task), "agent_type" => "general-purpose"})
    data = %{"tool_name" => "Bash", "tool_use_id" => "tu", "background" => Map.merge(kept, more)}
    hook(ctx, "PostToolUse", if(owner, do: Map.put(data, "agent_id", owner), else: data))
  end

  defp parks(ctx, owner, tasks) do
    listed = for task <- tasks, do: %{"id" => task, "type" => "shell"}
    hook(ctx, "SubagentStop", %{"agent_id" => owner, "background_tasks" => listed})
  end

  # On a loaded host a read may pass its own bound. The part then keeps what each row said, and
  # the next read answers. So a check is made again until no row lacks its read's answer.
  defp check(ctx) do
    await(
      fn ->
        {:ok, _} = Backgrounds.check(ctx.part)
        {:ok, rows} = Backgrounds.running(ctx.part)
        if Enum.any?(rows, &unanswered?(ctx, &1)), do: {:not_yet, rows}, else: {:ok, rows}
      end,
      reads()
    )
  end

  # The bound of a few reads of the host, each of which may take 5 s.
  defp reads, do: scaled(20_000)

  # A row's first read had no answer, or the last one did not see its client, though the test's
  # reader of runs answers.
  defp unanswered?(ctx, row),
    do: row.unread == "not_read" or (row.run == "unread" and said(ctx) != :unread)

  defp said(%{said: said}), do: Agent.get(said, & &1)
  defp said(_ctx), do: nil

  # A process that plays the session's, on its row. The clock goes to its start, since the hooks it
  # posts come after it. Answers its port and the time.
  defp session_runs(ctx) do
    {port, pid} = command("/dev/null", "session")
    {:ok, procs} = Holder.Process.new(programs(), ctx.opts[:holder])
    read = fn -> Processes.read(procs, []) end
    {:ok, %{procs: %{^pid => %{start: start}}}} = await(read, reads())
    Sessions.Table.update(ctx.table, ctx.id, pid: pid, proc_start: start)
    at = System.os_time(:millisecond)
    pass(ctx, at - now(ctx))
    {port, at}
  end

  defp running(ctx) do
    check(ctx)
    {:ok, rows} = Backgrounds.running(ctx.part, "app-main")
    rows
  end

  # A process ends a moment after its port closes.
  defp none_runs(ctx) do
    await(
      fn ->
        case running(ctx) do
          [] -> {:ok, []}
          rows -> {:not_yet, rows}
        end
      end,
      reads()
    )
  end

  test "a subagent's command is listed with its owner and pid, and left out once it ended", ctx do
    {port, pid} = command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    assert [row] = running(ctx)

    assert row == %{
             agent: "app-main",
             task: "b1",
             kind: "bash",
             command: "mix test",
             owner: "a1",
             owner_type: "general-purpose",
             pid: pid,
             unread: nil,
             started_at: @t0,
             parked_at: nil,
             looks_like: nil,
             cancels_run: false,
             stop: nil,
             found: "call",
             left_at: nil,
             named: 0,
             named_at: nil,
             kept_until: nil,
             kept_by: nil,
             kept_why: nil,
             run: nil,
             run_at: nil
           }

    assert_received {:cue, %{topic: "backgrounds", ids: [_]}}
    assert {:ok, []} = Backgrounds.running(ctx.part, "app-other")
    assert {:ok, [_]} = Backgrounds.running(ctx.part)
    refute_received {:told, _, _, _, _}

    Port.close(port)
    none_runs(ctx)
  end

  test "a park tells the agent of each command once, and wakes it once past the bound", ctx do
    {_, pid} = command(output(ctx, "b1"))
    command(output(ctx, "b2"))
    started(ctx, "b1", "a1")
    started(ctx, "b2", "a1")
    parks(ctx, "a1", ["b1", "b2"])
    check(ctx)
    refute_received {:told, _, _, _, _}

    pass(ctx, 10_000)
    check(ctx)
    assert_received {:told, "app-main", text, "background:s1:b1", false}
    assert_received {:told, "app-main", _, "background:s1:b2", false}
    assert text =~ "Subagent a1 (general-purpose) is parked, waiting on background command b1"
    assert text =~ "(pid #{pid}, `mix test`)"
    assert text =~ "`TaskStop b1` ends it."
    assert text =~ "`hold_wait` waits in its place"

    # It wakes, works and parks again: the bound starts again, and no notice is repeated.
    pass(ctx, 9 * @min)
    hook(ctx, "PostToolUse", %{"tool_name" => "Read", "agent_id" => "a1"})
    assert [%{parked_at: nil}, %{parked_at: nil}] = running(ctx)
    parks(ctx, "a1", ["b1", "b2"])
    pass(ctx, 9 * @min)
    check(ctx)
    refute_received {:told, _, _, _, _}

    pass(ctx, @min)
    check(ctx)
    assert_received {:told, "app-main", late, "background:s1:b1:late", true}
    assert_received {:told, "app-main", _, "background:s1:b2:late", true}
    assert late =~ "still runs 10 min after the subagent ended its turn"

    pass(ctx, 30 * @min)
    check(ctx)
    refute_received {:told, _, _, _, _}
  end

  test "a command that ended before the notice is due is told to no one", ctx do
    {port, _} = command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    assert [_] = running(ctx)
    parks(ctx, "a1", ["b1"])
    Port.close(port)
    none_runs(ctx)
    pass(ctx, 20 * @min)
    check(ctx)
    refute_received {:told, _, _, _, _}
  end

  test "an internal fork's stop, and the session's own command, park nothing", ctx do
    command(output(ctx, "b1"))
    started(ctx, "b1", nil)
    parks(ctx, "fork", ["b1"])
    pass(ctx, 20 * @min)
    assert [%{owner: nil, parked_at: nil}] = running(ctx)
    refute_received {:told, _, _, _, _}
  end

  # The framework's waiter hook runs under the session, leads its own group and has a pipe as its
  # stdout. A `Stop` that cut it would cut the agent's mail.
  test "the framework's own waiter is never listed, nor taken for a command's process", ctx do
    {waiter, _} = command("/dev/null", "caf-waiter")
    {_, pid} = command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    # A command whose output went elsewhere: the waiter is not taken in its place.
    File.write!(output(ctx, "b2"), "")
    started(ctx, "b2", "a1")

    assert [%{task: "b1", pid: ^pid}, %{task: "b2", pid: nil, unread: "not_found"}] = running(ctx)
    assert Port.info(waiter)
  end

  test "a Monitor has no pid, is told of, and ends when a later stop does not list it", ctx do
    started(ctx, "m1", "a1", %{"kind" => "monitor", "output" => nil})
    parks(ctx, "a1", ["m1"])
    pass(ctx, 10_000)
    assert [%{kind: "monitor", pid: nil, unread: "monitor"}] = running(ctx)
    assert_received {:told, _, text, "background:s1:m1", false}
    assert text =~ "its process is not known: monitor"

    hook(ctx, "Stop", %{"background_tasks" => [%{"id" => "m1"}]})
    assert [_] = running(ctx)
    hook(ctx, "Stop", %{"last_assistant_message" => "no list"})
    assert [_] = running(ctx)
    hook(ctx, "Stop", %{"background_tasks" => []}, "s2")
    assert [_] = running(ctx)
    hook(ctx, "Stop", %{"background_tasks" => []})
    assert [] = running(ctx)
  end

  test "a stop's list does not end a command that runs, nor one just started", ctx do
    command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    assert [_] = running(ctx)
    pass(ctx, @min)
    started(ctx, "m1", "a1", %{"kind" => "monitor", "output" => nil})
    hook(ctx, "Stop", %{"background_tasks" => []})
    assert [%{task: "b1"}, %{task: "m1"}] = running(ctx)
  end

  test "a command that ended before its first look ends at its own agent's stop", ctx do
    started(ctx, "b1", "a1")
    started(ctx, "b2", nil)
    assert [%{pid: nil, unread: "not_found"}, %{pid: nil}] = running(ctx)

    parks(ctx, "a1", [])
    assert [%{task: "b2"}] = running(ctx)
    hook(ctx, "Stop", %{"background_tasks" => []})
    assert [] = running(ctx)

    pass(ctx, 20 * @min)
    check(ctx)
    refute_received {:told, _, _, _, _}
  end

  test "a command with no known process ends with its session's process", ctx do
    {session, _at} = session_runs(ctx)
    started(ctx, "m1", "a1", %{"kind" => "monitor", "output" => nil})
    assert [_] = running(ctx)
    Port.close(session)
    none_runs(ctx)
  end

  test "a restart keeps the rows, tells nothing twice, and reads what came while it was down",
       ctx do
    command(output(ctx, "b1"))
    command(output(ctx, "b2"))
    started(ctx, "b1", "a1")
    parks(ctx, "a1", ["b1"])
    pass(ctx, 10_000)
    check(ctx)
    assert_received {:told, _, _, "background:s1:b1", false}

    :ok = stop_supervised(Backgrounds)
    assert {:refused, :no_backgrounds} = Backgrounds.running(ctx.part)
    started(ctx, "b2", "a2")
    parks(ctx, "a2", ["b1", "b2"])
    pass(ctx, 10 * @min)
    ctx = %{ctx | part: start_supervised!({Backgrounds, ctx.opts})}
    assert [%{task: "b1"}, %{task: "b2"}] = running(ctx)
    assert_received {:told, _, _, "background:s1:b1:late", true}
    # Never told of the park: the waking notice says both.
    assert_received {:told, _, _, "background:s1:b2:late", true}
    refute_received {:told, _, _, _, _}
  end

  test "a notice no mailbox took is owed, and a refused one is passed", ctx do
    command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    parks(ctx, "a1", ["b1"])
    check(ctx)
    pass(ctx, 10_000)

    for answer <- [{:refused, :no_mailbox}, {:unknown, {:timeout, 1}}, {:refused, :ended}] do
      Agent.update(ctx.answers, fn _ -> answer end)
      CodingAgentFramework.TestLog.capture_log(fn -> check(ctx) end)
      assert_received {:told, _, _, "background:s1:b1", false}
    end

    check(ctx)
    refute_received {:told, _, _, _, _}
  end

  test "a cue brings the record, and the notice comes by its own timer", ctx do
    :ok = stop_supervised(Backgrounds)
    clock = fn -> System.os_time(:millisecond) end
    opts = Keyword.merge(ctx.opts, settle: 20, clock: clock)
    part = start_supervised!({Backgrounds, opts})
    Agent.update(ctx.clock, fn _ -> clock.() end)
    command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    parks(ctx, "a1", ["b1"])
    :ok = Backgrounds.cue(part)
    assert_receive {:cue, %{topic: "backgrounds"}}, scaled(5_000)
    assert_receive {:told, "app-main", _, "background:s1:b1", false}, scaled(5_000)
  end

  # macOS names the file through `/private/tmp`, and a hook may name it through `/tmp`.
  test "a command is found by a link to its output file, and one with no file says so", ctx do
    {_, pid} = command(output(ctx, "b1"))
    link = output(ctx, "link")
    File.ln_s!(output(ctx, "b1"), link)
    started(ctx, "b1", "a1", %{"output" => link})
    started(ctx, "b2", "a1", %{"output" => nil})
    assert [%{pid: ^pid, unread: nil}, %{pid: nil, unread: "no_output"}] = running(ctx)
  end

  test "a session no agent runs has no row", ctx do
    hook(ctx, "PostToolUse", %{"background" => %{"task" => "b9", "kind" => "bash"}}, "stranger")
    assert running(ctx) == []
  end

  test "an ended command's row is pruned after `keep:`", ctx do
    {port, _} = command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    assert [_] = running(ctx)
    Port.close(port)
    none_runs(ctx)
    {:ok, db} = Table.open(ctx.opts[:db])
    count = fn -> CodingAgentFramework.Store.query(db, "SELECT count(*) FROM backgrounds", []) end
    assert count.() == [[1]]
    pass(ctx, 7 * 24 * 60 * @min + 1)
    check(ctx)
    assert count.() == [[0]]
  end

  # A `Stop` of the session, whose list names `tasks`, with the folder their output files are in.
  defp lists(ctx, tasks) do
    shells = for task <- tasks, do: %{"id" => task, "type" => "shell", "command" => "mix test"}
    subagent = %{"id" => "a9", "type" => "subagent", "description" => "a review"}
    pad = Path.join(ctx.dir, "scratchpad")
    hook(ctx, "Stop", %{"background_tasks" => [subagent | shells], "scratchpad_dir" => pad})
  end

  defp beside(ctx, task) do
    File.mkdir_p!(Path.join(ctx.dir, "tasks"))
    Path.join([ctx.dir, "tasks", task <> ".output"])
  end

  test "a listed command with no record is the session's own, and its agent is told once", ctx do
    {_, pid} = command(beside(ctx, "b1"))
    lists(ctx, ["b1"])
    assert [row] = running(ctx)
    assert %{task: "b1", owner: nil, pid: ^pid, found: "listed", started_at: @t0} = row
    refute_received {:told, _, _, _, _}

    # The time is held in the row: a restart in it does not start it again.
    pass(ctx, 9_000)
    :ok = stop_supervised(Backgrounds)
    ctx = %{ctx | part: start_supervised!({Backgrounds, ctx.opts})}
    check(ctx)
    refute_received {:told, _, _, _, _}
    pass(ctx, 1_000)
    check(ctx)
    assert_received {:told, "app-main", text, "background:s1:b1:own", false}
    assert text =~ "did not hear its start"
    assert text =~ "`TaskStop b1` ends it."

    lists(ctx, ["b1"])
    pass(ctx, 30 * @min)
    assert [%{started_at: @t0}] = running(ctx)
    refute_received {:told, _, _, _, _}
  end

  # A list still names a command a day after it ended.
  test "a listed command that no process is found for has no row, however often it is listed",
       ctx do
    File.write!(beside(ctx, "b1"), "done")
    lists(ctx, ["b1", "b2"])
    assert running(ctx) == []
    assert_received {:cue, %{topic: "backgrounds"}}
    lists(ctx, ["b1", "b2"])
    pass(ctx, @min)
    assert running(ctx) == []

    # With no folder named it could never be found.
    hook(ctx, "Stop", %{"background_tasks" => [%{"id" => "b3", "type" => "shell"}]})
    assert running(ctx) == []
    refute_received {:told, _, _, _, _}
  end

  test "a call heard after another agent's stop listed its command names the owner", ctx do
    {_, pid} = command(beside(ctx, "b1"))
    lists(ctx, ["b1", "b2"])
    assert [%{task: "b1", found: "listed", owner: nil}] = running(ctx)

    for task <- ["b1", "b2"], do: started(ctx, task, "a1", %{"output" => beside(ctx, task)})
    {_, late} = command(beside(ctx, "b2"))
    assert [%{pid: ^pid} = b1, %{pid: ^late} = b2] = running(ctx)
    for row <- [b1, b2], do: assert(%{owner: "a1", found: "call", started_at: @t0} = row)

    pass(ctx, @min)
    check(ctx)
    refute_received {:told, _, _, _, _}
    parks(ctx, "a1", ["b1"])
    assert [%{parked_at: at}, %{parked_at: at}] = running(ctx)
    assert at == @t0 + @min
  end

  test "a command left by its session's process is the agent's own, which it alone may stop",
       ctx do
    {session, t0} = session_runs(ctx)
    command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    parks(ctx, "a1", ["b1"])
    assert [%{owner: "a1", left_at: nil, parked_at: ^t0}] = running(ctx)
    own = fn -> Backgrounds.stop(ctx.part, "app-main", "b1", "app-main", left: true) end
    assert own.() == {:refused, {:not_left, %{works: :task_stop, by: "app-main"}}}

    Port.close(session)

    await(
      fn ->
        case running(ctx) do
          [%{left_at: ^t0} = row] -> {:ok, row}
          rows -> {:not_yet, rows}
        end
      end,
      reads()
    )

    assert [%{owner: nil, owner_type: nil, parked_at: nil}] = running(ctx)
    pass(ctx, 10_000)
    check(ctx)
    assert_received {:told, "app-main", text, "background:s1:b1:left", false}
    assert text =~ "`TaskStop` does not know it"
    assert text =~ "`stop_background` with agent `app-main` and task `b1` ends it."

    # Neither a later list of the new process nor time says anything more.
    hook(ctx, "Stop", %{"background_tasks" => []})
    pass(ctx, 30 * @min)
    assert [%{task: "b1"}] = running(ctx)
    refute_received {:told, _, _, _, _}

    # A stop whose read had no answer may be asked again.
    assert {:ok, %{stopped: true}} = await(own, reads())
    assert running(ctx) == []
  end

  test "a hook read only after its session's process was replaced leaves its command to the agent",
       ctx do
    # The new process starts 1 min after these calls, and does not know their commands. It has the
    # host's real time, so the calls do too: from `@t0` on, the 1 h bound would have passed.
    t0 = System.os_time(:millisecond) - @min
    pass(ctx, t0 - now(ctx))
    {_, pid} = command(output(ctx, "b1"))
    started(ctx, "b1", "a1")
    started(ctx, "ended", nil)
    {_session, at} = session_runs(ctx)
    assert at >= t0 + @min
    hook(ctx, "Stop", %{"background_tasks" => []})
    started(ctx, "b2", "a2")
    command(output(ctx, "b2"))

    assert [%{task: "b1", pid: ^pid, owner: nil, left_at: ^at, started_at: ^t0} | _] =
             running(ctx)

    pass(ctx, 10_000)
    check(ctx)
    assert_received {:told, "app-main", _text, "background:s1:b1:left", false}
    refute_received {:told, _, _, _, _}

    own = fn -> Backgrounds.stop(ctx.part, "app-main", "b1", "app-main", left: true) end
    assert {:ok, %{stopped: true}} = await(own, reads())
  end

  # Every notice since the last call, as who was told, the key's end, and whether it wakes.
  defp notices do
    receive do
      {:told, agent, _text, "background:s1:" <> key, wake} -> [{agent, key, wake} | notices()]
    after
      0 -> []
    end
  end

  defp starts(ctx, task, owner) do
    command(output(ctx, task))
    started(ctx, task, owner)
    check(ctx)
  end

  test "a main's command is named at 1 h, 2 h and 4 h, and the row tells the operator", ctx do
    starts(ctx, "b1", nil)
    pass(ctx, 60 * @min - 1)
    assert [%{named: 0, named_at: nil}] = running(ctx)
    pass(ctx, 1)
    check(ctx)
    assert_received {:told, "app-main", text, "background:s1:b1:bound:1", false}
    assert text =~ "has run for 60 min"
    assert text =~ "`keep_background` with task `b1`, a time and why"
    assert text =~ "`TaskStop b1` ends it."
    check(ctx)
    pass(ctx, 59 * @min)
    assert [%{named: 1}] = running(ctx)
    assert notices() == []

    pass(ctx, @min)
    assert [%{named: 2, named_at: at}] = running(ctx)
    assert at == @t0 + 120 * @min
    assert notices() == [{"app-main", "b1:bound:2", false}]

    # Seven hours passed while the part was down: one notice, and the next 4 h after it.
    :ok = stop_supervised(Backgrounds)
    pass(ctx, 7 * 60 * @min)
    ctx = %{ctx | part: start_supervised!({Backgrounds, ctx.opts})}
    assert [%{named: 3}] = running(ctx)
    assert notices() == [{"app-main", "b1:bound:3", false}]
    pass(ctx, 4 * 60 * @min - 1)
    assert [%{named: 3}] = running(ctx)
    pass(ctx, 1)
    assert [%{named: 4}] = running(ctx)
    assert notices() == [{"app-main", "b1:bound:4", false}]
  end

  test "a delegate's parent is told as news from the second bound, and an owed notice comes again",
       ctx do
    Sessions.Table.update(ctx.table, ctx.id, kind: "delegate", parent: "web-main")
    command(output(ctx, "b1"))
    started(ctx, "b1", nil, %{"command" => "mix test\n" <> String.duplicate("long ", 100)})
    check(ctx)
    pass(ctx, 60 * @min)
    check(ctx)
    assert notices() == [{"app-main", "b1:bound:1", false}]

    pass(ctx, 60 * @min)
    Agent.update(ctx.answers, fn _ -> {:refused, :no_mailbox} end)
    assert [%{named: 1}] = running(ctx)
    assert notices() == [{"app-main", "b1:bound:2", false}]
    Agent.update(ctx.answers, fn _ -> {:ok, {:queued, 1}} end)
    assert [%{named: 2}] = running(ctx)
    assert_received {:told, "app-main", _, "background:s1:b1:bound:2", false}
    assert_received {:told, "web-main", text, "background:s1:b1:bound:2:parent", :news}
    assert text =~ "of your delegate app-main has run for 120 min"
    assert text =~ "`stop_background` with agent `app-main` and task `b1` ends it."
    assert [_, line, _] = String.split(text, "`", parts: 3)
    assert String.length(line) <= 120 and not String.contains?(text, "\n")
  end

  test "a keep quiets the bounds and the waking notice until its end, then each comes once",
       ctx do
    starts(ctx, "b1", "a1")
    parks(ctx, "a1", ["b1"])
    pass(ctx, 10_000)
    check(ctx)
    assert notices() == [{"app-main", "b1", false}]

    keep = &Backgrounds.keep(ctx.part, "app-main", &1, "app-main", &2)
    assert keep.("b1", timeout: 9, why: " ") == {:refused, {:bad, :why}}
    assert keep.("b1", timeout: 0, why: "soak") == {:refused, {:bad, :timeout}}
    assert keep.("b1", timeout: 24 * 60 * @min + 1, why: "soak") == {:refused, {:bad, :timeout}}
    assert keep.("b9", timeout: 9, why: "soak") == {:refused, :no_task}

    assert {:ok, _} = keep.("b1", timeout: 9, why: "soak")
    until = @t0 + 10_000 + 300 * @min
    assert keep.("b1", timeout: 300 * @min, why: "a soak") == {:ok, %{kept: "b1", until: until}}
    pass(ctx, 300 * @min - 1)
    assert [row] = running(ctx)
    assert %{kept_until: ^until, kept_by: "app-main", kept_why: "a soak", named: 0} = row
    assert notices() == []

    pass(ctx, 1)
    assert [%{named: 1}] = running(ctx)

    assert notices() == [{"app-main", "b1:late", true}, {"app-main", "b1:bound:1", false}]
  end

  test "a Monitor is named, and a command whose process was not found is not", ctx do
    started(ctx, "m1", nil, %{"kind" => "monitor", "output" => nil})
    started(ctx, "b1", nil)
    pass(ctx, 60 * @min)
    assert [%{task: "m1", named: 1}, %{task: "b1", named: 0, unread: "not_found"}] = running(ctx)
    assert notices() == [{"app-main", "m1:bound:1", false}]
  end

  # F-918, `BackgroundOwner.tla`'s part `runs`: a command whose `caf-run` client waits for a run.
  describe "a command with a run" do
    # The command is a shell that runs the test's own `caf-run` file, which waits as a client does.
    # `said` is what the runs' reader answers of any caller, and each ask is told to the test.
    setup ctx do
      test = self()
      file = Path.join(ctx.dir, "caf-run")
      File.write!(file, "#!#{program!(:sh)}\nread -r _\n")
      File.chmod!(file, 0o755)
      said = start_supervised!({Agent, fn -> :open end}, id: :said)

      read = fn callers ->
        send(test, {:asked, callers})
        Map.new(callers, &{&1, Agent.get(said, fn answer -> answer end)})
      end

      :ok = stop_supervised(Backgrounds)
      opts = Keyword.merge(ctx.opts, caf_run: file, open_runs: read)
      ctx = Map.merge(ctx, %{opts: opts, said: said, client: file})
      Map.put(ctx, :part, start_supervised!({Backgrounds, opts}))
    end

    defp runs_client(ctx, task) do
      script = ~S(exec 3>&1 >"$1"; echo up >&3; "$2"; read -r _)
      args = ["-c", script, "command", output(ctx, task), ctx.client]
      port = Port.open({:spawn_executable, program!(:sh)}, [:binary, args: args])
      assert_receive {^port, {:data, "up\n"}}, scaled(5_000)
      started(ctx, task, nil)

      # The client starts a moment after its shell said so.
      await(
        fn ->
          case Enum.find(running(ctx), &(&1.task == task)) do
            %{cancels_run: true} = row -> {:ok, row}
            row -> {:not_yet, row}
          end
        end,
        reads()
      )

      port
    end

    defp say(ctx, answer), do: Agent.update(ctx.said, fn _ -> answer end)

    defp restarts(ctx) do
      :ok = stop_supervised(Backgrounds)
      %{ctx | part: start_supervised!({Backgrounds, ctx.opts})}
    end

    defp asks do
      receive do
        {:asked, callers} -> [callers | asks()]
      after
        0 -> []
      end
    end

    test "WaitNamed, RestartForgets: it is not named while its run is open, then after 1 h",
         ctx do
      runs_client(ctx, "b1")
      assert [%{run: "open", run_at: @t0}] = running(ctx)
      pass(ctx, 180 * @min)
      assert [%{run: "open", named: 0}] = running(ctx)
      assert notices() == []

      # Its run ends while the part is down: the hour counts from the first look after that.
      say(ctx, :over)
      ctx = restarts(ctx)
      at = now(ctx)
      assert [%{run: "over", run_at: ^at, named: 0}] = running(ctx)
      pass(ctx, 60 * @min - 1)
      assert [%{named: 0}] = running(ctx)
      assert notices() == []
      pass(ctx, 1)
      assert [%{named: 1}] = running(ctx)
      assert_received {:told, "app-main", text, "background:s1:b1:bound:1", false}
      assert text =~ "has run for 240 min"
      assert text =~ "Its run was read over at "
      assert text =~ "If you do not have a tool named here, call `reload_tools` once."
    end

    test "SilentWaits, SilentTells: with no answer the hour starts again once, and it says so",
         ctx do
      runs_client(ctx, "b1")
      assert [%{run: "open"}] = running(ctx)
      pass(ctx, 180 * @min)
      say(ctx, :unread)
      at = now(ctx)
      assert [%{run: "unread", run_at: ^at, named: 0}] = running(ctx)
      pass(ctx, 60 * @min - 1)
      assert [%{run: "unread", run_at: ^at, named: 0}] = running(ctx)
      pass(ctx, 1)
      assert [%{named: 1}] = running(ctx)
      assert_received {:told, "app-main", text, "background:s1:b1:bound:1", false}
      assert text =~ "Whether that waits or goes on is not known"

      # SilentThenOver: the first answer after it gives a full hour. Then no answer changes nothing.
      pass(ctx, 59 * @min)
      say(ctx, :over)
      at = now(ctx)
      assert [%{run: "over", run_at: ^at}] = running(ctx)
      pass(ctx, 30 * @min)
      say(ctx, :unread)
      assert [%{run: "over", run_at: ^at, named: 1}] = running(ctx)
      pass(ctx, 30 * @min)
      assert [%{named: 2}] = running(ctx)
      assert notices() == [{"app-main", "b1:bound:2", false}]
    end

    test "one look asks once for all clients, and a command with none asks nothing", ctx do
      starts(ctx, "b0", nil)
      check(ctx)
      assert asks() == []
      runs_client(ctx, "b1")
      runs_client(ctx, "b2")
      asks()
      assert [%{run: nil}, %{run: "open"}, %{run: "open"}] = running(ctx)
      assert [[one, two]] = asks()
      assert one != two
      assert one =~ ~r/\A\d+ \S/
    end
  end
end
