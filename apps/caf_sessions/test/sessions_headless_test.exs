defmodule CodingAgentFramework.SessionsHeadlessTest do
  @moduledoc """
  `Sessions` with headless delegates (`docs/design.md`, "Headless delegates"): a stand-in for
  headless Claude Code (`CodingAgentFramework.HeadlessStandIn`) held by real dtach through
  `ClaudeCLI`'s wrapper, its log read by a real `Stream`, its viewer on a real tmux server, all
  in this test's own directory. Each test waits on what the stand-in writes and on the rows, and
  moves the test's clock instead of waiting for a deadline. Each names the `Start.tla` actions
  it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HeadlessStandIn, Holder, Sessions, SessionsSetup, Stream, Tmux}
  alias CodingAgentFramework.Sessions.Table

  setup {SessionsSetup, :sessions}

  test "a start is confirmed by its first event and the pid its wrapper recorded", ctx do
    # RowWritten, Held, ViewerOpened, StartDecided.
    assert {:ok, %{name: "d1", pid: pid, session_id: id}} =
             Sessions.start(ctx.sessions, "d1", ctx.account, headless(ctx, :on_message))

    assert File.ls!(Path.join(ctx.dir, "pids")) == [Integer.to_string(pid)]
    # F-227: a headless delegate is pinned to `manual`, so its requests reach the inbox.
    argv = HeadlessStandIn.argv(ctx.dir, id)
    assert ["--permission-mode", "manual"] == argv -- (argv -- ["--permission-mode", "manual"])

    assert %{status: "running", role: "delegate", session_id: ^id, pid: ^pid, viewer: "open"} =
             row = Table.get(ctx.table, "test", "d1")

    assert is_binary(row.proc_start)
    assert %{socket: "d1", session_id: ^id} = stream_row(ctx, id)

    # The viewer follows the log; it renders nothing yet.
    assert {:ok, _} =
             await(fn -> if viewer(ctx, "d1") =~ ~s("subtype":"init"), do: {:ok, :shown} end)
  end

  # F-893: read from the files as they are at the start, names only.
  test "a start keeps on its row the hook and the servers its first init should show", ctx do
    expects = fn name, hooks, servers ->
      File.write!(ctx.account.settings.delegate, JSON.encode!(%{hooks: hooks}))
      File.write!(ctx.account.mcp_config, servers)
      launch = headless(ctx, :on_message)
      assert {:ok, _} = Sessions.start(ctx.sessions, name, ctx.account, launch)
      Table.get(ctx.table, "test", name).expects
    end

    # The stand-in names no release, so the row says too that nothing was checked.
    expected = &Map.take(JSON.decode!(&1), ~w(start_hook servers))

    hook = %{type: "command", command: "true s3cret"}
    servers = JSON.encode!(%{mcpServers: %{"tools" => %{url: "http://s3cret"}, "docs" => %{}}})

    text = expects.("d1", %{SessionStart: [%{hooks: [hook]}]}, servers)
    assert expected.(text) == %{"start_hook" => true, "servers" => ["docs", "tools"]}
    refute text =~ "s3cret"

    # A group for some sources alone may not run at this start, and an empty one runs nothing.
    some = [%{matcher: "compact", hooks: [hook]}, %{hooks: []}]
    text = expects.("d2", %{SessionStart: some}, ~s({"mcpServers":{}}))
    assert expected.(text) == %{"start_hook" => false, "servers" => []}

    # A file that does not read leaves nothing to expect, and the start goes on.
    assert expects.("d3", %{SessionStart: [%{hooks: [hook]}]}, "{not json") == nil
  end

  # F-363: the wrapper moves the program's streams off the pty. With no process on it, dtach's
  # master waited in wait() and accepted no connection, so the 129th check of its socket, and
  # every one after, waited out the holder's shell. The wrapper's keeper holds the pty while the
  # program lives, and lets it go within its 1 s poll once the program has ended.
  test "a held headless delegate's socket answers every check, and goes soon after its end",
       ctx do
    assert {:ok, _} =
             Sessions.start(ctx.sessions, "d1", ctx.account, headless(ctx, :on_message))

    took =
      for _ <- 1..300 do
        began = System.monotonic_time(:millisecond)
        assert {:ok, :live} = Holder.state(ctx.holder, "d1")
        System.monotonic_time(:millisecond) - began
      end

    # A check the master does not take waits out the holder's 5 s shell.
    assert Enum.max(took) < ctx.holder.timeout

    HeadlessStandIn.kill_all(ctx.dir)
    ended = System.monotonic_time(:millisecond)
    {:ok, :absent} = await(fn -> absent(Holder.state(ctx.holder, "d1")) end, scaled(10_000))
    gone = System.monotonic_time(:millisecond) - ended

    # One poll of the keeper (1 s), and its `ps` and the master's exit on a loaded host.
    assert gone < 3_000, "socket went #{gone} ms after the program's end"
  end

  # F-312: the stand-in runs at the delegate's niceness under the pid the row records; the VM
  # keeps its own.
  @tag :linux_proc
  test "a delegate starts at its kind's niceness, and its row's pid is that process", ctx do
    vm = niceness(System.pid())
    Process.exit(ctx.sessions, :kill)
    opts = Keyword.put(ctx.opts, :nice, %{main: 3, delegate: 13})
    sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :niced))

    assert {:ok, %{pid: pid}} =
             Sessions.start(sessions, "d1", ctx.account, headless(ctx, :on_message))

    assert %{pid: ^pid} = Table.get(ctx.table, "test", "d1")
    assert File.ls!(Path.join(ctx.dir, "pids")) == [Integer.to_string(pid)]
    assert niceness(pid) == launched_nice(13)
    assert niceness(System.pid()) == vm
  end

  test "a start taken past its caller's deadline makes nothing: no row, no stream, no process",
       ctx do
    # Delegate.tla's CallerLate, CallGivesUp and Called past the deadline (F-166), the race
    # Break_Delegate_TakeStale's trace takes: the request waits in Sessions' mailbox while its
    # caller's deadline passes and its caller goes, as a timed-out or restarted Delegates' does.
    by = Agent.get(ctx.clock, & &1) + 1_000
    launch = headless(ctx, :on_message)
    :ok = :sys.suspend(ctx.sessions)

    late =
      Task.async(fn ->
        Sessions.start(ctx.sessions, "d9", ctx.account, launch, caller_deadline: by)
      end)

    assert {:ok, _} = await(fn -> queued(ctx.sessions, late.pid) end)
    Agent.update(ctx.clock, &(&1 + 1_000))
    Task.shutdown(late, :brutal_kill)
    :ok = :sys.resume(ctx.sessions)

    # Sessions takes its mailbox in order: this read is answered after the late start was taken.
    assert {:refused, :no_session} = Sessions.viewer_argv(ctx.sessions, "d9")
    assert Table.get(ctx.table, "test", "d9") == nil
    assert {:ok, _} = Stream.read(ctx.stream)
    assert {:ok, %{rows: []}} = Stream.rows(ctx.stream)
    assert File.ls(Path.join(ctx.dir, "pids")) in [{:error, :enoent}, {:ok, []}]

    # A caller still waiting is told; one in time starts the name, which nothing holds.
    assert {:refused, :caller_gone} =
             Sessions.start(ctx.sessions, "d9", ctx.account, launch, caller_deadline: by)

    assert {:ok, %{name: "d9", pid: pid}} =
             Sessions.start(ctx.sessions, "d9", ctx.account, launch, caller_deadline: by + 1)

    assert File.ls!(Path.join(ctx.dir, "pids")) == [Integer.to_string(pid)]
  end

  test "a start whose first event never comes is unknown; ReRead settles it either way", ctx do
    # StartDecided past the deadline, then ReRead: running once the init comes, stopped once
    # the socket is dead.
    {gone_dir, never} = own_dir(ctx, "gone", :never)
    # With no first line, a process that writes its init only on a line is never confirmed.
    bare = Keyword.delete(headless(ctx, :on_message), :first)
    late = Task.async(fn -> unknown_start(ctx, "late", bare) end)
    gone = Task.async(fn -> unknown_start(ctx, "gone", never) end)
    assert {:unknown, :no_first_event} = Task.await(late, scaled(20_000))
    assert {:unknown, :no_first_event} = Task.await(gone, scaled(20_000))

    assert %{status: "unknown", reason: "no_first_event", pid: nil, session_id: id} =
             Table.get(ctx.table, "test", "late")

    assert {:ok, _} = Stream.write(ctx.stream, id, {:message, "wake"})
    stream_row(ctx, id, &(&1.session_id == id))
    kill_held(ctx, gone_dir, "gone")
    cue(ctx, ctx.sessions)
    assert {:ok, %{pid: pid}} = row_when(ctx, "late", &(&1.status == "running"))
    assert alive?(pid)
    assert {:ok, _} = row_when(ctx, "gone", &(&1.status == "stopped"))
  end

  test "a stop writes end_session only after the report and the turn, and sees the exit by pid",
       ctx do
    # StopAsked, StopSettled.
    launch = headless(ctx, :on_message)

    assert {:ok, %{pid: pid, session_id: id}} =
             Sessions.start(ctx.sessions, "d3", ctx.account, launch)

    # The start's first line went in right after the hold; its turn ends at once.
    stream_row(ctx, id, & &1.idle)
    {:ok, %{uuid: u}} = Stream.write(ctx.stream, id, {:message, "ask first"})
    stream_row(ctx, id, &(&1.requests["req-" <> u].state == :held))

    # A delegate's end waits until no Mailbox row to it is open, read through `open_to:`
    # (F-125's new-2); then Stream's row decides the turn.
    Agent.update(ctx.open, &Map.put(&1, {"d3", :open}, [7]))
    assert {:refused, {:open, [7]}} = Sessions.stop(ctx.sessions, "d3", press: @press)
    assert %{status: "running"} = Table.get(ctx.table, "test", "d3")
    Agent.update(ctx.open, &Map.delete(&1, {"d3", :open}))
    assert {:refused, :turn_running} = Sessions.stop(ctx.sessions, "d3", press: @press)
    assert %{status: "running"} = Table.get(ctx.table, "test", "d3")

    assert {:ok, _} = Stream.write(ctx.stream, id, {:answer, "req-" <> u, :allow})
    stream_row(ctx, id, & &1.idle)
    assert "d3" in viewer_names(ctx)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d3", press: @press)
    refute alive?(pid)
    assert %{status: "stopped"} = Table.get(ctx.table, "test", "d3")
    # F-224's e2e-15: the viewer's `tail -F` would outlive the process; its session ends with it.
    refute "d3" in viewer_names(ctx)
    taken = ["message #{launch[:first].uuid}", "message #{u}", "answer req-#{u}", "end"]
    assert HeadlessStandIn.taken(ctx.dir) == taken
  end

  test "a resume appends to the same log, read on from the offset Stream saved", ctx do
    start = headless(ctx, :on_message)
    resume = headless(ctx, :on_message)

    assert {:ok, %{pid: first, session_id: id}} =
             Sessions.start(ctx.sessions, "d4", ctx.account, start)

    stream_row(ctx, id, & &1.idle)
    {:ok, %{uuid: u1}} = Stream.write(ctx.stream, id, {:message, "before"})
    before = stream_row(ctx, id, &(&1.messages[u1].state == :delivered and &1.idle))
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d4", press: @press)
    # The process is gone by pid; its dtach master ends a moment later.
    {:ok, :absent} = await(fn -> absent(Holder.state(ctx.holder, "d4")) end)

    assert {:ok, %{pid: second, session_id: ^id}} =
             Sessions.resume(ctx.sessions, "d4", ctx.account, id, resume)

    assert second != first
    assert %{status: "running", resume: ^id} = Table.get(ctx.table, "test", "d4")

    # F-952, `StopClaim.tla`'s EndsItsOwn: a stop of the first run leaves the second as it is.
    %{started_at: now} = resumed = Table.get(ctx.table, "test", "d4")
    late = Sessions.stop(ctx.sessions, "d4", press: @press, run: now - 1)
    assert late == {:refused, {:other_run, now}}
    assert Table.get(ctx.table, "test", "d4") == resumed

    stream_row(ctx, id, & &1.idle)
    {:ok, %{uuid: u2}} = Stream.write(ctx.stream, id, {:message, "after"})
    resumed = stream_row(ctx, id, &(&1.messages[u2].state == :delivered and &1.idle))
    assert resumed.offset > before.offset
    assert resumed.messages[u1].state == :delivered
    assert resumed.problems == 0

    log = File.read!(Path.join([Stream.dir(ctx.dir, id), "events.jsonl"]))
    assert length(String.split(log, ~s("subtype":"init"))) == 3
    # Each process read its own FIFO (new-1).
    fifos = Stream.dir(ctx.dir, id) |> File.ls!() |> Enum.filter(&(&1 =~ "in.")) |> Enum.sort()
    assert fifos == ["in.0", "in.0.open", "in.1", "in.1.open"]
    [s, r] = [start[:first].uuid, resume[:first].uuid]

    assert HeadlessStandIn.taken(ctx.dir) ==
             ["message #{s}", "message #{u1}", "end", "message #{r}", "message #{u2}"]
  end

  test "a start whose init never comes is stopped by its record, and the start is refused",
       ctx do
    # F-152: no first line, so the stand-in in the real release's shape never writes its init.
    # The stop sends SIGTERM to the held program's record; the start answers refused.
    bare = Keyword.delete(headless(ctx, :on_message), :first)
    stuck = start_task(ctx, "stuck", bare)
    assert {:ok, _} = row_when(ctx, "stuck", &(&1.viewer != nil))

    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "stuck", press: @press)
    assert {:refused, :stopped} = Task.await(stuck, scaled(5_000))
    assert %{status: "refused", reason: "stopped"} = Table.get(ctx.table, "test", "stuck")

    assert {:refused, {:not_running, "refused"}} =
             Sessions.stop(ctx.sessions, "stuck", press: @press)

    assert HeadlessStandIn.taken(ctx.dir) == []
  end

  test "a delegate that exits before any read is seen gone, since its hold was told", ctx do
    # HeldTold (Stream.tla): no read saw it live, yet Stream sees its exit (new-3).
    launch = Keyword.put(headless(ctx, :on_message), :claude, program!(true))
    assert {:unknown, :no_first_event} = unknown_start(ctx, "brief", launch)
    assert %{session_id: id} = Table.get(ctx.table, "test", "brief")
    assert %{gone: true} = stream_row(ctx, id, & &1.gone)
  end

  test "after a restart, a starting delegate is adopted when its first event comes", ctx do
    # Adopt: running.
    # No first line, so the init waits for the test's own line after the restart.
    slow = start_task(ctx, "slow", Keyword.delete(headless(ctx, :on_message), :first))
    assert {:ok, %{session_id: id}} = row_when(ctx, "slow", &(&1.viewer == "open"))
    sessions = restart(ctx, slow)
    assert %{status: "starting"} = Table.get(ctx.table, "test", "slow")

    assert {:ok, _} = Stream.write(ctx.stream, id, {:message, "go"})
    stream_row(ctx, id, &(&1.session_id == id))
    Sessions.cue(sessions, %{topic: "stream:test", ids: []})
    assert {:ok, %{pid: pid}} = row_when(ctx, "slow", &(&1.status == "running"))
    assert alive?(pid)
  end

  test "after a restart, past the deadline, a live delegate is an orphan, a dead one refused",
       ctx do
    # Adopt: orphan, refused{interrupted}.
    {dead_dir, dead_launch} = own_dir(ctx, "dead", :never)
    orphan = start_task(ctx, "orphan", headless(ctx, :never))
    dead = start_task(ctx, "dead", dead_launch)
    assert {:ok, _} = row_when(ctx, "orphan", &(&1.viewer != nil))
    assert {:ok, _} = row_when(ctx, "dead", &(&1.viewer != nil))
    Process.exit(ctx.sessions, :kill)
    assert {:unknown, {:exit, :killed}} = Task.await(orphan, scaled(5_000))
    assert {:unknown, {:exit, :killed}} = Task.await(dead, scaled(5_000))
    kill_held(ctx, dead_dir, "dead")

    advance(ctx)
    restart(ctx, nil)
    assert {:ok, %{reason: "no_first_event"}} = row_when(ctx, "orphan", &(&1.status == "orphan"))
    assert {:ok, :live} = Holder.state(ctx.holder, "orphan")
    assert {:ok, %{reason: "interrupted"}} = row_when(ctx, "dead", &(&1.status == "refused"))
  end

  test "after a restart, a stopping delegate is settled by its pid and start time", ctx do
    # StopSettled with no stop under way: stopped when gone, running when it lives.
    {gone_dir, gone_launch} = own_dir(ctx, "ended", :on_message)

    assert {:ok, _} =
             Sessions.start(ctx.sessions, "kept", ctx.account, headless(ctx, :on_message))

    assert {:ok, _} = Sessions.start(ctx.sessions, "ended", ctx.account, gone_launch)
    Process.exit(ctx.sessions, :kill)

    for name <- ~w(kept ended),
        do: Table.update(ctx.table, Table.get(ctx.table, "test", name).id, status: "stopping")

    kill_held(ctx, gone_dir, "ended")
    restart(ctx, nil)
    assert {:ok, %{pid: pid}} = row_when(ctx, "kept", &(&1.status == "running"))
    assert alive?(pid)
    assert {:ok, _} = row_when(ctx, "ended", &(&1.status == "stopped"))
  end

  test "a running delegate killed before its last reply is settled stopped, then resumed", ctx do
    # RunningSettled (F-61): gone by pid and start time, its socket dead; a live one stays.
    {dir, killed} = own_dir(ctx, "killed", :on_message)
    assert {:ok, %{session_id: id}} = Sessions.start(ctx.sessions, "killed", ctx.account, killed)

    assert {:ok, %{pid: pid}} =
             Sessions.start(ctx.sessions, "kept", ctx.account, headless(ctx, :on_message))

    kill_held(ctx, dir, "killed")

    assert {:ok, %{reason: "exited"}} =
             cued_row_when(ctx, ctx.sessions, "killed", &(&1.status == "stopped"))

    assert %{status: "running"} = Table.get(ctx.table, "test", "kept")
    assert alive?(pid)

    assert {:ok, %{session_id: ^id}} =
             Sessions.resume(ctx.sessions, "killed", ctx.account, id, headless(ctx, :on_message))

    assert %{status: "running", resume: ^id} = Table.get(ctx.table, "test", "killed")
  end

  # F-893, `Start.tla`'s StartDecided with a bare process, then EndClaimed's outcome and OffStays.
  test "a start whose hooks are off is refused, an orphan by its record, and keeps why", ctx do
    expect(ctx, ["tools"])
    {dir, launch} = own_dir(ctx, "off", :on_message)
    init(%{dir: dir}, "2.1.354", ["tools"])

    assert {:refused, {:hooks_off, "2.1.354"}} =
             Sessions.start(ctx.sessions, "off", ctx.account, launch)

    why = ~s(["hooks_off","2.1.354"])
    assert %{status: "orphan", reason: ^why, pid: pid} = Table.get(ctx.table, "test", "off")
    assert alive?(pid)
    # Recoveries is handed it at once, before the start's deadline.
    assert {:ok, [%{name: "off", record: %{pid: ^pid}}]} = Sessions.ends_owed(ctx.sessions)

    kill_held(ctx, dir, "off")
    stopped = &(&1.status == "stopped")
    assert {:ok, %{reason: ^why}} = cued_row_when(ctx, ctx.sessions, "off", stopped)

    # The next start is judged by its own first init.
    hook_ran(%{dir: dir})
    assert {:ok, _} = Sessions.start(ctx.sessions, "off", ctx.account, launch)
    assert %{status: "running", reason: nil} = Table.get(ctx.table, "test", "off")
  end

  test "a start fails when none of its servers is listed, not when one is listed as failed",
       ctx do
    expect(ctx, ["docs", "tools"])
    hook_ran(ctx)
    init(ctx, "2.1.322", [])
    launch = headless(ctx, :on_message)

    assert {:refused, {:servers_missing, ["docs", "tools"]}} =
             Sessions.start(ctx.sessions, "none", ctx.account, launch)

    init(ctx, "2.1.322", ["tools"])
    assert {:ok, _} = Sessions.start(ctx.sessions, "one", ctx.account, launch)
    refute Table.get(ctx.table, "test", "one").expects =~ "unchecked"
  end

  test "on a release with no recording a start runs, and its row says what was missing", ctx do
    expect(ctx, ["tools"])
    init(ctx, "9.9.9", ["tools"])
    launch = headless(ctx, :on_message)
    assert {:ok, _} = Sessions.start(ctx.sessions, "new", ctx.account, launch)
    assert %{status: "running", expects: expects} = Table.get(ctx.table, "test", "new")
    assert %{"unchecked" => "9.9.9", "missing" => missing} = JSON.decode!(expects)
    assert missing =~ "without the hooks"
  end

  # Adopt, for a restart between the hold and the confirm: the init comes with no Sessions there.
  test "after a restart a start whose hooks are off is an orphan, an older build's row runs",
       ctx do
    expect(ctx, ["tools"])
    init(ctx, "2.1.354", ["tools"])
    {claude, gate} = gated(ctx, HeadlessStandIn.write!(ctx.dir, :on_message))
    launch = Keyword.put(headless(ctx, :on_message), :claude, claude)
    tasks = for name <- ~w(off old), do: start_task(ctx, name, launch)
    for name <- ~w(off old), do: assert({:ok, _} = row_when(ctx, name, &(&1.viewer != nil)))
    Process.exit(ctx.sessions, :kill)
    for task <- tasks, do: assert({:unknown, {:exit, :killed}} = Task.await(task, scaled(5_000)))

    # A row written before `expects` was kept has none.
    Table.update(ctx.table, Table.get(ctx.table, "test", "old").id, expects: nil)
    File.write!(gate, "")

    for name <- ~w(off old) do
      id = Table.get(ctx.table, "test", name).session_id
      stream_row(ctx, id, &(&1.session_id == id))
    end

    restart(ctx, nil)
    assert {:ok, %{reason: why}} = row_when(ctx, "off", &(&1.status == "orphan"))
    assert why == ~s(["hooks_off","2.1.354"])
    assert {:ok, %{reason: nil}} = row_when(ctx, "old", &(&1.status == "running"))
  end

  # ReRead: the start answered unknown at its deadline, before any init.
  test "an unknown start whose init then shows its hooks off is an orphan, never running", ctx do
    expect(ctx, [])
    init(ctx, "2.1.354", [])
    {claude, gate} = gated(ctx, HeadlessStandIn.write!(ctx.dir, :on_message))
    launch = Keyword.put(headless(ctx, :on_message), :claude, claude)
    assert {:unknown, :no_first_event} = unknown_start(ctx, "late", launch)
    # No init yet says nothing of the hooks.
    cue(ctx, ctx.sessions)
    assert {:ok, []} = Sessions.ends_owed(ctx.sessions)
    assert %{status: "unknown"} = Table.get(ctx.table, "test", "late")

    File.write!(gate, "")
    assert {:ok, row} = cued_row_when(ctx, ctx.sessions, "late", &(&1.status != "unknown"))
    assert %{status: "orphan", reason: ~s(["hooks_off","2.1.354"])} = row
  end

  # The files a headless launch names: a SessionStart hook for every start, and `servers`.
  defp expect(ctx, servers) do
    hooks = %{SessionStart: [%{hooks: [%{type: "command", command: "true"}]}]}
    File.write!(ctx.account.settings.delegate, JSON.encode!(%{hooks: hooks}))
    servers = Map.new(servers, &{&1, %{}})
    File.write!(ctx.account.mcp_config, JSON.encode!(%{mcpServers: servers}))
  end

  # What the stand-in's init says, each server as failed: listed is enough.
  defp init(ctx, release, servers) do
    listed = JSON.encode!(for name <- servers, do: %{name: name, status: "failed"})
    text = ~s(,"claude_code_version":"#{release}","mcp_servers":#{listed})
    File.write!(Path.join(ctx.dir, "init_fields"), text)
  end

  defp hook_ran(ctx) do
    line = ~s({"type":"system","subtype":"hook_started","hook_event":"SessionStart"})
    File.write!(Path.join(ctx.dir, "before_init"), line)
  end

  defp start_task(ctx, name, launch),
    do: Task.async(fn -> Sessions.start(ctx.sessions, name, ctx.account, launch) end)

  # A start that waits for its first event until the test's clock passes its deadline.
  defp unknown_start(ctx, name, launch) do
    task = start_task(ctx, name, launch)
    {:ok, _} = row_when(ctx, name, &(&1.viewer != nil))
    advance(ctx)
    Task.await(task, scaled(5_000))
  end

  defp advance(ctx), do: Agent.update(ctx.clock, &(&1 + 60_000))

  # The tmux sessions on the test's own server: each viewer is one, named as its agent.
  defp viewers(ctx) do
    with {:ok, panes} <- Tmux.list_panes(ctx.server),
         do: {:ok, %{sessions: for(%{session: s} <- panes, do: s)}}
  end

  # After the last session ends the server goes too: no server is no viewer.
  defp viewer_names(ctx) do
    case viewers(ctx) do
      {:ok, %{sessions: names}} -> names
      {:refused, :no_server} -> []
    end
  end

  # Kills this test's Sessions mid-call, then starts another on the same table and Stream.
  defp restart(ctx, call) do
    if Process.alive?(ctx.sessions), do: Process.exit(ctx.sessions, :kill)
    if call, do: {:unknown, {:exit, :killed}} = Task.await(call, scaled(5_000))
    child = {Sessions, ctx.opts}
    start_supervised!(Supervisor.child_spec(child, id: :again, restart: :temporary))
  end

  # Stream reads, and its cue reaches Sessions as the embedding app would wire it.
  defp cue(ctx, sessions) do
    {:ok, _} = Stream.read(ctx.stream)
    send_cue(sessions)
  end

  defp send_cue(sessions), do: Sessions.cue(sessions, %{topic: "stream:test", ids: []})

  # `row_when/3`, with a cue at each poll before the row is read, as a host's sampler cues at
  # each read: a settle that decided nothing at one cue (a read that failed under load) is taken
  # again at the next, within the same 10 s. A read that fails is the next poll's to retry.
  defp cued_row_when(ctx, sessions, name, ready?) do
    cue = fn ->
      _ = Stream.read(ctx.stream)
      send_cue(sessions)
    end

    await_cued(sessions, cue, fn -> row_ready(ctx, name, ready?) end, scaled(10_000))
  end

  # A stand-in in a directory of its own, so the test can end just it, by its pid.
  defp own_dir(ctx, name, mode) do
    dir = Path.join(ctx.dir, name)
    File.mkdir_p!(dir)
    on_exit(fn -> end_recorded(dir) end)
    {dir, Keyword.put(headless(ctx, mode), :claude, HeadlessStandIn.write!(dir, mode))}
  end

  defp kill_held(ctx, dir, name) do
    pids = Path.join(dir, "pids")
    {:ok, _} = await(fn -> if File.ls!(pids) != [], do: {:ok, :recorded} end)
    HeadlessStandIn.kill_all(dir)
    {:ok, :absent} = await(fn -> absent(Holder.state(ctx.holder, name)) end, scaled(10_000))
  end

  defp absent({:ok, :absent}), do: {:ok, :absent}
  defp absent(other), do: {:not_yet, other}

  defp row_when(ctx, name, ready?),
    do: await(fn -> row_ready(ctx, name, ready?) end, scaled(10_000))

  defp row_ready(ctx, name, ready?) do
    row = Table.get(ctx.table, "test", name)
    if row && ready?.(row), do: {:ok, row}, else: row
  end

  # Reads until Stream's row of session `id` satisfies `ok?`, and answers it.
  # The call of `caller` waits in `sessions`' mailbox, not yet taken.
  defp queued(sessions, caller) do
    {:messages, messages} = Process.info(sessions, :messages)
    if Enum.any?(messages, &match?({:"$gen_call", {^caller, _}, _}, &1)), do: {:ok, caller}
  end

  # Waits on Stream's own announced read (F-183's new-6), never on a timer.
  defp stream_row(ctx, id, ok? \\ fn _ -> true end), do: stream_until(ctx, id, ok?)

  # What the viewer pane of `session` shows, from this test's own tmux server.
  defp viewer(ctx, session) do
    socket = Path.join(ctx.dir, "tmux.sock")
    args = ["-S", socket, "capture-pane", "-p", "-t", "=#{session}:"]
    {out, _} = System.cmd(program!(:tmux), args, stderr_to_stdout: true)
    out
  end
end
