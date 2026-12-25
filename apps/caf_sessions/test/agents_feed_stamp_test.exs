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

    # The file as the build before the feed made it: today's table without `version` or its index,
    # and no feed tables. An older shape cannot open: `agents_move` is in the schema (F-755d's new-4).
    {:ok, old} = Table.open(path)

    :ok =
      Exqlite.Sqlite3.execute(old, """
      DROP INDEX agents_version;
      ALTER TABLE agents DROP COLUMN version;
      DROP TABLE feed_clock; DROP TABLE feed_gone; DROP TABLE feed_floor;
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
