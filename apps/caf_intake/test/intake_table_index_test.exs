defmodule CodingAgentFramework.IntakeTableIndexTest do
  @moduledoc """
  `Intake.Table`'s reads use an index (F-314): each statement the table runs on
  `intake_events` searches by an index or the primary key and never scans the table, and a file
  made before the indexes gains them at its next open, with its rows read the same.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Intake.Table
  alias CodingAgentFramework.{Store, TestHost}

  @columns "id, host, account, key, event, session_id, data, problem, hold, decision, " <>
             "written_at, actor, prompt, deadline, held_at"

  # The statements `Intake.Table` runs on `intake_events`, as its functions build them. A
  # function that changes its statement changes it here too.
  @statements %{
    start:
      "UPDATE intake_events SET hold = 'lost', written_at = ?2 " <>
        "WHERE host = ?1 AND hold IN ('held', 'deciding', 'answering') RETURNING id, account",
    insert_seen:
      "SELECT id, hold, decision FROM intake_events WHERE host = ?1 AND account = ?2 AND key = ?3",
    move: "UPDATE intake_events SET hold = ?3 WHERE id = ?1 AND hold = ?2 RETURNING id",
    rows: "SELECT #{@columns} FROM intake_events WHERE host = ?1 AND account = ?2 ORDER BY id",
    last_read:
      "SELECT max(started_at, coalesce((SELECT max(written_at) FROM intake_events " <>
        "WHERE host = ?1 AND account = ?2), 0)) FROM intake_starts WHERE host = ?1",
    session: Table.session_statement(),
    newest:
      "SELECT max(written_at) FROM intake_events " <>
        "WHERE host = ?1 AND account = ?2 AND session_id = ?3",
    waiting:
      "SELECT #{@columns} FROM intake_events WHERE host = ?1 AND hold IN ('held', 'deciding') " <>
        "AND (event = 'PermissionRequest' OR prompt = 'stop_cap') ORDER BY id",
    holds:
      "SELECT #{@columns} FROM intake_events WHERE host = ?1 AND hold IS NOT NULL " <>
        "AND (event = 'PermissionRequest' OR prompt = 'stop_cap') ORDER BY id",
    events:
      "SELECT #{@columns} FROM intake_events WHERE host = ?1 AND event = ?2 AND id > ?3 " <>
        "ORDER BY id",
    rows_by_id: "SELECT #{@columns} FROM intake_events WHERE id IN (?1, ?2) ORDER BY id",
    tracker_ids:
      "SELECT #{@columns} FROM intake_events " <>
        "WHERE host = ?1 AND account = ?2 AND id IN (?3, ?4) ORDER BY id"
  }

  # The schema before F-314: the table and its unique key, without the indexes or the columns
  # a later build added.
  @old_schema """
  CREATE TABLE intake_events (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, account TEXT NOT NULL, key TEXT NOT NULL,
    event TEXT, session_id TEXT, data TEXT, problem TEXT, hold TEXT, decision TEXT,
    written_at INTEGER NOT NULL, actor TEXT, UNIQUE (host, account, key));
  CREATE TABLE intake_starts (host TEXT PRIMARY KEY, started_at INTEGER NOT NULL);
  """

  @indexes ~w(intake_events_calls intake_events_event intake_events_hold
               intake_events_host_session intake_events_newest intake_events_prompts
               intake_events_session intake_events_stops intake_events_written)

  # The index each statement of the narrow read reads its marks by (F-321).
  @by %{
    stops: "INDEX intake_events_stops",
    durations: "COVERING INDEX intake_events_calls"
  }

  test "each statement on intake_events searches by an index, and none scans it" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "plan.db"))

    for {name, sql} <- @statements do
      # A plan does not depend on the values bound, only on how many there are.
      marks = Regex.scan(~r/\?(\d+)/, sql) |> Enum.map(fn [_, n] -> String.to_integer(n) end)
      args = List.duplicate(1, Enum.max(marks, fn -> 0 end))
      plan = Enum.map(Store.query(db, "EXPLAIN QUERY PLAN " <> sql, args), &List.last/1)
      on_table = Enum.filter(plan, &(&1 =~ "intake_events"))

      assert on_table != [], "#{name}: #{inspect(plan)}"

      for step <- on_table do
        refute step =~ ~r/^SCAN( TABLE)? intake_events/, "#{name} scans: #{inspect(plan)}"
        assert step =~ "USING", "#{name}: #{inspect(plan)}"
      end
    end
  end

  # F-963: the live panel read some three million rows a minute here, to find one id each time.
  test "a session's newest event and held requests are read with no walk of its rows" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "session.db"))
    sql = "EXPLAIN QUERY PLAN " <> Table.session_statement()
    plan = Enum.map(Store.query(db, sql, ["h", "work", "s1"]), &List.last/1)

    # The newest id comes from the index alone, so no row's body is read for it. The held ones
    # come by the hold index, which has few rows, and not by one of all the session's requests.
    assert ["SEARCH intake_events USING COVERING INDEX intake_events_session " <> _] =
             Enum.filter(plan, &(&1 =~ "intake_events_session"))

    assert ["SEARCH intake_events USING INDEX intake_events_hold (host=? AND hold=?)"] =
             Enum.filter(plan, &(&1 =~ "intake_events_hold"))

    assert Table.session(db, "h", "work", "s1") == :unread
    assert Table.start(db, "h", 1, 0) == []
    assert Table.session(db, "h", "work", "s1") == {:ok, %{last: 0, held: []}}

    put = fn key, event, sid, hold ->
      row = %{key: key, event: event, session_id: sid, data: "{}", problem: nil, hold: hold}
      assert {:new, id} = Table.insert(db, "h", "work", row, 2)
      id
    end

    first = put.("k1", "PermissionRequest", "s1", "held")
    _other_event = put.("k2", "PermissionDenied", "s1", "held")
    decided = put.("k3", "PermissionRequest", "s1", "held")
    assert Table.move(db, decided, "held", "answered", "allow", 3)
    second = put.("k4", "PermissionRequest", "s1", "held")
    last = put.("k5", "PostToolUse", "s1", nil)
    other = put.("k6", "PermissionRequest", "s2", "held")

    assert Table.session(db, "h", "work", "s1") == {:ok, %{last: last, held: [first, second]}}
    assert Table.session(db, "h", "work", "s2") == {:ok, %{last: other, held: [other]}}
    assert Table.session(db, "h", "home", "s1") == {:ok, %{last: 0, held: []}}
  end

  # The `Tracker`'s read of every row reads `shown/3`'s statements (F-318). Each searches an
  # index of `intake_events`, and no step scans the table: a step that scans `s` scans a
  # subquery's rows (`CO-ROUTINE s`), already narrowed by an index.
  test "each statement of the narrow read searches by an index, and none scans the table" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "shown_plan.db"))

    for {name, sql} <- Table.shown_statements() do
      plan = Enum.map(Store.query(db, "EXPLAIN QUERY PLAN " <> sql, [1, 1]), &List.last/1)

      assert Enum.any?(plan, &(&1 =~ ~r/USING (COVERING )?INDEX intake_events_/)),
             "#{name}: #{inspect(plan)}"

      for step <- plan do
        refute step =~ ~r/^SCAN( TABLE)? intake_events/, "#{name} scans: #{inspect(plan)}"

        if step =~ ~r/^SCAN s$/,
          do: assert("CO-ROUTINE s" in plan, "#{name} scans: #{inspect(plan)}")
      end

      # The marks are read by their index, with no body parsed (F-321).
      if by = @by[name] do
        assert Enum.any?(plan, &(&1 =~ "USING #{by} ")), "#{name}: #{inspect(plan)}"
        refute sql =~ ~r/json|->/i, "#{name} parses the body: #{sql}"
      end
    end
  end

  test "a row written carries its marks, by whatever statement writes it" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "marks.db"))

    for {key, event, data} <- marked_rows() do
      row = %{key: key, event: event, session_id: "s1", data: data, problem: nil, hold: nil}
      assert {:new, _} = Table.insert(db, "h", "work", row, 1)
    end

    assert marks(db) == expected_marks()
  end

  test "a file made before the marks gains them at the open that adds them, and only then" do
    path = Path.join(TestHost.test_dir(), "old_marks.db")
    {:ok, old} = Store.open(path, @old_schema, [])

    for row <- marked_rows(), do: insert_old(old, row)

    {:ok, db} = Table.open(path)
    assert marks(db) == expected_marks()

    # A second open adds no column, so it runs no backfill: a mark cleared stays cleared.
    Store.query(db, "UPDATE intake_events SET shells = NULL, duration_ms = NULL", [])
    {:ok, again} = Table.open(path)

    assert Enum.all?(marks(again), fn {_, _, ms, shells} -> ms == nil and shells == nil end)
  end

  # F-1011: each statement fills its own columns, and leaves the others as they are.
  test "a file with one mark's column gains the other, and keeps its own" do
    for {has, lacks} <- [
          {["tool_use_id TEXT", "duration_ms INTEGER"],
           fn {key, _, _, s} -> {key, nil, nil, s} end},
          {["shells INTEGER"], fn {key, id, ms, _} -> {key, id, ms, nil} end}
        ] do
      path = Path.join(TestHost.test_dir(), "one_mark.db")
      {:ok, old} = Store.open(path, @old_schema, added: [intake_events: has])
      for row <- marked_rows(), do: insert_old(old, row)

      {:ok, db} = Table.open(path)
      # The marks the file had a column for are empty, as no statement of theirs ran.
      assert marks(db) == Enum.map(expected_marks(), lacks)
    end
  end

  defp insert_old(db, {key, event, data}) do
    Store.query(
      db,
      "INSERT INTO intake_events (host, account, key, event, session_id, data, written_at) " <>
        "VALUES ('h', 'work', ?1, ?2, 's1', ?3, 1)",
      [key, event, data]
    )
  end

  # F-1011: no row of before gets one, so its call counts as not known.
  test "a file made before the menu hash and end gains the columns, empty in its rows" do
    path = Path.join(TestHost.test_dir(), "old_hash.db")
    {:ok, old} = Store.open(path, @old_schema, [])

    insert_old(old, {"k1", "PreToolUse", nil})

    {:ok, db} = Table.open(path)
    row = %{key: "k2", event: "PreToolUse", session_id: "s1", data: nil, problem: nil, hold: true}

    assert {:new, 2} =
             Table.insert(
               db,
               "h",
               "work",
               Map.merge(row, %{menu_hash: "1:aa", menu_end: "1:b"}),
               2
             )

    assert {:new, 3} = Table.insert(db, "h", "work", %{row | key: "k3"}, 3)

    assert Store.query(db, "SELECT id, menu_hash, menu_end FROM intake_events ORDER BY id", []) ==
             [[1, nil, nil], [2, "1:aa", "1:b"], [3, nil, nil]]
  end

  # F-1011: nothing is known of an old row's turn, so no later post says that its call ended.
  test "a file made before the turns gains the columns, and its calls have not ended" do
    path = Path.join(TestHost.test_dir(), "old_turns.db")
    {:ok, old} = Store.open(path, @old_schema, [])
    insert_old(old, {"PreToolUse:s1:t1", "PreToolUse", nil})
    # A Stop held by the build before `held_at`: when it came is lost.
    insert_old(old, {"Stop:s1:x", "Stop", "{}"})
    Store.query(old, "UPDATE intake_events SET hold = 'held' WHERE id = 2", [])

    {:ok, db} = Table.open(path)
    sql = "SELECT prompt_id, agent_id, tool_name, held_at FROM intake_events"
    assert Store.query(db, sql, []) == [[nil, nil, nil, nil], [nil, nil, nil, nil]]

    row = %{key: "PreToolUse:s1:t2", event: "PreToolUse", session_id: "s1", data: nil}
    row = Map.merge(row, %{problem: nil, hold: true, prompt_id: "p1", tool_name: "Bash"})
    assert {:new, 3} = Table.insert(db, "h", "work", row, 2)
    assert [{2, "work"}, {3, "work"}] = Enum.sort(Table.start(db, "h", 9, 3))
    stop = %{row | key: "Stop:s1:y", event: "Stop", hold: nil}
    assert {:new, 4} = Table.insert(db, "h", "work", stop, 10)

    assert [%{id: 1, tool_use_id: "t1", agent: nil}] = Table.not_ended(db, "h", "work", "s1", 4)
    assert [_, %{id: 3, agent: "main"}] = Table.not_ended(db, "h", "work", "s1", 3)

    # A press can refuse an old call too, and the mark ends it for a read that begins later.
    assert Table.refused(db, "h", "work", "s1", "t1")
    assert [%{id: 1}] = Table.not_ended(db, "h", "work", "s1", 4)
    assert {:new, 5} = Table.insert(db, "h", "work", %{row | key: "PreToolUse:s1:t3"}, 11)
    assert [%{id: 5}] = Table.not_ended(db, "h", "work", "s1", 5)
  end

  # A step that scans `t` scans the session's turns or their ends. Both are read once, not once a
  # call: with a walk of the session for each open call, a turn of 5,000 calls took over a second.
  # So what is searched for each call is a key alone.
  test "the calls not ended are read with no walk of the table, and the turns once" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "ended_plan.db"))
    sql = "EXPLAIN QUERY PLAN " <> Table.not_ended_statement()
    plan = Enum.map(Store.query(db, sql, ["h", "work", "s1", 9]), &List.last/1)
    refute Enum.any?(plan, &(&1 =~ ~r/^SCAN (?!t$)/)), inspect(plan)
    assert "MATERIALIZE turns" in plan, inspect(plan)
    assert "MATERIALIZE ends" in plan, inspect(plan)
    refute Enum.any?(plan, &(&1 =~ "id>? AND id<?")), inspect(plan)

    assert Enum.any?(plan, &(&1 =~ "SEARCH f USING COVERING INDEX intake_events_prompts")),
           inspect(plan)
  end

  test "the open that adds the menu hash rewrites no mark" do
    path = Path.join(TestHost.test_dir(), "marked.db")
    {:ok, db} = Table.open(path)
    insert_old(db, {"k1", "PostToolUse", ~s({"tool_use_id":"tu1","duration_ms":12})})
    assert marks(db) == [{"k1", "tu1", 12, nil}]
    Store.query(db, "UPDATE intake_events SET duration_ms = 13", [])
    Store.query(db, "ALTER TABLE intake_events DROP COLUMN menu_hash", [])

    {:ok, db} = Table.open(path)
    assert Store.query(db, "SELECT menu_hash FROM intake_events", []) == [[nil]]
    assert marks(db) == [{"k1", "tu1", 13, nil}]
  end

  # Rows whose marks the rules decide: a time and none, a shell and none, bodies of other shapes.
  defp marked_rows do
    [
      {"k1", "PostToolUse", ~s({"tool_use_id":"tu1","duration_ms":12})},
      {"k2", "PostToolUseFailure", ~s({"tool_use_id":"tu2","duration_ms":0})},
      {"k3", "PostToolUse", ~s({"tool_use_id":"tu3"})},
      {"k4", "PostToolUse", ~s({"tool_use_id":"tu4","duration_ms":-1})},
      {"k5", "PostToolUse", ~s({"tool_use_id":"tu5","duration_ms":1.5})},
      {"k6", "PostToolUse", "not json"},
      {"k7", "Stop", ~s({"background_tasks":[{"id":"b1","type":"shell"}]})},
      {"k8", "Stop", ~s({"background_tasks":[{"id":"a1","type":"agent"},"text"]})},
      {"k9", "Stop", ~s({"background_tasks":{"x":{"id":"b1","type":"shell"}}})},
      {"k10", "Stop", "not json"},
      {"k11", "UserPromptSubmit", ~s({"tool_use_id":"tu11","duration_ms":3})}
    ]
  end

  defp expected_marks do
    [
      {"k1", "tu1", 12, nil},
      {"k2", "tu2", 0, nil},
      {"k3", nil, nil, nil},
      {"k4", nil, nil, nil},
      {"k5", nil, nil, nil},
      {"k6", nil, nil, nil},
      {"k7", nil, nil, 1},
      {"k8", nil, nil, nil},
      {"k9", nil, nil, nil},
      {"k10", nil, nil, nil},
      {"k11", nil, nil, nil}
    ]
  end

  defp marks(db) do
    for [key, id, ms, shells] <-
          Store.query(
            db,
            "SELECT key, tool_use_id, duration_ms, shells FROM intake_events ORDER BY id",
            []
          ),
        do: {key, id, ms, shells}
  end

  test "a file made before the indexes gains them at open, and its rows read the same" do
    path = Path.join(TestHost.test_dir(), "old.db")
    {:ok, old} = Store.open(path, @old_schema, [])
    Store.query(old, "INSERT INTO intake_starts VALUES ('h', 1)", [])

    rows = [
      ["h", "work", "k1", "PermissionRequest", "s1", "held", 10],
      ["h", "work", "k2", "UserPromptSubmit", "s1", nil, 11],
      ["h", "work", "k3", "Stop", "s2", "answered", 12],
      ["h", "home", "k1", "PermissionRequest", "s3", "held", 13]
    ]

    for row <- rows do
      Store.query(
        old,
        "INSERT INTO intake_events (host, account, key, event, session_id, hold, written_at) " <>
          "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        row
      )
    end

    assert index_names(old) == []
    before = Store.query(old, "SELECT * FROM intake_events ORDER BY id", [])

    {:ok, db} = Table.open(path)

    assert index_names(db) == @indexes

    assert Store.query(db, "SELECT #{old_columns()} FROM intake_events ORDER BY id", []) ==
             before

    assert Enum.map(Table.waiting(db, "h"), & &1.key) == ~w(k1 k1)
    assert Enum.map(Table.holds(db, "h"), & &1.id) == [1, 4]
    assert Table.session(db, "h", "work", "s1") == {:ok, %{last: 2, held: [1]}}
    assert Table.newest(db, "h", "work", "s1") == {:ok, 11}
    assert Enum.map(Table.events(db, "h", "UserPromptSubmit", 0), & &1.id) == [2]
    assert Table.last_read(db, "h", "work") == {:ok, %{read_at: 12}}
    assert Enum.map(Table.shown(db, "h", "work"), & &1.id) == [2, 3]
  end

  defp old_columns,
    do:
      "id, host, account, key, event, session_id, data, problem, hold, decision, written_at, actor"

  defp index_names(db) do
    db
    |> Store.query(
      "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'intake_events' " <>
        "AND sql IS NOT NULL ORDER BY name",
      []
    )
    |> List.flatten()
  end
end
