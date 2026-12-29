defmodule CodingAgentFramework.SessionsEffortTest do
  @moduledoc """
  F-346: the agent row keeps the `--effort` its start launched, a main session's and a
  delegate's alike; a resume that names none launches at it again, one that names another
  writes that one; a row an earlier build wrote reads none.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{
    Acts,
    ClaudeStandIn,
    HeadlessStandIn,
    Holder,
    Sessions,
    SessionsSetup,
    Store
  }

  alias CodingAgentFramework.Sessions.{Agents, Table}

  setup {SessionsSetup, :sessions}

  test "a main session's effort is on its row, none is nil, and a resume keeps it", ctx do
    {_dir, high} = own_dir(ctx, "m-high", :at_start)

    assert {:ok, _} =
             Sessions.start(ctx.sessions, "m-high", ctx.account, high ++ [effort: "high"])

    assert %{kind: "main", effort: "high", model: "opus"} = Table.get(ctx.table, "test", "m-high")

    {_dir, none} = own_dir(ctx, "m-none", :at_start)
    assert {:ok, _} = Sessions.start(ctx.sessions, "m-none", ctx.account, none)
    assert %{kind: "main", effort: nil} = Table.get(ctx.table, "test", "m-none")

    # Every reader of the row reads it: `Sessions.Agents`, which the Tracker's view shares.
    {:ok, agents} = Agents.open(ctx.opts[:db], "test")
    assert %{effort: "high"} = Agents.get(agents, "m-high")
    assert :effort in Table.meta().columns

    # A resume that names none, as `Mains`' and a move's do, runs at the start's effort.
    %{session_id: sid} = Table.get(ctx.table, "test", "m-high")
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "m-high", press: @press)
    assert {:ok, _} = Sessions.resume(ctx.sessions, "m-high", ctx.account, sid, high)
    assert %{status: "running", effort: "high"} = Table.get(ctx.table, "test", "m-high")
  end

  # F-915: the one place each start and resume passes, whoever makes it, so a resume that names no
  # model is judged by its row's.
  test "a refused model starts nothing, and a stored one refuses the resume, its row kept", ctx do
    {_dir, launch} = own_dir(ctx, "m-kept", :at_start)
    assert {:ok, %{session_id: sid}} = Sessions.start(ctx.sessions, "m-kept", ctx.account, launch)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "m-kept", press: @press)
    GenServer.stop(ctx.sessions)

    opts = Keyword.put(ctx.opts, :refused_models, ["opus"])
    sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :refusing))
    kept = Table.get(ctx.table, "test", "m-kept")
    refused = {:refused, {:model_refused, "opus"}}

    assert Sessions.start(sessions, "m-new", ctx.account, launch) == refused
    assert Table.get(ctx.table, "test", "m-new") == nil
    assert Holder.state(ctx.holder, "m-new") == {:ok, :absent}

    unnamed = Keyword.delete(launch, :model)
    assert Sessions.resume(sessions, "m-kept", ctx.account, sid, unnamed) == refused
    assert Table.get(ctx.table, "test", "m-kept") == kept
    assert %{status: "stopped", model: "opus", session_id: ^sid} = kept

    other = Keyword.put(launch, :model, "sonnet")
    assert {:ok, _} = Sessions.resume(sessions, "m-kept", ctx.account, sid, other)
    assert %{status: "running", model: "sonnet"} = Table.get(ctx.table, "test", "m-kept")
    assert {:ok, :stopped} = Sessions.stop(sessions, "m-kept", press: @press)
  end

  # F-1054: a stored name launches as the id that replaces it. The row keeps the new one, and the
  # resume's act names both, once.
  test "a stored model that is replaced resumes on the new one, on its row and its act", ctx do
    {_dir, launch} = own_dir(ctx, "m-old", :at_start)
    launch = Keyword.put(launch, :model, "claude-opus-5-5[1m]")
    assert {:ok, %{session_id: sid}} = Sessions.start(ctx.sessions, "m-old", ctx.account, launch)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "m-old", press: @press)
    GenServer.stop(ctx.sessions)

    db = Path.join(ctx.dir, "acts.db")
    acts = start_supervised!({Acts, db: db, start_id: "t", host: "test", instance: "a"})
    replaced = %{"claude-opus-5-5" => "claude-opus-5-6"}
    opts = Keyword.merge(ctx.opts, replaced_models: replaced, acts: acts)
    sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :replacing))

    # The second caller names the old id still, as a delegate's kept row does.
    for launch <- [Keyword.delete(launch, :model), launch] do
      assert {:ok, _} = Sessions.resume(sessions, "m-old", ctx.account, sid, launch)

      assert %{status: "running", model: "claude-opus-5-6[1m]"} =
               Table.get(ctx.table, "test", "m-old")

      assert {:ok, :stopped} = Sessions.stop(sessions, "m-old", press: @press)
    end

    assert {:ok, rows} = Acts.rows(acts, target: "m-old", act: "resume")
    both = %{"from" => "claude-opus-5-5[1m]", "to" => "claude-opus-5-6[1m]"}
    assert [%{detail: detail}, %{detail: nil}] = Enum.sort_by(rows, & &1.id)
    assert JSON.decode!(detail) == %{"model" => both}
  end

  test "a delegate's effort is on its row; a resume keeps it or writes the one it names", ctx do
    launch = headless(ctx, :on_message)
    assert {:ok, %{session_id: id}} = start(ctx, launch ++ [effort: "high"])

    assert %{kind: "delegate", effort: "high", effort_source: "launch"} =
             Table.get(ctx.table, "test", "e1")

    assert Enum.chunk_every(HeadlessStandIn.argv(ctx.dir, id), 2, 1)
           |> Enum.member?(effort("high"))

    # A resume that names none launches `--effort high` again and keeps it on the row.
    stop(ctx, id)
    assert {:ok, _} = Sessions.resume(ctx.sessions, "e1", ctx.account, id, again(ctx))
    {:ok, argv} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, id), do: {:ok, a} end)
    assert Enum.chunk_every(argv, 2, 1) |> Enum.member?(effort("high"))
    assert %{effort: "high"} = Table.get(ctx.table, "test", "e1")

    # A resume that names another launches at it, and the row says so.
    stop(ctx, id)
    resume = again(ctx) ++ [effort: "low"]
    assert {:ok, _} = Sessions.resume(ctx.sessions, "e1", ctx.account, id, resume)
    {:ok, argv} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, id), do: {:ok, a} end)
    assert Enum.chunk_every(argv, 2, 1) |> Enum.member?(effort("low"))
    refute effort("high") in Enum.chunk_every(argv, 2, 1)
    assert %{effort: "low"} = Table.get(ctx.table, "test", "e1")
  end

  test "a delegate started with no effort reads nil and launches with no flag", ctx do
    assert {:ok, %{session_id: id}} = start(ctx, headless(ctx, :on_message))
    assert %{effort: nil} = Table.get(ctx.table, "test", "e1")
    refute "--effort" in HeadlessStandIn.argv(ctx.dir, id)
  end

  # The agents table as F-286 left it, with no effort: the open adds the column, and the row
  # an earlier build wrote reads none.
  test "a row an earlier build wrote reads effort nil with no error" do
    path = Path.join(test_dir(), "before-effort.db")

    {:ok, db} =
      Store.open(path, """
      CREATE TABLE agents (
        id INTEGER PRIMARY KEY, host TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
        parent TEXT, project TEXT, socket TEXT NOT NULL, account TEXT, role TEXT, cwd TEXT,
        resume TEXT, status TEXT NOT NULL, reason TEXT, viewer TEXT, pid INTEGER,
        session_id TEXT, proc_start TEXT, started_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, deadline INTEGER, repo TEXT, branch TEXT, worktree TEXT,
        options TEXT, model TEXT, release TEXT, move TEXT, move_from TEXT, move_to TEXT,
        move_act INTEGER, move_deadline INTEGER, dialog TEXT, answers TEXT, end_asked INTEGER,
        ended_at INTEGER, meta TEXT, usage_limit TEXT, menu TEXT, title TEXT, trust TEXT,
        UNIQUE (host, name));
      """)

    Store.insert(db, "agents",
      host: "h",
      name: "old-main",
      kind: "main",
      socket: "old-main",
      status: "stopped",
      model: "opus",
      started_at: 1,
      updated_at: 1
    )

    {:ok, db} = Table.open(path)
    assert %{name: "old-main", effort: nil, effort_source: nil} = Table.get(db, "h", "old-main")
    {:ok, agents} = Agents.open(path, "h")
    assert [%{effort: nil}] = Agents.rows(agents)
  end

  defp start(ctx, launch), do: Sessions.start(ctx.sessions, "e1", ctx.account, launch)

  # A main session's stand-in in a folder of its own, its cwd, so two run side by side.
  defp own_dir(ctx, name, mode) do
    dir = Path.join(ctx.dir, name)
    File.mkdir_p!(dir)
    launch = Keyword.merge(launch(ctx, mode), claude: ClaudeStandIn.write!(dir, mode), cwd: dir)
    {dir, launch}
  end

  defp effort(level), do: ["--effort", level]

  # A resume's launch, naming no effort and no model, with a first line of its own.
  defp again(ctx), do: Keyword.delete(headless(ctx, :on_message), :model)

  # The turn the start or resume opened ends, the session stops, and its argv is cleared, so the
  # next launch's is read alone.
  defp stop(ctx, id) do
    turn_ended(ctx, id)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "e1", press: @press)
    {:ok, _} = await(fn -> if Holder.state(ctx.holder, "e1") == {:ok, :absent}, do: {:ok, 1} end)
    File.rm!(Path.join([ctx.dir, "argv", id]))
  end
end
