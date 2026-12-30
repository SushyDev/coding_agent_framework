defmodule CodingAgentFramework.DelegatesInteractiveIdleTest do
  @moduledoc """
  A delegate that is idle with no report, or stalled, and the pass that finds it.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  @subject_idle_bound 60_000
  @subject_stall_bound 60_000

  alias CodingAgentFramework.DelegatesInteractiveSetup
  alias CodingAgentFramework.{Accounts, Delegates, Mailbox}
  alias CodingAgentFramework.{Scheduler, ScreenStandIn}
  alias CodingAgentFramework.{SessionsSetup, Transcripts}
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

  # TurnEndsBare and IdleTold, by an interactive delegate's rule: the brief's turn ended with no
  # reply, its session file reads idle, and nothing is due to it.
  test "an interactive delegate idle with no report is told to its parent once", ctx do
    Process.exit(ctx.delegates, :kill)
    opts = ctx.dopts ++ [idle_bound: @subject_idle_bound]
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Look.",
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
        cue_read(ctx, delegates)
        if state_of(delegates).idle[id], do: {:ok, 1}
      end)

    Agent.update(ctx.clock, &(&1 + 60_000))
    cue_read(ctx, delegates)
    cue_read(ctx, delegates)
    state_of(delegates)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)

    assert [%{to_agent: "main", text: notice, mode: "now"}] =
             Enum.filter(rows, &(&1.from_agent == "framework" and &1.kind == "msg"))

    assert notice =~ "Delegate #{name} is idle with no report"
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
  end

  # F-960, `Watchdog.tla`'s WorkNotStall (Break WorkCounts): the open bound ends the wait for
  # work a turn left open, and its notice tells the parent. No stall is told before it.
  test "a delegate that waits for its background command is not stalled", ctx do
    ctx = restart_with(ctx, ctx.dopts ++ [stall_bound: @subject_stall_bound, open_bound: 300_000])
    {id, name, _u, _path} = open_turn(ctx)
    shell!(ctx, Agents.get(ctx.agents, name).session_id)
    open_seen(ctx, id)

    for _ <- 1..4 do
      Agent.update(ctx.clock, &(&1 + 60_000))
      settle(ctx)
    end

    assert stalls(ctx) == []
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    Agent.update(ctx.clock, &(&1 + 60_000))
    taken? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{taken_by: "open_work"}} = cue_until(ctx, id, taken?)
    assert stalls(ctx) == []
  end

  # F-673, `Watchdog.tla`: a delegate's turn runs with no tool call and no turn end. Past the
  # stall bound its parent is told once (StallToldOnce), a restart included; an event starts
  # the time again (StallOnlyPastBound); a later stall is a new one, told too.
  test "a stalled delegate is told to its parent once per stall", ctx do
    opts = ctx.dopts ++ [stall_bound: @subject_stall_bound]
    ctx = restart_with(ctx, opts)
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    first = stall_seen(ctx, id, :none)

    # 59 s in, a tool call: 60 s from the first read is only 59 s from the call.
    Agent.update(ctx.clock, &(&1 + 59_000))
    hook!(ctx, sid)
    second = stall_seen(ctx, id, first)
    Agent.update(ctx.clock, &(&1 + 59_000))
    settle(ctx)
    assert stalls(ctx) == []

    Agent.update(ctx.clock, &(&1 + 1_000))
    settle(ctx)
    assert [%{to_agent: "main", wake: 1, mode: "now", text: text}] = stalls(ctx)
    assert text =~ "Delegate #{name} has stalled: no tool call and no turn end for at least 60 s"
    assert text =~ "its turn reads running"

    settle(ctx)
    ctx = restart_with(ctx, opts)
    ^second = stall_seen(ctx, id, :none)
    Agent.update(ctx.clock, &(&1 + 60_000))
    settle(ctx)
    assert [_] = stalls(ctx)

    hook!(ctx, sid)
    stall_seen(ctx, id, second)
    Agent.update(ctx.clock, &(&1 + 60_000))
    settle(ctx)
    assert [_, _] = stalls(ctx)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
  end

  # F-860b, `OneWake.tla`: each new offset of a working delegate that a settle reads replaces
  # its stall time, so ten offsets leave one pending `:deadline` timer, not one each. F-860,
  # `CueMerge.tla`: one settle answers every cue and every `:deadline` queued before it starts.
  # The trace session is this test's own: it collects the timers the process arms and counts
  # the settles it runs.
  test "ten offsets of a working delegate leave one timer, and one settle answers the queue",
       ctx do
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, stall_bound: @subject_stall_bound))
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    first = stall_seen(ctx, id, :none)

    %{wake: %{ref: before}} = state_of(ctx.delegates)
    session = :trace.session_create(:one_wake, self(), [])
    1 = :trace.process(session, ctx.delegates, true, [:call, :arity])
    armed = [{[:_, :_, :deadline, :_], [], [{:return_trace}]}]
    1 = :trace.function(session, {:erlang, :send_after, 4}, armed, [])
    1 = :trace.function(session, {Delegates, :settle, 1}, true, [:local])

    # Each offset a second later on the app's clock, so each stall time is a new one.
    Enum.reduce(1..10, first, fn _, offset ->
      Agent.update(ctx.clock, &(&1 + 1_000))
      hook!(ctx, sid)
      stall_seen(ctx, id, offset)
    end)

    trace_delivered(ctx.delegates)
    %{wake: %{ref: last}} = state_of(ctx.delegates)
    refs = armed_refs([before])
    assert length(refs) > 1
    assert Enum.filter(refs, &is_integer(Process.read_timer(&1))) == [last]
    trace_count({Delegates, :settle, 1})

    :sys.suspend(ctx.delegates)

    for _ <- 1..100 do
      send(ctx.delegates, :deadline)
      Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    end

    :sys.resume(ctx.delegates)
    state_of(ctx.delegates)
    trace_delivered(ctx.delegates)
    # One for all two hundred; a wake of `again/1` that fires after its read brings one more.
    assert trace_count({Delegates, :settle, 1}) in 1..2
    :trace.session_destroy(session)
  end

  # F-860b: a stall is told at its bound by the one wake alone. 59 s in on the app's clock, a
  # settle arms the wake at the bound, the least wait from now; no cue comes after it.
  test "a stall is told at its bound by the one wake, with no cue", ctx do
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, stall_bound: @subject_stall_bound))
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    stall_seen(ctx, id, :none)
    %{idle: %{^id => %{since: since}}} = state_of(ctx.delegates)

    Agent.update(ctx.clock, &(&1 + 59_000))
    assert %{wake: %{at: at}} = settle(ctx)
    assert at <= since + 60_000
    assert stalls(ctx) == []
    Agent.update(ctx.clock, &(&1 + 1_000))
    assert {:ok, [_]} = await(fn -> nonempty(stalls(ctx)) end)
  end

  # F-860b: a stall notice `Mailbox` did not answer at its bound is owed. The settle that tried
  # it keeps `again_at`, so the next settle tells it, with no cue after the first try.
  test "a stall notice not answered at its bound is told by the next wake, with no cue", ctx do
    ctx = stall_at_bound(ctx, {:unknown, :stand_in})
    assert %{again_at: again, wake: %{ref: ref}} = settle(ctx)
    assert_receive {:not_taken, "stall:" <> _}, scaled(5_000)
    assert is_integer(again) and is_integer(Process.read_timer(ref))
    assert {:ok, [_]} = await(fn -> nonempty(stalls(ctx)) end)
  end

  # F-860b: a refused stall notice, as for a parent that has ended, does not change at the next
  # try. It is tried again after the rest of 60 s on the app's clock, not at each least wait.
  test "a stall notice refused at its bound is tried again after the rest", ctx do
    ctx = stall_at_bound(ctx, {:refused, :stand_in})
    assert %{again_at: nil, wake: %{ref: ref, at: at}} = settle(ctx)
    assert_receive {:not_taken, "stall:" <> _}, scaled(5_000)
    assert at == Agent.get(ctx.clock, & &1) + 60_000
    assert is_integer(Process.read_timer(ref))
  end

  # A working delegate under a stand-in `Mailbox` that answers its first stall notice with
  # `answer`, its stall seen, and the app's clock at the stall bound of 60 s.
  defp stall_at_bound(ctx, answer) do
    standin =
      start_supervised!({DelegatesInteractiveSetup.NotTakenStall, {ctx.mailbox, self(), answer}})

    ctx =
      restart_with(
        ctx,
        Keyword.merge(ctx.dopts, stall_bound: @subject_stall_bound, mailbox: standin)
      )

    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    stall_seen(ctx, id, :none)
    Agent.update(ctx.clock, &(&1 + 60_000))
    ctx
  end

  # F-722, F-918, `Watchdog.tla`'s WaitNotStall (Breaks WaitCounts and QueueOnly): the delegate's
  # turn ended with a heavy run open whose lease ask the `Scheduler` holds queued, the one slot
  # held by other work. It waits; it is not stalled. Past both bounds while queued, and again
  # while its job goes on, its parent is told nothing and its row stays running. Once the lease
  # is released, the stall and open bounds count from there.
  test "a delegate whose run waits or goes on is not stalled, and its bounds count after",
       ctx do
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    {:ok, work} = Agent.start_link(fn -> %{} end)
    # A day: longer than the eight hours of the test's run.
    max_wait = 86_400_000

    sched =
      start_supervised!({
        Scheduler,
        db: Path.join(ctx.dir, "leases.db"),
        host: "test",
        resources: %{"slot" => 1},
        holders: %{"run" => each_key(&Agent.get(work, fn m -> Map.get(m, &1, :live) end))},
        max_wait: max_wait,
        clock: ctx.dopts[:clock]
      })

    run = fn id, module ->
      %{id: id, class: :heavy, module: module, account: nil, units: %{"slot" => 1}}
      |> Map.put(:holder, {"run", id})
    end

    assert {:ok, _} = Scheduler.request(sched, run.("run:other", "other"))
    assert {:queued, %{position: 1}} = Scheduler.request(sched, run.("run:tu-1", name))
    held = &Scheduler.open_runs(sched, module: &1, timeout: &2)
    assert {:ok, %{open: [%{id: "run:tu-1", state: :queued}]}} = held.(name, 5_000)

    # As `Runs.Open.agent/3` answers: the runs' ids.
    runs = fn name, ms ->
      with {:ok, %{open: open} = read} <- held.(name, ms),
           do: {:ok, %{read | open: Enum.map(open, & &1.id)}}
    end

    opts = [stall_bound: @subject_stall_bound, open_bound: 100_000, scheduler: sched, runs: runs]
    opts = ctx.dopts ++ opts
    ctx = restart_with(ctx, opts)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)

    {:ok, _} = await(fn -> if Map.has_key?(settle(ctx).open_work, id), do: {:ok, true} end)
    offset = stall_seen(ctx, id, :none)

    # Four hours in the queue: no stall told, and the open bound does not settle the row.
    Agent.update(ctx.clock, &(&1 + 14_400_000))
    settle(ctx)
    assert stalls(ctx) == []
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert %{key: {:stall, ^offset}, told: false} = settle(ctx).idle[id]

    # The slot's holder ends; the queued ask is granted now.
    Agent.update(work, &Map.put(&1, "run:other", :ended))
    Scheduler.cue(sched, %{topic: "jobs"})
    assert_receive {:lease, "run:tu-1", {:ok, _}}, scaled(5_000)
    assert {:ok, %{open: [%{id: "run:tu-1", state: :held}]}} = held.(name, 5_000)

    # Four hours of its job: the same.
    Agent.update(ctx.clock, &(&1 + 14_400_000))
    settle(ctx)
    assert stalls(ctx) == []
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    # Its job ends, and its lease is released now.
    Agent.update(work, &Map.put(&1, "run:tu-1", :ended))
    Scheduler.cue(sched, %{topic: "jobs"})
    now = ctx.dopts[:clock].()
    over = {:ok, %{open: [], ended: now}}
    assert {:ok, _} = await(fn -> if runs.(name, 5_000) == over, do: {:ok, over} end)
    settle(ctx)

    Agent.update(ctx.clock, &(&1 + 59_000))
    settle(ctx)
    assert stalls(ctx) == []

    # The ask is made again a rest after the last one, at the stall's bound here.
    Agent.update(ctx.clock, &(&1 + 1_000))
    settle(ctx)
    assert [%{text: text}] = stalls(ctx)
    assert text =~ "Delegate #{name} has stalled: no tool call and no turn end for at least 60 s"
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    # 100 s from the run's end, not from the turn's first read hours ago, the open bound is
    # reached. Its row's runs were asked 40 s before, so it ends at the next ask (F-927).
    Agent.update(ctx.clock, &(&1 + 40_000))
    settle(ctx)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    Agent.update(ctx.clock, &(&1 + 20_000))

    assert {:ok, %{taken_by: "open_work", text: notice}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    assert notice =~ "no turn closed it within 100 s"
  end

  # F-877, `Watchdog.tla`'s WaitNotStall: the pass asks for a row's runs only once its stall
  # bound is due, again a rest later while one is open, and tells no stall for it.
  test "the pass asks for a row's open runs only once its stall bound is due", ctx do
    # No work open after its turn, so the open bound asks for no runs: only the pass does.
    {id, sid} = idle_delegate(ctx, "unit/one")
    %{name: name} = Table.get(ctx.dtable, id)
    open = {:ok, %{open: ["run:tu-1"], ended: nil}}
    runs = start_supervised!({DelegatesInteractiveSetup.Waits, {self(), open}})

    opts = [
      stall_bound: @subject_stall_bound,
      runs: &DelegatesInteractiveSetup.Waits.agent(runs, &1, &2)
    ]

    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    stall_seen(ctx, id, :none)
    Agent.update(ctx.clock, &(&1 + 59_000))
    settle(ctx)
    refute_received {:asked, ^name}

    Agent.update(ctx.clock, &(&1 + 1_000))
    settle(ctx)
    assert_received {:asked, ^name}
    settle(ctx)
    refute_received {:asked, ^name}
    assert stalls(ctx) == []

    # Over 30 s on: the next ask, a rest after the last, starts the bound at the run's end.
    ended = Agent.get_and_update(ctx.clock, &{&1 + 30_000, &1 + 60_000})
    :ok = DelegatesInteractiveSetup.Waits.set(runs, {:ok, %{open: [], ended: ended}})
    assert %{idle: %{^id => %{since: ^ended}}} = settle(ctx)
    assert_received {:asked, ^name}
    assert stalls(ctx) == []

    Agent.update(ctx.clock, &(&1 + 30_000))
    settle(ctx)
    assert_received {:asked, ^name}
    assert [_] = stalls(ctx)
  end

  # F-877, `Watchdog.tla`'s FirstRead: the pass's first read has the delegate idle at its idle
  # bound, and a turn of it runs by the row's own read just before the notice.
  test "a delegate idle in the pass's first read and busy at its second is told nothing", ctx do
    alias DelegatesInteractiveSetup.Hold
    registry = start_supervised!({Hold, {ctx.registry, self()}})
    opts = [idle_bound: @subject_idle_bound, registry: registry]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    {id, sid} = idle_delegate(ctx, "unit/one")
    {:ok, _} = await(fn -> if settle(ctx).idle[id], do: {:ok, 1} end)

    Agent.update(ctx.clock, &(&1 + 60_000))
    :ok = Hold.arm(registry, &(&1 == :read))
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    assert_receive {:holding, :read}, scaled(10_000)
    :ok = Hold.arm(registry, &(&1 == :read))
    :ok = Hold.release(registry)
    assert_receive {:holding, :read}, scaled(10_000)
    shell!(ctx, sid, "busy")
    :ok = Hold.release(registry)

    refute Map.has_key?(state_of(ctx.delegates).idle, id)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert idle_notices(ctx) == []
  end

  # F-877, `OneWake.tla`'s Need: a pass whose first read is not answered decides nothing for any
  # of its rows, and the one wake makes it again a rest later. The clock is moved to just before
  # that rest's end while the read is held; no cue comes after it.
  test "a pass whose first read is not answered is made again by the wake, with no cue", ctx do
    alias DelegatesInteractiveSetup.Hold
    projects = %{"app" => %{ctx.dopts[:projects]["app"] | cap: 2}}
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, projects: projects))
    ids = for branch <- ~w(unit/one unit/two), do: elem(idle_delegate(ctx, branch), 0)

    registry = start_supervised!({Hold, {ctx.registry, self()}})
    :ok = Hold.arm(registry, &(&1 == :read))
    held = [projects: projects, idle_bound: @subject_idle_bound, registry: registry]
    held = held ++ [read_bound: scaled(1_000)]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, held))
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    assert_receive {:holding, :read}, scaled(10_000)
    Agent.update(ctx.clock, &(&1 + 59_500))

    # The read is never answered: the pass ends with no row's state.
    assert %{idle: idle, again_at: again} = :sys.get_state(ctx.delegates, scaled(20_000))
    assert idle == %{}
    assert again == Agent.get(ctx.clock, & &1) + 500

    {:ok, _} =
      await(fn ->
        idle = state_of(ctx.delegates).idle
        if Enum.all?(ids, &match?(%{key: {:idle, _}}, idle[&1])), do: {:ok, idle}
      end)

    assert idle_notices(ctx) == []
  end

  # F-877: one read of the session files for all the pass's rows, and one of each account's.
  test "a pass over two delegates reads the session files once", ctx do
    projects = %{"app" => %{ctx.dopts[:projects]["app"] | cap: 2}}
    opts = [projects: projects, idle_bound: @subject_idle_bound]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    two = for branch <- ~w(unit/one unit/two), do: idle_delegate(ctx, branch)

    {:ok, _} =
      await(fn -> if Enum.all?(two, &settle(ctx).idle[elem(&1, 0)]), do: {:ok, 1} end)

    # An event of each session, so the pass takes in both.
    for {_id, sid} <- two, do: hook!(ctx, sid)

    session = :trace.session_create(:one_read, self(), [])
    1 = :trace.process(session, ctx.delegates, true, [:call, :arity])
    1 = :trace.function(session, {CodingAgentFramework.Registry, :read, 2}, true, [])
    1 = :trace.function(session, {CodingAgentFramework.Registry, :rows, 3}, true, [])
    1 = :trace.function(session, {Delegates, :settle, 1}, true, [:local])
    settle(ctx)
    trace_delivered(ctx.delegates)
    :trace.session_destroy(session)
    calls = traced([])
    settles = Enum.count(calls, &(&1 == {Delegates, :settle, 1}))
    # F-927: that one read is the walk's too, so a settle that picks the rows makes one in all.
    passes = Enum.count(calls, &(&1 == {CodingAgentFramework.Registry, :read, 2}))
    assert passes in 1..settles
    # The settle's look at every row's signs reads the account's files once too.
    rows = Enum.count(calls, &(&1 == {CodingAgentFramework.Registry, :rows, 3}))
    assert rows == settles + passes
  end

  # F-877: the budget's line names the calls, folds and store writes `unbounded` once held.
  test "a slow report's line names its folds and store writes", ctx do
    alias DelegatesInteractiveSetup.Hold
    {path, id} = running(ctx, "unit/one", 1)
    mailbox = start_supervised!({Hold, {ctx.mailbox, self()}})
    # The held report outlasts the budget, which still has room for the reads and folds before it.
    opts = [mailbox: mailbox, row_budget: scaled(1_000), tell_reserve: scaled(1_500)]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    :ok = Hold.arm(mailbox, &match?({:report, _, _}, &1))

    {_, log} =
      own_log(fn ->
        lines(path, [reply("m9", "Done.")])
        assert {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
      end)

    line = ~r/row #{id} \(.*\) took \d+ ms of its \d+ ms budget; .*: (mailbox_report .*)/
    assert [_, spent] = Regex.run(line, own(log, ctx.delegates))
    assert spent =~ ~r/, fold_\w+ \d+ ms/
    assert spent =~ ~r/, store_write \d+ ms/
    assert spent =~ ~r/, unbounded \d+ ms$/m
  end

  # F-903: the line of a long settle says where its time went, and nothing of a file or a text.
  test "a long settle's line says where its time went; an ordinary one logs none", ctx do
    {path, id} = running(ctx, "unit/one", 1)
    name = Table.get(ctx.dtable, id).name
    {_, log} = own_log(fn -> settle(ctx) end)
    refute own(log, ctx.delegates) =~ "Delegates' settle took"

    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, long_settle: 0, stall_bound: 86_400_000))
    settle(ctx)
    lines(path, [tool_line(2)])
    {_, log} = own_log(fn -> settle(ctx) end)

    # The settle that walked the row: a cue of its readers may have brought more.
    row = Enum.find(String.split(own(log, ctx.delegates), "\n"), &(&1 =~ " 1 walked, 1 idle"))
    assert row, log

    line =
      ~r/Delegates' settle took (\d+) ms and left \d+ messages queued: 1 rows looked at, 1 walked, 1 idle steps; the look (\d+) ms \((.*)\); asked (.*); left over (\d+) ms; slowest row (\S+) \d+ ms$/

    assert [_, total, look, signs, asked, left, ^name] = Regex.run(line, row)
    # The reads with no bound of their own are in it too, each under its name.
    for part <- ~w(transcript_places intake_marks registry_rows),
        do: assert(signs =~ "#{part} 1x")

    assert asked =~ "rows_moving 1x"
    assert asked =~ "store_read "
    assert asked =~ "transcript_read "
    refute row =~ Path.basename(path, ".jsonl") or row =~ "Look."

    # Nothing is counted twice: the times add up to the whole, but for each one's part of a ms.
    parts = for [_, ms] <- Regex.scan(~r/x (\d+) ms/, asked), do: String.to_integer(ms)
    sum = Enum.sum([String.to_integer(look), String.to_integer(left) | parts])
    assert_in_delta sum, String.to_integer(total), length(parts) + 2
  end

  # Every trace message the process made so far has come.
  defp trace_delivered(pid) do
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
  end

  # The timers the traced process armed, with `before`, oldest first.
  defp armed_refs(refs) do
    receive do
      {:trace, _, :return_from, {:erlang, :send_after, 4}, ref} -> armed_refs(refs ++ [ref])
    after
      0 -> refs
    end
  end

  defp trace_count(mfa, n \\ 0) do
    receive do
      {:trace, _, :call, ^mfa} -> trace_count(mfa, n + 1)
    after
      0 -> n
    end
  end

  # Cues until the watchdog reads a stall state at an offset other than `before`; its offset.
  defp stall_seen(ctx, id, before) do
    {:ok, offset} =
      await(fn ->
        case settle(ctx).idle[id] do
          %{key: {:stall, offset}} when offset != before and offset != nil -> {:ok, offset}
          other -> {:not_yet, other}
        end
      end)

    offset
  end

  defp stalls(ctx) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    Enum.filter(rows, &String.starts_with?(&1.reply_to || "", "key:stall:"))
  end
end
