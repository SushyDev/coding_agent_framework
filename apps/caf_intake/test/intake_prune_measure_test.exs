defmodule CodingAgentFramework.IntakePruneMeasureTest do
  # What a prune costs on a large table (F-811), the case F-807 measured: 500,000 rows, of
  # which 250,000 old ones must stay, each its session's newest, then 200 old ones that may go,
  # then young ones. It times the prune before F-811 (one `DELETE` whose walk runs under the
  # write lock) and the walk after it (a read per tick, and a `DELETE` of the candidates alone).
  # Not a gate: `mix test --only measure test/intake_prune_measure_test.exs`.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Intake.Table

  @moduletag :measure
  @moduletag timeout: 3_600_000

  @day 24 * 60 * 60 * 1000

  # The prune before F-811 (at 589c5c74), as it ran: one statement, its walk inside.
  @before "DELETE FROM intake_events WHERE id IN (SELECT e.id FROM intake_events e " <>
            "WHERE +e.host = ?1 AND e.written_at < CASE WHEN e.event IN " <>
            "('PostToolUse', 'PostToolUseFailure') THEN ?4 ELSE ?2 END " <>
            "AND (e.hold IS NULL OR " <>
            "(e.hold IN ('answered', 'expired', 'passed', 'lost', 'unknown') " <>
            "AND e.event IS NOT 'PermissionRequest' AND e.event IS NOT 'PermissionDenied' " <>
            "AND e.prompt IS NOT 'stop_cap')) " <>
            "AND NOT EXISTS (SELECT 1 FROM intake_places p WHERE p.host = ?1 " <>
            "AND (p.event IS NULL OR p.event = e.event) AND p.place < e.id " <>
            "AND p.written_at >= ?5) " <>
            "AND (e.session_id IS NULL OR (EXISTS (SELECT 1 FROM intake_events n " <>
            "WHERE n.host = ?1 AND n.account = e.account AND n.session_id = e.session_id " <>
            "AND n.id > e.id) AND EXISTS (SELECT 1 FROM intake_events n " <>
            "WHERE n.host = ?1 AND n.account = e.account AND n.session_id = e.session_id " <>
            "AND n.written_at > e.written_at))) ORDER BY e.id LIMIT ?3) RETURNING id, account"

  test "the prune's write lock, before and after the walk" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "prune.db"))
    now = System.os_time(:millisecond)
    old = now - 10 * @day
    before = %{rows: now - 7 * @day, tool_rows: now - 7 * @day}
    places = -9_223_372_036_854_775_808

    fill(db, 250_000, "Stop", "'s' || n", old)

    {ms, _} =
      timed(fn -> Store.query(db, @before, ["h", before.rows, 200, before.rows, places]) end)

    IO.puts("before, none to delete: the DELETE held the lock #{ms} ms")

    fill(db, 200, "Notification", "NULL", old)
    fill(db, 250_000, "Notification", "NULL", now)
    IO.puts("rows: #{count(db)}")

    {ms, got} =
      timed(fn -> Store.query(db, @before, ["h", before.rows, 200, before.rows, places]) end)

    IO.puts("before, 200 to delete: the DELETE held the lock #{ms} ms, deleted #{length(got)}")

    fill(db, 200, "Notification", "NULL", old)
    walk(db, before, %{after: 0, scan: 10_000, batch: 200}, 0, [])
  end

  # Ticks until the walk starts over: each tick's read and its delete, timed apart.
  defp walk(db, before, walk, ticks, deletes) do
    {read_ms, %{ids: ids, next: next}} =
      timed(fn -> Table.prune_candidates(db, "h", before, walk) end)

    {delete_ms, pruned} = timed(fn -> Table.prune(db, "h", before, ids) end)
    n = length(pruned)

    if ids != [],
      do: IO.puts("tick #{ticks + 1}: read #{read_ms} ms, #{n} deleted in #{delete_ms} ms")

    deletes = if ids != [], do: [delete_ms | deletes], else: deletes

    if next == 0 do
      all = inspect(Enum.reverse(deletes))
      IO.puts("one walk: #{ticks + 1} ticks; its last read #{read_ms} ms; deletes #{all} ms")
    else
      if rem(ticks, 10) == 0, do: IO.puts("tick #{ticks + 1}: read #{read_ms} ms, no write")
      walk(db, before, %{walk | after: next}, ticks + 1, deletes)
    end
  end

  defp fill(db, n, event, session, at) do
    Store.query(
      db,
      "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < ?1) " <>
        "INSERT INTO intake_events (host, account, key, event, session_id, data, written_at) " <>
        "SELECT 'h', 'work', ?2 || n, ?3, #{session}, '{}', ?4 FROM c",
      [n, "#{event}:#{System.unique_integer([:positive])}:", event, at]
    )
  end

  defp count(db), do: hd(hd(Store.query(db, "SELECT count(*) FROM intake_events", [])))

  defp timed(fun) do
    {us, value} = :timer.tc(fun)
    {Float.round(us / 1000, 1), value}
  end
end
