defmodule CodingAgentFramework.IntakePruneSourceTest do
  @moduledoc """
  The `Tracker`'s intake source across `Intake`'s prune (F-341): the prune's cue names the
  pruned ids, the `Tracker` reads them absent and drops them, and every row still kept shows as
  before. A cue on a large table reads only the rows it names.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [state_of: 1]
  alias CodingAgentFramework.{Intake, IntakeSetup, Store, Tracker, TrackerSetup}
  alias CodingAgentFramework.Intake.Table
  alias CodingAgentFramework.Tracker.TableSource

  setup {IntakeSetup, :intake}

  @day 24 * 60 * 60 * 1000

  defmodule Counted do
    @moduledoc "`TableSource`, telling the test how many rows each read answered."
    @behaviour CodingAgentFramework.Tracker.Source

    @impl true
    def open(opts), do: TableSource.open(opts)

    @impl true
    def describe(opts), do: TableSource.describe(opts)

    @impl true
    def read(source, ids) do
      answer = TableSource.read(source, ids)
      with {:ok, %{rows: rows}} <- answer, do: send(source.opts[:to], {:read, ids, length(rows)})
      answer
    end
  end

  test "after a prune the Tracker drops the pruned ids and shows every kept row as before", %{
    db: path
  } do
    me = self()
    source = {TableSource, table: Table, db: path, host: "h", account: "work"}

    tracker =
      TrackerSetup.loaded([sources: [source], timer: false], &start_supervised!({Tracker, &1}))

    # Intake's cues go to the Tracker, as `Cues` hands them, and then to the test.
    notify = fn cue ->
      Tracker.cue(tracker, cue)
      send(me, cue)
    end

    intake =
      start_supervised!({Intake, db: path, host: "h", notify: notify, prune_every: 3_600_000})

    {:ok, db} = Table.open(path)
    # Read once the host's Intake has written its start, which it does after it answers its
    # supervisor (F-808), so later cues read by id.
    _ = state_of(intake)
    assert events(tracker) == %{}

    old = System.os_time(:millisecond) - 10 * @day
    duration = JSON.encode!(%{"tool_use_id" => "tu1", "duration_ms" => 40})
    shell = JSON.encode!(%{"background_tasks" => [%{"id" => "b1", "type" => "shell"}]})

    ids = [
      add(db, "PostToolUse", duration, old),
      add(db, "Stop", shell, old),
      add(db, "UserPromptSubmit", "{}", old),
      add(db, "Stop", shell, old + 1_000),
      add(db, "PermissionRequest", "{}", old, "answered")
    ]

    # As `Intake` cues a write: the rows come by id.
    Tracker.cue(tracker, %{topic: "intake:h:work", ids: ids})
    before = events(tracker)
    assert Map.keys(before) == ids

    send(intake, :prune)
    assert_receive %{topic: "intake:h:work", ids: pruned}
    # The newest Stop is the session's newest row, and the request a metric's fact.
    assert pruned == Enum.take(ids, 3)

    later = events(tracker)
    assert Map.keys(later) == ids -- pruned
    assert later == Map.drop(before, pruned)
  end

  # F-351: a post-tool row past its own kept span was swept with no cue, so the Tracker showed
  # it until it restarted; the prune takes it now, and its cue names it.
  test "a post-tool row past its kept span reaches the Tracker as a pruned id", %{db: path} do
    me = self()
    source = {TableSource, table: Table, db: path, host: "h", account: "work"}

    tracker =
      TrackerSetup.loaded([sources: [source], timer: false], &start_supervised!({Tracker, &1}))

    notify = fn cue ->
      Tracker.cue(tracker, cue)
      send(me, cue)
    end

    opts = [db: path, host: "h", notify: notify, prune_every: 3_600_000, prune_keep: 30 * @day]
    intake = start_supervised!({Intake, opts})
    {:ok, db} = Table.open(path)
    _ = state_of(intake)
    assert events(tracker) == %{}

    old = System.os_time(:millisecond) - 10 * @day
    duration = JSON.encode!(%{"tool_use_id" => "tu1", "duration_ms" => 40})
    tool = add(db, "PostToolUse", duration, old)
    stop = add(db, "Stop", "{}", old + 1_000)
    Tracker.cue(tracker, %{topic: "intake:h:work", ids: [tool, stop]})
    assert Map.keys(events(tracker)) == [tool, stop]

    send(intake, :prune)
    assert_receive %{topic: "intake:h:work", ids: [^tool]}
    assert Map.keys(events(tracker)) == [stop]
  end

  test "a cue on a large table reads only the rows it names", %{db: path, start: start} do
    _intake = start.(prune_every: 3_600_000)
    {:ok, db} = Table.open(path)
    old = System.os_time(:millisecond) - 10 * @day
    bulk(db, 20_000, old)

    source = {Counted, table: Table, db: path, host: "h", account: "work", to: self()}

    tracker =
      TrackerSetup.loaded([sources: [source], timer: false], &start_supervised!({Tracker, &1}))

    # The start's read is the rows the views show (F-318): each session's newest and its Stops.
    assert_receive {:read, :all, shown}
    assert shown < 200

    ids = [add(db, "Notification", "{}", old), add(db, "Stop", "{}", old)]
    Tracker.cue(tracker, %{topic: "intake:h:work", ids: ids})
    assert {:ok, _} = Tracker.view(tracker)
    assert_receive {:read, ^ids, 2}
  end

  defp events(tracker) do
    {:ok, view} = Tracker.view(tracker)
    Map.new(view[{"h", "work"}].events, fn %{key: {_, id}, row: row} -> {id, row} end)
  end

  defp add(db, event, data, at, hold \\ nil) do
    row = %{
      key: "#{event}:#{System.unique_integer([:positive])}",
      event: event,
      session_id: "s1",
      data: data,
      problem: nil,
      hold: hold != nil
    }

    {:new, id} = Table.insert(db, "h", "work", row, at)
    if hold, do: true = Table.move(db, id, "held", hold, nil, at)
    id
  end

  # `n` settled rows of 50 sessions, in one statement.
  defp bulk(db, n, at) do
    Store.query(
      db,
      "WITH RECURSIVE k(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM k WHERE i < ?1) " <>
        "INSERT INTO intake_events (host, account, key, event, session_id, data, written_at) " <>
        "SELECT 'h', 'work', 'bulk:' || i, CASE i % 3 WHEN 0 THEN 'PreToolUse' " <>
        "WHEN 1 THEN 'Notification' ELSE 'Stop' END, 'b' || (i % 50), '{}', ?2 + i FROM k",
      [n, at]
    )
  end
end
