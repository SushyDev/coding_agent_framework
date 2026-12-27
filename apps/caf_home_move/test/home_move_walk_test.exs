defmodule CodingAgentFramework.HomeMoveWalkTest do
  # F-896: a walk compiles its mapping once, the text pass writes rows by their key in pages,
  # and one walk does what the rewrite and binaries, or the scan and owners, did in two. Each
  # test compares the new answer with the old one, or with what the old one gave.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.HomeMove.{Encoded, Files}
  alias Exqlite.Sqlite3

  import CodingAgentFramework.TestHost, only: [program!: 1, disk_dir: 0]

  @mapping [{"/o", "/n"}, {"/o/deep", "/d"}]

  # The mapping as `replace/2` and `count/2` read it before F-896: expanded and compiled at
  # every call. The new answers must equal these.
  defp old_replace(text, mapping) do
    mapping = old_expand(mapping)
    news = Map.new(mapping)
    Regex.replace(old_regex(mapping), text, &Map.fetch!(news, &1))
  end

  defp old_count(text, mapping), do: length(Regex.scan(old_regex(old_expand(mapping)), text))

  defp old_expand(mapping) do
    escaped =
      for {old, new} <- mapping,
          do: {String.replace(old, "/", "\\/"), String.replace(new, "/", "\\/")}

    Enum.sort_by(Enum.uniq(mapping ++ escaped), &(-byte_size(elem(&1, 0))))
  end

  defp old_regex(mapping) do
    olds = mapping |> Enum.map(&Regex.escape(elem(&1, 0))) |> Enum.join("|")
    Regex.compile!("(?<![A-Za-z0-9._/-])(?:#{olds})(?![A-Za-z0-9._-])")
  end

  # Text made of pieces that sit on each side of the old prefixes' bounds.
  defp text do
    ~w(/o /o/ /o/x /o/deep /o/deeper /ox x/o .o -/o \\/o\\/x \\/o / a é " : ,)
    |> member_of()
    |> list_of(max_length: 8)
    |> map(&Enum.join/1)
  end

  # Every shape `Encoded` walks: binaries, printable character lists, atoms, map keys and
  # values, tuples, lists, improper lists and numbers.
  defp shaped do
    leaf =
      one_of([
        text(),
        map(text(), &String.to_charlist/1),
        map(text(), &String.to_atom/1),
        integer(),
        constant(:ok)
      ])

    tree(leaf, fn inner ->
      one_of([
        list_of(inner, max_length: 4),
        map(list_of(inner, max_length: 3), &List.to_tuple/1),
        map_of(text(), inner, max_length: 3),
        map({inner, inner}, fn {a, b} -> [a | b] end)
      ])
    end)
  end

  property "the compiled mapping answers as the mapping compiled at each call" do
    compiled = Files.compile(@mapping)

    check all(value <- text(), shape <- shaped(), max_runs: 300) do
      assert Files.replace(value, compiled) == old_replace(value, @mapping)
      assert Files.count(value, compiled) == old_count(value, @mapping)
      assert Files.replace(value, @mapping) == old_replace(value, @mapping)

      assert Encoded.walk(shape, &Files.replace(&1, compiled)) ==
               Encoded.walk(shape, &old_replace(&1, @mapping))

      assert Encoded.left(shape, &Files.count(&1, compiled)) ==
               Encoded.left(shape, &old_count(&1, @mapping))
    end
  end

  setup do
    root = disk_dir()
    # A new file takes its folder's group on macOS, and the creator's primary group on Linux:
    # the root in the user's primary group gives every file the group the owners walk expects.
    File.chgrp!(root, elem(ids(), 1))
    old = Path.join(root, "o")
    File.mkdir_p!(old)
    %{root: root, old: old, mapping: [{old, Path.join(root, "n")}]}
  end

  defp sql(path, statements) do
    {:ok, db} = Sqlite3.open(path)
    for s <- statements, do: :ok = Sqlite3.execute(db, s)
    Sqlite3.close(db)
  end

  defp rows(path, sql) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    Sqlite3.release(db, stmt)
    Sqlite3.close(db)
    rows
  end

  defp new(c), do: elem(hd(c.mapping), 1)

  test "a live walk passes over an entry removed while it runs; a drained one raises" do
    root = Path.join(disk_dir(), "live")
    File.mkdir_p!(Path.join(root, "b"))
    File.write!(Path.join(root, "a"), "")
    File.write!(Path.join(root, "b/c"), "")
    File.write!(Path.join(root, "d"), "")

    # At `a`, an agent removes `b` and `d`, which the walk listed already.
    gone = fn
      path, _stat, acc ->
        if Path.basename(path) == "a", do: File.rm_rf!(Path.join(root, "b"))
        if Path.basename(path) == "a", do: File.rm!(Path.join(root, "d"))
        [Path.relative_to(path, root) | acc]
    end

    assert Files.walk(root, [], gone, live: true) |> Enum.reverse() == [".", "a"]

    File.mkdir_p!(Path.join(root, "b"))
    File.write!(Path.join(root, "d"), "")
    assert_raise File.Error, fn -> Files.walk(root, [], gone) end
  end

  test "the text pass rewrites rows a page at a time, each by its rowid", c do
    path = Path.join(c.old, "app.db")
    values = for i <- 1..1203, do: "('#{c.old}/f#{i}', 'k#{rem(i, 3)}')"

    sql(path, [
      "CREATE TABLE t (path TEXT, kind TEXT)",
      "INSERT INTO t VALUES " <> Enum.join(values, ", "),
      "INSERT INTO t VALUES ('/elsewhere', 'x')"
    ])

    assert {:ok, [{:sqlite, ^path, "t", "path", 1203}]} = Files.scan([c.old], c.mapping)
    assert {:ok, [{:sqlite, ^path, "t", "path", 1203}]} = Files.rewrite([c.old], c.mapping)
    assert [[1203]] = rows(path, "SELECT count(*) FROM t WHERE path LIKE '#{new(c)}/f%'")
    assert [["/elsewhere"]] = rows(path, "SELECT path FROM t WHERE kind = 'x'")
    assert {:ok, []} = Files.scan([c.old], c.mapping)
  end

  test "a table WITHOUT ROWID is written by its primary key, a key that changes included", c do
    path = Path.join(c.old, "app.db")

    sql(path, [
      "CREATE TABLE w (a TEXT, b INTEGER, note TEXT, PRIMARY KEY (b, a)) WITHOUT ROWID",
      "INSERT INTO w VALUES ('#{c.old}/x', 1, '#{c.old}/y'), ('z', 2, '#{c.old}/z')"
    ])

    assert {:ok, done} = Files.rewrite([c.old], c.mapping)
    assert {:sqlite, path, "w", "a", 1} in done
    assert {:sqlite, path, "w", "note", 2} in done

    assert rows(path, "SELECT a, b, note FROM w ORDER BY b") == [
             ["#{new(c)}/x", 1, "#{new(c)}/y"],
             ["z", 2, "#{new(c)}/z"]
           ]
  end

  test "a blob key is bound as a blob: 501 blob keys, over two pages", c do
    path = Path.join(c.old, "app.db")
    values = for i <- 1..501, do: "(x'#{Base.encode16(<<i::32>>)}', '#{c.old}/b#{i}')"

    sql(path, [
      "CREATE TABLE b (k BLOB PRIMARY KEY, p TEXT) WITHOUT ROWID",
      "INSERT INTO b VALUES " <> Enum.join(values, ", ")
    ])

    assert {:ok, [{:sqlite, ^path, "b", "p", 501}]} = Files.rewrite([c.old], c.mapping)
    assert [[501]] = rows(path, "SELECT count(*) FROM b WHERE p LIKE '#{new(c)}/b%'")
    assert [["blob"]] = rows(path, "SELECT DISTINCT typeof(k) FROM b")
  end

  test "a key of a blob and a text is bound by each one's type", c do
    path = Path.join(c.old, "app.db")

    sql(path, [
      "CREATE TABLE m (k BLOB, t TEXT, p TEXT, PRIMARY KEY (k, t)) WITHOUT ROWID",
      "INSERT INTO m VALUES (x'00', 'a', '#{c.old}/1'), (x'00', 'b', '#{c.old}/2'), " <>
        "(x'01', 'a', 'x')"
    ])

    assert {:ok, [{:sqlite, ^path, "m", "p", 2}]} = Files.rewrite([c.old], c.mapping)

    assert rows(path, "SELECT p FROM m ORDER BY k, t") == [
             ["#{new(c)}/1"],
             ["#{new(c)}/2"],
             ["x"]
           ]
  end

  test "an update that changes no row leaves the file as it was", c do
    path = Path.join(c.old, "app.db")

    sql(path, [
      "CREATE TABLE g (p TEXT)",
      "INSERT INTO g VALUES ('#{c.old}/a')",
      "CREATE TRIGGER g_keep BEFORE UPDATE ON g BEGIN SELECT RAISE(IGNORE); END"
    ])

    assert {:unknown, {:sqlite, ^path, {:row_not_written, "g"}}} =
             Files.rewrite([c.old], c.mapping)

    assert [["#{c.old}/a"]] == rows(path, "SELECT p FROM g")
  end

  test "a table's WITHOUT ROWID is read from SQLite, not from its SQL text", c do
    path = Path.join(c.old, "app.db")

    sql(path, [
      "CREATE TABLE w (a TEXT PRIMARY KEY, p TEXT /* ) */) WITHOUT ROWID",
      "CREATE TABLE r (a TEXT, p TEXT) -- WITHOUT ROWID",
      "INSERT INTO w VALUES ('k', '#{c.old}/w')",
      "INSERT INTO r VALUES ('k', '#{c.old}/r')"
    ])

    assert {:ok, done} = Files.rewrite([c.old], c.mapping)
    assert Enum.sort(done) == [{:sqlite, path, "r", "p", 1}, {:sqlite, path, "w", "p", 1}]
  end

  test "a column called rowid is a column: the row is named by _rowid_", c do
    path = Path.join(c.old, "app.db")

    sql(path, [
      "CREATE TABLE r (rowid TEXT, other TEXT)",
      "INSERT INTO r VALUES ('#{c.old}/a', '#{c.old}/a'), ('#{c.old}/a', 'b')"
    ])

    assert {:ok, done} = Files.rewrite([c.old], c.mapping)
    assert {:sqlite, path, "r", "rowid", 2} in done
    assert {:sqlite, path, "r", "other", 1} in done
    # The same value in two columns of a row, and in two rows: each written once, by its row.
    assert rows(path, "SELECT rowid, other FROM r ORDER BY _rowid_") == [
             ["#{new(c)}/a", "#{new(c)}/a"],
             ["#{new(c)}/a", "b"]
           ]
  end

  test "a table whose columns take every name of the rowid answers so, if it must change", c do
    path = Path.join(c.old, "app.db")

    sql(path, [
      "CREATE TABLE q (rowid TEXT, _rowid_ TEXT, oid TEXT)",
      "INSERT INTO q VALUES ('a', 'b', 'c')"
    ])

    assert {:ok, []} = Files.rewrite([c.old], c.mapping)

    sql(path, ["INSERT INTO q VALUES ('#{c.old}/a', 'b', 'c')"])

    assert {:unknown, {:sqlite, ^path, {:no_row_key, "q"}}} = Files.rewrite([c.old], c.mapping)
    assert [[_]] = rows(path, "SELECT count(*) FROM q WHERE rowid LIKE '#{c.old}/%'")
  end

  test "a UNIQUE index that refuses a rewritten value leaves the file as it was", c do
    path = Path.join(c.old, "app.db")

    sql(path, [
      "CREATE TABLE u (path TEXT UNIQUE, n INTEGER)",
      "INSERT INTO u VALUES ('#{c.old}/a', 1), ('#{c.old}/b', 2), ('#{new(c)}/b', 3)"
    ])

    before = rows(path, "SELECT path, n FROM u ORDER BY n")
    assert {:unknown, {:sqlite, ^path, _constraint}} = Files.rewrite([c.old], c.mapping)
    assert rows(path, "SELECT path, n FROM u ORDER BY n") == before
  end

  # A tree with text, a binary holding the old path, one not holding it, a kept log that is
  # binary, and a `.git/objects` the scan does not read.
  defp tree(c) do
    File.mkdir_p!(Path.join(c.old, "w/_build/lib"))
    File.mkdir_p!(Path.join(c.old, "w/.git/objects/ab"))
    File.write!(Path.join(c.old, "w/a.txt"), "cd #{c.old}/w\n")
    File.write!(Path.join(c.old, "w/_build/lib/m.beam"), <<0>> <> "#{c.old}/w")
    File.write!(Path.join(c.old, "w/plain.bin"), <<0, 1, 2>>)
    File.write!(Path.join(c.old, "w/.git/objects/ab/cd"), <<0>> <> "#{c.old}/w")
    kept = Path.join(c.old, "w/kept.log")
    File.write!(kept, <<0>> <> "#{c.old}/w")
    kept
  end

  test "one rewrite walk answers what the rewrite and binaries walks answered apart", c do
    kept = tree(c)
    alone = Files.binaries([c.old], c.mapping)
    assert {:binary, kept, 1} in alone

    assert {:ok, done} =
             Files.rewrite([c.old], c.mapping, [], &nowhere/1, kept: [kept], binaries: true)

    {binaries, rest} = Enum.split_with(done, &match?({:binary, _, _}, &1))
    assert binaries == alone
    assert rest == [{:text, Path.join(c.old, "w/a.txt"), 1}]
    # The kept log is read for binaries, never rewritten.
    assert File.read!(kept) == <<0>> <> "#{c.old}/w"
  end

  # F-909: a file of up to 1 MB is read once in a rewrite that syncs by filesystem. A rewrite
  # that syncs each file takes the chunked path for all; both must answer and write the same.
  test "a rewrite that reads each small file once answers and writes as the chunked one", c do
    chunk = 1_048_576
    opts = [binaries: true, sync: program!(:sync)]

    # Names of one length, so the padding before each path is the same in both.
    [{a, ma}, {b, mb}] =
      for name <- ["t1", "t2"] do
        old = Path.join([c.root, name, "o"])
        File.mkdir_p!(old)
        last = " #{old}/x\n"
        # The limit exactly, and one byte over it, each with a match at its very end.
        File.write!(
          Path.join(old, "exact.txt"),
          String.duplicate("a", chunk - byte_size(last)) <> last
        )

        File.write!(
          Path.join(old, "over.txt"),
          String.duplicate("a", chunk + 1 - byte_size(last)) <> last
        )

        File.write!(Path.join(old, "empty.txt"), "")
        File.write!(Path.join(old, "small.txt"), "cd #{old}/w\n")
        File.chmod!(Path.join(old, "small.txt"), 0o640)
        File.write!(Path.join(old, "binary"), <<0>> <> "#{old}/w")
        {old, [{old, Path.join([c.root, name, "n"])}]}
      end

    {:ok, chunked} = Files.rewrite([a], ma, [], &nowhere/1, [syncs: :file] ++ opts)
    {:ok, once} = Files.rewrite([b], mb, [], &nowhere/1, [syncs: :filesystem] ++ opts)

    same = fn term, old ->
      String.replace(inspect(term, limit: :infinity), Path.dirname(old), "R")
    end

    assert same.(once, b) == same.(chunked, a)
    assert {:text, Path.join(b, "exact.txt"), 1} in once
    assert {:text, Path.join(b, "over.txt"), 1} in once

    for name <- ~w(exact.txt over.txt empty.txt small.txt binary) do
      bytes = fn old ->
        String.replace(File.read!(Path.join(old, name)), Path.dirname(old), "R")
      end

      assert bytes.(b) == bytes.(a)
      assert File.stat!(Path.join(b, name)).mode == File.stat!(Path.join(a, name)).mode
    end

    assert String.ends_with?(File.read!(Path.join(b, "exact.txt")), "#{Path.dirname(b)}/n/x\n")
    assert File.read!(Path.join(b, "empty.txt")) == ""
    assert File.ls!(b) |> Enum.filter(&String.ends_with?(&1, ".caf-move-tmp")) == []
  end

  test "one scan walk answers what the scan and owners walks answered apart", c do
    kept = tree(c)
    {uid, gid} = ids()
    owners = Files.not_owned([c.old], uid + 1, gid)
    assert {:not_owned, Path.join(c.old, "w/.git/objects/ab/cd"), uid, gid} in owners

    {:ok, scanned} = Files.scan([c.old], c.mapping, [kept])

    assert {:ok, all} =
             Files.scan([c.old], c.mapping, [], &nowhere/1, kept: [kept], owners: {uid + 1, gid})

    assert Enum.split_with(all, &match?({:not_owned, _, _, _}, &1)) == {owners, scanned}
  end

  test "a file error in a walk names the file and the walk", c do
    tree(c)
    locked = Path.join(c.old, "w/_build")
    File.chmod!(locked, 0o000)

    # The rewrite sweeps its strays first, in a walk of its own, and stops there.
    try do
      error =
        assert_raise File.Error, fn ->
          Files.rewrite([c.old], c.mapping, [], &nowhere/1, binaries: true)
        end

      assert Exception.message(error) =~ "the sweep walk"
      assert Exception.message(error) =~ locked

      # A rewrite that does not sweep reaches its own walk.
      error =
        assert_raise File.Error, fn ->
          Files.rewrite([c.old], c.mapping, [], &nowhere/1, binaries: true, sweep: false)
        end

      assert Exception.message(error) =~ "the rewrite walk, binaries read in it"
      assert Exception.message(error) =~ locked

      error =
        assert_raise File.Error, fn ->
          Files.scan([c.old], c.mapping, [], &nowhere/1, owners: ids())
        end

      assert Exception.message(error) =~ "the scan walk, owners read in it"
    after
      File.chmod!(locked, 0o755)
    end
  end

  defp nowhere(_path), do: %{declared: [], ours: false}

  defp ids do
    {uid, 0} = System.cmd(program!(:id), ["-u"])
    {gid, 0} = System.cmd(program!(:id), ["-g"])
    {String.to_integer(String.trim(uid)), String.to_integer(String.trim(gid))}
  end
end
