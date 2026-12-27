defmodule CodingAgentFramework.RecoveriesEndsTest do
  @moduledoc """
  F-891 (`HostSeat.tla`, rule 7): a node ends what an end left running, on real processes held by
  dtach. The test answers `Sessions.Node`'s stop for `Sessions`, so it loses each confirmation, and it
  hands on every cue, as `Cues` does. The facts are read in the link's own store.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Link, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.Recoveries.Ends
  alias CodingAgentFramework.Sessions.{Orders, Table}

  # A failed test prints its own log: another test's `capture_log` silences the whole VM's.
  @moduletag :capture_log

  setup {SessionsSetup, :sessions}

  setup ctx do
    path = Path.join(ctx.dir, "caf.db")
    opts = [path: path, commit: "c1", notify: fn _ -> :ok end]
    link = start_supervised!(%{id: :link, start: {Link.Node, :start_link, [opts]}})
    {:ok, %{node: store}} = Link.Node.status(link)
    {:ok, db} = Store.open(path, "")
    # `Acts` and `Ends` read one clock, which a test may set forward.
    ahead = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :ahead))
    clock = fn -> System.os_time(:millisecond) + Agent.get(ahead, & &1) end
    acts = [db: path, start_id: "s1", host: "test", instance: "a", clock: clock]
    acts = start_supervised!({Acts, acts})
    run = Orders.key(store, %{n: 1, fence: 1})
    launch = headless(ctx, :on_message) ++ [order: run]
    {:ok, %{session_id: sid}} = Sessions.start(ctx.sessions, "d1", ctx.account, launch)

    # A node marks its start before the run is there. This run has no mark, so the node may find it
    # only once its first message went in: until then it reads the mark's deadline.
    in? = &Orders.delivered?(%{fold: &1}, launch[:first].uuid)
    stream_until(ctx, sid, in?, scaled(10_000))
    own = %{link: link, store: store, db: db, path: path, acts: acts, run: run}
    ctx = ctx |> Map.merge(own) |> Map.merge(%{ahead: ahead, ends_clock: clock})
    # The node finds the run of its order in the rows.
    start_node(ctx)

    order(ctx, 1, "start", %{
      "commit" => "c1",
      "start_id" => 7,
      "account" => "work",
      "project" => "app",
      "branch" => "unit/a",
      "model" => "opus",
      "parent" => "main",
      "permission_mode" => "plan",
      "viewer" => [120, 40],
      "first" => %{"uuid" => launch[:first].uuid, "text" => "brief"}
    })

    facts_until(ctx, &Enum.any?(&1, fn f -> f.about == 1 and f.kind == "done" end))
    ctx
  end

  test "an end whose confirmation was lost is finished, and gone is told once", ctx do
    %{pid: pid} = row(ctx)
    lost_end(ctx, 2)
    assert alive?(pid)
    start_ends(ctx)
    facts = facts_until(ctx, &told?(&1, "gone"))
    refute alive?(pid)

    assert [%{state: state, outcome: "recovered", status: "settled"}] = tries(ctx)
    assert state =~ ~r/^end:d1:#{ctx.run}:2:#{pid}:.*:try:1$/

    # Neither a look with nothing owed nor a node that starts again does or tells more.
    for part <- [Sessions.Node, Ends], do: stop_supervised!(part)
    start_node(ctx)
    settled(start_ends(ctx))
    assert facts(ctx) == facts
    assert [_] = tries(ctx)
    refute told?(facts, "left")
  end

  test "a try that a restart of the node cut is used up, and the next one ends it", ctx do
    %{pid: pid} = row(ctx)
    # It takes no TERM, so the first try waits for its grace.
    assert {:ok, %{status: 0}} = kill(pid, "-STOP")
    lost_end(ctx, 2)
    ends = start_ends(ctx, grace: 600_000)
    {:ok, _} = await(fn -> if match?([_], tries(ctx)), do: {:ok, :claimed} end, scaled(10_000))
    ref = Process.monitor(ends)
    Process.exit(ends, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    for part <- [Sessions.Node, Ends], do: stop_supervised(part)
    assert alive?(pid)

    start_node(ctx)
    start_ends(ctx, grace: 50)
    facts = facts_until(ctx, &told?(&1, "gone"))
    refute alive?(pid)
    assert [%{status: "interrupted"}, %{outcome: "recovered"}] = tries(ctx)
    assert Enum.count(facts, &(&1.kind == "gone")) == 1
  end

  test "a process that is gone already is told gone, with no try", ctx do
    %{pid: pid} = row(ctx)
    lost_end(ctx, 2)
    gone(ctx, pid)
    # No cue of `Stream` is handed on here: the look alone finds it.
    start_ends(ctx)
    facts_until(ctx, &told?(&1, "gone"))
    assert tries(ctx) == []
  end

  test "a pid that another process has is left alone, and the run is told gone", ctx do
    %{pid: pid, id: id} = row(ctx)
    lost_end(ctx, 2)
    gone(ctx, pid)
    other = Port.open({:spawn_executable, program!(:cat)}, [:binary])
    {:os_pid, taken} = Port.info(other, :os_pid)
    # Two that start in one second have one start time, and here the run began long before.
    Table.update(ctx.table, id, pid: taken, proc_start: "Sat Nov 7 09:00:00 2026")

    start_ends(ctx)
    facts_until(ctx, &told?(&1, "gone"))
    assert tries(ctx) == []
    assert alive?(taken)
    Port.close(other)
  end

  test "an end that this host can't finish is told left once, and an end ordered later goes on",
       ctx do
    %{pid: pid, proc_start: start} = row(ctx)
    lost_end(ctx, 2)
    {programs, gate} = gated_kill(ctx)
    ends = start_ends(ctx, programs: programs)
    facts = facts_until(ctx, &told?(&1, "left"))
    assert %{fence: 1, body: body} = Enum.find(facts, &(&1.kind == "left"))

    assert body == %{
             "run" => ctx.run,
             "pid" => pid,
             "start" => start,
             "tries" => 3,
             "reason" => "signal_failed"
           }

    # It could end it now, and does not: also not after a restart.
    File.write!(gate, "")
    settled(ends)
    stop_supervised!(Ends)
    settled(start_ends(ctx, programs: programs))
    assert length(tries(ctx)) == 3
    assert facts(ctx) == facts
    assert alive?(pid)

    lost_end(ctx, 3)
    facts = facts_until(ctx, &told?(&1, "gone"))
    refute alive?(pid)
    assert [_, _, _, %{outcome: "recovered"}] = tries(ctx)
    assert Enum.count(facts, &(&1.kind == "left")) == 1
  end

  test "a process that ends by itself after left is told gone, also after a restart", ctx do
    %{pid: pid} = row(ctx)
    lost_end(ctx, 2)
    {programs, _gate} = gated_kill(ctx)
    start_ends(ctx, programs: programs, tries: 1)
    facts_until(ctx, &told?(&1, "left"))
    for part <- [Sessions.Node, Ends], do: stop_supervised!(part)
    start_node(ctx)
    ends = start_ends(ctx, programs: programs, tries: 1)
    settled(ends)
    refute told?(facts(ctx), "gone")

    # No cue is left to make it look: its own timer reads the process.
    flush()
    gone(ctx, pid)
    facts_until(ctx, &told?(&1, "gone"))
    assert length(tries(ctx)) == 1
  end

  test "a read that failed is a used try that signals nothing, and left says so", ctx do
    %{pid: pid} = row(ctx)
    lost_end(ctx, 2)
    start_ends(ctx, programs: with_program(ctx, :ps, "exit 3"), tries: 2)
    facts = facts_until(ctx, &told?(&1, "left"))
    assert %{"tries" => 2, "reason" => "read_failed"} = List.last(facts).body

    assert for(t <- tries(ctx), do: {t.reason, t.acted_at}) == [
             {"read_failed", nil},
             {"read_failed", nil}
           ]

    assert alive?(pid)
  end

  test "an orphan that names no process is told left at once", ctx do
    %{id: id} = row(ctx)
    Table.update(ctx.table, id, status: "orphan", pid: nil, proc_start: nil)
    start_ends(ctx)
    facts = facts_until(ctx, &told?(&1, "left"))
    assert %{"tries" => 0, "reason" => "no_pid", "pid" => nil} = List.last(facts).body
    assert tries(ctx) == []
  end

  test "the tries are apart, and a write that was refused is made again", ctx do
    me = self()
    lost_end(ctx, 2)
    {programs, _gate} = gated_kill(ctx)

    refused = fn _fun ->
      send(me, :refused)
      {:refused, {:sqlite, :busy}}
    end

    opts = [programs: programs, every: 60_000]
    ends = start_ends(ctx, opts ++ [write: refused, again_after: 60_000])
    settled(ends)
    assert [_] = tries(ctx)

    for n <- 2..3 do
      Agent.update(ctx.ahead, &(&1 + 60_000))
      settled(ends)
      assert length(tries(ctx)) == n
    end

    assert_received :refused
    refute told?(facts(ctx), "left")
    stop_supervised!(Ends)
    start_ends(ctx, opts)
    facts_until(ctx, &told?(&1, "left"))
  end

  defp row(ctx), do: Table.get(ctx.table, "test", "d1")

  defp start_node(ctx) do
    opts = [
      db: ctx.path,
      host: "test",
      store: ctx.store,
      commit: "c1",
      boot: "b1",
      orders: fn -> Link.Node.orders(ctx.link, 0) end,
      behind: &Link.Node.behind/2,
      write: write(ctx),
      sessions: self(),
      stream: ctx.stream,
      press: ctx.press,
      launch: fn _ -> {:refused, :none} end,
      tree: fn _agent, _start -> {:refused, :none} end,
      mcp: fn _agent, _start -> {:ok, "/none/mcp.json"} end,
      left: fn _groups -> {:ok, []} end,
      head: fn _agent, _run -> {:unknown, :no_checkout} end,
      setup: nil
    ]

    Process.put(:node, start_supervised!({Sessions.Node, opts}))
  end

  defp start_ends(ctx, more \\ []) do
    opts = [
      db: ctx.path,
      host: "test",
      holder: ctx.holder,
      programs: programs(),
      acts: ctx.acts,
      sessions: ctx.sessions,
      write: write(ctx),
      clock: ctx.ends_clock,
      every: 20,
      grace: 1_000
    ]

    ends =
      start_supervised!(
        Supervisor.child_spec({Ends, Keyword.merge(opts, more)}, restart: :temporary)
      )

    Process.put(:ends, ends)
    ends
  end

  defp write(ctx) do
    me = self()

    fn fun ->
      answer = Link.Node.write(ctx.link, fun)
      send(me, :wrote)
      answer
    end
  end

  # An end that `Sessions` answers nothing for, and the outcome told of it.
  defp lost_end(ctx, n) do
    order(ctx, n, "end", %{"how" => "now"})

    receive do
      {:"$gen_call", from, _stop} -> GenServer.reply(from, {:unknown, :timeout})
    after
      scaled(10_000) ->
        flunk(
          "no stop was asked for end #{n}: #{inspect(stuck(ctx), pretty: true, limit: :infinity)}"
        )
    end

    facts_until(ctx, &Enum.any?(&1, fn f -> f.about == n and f.kind == "unknown" end))
  end

  # What says why the node made no call: its own state, or that it is another process by now.
  defp stuck(ctx) do
    node = Process.get(:node)
    held = for {Sessions.Node, pid, _, _} <- Supervisor.which_children(supervisor()), do: pid

    state =
      try do
        node |> state_of() |> Map.take([:jobs, :answers, :timer, :due, :ran, :heads])
      catch
        :exit, why -> {:exit, why}
      end

    %{
      node: {node, Process.alive?(node), Process.info(node, [:current_stacktrace, :messages])},
      supervisor_holds: held,
      state: state,
      orders: Link.Node.orders(ctx.link, 0),
      acts: Store.query(ctx.db, "SELECT n, state, boot, deadline FROM node_acts ORDER BY n", []),
      told: Store.query(ctx.db, "SELECT agent, body FROM agents_told", []),
      facts: facts(ctx),
      row: row(ctx),
      mailbox: Process.info(self(), :messages)
    }
  end

  defp supervisor do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    supervisor
  end

  defp order(ctx, n, kind, body) do
    row = [n: n, agent: "d1", kind: kind, fence: 1, body: JSON.encode!(body), at: 0]
    Store.insert(ctx.db, "node_orders", row)
    Sessions.Node.look(Process.get(:node))
  end

  # Ends the process as if by itself, and waits until its socket is gone too.
  defp gone(ctx, pid) do
    {:ok, %{status: 0}} = kill(pid, "-KILL")

    {:ok, _} =
      await(
        fn ->
          over? = CodingAgentFramework.Holder.state(ctx.holder, row(ctx).socket) != {:ok, :live}
          if over? and not alive?(pid), do: {:ok, :gone}
        end,
        scaled(10_000)
      )
  end

  # A `kill` that fails until the gate's file is there.
  defp gated_kill(ctx) do
    gate = Path.join(ctx.dir, "may-kill")

    {with_program(ctx, :kill, ~s([ -e "#{gate}" ] && exec "#{program!(:kill)}" "$@"\nexit 1)),
     gate}
  end

  defp with_program(ctx, name, script) do
    path = Path.join(ctx.dir, "own-#{name}")
    File.write!(path, "#!#{program!(:sh)}\n#{script}\n")
    File.chmod!(path, 0o755)
    programs = programs()
    %{programs | paths: Map.put(programs.paths, name, path)}
  end

  defp tries(ctx) do
    {:ok, rows} = Acts.rows(ctx.acts, actor: "ends:test")
    rows
  end

  defp facts(ctx) do
    columns = [:n, :agent, :kind, :fence, :about, :body]

    for f <- Store.select(ctx.db, "node_facts", columns, "1 ORDER BY n", []),
        do: %{f | body: JSON.decode!(f.body)}
  end

  defp told?(facts, kind), do: Enum.any?(facts, &(&1.kind == kind))

  defp facts_until(ctx, ok?, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + scaled(20_000)

    if ok?.(facts(ctx)) do
      facts(ctx)
    else
      receive do
        {:cue, cue} -> handed(cue)
        :wrote -> if ends = Process.get(:ends), do: Ends.look(ends)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          flunk("no cue made it so: #{inspect({facts(ctx), tries(ctx), row(ctx)})}")
      end

      facts_until(ctx, ok?, deadline)
    end
  end

  # `Stream`'s cues are not handed to `Sessions`, so only `Ends` makes it settle the row.
  defp handed(cue) do
    Sessions.Node.cue(Process.get(:node), cue)
    ends = Process.get(:ends)
    if ends && match?("sessions:" <> _, cue.topic), do: Ends.look(ends)
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  # It read once more with nothing left to do.
  defp settled(ends) do
    Ends.look(ends)
    for _ <- 1..2, do: :sys.get_state(ends, scaled(20_000))
  end
end
