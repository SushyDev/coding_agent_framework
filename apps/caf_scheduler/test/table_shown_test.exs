defmodule CodingAgentFramework.Scheduler.TableShownTest do
  @moduledoc """
  The `Tracker`'s whole read of the leases (F-917b): every unreleased lease, whatever its age,
  and the 200 newest others, released or refused.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Reader, Store}
  alias CodingAgentFramework.Scheduler.Table

  test "an unreleased lease older than 200 newer ended ones is in the read" do
    {:ok, db} = Table.open(Path.join(test_dir(), "leases.db"))

    held = lease(db, "old", "granted", nil)
    gone = lease(db, "gone", "granted", 2)

    ended =
      for i <- 1..250 do
        if rem(i, 5) == 0,
          do: lease(db, "r#{i}", "refused", nil),
          else: lease(db, "e#{i}", "granted", 3)
      end

    newest = lease(db, "new", "granted", nil)

    assert {:ok, %{rows: rows}} = Reader.source_read(Table.meta(), db, [host: "h"], :all)
    assert Enum.map(rows, & &1.id) == [held | Enum.drop(ended, 50)] ++ [newest]
    refute gone in Enum.map(rows, & &1.id)
    assert Table.meta().bounded

    # A read by id answers any lease.
    assert {:ok, %{rows: [%{id: ^gone}]}} = Reader.source_read(Table.meta(), db, [], [gone])
  end

  defp lease(db, request, outcome, released_at) do
    fields = [request_id: request, outcome: outcome, class: "c", module: "m", units: "{}"]
    times = [asked_at: 1, decided_at: 1, released_at: released_at]
    Store.insert(db, "leases", fields ++ times)
    [[id]] = Store.query(db, "SELECT last_insert_rowid()", [])
    id
  end
end
