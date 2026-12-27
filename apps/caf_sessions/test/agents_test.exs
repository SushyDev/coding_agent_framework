defmodule CodingAgentFramework.AgentsTest do
  @moduledoc """
  The agent row: an earlier build's `held_sessions` taken on open, a declared main session, a
  delegate's end, the migration's hand-over from `Delegates`, and the tree `Sessions.Agents`
  reads, over a real `Sessions` (`SessionsSetup`).
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.SessionsSetup

  alias CodingAgentFramework.{Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.Sessions.{Agents, Table}

  doctest Agents
  doctest Table

  setup {SessionsSetup, :sessions}

  test "a move's phase that a later build wrote reads unknown, by its text" do
    row = %{move: "f982 packing", move_from: "a", move_to: "b", move_act: 3, move_deadline: 9}
    assert %{phase: {:unknown, "f982 packing"}, from: "a", to: "b"} = Agents.move(row)
  end

  test "an earlier build's held_sessions is taken into agents once, ids and kinds kept" do
    path = Path.join(CodingAgentFramework.TestHost.test_dir(), "old.db")

    {:ok, db} =
      Store.open(path, """
      CREATE TABLE held_sessions (id INTEGER PRIMARY KEY, host TEXT NOT NULL, name TEXT NOT NULL,
        socket TEXT NOT NULL, account TEXT NOT NULL, role TEXT NOT NULL, cwd TEXT NOT NULL,
        resume TEXT, status TEXT NOT NULL, reason TEXT, viewer TEXT, pid INTEGER,
        session_id TEXT, proc_start TEXT, started_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, UNIQUE (host, name));
      """)

    for {id, name, role} <- [{4, "app-main", "parent"}, {9, "app-fix", "delegate"}] do
      Store.insert(db, "held_sessions",
        id: id,
        host: "h",
        name: name,
        socket: name,
        account: "work",
        role: role,
        cwd: "/w",
        status: "running",
        started_at: 1,
        updated_at: 1
      )
    end

    {:ok, agents} = Agents.open(path, "h")
    assert Agents.rows(agents) == []

    {:ok, db} = Table.open(path)
    assert %{id: 4, kind: "main", parent: nil, role: "parent"} = Table.get(db, "h", "app-main")

    assert %{id: 9, kind: "delegate", parent: nil, status: "running"} =
             Table.get(db, "h", "app-fix")

    assert Store.query(db, "SELECT 1 FROM sqlite_master WHERE name = 'held_sessions'", []) == []

    # A delegate with no parent yet is no agent of the tree: Delegates hands its parent over.
    assert [%{name: "app-main"}] = Agents.read_tree(agents)
    {:ok, _} = Table.open(path)
    assert length(Agents.rows(agents)) == 2
  end

  # F-900: `Grants` reads three columns of the tree `read_tree/1` answers, by the same rule.
  test "the edges are the tree's agents: one that ended, and none with no parent or kind" do
    path = Path.join(CodingAgentFramework.TestHost.test_dir(), "edges.db")
    {:ok, db} = Table.open(path)
    {:ok, agents} = Agents.open(path, "h")

    for {name, host, kind, parent, project, status} <- [
          {"app-main", "h", "main", nil, "app", "declared"},
          {"no-project", "h", "main", nil, nil, "ended"},
          {"app-fix", "h", "delegate", "app-main", "app", "running"},
          {"app-old", "h", "delegate", "app-main", "app", "ended"},
          {"app-lost", "h", "delegate", nil, "app", "running"},
          {"app-empty", "h", "delegate", "", "app", "running"},
          {"app-odd", "h", "other", "app-main", "app", "running"},
          {"far-main", "other", "main", nil, "app", "running"}
        ] do
      Store.insert(db, "agents",
        name: name,
        host: host,
        kind: kind,
        parent: parent,
        project: project,
        status: status,
        socket: name,
        started_at: 1,
        updated_at: 1
      )
    end

    edges = Enum.sort_by(Agents.read_edges(agents), & &1.name)
    tree = Enum.map(Agents.read_tree(agents), &Map.take(&1, [:name, :project, :parent]))
    assert edges == Enum.sort_by(tree, & &1.name)
    assert Enum.map(edges, & &1.name) == ~w(app-empty app-fix app-main app-old no-project)
  end

  test "a declared main session is a row of the tree; a delegate names its parent", ctx do
    sessions = start_supervised!(Supervisor.child_spec({Sessions, ctx.opts}, id: :declared))
    {:ok, agents} = Agents.open(ctx.opts[:db], "test")
    assert {:ok, %{status: "declared"}} = Sessions.declare(sessions, "main", "app")

    assert [%{name: "main", kind: "main", project: "app", status: "declared"}] =
             Agents.read_tree(agents)

    assert Agents.declared?(Agents.get(agents, "main"))

    # A name that cannot be a session's is never declared.
    assert {:refused, {:bad, :name}} = Sessions.declare(sessions, "../x", "app")

    assert {:refused, {:missing, :parent}} =
             Sessions.start(
               sessions,
               "lone",
               ctx.account,
               Keyword.delete(headless(ctx, :on_message), :parent)
             )

    assert {:refused, {:bad, :parent}} =
             Sessions.start(
               sessions,
               "two",
               ctx.account,
               launch(ctx, :at_start) ++ [parent: "main"]
             )

    # The declared main starts on its own row, which keeps its project.
    {:ok, _} = Sessions.start(sessions, "main", ctx.account, launch(ctx, :at_start))
    assert %{kind: "main", project: "app", status: "running"} = Agents.get(agents, "main")
    assert {:refused, :main} = Sessions.ended(sessions, "main")
  end

  test "a delegate ends only once no process of it may live, and frees its parent's cap", ctx do
    {:ok, agents} = Agents.open(ctx.opts[:db], "test")
    launch = headless(ctx, :on_message)
    {:ok, %{session_id: id}} = Sessions.start(ctx.sessions, "app-fix", ctx.account, launch)
    assert Agents.children(agents, "main") == 1
    assert {:refused, {:not_free, "running"}} = Sessions.ended(ctx.sessions, "app-fix")

    # Its first line opens a turn, and a stop refuses a running turn: it waits for Stream's cue.
    turn_ended(ctx, id)
    {:ok, :stopped} = Sessions.stop(ctx.sessions, "app-fix", press: @press)
    assert Agents.holds?(Agents.get(agents, "app-fix"))
    assert {:ok, :ended} = Sessions.ended(ctx.sessions, "app-fix")
    assert {:ok, :ended} = Sessions.ended(ctx.sessions, "app-fix")

    row = Agents.get(agents, "app-fix")
    assert Agents.ended?(row) and Agents.free?(row)
    assert Agents.children(agents, "main") == 0
    assert Agents.ended_names(agents, [row.id]) == ["app-fix"]
    assert {:refused, :no_session} = Sessions.ended(ctx.sessions, "nobody")
  end

  # F-768: what a pane read needs, from the row alone. The rows are on a host the test's
  # `Sessions` does not settle, as below.
  test "pane gives a running row's release and session, and refuses the others", ctx do
    {:ok, agents} = Agents.open(ctx.opts[:db], "other")
    row = %{host: "other", kind: "main", account: "w", role: "parent", cwd: ctx.dir}

    for {name, fields} <- [
          {"app-main", [status: "running", release: "2.1.322", session_id: "s-1"]},
          {"app-new", [status: "running"]},
          {"app-done", [status: "ended", release: "2.1.322"]}
        ] do
      id = Table.starting(ctx.table, Map.merge(row, %{name: name, socket: name}))
      Table.update(ctx.table, id, fields)
    end

    assert Agents.pane(agents, "app-main") ==
             {:ok, %{release: "2.1.322", session: "s-1", account: "w", cwd: ctx.dir}}

    assert Agents.pane(agents, "app-new") == {:refused, :no_release}
    assert Agents.pane(agents, "app-done") == {:refused, {:not_running, "ended"}}
    assert Agents.pane(agents, "nobody") == {:refused, :unknown_agent}
  end

  # F-165: the end's own time, which a later write keeps and a new start clears. The rows go
  # under a host the test's `Sessions` does not own: it settles only its own host's rows, and
  # its adopt (`handle_continue`) may still run when the test starts, so a `starting` row with
  # no deadline on its host would be settled `interrupted` under it.
  test "a row's end time is its first done status's, kept by later writes", ctx do
    host = "other"
    row = %{host: host, name: "app-done", kind: "delegate", socket: "app-done", account: "w"}
    id = Table.starting(ctx.table, Map.merge(row, %{role: "delegate", cwd: ctx.dir}))
    Table.update(ctx.table, id, status: "stopped")
    assert %{ended_at: nil} = Table.get(ctx.table, host, "app-done")

    Table.update(ctx.table, id, status: "refused", reason: "x")
    assert %{ended_at: at} = Table.get(ctx.table, host, "app-done")
    assert is_integer(at)

    # Done again, or written with no status: the end stays the first one.
    Store.update(ctx.table, "agents", id, ended_at: at - 5)
    Table.update(ctx.table, id, status: "ended")
    Table.update(ctx.table, id, parent: "main")
    assert %{status: "ended", ended_at: end_at} = Table.get(ctx.table, host, "app-done")
    assert end_at == at - 5

    # A done row an earlier file kept with no end time takes its last write's on open.
    Store.update(ctx.table, "agents", id, ended_at: nil, updated_at: 7)
    {:ok, _} = Table.open(ctx.opts[:db])
    assert %{ended_at: 7} = Table.get(ctx.table, host, "app-done")

    # A new start of the name has no end, nor a status written after it.
    Table.starting(ctx.table, Map.merge(row, %{role: "delegate", cwd: ctx.dir}))
    assert %{status: "starting", ended_at: nil} = Table.get(ctx.table, host, "app-done")
    Table.update(ctx.table, id, status: "ended")
    Table.update(ctx.table, id, status: "stopped")
    assert %{ended_at: nil} = Table.get(ctx.table, host, "app-done")
  end

  # F-556: a new start reuses the name's one row; the run it writes over keeps its end in
  # `agent_ends`. A row not done (stopped, a resume's) is the same run, and keeps none.
  test "a start over a done row keeps the old run's end", ctx do
    host = "other"
    row = %{host: host, name: "app-again", kind: "delegate", socket: "app-again", account: "w"}
    row = Map.merge(row, %{role: "delegate", cwd: ctx.dir, parent: "main", branch: "f-1"})
    id = Table.starting(ctx.table, Map.put(row, :session_id, "s-1"))
    Table.update(ctx.table, id, status: "stopped", reason: "ended")
    Table.starting(ctx.table, Map.put(row, :session_id, "s-1"))
    assert Agents.ends(%Agents{db: ctx.table, host: host}, "app-again") == []

    Table.update(ctx.table, id, status: "ended", reason: "quiet")
    %{started_at: started, ended_at: ended} = Table.get(ctx.table, host, "app-again")
    ^id = Table.starting(ctx.table, Map.put(row, :session_id, "s-2"))

    assert %{status: "starting", reason: nil, ended_at: nil} =
             Table.get(ctx.table, host, "app-again")

    assert [
             %{
               name: "app-again",
               kind: "delegate",
               parent: "main",
               branch: "f-1",
               session_id: "s-1",
               status: "ended",
               reason: "quiet",
               started_at: ^started,
               ended_at: ^ended,
               replaced_at: replaced
             }
           ] = Agents.ends(%Agents{db: ctx.table, host: host}, "app-again")

    assert replaced >= ended
  end

  test "the migration's hand-over gives a delegate with no parent its parent and its end", ctx do
    row = %{host: "test", name: "app-old", kind: "delegate", socket: "app-old", account: "work"}
    row = Map.put(row, :deadline, System.os_time(:millisecond) + 600_000)
    id = Table.starting(ctx.table, Map.merge(row, %{role: "delegate", cwd: ctx.dir}))
    Table.update(ctx.table, id, status: "stopped")
    {:ok, agents} = Agents.open(ctx.opts[:db], "test")
    refute Agents.holds?(Agents.get(agents, "app-old"))

    entries = [
      %{name: "app-old", parent: "main", project: "app", ended: true},
      %{name: "nobody", parent: "main", project: "app", ended: false}
    ]

    assert {:ok, 1} = Sessions.adopt_tree(ctx.sessions, entries)
    assert %{parent: "main", project: "app", status: "ended"} = Agents.get(agents, "app-old")
    # Taken once: a row with a parent takes nothing more.
    assert {:ok, 0} = Sessions.adopt_tree(ctx.sessions, entries)
  end
end
