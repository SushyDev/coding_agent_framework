defmodule CodingAgentFramework.JobsWorkTest do
  @moduledoc "What `Jobs.Work` answers for many leases at once, in one statement (F-944)."
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Jobs.{Table, Work}
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Places
  alias Exqlite.Sqlite3

  setup do
    dir = test_dir()
    path = Path.join(dir, Places.file(:jobs))
    {:ok, db} = Table.open(path)
    {:ok, work} = Work.open(dir)

    for {id, state} <- [{"j1", "asked"}, {"j2", "running"}, {"j3", "exited"}, {"j4", "refused"}],
        do: Store.insert(db, "jobs", id: id, host: "h", project: "p", name: "n", state: state)

    %{db: db, path: path, work: work}
  end

  test "each id is answered by its row, all in one statement", ctx do
    ids = ["j1", "j2", "j3", "j4", "none"]
    {all, calls} = calls_of({Store, :query, 4}, fn -> Work.states(ctx.work, ids) end)

    assert all == %{
             "j1" => :live,
             "j2" => :live,
             "j3" => :ended,
             "j4" => :ended,
             "none" => :ended
           }

    assert length(calls) == 1
  end

  # F-957: a busy file says nothing of the work, so it is no failed read that counts.
  test "a busy store raises, as every owner's does", ctx do
    # Out of WAL mode, which only a file's sole connection can leave, an exclusive lock refuses
    # readers.
    :ok = Sqlite3.close(ctx.db)
    :ok = Sqlite3.execute(ctx.work.db, "PRAGMA journal_mode = DELETE")
    {:ok, lock} = Sqlite3.open(ctx.path)
    on_exit(fn -> Sqlite3.close(lock) end)
    :ok = Sqlite3.execute(lock, "BEGIN EXCLUSIVE")

    assert_raise Store.Busy, fn -> Work.states(ctx.work, ["j1", "j3"]) end

    :ok = Sqlite3.execute(lock, "COMMIT")
    assert Work.states(ctx.work, ["j1", "j3"]) == %{"j1" => :live, "j3" => :ended}
  end

  test "a read that failed is one unknown answer for all, never an end", ctx do
    Store.query(ctx.db, "ALTER TABLE jobs RENAME TO away", [])
    assert {:unknown, {:read, _}} = Work.states(ctx.work, ["j1", "j3"])
  end
end
