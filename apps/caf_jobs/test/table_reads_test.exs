defmodule CodingAgentFramework.Jobs.TableReadsTest do
  # What `Jobs` reads and sweeps at its start (F-868), and reads at each settle and for a run
  # `alone` (F-869), checked against the rule stated over every row. `init/1` runs in a process of the test's own, so its answer can be read before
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
    session = :trace.session_create(:table_reads, self(), [])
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

  # F-978: a release that is gone back to fetches against the record a later build kept.
  test "a record with a name this VM never saw is read" do
    {bytes, _name} = unseen(%{"a.ex" => %{size: 3, later: 1}}, :later)
    assert {:ok, %{"a.ex" => %{size: 3}}} = Table.record(Base.encode64(bytes))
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

  test "of_run/2 is the rows a walk finds, in its order, by jobs_run", c do
    # Few names, so a run has several jobs, and one job's id is another's run. Rows are written
    # again, so the table's order is not the order of their ids.
    names = for n <- 1..12, do: "r#{n}"

    for _ <- 1..150 do
      row = row(Enum.random(names), Enum.random(@states), nil, nil)
      :ok = Table.put(c.db, Map.put(row, :run, Enum.random([nil | names])))
    end

    # `all/1` reads in the table's order.
    for run <- ["none" | names] do
      assert Table.of_run(c.db, run) == Enum.filter(Table.all(c.db), &((&1.run || &1.id) == run))
    end

    assert plan(c.db, &Table.of_run(&1, "r1")) == ["SEARCH jobs USING INDEX jobs_run (<expr>=?)"]
  end

  # Every state, with every `late`, `woke`, key and clone, over two copies. The rows are then
  # written again in another order, so the table's order is not the order of their ids.
  defp every_row(db) do
    rows =
      for state <- @states,
          late <- [nil, "owed", "told", "stale"],
          woke <- [nil, "told"],
          key <- [nil, "k"],
          clone <- [nil, "c"],
          name <- ["w", "v"] do
        id = Enum.map_join([state, late, woke, key, clone, name], "-", &(&1 || "nil"))
        # One live row per key, so each has its own.
        key = key && "k-" <> id
        Map.merge(row(id, state, late, "/w"), %{woke: woke, key: key, clone: clone, name: name})
      end

    # One commit: a commit for each row is slow on a loaded host.
    Store.transaction(db, fn ->
      for r <- rows ++ Enum.take_every(rows, 3), do: :ok = Table.put(db, r)
    end)

    all = Table.all(db)
    assert length(all) == 9 * 4 * 2 * 2 * 2 * 2
    refute Enum.map(all, & &1.id) == Enum.map(rows, & &1.id)
    all
  end

  test "each read of a settle answers what the rule over every row does, in its order", c do
    all = every_row(c.db)
    ended = ~w(exited timedout canceled lost refused interrupted)

    owed = for %{late: "owed"} = r <- all, do: r
    assert Enum.uniq(for r <- owed, do: r.state) |> Enum.sort() == Enum.sort(@states)
    assert Table.owed(c.db) == owed

    unwoken = for %{key: k, woke: nil} = r <- all, is_binary(k), r.state in ended, do: r.id
    assert length(unwoken) == 6 * 4 * 2 * 2
    assert Table.unwoken(c.db) == unwoken

    assert Table.cloned(c.db) == for(%{clone: "c"} = r <- all, do: r)
  end

  test "the open row beside another is the one the rule over every row finds", c do
    all = every_row(c.db)

    beside = fn row ->
      Enum.find_value(all, fn r ->
        same = {r.host, r.project, r.name} == {row.host, row.project, row.name}
        if same and r.state in ~w(asked starting running) and r.id != row.id, do: r.id
      end)
    end

    # The first open row of each copy is beside every other one, and has the second beside it.
    for r <- all, do: assert(Table.open_beside(c.db, r) == beside.(r))
    assert all |> Enum.map(beside) |> Enum.uniq() |> length() == 4

    for {field, value} <- [host: "other", project: "other", name: "other"],
        do: assert(Table.open_beside(c.db, Map.put(hd(all), field, value)) == nil)
  end

  test "a row that names its copy is beside the rows of that copy alone", c do
    named = &Map.merge(row(&1, "running", nil, "/w"), %{copy: &2})
    rows = [named.("j1", nil), named.("j2", "+copy-1"), named.("j3", "+copy-2")]
    for r <- rows, do: Table.put(c.db, r)
    assert Enum.map(rows, &Table.open_beside(c.db, &1)) == [nil, nil, nil]

    # The same copy, whatever the worktree's name; and a copy named as an older row's worktree.
    assert Table.open_beside(c.db, %{named.("j4", "+copy-1") | name: "v"}) == "j2"
    assert Table.open_beside(c.db, %{named.("j4", "w") | name: "v"}) == "j1"
  end

  test "each read of a settle reads by its own index, and none sorts or scans the table", c do
    row = row("j1", "asked", nil, "/w")

    for {index, read} <- [
          jobs_owed: &Table.owed/1,
          jobs_unwoken: &Table.unwoken/1,
          jobs_open_in_copy: &Table.open_beside(&1, row)
        ] do
      assert [step] = plan(c.db, read)
      assert step =~ ~r/^SEARCH jobs USING (COVERING )?INDEX #{index} /
    end

    # A clone's name is compared with nothing, so its few rows are sorted.
    assert [step | _] = plan(c.db, &Table.cloned/1)
    assert step =~ "jobs USING INDEX jobs_cloned"
  end

  test "a settle never reads every row", c do
    test = self()
    copies = start_supervised!({Copies, dir: Path.join(c.dir, "copies"), programs: programs()})
    opts = [dir: c.dir, hosts: %{}, copies: copies, on_late_end: &tell(test, &1)]
    :ok = Table.put(c.db, row("j1", "exited", "owed", "/w"))
    jobs = start_supervised!({Jobs, opts ++ [interval: 600_000]})
    assert_receive {:late, %{job: "j1"}}, scaled(5_000)
    settled(jobs)

    session = :trace.session_create(:settle, self(), [])
    1 = :trace.function(session, {Table, :all, 1}, true, [:local])
    1 = :trace.function(session, {Table, :owed, 1}, true, [:local])
    1 = :trace.process(session, jobs, true, [:call])
    Jobs.cue(jobs, %{topic: :host})
    settled(jobs)
    ref = :trace.delivered(session, jobs)
    assert_receive {:trace_delivered, ^jobs, ^ref}, scaled(5_000)
    :trace.session_destroy(session)

    # Once by `Jobs`, and once for its host work.
    assert_received {:trace, ^jobs, :call, {Table, :owed, _}}
    assert_received {:trace, ^jobs, :call, {Table, :owed, _}}
    refute_received {:trace, ^jobs, :call, {Table, :all, _}}
  end

  defp tell(test, late) do
    send(test, {:late, late})
    :ok
  end

  # No host work of `Jobs` runs or is queued.
  defp settled(jobs) do
    idle = fn ->
      case state_of(jobs) do
        %{work: nil, queued: []} -> {:ok, :idle}
        s -> {:busy, s.work}
      end
    end

    assert {:ok, :idle} = await(idle, scaled(5_000))
  end

  # F-923's new-6: a write that removed the row in its way would lose a live job with no word.
  test "a second live row of a key is refused by the store, and the first one stays", c do
    row = %{host: "h", project: "p", name: "w", key: "k"}
    :ok = Table.put(c.db, Map.merge(row, %{id: "k1", state: "running", reason: "first"}))
    second = Map.merge(row, %{id: "k2", state: "asked"})

    assert {:badmatch, {:error, "UNIQUE" <> _}} = catch_error(Table.put(c.db, second))
    assert %{id: "k1", reason: "first"} = Table.live_key(c.db, "k")
    assert Table.get(c.db, "k2") == nil

    :ok = Table.put(c.db, Map.merge(row, %{id: "k1", state: "exited"}))
    assert :ok = Table.put(c.db, second)
    assert %{state: "exited", reason: nil} = Table.get(c.db, "k1")
  end

  test "a write names every column, and a row written again is the last one read", c do
    names =
      for [name] <- Store.query(c.db, "SELECT name FROM pragma_table_info('jobs')", []), do: name

    row = %{host: "h", project: "p", name: "w", state: "running", run: "last"}
    for id <- ~w(l1 l2 l3), do: :ok = Table.put(c.db, Map.put(row, :id, id))
    assert ~w(l1 l2 l3) = for(r <- Table.of_run(c.db, "last"), do: r.id)

    :ok = Table.put(c.db, Map.put(row, :id, "l1"))
    assert [_, _, %{id: "l1"} = read] = Table.of_run(c.db, "last")
    assert read |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort() == Enum.sort(names)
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
