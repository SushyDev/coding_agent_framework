defmodule CodingAgentFramework.StoreTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Store, TestHost}

  @subject_wait 100

  # Store.Skip's doctest logs its skipped tick.
  @moduletag :capture_log

  doctest Store
  doctest Store.Skip
  doctest Store.Hushed
  doctest Store.Places

  @columns [:id, :host, :a]
  @schema "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, host TEXT NOT NULL, a TEXT);"

  defp path, do: Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")

  # F-327: a test closes its own connections to a file before it holds the file. One no process
  # refers to is closed when it is collected, and the close of a WAL file's last connection
  # takes the file's exclusive lock, so a hold at that moment would be refused.
  defp close(dbs), do: Enum.each(dbs, &Exqlite.Sqlite3.close/1)

  test "an older file gains the added columns, and opening again adds none twice" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    [[1]] = Store.insert(db, "t", [host: "h", a: "x"], "RETURNING id")

    added = [added: [t: ["b INTEGER", "c TEXT NOT NULL DEFAULT 'none'"]]]
    assert {:ok, _} = Store.open(path, @schema, added)
    assert {:ok, db} = Store.open(path, @schema, added)
    assert Store.select(db, "t", [:id, :b, :c], "1 = 1", []) == [%{id: 1, b: nil, c: "none"}]
  end

  test "a statement run after the columns may use them" do
    opts = [added: [t: ["r TEXT"]], then: "CREATE UNIQUE INDEX IF NOT EXISTS t_r ON t (r)"]
    {:ok, db} = Store.open(path(), @schema, opts)

    assert [[_]] =
             Store.insert(db, "t", [host: "h", r: "u"], "ON CONFLICT DO NOTHING RETURNING id")

    assert [] = Store.insert(db, "t", [host: "h", r: "u"], "ON CONFLICT DO NOTHING RETURNING id")
  end

  test "a statement for an added column runs on the open that adds it, and no other takes a lock" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    [[1]] = Store.insert(db, "t", [host: "h", a: "x"], "RETURNING id")
    opts = [added: [t: ["b TEXT"]], when_added: "UPDATE t SET b = a WHERE b IS NULL;"]

    assert {:ok, db2} = Store.open(path, @schema, opts)
    assert Store.select(db2, "t", [:b], "id = 1", []) == [%{b: "x"}]

    # The file is up to date: an open while another connection holds the write lock is not
    # held up by it, and a row the statement would change stays as it is.
    [[2]] = Store.insert(db2, "t", [host: "h", a: "y"], "RETURNING id")
    close([db, db2])
    {:ok, held} = Store.hold(path)

    try do
      assert {:ok, again} = Store.open(path, @schema, opts)
      assert Store.select(again, "t", [:b], "id = 2", []) == [%{b: nil}]
    after
      Store.let_go(held)
    end
  end

  # F-319: the columns an open adds and its `:when_added` are one transaction.
  test "an open whose statement for an added column fails adds no column, and the next one does" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    [[1]] = Store.insert(db, "t", [host: "h", a: "x"], "RETURNING id")
    added = [added: [t: ["b TEXT", "c TEXT"]]]

    assert {:refused, {:sqlite, _}} =
             Store.open(path, @schema, added ++ [when_added: "UPDATE nowhere SET b = a;"])

    assert Store.query(db, "SELECT name FROM pragma_table_info('t') ORDER BY cid", []) ==
             [["id"], ["host"], ["a"]]

    opts = added ++ [when_added: "UPDATE t SET b = a WHERE b IS NULL;"]
    assert {:ok, again} = Store.open(path, @schema, opts)
    assert Store.select(again, "t", [:b, :c], "id = 1", []) == [%{b: "x", c: nil}]
  end

  # F-1011: a later column must not run the statement of one the file has.
  test "a column's own statement runs on the open that adds that column, and never again" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    [[1]] = Store.insert(db, "t", [host: "h", a: "x"], "RETURNING id")
    b = {"b TEXT", "UPDATE t SET b = a"}
    # It reads what `b`'s statement wrote, and `d`, which comes after it in the list.
    c = {"c TEXT", "UPDATE t SET c = b || a || coalesce(d, '-')"}

    assert {:ok, db} = Store.open(path, @schema, added: [t: [b, c, "d TEXT"]])
    assert Store.select(db, "t", [:b, :c], "id = 1", []) == [%{b: "x", c: "xx-"}]

    Store.update(db, "t", 1, b: "newer", c: nil)
    e = {"e TEXT", "UPDATE t SET e = b"}
    assert {:ok, db} = Store.open(path, @schema, added: [t: [b, c, "d TEXT", e]])

    assert Store.select(db, "t", [:b, :c, :e], "id = 1", []) == [
             %{b: "newer", c: nil, e: "newer"}
           ]
  end

  test "a column's statement that fails leaves none of the columns, and the next open adds them" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    [[1]] = Store.insert(db, "t", [host: "h", a: "x"], "RETURNING id")
    b = {"b TEXT", "UPDATE t SET b = a"}

    assert {:refused, {:sqlite, _}} =
             Store.open(path, @schema, added: [t: [b, {"c TEXT", "UPDATE nowhere SET c = a"}]])

    assert Store.query(db, "SELECT name FROM pragma_table_info('t') ORDER BY cid", []) ==
             [["id"], ["host"], ["a"]]

    assert {:ok, db} = Store.open(path, @schema, added: [t: [b, "c TEXT"]])
    assert Store.select(db, "t", [:b, :c], "id = 1", []) == [%{b: "x", c: nil}]
  end

  test "a schema SQLite refuses is refused, with SQLite's reason" do
    assert {:refused, {:sqlite, _}} = Store.open(path(), "CREATE TABLE (")
  end

  test "the file is in WAL mode" do
    {:ok, db} = Store.open(path(), @schema)
    assert Store.query(db, "PRAGMA journal_mode", []) == [["wal"]]
  end

  test "rows_by_id answers the scope's rows with those ids, oldest first" do
    {:ok, db} = Store.open(path(), @schema)
    for host <- ~w(h h g h), do: Store.insert(db, "t", host: host, a: nil)

    assert [%{id: 2}, %{id: 4}] = Store.rows_by_id(db, "t", @columns, [4, 3, 2, 9], host: "h")
    assert [%{id: 3}] = Store.rows_by_id(db, "t", @columns, [3])
    assert Store.rows_by_id(db, "t", @columns, []) == []
  end

  test "update stores a term by text/1's one rule, never as inspect text" do
    {:ok, db} = Store.open(path(), @schema)
    Store.insert(db, "t", host: "h", a: "x")
    Store.update(db, "t", 1, a: :repeating)
    assert [%{a: "repeating"}] = Store.select(db, "t", @columns, "id = ?1", [1])
    Store.update(db, "t", 1, a: {:exit, 3})
    assert [%{a: ~s(["exit",3])}] = Store.select(db, "t", @columns, "id = ?1", [1])
  end

  test "convert turns the inspect text an earlier build stored into text/1's, once" do
    {:ok, db} = Store.open(path(), @schema)
    old = [":repeating", "{:sample_too_old, 31001}", "%{a: [1, nil]}", "plain", nil]
    for a <- old, do: Store.insert(db, "t", host: "h", a: a)
    Store.update(db, "t", 5, a: %{b: {:x, 1}})

    assert Store.convert(db, "t", [:a]) == 3

    assert ["repeating", ~s(["sample_too_old",31001]), ~s({"a":[1,null]}), "plain", json] =
             Enum.map(Store.select(db, "t", [:a], "1 = 1 ORDER BY id", []), & &1.a)

    assert json == ~s({"b":["x",1]})
    assert Store.convert(db, "t", [:a]) == 0
  end

  # F-130's new-2: a reader's reads table has no `id`; its problem converts by `rowid`, at the
  # reader's open.
  test "a reader's open converts the columns its meta names, in a table keyed by scope" do
    schema = "CREATE TABLE IF NOT EXISTS r (host TEXT PRIMARY KEY, problem TEXT);"
    meta = %{schema: schema, convert: [{"r", [:problem]}]}
    path = path()
    {:ok, db} = Store.open(path, schema)
    Store.upsert(db, "r", host: "h", problem: "{:unreadable, :eacces}")
    Store.upsert(db, "r", host: "g", problem: "not_json")
    {:ok, db} = CodingAgentFramework.Reader.open(meta, path)

    assert Store.select(db, "r", [:host, :problem], "1 = 1 ORDER BY host", []) == [
             %{host: "g", problem: "not_json"},
             %{host: "h", problem: ~s(["unreadable","eacces"])}
           ]
  end

  test "upsert writes a row in place of the one with its key" do
    {:ok, db} = Store.open(path(), @schema)
    Store.upsert(db, "t", id: 1, host: "h", a: "x")
    Store.upsert(db, "t", id: 1, host: "g", a: nil)
    assert Store.select(db, "t", @columns, "1 = 1", []) == [%{id: 1, host: "g", a: nil}]
  end

  test "a transaction saves what it writes and answers what its function answers" do
    {:ok, db} = Store.open(path(), @schema)
    assert :done = Store.transaction(db, fn -> Store.insert(db, "t", host: "h") && :done end)
    assert [%{id: 1}] = Store.select(db, "t", @columns, "1 = 1", [])
  end

  test "a transaction whose function raises is rolled back, and the next one runs" do
    {:ok, db} = Store.open(path(), @schema)

    assert_raise RuntimeError, "half done", fn ->
      Store.transaction(db, fn ->
        Store.insert(db, "t", host: "h")
        raise "half done"
      end)
    end

    assert Store.select(db, "t", @columns, "1 = 1", []) == []
    assert :ok = Store.transaction(db, fn -> Store.insert(db, "t", host: "g") && :ok end)
    assert [%{host: "g"}] = Store.select(db, "t", @columns, "1 = 1", [])
  end

  # F-216: a busy answer comes after the bound and no later than the bound and its slack. The
  # slack covers the last try's own run and the scheduler on a loaded host: 100 ms failed at
  # 2,168 ms with three gate runs and a live end-to-end run on one machine (F-224). Neither is
  # `Store`'s to keep, and the slack grows with the load as they do: 552 ms failed at load 120
  # on 12 cores (F-701). The load is read once, at the suite's start: 1,043 ms failed when it rose
  # from 15 to 118 on 15 cores in the suite (F-889). What `Store` keeps is `short_sleeps/1`'s.
  @slack 1_500

  # Holds `path`'s write lock from a second connection while `write` runs, and answers what
  # `write` answered or raised and how long it took, in ms by the monotonic clock.
  defp against_held(path, write) do
    {:ok, held} = Store.hold(path)

    try do
      began = System.monotonic_time(:millisecond)

      answer =
        short_sleeps(fn -> try(do: write.(), rescue: (e in Store.Busy -> {:raised, e})) end)

      {answer, System.monotonic_time(:millisecond) - began}
    after
      Store.let_go(held)
    end
  end

  defp assert_bounded(ms) do
    assert ms >= Store.busy_bound()
    assert ms <= Store.busy_bound() + TestHost.scaled(@slack)
  end

  # Runs `fun` with this process's calls to `Process.sleep/1`, `Store`'s one wait, traced, and
  # answers what `fun` answered. The sleeps are `Store`'s own promise under any load: each at
  # most 5 ms, and none asked past the deadline, so all of them sum to no more than the bound.
  defp short_sleeps(fun) do
    me = self()
    tracer = spawn_link(fn -> sleeps(me, []) end)
    :erlang.trace_pattern({Process, :sleep, 1}, true, [:local])
    :erlang.trace(me, true, [:call, {:tracer, tracer}])

    try do
      fun.()
    after
      :erlang.trace(me, false, [:call])
      # Each trace message is delivered before this one, so the tracer has them all.
      ref = :erlang.trace_delivered(me)
      receive(do: ({:trace_delivered, ^me, ^ref} -> send(tracer, {:done, me})))
      sleeps = receive(do: ({:sleeps, ^tracer, sleeps} -> sleeps))
      assert Enum.all?(sleeps, &(&1 in 1..5)), "a sleep over 5 ms: #{inspect(sleeps)}"
      assert Enum.sum(sleeps) <= Store.busy_bound(), "sleeps past the deadline"
    end
  end

  defp sleeps(traced, acc) do
    receive do
      {:trace, ^traced, :call, {Process, :sleep, [ms]}} -> sleeps(traced, [ms | acc])
      {:done, ^traced} -> send(traced, {:sleeps, self(), Enum.reverse(acc)})
    end
  end

  test "a statement against a held lock raises Busy within the bound; after the let-go it runs" do
    path = path()
    {:ok, db} = Store.open(path, @schema)

    assert {{:raised, %Store.Busy{waited: waited}}, ms} =
             against_held(path, fn -> Store.insert(db, "t", host: "h") end)

    assert_bounded(ms)
    assert waited >= Store.busy_bound() and waited <= ms
    assert [[1]] = Store.insert(db, "t", [host: "h"], "RETURNING id")
  end

  test "a transaction against a held lock raises Busy within the bound and begins nothing" do
    path = path()
    {:ok, db} = Store.open(path, @schema)

    assert {{:raised, %Store.Busy{}}, ms} =
             against_held(path, fn -> Store.transaction(db, fn -> :ran end) end)

    assert_bounded(ms)
    assert :ran = Store.transaction(db, fn -> Store.insert(db, "t", host: "h") && :ran end)
  end

  test "write and open against a held lock are refused busy within the bound, under one deadline" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    close([db])
    write = fn -> Store.write(path, @schema, &Store.insert(&1, "t", host: "h")) end
    assert {{:refused, {:sqlite, :busy}}, ms} = against_held(path, write)
    assert_bounded(ms)

    # Two columns to add: two statements that each meet the lock, and one bound for both.
    added = [added: [t: ["b TEXT", "c TEXT"]]]
    open = fn -> Store.open(path, @schema, [wait: Store.busy_bound()] ++ added) end
    assert {{:refused, {:sqlite, {:busy, ^path, waited}}}, ms} = against_held(path, open)
    assert_bounded(ms)
    assert waited >= Store.busy_bound() and waited <= ms

    assert {:ok, []} = write.()
    assert {:ok, _} = open.()
  end

  # F-267: a reader of a WAL file reads the last commit while a writer holds the write lock.
  test "a read-only read against a held write lock answers at once, the last commit" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    Store.insert(db, "t", host: "h")
    close([db])
    read = &Store.query(&1, "SELECT host FROM t", [])

    assert {{:ok, [["h"]]}, ms} =
             against_held(path, fn -> Store.read_only(path, "t", [], read) end)

    assert ms < Store.busy_bound()

    snapshot = fn -> Store.snapshot(path, fn db, _tables -> read.(db) end) end
    assert {{:ok, [["h"]]}, ms} = against_held(path, snapshot)
    assert ms < Store.busy_bound()
  end

  # Only a lock that shuts readers out, such as an exclusive one on a file not in WAL, makes a
  # reader wait; it is refused busy within the bound.
  test "a read-only read against an exclusive lock is refused busy within the bound" do
    path = path()
    {:ok, writer} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(writer, "CREATE TABLE t (host TEXT)")
    :ok = Exqlite.Sqlite3.execute(writer, "BEGIN EXCLUSIVE")

    try do
      began = System.monotonic_time(:millisecond)
      read = &Store.query(&1, "SELECT host FROM t", [])

      assert {:refused, {:sqlite, :busy}} =
               short_sleeps(fn -> Store.read_only(path, "t", [], read) end)

      assert_bounded(System.monotonic_time(:millisecond) - began)
    after
      Exqlite.Sqlite3.close(writer)
    end
  end

  test "a write waits while the lock is held and runs once it is let go, before the bound" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    began = System.monotonic_time(:millisecond)
    hold_for(path, 200)
    assert [[1]] = Store.insert(db, "t", [host: "h"], "RETURNING id")
    ms = System.monotonic_time(:millisecond) - began
    assert_receive :let_go
    assert ms >= 200 and ms < Store.busy_bound()
  end

  # Another process holds `path` until a timer's message comes to it, `ms` from now; then this
  # process gets `:let_go`.
  defp hold_for(path, ms) do
    me = self()

    holder =
      spawn_link(fn ->
        {:ok, held} = Store.hold(path)
        send(me, :held)
        receive(do: (:let_go -> Store.let_go(held)))
        send(me, :let_go)
      end)

    assert_receive :held
    Process.send_after(holder, :let_go, ms)
  end

  # F-855: what a part does in its `init`, with a bound of the test's own.
  defmodule Part do
    use GenServer

    @impl true
    def init({path, schema, opts}) do
      case Store.open(path, schema, opts) do
        {:ok, db} -> {:ok, db}
        {:refused, reason} -> {:stop, reason}
      end
    end
  end

  test "an open's finish waits past the busy bound, runs to its end once, and is logged" do
    path = path()
    {:ok, db} = Store.open(path, @schema)
    close([db])
    hold_for(path, 3_000)
    finish = &Store.insert(&1, "t", host: "h")

    log =
      capture_log(fn ->
        assert {:ok, db} = Store.open(path, @schema, finish: finish)
        assert_receive :let_go, TestHost.scaled(5_000)
        assert [%{host: "h"}] = Store.select(db, "t", [:host], "1 = 1", [])
      end)

    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ path))
    assert line =~ ~r/a start waited \d{4,} ms for /
  end

  test "a part whose store is held past its bound stops, its reason the file and the wait" do
    path = path()
    {:ok, held} = Store.hold(path)

    try do
      assert {:error, {:sqlite, {:busy, ^path, ms}}} =
               GenServer.start(Part, {path, @schema, wait: @subject_wait})

      assert ms in @subject_wait..(@subject_wait + TestHost.scaled(@slack))
    after
      Store.let_go(held)
    end

    assert {:ok, part} = GenServer.start(Part, {path, @schema, wait: @subject_wait})
    GenServer.stop(part)
  end

  # F-327: a hold refused on a file no other test touches was the test's own connection, closed
  # when it was collected; with its connections kept, a first hold always gets the lock.
  # An empty file, as a home's lock is, 200 times; then a WAL file with a row and its writer's
  # connection open, as the reader's test has. Each WAL file's open and write wait on the disk.
  test "a first hold on a fresh file gets the lock every time, and a second is refused at once" do
    for _ <- 1..200, do: assert_first_hold(path(), [])

    for _ <- 1..10 do
      path = path()
      {:ok, db} = Store.open(path, @schema)
      Store.insert(db, "t", host: "h")
      assert_first_hold(path, [db])
    end
  end

  defp assert_first_hold(path, dbs) do
    assert {:ok, held} = Store.hold(path)

    try do
      began = System.monotonic_time(:millisecond)
      assert Store.hold(path) == {:refused, :held}
      assert System.monotonic_time(:millisecond) - began < Store.busy_bound()
    after
      Store.let_go(held)
    end

    close(dbs)
  end

  # F-944: more ids than SQLite binds in one statement.
  test "in_parts reads more ids than one statement can bind" do
    {:ok, db} = Store.open(path(), @schema)
    [[id]] = Store.insert(db, "t", [host: "h"], "RETURNING id")
    read = &Store.rows_by_id(db, "t", [:id, :host], &1)
    ids = Enum.to_list(id..(id + 40_000))
    assert_raise MatchError, ~r/32766/, fn -> read.(ids) end
    assert Store.in_parts(ids, read) == [%{id: id, host: "h"}]
    assert Store.in_parts([], fn _ -> flunk("nothing to read") end) == []
  end

  test "load fills a newer field and names a field it does not know; bad bytes load fresh" do
    fresh = %{a: 0, b: []}
    assert Store.load(:erlang.term_to_binary(%{a: 1}), fresh) == {%{a: 1, b: []}, []}
    assert Store.load(:erlang.term_to_binary([1]), fresh) == {fresh, [:not_a_map]}
    assert Store.load("not a term", fresh) == {fresh, [:unreadable]}
    assert Store.load(nil, fresh) == {fresh, [:unreadable]}
  end

  # F-978: a release that is gone back to reads what the later one stored.
  test "a name this VM never saw costs its own field alone, as a key and as a value" do
    fresh = %{a: 0, b: []}
    {bytes, name} = TestHost.unseen(%{a: 1, b: [2], later: 3}, :later)
    assert {%{a: 1, b: [2]}, [{:unknown_fields, [field]}]} = Store.load(bytes, fresh)
    assert Atom.to_string(field) == name

    {bytes, name} = TestHost.unseen(%{a: 1, b: :later}, :later)
    assert {%{a: 1, b: value}, []} = Store.load(bytes, fresh)
    assert Atom.to_string(value) == name
  end
end
