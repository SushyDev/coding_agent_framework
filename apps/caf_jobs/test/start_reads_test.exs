defmodule CodingAgentFramework.Jobs.StartReadsTest do
  # What `Jobs` reads and sweeps at its start (F-868), checked against the rule stated over
  # every row. `init/1` runs in a process of the test's own, so its answer can be read before
  # any mark is written, and its calls are traced in a session no other test sees.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Jobs, Store}
  alias CodingAgentFramework.Jobs.Table

  @states ~w(asked starting running exited timedout canceled lost refused interrupted)

  setup do
    dir = test_dir()
    path = Path.join(dir, "jobs.db")
    {:ok, db} = Table.open(path)
    %{dir: dir, path: path, db: db}
  end

  defp row(id, state, late, worktree) do
    row = %{id: id, host: "h", project: "p", name: "w", argv: "[]"}
    Map.merge(row, %{state: state, late: late, worktree: worktree})
  end

  # Runs `fun` in a process of its own. Answers what it answered and the arguments of each call
  # of `mfa` it made, in order.
  defp traced({module, _, _} = mfa, fun) do
    {:module, _} = Code.ensure_loaded(module)
    task = Task.async(fn -> receive(do: (:go -> fun.())) end)
    session = :trace.session_create(:start_reads, self(), [])
    1 = :trace.function(session, mfa, true, [:local])
    1 = :trace.process(session, task.pid, true, [:call])
    send(task.pid, :go)
    answer = Task.await(task, scaled(10_000))

    # Trace messages arrive on their own time: every one sent is in once this answer is.
    ref = :trace.delivered(session, task.pid)
    pid = task.pid
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
    :trace.session_destroy(session)
    {answer, calls(pid)}
  end

  defp calls(pid) do
    receive do
      {:trace, ^pid, :call, {_, _, args}} -> [args | calls(pid)]
    after
      0 -> []
    end
  end

  defp init(c) do
    opts = [dir: c.dir, hosts: %{}, copies: self(), on_late_end: fn _ -> :ok end]
    {{:ok, s, _}, calls} = traced({Copies, :sweep_fetch, 1}, fn -> Jobs.init(opts) end)
    {s.marks, List.flatten(calls)}
  end

  test "rows in every state give the marks and the swept worktrees the rule names", c do
    own = for s <- @states, do: Path.join(c.dir, "wt-" <> s)
    shared = Path.join(c.dir, "wt-shared")
    missing = Path.join(c.dir, "wt-missing")
    for wt <- [shared | own], do: File.mkdir_p!(Path.join(wt, ".caf-fetch-1/x"))

    for {state, wt} <- Enum.zip(@states, own),
        late <- [nil, "owed", "told"],
        {kind, worktree} <- [own: wt, shared: shared, missing: missing, none: nil],
        do: :ok = Table.put(c.db, row("#{state}-#{late}-#{kind}", state, late, worktree))

    # The rule as the start applied it when it read every row.
    rows = Table.all(c.db)
    assert length(rows) == 9 * 3 * 4

    marks =
      for %{state: state, late: nil} = row <- rows, state in ~w(asked starting running) do
        if state == "asked",
          do: %{row | state: "interrupted", late: "owed"},
          else: %{row | late: "owed"}
      end

    ended = for r <- rows, r.state in ~w(exited timedout), is_binary(r.worktree), do: r.worktree

    {got, swept} = init(c)
    assert length(got) == 3 * 4
    assert got == marks
    assert Enum.sort(swept) == ended |> Enum.uniq() |> Enum.sort()

    left = for wt <- [shared | own], File.exists?(Path.join(wt, ".caf-fetch-1")), do: wt
    assert Enum.sort(left) == Enum.sort(own -- ended)
    refute File.exists?(missing)
  end

  test "two rows of one worktree sweep it once", c do
    wt = Path.join(c.dir, "wt")
    File.mkdir_p!(Path.join(wt, ".caf-fetch-1"))
    :ok = Table.put(c.db, row("j1", "exited", "told", wt))
    :ok = Table.put(c.db, row("j2", "timedout", nil, wt))

    assert {[], [^wt]} = init(c)
    assert File.ls!(wt) == []
  end

  defp plan(db, read) do
    {_, [[_, sql, args]]} = traced({Store, :query, 3}, fn -> read.(db) end)
    Enum.map(Store.query(db, "EXPLAIN QUERY PLAN " <> sql, args), &List.last/1)
  end

  test "each read of the start reads by its own index, and neither scans the table", c do
    assert ["SEARCH jobs USING INDEX jobs_cut" <> _ | _] = plan(c.db, &Table.cut/1)

    assert ["SEARCH jobs USING COVERING INDEX jobs_ended_worktree" <> _] =
             plan(c.db, &Table.ended_worktrees/1)
  end

  test "a file made before the indexes gains them at its next open", c do
    :ok = Table.put(c.db, row("j1", "exited", "told", "/w"))
    :ok = Table.put(c.db, row("j2", "running", nil, "/w"))
    for i <- ~w(jobs_cut jobs_ended_worktree), do: Store.query(c.db, "DROP INDEX #{i}", [])
    :ok = Exqlite.Sqlite3.close(c.db)

    {:ok, db} = Table.open(c.path)
    assert ["SEARCH jobs USING INDEX jobs_cut" <> _ | _] = plan(db, &Table.cut/1)
    assert [%{id: "j2"}] = Table.cut(db)
    assert Table.ended_worktrees(db) == ["/w"]
  end
end
