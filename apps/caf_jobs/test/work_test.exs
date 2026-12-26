defmodule CodingAgentFramework.JobsWorkTest do
  @moduledoc "What `Jobs.Work` answers for many leases at once, in one statement (F-944)."
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Jobs.{Table, Work}
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Places

  setup do
    dir = test_dir()
    {:ok, db} = Table.open(Path.join(dir, Places.file(:jobs)))
    {:ok, work} = Work.open(dir)

    for {id, state} <- [{"j1", "asked"}, {"j2", "running"}, {"j3", "exited"}, {"j4", "refused"}],
        do: Store.insert(db, "jobs", id: id, host: "h", project: "p", name: "n", state: state)

    %{db: db, work: work}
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

  test "a read that failed is one unknown answer for all, never an end", ctx do
    Store.query(ctx.db, "ALTER TABLE jobs RENAME TO away", [])
    assert {:unknown, {:read, _}} = Work.states(ctx.work, ["j1", "j3"])
  end
end
