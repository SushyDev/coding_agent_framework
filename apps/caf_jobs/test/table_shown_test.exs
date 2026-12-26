defmodule CodingAgentFramework.Jobs.TableShownTest do
  @moduledoc """
  The `Tracker`'s whole read of the jobs (F-917b): every live job, every ended job of a run
  that has a live job, every job whose end is owed, and the 200 newest other ended jobs.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Reader, Store}
  alias CodingAgentFramework.Jobs.Table

  test "an old ended job of a run with a live job, and an owed one, are in the read" do
    {:ok, db} = Table.open(Path.join(test_dir(), "jobs.db"))

    # A run's first job, ended long ago; its second is live. A run is named by its first job.
    first = job(db, "run-1", "exited", run: nil)
    alone = job(db, "alone", "exited")
    owed = job(db, "owed", "lost", late: "owed")
    ended = for i <- 1..250, do: job(db, "e#{i}", Enum.at(~w(exited lost canceled), rem(i, 3)))
    second = job(db, "run-1b", "running", run: "run-1")
    asked = job(db, "asked", "asked")

    assert {:ok, %{rows: rows}} = Reader.source_read(Table.meta(), db, [host: "h"], :all)
    ids = MapSet.new(rows, & &1.id)
    kept = [first, owed, second, asked | Enum.drop(ended, 50)]
    assert ids == MapSet.new(kept)
    refute alone in ids
    assert Table.meta().bounded

    # A read by id answers any job.
    assert {:ok, %{rows: [%{id: "alone"}]}} = Reader.source_read(Table.meta(), db, [], [alone])
  end

  defp job(db, id, state, more \\ []) do
    fields = [id: id, host: "h", project: "p", name: "w", argv: "[]", state: state]
    Store.insert(db, "jobs", fields ++ more)
    id
  end
end
