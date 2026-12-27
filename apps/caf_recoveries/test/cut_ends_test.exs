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

  alias CodingAgentFramework.{Acts, Holder, Recoveries, RecoveriesSetup, Registry, Sessions}
  alias CodingAgentFramework.{SessionsSetup, Store}
  alias CodingAgentFramework.{TmuxSampler, Watch}
  alias CodingAgentFramework.Sessions.Table

  @moduletag :capture_log
  @press 60_000

  defmodule Between do
    @moduledoc false
    # `Sessions`, but the test gives some answers to `ends_owed`, each by its number from 0.
    # It counts them.
    use GenServer

    @impl true
    def init({sessions, answers}), do: {:ok, {sessions, answers, 0}}

    @impl true
    def handle_call(:ends_owed, _from, {sessions, answers, asked}) do
      answer = answers[asked] || GenServer.call(sessions, :ends_owed, scaled(20_000))
      {:reply, answer, {sessions, answers, asked + 1}}
    end

    def handle_call(message, _from, {sessions, _, _} = state),
      do: {:reply, GenServer.call(sessions, message, scaled(20_000)), state}
  end

  setup {SessionsSetup, :sessions}

  setup ctx do
    opts = [db: ctx.opts[:db], start_id: "s1", host: "test", instance: "a"]
    acts = start_supervised!({Acts, opts})
    # Which part's cues reach which `Recoveries`; a cue of any other part is lost.
    wires = start_supervised!(Supervisor.child_spec({Agent, fn -> %{} end}, id: :wires))
    ctx = Map.put(ctx, :wires, wires)
    watch = [db: ctx.opts[:db], remedies: Watch.default_remedies(), notify: notify(ctx, :watch)]
    watch = start_supervised!({Watch, watch})
    sampler = {TmuxSampler, server: ctx.server, holder: ctx.holder, db: ctx.opts[:db]}
    ctx = Map.merge(ctx, %{acts: acts, watch: watch, sampler: start_supervised!(sampler)})
    {ctx, pid} = if ctx[:delegate], do: late_delegate(ctx), else: cut_end(ctx)
    parts = [acts: acts, watch: watch, sampler: ctx.sampler, wires: wires]
    {:ok, parts ++ [sessions: ctx.sessions, pid: pid]}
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
    failed = {:unknown, {:timeout, 5_000}}
    nothing = {:ok, %{ended: [], claimed: [], ends: []}}

    for {answer, checked} <- [{failed, failed}, {{:ok, []}, nothing}] do
      {:ok, between} = GenServer.start_link(Between, {ctx.sessions, %{1 => answer}})
      # Its own repeat is far away, so it ends nothing in the rounds after.
      healer = healer!(ctx, between, again_after: 600_000)
      assert Recoveries.check(healer) == checked
      assert {_, _, 2} = :sys.get_state(between, scaled(10_000))
      assert ends(ctx) == []
      assert alive?(ctx.pid)
      assert %{status: "stopping", reason: "end_cut"} = row(ctx)
    end

    # The next check reads both, and ends it.
    assert {:ok, %{ends: [_]}} = Recoveries.check(healer!(ctx, ctx.sessions))
    refute alive?(ctx.pid)
  end

  # F-953 (`Start.tla`'s LookMissed, then CueRepeats). Only the cue of the end owed is sent on.
  test "a cue that is lost is sent again, with no other change on the host", ctx do
    ctx = cued_sessions(ctx, {200, 800})
    assert_receive {:cued, %{topic: "owed:test", ids: [_]}}, scaled(5_000)
    healer = healer!(ctx, ctx.sessions)
    _ = cues()
    wire(ctx, :sessions, healer)
    gone(ctx)
    assert {:ok, [_]} = await(fn -> settled(ctx) end)

    # The row is not settled yet, so the cue comes on, and finds the claim.
    before = cues()
    for _ <- 1..2, do: assert_receive({:cued, %{topic: "owed:test"}}, scaled(5_000))
    :sys.get_state(healer, scaled(10_000))
    assert before |> Enum.map(& &1.topic) |> Enum.uniq() |> Enum.all?(&(&1 == "owed:test"))
    assert [%{outcome: "recovered"}] = ends(ctx)

    # With nothing owed no timer runs.
    assert {:ok, _} = await(fn -> settle(ctx) && row(ctx).status == "ended" && {:ok, :ended} end)
    assert {:ok, _} = await(fn -> if end_cue(ctx).timer == nil, do: {:ok, :none} end)
    assert %{gap: nil, ref: nil} = end_cue(ctx)
  end

  test "a look that fails is made again at the next cue", ctx do
    ctx = cued_sessions(ctx, {200, 800})
    failed = {:unknown, {:timeout, 5_000}}
    # The first look fails at its first read, the next one right before its claim.
    {:ok, between} = GenServer.start_link(Between, {ctx.sessions, %{0 => failed, 2 => failed}})
    wire(ctx, :sessions, healer!(ctx, between, again_after: 600_000))
    gone(ctx)
    assert {:ok, [%{outcome: "recovered"}]} = await(fn -> settled(ctx) end)
    assert {_, _, asked} = :sys.get_state(between, scaled(10_000))
    assert asked >= 5
  end

  test "the gap doubles to its bound, and starts anew when the session turns idle", ctx do
    assert %{first: 30_000, most: 600_000} = end_cue(ctx)
    Agent.update(ctx.open, &Map.put(&1, {"main", :sending}, [7]))
    ctx = cued_sessions(ctx, {600_000, 2_400_000})
    {:ok, between} = GenServer.start_link(Between, {ctx.sessions, %{}})
    healer = healer!(ctx, between)
    wire(ctx, :sessions, healer)
    assert {:ok, _} = await(fn -> if end_cue(ctx).ref, do: {:ok, :cued} end)

    gaps =
      for _ <- 1..3 do
        send(ctx.sessions, {:end_owed, end_cue(ctx).ref})
        end_cue(ctx).gap
      end

    assert gaps == [1_200_000, 2_400_000, 2_400_000]
    assert {:ok, %{ends: []}} = Recoveries.check(healer)
    settle(ctx)
    assert end_cue(ctx).gap == 2_400_000
    assert alive?(ctx.pid)

    # No row changes with it: the next settle reads it.
    Agent.update(ctx.open, fn _ -> %{} end)
    settle(ctx)
    assert end_cue(ctx).gap == 600_000
    gone(ctx)
  end

  test "an end that waits for a person costs one read a cue, and a clear looks at once", ctx do
    ctx = cued_sessions(ctx, {600_000, 600_000})
    {id, state} = tried(ctx)
    {:ok, between} = GenServer.start_link(Between, {ctx.sessions, %{}})
    healer = healer!(ctx, between)

    for asked <- 1..3 do
      assert {:ok, %{ends: []}} = Recoveries.check(healer)
      assert {_, _, ^asked} = :sys.get_state(between, scaled(10_000))
    end

    assert alive?(ctx.pid)
    assert [%{id: ^id}] = ends(ctx)
    assert {:ok, [%{id: sym}]} = Watch.read(ctx.watch, status: "asked", state: state)
    end_cue(ctx)
    _ = cues()

    # The `Watch`'s cue alone reaches it; the next one of the end owed is 10 minutes away.
    wire(ctx, :watch, healer)
    assert {:ok, :answered} = Watch.clear(ctx.watch, sym, "sam")
    gone(ctx)
    assert {:ok, [_, %{outcome: "recovered"}]} = await(fn -> settled(ctx) end)
    assert cues() == []
  end

  test "a look after a clear that fails is made again, with no cue at all", ctx do
    ctx = cued_sessions(ctx, {600_000, 600_000})
    {_id, state} = tried(ctx)
    failed = {:unknown, {:timeout, 5_000}}
    # The clear's look fails at its first read, and the next one at the read before its claim.
    {:ok, between} = GenServer.start_link(Between, {ctx.sessions, %{1 => failed, 3 => failed}})
    healer = healer!(ctx, between, again_after: 50)
    assert {:ok, %{ends: []}} = Recoveries.check(healer)
    assert {:ok, [%{id: sym}]} = Watch.read(ctx.watch, status: "asked", state: state)
    assert {:ok, :answered} = Watch.clear(ctx.watch, sym, "sam")

    # The clear's one cue. No part's cues are wired.
    :ok = Recoveries.cue(healer)
    gone(ctx)
    assert {:ok, [_, %{outcome: "recovered"}]} = await(fn -> settled(ctx) end)
    :sys.get_state(healer, scaled(10_000))
    assert {_, _, 6} = :sys.get_state(between, scaled(10_000))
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

  # A cue goes to the test, and to the `Recoveries` wired to its part, as `Cues` routes it.
  defp notify(%{wires: wires}, part) do
    me = self()
    %{topics: topics, cue: cue} = Recoveries.reads()

    fn %{topic: topic} = sent ->
      if part == :sessions, do: send(me, {:cued, sent})
      healer = Agent.get(wires, & &1[part])
      if healer && hd(String.split(topic, ":")) in topics, do: cue.(healer, sent)
      :ok
    end
  end

  defp wire(ctx, part, healer), do: Agent.update(ctx.wires, &Map.put(&1, part, healer))

  # `Sessions` started again, its cues sent to the test, and the end owed cued by these gaps.
  defp cued_sessions(ctx, gaps) do
    ref = Process.monitor(ctx.sessions)
    Process.exit(ctx.sessions, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, scaled(5_000)
    opts = Keyword.merge(ctx.opts, notify: notify(ctx, :sessions), end_cue: gaps)
    ctx = %{ctx | opts: opts}
    %{ctx | sessions: own_sessions(ctx)}
  end

  # The end of this state was tried and settled unknown: it waits for a person.
  defp tried(ctx) do
    row = row(ctx)
    start = Holder.Process.normal(row.proc_start)
    state = "test:#{RecoveriesSetup.key(ctx)}:end:main:#{ctx.pid}:#{start}"
    {:ok, id} = Acts.claim(ctx.acts, RecoveriesSetup.actor(ctx), row.socket, state, :end)
    {:ok, :unknown} = Acts.settle(ctx.acts, id, :unknown, reason: :alive, acted: true)
    {id, state}
  end

  defp end_cue(ctx), do: :sys.get_state(ctx.sessions, scaled(10_000)).end_cue

  defp cues do
    receive do
      {:cued, cue} -> [cue | cues()]
    after
      0 -> []
    end
  end

  defp gone(ctx) do
    gone = fn -> if not alive?(ctx.pid), do: {:ok, :gone} end
    assert {:ok, :gone} = await(gone, scaled(10_000))
  end

  defp settled(ctx) do
    ends = ends(ctx)
    if ends != [] and Enum.all?(ends, &(&1.status == "settled")), do: {:ok, ends}
  end

  defp healer!(ctx, sessions, more \\ []) do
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

    opts = opts ++ more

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
    # The stop's first read is a message of its own: a delegate's end is written once the call
    # waits for the exit (`:stop`), a held main session's call goes on asking (`:ask`).
    kind = if row(ctx).role == "delegate", do: :stop, else: :ask

    waits = fn ->
      case :sys.get_state(ctx.sessions, scaled(10_000)).pending["main"] do
        %{kind: ^kind} -> {:ok, :waits}
        _ -> nil
      end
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
