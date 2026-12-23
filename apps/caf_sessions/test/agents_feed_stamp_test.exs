defmodule CodingAgentFramework.AgentsFeedStampTest do
  @moduledoc """
  Each write of an agent row stamps it with the store's feed clock (F-755), and a file an
  earlier build made gains the version column with a defined version.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Sessions.Table
  alias CodingAgentFramework.Store.Clock

  defp path, do: Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")

  defp version(db, name),
    do: Store.query(db, "SELECT version FROM agents WHERE name = ?1", [name]) |> hd() |> hd()

  test "an agents file an earlier build made opens with version 0 on its rows" do
    path = path()

    # The table as the first builds made it, before every column `@added` names.
    {:ok, old} =
      Store.open(path, """
      CREATE TABLE agents (
        id INTEGER PRIMARY KEY, host TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
        parent TEXT, project TEXT, socket TEXT NOT NULL, account TEXT, role TEXT, cwd TEXT,
        resume TEXT, status TEXT NOT NULL, reason TEXT, viewer TEXT, pid INTEGER,
        session_id TEXT, proc_start TEXT, started_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, deadline INTEGER, repo TEXT, branch TEXT, worktree TEXT,
        options TEXT, UNIQUE (host, name));
      """)

    Store.insert(old, "agents",
      host: "h",
      name: "alpha",
      kind: "main",
      socket: "alpha",
      status: "running",
      started_at: 1,
      updated_at: 1
    )

    Exqlite.Sqlite3.close(old)

    {:ok, db} = Table.open(path)
    assert version(db, "alpha") == 0
    assert Clock.clock(db).version == 0

    :ok = Table.update(db, Table.get(db, "h", "alpha").id, status: "stopped")
    assert version(db, "alpha") == 1
  end

  test "each write of an agent row stamps it, and one that changes no fed column stamps nothing" do
    {:ok, db} = Table.open(path())

    id = Table.starting(db, %{host: "h", name: "alpha", socket: "alpha", project: "app"})
    assert version(db, "alpha") == 1

    :ok = Table.update(db, id, status: "running")
    assert version(db, "alpha") == 2

    # Only `updated_at` moves: no feed sends that, so the clock stays.
    :ok = Table.update(db, id, status: "running")
    assert Clock.clock(db).version == 2

    Table.declare(db, "h", "beta", "app")
    assert version(db, "beta") == 3

    # A declared row that has its project keeps it: nothing changed.
    Table.declare(db, "h", "beta", "other")
    assert Clock.clock(db).version == 3

    Table.imported(db, "h", "beta", %{project: "app", session_id: "s-1"})
    assert version(db, "beta") == 4
    assert version(db, "alpha") == 2
  end
end
