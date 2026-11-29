defmodule CodingAgentFramework.IntakePruneTest do
  @moduledoc """
  `Intake`'s prune (F-341, `model/tla/Prune.tla`): a settled row past the kept span goes, at or
  before every reader's place, and a held or deciding row, a hold a metric reads, a session's
  newest row and a young row stay. Each tick deletes one bounded batch and cues the ids.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Intake, IntakeSetup, Store}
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

  test "the prune runs on its own timer", %{start: start, table: db, old: old} do
    note = add(db, "Notification", nil, old)
    start.(prune_every: 10)
    assert_receive %{topic: "intake:h:work", ids: [^note]}, 2_000
  end

  # A batch walks the rows oldest first and stops at its bound: no sort of every row of the
  # host, and each of its lookups searches an index.
  test "a batch walks the rows in id order, and each lookup searches an index", %{table: db} do
    plan =
      Enum.map(
        Store.query(db, "EXPLAIN QUERY PLAN " <> Table.prune_statement(), [1, 1, 1]),
        &List.last/1
      )

    assert "SCAN e" in plan, inspect(plan)
    refute Enum.any?(plan, &(&1 =~ "TEMP B-TREE")), inspect(plan)

    for step <- plan,
        step =~ ~r/^SEARCH n /,
        do: assert(step =~ "USING COVERING INDEX intake_events_", inspect(plan))
  end

  # One tick, by the message the timer sends, then a call that answers once it is handled: the
  # ids it pruned are those its cue named, or none.
  defp tick(intake) do
    send(intake, :prune)
    _ = :sys.get_state(intake)

    receive do
      %{topic: "intake:h:work", ids: ids} -> ids
    after
      0 -> []
    end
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
end
