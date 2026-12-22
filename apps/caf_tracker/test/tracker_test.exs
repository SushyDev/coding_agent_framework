defmodule CodingAgentFramework.TrackerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.{Registry, Store, TestHost, Tracker}
  alias CodingAgentFramework.Registry.Table
  alias CodingAgentFramework.Tracker.{Fold, TableSource}
  alias Exqlite.Sqlite3

  doctest Tracker
  doctest Fold

  # Two accounts written in one file, and one never read, which stays :unread.
  @written [{"h", "a"}, {"h", "b"}]
  @scopes @written ++ [{"h", "never"}]

  defp clock do
    ref = :atomics.new(1, [])
    {ref, fn -> :atomics.get(ref, 1) end}
  end

  defp sources(db),
    do: for({h, a} <- @scopes, do: {TableSource, table: Table, db: db, host: h, account: a})

  defp start(db, clock, notify \\ fn _ -> :ok end) do
    {:ok, t} =
      Tracker.start_link(sources: sources(db), clock: clock, notify: notify, timer: false)

    t
  end

  # The writer's step, as `Registry` takes it: one transaction, then a cue naming the ids.
  defp write(db, {h, a}, changes, at) do
    {:ok, %{ids: ids, first: first}} =
      Table.write(db, h, a, changes, %{read_at: at, files: 0, problems: 0})

    if ids != [] or first, do: [%{topic: "registry:#{h}:#{a}", ids: ids}], else: []
  end

  # A row no writer of ours writes: wrong types, bytes that are not text, broken JSON.
  defp malformed(db, {h, a}, n) do
    sql = """
    INSERT INTO registry_sessions (host, account, file, pid, session_id, name, updated_at, extra,
      alive, written_at) VALUES (?1, ?2, ?3, 'seven', 7, X'00ff', 'yesterday', 'not json', 'zzz', 0)
    ON CONFLICT (host, account, file) DO UPDATE SET pid = excluded.pid RETURNING id
    """

    {:ok, stmt} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(stmt, [h, a, "m#{n}.json"])
    {:ok, [[id]]} = Sqlite3.fetch_all(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    [%{topic: "registry:#{h}:#{a}", ids: [id]}]
  end

  # The fold of the tables' current rows, read in full.
  defp reference(db, now) do
    sources(db)
    |> Enum.reduce(Fold.new(), fn {mod, opts}, fold ->
      d = mod.describe(opts)
      {:ok, source} = mod.open(opts)
      fold = Fold.source(fold, d.topic, d.scope, d.kind)
      {fold, _} = Fold.read(fold, d.topic, :all, mod.read(source, :all))
      fold
    end)
    |> Fold.view(now)
  end

  defp row do
    fixed_map(%{
      pid: one_of([constant(nil), integer(1..99)]),
      session_id: string(:alphanumeric, max_length: 6),
      name: one_of([constant(nil), string(:printable, max_length: 6)]),
      status: member_of([nil, "busy", "idle"]),
      updated_at: one_of([constant(nil), integer(0..100)]),
      alive: member_of([:live, :replaced, :gone, :unknown]),
      problem: member_of([nil, "not_json"])
    })
  end

  defp event do
    one_of([
      tuple(
        {constant(:write), member_of(@written),
         list_of(tuple({integer(1..5), one_of([constant(:delete), row()])}), max_length: 4)}
      ),
      tuple({constant(:malformed), member_of(@written), integer(1..3)}),
      tuple({constant(:deliver), integer(0..30), boolean()}),
      tuple(
        {constant(:bogus),
         one_of([
           map(list_of(integer(1..60), max_length: 4), &%{topic: "registry:h:a", ids: &1}),
           constant(%{topic: "registry:h:b", ids: ["x"]}),
           constant(%{topic: "registry:h:b"}),
           constant(%{topic: "elsewhere", ids: [1]}),
           constant(:junk)
         ])}
      ),
      constant(:restart_tracker),
      constant(:restart_writer),
      tuple({constant(:tick), integer(0..2_000)})
    ])
  end

  defp step({:write, scope, changes}, s) do
    changes =
      for {n, change} <- changes,
          do: if(change == :delete, do: {:delete, "#{n}.json"}, else: {:put, "#{n}.json", change})

    %{s | cues: s.cues ++ write(s.db, scope, changes, s.now.())}
  end

  defp step({:malformed, scope, n}, s), do: %{s | cues: s.cues ++ malformed(s.db, scope, n)}
  defp step({:deliver, _, _}, %{cues: []} = s), do: s

  defp step({:deliver, i, keep}, s) do
    cue = Enum.at(s.cues, rem(i, length(s.cues)))
    Tracker.cue(s.tracker, cue)
    if keep, do: s, else: %{s | cues: List.delete(s.cues, cue)}
  end

  defp step({:bogus, cue}, s) do
    :ok = Tracker.cue(s.tracker, cue)
    s
  end

  # Cues sent to a stopped Tracker are lost; the new one reads every table in full.
  defp step(:restart_tracker, s) do
    GenServer.stop(s.tracker)
    %{s | tracker: start(s.path, s.now), cues: []}
  end

  defp step(:restart_writer, s) do
    :ok = Sqlite3.close(s.db)
    {:ok, db} = Table.open(s.path)
    assert Table.last_read(db, "h", "never") == :unread
    %{s | db: db}
  end

  defp step({:tick, ms}, s), do: :atomics.add(s.clock, 1, ms) && s

  describe "state rules, over generated event sequences" do
    property "whatever the order of cues, the Tracker's answer is the fold of the tables' rows" do
      check all(events <- list_of(event(), max_length: 30), max_runs: 40) do
        path = Path.join(TestHost.test_dir(), "t.db")
        {:ok, db} = Table.open(path)
        {ref, now} = clock()
        s = %{db: db, path: path, clock: ref, now: now, tracker: start(path, now), cues: []}
        s = Enum.reduce(events, s, &step/2)

        # Every write's cue arrives at last, in reverse order.
        Enum.each(Enum.reverse(s.cues), &Tracker.cue(s.tracker, &1))
        assert {:ok, view} = Tracker.view(s.tracker)
        assert view == reference(path, now.())
        assert view[{"h", "never"}].age == :unread
        GenServer.stop(s.tracker)
      end
    end

    property "a view gets at most one cue a second per topic, and every change reaches one" do
      check all(
              steps <-
                list_of(tuple({integer(0..700), member_of(@written), integer(1..5)}),
                  max_length: 15
                ),
              max_runs: 25
            ) do
        path = Path.join(TestHost.test_dir(), "t.db")
        {:ok, db} = Table.open(path)
        {ref, now} = clock()
        me = self()
        t = start(path, now, &send(me, {:view, now.(), &1}))

        written =
          for {ms, scope, n} <- steps, reduce: MapSet.new() do
            acc ->
              :atomics.add(ref, 1, ms)
              [cue] = write(db, scope, [{:put, "#{n}.json", %{session_id: "s#{n}"}}], now.())
              Tracker.cue(t, cue)
              :ok = Tracker.flush(t)
              Enum.reduce(cue.ids, acc, &MapSet.put(&2, {cue.topic, &1}))
          end

        :atomics.add(ref, 1, 1_000)
        :ok = Tracker.flush(t)
        cues = collect([])

        for {_, times} <- Enum.group_by(cues, &elem(&1, 1).topic, &elem(&1, 0)) do
          assert times
                 |> Enum.chunk_every(2, 1, :discard)
                 |> Enum.all?(fn [a, b] -> b - a >= 1_000 end)
        end

        changed = for {_, cue} <- cues, key <- cue.changed, into: MapSet.new(), do: key
        assert MapSet.subset?(written, changed)
        GenServer.stop(t)
      end
    end

    property "the fold is total: a row of any shape folds, and never changes another's entry" do
      check all(good <- list_of(row(), max_length: 4), bad <- list_of(term(), max_length: 4)) do
        good = good |> Enum.with_index(1) |> Enum.map(fn {row, i} -> Map.put(row, :id, i) end)
        bad = Enum.map(bad, &if(is_map(&1), do: Map.put(&1, :id, {:bad, &1}), else: &1))
        alone = fold_view(good)
        both = fold_view(good ++ bad)

        assert length(both.sessions) > length(alone.sessions) or bad == []
        for entry <- alone.sessions, do: assert(entry in both.sessions)
      end
    end
  end

  defp fold_view(rows) do
    fold = Fold.source(Fold.new(), "t", {"h", "a"}, :sessions)
    {fold, _} = Fold.read(fold, "t", :all, {:ok, %{read_at: nil, rows: rows}})
    Fold.view(fold, 0)[{"h", "a"}]
  end

  defp collect(acc) do
    receive do
      {:view, at, cue} -> collect([{at, cue} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a Registry's reads reach a view; restarts of both and a second instance change nothing" do
    {_, now} = clock()
    me = self()

    [one, two] =
      for n <- [1, 2] do
        dir = TestHost.test_dir()
        File.mkdir_p!(Path.join(dir, "sessions"))
        File.write!(Path.join(dir, "sessions/7.json"), ~s({"pid": 7, "sessionId": "s#{n}"}))
        db = Path.join(dir, "r.db")
        src = [{TableSource, table: Table, db: db, host: "test", account: "a"}]

        reg = [
          programs: TestHost.programs(),
          host: TestHost.host(),
          accounts: %{"a" => dir},
          db: db,
          notify: &send(me, {:reg, n, &1})
        ]

        {:ok, t} = Tracker.start_link(sources: src, clock: now, notify: &send(me, {:view, n, &1}))
        {:ok, r} = Registry.start_link(reg)
        %{n: n, src: src, reg: reg, tracker: t, registry: r}
      end

    assert {:ok, %{{"test", "a"} => %{age: :unread, sessions: []}}} = Tracker.view(one.tracker)
    {:ok, _} = Registry.read(one.registry)
    assert_receive {:reg, 1, cue}
    Tracker.cue(one.tracker, cue)
    assert_receive {:view, 1, %{topic: "tracker:test:a", changed: [_, _]}}
    {:ok, view} = Tracker.view(one.tracker)
    assert [%{session_id: "s1", pid: 7, problems: []}] = view[{"test", "a"}].sessions

    # The second instance has read nothing, and heard nothing.
    assert {:ok, %{{"test", "a"} => %{age: :unread}}} = Tracker.view(two.tracker)
    refute_received {:view, 2, _}

    GenServer.stop(one.registry)
    {:ok, _} = Registry.start_link(one.reg)
    GenServer.stop(one.tracker)
    {:ok, again} = Tracker.start_link(sources: one.src, clock: now)
    assert Tracker.view(again) == {:ok, view}
  end

  test "freshness: a source unread or past the bound is named; one that cannot open is shown" do
    dir = TestHost.test_dir()
    db = Path.join(dir, "r.db")
    {ref, now} = clock()
    src = {TableSource, table: Table, db: db, host: "h", account: "a"}

    broken =
      {TableSource, table: Table, db: Path.join(dir, "no/such/dir/r.db"), host: "h", account: "x"}

    {:ok, t} = Tracker.start_link(sources: [src, broken], clock: now)

    assert {:ok, [{"registry:h:a", :unread}, {"registry:h:x", :unread}]} =
             Tracker.behind(t, 1_000)

    {:ok, w} = Table.open(db)
    write(w, {"h", "a"}, [], 0)
    :atomics.put(ref, 1, 500)
    assert {:ok, [{"registry:h:x", :unread}]} = Tracker.behind(t, 1_000)
    {:ok, view} = Tracker.view(t)

    assert %{age: 500, sources: %{"registry:h:a" => %{status: :read, age: 500}}} =
             view[{"h", "a"}]

    assert %{problem: {:refused, {:sqlite, _}}} = view[{"h", "x"}].sources["registry:h:x"]

    :atomics.put(ref, 1, 2_500)
    assert {:ok, [{"registry:h:a", 2_500}, {"registry:h:x", :unread}]} = Tracker.behind(t, 1_000)
  end

  # F-712: a quiet table's `read_at` is its last change, so an idle account read fine showed as
  # stale forever. The reader's read marks age its source from its last read instead. The test
  # hands the Tracker each mark itself, so a later call is ordered after it.
  test "an idle quiet source is not stale while its reader reads; one that stops is" do
    dir = TestHost.test_dir()
    File.mkdir_p!(Path.join(dir, "sessions"))
    File.write!(Path.join(dir, "sessions/7.json"), ~s({"pid": 7, "sessionId": "s"}))
    db = Path.join(dir, "r.db")
    me = self()

    reg = [
      programs: TestHost.programs(),
      host: TestHost.host(),
      accounts: %{"a" => dir},
      db: db,
      read_mark: &send(me, {:mark, &1})
    ]

    # The last change was two minutes ago: one read, then its reads row set back.
    {:ok, r} = Registry.start_link(reg)
    {:ok, %{ids: [_]}} = Registry.read(r)
    GenServer.stop(r)
    {:ok, w} = Table.open(db)
    Store.query(w, "UPDATE registry_reads SET read_at = read_at - 120000", [])
    assert_receive {:mark, %{topic: "registry:test:a"}}

    {ref, _} = clock()
    now = fn -> System.os_time(:millisecond) + :atomics.get(ref, 1) end
    src = [{TableSource, table: Table, db: db, host: "test", account: "a"}]
    {:ok, t} = Tracker.start_link(sources: src, clock: now)
    assert {:ok, [{"registry:test:a", age}]} = Tracker.behind(t, 60_000)
    assert age >= 120_000

    # An idle read writes nothing, and its mark makes the source fresh.
    {:ok, r} = Registry.start_link(reg)
    version = Store.query(w, "PRAGMA data_version", [])
    assert {:ok, %{ids: []}} = Registry.read(r)
    assert Store.query(w, "PRAGMA data_version", []) == version
    assert_receive {:mark, %{topic: "registry:test:a", read_at: at} = mark}
    Tracker.read_mark(t, mark)
    assert {:ok, []} = Tracker.behind(t, 60_000)
    {:ok, view} = Tracker.view(t)
    assert %{age: age, read_at: old} = view[{"test", "a"}].sources["registry:test:a"]
    assert age < 60_000 and old < at - 100_000

    # The reader stops: no mark comes, and past the bound the source is stale again.
    GenServer.stop(r)
    :atomics.put(ref, 1, 61_000)
    assert {:ok, [{"registry:test:a", age}]} = Tracker.behind(t, 60_000)
    assert age > 60_000
  end

  # F-299's stand-in for a large writer's table: its rows in memory, read by id or whole.
  defmodule Memory do
    @moduledoc false
    @behaviour CodingAgentFramework.Tracker.Source

    @impl true
    def open(opts), do: {:ok, Map.new(Keyword.fetch!(opts, :rows), &{&1.id, &1})}

    @impl true
    def describe(opts), do: %{topic: opts[:topic], scope: {"h", "agents"}, kind: opts[:kind]}

    @impl true
    def read(rows, :all), do: {:ok, %{read_at: 1, rows: Map.values(rows)}}
    def read(rows, ids), do: {:ok, %{read_at: 1, rows: Enum.flat_map(ids, &List.wrap(rows[&1]))}}
  end

  @events 5_000

  defp large do
    pad = String.duplicate("x", 100)
    agent = %{id: 1, host: "h", name: "main", kind: "main", parent: nil, project: "app"}
    agent = Map.merge(agent, %{account: "a", status: "running", session_id: "s1"})

    events =
      for i <- 1..@events,
          do: %{id: i, session_id: "s1", account: "a", event: "Stop", written_at: i, pad: pad}

    {:ok, t} =
      Tracker.start_link(
        timer: false,
        clock: fn -> 10 end,
        sources: [
          {Memory, topic: "sessions:h", kind: :agents, rows: [agent]},
          {Memory, topic: "intake:h:a", kind: :events, rows: events}
        ]
      )

    t
  end

  defp reductions, do: elem(Process.info(self(), :reductions), 1)

  # Rows a test changes as a writer would, and reads that fail while it says so: answered
  # unknown, as a reads row's failure is, or raised, as a busy store raises.
  defmodule Flaky do
    @moduledoc false
    @behaviour CodingAgentFramework.Tracker.Source

    @impl true
    def open(opts), do: {:ok, Keyword.fetch!(opts, :table)}

    @impl true
    def describe(opts), do: %{topic: opts[:topic], scope: {"h", "agents"}, kind: :agents}

    @impl true
    def read(table, ids) do
      case Agent.get(table, & &1) do
        %{fail: :unknown} -> {:unknown, :store_busy}
        %{fail: :raise} -> raise "database is busy"
        %{rows: rows} when ids == :all -> {:ok, %{read_at: 1, rows: Map.values(rows)}}
        %{rows: rows} -> {:ok, %{read_at: 1, rows: Enum.flat_map(ids, &List.wrap(rows[&1]))}}
      end
    end
  end

  defp agent(id, status),
    do: %{
      id: id,
      host: "h",
      name: "d#{id}",
      kind: "main",
      parent: nil,
      project: "app",
      account: "a",
      session_id: nil,
      status: status
    }

  defp flaky(rows) do
    {:ok, table} = Agent.start_link(fn -> %{fail: nil, rows: Map.new(rows, &{&1.id, &1})} end)

    {:ok, t} =
      Tracker.start_link(
        timer: false,
        clock: fn -> 10 end,
        sources: [{Flaky, topic: "sessions:h", table: table}]
      )

    {table, t}
  end

  # Each row's status as the view holds it, whether the source shows a problem, and the tree's
  # owing sources.
  defp seen(t) do
    {:ok, view} = Tracker.view(t)
    {:ok, tree} = Tracker.agents(t)
    part = view[{"h", "agents"}]
    statuses = Map.new(part.agents, &{&1.row.name, &1.row.status})
    {statuses, part.sources["sessions:h"].problem != nil, tree.owing}
  end

  defp write(table, fail, rows),
    do:
      Agent.update(
        table,
        &%{&1 | fail: fail, rows: Map.merge(&1.rows, Map.new(rows, fn r -> {r.id, r} end))}
      )

  for fail <- [:unknown, :raise] do
    test "a cue whose read failed (#{fail}) is read again with the next cue (F-766)" do
      {table, t} = flaky([agent(1, "starting")])
      assert seen(t) == {%{"d1" => "starting"}, false, []}

      # The start is confirmed while the store is busy: the cue of its row meets a failed read.
      # The row is owed, the source shows its problem, and one line says so.
      write(table, unquote(fail), [agent(1, "running")])

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          Tracker.cue(t, %{topic: "sessions:h", ids: [1]})
          assert seen(t) == {%{"d1" => "starting"}, true, ["sessions:h"]}
        end)

      assert log =~ "tracker: a read of sessions:h failed, 1 ids ([1]) owed"

      # A view's own read answers, but owes nothing read: the problem stays.
      write(table, nil, [])
      assert seen(t) == {%{"d1" => "starting"}, true, ["sessions:h"]}

      # Another row's cue reads the owed one too: it reads running, and nothing is owed.
      write(table, nil, [agent(2, "starting")])
      Tracker.cue(t, %{topic: "sessions:h", ids: [2]})
      assert seen(t) == {%{"d1" => "running", "d2" => "starting"}, false, []}
    end
  end

  test "a cue of every row whose read failed owes every row (F-766)" do
    {table, t} = flaky([agent(1, "starting"), agent(2, "starting")])

    write(table, :unknown, [agent(1, "running"), agent(2, "running")])

    ExUnit.CaptureLog.capture_log(fn ->
      Tracker.cue(t, %{topic: "sessions:h"})
      assert seen(t) == {%{"d1" => "starting", "d2" => "starting"}, true, ["sessions:h"]}
    end)

    write(table, nil, [])
    Tracker.cue(t, %{topic: "sessions:h", ids: [1]})
    assert seen(t) == {%{"d1" => "running", "d2" => "running"}, false, []}
  end

  test "a cue of one row of a large source compares that row, not all of them (F-299)" do
    rows = for i <- 1..@events, do: %{id: i, v: i}
    fold = Fold.new() |> Fold.source("t:h", {"h", "a"}, :events)
    {fold, _} = Fold.read(fold, "t:h", :all, {:ok, %{read_at: 1, rows: rows}})

    before = reductions()
    {_, changed} = Fold.read(fold, "t:h", [7], {:ok, %{read_at: 2, rows: [%{id: 7, v: 0}]}})
    # Comparing every row costs some reductions per row; one row costs a few hundred in all.
    assert reductions() - before < @events
    assert changed == [{"t:h", 7}]
  end

  test "a view of some parts builds and copies only those kinds, each as the whole view has it" do
    t = large()
    {:ok, whole} = Tracker.view(t)
    {:ok, part} = Tracker.view(t, parts: [:agents])

    assert Enum.sort(Map.keys(part[{"h", "agents"}])) == [:age, :agents, :sources]
    assert part[{"h", "agents"}].agents == whole[{"h", "agents"}].agents
    assert part[{"h", "agents"}].sources == whole[{"h", "agents"}].sources
    assert length(whole[{"h", "agents"}].events) == @events
  end

  test "the tree is folded in the Tracker: its answer reaches the caller, never the view" do
    t = large()
    {:ok, whole} = Tracker.view(t)
    :erlang.trace(t, true, [:send])
    assert {:ok, tree} = Tracker.agents(t, all: true)
    :erlang.trace(t, false, [:send])
    ref = :erlang.trace_delivered(t)
    assert_receive {:trace_delivered, ^t, ^ref}
    assert tree == CodingAgentFramework.Tracker.Tree.agents(whole, all: true)

    # All the Tracker sent during the call: its reply (to the call's alias, not this pid), a
    # fraction of the events' rows.
    sent =
      Stream.repeatedly(fn ->
        receive do
          {:trace, ^t, :send, msg, _to} -> :erts_debug.flat_size(msg)
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)

    assert sent != [] and Enum.sum(sent) < :erts_debug.flat_size(whole) / 10
  end
end
