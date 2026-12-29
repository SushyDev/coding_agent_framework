defmodule CodingAgentFramework.Runs.ElsewherePlaceTest do
  # Where a run goes that an agent on a host with a node asked for: another host, its own, or none,
  # and what it is told.
  use ExUnit.Case, async: true

  # A run that is asked for again is logged.
  @moduletag :capture_log

  import CodingAgentFramework.ElsewhereSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler
  alias CodingAgentFramework.Runs.RunTree

  setup {CodingAgentFramework.ElsewhereSetup, :elsewhere}

  defp gone(c, run), do: :ok = RunTree.remove(c.trees, run, timeout: scaled(30_000))

  # The bounds of the suite where six tests waited for a job that was refused (F-1037).
  @tag pool_timeout: 780_000, lost: 600_000
  test "a run whose timeout passes the pool's bound is refused, and a wait for its job says so",
       c do
    ask(c, "r1", "echo no")
    asker!(c)
    error = assert_raise ExUnit.AssertionError, fn -> started(c, "r1") end
    assert error.message =~ "run r1 was refused before its job began: refused too_long_for_pool -"
    assert error.message =~ "its row: %{"
    assert open(c) == []
  end

  # No find ends within 1 ms. Each beat here is newer than the mark the find leaves, so the host is granted again.
  @tag start_timeout: 1
  test "a host whose find is too slow each time is asked for again until the run's wait is over",
       c do
    ask(c, "r1", "", %{"command" => ": named; echo one", "wait" => scaled(10_000)})
    asker!(c)

    slow = "note run-r1-1 on a: ssh failed (placement:host_away); wait"
    again = "note run-r1-1 placement host_away; asking the pool again"
    assert_receive {:order, %{"run" => "r1", "line" => ^slow}}, scaled(45_000)
    assert_receive {:order, %{"run" => "r1", "line" => ^again}}, scaled(45_000)

    assert_receive {:order, %{"run" => "r1", "line" => "note run-r1-2 on a: ssh" <> _}},
                   scaled(45_000)

    assert_receive {:order, %{"run" => "r1", "line" => "refused " <> why}}, scaled(45_000)

    # The wait ends between two grants, or in the queue. Then the word of it is a note of its own.
    last = "last a not found within 1 ms"

    if why =~ ~r/^caller_gone / do
      assert_received {:order, %{"line" => "note run-r1-" <> note}}
                      when binary_part(note, byte_size(note), -byte_size(last)) == last
    else
      assert why == "pool_deadline - " <> last
    end

    refute_received {:order, %{"run" => "r1", "host" => "a"}}
    assert {:ok, _} = await(fn -> open(c) == [] && {:ok, 1} end, scaled(30_000))
  end

  test "the wrapper's own host is granted by the same ask, and nothing is sent", c do
    set(c, :on, ["mac"])
    ask(c, "r1", "echo one")
    asker!(c)
    assert_receive {:order, %{"run" => "r1", "line" => "granted " <> id}}, scaled(45_000)
    id = String.to_integer(id)
    assert [%{id: ^id, host: "mac"}] = Scheduler.leases(c.scheduler)
    assert row(c, "r1").job == nil
  end

  test "a run whose snapshot is gone waits for its own host alone, and says so once", c do
    set(c, :on, [])
    ask(c, "r1", "echo one")
    gone(c, "r1")
    asker!(c)
    line = "note here only (the copy of the worktree is gone)"
    assert_receive {:order, %{"line" => ^line}}, scaled(45_000)
    assert_receive {:order, %{"line" => "queued" <> _}}, scaled(45_000)
    stop_supervised!(:asker)
    asker!(c)
    assert_receive {:order, %{"line" => "queued" <> _}}, scaled(45_000)
    set(c, :on, ["mac", "a"])
    assert_receive {:order, %{"line" => "granted " <> _}}, scaled(45_000)
    assert [%{host: "mac", released_at: nil}] = open(c)
    refute_received {:order, %{"line" => ^line}}
  end

  # Else it waits to its end for a host that never takes it.
  test "without its tree a run that its own host can't take is refused at once", c do
    named = %{"command" => ": named; echo one"}
    labeled = %{"command" => ": labeled; echo one"}

    for {run, more} <- [{"r1", named}, {"r2", labeled}] do
      ask(c, run, "", more)
      gone(c, run)
    end

    # The node could make no snapshot.
    for {run, more} <- [{"r3", named}, {"r4", labeled}],
        do: ask(c, run, "", Map.put(more, "commit", nil))

    asker!(c)

    for run <- ~w(r1 r2 r3 r4),
        do:
          assert_receive(
            {:order, %{"run" => ^run, "line" => "refused tree_gone -"}},
            scaled(45_000)
          )

    assert open(c) == []
  end

  test "a fetch that fails while the snapshot is there is tried again, and the run goes elsewhere",
       c do
    set(c, :fetch, false)
    ask(c, "r1", "cat a.txt")
    asker!(%{c | asker: Keyword.put(c.asker, :say, 100)})

    assert {:ok, _} =
             await(fn ->
               case File.read(Path.join(c.dir, "failed")) do
                 {:ok, "\n\n" <> _} -> {:ok, :twice}
                 _ -> :not_yet
               end
             end)

    # The word alone: what git printed has a path.
    assert_receive {:order, %{"run" => "r1", "line" => "note waits " <> why}}, scaled(45_000)
    assert why =~ ~r/\A\d+ s: fetch; asked again each 0 s\z/
    refute_received {:order, %{"run" => "r1"}}
    set(c, :fetch, true)
    job = started(c, "r1")
    ended(c, "r1")
    assert log(c, "r1", job) == "changed\n"
  end
end
