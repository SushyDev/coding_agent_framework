defmodule CodingAgentFramework.Records.PlanTest do
  # F-883 (`RecordPlans.tla`): one plan is written all or none, once under its key, and never over
  # a change its caller did not read.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Records
  alias CodingAgentFramework.Records.Plan

  doctest Plan

  @roles %{"op" => "operator", "m" => "main", "m2" => "main"}

  defp start(db, more \\ []) do
    test = self()
    opts = [db: db, role: &Map.get(@roles, &1, "delegate"), notify: &send(test, {:cue, &1})]
    {:ok, r} = Records.start_link(opts ++ more)
    r
  end

  setup do
    db = Path.join(test_dir(), "records.db")
    %{r: start(db), db: db}
  end

  defp made(r, words, project \\ "app") do
    for word <- words, into: %{} do
      {:ok, rec} = Records.create(r, "m", %{kind: "feature", title: word, project: project})
      {word, rec.key}
    end
  end

  defp box(r, words) do
    k = made(r, ["box" | words])
    for w <- words, do: {:ok, :written} = Records.link(r, "m", k["box"], "contains", k[w])
    k
  end

  defp order(r, box) do
    {:ok, %{records: rows}} = Records.list(r, %{linked: %{key: box, type: "contains"}})
    Enum.map(rows, & &1.title)
  end

  defp seen(r) do
    {:ok, %{seen: seen}} = Records.list(r, %{limit: 1})
    seen
  end

  defp facts(r, since, project \\ :all) do
    {:ok, %{facts: facts}} = Records.changes(r, project, since: since, limit: 200)
    facts
  end

  defp plan(r, steps, more \\ %{}) do
    by = more[:by] || "m"
    plan = %{key: "k#{System.unique_integer()}", project: "app", seen: seen(r), steps: steps}
    Records.plan(r, by, Map.merge(plan, Map.delete(more, :by)))
  end

  defp edit(key, title), do: %{act: "edit", key: key, title: title, reason: "r"}

  defp create(title, more \\ %{}),
    do:
      Map.merge(
        %{act: "create", kind: "feature", title: title, project: "app", reason: "r"},
        more
      )

  # Drops the cues so far.
  defp quiet do
    receive do
      {:cue, _} -> quiet()
    after
      0 -> :ok
    end
  end

  test "a plan creates, links, places, edits and moves in one write, with its reasons", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    before = seen(r)
    quiet()

    steps = [
      %{act: "create", kind: "feature", title: "new", project: "app", ref: "n", reason: "split"},
      %{act: "link", from: box, type: "contains", to: %{ref: "n"}, before: b, reason: "its part"},
      %{act: "link", from: %{ref: "n"}, type: "blocks", to: b, reason: "needs it"},
      %{act: "place", container: box, member: a, before: %{ref: "n"}, reason: "same place"},
      %{act: "place", container: box, member: a, last: true, reason: "later"},
      %{act: "edit", key: %{ref: "n"}, body: "text", reason: "say more"},
      %{act: "move", key: a, to: "research", priority: 2, reason: "unclear"},
      %{act: "unlink", from: box, type: "contains", to: b, reason: "out"}
    ]

    assert {:ok, %{refs: %{"n" => n}, facts: {first, last}, seen: last, again: false}} =
             plan(r, steps)

    assert order(r, box) == ~w(new a)
    assert first == before + 1

    # One fact a step but the one that was so already, each with its step's reason.
    facts = facts(r, before)
    assert Enum.map(facts, & &1.id) == Enum.to_list(first..last)

    assert Enum.map(facts, &{&1.fact, &1.key, &1.reason}) == [
             {"created", n, "split"},
             {"linked", box, "its part"},
             {"linked", n, "needs it"},
             {"placed", a, "later"},
             {"edited", n, "say more"},
             {"moved", a, "unclear"},
             {"unlinked", box, "out"}
           ]

    assert Enum.all?(facts, &(&1.by == "m"))

    # One cue for the whole plan.
    assert_receive {:cue, %{topic: "records", ids: ids}}
    assert length(ids) == 4
    refute_received {:cue, _}

    # A single act after it has no reason of the plan's.
    {:ok, :written} = Records.link(r, "m", box, "contains", b, last: true)
    assert %{fact: "linked", reason: nil} = List.last(facts(r, last))
  end

  test "a refused step undoes the ones before it", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    {:ok, :written} = Records.link(r, "m", a, "blocks", b)
    before = seen(r)
    quiet()

    good = [
      create("new", %{ref: "n"}),
      edit(a, "other"),
      %{act: "unlink", from: a, type: "blocks", to: b, reason: "r"}
    ]

    place = %{act: "place", container: box, member: a, reason: "r"}

    for {bad, why} <- [
          {edit("FEAT-99", "x"), {:no_record, "FEAT-99"}},
          {%{act: "move", key: a, to: "landed", reason: "r"}, :not_allowed},
          {%{act: "move", key: a, reason: "r"}, {:bad, :change}},
          {%{act: "edit", key: a, title: "two\nlines", reason: "r"}, {:bad, :title}},
          {%{act: "edit", key: a, title: %{ref: "n"}, reason: "r"}, {:bad, :title}},
          {%{act: "link", from: b, type: "contains", to: box, reason: "r"},
           {:cycle, [b, box, b]}},
          {Map.put(place, :before, a), {:bad, :before}},
          {%{act: "link", from: b, type: "owns", to: a, reason: "r"}, {:bad, :type}},
          {create("x", %{kind: "epic"}), {:bad, :kind}}
        ] do
      assert {:refused, {:step, 3, reason}} = plan(r, good ++ [bad], %{key: "same"})
      if why == :not_allowed, do: assert({:not_allowed, _} = reason), else: assert(reason == why)
    end

    assert facts(r, before) == []
    assert order(r, box) == ~w(a b)
    assert {:refused, {:no_record, _}} = Records.lookup(r, "FEAT-4")
    refute_received {:cue, _}

    # A refused plan keeps no key, and used up no number.
    assert {:ok, %{refs: %{"n" => "FEAT-4"}}} = plan(r, good, %{key: "same"})
  end

  test "each step is checked on what the ones before it wrote", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    {:ok, :written} = Records.link(r, "m", a, "blocks", b)
    place = %{act: "place", container: box, member: b, before: a, reason: "r"}
    unlink = %{act: "unlink", from: a, type: "blocks", to: b, reason: "r"}
    link = %{act: "link", from: b, type: "blocks", to: a, reason: "r"}

    assert {:refused, {:step, 0, {:block_order, _}}} = plan(r, [place, unlink, link])
    assert {:refused, {:step, 1, {:block_order, _}}} = plan(r, [unlink, link, place])
    assert {:ok, %{facts: {_, _}}} = plan(r, [unlink, place, link])
    assert order(r, box) == ~w(b a)
  end

  test "the operator's places hold against a main's plan, an unlink and a link in it too", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    place = %{act: "place", container: box, member: b, last: true, reason: "here"}
    assert {:ok, %{facts: {id, id}}} = plan(r, [place], %{by: "op"})
    held = {:operator_placed, [b]}

    out = %{act: "unlink", from: box, type: "contains", to: a, reason: "r"}
    back = %{act: "link", from: box, type: "contains", to: a, last: true, reason: "r"}
    assert {:refused, {:step, 1, ^held}} = plan(r, [out, back])
    assert {:refused, {:step, 0, ^held}} = plan(r, [place])
    release = %{act: "place", container: box, member: b, release: true, reason: "r"}
    assert {:refused, {:step, 0, ^held}} = plan(r, [release])
    assert {:ok, _} = plan(r, [release], %{by: "op"})
    assert {:ok, _} = plan(r, [out, back])
    assert order(r, box) == ~w(b a)
  end

  test "the same plan again answers as before and writes nothing", %{r: r, db: db} do
    %{"a" => a, "b" => b} = made(r, ~w(a b))
    steps = [create("new", %{ref: "n"}), edit(a, "other")]
    since = seen(r)
    sent = %{key: "p1", project: "app", seen: since, steps: steps}
    assert {:ok, %{again: false} = first} = Records.plan(r, "m", sent)
    quiet()

    # Its own facts are newer than the `seen` it was sent with, and others came since.
    {:ok, _} = Records.edit(r, "m", a, %{title: "third"})
    quiet()
    newest = seen(r)
    assert {:ok, again} = Records.plan(r, "m", sent)
    assert again == %{first | again: true}
    assert {:ok, ^again} = Records.plan(r, "m", %{sent | seen: newest})
    refute_received {:cue, _}
    assert seen(r) == newest

    for {by, steps} <- [{"m2", steps}, {"m", [edit(b, "x")]}, {"m", Enum.reverse(steps)}],
        do: assert({:refused, {:key_taken, "p1"}} = Records.plan(r, by, %{sent | steps: steps}))

    # And after a restart.
    GenServer.stop(r)
    r = start(db)
    assert {:ok, ^again} = Records.plan(r, "m", sent)
    assert seen(r) == newest
  end

  test "a plan that finds all as it is has no facts, and is kept", %{r: r} do
    %{"a" => a} = made(r, ~w(a))
    now = seen(r)
    assert {:ok, %{facts: nil, refs: %{}, seen: ^now}} = plan(r, [edit(a, "a")], %{key: "p"})
    {:ok, _} = Records.edit(r, "m", a, %{title: "b"})
    assert {:ok, %{facts: nil, again: true}} = plan(r, [edit(a, "a")], %{key: "p"})
  end

  test "each step is refused by a newer fact of what it changes, and by no other", %{r: r} do
    %{"box" => box, "a" => a, "b" => b, "c" => c} =
      box(r, ~w(a b))
      |> Map.merge(made(r, ["c"]))

    {:ok, :written} = Records.link(r, "m", a, "relates", c)

    step = fn act, more -> Map.merge(%{act: act, reason: "r"}, Map.new(more)) end

    # Each step, and what it changes.
    steps = [
      {edit(a, "x"), {a, :text}},
      {step.("move", key: a, to: "research"), {a, :status}},
      {step.("move", key: a, priority: 7), {a, :priority}},
      {step.("link", from: box, type: "contains", to: c), {box, :members}},
      {step.("unlink", from: box, type: "contains", to: b), {box, :members}},
      {step.("place", container: box, member: b, before: a), {box, :members}},
      {step.("link", from: a, type: "blocks", to: b), {a, {:link, "blocks"}}},
      {step.("unlink", from: a, type: "relates", to: c), {a, {:link, "relates"}}},
      # The other way round it is another link.
      {step.("link", from: c, type: "relates", to: a), {c, {:link, "relates"}}}
    ]

    # Each write, and what it changes. They keep `a` before `b`, which it blocks at the end.
    writes = [
      {{a, :text}, fn -> Records.edit(r, "m", a, %{title: "y"}) end},
      {{a, :status}, fn -> Records.move(r, "m", a, %{to: "blocked", reason: "r"}) end},
      {{a, :priority}, fn -> Records.move(r, "m", a, %{priority: 3}) end},
      {{box, :members}, fn -> Records.place(r, "op", box, b, %{last: true}) end},
      {{box, :members}, fn -> Records.place(r, "op", box, b, %{release: true}) end},
      {{box, :members}, fn -> Records.unlink(r, "m", box, "contains", a) end},
      {{box, :members}, fn -> Records.link(r, "m", box, "contains", a, before: b) end},
      {{a, {:link, "blocks"}}, fn -> Records.link(r, "m", a, "blocks", b) end},
      {{a, {:link, "relates"}}, fn -> Records.unlink(r, "m", a, "relates", c) end},
      {{c, {:link, "relates"}}, fn -> Records.link(r, "m", c, "relates", a) end},
      # Of other records.
      {nil, fn -> Records.edit(r, "m", b, %{title: "z"}) end},
      {nil, fn -> Records.link(r, "m", b, "relates", a) end},
      {nil, fn -> Records.link(r, "m", c, "contains", b) end}
    ]

    for {wrote, write} <- writes do
      since = seen(r)
      assert {:ok, _} = write.()
      newest = seen(r)
      assert newest == since + 1

      for {step, {key, part} = changes} <- steps do
        # A last step that is always refused, so nothing is written here.
        answer = plan(r, [step, edit("FEAT-99", "x")], %{seen: since})

        if wrote == changes do
          parts = [%{step: 0, key: key, part: part, fact: newest}]
          assert answer == {:refused, {:changed, %{newest: newest, parts: parts}}}
        else
          assert {:refused, {:step, _, _}} = answer
        end
      end
    end
  end

  test "a type changed since refuses a move of the type alone", %{db: db} do
    r = start(db <> "2", types: ["bug", "task"])

    {:ok, %{key: a}} =
      Records.create(r, "m", %{kind: "feature", title: "a", type: "bug", project: "app"})

    since = seen(r)
    {:ok, _} = Records.move(r, "m", a, %{type: "task"})
    move = %{act: "move", key: a, reason: "r"}

    assert {:refused, {:changed, %{parts: [%{part: :type}]}}} =
             plan(r, [Map.put(move, :type, "bug")], %{seen: since})

    assert {:ok, _} = plan(r, [Map.put(move, :priority, 1)], %{seen: since})
  end

  test "all the parts that changed are named, and a record the plan makes has none", %{r: r} do
    %{"box" => box, "a" => a, "b" => b} = box(r, ~w(a b))
    since = seen(r)
    {:ok, _} = Records.edit(r, "m2", a, %{title: "x"})
    {:ok, :placed} = Records.place(r, "m2", box, a, %{last: true})
    first = seen(r) - 1

    steps = [
      create("n", %{ref: "n"}),
      edit(%{ref: "n"}, "m"),
      edit(a, "y"),
      edit(b, "z"),
      %{act: "link", from: box, type: "contains", to: %{ref: "n"}, reason: "r"},
      %{act: "place", container: box, member: b, last: true, reason: "r"}
    ]

    assert {:refused, {:changed, %{newest: newest, parts: parts}}} =
             plan(r, steps, %{seen: since})

    assert newest == first + 1

    assert parts == [
             %{step: 2, key: a, part: :text, fact: first},
             %{step: 4, key: box, part: :members, fact: newest},
             %{step: 5, key: box, part: :members, fact: newest}
           ]

    # The caller reads on, and plans again.
    {:ok, %{next: next, more: false}} = Records.changes(r, "app", since: since)
    assert {:ok, _} = plan(r, steps, %{seen: next})
  end

  test "a plan changes only what its project's changes show", %{r: r} do
    %{"box" => box, "a" => a} = box(r, ~w(a))
    %{"s" => s, "t" => t} = made(r, ~w(s t), "site")
    %{"none" => none} = made(r, ["none"], nil)
    link = fn from, type, to -> %{act: "link", from: from, type: type, to: to, reason: "r"} end
    away = fn key -> {:refused, {:step, 1, {:other_project, key}}} end

    for {step, key} <- [
          {edit(s, "x"), s},
          {edit(none, "x"), none},
          {link.(s, "blocks", t), s},
          {link.(s, "contains", a), s},
          {%{act: "place", container: s, member: a, last: true, reason: "r"}, s}
        ],
        do: assert(away.(key) == plan(r, [edit(a, "a"), step]))

    assert {:refused, {:step, 0, {:bad, :project}}} = plan(r, [create("x", %{project: "site"})])
    assert {:refused, {:step, 0, {:bad, :project}}} = plan(r, [Map.delete(create("x"), :project)])

    # A link with one end in it is its own, a `contains` by its container.
    assert {:ok, _} = plan(r, [link.(s, "blocks", a), link.(box, "contains", t)])
    assert {:ok, _} = plan(r, [edit(none, "x")], %{project: nil})

    assert {:ok, _} =
             plan(r, [edit(s, "x"), edit(a, "x"), create("x", %{project: "new"})], %{
               project: :all
             })
  end

  test "`seen` after a plan is its last fact only when its caller read all before it", %{r: r} do
    %{"a" => a, "b" => b} = made(r, ~w(a b))
    %{"s" => s} = made(r, ["s"], "site")
    since = seen(r)

    # Another project's fact is none of its own.
    {:ok, _} = Records.edit(r, "m2", s, %{title: "x"})
    assert {:ok, %{facts: {_, last}, seen: last}} = plan(r, [edit(a, "1")], %{seen: since})

    # A fact of its project that it did not read and does not touch: `seen` stays before it.
    {:ok, _} = Records.edit(r, "m2", b, %{title: "x"})

    assert {:ok, %{facts: {_, _}, seen: ^last}} =
             plan(r, [edit(create_key(r), "2")], %{seen: last})

    assert "edited" in for(%{key: ^b, fact: f} <- facts(r, last, "app"), do: f)
  end

  test "a link from another project, changed by another caller, holds `seen` back", %{r: r} do
    %{"a" => a, "b" => b} = made(r, ~w(a b))
    %{"s" => s} = made(r, ["s"], "site")
    {:ok, :written} = Records.link(r, "m", s, "blocks", a)
    since = seen(r)

    # The fact is of `s`, in the other project, and names `a` in this one.
    {:ok, _} = Records.unlink(r, "m2", s, "blocks", a)
    assert [%{id: id, project: "site", other_project: "app"}] = facts(r, since, "app")
    assert {:ok, %{seen: ^since}} = plan(r, [edit(b, "x")], %{seen: since})

    link = %{act: "link", from: s, type: "blocks", to: a, reason: "r"}
    assert {:refused, {:changed, %{newest: ^id, parts: [part]}}} = plan(r, [link], %{seen: since})
    assert part == %{step: 0, key: s, part: {:link, "blocks"}, fact: id}
  end

  # A record written before, which no fact since `seen` edits.
  defp create_key(r) do
    {:ok, %{records: rows}} = Records.list(r, %{project: "app"})
    hd(rows).key
  end

  test "a plan out of shape is refused before anything is read or written", %{r: r} do
    %{"a" => a} = made(r, ~w(a))
    now = seen(r)
    ok = %{key: "k", project: "app", seen: now, steps: [edit(a, "x")]}

    for {plan, why} <- [
          {[], {:bad, :plan}},
          {Map.delete(ok, :key), {:bad, :key}},
          {%{ok | key: " "}, {:bad, :key}},
          {Map.delete(ok, :project), {:bad, :project}},
          {%{ok | project: ""}, {:bad, :project}},
          {%{ok | seen: -1}, {:bad, :seen}},
          {%{ok | seen: now + 1}, {:bad, :seen}},
          {%{ok | steps: []}, {:bad, :steps}},
          {%{ok | steps: [1]}, {:bad, :steps}}
        ],
        do: assert({:refused, ^why} = Records.plan(r, "m", plan))

    assert {:refused, {:not_a_mover, "any"}} = Records.plan(r, "any", ok)
    assert {:refused, {:bad, :by}} = Records.plan(r, "", ok)

    for {step, why} <- [
          {%{act: "delete", key: a, reason: "r"}, {:bad, :act}},
          {%{key: a, reason: "r"}, {:bad, :act}},
          {Map.delete(edit(a, "x"), :reason), {:no_reason, "edit"}},
          {%{edit(a, "x") | reason: " "}, {:no_reason, "edit"}},
          {Map.delete(edit(a, "x"), :key), {:bad, :key}},
          {edit(1, "x"), {:bad, :key}},
          {edit(%{ref: 1}, "x"), {:bad, :key}},
          {edit(%{ref: "n"}, "x"), {:no_ref, "n"}},
          {Map.put(edit(a, "x"), :name, "y"), {:bad, :name}},
          {Map.put(create("x"), :asked, true), {:bad, :asked}},
          {create("x", %{ref: ""}), {:bad, :ref}},
          {%{act: "place", container: a, member: a, before: nil, reason: "r"}, {:bad, :before}}
        ],
        do: assert({:refused, {:step, 0, ^why}} = plan(r, [step]))

    twice = [create("x", %{ref: "n"}), create("y", %{ref: "n"})]
    assert {:refused, {:step, 1, {:ref_taken, "n"}}} = plan(r, twice)
    later = [edit(%{ref: "n"}, "z"), create("x", %{ref: "n"})]
    assert {:refused, {:step, 0, {:no_ref, "n"}}} = plan(r, later)
    assert seen(r) == now
  end

  test "each limit names itself and the number given, while another holds the lock", %{
    r: r,
    db: db
  } do
    %{"a" => a} = made(r, ~w(a))
    now = seen(r)
    %{steps: 50, bodies: 1_048_576} = Plan.limits()
    body = fn bytes -> Map.put(edit(a, "x"), :body, String.duplicate("b", bytes)) end
    at = [body.(262_144), body.(262_144), body.(262_144), body.(262_144)]

    # Held by another, the lock is not waited for: the limits are checked before it is taken.
    {:ok, other} = CodingAgentFramework.Store.open(db, "")
    :ok = Exqlite.Sqlite3.execute(other, "BEGIN IMMEDIATE")
    many = List.duplicate(edit(a, "x"), 51)
    large = [create("n", %{body: "b"}) | at]
    sent = %{key: "k", project: "app", seen: now}

    assert {:refused, {:too_many, %{steps: 51, max: 50}}} =
             Records.plan(r, "m", Map.put(sent, :steps, many))

    assert {:refused, {:too_large, %{bodies: 1_048_577, max: 1_048_576}}} =
             Records.plan(r, "m", Map.put(sent, :steps, large))

    :ok = Exqlite.Sqlite3.execute(other, "ROLLBACK")
    :ok = Exqlite.Sqlite3.close(other)
    assert seen(r) == now
    assert {:ok, _} = plan(r, at)
    assert {:ok, _} = plan(r, List.duplicate(edit(a, "y"), 50))
  end

  # Each step of a plan does what its single act does: the same steps, sent one by one to a second
  # instance, stop at the same one for the same reason, or leave the same facts. Each run has
  # records of its own; the fact ids of the two part once a plan is refused.
  property "a plan writes what its steps do one by one, or nothing", %{db: db} do
    [x, y] = for side <- 1..2, do: start("#{db}-#{side}")
    item = integer(0..3)
    at = one_of([constant(%{}), constant(%{last: true}), map(item, &%{before: &1})])

    step =
      frequency([
        {3, tuple({constant("link"), item, at})},
        {2, tuple({constant("unlink"), item, constant(%{})})},
        {4, tuple({constant("place"), item, at})},
        {2, tuple({member_of(["block", "unblock"]), item, item})},
        {2, tuple({member_of(["edit", "move"]), item, item})}
      ])

    check all(
            steps <- list_of(step, min_length: 1, max_length: 7),
            by <- member_of(~w(op m m)),
            max_runs: 40
          ) do
      [k, _] =
        for r <- [x, y] do
          k = box(r, ~w(a b c)) |> Map.merge(made(r, ["d"]))
          {:ok, :placed} = Records.place(r, "op", k["box"], k["b"], %{before: k["c"]})
          k
        end

      keys = List.to_tuple(for w <- ~w(a b c d), do: k[w])
      steps = Enum.map(steps, &step(&1, k["box"], keys))
      [since, since_y] = [seen(x), seen(y)]
      single = one_by_one(y, by, steps)

      case plan(x, steps, %{by: by}) do
        {:ok, answer} ->
          assert single == :ok
          assert shown(x, k["box"], since) == shown(y, k["box"], since_y)
          assert answer.facts == if(seen(x) > since, do: {since + 1, seen(x)})

        {:refused, {:step, i, reason}} ->
          assert single == {i, reason}
          assert seen(x) == since
      end
    end
  end

  defp step({act, i, at}, box, keys) when act in ["link", "place", "unlink"] do
    at = with %{before: j} <- at, do: %{before: elem(keys, j)}
    record = elem(keys, i)

    case act do
      "place" -> %{act: act, container: box, member: record, reason: "r"}
      _ -> %{act: act, from: box, type: "contains", to: record, reason: "r"}
    end
    |> Map.merge(at)
  end

  defp step({act, i, j}, _box, keys) when act in ["block", "unblock"] do
    act = %{"block" => "link", "unblock" => "unlink"}[act]
    %{act: act, from: elem(keys, i), type: "blocks", to: elem(keys, j), reason: "r"}
  end

  defp step({"edit", i, j}, _box, keys), do: edit(elem(keys, i), "t#{j}")

  defp step({"move", i, j}, _box, keys),
    do: %{act: "move", key: elem(keys, i), priority: j, reason: "r"}

  defp one_by_one(r, by, steps) do
    steps
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {step, i} ->
      with {:refused, reason} <- single(r, by, step), do: {i, reason}, else: (_ -> nil)
    end)
  end

  defp single(r, by, %{act: act} = s) do
    case act do
      "link" ->
        Records.link(
          r,
          by,
          s.from,
          s.type,
          s.to,
          s |> Map.take([:before, :last]) |> Map.to_list()
        )

      "unlink" ->
        Records.unlink(r, by, s.from, s.type, s.to)

      "place" ->
        Records.place(r, by, s.container, s.member, Map.take(s, [:before, :last, :reason]))

      "edit" ->
        Records.edit(r, by, s.key, Map.take(s, [:title, :reason]))

      "move" ->
        Records.move(r, by, s.key, Map.take(s, [:priority, :reason]))
    end
  end

  # The list and the facts, without times and ids, and without the reason a single link cannot give.
  defp shown(r, box, since) do
    {:ok, %{records: rows}} = Records.list(r, %{linked: %{key: box, type: "contains"}})

    {for(m <- rows, do: {m.key, m.title, m.priority, m.placed_by}),
     for(f <- facts(r, since), do: Map.drop(f, [:id, :at, :reason]))}
  end
end
