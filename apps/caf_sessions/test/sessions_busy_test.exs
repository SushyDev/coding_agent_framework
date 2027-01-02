defmodule CodingAgentFramework.SessionsBusyTest.Between do
  @moduledoc """
  Stands between `Sessions` and `Stream`, so a test decides whether a read gets its answer. Each
  read is told to the test.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))
  def answers(between, answers?), do: GenServer.call(between, {:answers, answers?}, 20_000)

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:answers, answers?}, _from, state),
    do: {:reply, :ok, %{state | answers?: answers?}}

  def handle_call(request, _from, state) do
    if request in [:read, :rows], do: send(state.test, {:read, state.answers?})

    {:reply,
     if(state.answers?,
       do: GenServer.call(state.stream, request, 20_000),
       else: {:unknown, :silent}
     ), state}
  end
end

defmodule CodingAgentFramework.SessionsBusyTest do
  @moduledoc """
  A busy store never ends `Sessions` (F-790, `Start.tla`'s F-790 section). Another connection
  holds the file's write lock, as on a loaded host. A message whose write meets it is owed, the
  look sends it again, and a caller is answered at its deadline. Here the look runs only when
  the test sends it, so each test decides when the owed message is sent again.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestLog, only: [capture_log: 1]
  import CodingAgentFramework.TestHost

  alias __MODULE__.Between

  alias CodingAgentFramework.{
    Acts,
    HeadlessStandIn,
    Holder,
    Registry,
    Sessions,
    SessionsSetup,
    Store,
    Stream
  }

  alias CodingAgentFramework.{Inlet, ScreenStandIn, Tmux}
  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.Sessions.{Agents, Table}

  @moduletag :capture_log

  setup {SessionsSetup, :sessions}

  setup ctx do
    Process.exit(ctx.sessions, :kill)
    repo = Path.join(ctx.dir, "repo")
    git!(ctx, ["init", "-q", "-b", "main", repo])

    git!(ctx, [
      "-C",
      repo,
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@t",
      "commit",
      "-qm",
      "init",
      "--allow-empty"
    ])

    remote = Path.join(ctx.dir, "remote.git")
    git!(ctx, ["clone", "-q", "--bare", repo, remote])
    git!(ctx, ["-C", repo, "remote", "add", "origin", remote])
    {:ok, repo: repo, db: Path.join(ctx.dir, "caf.db"), sessions: own_sessions(ctx)}
  end

  test "Repay: a tree's answer that met the busy store is written once it is free", ctx do
    start = tree_start(ctx, "w1")
    {:ok, held} = await(fn -> Store.hold(ctx.db) end)
    go(ctx, "w1")
    assert {:ok, [{_ref, {_how, :ok}}]} = owed(ctx)

    :ok = Store.let_go(held)
    send(ctx.sessions, :look)
    assert {:ok, %{name: "w1"}} = Task.await(start, scaled(30_000))
    assert %{status: "running", worktree: "added; not trusted: " <> _} = row(ctx, "w1")
    assert %{owed: [], pending: %{}} = state_of(ctx.sessions)
  end

  test "OwedPast: past the deadline the caller is answered, and the row is decided later", ctx do
    start = tree_start(ctx, "w2")
    {:ok, held} = await(fn -> Store.hold(ctx.db) end)
    go(ctx, "w2")
    assert {:ok, [_]} = owed(ctx)

    Agent.update(ctx.clock, &(&1 + 3_600_000))
    send(ctx.sessions, :look)
    assert {:unknown, :deadline} = Task.await(start, scaled(30_000))
    assert Process.alive?(ctx.sessions)

    :ok = Store.let_go(held)
    send(ctx.sessions, :look)
    assert {:ok, %{worktree: "kept"}} = row_when(ctx, "w2", &(&1.status == "refused"))
  end

  # F-818 (`StartQueue.tla`'s late Take and SSettle): the start wrote its row and holds its
  # process, and the check's write meets the busy store past the deadline. The call answers
  # `deadline`, never `store_busy`, which would read as nothing made; the row stays starting,
  # and the owed settle reads it running once the store is free. No worktree: the hold is in
  # the call itself.
  test "a start whose check is owed past its deadline answers deadline, then runs", ctx do
    {claude, gate} = gated(ctx, HeadlessStandIn.write!(ctx.dir, :on_message))
    launch = Keyword.put(headless(ctx, :on_message), :claude, claude)
    start = Task.async(fn -> Sessions.start(ctx.sessions, "late", ctx.account, launch) end)
    # Held, its first line written; no init comes before the gate opens.
    assert {:ok, %{deadline: deadline}} = await(fn -> held_start(ctx, "late") end, scaled(20_000))

    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
    File.write!(gate, "")
    Agent.update(ctx.clock, &max(&1, deadline))
    assert {:ok, owed} = owed(ctx)
    assert {:check, "late"} in owed

    send(ctx.sessions, :look)
    assert {:unknown, :deadline} = Task.await(start, scaled(30_000))
    assert %{status: "starting", session_id: sid} = row(ctx, "late")
    # The answer also sent `Sessions` its own `:deadline` settle, made owed by the held store.
    # Suspended past it, `Sessions` settles nothing at the let-go, before the init is read.
    :ok = :sys.suspend(ctx.sessions, 20_000)

    :ok = Store.let_go(held)
    # Read before the settle: a row past its deadline with no init read becomes an orphan.
    stream_until(ctx, sid, &(&1.session_id == sid), scaled(20_000))
    assert %{status: "starting"} = row(ctx, "late")
    :ok = :sys.resume(ctx.sessions, 20_000)

    # The look sends an owed `:deadline` settle again; a stream cue settles the delegate too.
    assert {:ok, %{pid: pid}} =
             await(
               fn ->
                 send(ctx.sessions, :look)
                 Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
                 :sys.get_state(ctx.sessions, scaled(20_000))
                 if (r = row(ctx, "late")).status == "running", do: {:ok, r}, else: r
               end,
               scaled(20_000)
             )

    assert alive?(pid)
    # One process: the stand-in took the first line once.
    assert [_] = HeadlessStandIn.taken(ctx.dir)
  end

  # The process ends and a settle writes the row stopped before the owed late write runs:
  # that write reads the row again and is dropped, so `no_exit` never covers the stopped row.
  test "a stop's late write owed at its deadline is dropped once the row moved on", ctx do
    {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, "deaf", ctx.account, launch(ctx, :at_start))
    assert {:ok, %{status: 0}} = kill(pid, "-STOP")
    stop = Task.async(fn -> Sessions.stop(ctx.sessions, "deaf", press: @press) end)
    assert {:ok, _} = row_when(ctx, "deaf", &(&1.status == "stopping"))
    assert {:ok, _} = await(fn -> stopping(ctx, "deaf") end)

    {:ok, held} = await(fn -> Store.hold(ctx.db) end)
    Agent.update(ctx.clock, &(&1 + 60_000))
    assert {:ok, [{:check, "deaf"}]} = owed(ctx)
    send(ctx.sessions, :look)
    assert {:unknown, :deadline} = Task.await(stop, scaled(30_000))
    # The same look sent the late write again, which met the busy store and stays owed.
    assert {:ok, %{owed: [{:stop_late, "deaf", _, _}]}} = await(fn -> round_ended(ctx) end)

    assert {:ok, %{status: 0}} = kill(pid, "-CONT")
    assert {:ok, :gone} = await(fn -> if not alive?(pid), do: {:ok, :gone} end)
    # Its socket gone too, so the first settle decides the row.
    assert {:ok, :absent} =
             await(fn -> absent(Holder.state(ctx.holder, "deaf")) end, scaled(10_000))

    :ok = Store.let_go(held)

    # A cue settles the row first; the look then sends the owed write, which finds it moved on.
    assert {:ok, _} =
             await(fn -> cued(ctx, "deaf", &(&1.status == "stopped")) end, scaled(20_000))

    assert [{:stop_late, "deaf", _, _}] = state_of(ctx.sessions).owed
    send(ctx.sessions, :look)
    assert {:ok, _} = await(fn -> if state_of(ctx.sessions).owed == [], do: {:ok, []} end)
    assert %{status: "stopped", reason: nil} = row(ctx, "deaf")
  end

  # F-951 (`Start.tla`'s OwedEnd): the caller was told `deadline`, and `Sessions` is killed before
  # the owed late write ran.
  test "a person's end told deadline stays an end owed when a restart lost its late write", ctx do
    {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, "deaf", ctx.account, launch(ctx, :at_start))
    assert {:ok, %{status: 0}} = kill(pid, "-STOP")
    stop = Task.async(fn -> Sessions.end_main(ctx.sessions, "deaf", press: @press) end)
    assert {:ok, _} = await(fn -> stopping(ctx, "deaf") end)
    held = told_deadline(ctx, "deaf", stop)

    ctx = restarted(ctx, held)
    assert %{status: "stopping", reason: "end_cut"} = row(ctx, "deaf")
    assert alive?(pid)

    assert {:ok, [%{name: "deaf", status: "stopping", record: %{pid: ^pid}}]} =
             Sessions.ends_owed(ctx.sessions)
  end

  test "a move's stop cut the same way is running again, and no signal went", ctx do
    {:ok, %{pid: pid}} =
      Sessions.start(ctx.sessions, "moved", ctx.account, launch(ctx, :at_start))

    sending(ctx, "moved", [7])

    stop =
      Task.async(fn -> Sessions.stop(ctx.sessions, "moved", for: :move, press: @press) end)

    held = told_deadline(ctx, "moved", stop)
    sending(ctx, "moved", [])

    ctx = restarted(ctx, held)
    assert %{status: "running", reason: nil} = row(ctx, "moved")
    assert alive?(pid)
    assert {:ok, []} = Sessions.ends_owed(ctx.sessions)
  end

  # `Stream` marked the `end_session` before it wrote it, and refuses a second one. The mark is
  # read from the store: neither the old `Sessions` nor the old `Stream` lives to tell it.
  test "a delegate whose end was written is late after a restart, whoever asked", ctx do
    {ctx, pid, held} = delegate_cut(ctx, "quiet", [])
    :ok = stop_supervised(Stream)
    ctx = restarted(ctx, held)
    # Not read is not a no: the row stays as it is.
    assert %{status: "stopping", reason: nil} = row(ctx, "quiet")
    assert {:ok, []} = Sessions.ends_owed(ctx.sessions)

    Process.exit(ctx.sessions, :kill)

    opts =
      Keyword.take(ctx.opts, [:programs, :home, :db]) ++
        [holder: ctx.holder, interval: 100, notify: fn _ -> :ok end]

    stream = start_supervised!(Supervisor.child_spec({Stream, opts}, id: :stream_again))
    ctx = %{ctx | sessions: own_sessions(ctx, stream: stream)}
    look(ctx)
    assert %{status: "stopping", reason: "no_exit"} = row(ctx, "quiet")
    assert alive?(pid)
    assert {:ok, [%{name: "quiet", record: %{pid: ^pid}}]} = Sessions.ends_owed(ctx.sessions)
  end

  # The wake is sent by hand, so no real time decides this test (F-964).
  test "a delegate's written end is late at its deadline, not before", ctx do
    {ctx, _pid, held} = delegate_cut(ctx, "quiet", [])
    %{deadline: deadline} = row(ctx, "quiet")
    Agent.update(ctx.clock, fn _ -> deadline - 600_000 end)
    ctx = restarted(ctx, held)
    assert %{status: "stopping", reason: nil} = row(ctx, "quiet")

    Agent.update(ctx.clock, fn _ -> deadline end)
    send(ctx.sessions, :deadline)
    assert %{wake: %{timer: nil}} = :sys.get_state(ctx.sessions, scaled(20_000))
    assert %{status: "stopping", reason: "no_exit"} = row(ctx, "quiet")
  end

  # F-964, `Start.tla`'s WakeAgain: no cue and no look comes in these tests after the restart.
  test "a wake that comes before the deadline is followed by another", ctx do
    {ctx, _pid, held} = delegate_cut(ctx, "quiet", [])
    %{deadline: deadline} = row(ctx, "quiet")
    Agent.update(ctx.clock, fn _ -> deadline - 100 end)
    ctx = restarted(ctx, held, between(ctx, true))
    reads(3, true)
    assert %{status: "stopping", reason: nil} = row(ctx, "quiet")

    Agent.update(ctx.clock, fn _ -> deadline end)
    assert {:ok, _} = row_when(ctx, "quiet", &(&1.reason == "no_exit"))
    assert %{wake: %{timer: nil}} = :sys.get_state(ctx.sessions, scaled(20_000))
  end

  test "a written end whose reads get no answer is read again, slower, until one does", ctx do
    {ctx, _pid, held} = delegate_cut(ctx, "quiet", [])
    opts = between(ctx, false)

    log =
      capture_log(fn ->
        send(self(), {:ctx, restarted(ctx, held, [wake: {50, 200}] ++ opts)})
        reads(6, false)
      end)

    assert_received {:ctx, ctx}
    assert [_, _] = String.split(log, "quiet is stopping past its deadline: a read of it got no")
    assert %{status: "stopping", reason: nil} = row(ctx, "quiet")
    assert [%{why: :unread, gap: 200}] = wakes(ctx)

    :ok = Between.answers(opts[:stream], true)
    assert {:ok, _} = row_when(ctx, "quiet", &(&1.reason == "no_exit"))
    assert %{wake: %{timer: nil}} = :sys.get_state(ctx.sessions, scaled(20_000))
  end

  test "a start whose read gets no answer at its deadline is read again", ctx do
    {ctx, pid, held} = delegate_cut(ctx, "quiet", [])
    opts = between(ctx, false)
    ctx = restarted(ctx, held, [wake: {50, 200}] ++ opts)
    Table.update(ctx.table, row(ctx, "quiet").id, status: "starting")
    # A settle that was between its two lookups found the row in neither, and armed no wake.
    send(ctx.sessions, :deadline)
    reads(3, false)
    assert %{status: "starting"} = row(ctx, "quiet")

    :ok = Between.answers(opts[:stream], true)
    assert {:ok, %{pid: ^pid}} = row_when(ctx, "quiet", &(&1.status == "running"))
  end

  test "a row that waits long for its next read delays no other row's deadline", ctx do
    {:ok, _} = Sessions.start(ctx.sessions, "near", ctx.account, launch(ctx, :at_start))
    {ctx, _pid, held} = delegate_cut(ctx, "quiet", [])
    opts = [wake: {600_000, 600_000}] ++ between(ctx, false)
    ctx = restarted(ctx, held, opts)
    assert [%{why: :unread, at: at}] = wakes(ctx)

    deadline = Agent.get(ctx.clock, & &1) + 100
    near = [status: "starting", socket: "gone-near", pid: nil, proc_start: nil]
    Table.update(ctx.table, row(ctx, "near").id, near ++ [deadline: deadline])
    send(ctx.sessions, :deadline)
    assert [_, _] = wakes(ctx)
    assert %{status: "starting"} = row(ctx, "near")

    Agent.update(ctx.clock, fn _ -> deadline end)
    assert {:ok, _} = row_when(ctx, "near", &(&1.status != "starting"))
    assert [%{why: :unread, at: ^at}] = wakes(ctx)
  end

  test "a stop whose process is gone and whose socket still answers names the socket", ctx do
    {ctx, _pid, held} = delegate_cut(ctx, "quiet", [])
    # Another process's start time: the row's own process counts as gone.
    ctx = restarted(ctx, held, [wake: {50, 600_000}] ++ between(ctx, false))
    %{id: id, socket: socket} = row(ctx, "quiet")
    Table.update(ctx.table, id, proc_start: "Thu Jan  1 00:00:00 1970")

    log =
      capture_log(fn ->
        assert {:ok, _} = await(fn -> resting(ctx) end, scaled(20_000))
      end)

    assert log =~ "its process is gone, but its socket #{socket} still answers"
    assert %{status: "stopping", reason: nil} = row(ctx, "quiet")
  end

  test "a move's late stop of a delegate, which wrote no end, is running again", ctx do
    {ctx, pid, held} = delegate_cut(ctx, "quiet", for: :move)
    ctx = restarted(ctx, held)
    assert %{status: "running", reason: nil, end_asked: nil} = row(ctx, "quiet")
    assert alive?(pid)
    assert {:ok, []} = Sessions.ends_owed(ctx.sessions)
  end

  test "a person's end that never sent its signal is running again while a row is sending", ctx do
    {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, "main", ctx.account, launch(ctx, :at_start))
    sending(ctx, "main", [7])
    stop = Task.async(fn -> Sessions.end_main(ctx.sessions, "main", press: @press) end)
    held = told_deadline(ctx, "main", stop)
    :ok = Store.let_go(held)

    log =
      capture_log(fn ->
        assert {:ok, _} =
                 await(fn -> cued(ctx, "main", &(&1.status == "running")) end, scaled(20_000))
      end)

    assert log =~ "the end of main did not happen"
    assert %{reason: nil, end_asked: nil} = row(ctx, "main")
    assert alive?(pid)
    assert {:ok, []} = Sessions.ends_owed(ctx.sessions)
  end

  test "a cut end asked again ends the session as a running one's", ctx do
    {ctx, pid} = cut_end(ctx, "main")
    stop = Sessions.stop(ctx.sessions, "main", press: @press)
    assert {:refused, {:not_running, "stopping"}} = stop
    assert {:ok, :ended} = Sessions.end_main(ctx.sessions, "main", press: @press)
    refute alive?(pid)
    assert %{status: "ended", reason: nil} = row(ctx, "main")
  end

  test "a cut end is running again once a turn is read, not when its file is not", ctx do
    {ctx, pid} = cut_end(ctx, "main")
    file = Path.join([ctx.account.config_dir, "sessions", "#{pid}.json"])
    aside = Path.join(ctx.dir, "aside.json")
    File.rename!(file, aside)
    look(ctx)
    assert %{status: "stopping", reason: "end_cut"} = row(ctx, "main")
    assert {:ok, []} = Sessions.ends_owed(ctx.sessions)

    File.rename!(aside, file)
    assert {:ok, [%{name: "main"}]} = Sessions.ends_owed(ctx.sessions)
    sending(ctx, "main", [8])
    assert {:ok, []} = Sessions.ends_owed(ctx.sessions)

    File.write!(
      file,
      String.replace(File.read!(file), ~s("status": "idle"), ~s("status": "busy"))
    )

    assert {:ok, _} =
             await(fn -> cued(ctx, "main", &(&1.status == "running")) end, scaled(20_000))

    assert %{reason: nil, end_asked: nil} = row(ctx, "main")
    assert alive?(pid)
  end

  # F-953: the store is held between the stop's own row and the write of its refusal.
  test "a stop whose first read meets the busy store is answered once it is free", ctx do
    me = self()

    open_to = fn _name, which ->
      if which == :sending do
        send(me, {:reads, self()})

        receive do
          :go -> :ok
        after
          scaled(20_000) -> raise "the test never let the read go on"
        end
      end

      {:ok, if(which == :sending, do: [7], else: [])}
    end

    Process.exit(ctx.sessions, :kill)
    ctx = %{ctx | sessions: own_sessions(ctx, open_to: open_to)}
    assert {:ok, _} = Sessions.start(ctx.sessions, "main", ctx.account, launch(ctx, :at_start))
    refresh = fn -> Sessions.stop(ctx.sessions, "main", press: @press, for: :refresh) end

    stop = Task.async(refresh)
    assert_receive {:reads, sessions}, scaled(20_000)
    assert %{status: "stopping"} = row(ctx, "main")
    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
    send(sessions, :go)
    assert {:ok, [{:check, "main"}]} = owed(ctx)
    assert Task.yield(stop, 0) == nil
    :ok = Store.let_go(held)
    send(ctx.sessions, :look)
    assert_receive {:reads, ^sessions}, scaled(20_000)
    send(sessions, :go)
    assert {:refused, {:sending, [7]}} = Task.await(stop, scaled(30_000))
    assert %{status: "running"} = row(ctx, "main")

    # With the store free it reads once, and never waits.
    stop = Task.async(refresh)
    assert_receive {:reads, ^sessions}, scaled(20_000)
    send(sessions, :go)
    assert {:refused, {:sending, [7]}} = Task.await(stop, scaled(30_000))
    :sys.get_state(ctx.sessions, scaled(10_000))
    refute_received {:reads, _}
  end

  test "a cut end whose Registry does not answer stays one, and is not named", ctx do
    {ctx, pid} = cut_end(ctx, "main")
    :ok = stop_supervised(Registry)
    look(ctx)
    assert %{status: "stopping", reason: "end_cut"} = row(ctx, "main")
    assert {:ok, []} = Sessions.ends_owed(ctx.sessions)
    assert alive?(pid)
  end

  test "Acts busy at the answer: the start is answered, and its act is settled later", ctx do
    acts_db = Path.join(ctx.dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "t", host: "test", instance: "a"})
    Process.exit(ctx.sessions, :kill)
    ctx = %{ctx | sessions: own_sessions(ctx, acts: acts)}

    start = tree_start(ctx, "w4")
    {:ok, held} = await(fn -> Store.hold(acts_db) end)
    go(ctx, "w4")
    assert {:ok, %{name: "w4"}} = Task.await(start, scaled(30_000))
    assert {:ok, [{:act_answer, act, {:ok, _}}]} = owed(ctx)
    assert {:ok, %{status: "claimed"}} = Acts.get(acts, act)

    :ok = Store.let_go(held)
    send(ctx.sessions, :look)
    assert {:ok, _} = await(fn -> settled(acts, act) end, scaled(10_000))
    assert %{owed: []} = state_of(ctx.sessions)
  end

  # `ActsCut.tla` (F-949): the restart met `Acts`' busy store, so its cut is owed. Taken after
  # this life's own claim, it closes the last life's claim and leaves that one.
  test "a cut Acts was too busy for is taken later, and leaves this life's claims", ctx do
    acts_db = Path.join(ctx.dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "t", host: "test", instance: "a"})
    Process.exit(ctx.sessions, :kill)
    {:ok, lost} = Acts.claim(acts, "sessions:test", "gone", nil, :start)

    {:ok, held} = Store.hold(acts_db)
    ctx = %{ctx | sessions: own_sessions(ctx, acts: acts)}
    assert {:ok, [{:cut, ^lost}]} = owed(ctx)
    :ok = Store.let_go(held)

    start = tree_start(ctx, "w5")
    assert {:ok, [%{id: live}]} = Acts.rows(acts, target: "w5", status: "claimed")
    assert {:ok, %{status: "claimed"}} = Acts.get(acts, lost)
    send(ctx.sessions, :look)

    cut = fn ->
      if match?({:ok, %{status: "interrupted"}}, Acts.get(acts, lost)), do: {:ok, :cut}
    end

    assert {:ok, :cut} = await(cut, scaled(20_000))
    assert {:ok, %{status: "claimed"}} = Acts.get(acts, live)

    go(ctx, "w5")
    assert {:ok, %{name: "w5"}} = Task.await(start, scaled(30_000))
    assert {:ok, _} = await(fn -> settled(acts, live) end, scaled(10_000))
  end

  # F-949: a claim `Acts` was too busy for made nothing, as a busy row does (`StartQueue.tla`'s
  # Send), so the caller reads the same word and may start again.
  test "a start whose claim meets Acts' busy store answers store_busy, with no row", ctx do
    acts_db = Path.join(ctx.dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "t", host: "test", instance: "a"})
    Process.exit(ctx.sessions, :kill)
    sessions = own_sessions(ctx, acts: acts)
    _ = :sys.get_state(sessions, scaled(10_000))

    {:ok, held} = Store.hold(acts_db)
    start = fn -> Sessions.start(sessions, "w6", ctx.account, launch(ctx, :at_start)) end
    assert start.() == {:unknown, :store_busy}
    assert row(ctx, "w6") == nil
    :ok = Store.let_go(held)
    assert {:ok, %{name: "w6"}} = start.()
  end

  # F-795's `cued` and this unit's `owed` meet in one streak: a cue whose settle met the busy
  # store keeps its scope in `cued`, a tree's answer is kept in `owed`, and each is settled its
  # own way once the store is free, the owed one by the look and the cued one by the next cue.
  test "a busy streak that meets both a cue and an owed message counts both, and ends once",
       ctx do
    assert {:ok, _} = Sessions.start(ctx.sessions, "d1", ctx.account, headless(ctx, :on_message))
    HeadlessStandIn.kill_all(ctx.dir)
    gone = fn -> if Holder.state(ctx.holder, "d1") == {:ok, :absent}, do: {:ok, :gone} end
    assert {:ok, :gone} = await(gone, scaled(10_000))

    start = tree_start(ctx, "w5")
    %{skipped: before} = Skip.count(:sys.get_state(ctx.sessions, scaled(10_000)))
    # The hold tries once, and a write of this test's own Sessions may hold the lock just then.
    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))

    try do
      go(ctx, "w5")
      assert {:ok, [{_ref, {_how, :ok}}]} = owed(ctx)
      Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})

      state = :sys.get_state(ctx.sessions, scaled(20_000))
      assert %{cued: [:delegates], owed: [{_ref, {_how, :ok}}]} = state
      # Every skip since the hold is in one streak: the owed answer's and the cue's.
      %{skipped: skipped, streak: streak} = Skip.count(state)
      assert skipped - before >= 2
      assert streak == skipped - before
    after
      Store.let_go(held)
    end

    send(ctx.sessions, :look)
    assert {:ok, %{name: "w5"}} = Task.await(start, scaled(30_000))
    Sessions.cue(ctx.sessions, %{topic: "registry:test:other", ids: []})
    state = :sys.get_state(ctx.sessions, scaled(20_000))
    assert %{cued: [], owed: [], pending: %{}} = state
    assert %{streak: 0} = Skip.count(state)
    assert %{status: "running"} = row(ctx, "w5")
    assert %{status: "stopped", reason: "exited"} = row(ctx, "d1")
  end

  # F-824: a menu's read whose write meets the busy store is owed, and Sessions lives on. The
  # read stays its name's, so when the look sends it again it is still the latest one, and the
  # row has the menu.
  test "a menu's read that meets the busy store is written once it is free", ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    Process.exit(ctx.sessions, :kill)
    sessions = own_sessions(ctx, inlet: inlet)
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), menu: true)
    launch = launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)
    [title | _] = ScreenStandIn.menu_titles()
    assert {:ok, _} = await(fn -> drawn(ctx, "alpha", title) end, scaled(10_000))
    assert Agents.menu(row(ctx, "alpha")) == nil

    # The look starts the read. Sessions is suspended while the read's answer comes in, and
    # the store is held before Sessions takes the answer.
    send(sessions, :look)
    :sys.suspend(sessions)
    assert {:ok, _} = await(fn -> menu_looked(sessions) end, scaled(10_000))
    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))

    try do
      :sys.resume(sessions)

      assert {:ok, %{menus: %{"alpha" => _}}} =
               await(fn -> menu_owed(sessions) end, scaled(20_000))

      assert Agents.menu(row(ctx, "alpha")) == nil
    after
      Store.let_go(held)
    end

    send(sessions, :look)

    assert {:ok, %{"title" => ^title}} =
             await(
               fn -> if menu = Agents.menu(row(ctx, "alpha")), do: {:ok, menu} end,
               scaled(10_000)
             )

    assert %{owed: [], menus: menus} = :sys.get_state(sessions, scaled(10_000))
    refute Map.has_key?(menus, "alpha")
    assert Process.alive?(sessions)
  end

  # The caller of a stop is told `deadline` with the store busy, and its write stays owed.
  defp told_deadline(ctx, name, stop) do
    # Its call waits: a store busy inside the call itself is answered `store_busy`.
    waits = fn ->
      if :sys.get_state(ctx.sessions, scaled(10_000)).pending[name], do: {:ok, :waits}
    end

    assert {:ok, _} = await(waits, scaled(20_000))
    assert %{status: "stopping"} = row(ctx, name)
    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
    Agent.update(ctx.clock, &(&1 + 60_000))
    assert {:ok, [{:check, ^name}]} = owed(ctx)
    send(ctx.sessions, :look)
    assert {:unknown, :deadline} = Task.await(stop, scaled(30_000))
    held
  end

  # A delegate that does not exit after its stop, its caller told `deadline`.
  defp delegate_cut(ctx, name, opts) do
    launch = headless(ctx, :on_message)
    {:ok, %{pid: pid, session_id: sid}} = Sessions.start(ctx.sessions, name, ctx.account, launch)
    turn_ended(ctx, sid, scaled(20_000))
    assert {:ok, %{status: 0}} = kill(pid, "-STOP")
    stop = Task.async(fn -> Sessions.stop(ctx.sessions, name, [press: @press] ++ opts) end)
    assert {:ok, _} = await(fn -> stopping(ctx, name) end, scaled(20_000))
    {ctx, pid, told_deadline(ctx, name, stop)}
  end

  # `Sessions` is killed, the store let go, and a new one looks once.
  defp restarted(ctx, held, opts \\ []) do
    ref = Process.monitor(ctx.sessions)
    Process.exit(ctx.sessions, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, scaled(5_000)
    :ok = Store.let_go(held)
    ctx = %{ctx | sessions: own_sessions(ctx, opts)}
    look(ctx)
    ctx
  end

  defp look(ctx) do
    send(ctx.sessions, :look)
    send(ctx.sessions, :deadline)
    :sys.get_state(ctx.sessions, scaled(20_000))
  end

  defp between(ctx, answers?) do
    opts = [stream: ctx.opts[:stream], test: self(), answers?: answers?]
    [stream: start_supervised!({Between, opts})]
  end

  defp reads(n, answers?),
    do: for(_ <- 1..n, do: assert_receive({:read, ^answers?}, scaled(5_000)))

  defp wakes(ctx), do: Map.values(:sys.get_state(ctx.sessions, scaled(20_000)).wake.rows)

  defp resting(ctx) do
    case wakes(ctx) do
      [%{why: :socket_live, gap: 600_000} = wake] -> {:ok, wake}
      _ -> nil
    end
  end

  # A person's end cut before its signal, its session idle after the restart.
  defp cut_end(ctx, name) do
    {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, name, ctx.account, launch(ctx, :at_start))
    sending(ctx, name, [7])
    stop = Task.async(fn -> Sessions.end_main(ctx.sessions, name, press: @press) end)
    held = told_deadline(ctx, name, stop)
    sending(ctx, name, [])
    ctx = restarted(ctx, held)
    assert %{status: "stopping", reason: "end_cut"} = row(ctx, name)
    {ctx, pid}
  end

  defp sending(ctx, name, ids), do: Agent.update(ctx.open, &Map.put(&1, {name, :sending}, ids))

  defp drawn(ctx, name, text) do
    {:ok, panes} = Tmux.list_panes(ctx.server)

    with pane when pane != nil <- Enum.find_value(panes, &(&1.tag == name && &1.pane)),
         {:ok, %{text: screen}} <- Tmux.capture(ctx.server, pane, name),
         true <- String.contains?(screen, text) do
      {:ok, screen}
    else
      _ -> nil
    end
  end

  # Sessions is suspended: the read's answer waits in its mailbox.
  defp menu_looked(sessions) do
    {:messages, messages} = Process.info(sessions, :messages)

    if Enum.any?(messages, &match?({_ref, {:menu_looked, _, _, _, _, _, _}}, &1)),
      do: {:ok, :looked}
  end

  defp menu_owed(sessions) do
    state = :sys.get_state(sessions, scaled(10_000))

    if Enum.any?(state.owed, &match?({_ref, {:menu_looked, "alpha", _, _, _, _, _}}, &1)),
      do: {:ok, state}
  end

  defp own_sessions(ctx, opts \\ []) do
    child = {Sessions, ctx.opts |> Keyword.merge(opts) |> Keyword.put(:look, 600_000)}
    start_supervised!(Supervisor.child_spec(child, id: make_ref(), restart: :temporary))
  end

  # A start in a new tree whose setup marks that it runs, then waits for the test's go.
  defp tree_start(ctx, name) do
    ready = Path.join(ctx.dir, "#{name}.ready")
    wait = ~s(: > "$1"; #{shell_until_file("#{ready}.go")})
    setup = [[program!(:sh), "-c", wait, "sh", ready]]

    project = %{
      name: "app",
      repo: ctx.repo,
      trunk: "main",
      remote: "origin",
      setup: setup,
      setup_timeout: scaled(20_000),
      env: %{"HOME" => ctx.dir}
    }

    launch =
      launch(ctx, :at_start)
      |> Keyword.delete(:cwd)
      |> Keyword.put(:worktree, %{project: project, branch: "unit/#{name}"})

    task = Task.async(fn -> Sessions.start(ctx.sessions, name, ctx.account, launch) end)
    {:ok, _} = await(fn -> if File.exists?(ready), do: {:ok, :ready} end, scaled(20_000))
    task
  end

  defp go(ctx, name), do: File.write!(Path.join(ctx.dir, "#{name}.ready.go"), "")

  defp owed(ctx) do
    await(
      fn ->
        case :sys.get_state(ctx.sessions, scaled(10_000)).owed do
          [] -> nil
          owed -> {:ok, owed}
        end
      end,
      scaled(20_000)
    )
  end

  defp cued(ctx, name, ready?) do
    _ = Registry.read(ctx.registry)
    Sessions.cue(ctx.sessions, %{topic: "registry:test:work", ids: []})
    :sys.get_state(ctx.sessions, scaled(10_000))
    row = row(ctx, name)
    if row && ready?.(row), do: {:ok, row}
  end

  defp round_ended(ctx) do
    case :sys.get_state(ctx.sessions, scaled(10_000)) do
      %{repaying: nil} = state -> {:ok, state}
      _ -> nil
    end
  end

  # The start's process is held: its call waits for the check.
  defp held_start(ctx, name) do
    case :sys.get_state(ctx.sessions, scaled(10_000)).pending[name] do
      %{kind: :start, first: _} = pending -> {:ok, pending}
      _ -> nil
    end
  end

  # The stop's TERM was sent: its call waits for the exit.
  defp stopping(ctx, name) do
    case state_of(ctx.sessions).pending[name] do
      %{kind: :stop} = pending -> {:ok, pending}
      _ -> nil
    end
  end

  defp absent({:ok, :absent}), do: {:ok, :absent}
  defp absent(_other), do: nil

  defp settled(acts, act) do
    case Acts.get(acts, act) do
      {:ok, %{status: "settled", outcome: "verified"}} = ok -> ok
      _ -> nil
    end
  end

  defp row(ctx, name), do: Table.get(ctx.table, "test", name)

  defp row_when(ctx, name, ready?) do
    await(
      fn ->
        row = row(ctx, name)
        if row && ready?.(row), do: {:ok, row}
      end,
      scaled(20_000)
    )
  end

  # git in an empty environment, on this test's own repository only.
  defp git!(ctx, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end
end
