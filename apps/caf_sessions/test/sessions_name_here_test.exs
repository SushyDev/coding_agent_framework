defmodule CodingAgentFramework.SessionsNameHereTest do
  @moduledoc """
  `Sessions` asks `on_hosts:` before it stores a start or a move (F-891). The function marks the name as one of this
  host, or refuses one that an agent on another host has. A refusal leaves no row, and settles the claim.
  What is stored is told, after its commit.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup

  alias CodingAgentFramework.{Acts, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.Table

  @moduletag :capture_log
  @taken {:refused, {:taken, "mac"}}

  setup {SessionsSetup, :sessions}

  setup ctx do
    Process.exit(ctx.sessions, :kill)
    test = self()
    {:ok, says} = Agent.start_link(fn -> @taken end)

    here = fn db, name ->
      send(test, {:here, name, Exqlite.Sqlite3.transaction_status(db)})
      Agent.get(says, & &1)
    end

    acts = [db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"]
    acts = start_supervised!({Acts, acts ++ [clock: fn -> Agent.get(ctx.clock, & &1) end]})

    opts =
      Keyword.merge(ctx.opts, on_hosts: %{here: here, tell: &send(test, {:told, &1})}, acts: acts)

    child = Supervisor.child_spec({Sessions, opts}, id: make_ref(), restart: :temporary)
    {:ok, acts: acts, says: says, sessions: start_supervised!(child)}
  end

  test "a start of a name that another host has writes no row, and goes once it is free", ctx do
    start = fn ->
      Sessions.start(ctx.sessions, "one", ctx.account, headless(ctx, :on_message))
    end

    assert start.() == @taken
    assert_received {:here, "one", {:ok, :transaction}}
    assert Table.get(ctx.table, "test", "one") == nil
    assert_received {:told, :all}
    refute_received {:told, _}
    assert {:ok, [%{status: "settled", reason: why}]} = Acts.rows(ctx.acts, target: "one")
    assert why =~ "taken"

    Agent.update(ctx.says, fn _ -> :ok end)
    assert {:ok, %{name: "one"}} = start.()
    assert_received {:told, "one"}
  end

  test "a move of an ended agent whose name another host has stores nothing", ctx do
    row = %{host: "test", name: "one", role: "delegate", parent: "main", project: "app"}
    row = Map.merge(row, %{account: "work", session_id: "s1", socket: "one"})
    # A look ends a start that is past its deadline, and one with none is.
    deadline = Agent.get(ctx.clock, & &1) + 3_600_000
    row = Map.put(row, :deadline, deadline)
    id = Table.starting(ctx.table, row)
    limit = ~s({"until":4000000000,"step":"look","session":"s1","read_on":"work"})
    Table.update(ctx.table, id, status: "ended", usage_limit: limit)
    before = Table.get(ctx.table, "test", "one")

    move = %{to: "spare", act: 1, deadline: deadline}
    assert Sessions.begin_move(ctx.sessions, "one", move) == @taken
    assert_received {:here, "one", {:ok, :transaction}}
    assert Table.get(ctx.table, "test", "one") == before
    refute_received {:told, "one"}

    Agent.update(ctx.says, fn _ -> :ok end)

    assert {:ok, %{move: "draining", move_to: "spare"}} =
             Sessions.begin_move(ctx.sessions, "one", move)

    assert_received {:told, "one"}
  end
end
