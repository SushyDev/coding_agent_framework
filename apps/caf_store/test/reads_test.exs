defmodule CodingAgentFramework.Store.ReadsTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Store.Reads
  alias Exqlite.Sqlite3

  @schema "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a TEXT);"
  @select "SELECT a FROM t WHERE a = ?1"

  setup do
    %{db: db, path: path} = file()
    # A clock of this test's own: a read takes the ms given.
    Process.put(:clock, 0)
    # A registered name, so that this test's lines are told from other tests' lines.
    name = :"reads_#{System.unique_integer([:positive])}"
    Process.register(self(), name)
    %{db: db, path: path, name: inspect(name)}
  end

  defp file do
    path = Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")
    {:ok, db} = Store.open(path, @schema)
    on_exit(fn -> Sqlite3.close(db) end)
    %{db: db, path: path}
  end

  # Two connections, each to a file of its own, that `phash2` does not tell apart. Many processes that
  # open at once give such pairs.
  defp alike(0), do: flunk("no two of the connections hash alike")

  defp alike(tries) do
    dir = TestHost.test_dir()

    opened =
      1..128
      |> Task.async_stream(
        fn n ->
          path = Path.join(dir, "#{tries}-#{n}.db")
          {:ok, db} = Sqlite3.open(path)
          {path, db}
        end,
        max_concurrency: 64,
        timeout: TestHost.scaled(20_000)
      )
      |> Enum.map(fn {:ok, one} -> one end)

    pair =
      opened
      |> Enum.group_by(fn {_path, db} -> :erlang.phash2(db, 4_294_967_296) end)
      |> Enum.find_value(fn {_hash, same} -> match?([_, _ | _], same) && Enum.take(same, 2) end)

    for {_path, db} = one <- opened, one not in (pair || []), do: Sqlite3.close(db)
    for {_path, db} <- pair || [], do: on_exit(fn -> Sqlite3.close(db) end)
    pair || alike(tries - 1)
  end

  # Runs one read that takes `ms` by the test's clock.
  defp read(db, ms, opts \\ []) do
    {sql, opts} = Keyword.pop(opts, :sql, @select)
    {args, opts} = Keyword.pop(opts, :args, ["x"])

    Store.query(
      db,
      sql,
      args,
      [clock: clock(ms)] ++ Keyword.put_new(opts, :draw, fn _ -> true end)
    )
  end

  # Each second call is a read's end.
  defp clock(ms) do
    fn ->
      at = Process.get(:clock)
      if Process.put(:begun, not Process.get(:begun, false)), do: pass(ms)
      if Process.get(:begun), do: at, else: Process.get(:clock)
    end
  end

  defp pass(ms), do: Process.put(:clock, Process.get(:clock) + round(ms * 1000))

  defp lines(name \\ nil, fun) do
    name = name || self() |> Process.info(:registered_name) |> elem(1) |> inspect()

    for l <- String.split(capture_log(fun), "\n"),
        l =~ "store: slow reads",
        l =~ "in #{name}:",
        do: l
  end

  test "a read over the bound logs its statement, counts and file, and no bound value", %{
    db: db,
    path: path
  } do
    Store.insert(db, "t", a: "a-secret")
    sql = "SELECT a\n   FROM t\n  WHERE a = ?1"

    log =
      capture_log(fn -> send(self(), read(db, 120, sql: sql, args: ["a-secret"])) end)

    assert_received [["a-secret"]]

    assert log =~
             "slow reads (one of about 20 such lines), 1 in 120.0 ms: 120.0 ms in all, the longest 120.0 ms, 1 rows"

    assert log =~ Path.basename(path)
    assert log =~ "SELECT a FROM t WHERE a = ?"
    refute log =~ "a-secret"
  end

  test "a read that fails logs no line and no bound value", %{db: db} do
    log =
      capture_log(fn ->
        error =
          assert_raise MatchError, fn ->
            read(db, 120, sql: "SELECT abs(-9223372036854775807 - ?1), ?2", args: [1, "a-secret"])
          end

        refute Exception.message(error) =~ "a-secret"
      end)

    refute log =~ "a-secret"
  end

  test "a fast read logs nothing", %{db: db} do
    assert [] == lines(fn -> read(db, 99.9) end)
  end

  test "many small reads log once their share of the time is reached", %{db: db} do
    # 5 percent of 10 s is 500 ms: the 25th read of 20 ms reaches it.
    opts = [every: 10_000, share: 5]
    assert [] == lines(fn -> for _ <- 1..24, do: read(db, 20, opts) end)
    assert [line] = lines(fn -> read(db, 20, opts) end)
    assert line =~ "25 in 500.0 ms: 500.0 ms in all, the longest 20.0 ms"
  end

  test "small reads spread over more than the time log nothing", %{db: db} do
    assert [] ==
             lines(fn ->
               for _ <- 1..100 do
                 read(db, 20, every: 10_000, share: 5)
                 pass(1_000)
               end
             end)
  end

  test "a second line within the time is held back, and its counts are in the next", %{db: db} do
    assert [_] = lines(fn -> read(db, 120) end)
    assert [] == lines(fn -> for _ <- 1..3, do: read(db, 140) end)
    pass(60_000)
    assert [line] = lines(fn -> read(db, 1) end)
    assert line =~ "4 in 60421.0 ms: 421.0 ms in all, the longest 140.0 ms"
    pass(60_000)
    assert [] == lines(fn -> read(db, 1) end)
  end

  test "a wait for a lock does not count", %{path: path, db: db} do
    # Out of WAL mode, an exclusive lock refuses readers.
    :ok = Sqlite3.execute(db, "PRAGMA journal_mode = DELETE")
    {:ok, reader} = Store.open_read_only(path)
    on_exit(fn -> Sqlite3.close(reader) end)
    Store.query(reader, @select, ["x"])
    :ok = Sqlite3.execute(db, "BEGIN EXCLUSIVE")

    # The first try begins at 0 and is busy. The second begins at 10 s, with the lock let go.
    clock = fn ->
      case Process.put(:tries, Process.get(:tries, 0) + 1) do
        nil ->
          0

        1 ->
          :ok = Sqlite3.execute(db, "COMMIT")
          10_000_000

        2 ->
          10_001_000
      end
    end

    assert [] == lines(fn -> Store.query(reader, @select, ["x"], clock: clock) end)
    assert Process.get(:tries) == 3
  end

  test "two files stay apart, and two connections to one file count together", %{
    db: db,
    path: path
  } do
    other = file()
    opts = [every: 10_000, share: 5]

    assert [] ==
             lines(fn ->
               read(db, 40, opts)
               for _ <- 1..12, do: read(other.db, 40, opts)
             end)

    assert [line] = lines(fn -> read(other.db, 40, opts) end)
    assert line =~ "13 in" and line =~ Path.basename(other.path)

    # A part that opens the file for each read.
    assert [line] =
             lines(fn ->
               for _ <- 1..12,
                   do: assert({:ok, []} = Store.read_only(path, "t", [], &read(&1, 40, opts)))
             end)

    assert line =~ "13 in" and line =~ Path.basename(path)
  end

  # F-942: one hash for two connections counted the reads of one file under the other.
  test "two connections whose references hash alike stay apart" do
    [{path, a}, {other, b}] = alike(20)
    sql = "SELECT 1 WHERE 1 = ?1"

    for {file, db} <- [{path, a}, {other, b}] do
      assert [line] = lines(fn -> read(db, 120, sql: sql) end)
      assert line =~ ", 1 in 120.0 ms" and line =~ Path.basename(file)
    end
  end

  test "two processes stay apart", %{db: db} do
    assert [_] = lines(fn -> read(db, 120) end)

    log =
      capture_log(fn ->
        Task.async(fn ->
          Process.put(:clock, 0)
          read(db, 120)
        end)
        |> Task.await(TestHost.scaled(5_000))
      end)

    assert log =~ ", 1 in 120.0 ms"
  end

  test "a process of one read logs when it is drawn, or when the read took 500 ms", %{db: db} do
    one = fn ms, draw ->
      Process.delete(Reads)
      lines(fn -> read(db, ms, draw: draw) end)
    end

    test = self()

    no = fn at ->
      send(test, at)
      false
    end

    assert [] == one.(499, no)
    assert_received {^test, 499_000}
    assert [line] = one.(499, fn _ -> true end)
    assert line =~ "slow reads (one of about 20 such lines), 1 in"
    assert [line] = one.(500, no)
    assert line =~ "slow reads, 1 in 500.0 ms"
    refute_received {^test, _}
  end

  test "a lasting process logs what was not drawn, once its first minute has passed", %{db: db} do
    test = self()

    opts = [
      draw: fn _ ->
        send(test, :drawn)
        false
      end
    ]

    # One cause is drawn once, not again at each read after it.
    assert [] == lines(fn -> for _ <- 1..3, do: read(db, 120, opts) end)
    assert_received :drawn
    refute_received :drawn
    pass(60_000)
    assert [line] = lines(fn -> read(db, 1, opts) end)
    assert line =~ "slow reads, 4 in 60361.0 ms: 361.0 ms in all"
    # From then on a cause logs at once: a statement new to it, or one a minute after its line.
    assert [_] = lines(fn -> read(db, 120, opts ++ [sql: "SELECT id FROM t WHERE a = ?1"]) end)
    refute_received :drawn
  end

  test "the draw takes about one in 20 processes" do
    drawn = Enum.count(1..20_000, &Reads.draw({self(), &1}))
    assert drawn in 800..1_200
  end

  test "a read in a transaction and in a snapshot counts", %{db: db, path: path} do
    assert [_] = lines(fn -> Store.transaction(db, fn -> read(db, 120) end) end)
    sql = "SELECT id FROM t WHERE a = ?1"
    assert [line] = lines(fn -> Store.snapshot(path, fn db, _ -> read(db, 120, sql: sql) end) end)
    assert line =~ "SELECT id FROM t"
  end

  test "lists of any length are one statement", %{db: db} do
    assert [line] =
             lines(fn ->
               for n <- 1..200 do
                 sql = "SELECT a FROM t WHERE id IN (#{Store.marks(n)}) AND a = ?#{n + 1}"
                 read(db, 120, sql: sql, args: Enum.to_list(1..(n + 1)))
               end
             end)

    assert line =~ "WHERE id IN (?) AND a = ?"
    assert {_, _, _, counts} = Process.get(Reads)
    assert map_size(counts) == 1
  end

  test "the counts stay bounded, and what no longer fits is counted together", %{db: db} do
    opts = [every: 10_000, share: 5, args: []]

    read_all = fn range, ms ->
      for n <- range, do: read(db, ms, [sql: "SELECT a AS a#{n} FROM t"] ++ opts)
    end

    assert [] == lines(fn -> read_all.(1..64, 1) end)
    assert [line] = lines(fn -> read_all.(65..564, 1) end)
    assert line =~ "500 in 500.0 ms"
    assert line =~ "(statements past the 64 counted; the longest) SELECT a AS a65 FROM t"

    {_, files, texts, counts} = Process.get(Reads)
    assert map_size(files) == 1
    assert map_size(texts) <= 64
    assert map_size(counts) == 65

    # Once their time has passed, the old ones go.
    pass(10_000)
    read_all.(565..565, 1)
    assert {_, _, _, counts} = Process.get(Reads)
    assert map_size(counts) == 1
  end

  test "a long text is cut", %{db: db} do
    sql = "SELECT a FROM t WHERE a <> '#{String.duplicate("é", 400)}'"
    assert [line] = lines(fn -> read(db, 120, sql: sql, args: []) end)
    [_, text] = String.split(line, "SELECT", parts: 2)
    assert text =~ ~r/é…/
    assert String.length("SELECT" <> text) < 310
  end
end
