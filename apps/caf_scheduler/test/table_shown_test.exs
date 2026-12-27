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

  # F-981: `holds/2` read the ended leases, then the held ones, so this lease was in neither.
  test "a lease that ends between the two reads of held and released is in the answer once" do
    path = Path.join(test_dir(), "both.db")
    {:ok, db} = Table.open(path)
    ended = lease(db, "ended", "granted", 2)
    ending = lease(db, "ending", "granted", nil)
    held = lease(db, "held", "granted", nil)
    stop = fn -> Store.query(db, "UPDATE leases SET released_at = 3 WHERE id = ?1", [ending]) end
    ids = fn {:ok, rows} -> Enum.map(rows, &{&1.id, &1.released_at}) end

    assert ids.(Table.held_and_released(path, 20, stop)) ==
             [{ending, nil}, {held, nil}, {ended, 2}]

    # The next read has the end, newest first, and 0 asks for no ended one.
    assert ids.(Table.held_and_released(path, 20)) == [{held, nil}, {ending, 3}, {ended, 2}]
    assert ids.(Table.held_and_released(path, 0)) == [{held, nil}]
  end

  defp lease(db, request, outcome, released_at) do
    fields = [request_id: request, outcome: outcome, class: "c", module: "m", units: "{}"]
    times = [asked_at: 1, decided_at: 1, released_at: released_at]
    Store.insert(db, "leases", fields ++ times)
    [[id]] = Store.query(db, "SELECT last_insert_rowid()", [])
    id
  end
end
