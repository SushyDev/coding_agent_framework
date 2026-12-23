defmodule CodingAgentFramework.DelegatesFeedStampTest do
  @moduledoc """
  Each write of a delegate row stamps it with the store's feed clock (F-755), and a file an
  earlier build made gains the version column with a defined version.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Store.Clock

  defp path, do: Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")

  defp version(db, id),
    do: Store.query(db, "SELECT version FROM delegates WHERE id = ?1", [id]) |> hd() |> hd()

  @start %{host: "h", branch: "unit/one", model: "opus", brief_uuid: "b-1", deadline: 1}

  test "a delegates file an earlier build made opens with version 0 on its rows" do
    path = path()

    # The table before every column `@added` names, and after F-129's rebuild.
    {:ok, old} =
      Store.open(path, """
      CREATE TABLE delegates (
        id INTEGER PRIMARY KEY, host TEXT NOT NULL, name TEXT NOT NULL, branch TEXT NOT NULL,
        model TEXT NOT NULL, brief_uuid TEXT NOT NULL, resume_uuid TEXT, status TEXT NOT NULL,
        reason TEXT, resumes INTEGER NOT NULL, report TEXT NOT NULL, text TEXT,
        called_at INTEGER NOT NULL, deadline INTEGER NOT NULL, created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL);
      """)

    [[id]] =
      Store.insert(
        old,
        "delegates",
        Map.to_list(@start) ++
          [
            name: "app-unit-one",
            status: "running",
            resumes: 0,
            report: "none",
            called_at: 1,
            created_at: 1,
            updated_at: 1
          ],
        "RETURNING id"
      )

    Exqlite.Sqlite3.close(old)

    {:ok, db} = Table.open(path)
    assert version(db, id) == 0
    assert Clock.clock(db).version == 0

    :ok = Table.update(db, id, status: "finished")
    assert version(db, id) == 1
  end

  test "each write of a delegate row stamps it, and one that changes no fed column stamps nothing" do
    {:ok, db} = Table.open(path())

    id = Table.starting(db, Map.put(@start, :name, "app-unit-one"))
    assert version(db, id) == 1

    waiting = %{until: 5, tell: "app", start: %{brief: "Do it."}, name: "app-unit-two"}
    other = Table.waiting(db, Map.merge(@start, waiting))
    assert version(db, other) == 2

    :ok = Table.update(db, id, status: "running")
    assert version(db, id) == 3

    # Only `updated_at` moves: no feed sends that, so the clock stays.
    :ok = Table.update(db, id, status: "running")
    assert Clock.clock(db).version == 3
    assert version(db, other) == 2
  end
end
