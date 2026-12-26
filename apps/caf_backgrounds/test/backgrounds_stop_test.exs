defmodule CodingAgentFramework.BackgroundsStopTest do
  @moduledoc """
  A stop of a background command, on real processes of this test alone (F-888,
  `model/tla/BackgroundStop.tla`). Each process a test starts reads one pipe of the test's, so all
  of them end with the test, whatever the stop did. Each says its name and pid as it starts.

  Beside each command runs a neighbor, started the same way, that no stop may end: `stop!/3`
  asserts after each stop that it still answers. The rows are written as a look writes them, with
  the pid, so the tests run on a host with no `/proc` too.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Backgrounds, Holder, Intake, Sessions, Shell}
  alias CodingAgentFramework.Backgrounds.{Bounded, Cuts, LetGo, Processes, Stop, Table}

  doctest Bounded
  doctest Cuts
  doctest Stop

  @t0 1_795_251_600_000

  # Its process: $1 its output file, $2 a shell, $3 a child's script, then the test's own words.
  @pipes ~S(exec 4<&0 3>&1; )
  @named ~S(exec >"$1"; sh=$2 kid=$3; shift 3; echo "up $$" >&3; )
  @head @pipes <> @named
  @kid ~S(echo "$0 $$" >&3; read -r _ <&4)
  @wait ~S(read -r _ <&4)

  setup do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    test = self()
    {:ok, table} = Sessions.Table.open(db)
    {:ok, agents} = Sessions.Agents.open(db, "test")
    owner = start_supervised!({Intake, db: db, host: "test", prune_every: 3_600_000})
    hold_dir = Path.join(dir, "d")
    File.mkdir_p!(hold_dir)
    {:ok, holder} = Holder.new(programs(), hold_dir, timeout: scaled(5_000))
    {:ok, procs} = Holder.Process.new(programs(), holder)
    {:ok, rows} = Table.open(db)

    opts = [
      intake: owner,
      intake_db: db,
      db: db,
      agents: agents,
      host: "test",
      programs: programs(),
      holder: holder,
      interval: 3_600_000,
      clock: fn -> @t0 end,
      notify: &send(test, {:cue, &1}),
      tell: fn agent, text, opts ->
        send(test, {:told, agent, text, opts[:key], opts[:wake]})
        {:ok, {:queued, 1}}
      end,
      stop_grace: 400,
      stop_look: scaled(5_000),
      stop_pause: 200,
      stop_poll: 50
    ]

    ctx = %{dir: dir, table: table, rows: rows, procs: procs, opts: opts}

    Map.put(
      ctx,
      :neighbor,
      command(ctx, "neighbor", ~S(while read -r l <&4; do echo "$l" >&3; done))
    )
  end

  # A command as a port of this test's: it leads a group of its own, in the test's session.
  defp command(ctx, task, script, more \\ []) do
    open(program!(:bash), ["-c", @head <> script | words(ctx, task, more)])
  end

  # The same in a session of its own, as Claude Code starts one. The holder is a copy of dtach, and
  # so no server of the framework's.
  defp session_command(ctx, task, script, more \\ []) do
    # The holder gives it a terminal, so the test's pipe is passed on beside it.
    args = [holder(ctx), "-N", Path.join(ctx.dir, task <> ".s"), program!(:bash), "-c"]
    args = args ++ [@named <> script | words(ctx, task, more)]
    open(program!(:bash), ["-c", @pipes <> ~S(exec "$@"), "holder" | args])
  end

  defp holder(ctx) do
    copy = Path.join(ctx.dir, "holder")
    unless File.exists?(copy), do: File.cp!(program!(:dtach), copy)
    File.chmod!(copy, 0o755)
    copy
  end

  defp words(ctx, task, more),
    do: [task, Path.join(ctx.dir, task <> ".output"), program!(:bash), @kid | more]

  defp open(program, args) do
    port = Port.open({:spawn_executable, program}, [:binary, line: 500, args: args])
    %{port: port, pid: heard(port, "up")}
  end

  defp heard(port, name) do
    size = byte_size(name)

    assert_receive {^port, {:data, {:eol, <<^name::binary-size(^size), " ", pid::binary>>}}},
                   scaled(10_000)

    String.to_integer(pid)
  end

  defp part(ctx, more \\ []) do
    part = start_supervised!({Backgrounds, Keyword.merge(ctx.opts, more)})
    {:ok, _} = Backgrounds.check(part)
    part
  end

  defp read(ctx) do
    {:ok, read} = Processes.read(ctx.procs, [])
    read
  end

  defp runs?(ctx, pid), do: match?(%{ended: false}, read(ctx).procs[pid])

  defp row(ctx, task, pid, more \\ %{}) do
    read = read(ctx)

    row = %{
      host: "test",
      agent: "app-main",
      session: "s1",
      task: task,
      kind: "bash",
      command: "mix test",
      pid: pid,
      proc_start: read.procs[pid].start,
      boot: Processes.boot(read),
      started_at: @t0
    }

    Table.add(ctx.rows, Map.merge(row, more))
  end

  # An agent's session whose process is `pid`.
  defp agent(ctx, name, pid) do
    row = %{host: "test", name: name, socket: name, account: "work", cwd: ctx.dir}
    id = Sessions.Table.starting(ctx.table, Map.merge(row, %{role: "parent", resume: nil}))
    fields = [status: "running", pid: pid, proc_start: read(ctx).procs[pid].start]
    Sessions.Table.update(ctx.table, id, fields)
  end

  defp stop!(ctx, part, task \\ "b1") do
    answer = Backgrounds.stop(part, "app-main", task, "operator", timeout: scaled(60_000))
    neighbor_lives(ctx)
    answer
  end

  defp neighbor_lives(ctx) do
    port = ctx.neighbor.port
    Port.command(port, "still here\n")
    assert_receive {^port, {:data, {:eol, "still here"}}}, scaled(10_000)
  end

  defp stored(ctx, id), do: Enum.find(Table.open_rows(ctx.rows, "test"), &(&1.id == id))

  test "a child in a process group of its own ends too", ctx do
    c = command(ctx, "b1", ~s(set -m; "$sh" -c "$kid" kid & set +m; #{@wait}))
    kid = heard(c.port, "kid")
    assert read(ctx).procs[kid].pgid == kid
    id = row(ctx, "b1", c.pid)
    part = part(ctx)
    assert stop!(ctx, part) == {:ok, %{stopped: true, runs: [], spared: []}}
    refute runs?(ctx, c.pid) or runs?(ctx, kid)
    assert Backgrounds.running(part) == {:ok, []}
    assert_received {:cue, %{topic: "backgrounds", ids: [^id]}}
    assert stop!(ctx, part) == {:refused, :no_task}
  end

  test "a child in a session of its own ends too", ctx do
    script = ~s("$1" -N "$2" "$sh" -c "$kid" kid & #{@wait})
    c = command(ctx, "b1", script, [holder(ctx), Path.join(ctx.dir, "kid.s")])
    kid = heard(c.port, "kid")
    %{procs: procs} = read(ctx)
    assert procs[kid].pgid == kid
    assert procs[kid].sid in [kid, nil]
    row(ctx, "b1", c.pid)
    assert {:ok, %{stopped: true, spared: []}} = stop!(ctx, part(ctx))
    refute runs?(ctx, c.pid) or runs?(ctx, kid)
  end

  # The kid's group is its own, and the shell that started it has ended: on Linux its session
  # finds it. macOS gives no session, so there it is the limit that `stop/5` names.
  test "a child whose parent ended is found by the command's session", ctx do
    script = ~s("$sh" -c 'set -m; "$0" -c "$1" kid & echo "gone $$" >&3' "$sh" "$kid"; #{@wait})
    c = session_command(ctx, "b1", script)
    kid = heard(c.port, "kid")
    parent = heard(c.port, "gone")
    await(fn -> if runs?(ctx, parent), do: {:not_yet, parent}, else: {:ok, parent} end)
    %{form: form, procs: procs} = read(ctx)
    assert %{pgid: ^kid} = procs[kid]
    refute procs[kid].ppid == c.pid
    row(ctx, "b1", c.pid)
    assert {:ok, %{stopped: true}} = stop!(ctx, part(ctx))
    refute runs?(ctx, c.pid)
    assert runs?(ctx, kid) == (form == :no_proc)
  end

  test "a child started after the TERM ends too", ctx do
    script =
      ~s(trap 'set -m; "$sh" -c "$kid" kid & set +m' TERM; while :; do #{@wait} && exit; done)

    # At the pipe's end `read` fails at once, so the loop asks whether the test still runs.
    script = String.replace(script, "&& exit", "; [ $? -eq 1 ] && exit")
    c = command(ctx, "b1", script)
    row(ctx, "b1", c.pid)
    assert {:ok, %{stopped: true}} = stop!(ctx, part(ctx))
    kid = heard(c.port, "kid")
    refute runs?(ctx, c.pid) or runs?(ctx, kid)
  end

  # At TERM the command starts a parent, which starts the kid in a session of its own. Both run on
  # until the test ends them, so a read finds the kid. The kid outlives its terminal, and then no
  # number of the command's leads to it: only a read that kept it does.
  defp late(ctx) do
    trap = ~S("$1" -N "$2" "$sh" -c "$3" kid & echo "parent $!" >&3)
    script = "trap '#{trap}' TERM; while :; do #{@wait}; [ $? -eq 1 ] && exit; done"
    kid = ~S(trap "" HUP; ) <> @kid
    c = command(ctx, "b1", script, [holder(ctx), Path.join(ctx.dir, "kid.s"), kid])
    Map.put(c, :start, read(ctx).procs[c.pid].start)
  end

  defp end_parents(ctx, pids) do
    %{procs: procs} = read(ctx)

    for pid <- pids do
      held = Map.take(procs[pid], [:pid, :start])
      assert {:ok, :sent} = Holder.Process.signal(ctx.procs, held, "KILL")
      await(fn -> if runs?(ctx, pid), do: {:not_yet, pid}, else: {:ok, pid} end)
    end
  end

  test "what a read in the grace found is on the row, and a restart ends it", ctx do
    c = late(ctx)
    id = row(ctx, "b1", c.pid)
    part = part(ctx, stop_grace: scaled(60_000))
    test = self()
    spawn(fn -> send(test, {:cut, Backgrounds.stop(part, "app-main", "b1", "operator")}) end)
    {parent, kid} = {heard(c.port, "parent"), heard(c.port, "kid")}

    await(fn ->
      {held, _clients} = Stop.stored(stored(ctx, id).stop_found)
      if Enum.any?(held, &(&1.pid == kid)), do: {:ok, held}, else: {:not_yet, held}
    end)

    end_parents(ctx, [c.pid, parent])
    assert runs?(ctx, kid)
    stop_supervised!(Backgrounds)
    assert_receive {:cut, {:unknown, {:exit, _}}}, scaled(10_000)

    part(ctx)

    await(fn ->
      if stored(ctx, id) == nil, do: {:ok, :ended}, else: {:not_yet, stored(ctx, id)}
    end)

    refute runs?(ctx, kid)
    neighbor_lives(ctx)
  end

  # The stop runs in the test's own process, so its asks to the part are where the test acts: the
  # kid runs before the first read of the grace, and its parents end right after that read.
  test "what a read in the grace found ends too, when its parents ended after that read", ctx do
    c = late(ctx)

    store = fn fields ->
      if fields[:stop] == "termed",
        do: send(self(), {:up, heard(c.port, "parent"), heard(c.port, "kid")})

      :ok
    end

    guards = fn ->
      receive do
        {:up, parent, kid} ->
          end_parents(ctx, [c.pid, parent])
          assert runs?(ctx, kid)
          send(self(), {:kid, kid})
      after
        0 -> :ok
      end

      {:ok, []}
    end

    stop = %{
      procs: ctx.procs,
      files: %{caf_run: nil, tmux: nil, lsof: nil},
      command: %{pid: c.pid, start: c.start},
      boot: Processes.boot(read(ctx)),
      stored: [],
      clients: [],
      spared: [],
      stop: "asked",
      round: 0,
      store: store,
      guards: guards,
      runs: fn _callers -> {:ok, []} end,
      grace: scaled(2_000),
      pause: 200,
      poll: 50,
      rounds: 3
    }

    assert {:ok, %{stopped: true}} = Stop.run(stop)
    assert_received {:kid, kid}
    refute runs?(ctx, kid)
    neighbor_lives(ctx)
  end

  test "one that ignores TERM gets KILL, and one still left is named and asked again", ctx do
    c = command(ctx, "b1", "trap '' TERM; echo \"deaf $$\" >&3; #{@wait}")
    heard(c.port, "deaf")
    id = row(ctx, "b1", c.pid)
    start = read(ctx).procs[c.pid].start

    # With no round of KILL, TERM leaves it.
    assert stop!(ctx, part(ctx, stop_rounds: 0)) ==
             {:unknown, {:left, [%{pid: c.pid, start: start}]}}

    assert %{stop: "unknown", ended_at: nil, stop_by: "operator"} = row = stored(ctx, id)
    assert Stop.stored(row.stop_found) == {[%{pid: c.pid, start: start}], []}
    assert runs?(ctx, c.pid)
    stop_supervised!(Backgrounds)

    assert {:ok, %{stopped: true}} = stop!(ctx, part(ctx))
    refute runs?(ctx, c.pid)
  end

  describe "never signaled:" do
    # A child in the command's own group is the protected one, with a child of its own there.
    @below ~s("$sh" -c '"$0" -c "$1" kid & echo "held $$" >&3; read -r _ <&4' "$sh" "$kid" & ) <>
             @wait

    defp spares(ctx, c, held, alive, spared, more \\ []) do
      # dtach alone makes a session of its own, so it is met by descent and not in the group.
      assert read(ctx).procs[held].pgid == if(spared.what == :dtach, do: held, else: c.pid)
      row(ctx, "b1", c.pid)
      assert {:ok, %{stopped: true, spared: [one]}} = stop!(ctx, part(ctx, more))
      assert one == Map.put(spared, :pid, held)
      refute runs?(ctx, c.pid)
      assert for(pid <- [held | alive], not runs?(ctx, pid), do: pid) == []
    end

    test "an agent's process, and what runs below it", ctx do
      c = command(ctx, "b1", @below)
      {held, kid} = {heard(c.port, "held"), heard(c.port, "kid")}
      agent(ctx, "app-other", held)
      spares(ctx, c, held, [kid], %{what: :agent, agent: "app-other"})
    end

    test "the framework", ctx do
      c = command(ctx, "b1", @below)
      {held, kid} = {heard(c.port, "held"), heard(c.port, "kid")}
      spares(ctx, c, held, [kid], %{what: :caf}, caf: held)
    end

    test "another recorded command", ctx do
      c = command(ctx, "b1", @below)
      {held, kid} = {heard(c.port, "held"), heard(c.port, "kid")}
      row(ctx, "b2", held, %{agent: "app-other"})
      spares(ctx, c, held, [kid], %{what: :command, agent: "app-other", task: "b2"})
    end

    test "a dtach server, named with its socket", ctx do
      socket = Path.join(ctx.dir, "own.s")
      script = ~s(echo "held $$" >&3; exec "$1" -N "$2" "$sh" -c "$kid" kid)
      script = ~s{(#{String.replace(script, "$$", "$BASHPID")}) & #{@wait}}
      c = command(ctx, "b1", script, [program!(:dtach), socket])
      {held, kid} = {heard(c.port, "held"), heard(c.port, "kid")}
      spares(ctx, c, held, [kid], %{what: :dtach, socket: socket})
    end

    test "a tmux server, named with its socket", ctx do
      socket = Path.join(ctx.dir, "own.t")
      script = ~s{(echo "held $BASHPID" >&3; exec "$1" -S "$2" -f /dev/null -D) & #{@wait}}
      tmux = program!(:tmux)

      on_exit(fn ->
        Shell.run(host(), tmux, ["-S", socket, "kill-server"], timeout: scaled(5_000))
      end)

      c = command(ctx, "b1", script, [tmux, socket])
      held = heard(c.port, "held")
      await(fn -> if File.exists?(socket), do: {:ok, socket}, else: {:not_yet, socket} end)
      spares(ctx, c, held, [], %{what: :tmux, socket: Path.expand(socket)})
    end

    test "a process whose start time is not the row's", ctx do
      c = command(ctx, "b1", @wait)
      row(ctx, "b1", c.pid, %{proc_start: "Sat Nov 21 09:01:00 2026"})
      part = start_supervised!({Backgrounds, ctx.opts})

      # Its start's own look may end the row first; either way nothing was signaled.
      assert stop!(ctx, part) in [{:ok, %{gone: true}}, {:refused, :no_task}]
      assert runs?(ctx, c.pid)
    end

    test "a command whose own process is a server", ctx do
      socket = Path.join(ctx.dir, "own.s")
      script = ~s(exec "$1" -N "$2" "$sh" -c "$kid" kid)
      c = command(ctx, "b1", script, [program!(:dtach), socket])
      kid = heard(c.port, "kid")
      row(ctx, "b1", c.pid)
      spared = %{pid: c.pid, what: :dtach, socket: socket}
      assert stop!(ctx, part(ctx)) == {:refused, {:protected, [spared]}}
      assert runs?(ctx, c.pid) and runs?(ctx, kid)
    end

    # TERM was sent, so a refusal would be wrong: it says that nothing was done.
    test "a command whose own process becomes a server at TERM, and that is no refusal", ctx do
      trap = ~S(exec "$1" -N "$2" "$sh" -c "$kid" kid)
      script = "trap '#{trap}' TERM; while :; do #{@wait}; [ $? -eq 1 ] && exit; done"
      c = command(ctx, "b1", script, [program!(:dtach), Path.join(ctx.dir, "own.s")])
      id = row(ctx, "b1", c.pid)
      part = part(ctx, stop_grace: scaled(60_000))
      pid = c.pid
      assert {:unknown, {:protected, [%{pid: ^pid, what: :dtach}]}} = stop!(ctx, part)
      assert %{stop: "unknown", ended_at: nil} = stored(ctx, id)
      kid = heard(c.port, "kid")
      assert {:unknown, {:protected, [%{pid: ^pid}]}} = stop!(ctx, part)
      assert runs?(ctx, c.pid) and runs?(ctx, kid)
    end
  end

  test "during a stop's grace the part answers a read and another stop, and a second ask joins",
       ctx do
    c =
      command(
        ctx,
        "b1",
        ~s(trap 'echo "term $$" >&3' TERM; while :; do #{@wait}; [ $? -eq 1 ] && exit; done)
      )

    other = command(ctx, "b2", @wait)
    row(ctx, "b1", c.pid)
    row(ctx, "b2", other.pid)
    part = part(ctx, stop_grace: scaled(60_000))
    ask = fn -> Backgrounds.stop(part, "app-main", "b1", "operator") end
    first = Task.async(ask)
    heard(c.port, "term")

    assert {:ok, [%{task: "b1", stop: stop}, %{task: "b2", stop: nil}]} =
             Backgrounds.running(part)

    assert stop in ~w(asked termed)
    assert {:ok, %{stopped: true}} = stop!(ctx, part, "b2")
    second = Task.async(ask)
    assert {:ok, [%{task: "b1"}]} = Backgrounds.running(part)
    assert Task.yield(first, 0) == nil

    # It ends by itself, well before the grace does.
    Port.close(c.port)
    assert [{:ok, %{stopped: true}} = one, one] = Task.await_many([first, second], scaled(30_000))
  end

  test "a restart goes on from the row", ctx do
    c =
      command(
        ctx,
        "b1",
        ~s(trap 'echo "term $$" >&3' TERM; while :; do #{@wait}; [ $? -eq 1 ] && exit; done)
      )

    id = row(ctx, "b1", c.pid)
    part = part(ctx, stop_grace: scaled(60_000))
    test = self()

    spawn(fn ->
      send(test, {:cut, Backgrounds.stop(part, "app-main", "b1", "operator")})
    end)

    heard(c.port, "term")

    await(fn ->
      case stored(ctx, id) do
        %{stop: "termed"} = row -> {:ok, row}
        row -> {:not_yet, row}
      end
    end)

    stop_supervised!(Backgrounds)
    assert_receive {:cut, {:unknown, {:exit, _}}}, scaled(10_000)
    assert runs?(ctx, c.pid)

    # No one asks again: the row says that it was asked.
    part(ctx)

    await(fn ->
      if stored(ctx, id) == nil, do: {:ok, :ended}, else: {:not_yet, stored(ctx, id)}
    end)

    refute runs?(ctx, c.pid)
    neighbor_lives(ctx)
  end

  describe "a caf-run client below the command" do
    # It waits in a `$(…)`, as the real one does, so a copy of it with its arguments runs too.
    defp client(ctx, more \\ %{}) do
      file = Path.join(ctx.dir, "caf-run")
      wait = ~S|x=$(echo "client $$" >&3; read -r _ <&4; echo "$?")|
      File.write!(file, "#!#{program!(:sh)}\n#{wait}\nexit \"$x\"\n")
      File.chmod!(file, 0o755)
      c = command(ctx, "b1", ~s("$1" --host box & #{@wait}), [file])
      client = heard(c.port, "client")
      row(ctx, "b1", c.pid, more)
      caller = "#{client} #{read(ctx).procs[client].start}"
      Map.merge(c, %{file: file, client: client, caller: caller})
    end

    # What the app says is a function of the test's, given as its options.
    defmodule Says do
      @behaviour Cuts
      @impl true
      def cut(command, says), do: says.(command)
    end

    defp runs(state, said \\ :open),
      do: fn [caller] -> {:ok, [%{id: "run-t1", caller: caller, state: state, said: said}]} end

    defp waiting(part, tasks \\ ["b1"]),
      do: Backgrounds.waiting(part, "app-main", tasks, timeout: scaled(20_000))

    test "only waits when the framework wrote its whole command and its run is sent", ctx do
      c = client(ctx, %{tool_use_id: "t1"})

      for {runs, says} <- [
            {runs("sent"), {:waits, %{"run" => "run-t1"}}},
            {runs("queued"), {:works, {:run, "queued"}}},
            {runs("sent", :canceled), {:works, {:run, "canceled"}}},
            {fn _ -> {:ok, []} end, {:works, :undeclared}}
          ] do
        part = part(ctx, caf_run: c.file, runs: runs)
        assert waiting(part) == {:ok, %{"b1" => says}}
        :ok = stop_supervised(Backgrounds)
      end

      part = part(ctx, caf_run: c.file, runs: fn _ -> {:unknown, :busy} end)
      assert waiting(part) == {:unknown, {:runs, :busy}}
      assert runs?(ctx, c.pid) and runs?(ctx, c.client)
    end

    test "only waits when the app says so of its script, and the run is the client's", ctx do
      c = client(ctx, %{tool_use_id: "other"})
      test = self()

      says = fn command ->
        send(test, {:asked, command})
        {:waits, %{"run" => "run-t1"}}
      end

      part = part(ctx, caf_run: c.file, runs: runs("sent"), cuts: {Says, says})
      assert waiting(part) == {:ok, %{"b1" => {:waits, %{"run" => "run-t1"}}}}
      assert_received {:asked, %{task: "b1", runs: [%{id: "run-t1", state: "sent"}]} = command}
      assert [%{pid: top}, %{ppid: top, args: args} = client | _copy] = command.processes
      assert {top, client.pid} == {c.pid, c.client}
      assert "#{client.pid} #{client.start}" == c.caller
      assert args =~ "#{c.file} --host box"
    end

    test "is work when the app names another run or wait, or gives no answer", ctx do
      c = client(ctx)
      line = %{"line" => "done", "file" => "/tmp/log"}

      for {says, answer} <- [
            {fn _ -> :works end, {:works, :declared}},
            {fn _ -> {:waits, %{"run" => "run-t2"}} end, {:works, {:not_its_run, "run-t2"}}},
            {fn _ -> {:waits, line} end, {:works, :clients}},
            {fn _ -> {:waits, "run-t1"} end, {:unknown, {:cut, {:bad, "run-t1"}}}},
            {fn _ -> {:unknown, :busy} end, {:unknown, {:cut, :busy}}},
            {fn _ -> true end, {:unknown, {:cut, {:bad, true}}}},
            {fn _ -> exit(:boom) end, {:unknown, {:cut, :boom}}}
          ] do
        part = part(ctx, caf_run: c.file, runs: runs("sent"), cuts: {Says, says})
        assert waiting(part) == {:ok, %{"b1" => answer}}
        :ok = stop_supervised(Backgrounds)
      end
    end

    test "is said before the stop, and the stop says whether its run is canceled", ctx do
      c = client(ctx)
      runs = fn [caller] -> {:ok, [%{id: "run-1", caller: caller, said: :canceled}]} end
      part = part(ctx, caf_run: c.file, runs: runs)
      assert {:ok, [%{cancels_run: true}]} = Backgrounds.running(part)
      assert {:ok, %{runs: [run]}} = stop!(ctx, part)
      assert run == %{id: "run-1", said: :canceled}
    end

    test "is not said to be canceled when its row does not hold it", ctx do
      c = client(ctx)
      runs = fn [caller] -> {:ok, [%{id: "run-1", caller: caller, said: :open}]} end
      part = part(ctx, caf_run: c.file, runs: runs)
      assert {:ok, %{runs: [%{id: "run-1", said: :not_known}]}} = stop!(ctx, part)
    end

    test "with no row ran its command on this host, which ended with it", ctx do
      c = client(ctx)
      part = part(ctx, caf_run: c.file, runs: fn _ -> {:ok, []} end)
      assert {:ok, %{runs: [%{id: nil, said: :ended}]}} = stop!(ctx, part)
    end

    test "is not seen in a command that only names the file", ctx do
      file = Path.join(ctx.dir, "caf-run")
      File.write!(file, "")
      c = command(ctx, "b1", ~s("$sh" -c "$kid" kid "$1" & #{@wait}), [file])
      heard(c.port, "kid")
      row(ctx, "b1", c.pid)
      assert {:ok, [%{cancels_run: false}]} = Backgrounds.running(part(ctx, caf_run: file))
    end
  end

  test "a command with no known process names what works, and its agent is asked on request",
       ctx do
    more = %{kind: "monitor", pid: nil, proc_start: nil, unread: "monitor"}
    row(ctx, "m1", ctx.neighbor.pid, more)
    part = part(ctx)
    works = %{unread: "monitor", works: :task_stop, by: "app-main"}
    assert stop!(ctx, part, "m1") == {:refused, {:no_pid, works}}
    refute_received {:told, _, _, _, _}

    assert Backgrounds.stop(part, "app-main", "m1", "operator", ask: true) ==
             {:ok, %{asked: "app-main"}}

    assert_received {:told, "app-main", text, "background:s1:m1:stop", true}
    assert text =~ "operator asks you to end background command m1 (`mix test`)"
    assert text =~ "Call `TaskStop m1`."
    assert Backgrounds.stop(part, "app-main", "none", "operator") == {:refused, :no_task}
  end

  test "a command whose process is not found is not taken for ended", ctx do
    c = command(ctx, "b1", "read -r _ <&4")
    output = Path.join(ctx.dir, "another.output")
    row(ctx, "b1", c.pid, %{pid: nil, proc_start: nil, output: output})
    part = part(ctx)
    {:ok, _} = Backgrounds.check(part)
    works = %{unread: "not_found", works: :task_stop, by: "app-main"}
    assert stop!(ctx, part) == {:refused, {:no_pid, works}}
    {:ok, _} = Backgrounds.check(part)

    assert {:ok, [%{task: "b1", unread: "not_found", stop: nil}]} =
             Backgrounds.running(part, "app-main")

    assert runs?(ctx, c.pid)
  end

  test "many commands are asked of the app side by side, and one not answered is unknown", ctx do
    line = %{"line" => "done", "file" => "/tmp/log"}
    for task <- ~w(b1 b2 b3), do: row(ctx, task, command(ctx, task, @wait).pid)
    row(ctx, "b4", ctx.neighbor.pid, %{pid: nil, proc_start: nil, unread: "not_found"})
    test = self()

    # Each says that it was asked. It answers once told to, which no one tells b3.
    says = fn %{task: task, runs: []} ->
      send(test, {:asked, task, self()})

      receive do
        :go -> if task == "b1", do: {:waits, line}, else: :works
      end
    end

    part = part(ctx, cuts: {__MODULE__.Says, says})
    answer = Task.async(fn -> waiting(part, ~w(b1 b2 b3 b4 b5)) end)

    # Asked one after the other, the second would be asked only once the first gave no answer.
    assert_receive {:asked, "b1", b1}, scaled(20_000)
    assert_receive {:asked, "b2", b2}, scaled(20_000)
    for pid <- [b1, b2], do: send(pid, :go)

    assert Task.await(answer, scaled(30_000)) ==
             {:ok,
              %{
                "b1" => {:waits, line},
                "b2" => {:works, :declared},
                "b3" => {:unknown, {:cut, :timeout}},
                "b4" => {:unknown, {:no_pid, "not_found"}},
                "b5" => {:unknown, :no_task}
              }}

    assert waiting(part, []) == {:ok, %{}}
  end

  # A script that waits for its kid, as one waits for a `caf-run`. With `set -m` the kid leads a
  # group of its own, and the script would go on if it saw the kid stop. What either does after a
  # signal or an end is in the file `log`, whole once both have ended.
  describe "a cut" do
    @trapping ~S(trap 'echo "$0 trap" >>"$1"' HUP TERM INT; echo "$0 $$" >&3; ) <>
                ~S[while :; do read -r _ <&4; case $? in 0) exit 3 ;; 1) exit ;; esac; done]
    @script ~S(log=$1; trap 'echo trap >>"$log"' HUP TERM INT; set -m; ) <>
              ~S("$sh" -c "$2" kid "$log" & wait "$!"; s=$?; ) <>
              ~S(echo "past $s" >>"$log"; echo "past $s" >&3; read -r _ <&4)

    defp script(ctx, more \\ %{}) do
      log = Path.join(ctx.dir, "log")
      File.write!(log, "")
      c = command(ctx, "b1", @script, [log, @trapping])
      kid = heard(c.port, "kid")
      procs = read(ctx).procs
      held = for pid <- [c.pid, kid], do: %{pid: pid, start: procs[pid].start}
      # A stopped process does not see its pipe close, so none is left stopped.
      on_exit(fn ->
        for one <- Enum.reverse(held), do: Holder.Process.signal(ctx.procs, one, "CONT")
      end)

      Map.merge(c, %{kid: kid, log: log, held: held, id: row(ctx, "b1", c.pid, more)})
    end

    defp cut(ctx, part, look) do
      answer = Backgrounds.cut(part, "app-main", "b1", "mover", look)
      neighbor_lives(ctx)
      answer
    end

    # Its processes run, its row holds no stop, and only the kid's own end takes the script on.
    defp goes_on(ctx, c) do
      procs = read(ctx).procs
      assert [false, false] = for(%{pid: pid} <- c.held, do: procs[pid].stopped)
      assert %{stop: nil, stop_found: nil, ended_at: nil} = stored(ctx, c.id)
      Port.command(c.port, "end\n")
      assert heard(c.port, "past") == 3
      assert File.read!(c.log) == "past 3\n"
      neighbor_lives(ctx)
    end

    defp frozen(ctx, c, stop, clients) do
      for held <- c.held, do: {:ok, :sent} = Holder.Process.signal(ctx.procs, held, "STOP")
      found = Stop.found(%{stored: c.held, clients: clients})
      Table.update(ctx.rows, c.id, stop: stop, stop_round: 0, stop_found: found)
    end

    defp settled(ctx, id, done) do
      await(fn ->
        row = stored(ctx, id)
        if done.(row), do: {:ok, row}, else: {:not_yet, row}
      end)
    end

    test "ends all of it, and nothing of it runs a trap or sees an end", ctx do
      c = script(ctx)
      test = self()

      look = fn seen ->
        procs = read(ctx).procs
        send(test, {:seen, seen, for(%{pid: pid} <- seen.processes, do: procs[pid].stopped)})
        :waits
      end

      assert {:ok, %{stopped: true, runs: []}} = cut(ctx, part(ctx), look)
      held = c.held
      assert_received {:seen, %{processes: ^held, clients: []}, [true, true]}
      refute runs?(ctx, c.pid) or runs?(ctx, c.kid)
      assert File.read!(c.log) == ""
      assert stored(ctx, c.id) == nil
    end

    test "that the look refuses lets it go on, from the bottom up", ctx do
      c = script(ctx)
      assert cut(ctx, part(ctx), fn _ -> {:works, :past} end) == {:refused, {:works, :past}}
      goes_on(ctx, c)
    end

    test "whose look hangs or ends lets it go on", ctx do
      c = script(ctx)
      part = part(ctx, stop_look: 100)

      hangs = fn _ ->
        receive do
          :never -> :waits
        end
      end

      assert cut(ctx, part, hangs) == {:refused, {:works, {:look, :timeout}}}
      assert cut(ctx, part, fn _ -> exit(:boom) end) == {:refused, {:works, {:look, :boom}}}
      goes_on(ctx, c)
    end

    test "names a process that does not stop within the bound, and lets the others go on", ctx do
      c = script(ctx)
      kill = Path.join(ctx.dir, "kill")

      File.write!(kill, """
      #!#{program!(:sh)}
      [ "$1 $3" = "-STOP #{c.kid}" ] || exec "#{program!(:kill)}" "$@"
      """)

      File.chmod!(kill, 0o755)
      part = part(ctx, programs: programs(host(), %{kill: kill}), stop_still: scaled(2_000))
      look = fn _ -> raise "not all of it is stopped" end
      assert {:refused, {:works, {:not_stopped, [kid]}}} = cut(ctx, part, look)
      assert kid == List.last(c.held)
      goes_on(ctx, c)
    end

    test "is refused for a command with a protected process, or with a stop on its row", ctx do
      c = script(ctx)
      agent(ctx, "other", c.kid)
      part = part(ctx)
      waits = fn _ -> :waits end
      assert {:refused, {:works, {:protected, [%{what: :agent}]}}} = cut(ctx, part, waits)
      goes_on(ctx, c)
      Table.update(ctx.rows, c.id, stop: "unknown")
      assert cut(ctx, part, waits) == {:refused, {:stop, "unknown"}}
    end

    test "and a stop do not join", ctx do
      script(ctx)
      part = part(ctx)
      stop = fn _ -> {:works, Backgrounds.stop(part, "app-main", "b1", "operator")} end
      assert cut(ctx, part, stop) == {:refused, {:works, {:refused, {:stop, "stilling"}}}}
    end

    test "that a restart finds before its look lets it go on", ctx do
      c = script(ctx)
      frozen(ctx, c, "stilling", [])
      part(ctx)
      settled(ctx, c.id, &(&1.stop == nil))
      goes_on(ctx, c)
    end

    # Before `Backgrounds` starts, and without it: `LetGo` writes nothing.
    test "that a restart finds before its look is let go on first by `LetGo`", ctx do
      c = script(ctx)
      frozen(ctx, c, "stilling", [])
      stored = stored(ctx, c.id)
      start_supervised!({LetGo, Keyword.take(ctx.opts, [:db, :host, :programs, :holder])})
      procs = read(ctx).procs
      assert [false, false] = for(%{pid: pid} <- c.held, do: procs[pid].stopped)
      assert stored(ctx, c.id) == stored
      part(ctx)
      settled(ctx, c.id, &(&1.stop == nil))
      goes_on(ctx, c)
    end

    test "whose look said yes stays stopped through `LetGo`", ctx do
      c = script(ctx)
      frozen(ctx, c, "cut", [])
      start_supervised!({LetGo, Keyword.take(ctx.opts, [:db, :host, :programs, :holder])})
      procs = read(ctx).procs
      assert [true, true] = for(%{pid: pid} <- c.held, do: procs[pid].stopped)
    end

    test "that a restart finds after its look is marked and ended", ctx do
      c = script(ctx)
      [_, kid] = c.held
      frozen(ctx, c, "cut", [kid])
      test = self()
      tries = :counters.new(1, [])

      # The first mark gets no answer: nothing is ended, and it is asked again.
      mark = fn callers ->
        :counters.add(tries, 1, 1)
        first = :counters.get(tries, 1) == 1
        send(test, {:mark, callers, runs?(ctx, c.pid) and runs?(ctx, c.kid)})
        if first, do: {:unknown, :busy}, else: :ok
      end

      part(ctx, mark: mark, retry: 50)
      settled(ctx, c.id, &(&1 == nil))
      callers = ["#{kid.pid} #{kid.start}"]
      assert_received {:mark, ^callers, true}
      assert_received {:mark, ^callers, true}
      assert File.read!(c.log) == ""
      neighbor_lives(ctx)
    end

    test "whose run had ended before the mark goes on", ctx do
      c = script(ctx)
      frozen(ctx, c, "cut", [List.last(c.held)])
      test = self()

      part(ctx,
        mark: fn _callers ->
          send(test, {:mark, for(%{pid: pid} <- c.held, do: read(ctx).procs[pid].stopped)})
          {:refused, {:ended, ["run-1"]}}
        end
      )

      settled(ctx, c.id, &(&1.stop == nil))
      assert_received {:mark, [true, true]}
      goes_on(ctx, c)
    end

    # Somebody else let it go on. Its run may be marked already, so the mark decides, not the read.
    test "that a restart finds after its look, but that runs, is ended once it is marked", ctx do
      c = script(ctx)
      found = Stop.found(%{stored: c.held, clients: [List.last(c.held)]})
      Table.update(ctx.rows, c.id, stop: "cut", stop_round: 0, stop_found: found)
      test = self()

      part(ctx,
        mark: fn callers ->
          send(test, {:mark, callers})
          :ok
        end
      )

      settled(ctx, c.id, &(&1 == nil))
      assert_received {:mark, [_kid]}
      refute runs?(ctx, c.pid) or runs?(ctx, c.kid)
      neighbor_lives(ctx)
    end
  end
end
