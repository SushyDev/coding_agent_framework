defmodule CodingAgentFramework.Records.OrderTest do
  # F-883 (`RecordPlans.tla`): a container's members keep one order, which never contradicts a
  # `blocks` link between two live members (`OrderKeepsBlocks`), and an older file gets its first
  # order at the open that adds the column.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Records, Store}
  alias CodingAgentFramework.Records.Order

  doctest Order

  # The records' tables as caf wrote them before F-883.
  @old_schema File.read!(Path.join(__DIR__, "fixtures/before_f883.sql"))

  @roles %{"op" => "operator", "m" => "main"}

  defp start(db) do
    {:ok, r} = Records.start_link(db: db, role: &Map.get(@roles, &1, "delegate"))
    r
  end

  setup do
    db = Path.join(test_dir(), "records.db")
    %{r: start(db), db: db}
  end

  # A record for each word, its title the word: `%{"box" => key, …}`.
  defp made(r, words, project \\ nil) do
    for word <- words, into: %{} do
      {:ok, rec} = Records.create(r, "m", %{kind: "feature", title: word, project: project})
      {word, rec.key}
    end
  end

  # A container with those members, linked in turn.
  defp box(r, words) do
    k = made(r, ["box" | words])
    for w <- words, do: {:ok, :written} = Records.link(r, "m", k["box"], "contains", k[w])
    k
  end

  defp order(r, box) do
    filter = %{linked: %{key: box, type: "contains", direction: "out"}}
    {:ok, %{records: rows}} = Records.list(r, filter)
    titles = Enum.map(rows, & &1.title)

    # `get` shows the same order, and the deleted members besides.
    {:ok, %{links: links}} = Records.get(r, box)

    live =
      for %{type: "contains", direction: :out, record: %{deleted_at: nil} = m} <- links,
          do: m.title

    assert live == titles
    titles
  end

  defp newest(r, key) do
    {:ok, facts} = Records.history(r, key)
    List.last(facts)
  end

  test "a new member goes last, before a member, or last by name", %{r: r} do
    k = box(r, ~w(a b))
    %{"box" => box, "a" => a, "b" => b} = k
    k = made(r, ~w(c d e))
    assert order(r, box) == ~w(a b)

    assert {:ok, :written} = Records.link(r, "any", box, "contains", k["c"], before: b)
    assert %{fact: "linked", before: ^b} = newest(r, k["c"])
    assert {:ok, :written} = Records.link(r, "any", box, "contains", k["d"], last: true)
    assert %{fact: "linked", before: nil} = newest(r, k["d"])
    assert {:ok, :written} = Records.link(r, "any", box, "contains", k["e"], before: a)
    assert order(r, box) == ~w(e a c b d)

    # One already there keeps its place, whatever the call names, and leaves no fact.
    assert {:ok, :already} = Records.link(r, "m", box, "contains", k["e"], last: true)
    assert order(r, box) == ~w(e a c b d)
    assert %{fact: "linked", before: ^a} = newest(r, k["e"])

    # Unlinked and linked again, it is new.
    assert {:ok, :removed} = Records.unlink(r, "m", box, "contains", k["e"])
    assert {:ok, :written} = Records.link(r, "m", box, "contains", k["e"])
    assert order(r, box) == ~w(a c b d e)
  end

  test "with no position named, a member takes the last one its blocks links allow", %{r: r} do
    %{"box" => box, "b" => b, "c" => c} = box(r, ~w(a b c))
    %{"x" => x, "y" => y} = made(r, ~w(x y))
    {:ok, :written} = Records.link(r, "m", x, "blocks", b)

    # The end is on the wrong side of the member it blocks: refused when named.
    assert {:refused, {:block_order, %{container: ^box, pairs: [{^x, ^b}]}}} =
             Records.link(r, "m", box, "contains", x, last: true)

    assert {:refused, {:block_order, _}} = Records.link(r, "m", box, "contains", x, before: c)
    assert order(r, box) == ~w(a b c)

    # The fact says where it went, as that is not the end.
    assert {:ok, :written} = Records.link(r, "m", box, "contains", x)
    assert %{fact: "linked", before: ^b} = newest(r, x)
    assert order(r, box) == ~w(a x b c)

    # Blocked by `c` and blocking `b`, which stands before `c`: no position fits.
    {:ok, :written} = Records.link(r, "m", y, "blocks", b)
    {:ok, :written} = Records.link(r, "m", c, "blocks", y)

    assert {:refused, {:block_order, %{container: ^box, pairs: [{^y, ^b}, {^c, ^y}]}}} =
             Records.link(r, "m", box, "contains", y)
  end

  test "a blocks link against a container's order is refused", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))

    assert {:refused, {:block_order, %{container: ^box, pairs: [{^b, ^a}]}}} =
             Records.link(r, "m", b, "blocks", a)

    assert %{fact: "linked", type: "contains"} = newest(r, b)

    # The other way round it holds, and then so does the order.
    assert {:ok, :written} = Records.link(r, "m", a, "blocks", b)
    assert {:refused, {:block_order, _}} = Records.place(r, "op", box, b, %{before: a})
    assert {:refused, {:block_order, _}} = Records.place(r, "m", box, a, %{last: true})
    assert order(r, box) == ~w(a b)
  end

  # The member that moves crosses the other one of its pair, which neither moves nor is named.
  test "a move past a member its links name is refused, whatever the call names", %{r: r} do
    %{"box" => box, "a" => a, "b" => b, "c" => c, "d" => d, "e" => e} = box(r, ~w(a b c d e))
    {:ok, :written} = Records.link(r, "m", b, "blocks", d)
    wrong = {:refused, {:block_order, %{container: box, pairs: [{b, d}], placed: []}}}

    assert wrong == Records.place(r, "m", box, b, %{before: e})
    assert wrong == Records.place(r, "m", box, b, %{last: true})
    assert wrong == Records.place(r, "m", box, d, %{before: a})
    assert order(r, box) == ~w(a b c d e)

    # Up to the other one it goes, and members no link names cross both.
    assert {:ok, :placed} = Records.place(r, "m", box, b, %{before: d})
    assert {:ok, :placed} = Records.place(r, "m", box, c, %{last: true})
    assert {:ok, :placed} = Records.place(r, "m", box, a, %{before: e})
    assert order(r, box) == ~w(b d a e c)

    # A new member between two it has links with, and past one of them.
    %{"x" => x} = made(r, ["x"])
    {:ok, :written} = Records.link(r, "m", b, "blocks", x)
    {:ok, :written} = Records.link(r, "m", x, "blocks", e)

    assert {:refused, {:block_order, %{pairs: [{^x, ^e}]}}} =
             Records.link(r, "m", box, "contains", x, before: c)

    assert {:refused, {:block_order, %{pairs: [{^b, ^x}]}}} =
             Records.link(r, "m", box, "contains", x, before: b)

    assert {:ok, :written} = Records.link(r, "m", box, "contains", x, before: a)
    assert order(r, box) == ~w(b d x a e c)
  end

  test "a cycle through many records is found, by contains and by blocks", %{r: r} do
    names = for i <- 1..30, do: "r#{i}"
    made = made(r, names)
    keys = for n <- names, do: made[n]
    [first, second | _] = keys
    last = List.last(keys)

    for type <- ~w(contains blocks) do
      for [a, b] <- Enum.chunk_every(keys, 2, 1, :discard),
          do: assert({:ok, :written} = Records.link(r, "m", a, type, b))

      assert {:refused, {:cycle, [^last | ^keys]}} = Records.link(r, "m", last, type, first)
    end

    # A deleted record's links still close one.
    {:ok, _} = Records.delete(r, "op", second, nil)
    assert {:refused, {:cycle, [^last | ^keys]}} = Records.link(r, "m", last, "contains", first)
    assert {:refused, {:cycle, _}} = Records.link(r, "m", last, "blocks", first)
  end

  # Against a walk of every link written: refused when, and only when, it would close a cycle of
  # its own type.
  property "a link closes a cycle of its type or it is written", %{r: r} do
    link = {integer(0..5), member_of(~w(contains contains blocks blocks relates)), integer(0..5)}

    check all(links <- list_of(link, max_length: 25), max_runs: 40) do
      made = made(r, ~w(a b c d e f))
      k = List.to_tuple(for w <- ~w(a b c d e f), do: made[w])

      Enum.reduce(links, [], fn {a, type, b} = link, done ->
        cycle = type != "relates" and a in reached(done, type, [b])

        case Records.link(r, "m", elem(k, a), type, elem(k, b)) do
          {:refused, {:cycle, path}} ->
            assert cycle
            assert hd(path) == elem(k, a) and List.last(path) == elem(k, a)
            done

          # Two members in the other order, which is another rule.
          {:refused, {:block_order, _}} ->
            refute cycle
            done

          {:ok, _} ->
            refute cycle
            [link | done]
        end
      end)
    end
  end

  defp reached(links, type, ids) do
    case Enum.uniq(ids ++ for({a, ^type, b} <- links, a in ids, do: b)) do
      ^ids -> ids
      more -> reached(links, type, more)
    end
  end

  test "a deleted container or member holds no order", %{r: r} do
    %{"box" => box, "a" => a, "b" => b, "c" => c} = box(r, ~w(a b c))
    {:ok, :written} = Records.link(r, "m", a, "blocks", c)
    {:ok, _} = Records.delete(r, "op", c, nil)

    # The deleted member keeps its place, blocks nothing, and is no place to name.
    assert {:refused, {:deleted, ^c}} = Records.place(r, "m", box, a, %{before: c})
    assert {:ok, :placed} = Records.place(r, "m", box, a, %{last: true})
    assert order(r, box) == ~w(b a)

    assert {:refused, {:block_order, _}} = Records.link(r, "m", a, "blocks", b)
    {:ok, _} = Records.delete(r, "op", box, nil)
    assert {:ok, :written} = Records.link(r, "m", a, "blocks", b)
    assert {:refused, {:deleted, ^box}} = Records.place(r, "m", box, a, %{last: true})
  end

  test "a place moves one member and leaves one fact, in both projects", %{r: r} do
    %{"box" => box} = made(r, ["box"], "app")
    k = made(r, ~w(a b c), "site")
    for w <- ~w(a b c), do: {:ok, :written} = Records.link(r, "m", box, "contains", k[w])
    {:ok, %{seen: seen}} = Records.list(r, %{})
    %{"a" => a, "b" => b, "c" => c} = k

    assert {:ok, :placed} = Records.place(r, "m", box, c, %{before: a, reason: "first"})
    assert order(r, box) == ~w(c a b)

    # Where it stands already: no fact.
    assert {:ok, :already} = Records.place(r, "m", box, c, %{before: a})
    assert {:ok, :already} = Records.place(r, "m", box, b, %{last: true})

    for project <- ["app", "site", :all] do
      assert {:ok, %{facts: [fact]}} = Records.changes(r, project, since: seen)
      assert %{fact: "placed", by: "m", key: ^c, other: ^box, before: ^a} = fact
      assert %{reason: "first", project: "site", other_project: "app", type: nil} = fact
    end

    assert {:ok, :placed} = Records.place(r, "op", box, c, %{last: true})
    assert order(r, box) == ~w(a b c)
    assert %{fact: "placed", before: nil} = newest(r, box)
  end

  test "a place or a link that cannot be is refused, and nothing is written", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    %{"x" => x} = made(r, ["x"])
    {:ok, %{seen: seen}} = Records.list(r, %{})

    for {by, member, change, why} <- [
          {"any", a, %{last: true}, {:not_a_mover, "any"}},
          {"", a, %{last: true}, {:bad, :by}},
          {"m", a, %{}, {:bad, :change}},
          {"m", a, %{last: false}, {:bad, :change}},
          {"m", a, [last: true], {:bad, :change}},
          {"m", a, %{before: b, last: true}, {:bad, :change}},
          {"m", a, %{before: nil}, {:bad, :before}},
          {"m", a, %{before: a}, {:bad, :before}},
          {"m", a, %{last: true, reason: 1}, {:bad, :reason}},
          {"m", a, %{before: x}, {:not_in, %{container: box, member: x}}},
          {"m", x, %{last: true}, {:not_in, %{container: box, member: x}}},
          {"m", a, %{before: "FEAT-9"}, {:no_record, "FEAT-9"}}
        ],
        do: assert({:refused, ^why} = Records.place(r, by, box, member, change))

    for {type, opts, why} <- [
          {"contains", [before: x], {:bad, :before}},
          {"contains", [before: 1], {:bad, :before}},
          {"contains", [before: box], {:not_in, %{container: box, member: box}}},
          {"contains", [before: a, last: true], {:bad, :before}},
          {"contains", [last: false], {:bad, :last}},
          {"contains", [after: a], {:bad, :opts}},
          {"contains", %{last: true}, {:bad, :opts}},
          {"relates", [before: a], {:bad, :before}},
          {"blocks", [last: true], {:bad, :last}}
        ],
        do: assert({:refused, ^why} = Records.link(r, "m", box, type, x, opts))

    assert {:ok, %{facts: []}} = Records.changes(r, :all, since: seen)
    assert order(r, box) == ~w(a b)
  end

  test "a list in order is paged in order; other lists keep theirs", %{r: r} do
    %{"box" => box, "a" => a, "d" => d} = box(r, ~w(a b c d))
    {:ok, :placed} = Records.place(r, "m", box, d, %{before: a})
    {:ok, _} = Records.move(r, "m", a, %{priority: 1})
    linked = %{key: box, type: "contains", direction: "out"}

    assert {:ok, %{records: [%{title: "d"}, %{title: "a"}], cursor: 2, count: 4}} =
             Records.list(r, %{linked: linked, limit: 2})

    assert {:ok, %{records: [%{title: "b"}, %{title: "c"}], cursor: nil}} =
             Records.list(r, %{linked: linked, limit: 2, after: 2})

    assert {:ok, %{records: [%{title: "a"} | _]}} = Records.list(r, %{})

    assert {:ok, %{records: [%{title: "box"}]}} =
             Records.list(r, %{linked: %{linked | key: a, direction: "in"}})
  end

  # Every case of up to three members, dead or live, and the links of a fourth: the answer is the
  # position the model's `Fitting` gives, tried one by one.
  test "a position is the last that fits, in every small case" do
    for n <- 0..3,
        live <- subsets(Enum.to_list(1..n//1)),
        blocks <- subsets(for(m <- 1..n//1, do: {9, m}) ++ for(m <- 1..n//1, do: {m, 9})) do
      members = for m <- 1..n//1, do: {m, m in live}
      ids = Enum.to_list(1..n//1)

      fits = fn i ->
        order = List.insert_at(ids, i, 9)
        at = &Enum.find_index(order, fn x -> x == &1 end)

        Enum.all?(blocks, fn {a, b} ->
          (a != 9 and a not in live) or
            (b != 9 and b not in live) or at.(a) < at.(b)
        end)
      end

      got = Order.position(members, 9, blocks, :any)

      # With the members no link and no call names left out, as `Records` reads them.
      few = fn more -> Enum.filter(members, fn {m, _} -> m in more or named?(blocks, m) end) end
      assert Order.position(few.([]), 9, blocks, :any) == got

      assert Order.position(few.([]), 9, blocks, :last) ==
               Order.position(members, 9, blocks, :last)

      case Enum.filter(0..n, fits) do
        [] -> assert {:wrong, [_, _ | _]} = got
        all -> assert got == {:ok, Enum.at(ids, List.last(all))}
      end

      assert Order.position(members, 9, blocks, :last) == {:ok, nil} == fits.(n)

      for m <- live do
        ok = Order.position(members, 9, blocks, {:before, m}) == {:ok, m}
        assert ok == fits.(m - 1)

        assert Order.position(few.([m]), 9, blocks, {:before, m}) ==
                 Order.position(members, 9, blocks, {:before, m})
      end
    end
  end

  defp named?(blocks, m), do: Enum.any?(blocks, fn {a, b} -> m in [a, b] end)

  defp subsets([]), do: [[]]
  defp subsets([x | rest]), do: for(s <- subsets(rest), more <- [[], [x]], do: more ++ s)

  # An older file: `records` as `{id, priority, deleted?}`, `links` as `{from, type, to}`.
  defp old_file(records, links) do
    path = Path.join(test_dir(), "old.db")
    {:ok, db} = Store.open(path, @old_schema)

    for {id, priority, deleted} <- records do
      Store.insert(db, "records",
        id: id,
        kind: "feature",
        number: id,
        title: "r#{id}",
        status: "triage",
        priority: priority,
        created_by: "m",
        created_at: 1,
        updated_at: 1,
        deleted_at: if(deleted, do: 1)
      )
    end

    for {from, type, to} <- links,
        do: Store.insert(db, "record_links", from_id: from, to_id: to, type: type, by: "m", at: 1)

    :ok = Exqlite.Sqlite3.close(db)
    path
  end

  # Every row of the two tables an open could change.
  defp dump(path) do
    {:ok, db} = Store.open(path, "")

    rows =
      for t <- ~w(record_links records_facts records),
          do: Store.query(db, "SELECT * FROM #{t}", [])

    :ok = Exqlite.Sqlite3.close(db)
    rows
  end

  test "an older file's members get the order they were read in, at the first open" do
    records = [{1, nil, false}, {2, nil, false}, {3, 5, false}, {4, 1, false}, {5, nil, true}]
    # Linked in another order than the one they were read in.
    links = for id <- [5, 3, 2, 4], do: {1, "contains", id}

    path =
      old_file(records ++ [{6, nil, false}], links ++ [{6, "contains", 3}, {6, "contains", 2}])

    r = start(path)
    assert order(r, "FEAT-1") == ~w(r4 r3 r2)
    assert order(r, "FEAT-6") == ~w(r3 r2)
    # It is no write of a caller's: no fact, as no old link has one.
    assert {:ok, []} = Records.history(r, "FEAT-1")

    # From then on it is an order: a priority no longer moves a member.
    {:ok, _} = Records.move(r, "m", "FEAT-2", %{priority: 0})
    assert order(r, "FEAT-1") == ~w(r4 r3 r2)
    assert {:ok, :placed} = Records.place(r, "m", "FEAT-1", "FEAT-2", %{before: "FEAT-3"})
    assert order(r, "FEAT-1") == ~w(r4 r2 r3)
    assert order(r, "FEAT-6") == ~w(r3 r2)
  end

  test "a second open changes nothing" do
    records = for id <- 1..6, do: {id, rem(id, 3), false}
    path = old_file(records, for(id <- 2..6, do: {1, "contains", id}) ++ [{6, "blocks", 4}])
    GenServer.stop(start(path))
    first = dump(path)

    r = start(path)
    assert dump(path) == first
    {:ok, :placed} = Records.place(r, "m", "FEAT-1", "FEAT-5", %{before: "FEAT-3"})
    placed = order(r, "FEAT-1")
    GenServer.stop(r)

    second = dump(path)
    r = start(path)
    assert dump(path) == second
    assert order(r, "FEAT-1") == placed
  end

  test "a blocker comes before what it blocks in an older file's first order" do
    records = for id <- 1..5, do: {id, nil, id == 3}
    # As read: 2, 3, 4, 5. 5 blocks 2; 4 blocks 3, which is deleted and holds nothing.
    links = for(id <- 2..5, do: {1, "contains", id}) ++ [{5, "blocks", 2}, {4, "blocks", 3}]
    r = start(old_file(records, links))

    assert order(r, "FEAT-1") == ~w(r4 r5 r2)
    assert {:ok, :already} = Records.link(r, "m", "FEAT-5", "blocks", "FEAT-2")
  end

  test "a link an older version wrote since gets its place at the next open", %{r: r, db: db} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    {:ok, :placed} = Records.place(r, "m", box, b, %{before: a})
    %{"x" => _} = made(r, ["x"])
    GenServer.stop(r)

    {:ok, file} = Store.open(db, "")
    Store.insert(file, "record_links", from_id: 1, to_id: 4, type: "contains", by: "m", at: 1)
    :ok = Exqlite.Sqlite3.close(file)
    assert order(start(db), box) == ~w(b a x)
  end

  test "of two members with one place, the one listed second stands after the first", %{
    r: r,
    db: db
  } do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    GenServer.stop(r)

    # No act writes this: it is what a fault in the file would look like.
    {:ok, file} = Store.open(db, "")
    Store.query(file, "UPDATE record_links SET place = 1", [])
    :ok = Exqlite.Sqlite3.close(file)

    r = start(db)
    assert order(r, box) == ~w(a b)
    assert {:ok, :already} = Records.place(r, "m", box, a, %{before: b})
    assert {:ok, :already} = Records.place(r, "m", box, b, %{last: true})
    assert {:ok, :placed} = Records.place(r, "m", box, a, %{last: true})
    assert order(r, box) == ~w(b a)
  end
end
