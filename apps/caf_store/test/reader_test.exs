defmodule CodingAgentFramework.ReaderTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Reader, Store, TestHost}

  doctest Reader

  # A reader's table with a scope of two columns, a reads row that can record a failure, and a
  # view that marks each row, as `TmuxSampler.Table` and `Usage.Table` are.
  @meta %{
    schema: """
    CREATE TABLE IF NOT EXISTS r (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
      account TEXT NOT NULL, file TEXT NOT NULL, v TEXT, written_at INTEGER NOT NULL,
      UNIQUE (host, account, file));
    CREATE TABLE IF NOT EXISTS r_reads (host TEXT NOT NULL, account TEXT NOT NULL,
      read_at INTEGER, failed_at INTEGER, problem TEXT, PRIMARY KEY (host, account));
    """,
    table: "r",
    reads: "r_reads",
    scope: [:host, :account],
    key: :file,
    data: [:v],
    read: [:read_at, :failed_at, :problem],
    view: &__MODULE__.mark/2,
    topic: "r",
    kind: :files,
    name: :account,
    failed: :read_failed
  }

  def mark(rows, opts), do: Enum.map(rows, &Map.put(&1, :seen, opts[:account]))

  defp open do
    {:ok, db} = Reader.open(@meta, Path.join(TestHost.test_dir(), "r.db"))
    db
  end

  defp opts(account), do: [host: "h", account: account]

  # F-319: a reader's open converts only when a value needs it, so an up-to-date file's open
  # takes no write lock, and one that needs the lock and cannot get it is refused, not raised.
  describe "an open while another connection holds the write lock" do
    setup do
      path = Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")
      {:ok, db} = Reader.open(@meta, path)
      Store.upsert(db, "r_reads", host: "h", account: "a", problem: ~s(["unreadable","eacces"]))
      # F-327: the connection stays open until the test has ended. One no process refers to is
      # closed when it is collected, and the close of a file's last connection checkpoints
      # under the file's exclusive lock, so a hold at that moment is refused.
      on_exit(fn -> Exqlite.Sqlite3.close(db) end)
      %{db: db, path: path, meta: Map.put(@meta, :convert, [{"r_reads", [:problem]}])}
    end

    test "of an up-to-date file answers ok", %{path: path, meta: meta} do
      {:ok, held} = Store.hold(path)

      try do
        assert {:ok, _} = Reader.open(meta, path)
      after
        Store.let_go(held)
      end
    end

    test "of a file with a value to convert is refused busy", %{db: db, path: path, meta: meta} do
      Store.upsert(db, "r_reads", host: "h", account: "b", problem: "{:unreadable, :eacces}")
      {:ok, held} = Store.hold(path)

      try do
        assert {:refused, {:sqlite, {:busy, ^path, _}}} = Reader.open(meta, path, wait: 1)
      after
        Store.let_go(held)
      end

      assert {:ok, again} = Reader.open(meta, path)

      assert Store.select(again, "r_reads", [:problem], "account = 'b'", []) == [
               %{problem: ~s(["unreadable","eacces"])}
             ]
    end
  end

  test "one write of two scopes: each its own ids and first read, in one transaction" do
    db = open()
    a = [{:put, "1", %{v: "x"}}, {:put, "2", %{v: "y"}}]

    assert [%{ids: [one, two], keyed: [{"1", one}, {"2", two}], first: true}, %{ids: [three]}] =
             Reader.write(@meta, db, [
               {opts("a"), a, [read_at: 10]},
               {opts("b"), [{:put, "1", %{v: "z"}}], [read_at: 10]}
             ])

    assert [%{ids: [^two], first: false}] =
             Reader.write(@meta, db, [{opts("a"), [{:delete, "2"}], [read_at: 20]}])

    assert {:ok, %{read_at: 20, rows: [%{id: ^one, file: "1", v: "x"}]}} =
             Reader.rows(@meta, db, opts("a"))

    assert [%{id: ^three, account: "b"}] = Reader.rows_by_id(@meta, db, [one, three], opts("b"))
  end

  # F-812: a put's dump runs before the transaction, so a value that cannot be encoded raises
  # before the write lock is asked for, and nothing of its write is saved.
  test "a dump runs before the write lock, and one that raises writes nothing" do
    path = Path.join(TestHost.test_dir(), "dump.db")
    {:ok, db} = Reader.open(@meta, path)
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)
    dump = fn :v, v -> if v == "bad", do: raise(ArgumentError, "no dump"), else: v end
    meta = Map.put(@meta, :dump, dump)
    writes = [{opts("a"), [{:put, "1", %{v: "x"}}, {:put, "2", %{v: "bad"}}], [read_at: 10]}]

    {:ok, held} = Store.hold(path)

    try do
      # A dump inside the transaction would first wait out the busy bound, then raise Busy.
      assert_raise ArgumentError, fn -> Reader.write(meta, db, writes) end
    after
      Store.let_go(held)
    end

    assert_raise ArgumentError, fn -> Reader.write(meta, db, writes) end
    assert Reader.rows(meta, db, opts("a")) == :unread
    good = [{opts("a"), [{:put, "1", %{v: "x"}}], [read_at: 20]}]
    assert [%{ids: [_], first: true}] = Reader.write(meta, db, good)
  end

  test "a source reads only its scope, through the view, and a newer failure is unknown" do
    db = open()
    assert Reader.source_read(@meta, db, opts("a"), :all) == :unread

    [%{ids: [one]}, %{ids: [two]}] =
      Reader.write(@meta, db, [
        {opts("a"), [{:put, "1", %{v: "x"}}], [read_at: 5]},
        {opts("b"), [{:put, "1", %{v: "y"}}], [read_at: 5]}
      ])

    assert {:ok, %{read_at: 5, rows: [%{id: ^one, seen: "a"}]}} =
             Reader.source_read(@meta, db, opts("a"), [one, two])

    assert %{topic: "r:h:a", scope: {"h", "a"}, kind: :files} = Reader.describe(@meta, opts("a"))

    Store.query(db, "UPDATE r_reads SET failed_at = 9, problem = 'gone' WHERE account = 'a'", [])
    assert {:unknown, {:read_failed, 9, "gone"}} = Reader.source_read(@meta, db, opts("a"), :all)
    assert {:ok, %{rows: [_]}} = Reader.source_read(@meta, db, opts("b"), :all)
  end

  test "a cue after a change, a first read or when asked; none otherwise" do
    me = self()
    notify = &send(me, &1)
    :ok = Reader.cue(notify, "t", %{ids: [], first: false})
    refute_received _
    :ok = Reader.cue(notify, "t", %{ids: [], first: true})
    assert_received %{topic: "t", ids: []}
    :ok = Reader.cue(notify, "t", %{ids: [], first: false}, true)
    assert_received %{topic: "t", ids: []}
    :ok = Reader.cue(notify, "t", %{ids: [3], first: false})
    assert_received %{topic: "t", ids: [3]}
  end

  test "a call to a reader that is not there is refused, by the reader's own word" do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert Reader.call(pid, :read, 100, :no_reader) == {:refused, :no_reader}
  end

  # F-325: a quiet table's read that changes nothing writes nothing, and takes no write lock.
  test "a quiet table skips a scope read before with no change, and writes the others" do
    meta = Map.put(@meta, :quiet, true)
    path = Path.join(TestHost.test_dir(), "quiet.db")
    {:ok, db} = Reader.open(meta, path)
    {:ok, other} = Reader.open(meta, path)

    [%{first: true}, %{first: true}] =
      Reader.write(meta, db, [{opts("a"), [], [read_at: 1]}, {opts("b"), [], [read_at: 1]}])

    version = Store.query(other, "PRAGMA data_version", [])
    idle = %{scope: opts("a"), ids: [], keyed: [], first: false}
    assert Reader.write(meta, db, [{opts("a"), [], [read_at: 2]}]) == [idle]
    assert Store.query(other, "PRAGMA data_version", []) == version

    # Holding the write lock shows an idle write begins no transaction at all.
    {:ok, held} = Store.hold(path)

    try do
      assert Reader.write(meta, db, [{opts("a"), [], [read_at: 3]}]) == [idle]
    after
      Store.let_go(held)
    end

    assert [^idle, %{ids: [id], first: false}] =
             Reader.write(meta, db, [
               {opts("a"), [], [read_at: 4]},
               {opts("b"), [{:put, "1", %{v: "x"}}], [read_at: 4]}
             ])

    assert {:ok, %{read_at: 1}} = Reader.last_read(meta, db, opts("a"))
    assert {:ok, %{read_at: 4, rows: [%{id: ^id}]}} = Reader.rows(meta, other, opts("b"))

    # A reads column besides the time that changed is written, with no row changed.
    assert [%{first: false}] =
             Reader.write(meta, db, [{opts("a"), [], [read_at: 5, problem: "x"]}])

    assert {:ok, %{read_at: 5, problem: "x"}} = Reader.last_read(meta, other, opts("a"))

    # Without `quiet:`, every read writes its time.
    assert [%{first: false}] = Reader.write(@meta, db, [{opts("b"), [], [read_at: 6]}])
    assert {:ok, %{read_at: 6}} = Reader.last_read(@meta, db, opts("b"))
  end

  # F-469: a tick whose write meets a busy store is skipped, never a crash, and the next tick
  # is armed as usual. Every reader on `Reader.tick/2` (`Jobs`, `Services`, `Stream`,
  # `Transcripts`, `Usage`, `TmuxSampler`) ticks this way.
  test "a tick that meets a busy store is skipped, and the next one comes and writes" do
    path = Path.join(TestHost.test_dir(), "busy.db")
    {:ok, db} = Reader.open(@meta, path)

    read = fn state ->
      changes = Reader.diff(%{}, %{"f" => %{v: "1"}})
      Reader.write(@meta, db, [{[host: "h", account: "a"], changes, [read_at: 7]}])
      {:ok, Map.update!(state, :reads, &(&1 + 1))}
    end

    {:ok, held} = Store.hold(path)

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        state = Reader.tick(__MODULE__, %{interval: 1, reads: 0}, read)
        assert %{reads: 0, busy: %{skipped: 1, streak: 1}} = state
        assert_receive :tick, TestHost.scaled(5_000)
        state = Reader.tick(__MODULE__, state, read)
        assert %{reads: 0, busy: %{skipped: 2, streak: 2}} = state
        assert_receive :tick, TestHost.scaled(5_000)
        send(self(), {:state, state})
      end)

    assert log =~ "skipped a tick: database is busy: its write lock was held for"
    # Only this part's lines: an async doctest logs a skip of its own.
    assert length(String.split(log, "#{inspect(__MODULE__)} skipped a tick")) == 2
    assert Reader.rows(@meta, db, opts("a")) == :unread

    :ok = Store.let_go(held)
    assert_received {:state, state}
    assert %{reads: 1, busy: %{skipped: 2, streak: 0}} = Reader.tick(__MODULE__, state, read)
    assert_receive :tick, TestHost.scaled(5_000)
    assert {:ok, %{read_at: 7, rows: [%{file: "f", v: "1"}]}} = Reader.rows(@meta, db, opts("a"))
  end

  test "a tick that meets any other error still raises" do
    assert_raise RuntimeError, fn ->
      Reader.tick(__MODULE__, %{interval: 1}, fn _ -> raise "broken" end)
    end
  end
end
