defmodule CodingAgentFramework.CutEndsTest do
  @moduledoc """
  A person's end of a main session that a restart of `Sessions` cut past its deadline (F-951,
  `Start.tla`'s OwedEnd and CutOwed), ended by a real `Recoveries` with a real `Sessions`,
  tmux server and dtach socket. No signal went before the cut, which the row does not say. Each
  check is a call, so the test decides what happens between the settle and the end.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Recoveries, Registry, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.{TmuxSampler, Watch}
  alias CodingAgentFramework.Sessions.Table

  @moduletag :capture_log
  @press 60_000

  defmodule Between do
    @moduledoc false
    # `Sessions`, but its second answer to `ends_owed` is the test's.
    use GenServer

    @impl true
    def init({sessions, answer}), do: {:ok, {sessions, answer, 0}}

    @impl true
    def handle_call(:ends_owed, _from, {sessions, answer, 1}),
      do: {:reply, answer, {sessions, answer, 2}}

    def handle_call(message, _from, {sessions, answer, asked}) do
      asked = if message == :ends_owed, do: asked + 1, else: asked
      {:reply, GenServer.call(sessions, message, scaled(20_000)), {sessions, answer, asked}}
    end
  end

  setup {SessionsSetup, :sessions}

  setup ctx do
    opts = [db: ctx.opts[:db], start_id: "s1", host: "test", instance: "a"]
    acts = start_supervised!({Acts, opts})
    watch = start_supervised!({Watch, db: ctx.opts[:db], remedies: Watch.default_remedies()})
    sampler = {TmuxSampler, server: ctx.server, holder: ctx.holder, db: ctx.opts[:db]}
    ctx = Map.merge(ctx, %{acts: acts, watch: watch, sampler: start_supervised!(sampler)})
    {ctx, pid} = if ctx[:delegate], do: late_delegate(ctx), else: cut_end(ctx)
    {:ok, acts: acts, watch: watch, sampler: ctx.sampler, sessions: ctx.sessions, pid: pid}
  end

  test "a cut end whose session stays idle is ended, once", ctx do
    healer = healer!(ctx, ctx.sessions)
    assert {:ok, %{ends: [id]}} = Recoveries.check(healer)
    refute alive?(ctx.pid)
    assert [%{id: ^id, outcome: "recovered", answer: "ended"}] = ends(ctx)

    assert {:ok, %{reason: nil}} =
             await(fn ->
               settle(ctx)
               row = row(ctx)
               if row.status == "ended", do: {:ok, row}, else: row
             end)

    assert {:ok, %{ends: []}} = Recoveries.check(healer)
    assert [_] = ends(ctx)
  end

  test "a turn a person began since is not cut, and the session is running again", ctx do
    healer = healer!(ctx, ctx.sessions)
    assert {:ok, _} = type(ctx, "main", "busy")
    assert {:ok, _} = await(fn -> busy(ctx) end, scaled(10_000))

    assert {:ok, %{ends: []}} = Recoveries.check(healer)
    assert ends(ctx) == []
    settle(ctx)
    assert %{status: "running", reason: nil, end_asked: nil} = row(ctx)
    assert {:ok, %{ends: []}} = Recoveries.check(healer)
    assert alive?(ctx.pid)
  end

  test "a second read that fails, or names it no longer, ends nothing and leaves no claim", ctx do
    for answer <- [{:unknown, {:timeout, 5_000}}, {:ok, []}] do
      {:ok, between} = GenServer.start_link(Between, {ctx.sessions, answer})
      healer = healer!(ctx, between)
      assert {:ok, %{ends: []}} = Recoveries.check(healer)
      assert {_, _, 2} = :sys.get_state(between, scaled(10_000))
      assert ends(ctx) == []
      assert alive?(ctx.pid)
      assert %{status: "stopping", reason: "end_cut"} = row(ctx)
    end

    # The next check reads both, and ends it.
    assert {:ok, %{ends: [_]}} = Recoveries.check(healer!(ctx, ctx.sessions))
    refute alive?(ctx.pid)
  end

  # Nobody but its own part asked: its `end_session` was written, so it takes no turn.
  @tag :delegate
  test "a delegate stopped after its end was written is ended, once, with no person's ask", ctx do
    assert %{status: "stopping", reason: "no_exit", end_asked: nil} = row(ctx)
    healer = healer!(ctx, ctx.sessions)
    assert {:ok, %{ends: [id]}} = Recoveries.check(healer)
    refute alive?(ctx.pid)
    assert [%{id: ^id, outcome: "recovered"}] = ends(ctx)

    assert {:ok, _} =
             await(fn ->
               settle(ctx)
               row = row(ctx)
               if row.status == "stopped", do: {:ok, row}, else: row
             end)

    assert {:ok, %{ends: []}} = Recoveries.check(healer)
  end

  defp healer!(ctx, sessions) do
    opts = [
      sampler: ctx.sampler,
      watch: ctx.watch,
      holder: ctx.holder,
      programs: programs(),
      sessions: sessions,
      server: ctx.server,
      acts: ctx.acts,
      size: {80, 24},
      end_grace: 300
    ]

    assert {:ok, _} = TmuxSampler.sample(ctx.sampler)
    start_supervised!(Supervisor.child_spec({Recoveries, opts}, id: make_ref()))
  end

  # The end waits for a row still sending until its deadline, when the restart cuts it.
  defp cut_end(ctx) do
    Process.exit(ctx.sessions, :kill)
    ctx = %{ctx | sessions: own_sessions(ctx)}
    {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, "main", ctx.account, launch(ctx, :at_start))
    Agent.update(ctx.open, &Map.put(&1, {"main", :sending}, [7]))
    stop = Task.async(fn -> Sessions.end_main(ctx.sessions, "main", press: @press) end)
    ctx = cut(ctx, stop)
    assert %{status: "stopping", reason: "end_cut"} = row(ctx)
    {ctx, pid}
  end

  # A quiet end of a delegate whose process does not exit, cut the same way.
  defp late_delegate(ctx) do
    Process.exit(ctx.sessions, :kill)
    ctx = %{ctx | sessions: own_sessions(ctx)}
    launch = Keyword.put(headless(ctx, :on_message), :parent, "lead")
    {:ok, %{pid: pid} = row} = Sessions.start(ctx.sessions, "main", ctx.account, launch)
    turn_ended(ctx, row.session_id, scaled(20_000))
    assert {:ok, %{status: 0}} = kill(pid, "-STOP")
    stop = Task.async(fn -> Sessions.stop(ctx.sessions, "main", press: @press) end)
    {cut(ctx, stop), pid}
  end

  # The stop meets the busy store at its deadline, and `Sessions` is killed. The new one settles
  # the row.
  defp cut(ctx, stop) do
    waits = fn ->
      if :sys.get_state(ctx.sessions, scaled(10_000)).pending["main"], do: {:ok, :waits}
    end

    assert {:ok, _} = await(waits, scaled(20_000))
    assert %{status: "stopping"} = row(ctx)
    assert {:ok, held} = await(fn -> Store.hold(ctx.opts[:db]) end, scaled(10_000))
    Agent.update(ctx.clock, &(&1 + 60_000))
    owed = fn -> if :sys.get_state(ctx.sessions, scaled(10_000)).owed != [], do: {:ok, :owed} end
    assert {:ok, _} = await(owed, scaled(20_000))
    send(ctx.sessions, :look)
    assert {:unknown, :deadline} = Task.await(stop, scaled(30_000))

    ref = Process.monitor(ctx.sessions)
    Process.exit(ctx.sessions, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, scaled(5_000)
    :ok = Store.let_go(held)
    Agent.update(ctx.open, fn _ -> %{} end)
    ctx = %{ctx | sessions: own_sessions(ctx)}
    settle(ctx)
    ctx
  end

  # Its look runs only when a test sends it.
  defp own_sessions(ctx) do
    child = {Sessions, Keyword.put(ctx.opts, :look, 600_000)}
    start_supervised!(Supervisor.child_spec(child, id: make_ref(), restart: :temporary))
  end

  defp settle(ctx) do
    send(ctx.sessions, :deadline)
    :sys.get_state(ctx.sessions, scaled(20_000))
  end

  defp busy(ctx) do
    {:ok, _} = Registry.read(ctx.registry)
    {:ok, %{rows: rows}} = Registry.rows(ctx.registry, "work")
    Enum.find_value(rows, &(&1.pid == ctx.pid and &1.status == "busy" and {:ok, &1}))
  end

  defp ends(ctx) do
    {:ok, rows} = Acts.rows(ctx.acts, act: "end")
    rows
  end

  defp row(ctx), do: Table.get(ctx.table, "test", "main")
end
