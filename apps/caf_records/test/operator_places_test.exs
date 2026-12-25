defmodule CodingAgentFramework.Records.OperatorPlacesTest do
  # F-883 (`RecordPlans.tla`'s OperatorOrder): a place the operator set holds against every act of
  # another caller, an unlink followed by a link included.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Records, Store}

  @roles %{"op" => "operator", "m" => "main"}

  defp start(db) do
    {:ok, r} = Records.start_link(db: db, role: &Map.get(@roles, &1, "delegate"))
    r
  end

  setup do
    db = Path.join(test_dir(), "records.db")
    %{r: start(db), db: db}
  end

  defp made(r, words) do
    for word <- words, into: %{} do
      {:ok, rec} = Records.create(r, "m", %{kind: "feature", title: word})
      {word, rec.key}
    end
  end

  # A container with those members, linked in turn by a main.
  defp box(r, words) do
    k = made(r, ["box" | words])
    for w <- words, do: {:ok, :written} = Records.link(r, "m", k["box"], "contains", k[w])
    k
  end

  defp rows(r, box) do
    {:ok, %{records: rows}} = Records.list(r, %{linked: %{key: box, type: "contains"}})
    rows
  end

  # The titles in order, a member the operator placed with a `*`.
  defp order(r, box) do
    for m <- rows(r, box), do: m.title <> if(m.placed_by == "operator", do: "*", else: "")
  end

  defp seen(r) do
    {:ok, %{seen: seen}} = Records.list(r, %{limit: 1})
    seen
  end

  defp facts(r, since) do
    {:ok, %{facts: facts}} = Records.changes(r, :all, since: since)
    facts
  end

  defp slots(db) do
    {:ok, file} = Store.open(db, "")
    rows = Store.query(file, "SELECT container, member FROM record_slots", [])
    :ok = Exqlite.Sqlite3.close(file)
    rows
  end

  test "the operator's place is shown and holds against a main", %{r: r} do
    %{"box" => box, "a" => a, "b" => b, "c" => c} = box(r, ~w(a b c d))
    assert {:ok, :placed} = Records.place(r, "op", box, c, %{before: b})
    assert order(r, box) == ~w(a c* b d)

    # Not moved, even to where it stands, not unlinked, by a main or a delegate.
    since = seen(r)
    refused = {:refused, {:operator_placed, [c]}}
    assert refused == Records.place(r, "m", box, c, %{last: true})
    assert refused == Records.place(r, "m", box, c, %{before: b})
    assert refused == Records.unlink(r, "m", box, "contains", c)
    assert refused == Records.unlink(r, "any", box, "contains", c)

    # No other member crosses it, either way; on one side they move freely.
    assert refused == Records.place(r, "m", box, a, %{last: true})
    assert refused == Records.place(r, "m", box, b, %{before: a})
    assert refused == Records.place(r, "m", box, b, %{before: c})
    assert facts(r, since) == []
    assert {:ok, :placed} = Records.place(r, "m", box, b, %{last: true})
    assert order(r, box) == ~w(a c* d b)

    # The operator crosses it, and moves it again.
    assert {:ok, :placed} = Records.place(r, "op", box, a, %{last: true})
    assert {:ok, :placed} = Records.place(r, "op", box, c, %{last: true})
    assert order(r, box) == ~w(d b a* c*)
  end

  test "a move past several placed members names each, in order", %{r: r} do
    %{"box" => box, "a" => a, "b" => b, "c" => c, "d" => d} = box(r, ~w(a b c d))
    for k <- [c, b], do: {:ok, :placed} = Records.place(r, "op", box, k, %{before: d})
    assert order(r, box) == ~w(a c* b* d)
    assert {:refused, {:operator_placed, [^c, ^b]}} = Records.place(r, "m", box, d, %{before: a})
    assert {:refused, {:operator_placed, [^c]}} = Records.place(r, "m", box, a, %{before: b})
  end

  test "a place where the member stands is the operator's once, with one fact", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    since = seen(r)
    assert {:ok, :already} = Records.place(r, "m", box, a, %{before: b})
    assert {:ok, :placed} = Records.place(r, "op", box, a, %{before: b})
    assert {:ok, :already} = Records.place(r, "op", box, a, %{before: b})
    assert [%{fact: "placed", by: "op", key: ^a, other: ^box, before: ^b}] = facts(r, since)
    assert order(r, box) == ~w(a* b)
  end

  test "only a position the operator names in a link is a place", %{r: r} do
    %{"box" => box, "a" => a} = box(r, ~w(a))
    k = made(r, ~w(x y z))
    assert {:ok, :written} = Records.link(r, "op", box, "contains", k["x"])
    assert {:ok, :written} = Records.link(r, "op", box, "contains", k["y"], last: true)
    assert {:ok, :written} = Records.link(r, "op", box, "contains", k["z"], before: a)
    assert order(r, box) == ~w(z* a x y*)

    # A link that is there already places nothing.
    assert {:ok, :already} = Records.link(r, "op", box, "contains", a, last: true)
    assert order(r, box) == ~w(z* a x y*)
  end

  test "the operator releases a place, and the member keeps its position", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    %{"x" => x} = made(r, ["x"])
    {:ok, :placed} = Records.place(r, "op", box, b, %{before: a})
    since = seen(r)

    for {by, member, change, why} <- [
          {"m", b, %{release: true}, {:operator_placed, [b]}},
          {"m", a, %{release: true}, :operator_only},
          {"any", b, %{release: true}, {:not_a_mover, "any"}},
          {"op", x, %{release: true}, {:not_in, %{container: box, member: x}}},
          {"op", b, %{release: false}, {:bad, :change}},
          {"op", b, %{release: true, last: true}, {:bad, :change}},
          {"op", b, %{release: true, reason: 1}, {:bad, :reason}}
        ],
        do: assert({:refused, ^why} = Records.place(r, by, box, member, change))

    assert {:ok, :already} = Records.place(r, "op", box, a, %{release: true})
    assert facts(r, since) == []

    assert {:ok, :released} = Records.place(r, "op", box, b, %{release: true, reason: "yours"})
    assert [%{fact: "released", by: "op", key: ^b, other: ^box} = fact] = facts(r, since)
    assert %{before: nil, reason: "yours"} = fact
    assert order(r, box) == ~w(b a)
    assert {:ok, :placed} = Records.place(r, "m", box, b, %{last: true})
  end

  test "a refused block order names the members the operator placed", %{r: r} do
    %{"box" => box, "a" => a, "b" => b, "c" => c} = box(r, ~w(a b c))
    {:ok, :placed} = Records.place(r, "op", box, b, %{before: c})

    assert {:refused, {:block_order, %{pairs: [{^b, ^a}], placed: [^b]}}} =
             Records.link(r, "m", b, "blocks", a)

    assert {:refused, {:block_order, %{placed: []}}} = Records.link(r, "m", c, "blocks", a)

    # A main's move against both rules is told of the links first, and who placed them.
    {:ok, :written} = Records.link(r, "m", b, "blocks", c)

    assert {:refused, {:block_order, %{pairs: [{^b, ^c}], placed: [^b]}}} =
             Records.place(r, "m", box, c, %{before: a})

    # The links hold against the operator too.
    assert {:refused, {:block_order, %{placed: [^b]}}} =
             Records.place(r, "op", box, b, %{last: true})
  end

  test "an unlink and a link again cross no placed member", %{r: r, db: db} do
    %{"box" => box, "a" => a, "b" => b, "c" => c, "d" => d} = box(r, ~w(a b c d))
    {:ok, :placed} = Records.place(r, "op", box, b, %{before: c})
    assert {:ok, :removed} = Records.unlink(r, "m", box, "contains", a)
    assert order(r, box) == ~w(b* c d)
    assert [_] = slots(db)

    # Unlinked, it is no member: not placed, nor named.
    assert {:refused, {:not_in, _}} = Records.place(r, "op", box, a, %{last: true})
    assert {:refused, {:not_in, _}} = Records.place(r, "m", box, c, %{before: a})

    # Not to the other side, with or without a position; the members move meanwhile.
    {:ok, :placed} = Records.place(r, "m", box, d, %{before: c})
    refused = {:refused, {:operator_placed, [b]}}
    assert refused == Records.link(r, "m", box, "contains", a)
    assert refused == Records.link(r, "any", box, "contains", a, last: true)
    assert {:ok, :written} = Records.link(r, "m", box, "contains", a, before: b)
    assert order(r, box) == ~w(a b* d c)
    assert slots(db) == []

    # The operator's own link goes anywhere, and a record never there does too.
    {:ok, :removed} = Records.unlink(r, "m", box, "contains", a)
    assert {:ok, :written} = Records.link(r, "op", box, "contains", a)
    %{"x" => x} = made(r, ["x"])
    assert {:ok, :written} = Records.link(r, "m", box, "contains", x, before: b)
    assert order(r, box) == ~w(x b* d c a)
    assert slots(db) == []
  end

  test "slots at the end stay before a member added after them", %{r: r} do
    %{"box" => box, "a" => a, "b" => b, "c" => c} = box(r, ~w(a b c))
    %{"x" => x} = made(r, ["x"])
    {:ok, :placed} = Records.place(r, "op", box, a, %{before: b})
    for k <- [b, c], do: {:ok, :removed} = Records.unlink(r, "m", box, "contains", k)
    {:ok, :written} = Records.link(r, "op", box, "contains", x, last: true)

    for k <- [b, c] do
      assert {:refused, {:operator_placed, [^x]}} = Records.link(r, "m", box, "contains", k)
      assert {:ok, :written} = Records.link(r, "m", box, "contains", k, before: x)
    end

    assert order(r, box) == ~w(a* b c x*)
  end

  test "a slot stays on its side when members are put before the placed one", %{r: r} do
    %{"box" => box, "a" => a, "b" => b, "c" => c, "d" => d} = box(r, ~w(a b c d))
    {:ok, :placed} = Records.place(r, "op", box, a, %{before: b})
    {:ok, :removed} = Records.unlink(r, "m", box, "contains", b)
    # Two new places before `a`: it now stands where the slot stood, and past it.
    for k <- [c, d], do: {:ok, :placed} = Records.place(r, "op", box, k, %{before: a})
    for k <- [c, d], do: {:ok, :released} = Records.place(r, "op", box, k, %{release: true})

    assert {:refused, {:operator_placed, [^a]}} =
             Records.link(r, "m", box, "contains", b, before: a)

    assert {:ok, :written} = Records.link(r, "m", box, "contains", b)
    assert order(r, box) == ~w(c d a* b)
  end

  test "the slots go with the last placed member, however it goes", %{r: r, db: db} do
    ways = [
      &Records.place(r, "op", &1, &2, %{release: true}),
      &Records.unlink(r, "op", &1, "contains", &2),
      fn _box, b -> Records.delete(r, "op", b, nil) end
    ]

    for way <- ways do
      %{"box" => box, "a" => a, "b" => b, "c" => c} = box(r, ~w(a b c))
      for k <- [b, c], do: {:ok, :placed} = Records.place(r, "op", box, k, %{last: true})
      {:ok, :removed} = Records.unlink(r, "m", box, "contains", a)
      assert {:ok, _} = way.(box, c)
      assert [_] = slots(db)
      assert {:ok, _} = way.(box, b)
      assert slots(db) == []
      # With no place left to hold, it is linked anywhere.
      assert {:ok, :written} = Records.link(r, "m", box, "contains", a, last: true)
    end
  end

  test "an operator's unlink leaves no slot, nor does one with no placed member", %{r: r, db: db} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    {:ok, :removed} = Records.unlink(r, "m", box, "contains", a)
    assert slots(db) == []
    {:ok, :written} = Records.link(r, "m", box, "contains", a)
    {:ok, :placed} = Records.place(r, "op", box, b, %{before: a})
    {:ok, :removed} = Records.unlink(r, "op", box, "contains", a)
    assert slots(db) == []
  end

  test "a deleted member or container holds nothing", %{r: r, db: db} do
    %{"box" => box, "a" => a, "b" => b, "c" => c} = box(r, ~w(a b c))
    for k <- [b, c], do: {:ok, :placed} = Records.place(r, "op", box, k, %{last: true})
    {:ok, _} = Records.delete(r, "op", b, nil)

    # `a` crosses where `b` stood, not `c`; anyone unlinks the tombstone, which leaves no slot.
    assert {:refused, {:operator_placed, [^c]}} = Records.place(r, "m", box, a, %{last: true})
    assert {:ok, :removed} = Records.unlink(r, "any", box, "contains", b)
    assert slots(db) == []

    {:ok, _} = Records.delete(r, "op", box, nil)
    assert {:ok, :removed} = Records.unlink(r, "m", box, "contains", c)
  end

  test "places and slots outlive a restart, and a link an older version wrote", %{r: r, db: db} do
    %{"box" => box, "a" => a, "b" => b, "c" => c} = box(r, ~w(a b c))
    made(r, ["x"])
    {:ok, :placed} = Records.place(r, "op", box, b, %{before: c})
    for k <- [a, c], do: {:ok, :removed} = Records.unlink(r, "m", box, "contains", k)
    GenServer.stop(r)
    r = start(db)
    assert order(r, box) == ~w(b*)
    GenServer.stop(r)

    # An older version links `c` again and `x` new, with no place, and knows no slot.
    {:ok, file} = Store.open(db, "")

    for id <- [4, 5],
        do:
          Store.insert(file, "record_links",
            from_id: 1,
            to_id: id,
            type: "contains",
            by: "m",
            at: 1
          )

    :ok = Exqlite.Sqlite3.close(file)
    r = start(db)
    assert order(r, box) == ~w(b* c x)
    assert slots(db) == [[1, 2]]
    assert {:refused, {:operator_placed, [^b]}} = Records.link(r, "m", box, "contains", a)
    assert {:ok, :written} = Records.link(r, "m", box, "contains", a, before: b)
    assert order(r, box) == ~w(a b* c x)
  end

  # The model's two ghosts (`opPins`, `sides`), kept from the acts and the order shown alone.
  defp act do
    item = integer(0..3)
    by = member_of(~w(op m m m))
    at = one_of([constant(:last), item])

    frequency([
      {3, tuple({constant(:in), by, item, one_of([constant(:any), at])})},
      {5, tuple({constant(:place), by, item, at})},
      {3, tuple({constant(:out), by, item, constant(nil)})},
      {1, tuple({constant(:release), by, item, constant(nil)})},
      {1, tuple({constant(:delete), constant("op"), item, constant(nil)})},
      {1, tuple({member_of([:block, :unblock]), by, item, item})}
    ])
  end

  defp run(r, box, k, {act, by, x, y}) do
    opts =
      if is_integer(y), do: [before: elem(k, y)], else: if(y == :last, do: [last: true], else: [])

    x = elem(k, x)

    case act do
      :in -> Records.link(r, by, box, "contains", x, opts)
      :place -> Records.place(r, by, box, x, Map.new(opts))
      :out -> Records.unlink(r, by, box, "contains", x)
      :release -> Records.place(r, by, box, x, %{release: true})
      :delete -> Records.delete(r, by, x, nil)
      :block -> Records.link(r, by, x, "blocks", elem(k, y))
      :unblock -> Records.unlink(r, by, x, "blocks", elem(k, y))
    end
  end

  defp pins(pins, {act, "op", x, y}, answer, k) do
    x = elem(k, x)

    cond do
      act == :place and match?({:ok, _}, answer) -> MapSet.put(pins, x)
      act == :in and y != :any and answer == {:ok, :written} -> MapSet.put(pins, x)
      act in [:out, :release, :delete] and match?({:ok, _}, answer) -> MapSet.delete(pins, x)
      true -> pins
    end
  end

  defp pins(pins, _act, _answer, _k), do: pins

  # Each pair of `keys` in order, as `{before, after}`.
  defp pairs(keys),
    do: for({a, i} <- Enum.with_index(keys), b <- Enum.drop(keys, i + 1), do: {a, b})

  # The placed members a main's move of the shown member `x` would cross.
  defp crossing(keys, pins, x, y) do
    rest = List.delete(keys, x)
    i = if y == :last, do: length(rest), else: Enum.find_index(rest, &(&1 == y))
    now = pairs(List.insert_at(rest, i, x))
    for p <- rest, p in pins, {p, x} in pairs(keys) != {p, x} in now, do: p
  end

  property "no act of another caller changes a side of a member the operator placed", %{r: r} do
    check all(acts <- list_of(act(), min_length: 5, max_length: 30), max_runs: 40) do
      %{"box" => box} = made = made(r, ~w(box a b c d))
      k = List.to_tuple(for w <- ~w(a b c d), do: made[w])
      for i <- 0..2, do: {:ok, :written} = Records.link(r, "m", box, "contains", elem(k, i))
      keys = for m <- rows(r, box), do: m.key

      Enum.reduce(acts, {keys, MapSet.new(), []}, fn {act, by, x, y} = step,
                                                     {keys, pins, sides} ->
        answer = run(r, box, k, step)
        moved = elem(k, x)

        # A main's place is refused for exactly the members it would cross.
        if act == :place and by == "m" and moved in keys and moved not in pins do
          to = if is_integer(y), do: elem(k, y), else: y

          crossed =
            if to == :last or (to in keys and to != moved), do: crossing(keys, pins, moved, to)

          case answer do
            {:refused, {:operator_placed, named}} -> assert named == crossed
            {:ok, _} -> assert crossed == []
            {:refused, _} -> :ok
          end
        end

        rows = rows(r, box)
        now = for m <- rows, do: m.key
        pins = pins(pins, step, answer, k)
        placed = for m <- rows, m.placed_by == "operator", into: MapSet.new(), do: m.key
        assert placed == pins, inspect({step, answer})

        old = if by == "op", do: Enum.reject(sides, fn {a, b} -> moved in [a, b] end), else: sides
        sides = for {a, b} <- Enum.uniq(old ++ pairs(now)), a in pins or b in pins, do: {a, b}
        for {a, b} <- sides, do: refute({b, a} in sides, inspect({step, answer, now}))
        {now, pins, sides}
      end)
    end
  end
end
