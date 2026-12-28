defmodule CodingAgentFramework.SessionsScopeTest do
  @moduledoc """
  A stop on a scoped host answers only once the session's scope is empty (F-1016,
  `model/tla/Scope.tla`'s ToldIsWhole and StopIsTold). A stand-in plays the user systemd
  (`CodingAgentFramework.ScopeStandIn`), but for the tests tagged `:systemd_user`, which run on
  the host's own.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{ClaudeStandIn, Holder, Host, ScopeStandIn, Sessions}
  alias CodingAgentFramework.{SessionsSetup, SystemdUser}
  alias CodingAgentFramework.Sessions.Table

  @moduletag :capture_log

  setup {SessionsSetup, :sessions}

  test "a stop whose scope is not empty is unknown, stays in sight, and is tried until it is",
       ctx do
    sessions = scoped(ctx)

    {:ok, %{session_id: id}} =
      Sessions.start(sessions, "one", ctx.account, launch(ctx, :at_start))

    # An agent's scope has a stop bound of its own, named by who starts the agent.
    assert [options] = ScopeStandIn.options(ctx.dir)
    assert List.last(options) == "--property=TimeoutStopSec=10000ms"

    {read, stop} = stop_left(ctx, &Sessions.stop(sessions, "one", &1))

    # The settle runs in a task, so another call is answered meanwhile.
    assert {:ok, _} = Sessions.viewer_argv(sessions, "one")
    assert %{status: "stopping", reason: nil} = Table.get(ctx.table, "test", "one")

    advance(ctx)
    assert {:unknown, {:left, left}} = Task.await(stop, scaled(10_000))
    assert %{unit: unit, count: nil, pids: [], says: says} = left
    assert unit <> ".scope" == read
    assert says =~ "tries again"
    assert %{status: "stopping", reason: "left"} = Table.get(ctx.table, "test", "one")

    # Tried again with no cue, the name not free meanwhile.
    reads = length(ScopeStandIn.reads(ctx.dir))
    assert {:ok, _} = await(fn -> more_reads(ctx, reads + 4) end, scaled(10_000))
    assert %{status: "stopping", reason: "left"} = Table.get(ctx.table, "test", "one")
    resume = fn -> Sessions.resume(sessions, "one", ctx.account, id, launch(ctx, :at_start)) end
    assert {:refused, _} = resume.()

    File.rm!(ScopeStandIn.left(ctx.dir))
    assert {:ok, %{reason: nil}} = row_when(ctx, "one", &(&1.status == "stopped"))
    assert {:ok, %{session_id: ^id}} = resume.()
  end

  test "a person's end left at its deadline goes on after a restart, and ends the row", ctx do
    sessions = scoped(ctx)
    {:ok, _} = Sessions.start(sessions, "two", ctx.account, launch(ctx, :at_start))
    {_read, stop} = stop_left(ctx, &Sessions.end_main(sessions, "two", &1))
    advance(ctx)
    assert {:unknown, {:left, %{says: says}}} = Task.await(stop, scaled(10_000))

    # Told from 2 minutes on, by one time that a restart keeps.
    advance(ctx)
    assert {:ok, []} = Sessions.stops_left(sessions)
    advance(ctx)

    assert {:ok, [%{name: "two", parent: nil, says: ^says} = left]} =
             Sessions.stops_left(sessions)

    stop_supervised!(:scoped)
    again = scoped(ctx)
    reads = length(ScopeStandIn.reads(ctx.dir))
    assert {:ok, _} = await(fn -> more_reads(ctx, reads + 2) end, scaled(10_000))
    state_of(again)
    assert %{status: "stopping", reason: "left"} = Table.get(ctx.table, "test", "two")
    assert {:ok, [^left]} = Sessions.stops_left(again)
    flush_owed()
    assert_receive {:owed, _}, scaled(5_000)

    File.rm!(ScopeStandIn.left(ctx.dir))
    assert {:ok, %{reason: nil, end_asked: nil}} = row_when(ctx, "two", &(&1.status == "ended"))
    assert {:ok, []} = Sessions.stops_left(again)
  end

  test "a stop cut by a restart while its scope is emptied is settled by the next life", ctx do
    sessions = scoped(ctx)
    {:ok, _} = Sessions.start(sessions, "three", ctx.account, launch(ctx, :at_start))
    Process.flag(:trap_exit, true)
    {_read, stop} = stop_left(ctx, &Sessions.stop(sessions, "three", &1))
    stop_supervised!(:scoped)
    assert {:unknown, {:exit, _}} = Task.await(stop, scaled(5_000))

    scoped(ctx)
    assert {:ok, _} = row_when(ctx, "three", &(&1.reason == "left"))
    File.rm!(ScopeStandIn.left(ctx.dir))
    assert {:ok, _} = row_when(ctx, "three", &(&1.status == "stopped"))
  end

  test "a start stopped before its confirm waits for its scope too", ctx do
    sessions = scoped(ctx)
    bare = Keyword.delete(headless(ctx, :on_message), :first)
    start = Task.async(fn -> Sessions.start(sessions, "four", ctx.account, bare) end)
    assert {:ok, _} = row_when(ctx, "four", &(&1.viewer != nil))
    {_read, stop} = stop_left(ctx, &Sessions.stop(sessions, "four", &1))
    advance(ctx)
    assert {:unknown, {:left, _}} = Task.await(stop, scaled(10_000))
    assert {:unknown, {:left, _}} = Task.await(start, scaled(10_000))
    assert %{status: "stopping", reason: "left"} = Table.get(ctx.table, "test", "four")

    File.rm!(ScopeStandIn.left(ctx.dir))
    assert {:ok, _} = row_when(ctx, "four", &(&1.status == "stopped"))
  end

  # The real systemd: a child that ignores TERM, as a run of the session may, is ended before the
  # stop answers, within the scope's own bound.
  @tag :systemd_user
  test "a stop ends a child that ignores TERM before it answers", ctx do
    {sessions, ctl} = on_systemd(ctx)
    {unit, child} = start_with_child(ctx, sessions, ctl)

    assert {:ok, %{output: "10s\n"}} =
             ctl.(["show", "-p", "TimeoutStopUSec", "--value", "--", unit])

    assert {:ok, :stopped} = Sessions.stop(sessions, "real", press: @press)
    refute alive?(child)

    assert {:ok, %{output: "not-found\n"}} =
             ctl.(["show", "-p", "LoadState", "--value", "--", unit])
  end

  # The time of a whole stop, on this host: `mix test --only measure` with this file.
  @tag :systemd_user
  @tag :measure
  test "how long a stop takes, with nothing left and with a child that ignores TERM", ctx do
    timed = fn sessions, name ->
      {us, {:ok, :stopped}} = :timer.tc(fn -> Sessions.stop(sessions, name, press: @press) end)
      div(us, 1000)
    end

    empty = fn sessions, at ->
      for n <- 1..10 do
        name = "#{at}#{n}"
        {:ok, _} = Sessions.start(sessions, name, ctx.account, launch(ctx, :at_start))
        timed.(sessions, name)
      end
    end

    IO.puts("no scope, ms: #{Enum.join(empty.(ctx.sessions, "u"), " ")}")
    {sessions, ctl} = on_systemd(ctx)
    IO.puts("a scope with nothing left, ms: #{Enum.join(empty.(sessions, "s"), " ")}")
    start_with_child(ctx, sessions, ctl)
    IO.puts("a child that ignores TERM, ms: #{timed.(sessions, "real")}")
  end

  # `Sessions` on this host's own user systemd, and its `systemctl` for the test's own units.
  defp on_systemd(ctx) do
    {:ok, systemd} = SystemdUser.find()
    host = Host.local("test", program!(:kill), scope: :systemd_user)
    bus = &bus(ctx.dir, &1, &2, systemd)
    paths = %{systemd_run: bus.("run", systemd.run), systemctl: bus.("ctl", systemd.ctl)}
    ctl = fn words -> SystemdUser.run(systemd, systemd.ctl, ["--user" | words]) end
    {scoped(ctx, programs(host, paths)), ctl}
  end

  # Starts `real`, which has a child that ignores TERM: its unit and the child's pid.
  defp start_with_child(ctx, sessions, ctl) do
    unit = Holder.unit(ctx.holder, "real") <> ".scope"
    on_exit(fn -> ctl.(["kill", "--signal=KILL", "--", unit]) end)
    child_file = Path.join(ctx.dir, "child")
    launch = Keyword.put(launch(ctx, :at_start), :claude, with_child(ctx, child_file))
    {:ok, _} = Sessions.start(sessions, "real", ctx.account, launch)
    {:ok, text} = await(fn -> File.read(child_file) end)
    child = String.to_integer(String.trim(text))
    assert alive?(child)
    {unit, child}
  end

  defp scoped(ctx, programs \\ nil) do
    if Process.alive?(ctx.sessions), do: Process.exit(ctx.sessions, :kill)
    programs = programs || ScopeStandIn.programs(ctx.dir)
    me = self()
    told = fn cue -> if cue.topic == "owed:test", do: send(me, {:owed, cue.ids}) end
    opts = Keyword.merge(ctx.opts, programs: programs, wake: {50, 200}, notify: told)
    start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :scoped, restart: :temporary))
  end

  # A stop under way whose program is gone and whose scope reads as not empty: the unit read.
  defp stop_left(ctx, stop) do
    before = length(ScopeStandIn.reads(ctx.dir))
    File.write!(ScopeStandIn.left(ctx.dir), "")
    task = Task.async(fn -> stop.(press: @press) end)
    {:ok, reads} = await(fn -> more_reads(ctx, before + 1) end, scaled(20_000))
    {List.last(reads), task}
  end

  defp more_reads(ctx, n) do
    reads = ScopeStandIn.reads(ctx.dir)
    if length(reads) >= n, do: {:ok, reads}, else: {:reads, length(reads)}
  end

  # A stand-in that first starts a child which ignores its hangup and TERM, and waits for it.
  defp with_child(ctx, file) do
    inner = ClaudeStandIn.write!(ctx.dir, :at_start)
    path = Path.join(ctx.dir, "claude-with-child")

    File.write!(path <> ".sh", """
    trap '' HUP TERM
    echo $$ > "$1.tmp" && #{program!(:mv)} "$1.tmp" "$1"
    exec #{program!(:sleep)} 600
    """)

    File.write!(path, """
    #!#{program!(:sh)}
    [ "$1" = --version ] && exec "#{inner}" "$@"
    #{program!(:sh)} "#{path}.sh" "#{file}" >/dev/null 2>&1 </dev/null &
    #{shell_until_file(file)}
    exec "#{inner}" "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp bus(dir, name, program, systemd) do
    path = Path.join(dir, "bus-" <> name)

    File.write!(path, """
    #!#{program!(:sh)}
    exec #{program!(:env)} XDG_RUNTIME_DIR=#{systemd.runtime} #{program} "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp flush_owed do
    receive do
      {:owed, _} -> flush_owed()
    after
      0 -> :ok
    end
  end

  defp advance(ctx), do: Agent.update(ctx.clock, &(&1 + 60_000))

  defp row_when(ctx, name, ready?) do
    await(
      fn ->
        row = Table.get(ctx.table, "test", name)
        if row && ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end
end
