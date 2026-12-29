defmodule CodingAgentFramework.IntakePruneTest do
  @moduledoc """
  `Intake`'s prune (F-341, `model/tla/Prune.tla`): a settled row past the kept span goes, at or
  before every reader's place, and a held or deciding row, a hold a metric reads, a session's
  newest row and a young row stay. Each tick deletes one bounded batch and cues the ids.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Intake, IntakeSetup, Store, TestHost}
  alias CodingAgentFramework.Intake.Table

  setup {IntakeSetup, :intake}

  @day 24 * 60 * 60 * 1000

  setup %{db: path} do
    {:ok, db} = Table.open(path)
    now = System.os_time(:millisecond)
    %{table: db, old: now - 10 * @day, young: now - 1_000}
  end

  test "a settled old row goes; held, deciding, a metric's hold, a newest row and a young one stay",
       %{start: start, table: db, old: old, young: young} do
    # An hour between ticks: each tick here is the test's own.
    intake = start.(prune_every: 3_600_000)

    tool = add(db, "PreToolUse", "s1", old, hold: "answered")
    held = add(db, "PreToolUse", "s1", old, hold: "held")
    deciding = add(db, "PreToolUse", "s1", old, hold: "deciding")
    permission = add(db, "PermissionRequest", "s1", old, hold: "answered")
    note = add(db, "Notification", nil, old)
    stop = add(db, "Stop", "s1", old)
    prompt = add(db, "UserPromptSubmit", "s1", young)
    only = add(db, "Stop", "s2", old)

    # The tick's cue names the pruned ids.
    assert tick(intake) == [tool, note, stop]

    kept = Enum.map(Table.rows_by_id(db, [tool, held, deciding, permission, note, stop]), & &1.id)
    assert kept == [held, deciding, permission]
    assert [%{id: ^prompt}, %{id: ^only}] = Table.rows_by_id(db, [prompt, only])

    # The held row is still its hold's: it settles on its row.
    assert Table.move(db, held, "held", "lost", nil, young)
  end

  test "a reader behind the others keeps its unread rows", %{
    start: start,
    table: db,
    old: old
  } do
    intake = start.(prune_every: 3_600_000)
    [p1, p2, p3] = for _ <- 1..3, do: add(db, "UserPromptSubmit", nil, old)
    other = add(db, "Notification", nil, old)

    assert {:ok, ^p1} = Intake.place(intake, "interventions", "UserPromptSubmit", p1)
    # A place never moves back.
    assert {:ok, ^p1} = Intake.place(intake, "interventions", "UserPromptSubmit", 0)
    assert Table.place(db, "h", "interventions") == p1

    assert tick(intake) == [p1, other]
    assert Enum.map(Table.rows_by_id(db, [p2, p3]), & &1.id) == [p2, p3]

    # A reader of every event at an older place holds every row past it.
    later = add(db, "Notification", nil, old)
    assert {:ok, 0} = Intake.place(intake, "watcher", nil, 0)
    assert tick(intake) == []
    assert length(Table.rows_by_id(db, [p2, p3, later])) == 3

    assert {:refused, {:bad_place, "watcher", nil, -1}} = Intake.place(intake, "watcher", nil, -1)
  end

  test "a tick deletes at most one batch, oldest first, and the next tick goes on", %{
    start: start,
    table: db,
    old: old
  } do
    intake = start.(prune_every: 3_600_000, prune_batch: 2)
    ids = for _ <- 1..5, do: add(db, "Notification", nil, old)

    assert tick(intake) == Enum.take(ids, 2)
    assert tick(intake) == Enum.slice(ids, 2, 2)
    assert tick(intake) == Enum.take(ids, -1)
  end

  test "the kept span holds rows younger than it", %{start: start, table: db, young: young} do
    intake = start.(prune_every: 3_600_000, prune_keep: @day)
    _ = for _ <- 1..3, do: add(db, "Notification", nil, young)
    assert tick(intake) == []
  end

  # F-351: the post-tool sweep is the prune's, so a session's newest row stays even when it is a
  # post-tool row past its kept span, and the post-tool rows keep a span of their own.
  test "a post-tool row goes by the prune's rules, after its own kept span", %{
    start: start,
    table: db,
    old: old
  } do
    intake = start.(prune_every: 3_600_000, prune_keep: 30 * @day)
    note = add(db, "Notification", nil, old)
    swept = add(db, "PostToolUse", "s1", old)
    failed = add(db, "PostToolUseFailure", "s1", old + 1)
    newest = add(db, "PostToolUse", "s1", old + 2)
    only = add(db, "PostToolUseFailure", "s2", old)

    # A post does not delete a row: only the prune does.
    body = JSON.encode!(%{hook_event_name: "Notification", session_id: "s3", message: "hi"})
    assert {:ok, :stored} = Intake.post(intake, "work", body)
    assert_receive %{topic: "intake:h:work", ids: [_]}
    assert length(Table.rows_by_id(db, [swept, failed, newest, only])) == 4

    assert tick(intake) == [swept, failed]

    assert [%{id: ^note}, %{id: ^newest}, %{id: ^only}] =
             Table.rows_by_id(db, [note, newest, only])
  end

  # F-351, from F-341's new-6: a place not written within `place_stale:` no longer holds the
  # prune, and its row stays; a place written within it still holds.
  @tag capture_log: true
  test "a stale place no longer holds the prune, and a live one still does", %{
    start: start,
    table: db,
    old: old
  } do
    intake = start.(prune_every: 3_600_000)
    [p1, p2] = for _ <- 1..2, do: add(db, "UserPromptSubmit", nil, old)
    note = add(db, "Notification", nil, old)

    # Written 20 days ago, past the default bound of twice a week: stale. Written 10 days ago,
    # within it: it still holds the prompts past it.
    now = System.os_time(:millisecond)
    Table.put_place(db, "h", "gone", nil, 0, now - 20 * @day)
    Table.put_place(db, "h", "slow", "UserPromptSubmit", 0, now - 10 * @day)

    log = CodingAgentFramework.TestLog.capture_log(fn -> assert tick(intake) == [note] end)
    assert log =~ ~s(reader "gone")
    refute log =~ ~s(reader "slow")
    assert Enum.map(Table.rows_by_id(db, [p1, p2]), & &1.id) == [p1, p2]

    # The row stays, and the warning is given once.
    assert Table.place(db, "h", "gone") == 0
    refute CodingAgentFramework.TestLog.capture_log(fn -> tick(intake) end) =~ ~s(reader "gone")
  end

  # F-351's new-2: a reader idle for 10 days and then gone for 8. It gave its place on its
  # timer while it ran, so the place was written when it stopped, 8 days ago: fresh, and its
  # unread prompts, older than the kept span, stay. Only 14 days after it stopped does the
  # place go stale and the prompts go.
  @tag capture_log: true
  test "a reader idle and then gone keeps its unread prompts until 14 days after it stopped", %{
    start: start,
    table: db
  } do
    intake = start.(prune_every: 3_600_000)
    now = System.os_time(:millisecond)
    read = add(db, "UserPromptSubmit", nil, now - 18 * @day)
    unread = for _ <- 1..2, do: add(db, "UserPromptSubmit", nil, now - div(15 * @day, 2))
    Table.put_place(db, "h", "interventions", "UserPromptSubmit", read, now - 8 * @day)

    log = CodingAgentFramework.TestLog.capture_log(fn -> assert tick(intake) == [read] end)
    refute log =~ "interventions"
    assert Enum.map(Table.rows_by_id(db, unread), & &1.id) == unread

    # 14 days after it stopped, with no write since: stale, and the prompts go.
    Table.put_place(db, "h", "interventions", "UserPromptSubmit", read, now - 15 * @day)
    log = CodingAgentFramework.TestLog.capture_log(fn -> assert tick(intake) == unread end)
    assert log =~ ~s(reader "interventions")
  end

  test "the prune runs on its own timer", %{start: start, table: db, old: old} do
    note = add(db, "Notification", nil, old)
    start.(prune_every: 10)
    assert_receive %{topic: "intake:h:work", ids: [^note]}, TestHost.scaled(2_000)
  end

  # The walk reads its window and its candidates by id, the delete finds each id it names by
  # id: no sort of every row of the host, no scan of the table, and each of the guards'
  # lookups searches an index.
  test "the walk reads by id, and each lookup searches an index", %{table: db} do
    plan = fn sql, values ->
      Enum.map(Store.query(db, "EXPLAIN QUERY PLAN " <> sql, values), &List.last/1)
    end

    window = plan.(Table.prune_statement(:window), [0, 10])
    candidates = plan.(Table.prune_statement(:candidates), [1, 1, 1, 1, 0, 10, 2])
    delete = plan.(Table.prune_statement({:delete, 3}), [1, 1, 1, 1, 1, 2, 3])

    for steps <- [window, candidates, delete] do
      assert Enum.any?(steps, &(&1 =~ "USING INTEGER PRIMARY KEY")), inspect(steps)
      refute Enum.any?(steps, &(&1 =~ ~r/^SCAN (e|intake_events)$/)), inspect(steps)
      refute Enum.any?(steps, &(&1 =~ "TEMP B-TREE")), inspect(steps)

      for step <- steps,
          step =~ ~r/^SEARCH n /,
          do: assert(step =~ "USING COVERING INDEX intake_events_", inspect(steps))
    end
  end

  # F-811: the prune was one DELETE whose walk of every row that must stay held the write lock
  # 0.45 to 1.1 s a minute (F-807). It now reads a window of rows a tick, and writes only for
  # rows that may go.
  describe "the walk (F-811)" do
    test "many rows that must stay before one that goes: the walk reaches it, and it goes", %{
      start: start,
      table: db,
      old: old
    } do
      intake = start.(prune_every: 3_600_000, prune_scan: 10)
      # Each its session's newest row: old, and staying.
      for n <- 1..25, do: add(db, "Stop", "s#{n}", old)
      goes = add(db, "Notification", nil, old)

      assert tick(intake) == []
      assert tick(intake) == []
      assert tick(intake) == [goes]
      # At the table's end the walk starts over.
      assert %{prune: %{after: 0}} = TestHost.state_of(intake)
    end

    test "a tick with nothing to delete runs while another connection holds the write lock", %{
      start: start,
      table: db,
      db: path,
      old: old
    } do
      intake = start.(prune_every: 3_600_000)
      for n <- 1..5, do: add(db, "Stop", "s#{n}", old)

      held = hold(path)

      try do
        assert tick(intake) == []
        assert %{busy: %{skipped: 0}} = TestHost.state_of(intake)
      after
        :ok = Store.let_go(held)
      end
    end

    test "a candidate that becomes held between the read and the delete stays", %{
      table: db,
      old: old
    } do
      goes = add(db, "PreToolUse", nil, old, hold: "answered")
      stays = add(db, "PreToolUse", nil, old, hold: "answered")
      before = System.os_time(:millisecond)
      walk = %{after: 0, scan: 100, batch: 10}

      assert %{ids: [^goes, ^stays], next: 0} = Table.prune_candidates(db, "h", before, walk)
      # Its hold is open again before the delete: the delete's own check keeps it.
      Store.query(db, "UPDATE intake_events SET hold = 'held' WHERE id = ?1", [stays])

      assert Table.prune(db, "h", before, [goes, stays]) == [{goes, "work"}]
      assert [%{id: ^stays}] = Table.rows_by_id(db, [goes, stays])
    end
  end

  # F-469: another connection holds the file's write lock past `Store.busy_bound/0`. The
  # prune is skipped and counted, Intake lives on, a call answers store_busy, and the next
  # tick prunes as usual.
  describe "a busy store (F-469)" do
    test "a prune is skipped, a call answers store_busy, and the next tick prunes", %{
      start: start,
      table: db,
      db: path,
      old: old
    } do
      intake = start.(prune_every: 3_600_000)
      note = add(db, "Notification", nil, old)
      held = hold(path)

      log =
        CodingAgentFramework.TestLog.capture_log(
          [format: "$metadata$message\n", metadata: [:pid]],
          fn ->
            send(intake, :prune)
            send(intake, :prune)

            assert %{busy: %{skipped: 2, streak: 2}} =
                     :sys.get_state(intake, TestHost.scaled(10_000))
          end
        )

      assert skips(log, intake, "Intake") == 1
      assert Intake.place(intake, "interventions", nil, 0) == {:unknown, :store_busy}
      refute_received %{topic: "intake:h:work"}
      assert Process.alive?(intake)

      :ok = Store.let_go(held)
      assert tick(intake) == [note]
      assert %{busy: %{skipped: 2, streak: 0}} = TestHost.state_of(intake)
    end
  end

  # One tick, by the message the timer sends, then a call that answers once it is handled: the
  # ids it pruned are those its cue named, or none.
  defp tick(intake) do
    send(intake, :prune)
    _ = TestHost.state_of(intake)

    receive do
      %{topic: "intake:h:work", ids: ids} -> ids
    after
      0 -> []
    end
  end

  # The file's write lock, from another connection. Beside a live Intake, a connection that
  # closes holds the lock for a moment too (F-327), so the hold waits that out, to a bound.
  defp hold(path) do
    hold = fn ->
      case Store.hold(path) do
        {:ok, _} = ok -> ok
        other -> {:not_yet, other}
      end
    end

    {:ok, held} = TestHost.await(hold, TestHost.scaled(10_000))
    held
  end

  defp add(db, event, session, at, opts \\ []) do
    row = %{
      key: "#{event}:#{System.unique_integer([:positive])}",
      event: event,
      session_id: session,
      data: "{}",
      problem: nil,
      hold: opts[:hold] != nil
    }

    {:new, id} = Table.insert(db, "h", "work", row, at)

    if opts[:hold] not in [nil, "held"],
      do: true = Table.move(db, id, "held", opts[:hold], nil, at)

    id
  end

  # The lines of `part`'s skip warning that `pid` logged (F-469): one per streak.
  defp skips(log, pid, part) do
    from = "pid=#{:erlang.pid_to_list(pid)}"
    log |> String.split("\n") |> Enum.count(&(&1 =~ from and &1 =~ "#{part} skipped a tick"))
  end
end
