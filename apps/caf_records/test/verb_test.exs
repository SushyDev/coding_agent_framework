defmodule CodingAgentFramework.Records.VerbTest do
  # F-883: the verb's acts `edit`, `place`, `plan` and `changes`, as an agent sends them: JSON,
  # so every name is a text.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Records
  alias CodingAgentFramework.Records.Extension, as: Verb

  @roles %{"op" => "operator", "m" => "main"}

  setup do
    db = Path.join(test_dir(), "records.db")
    {:ok, r} = Records.start_link(db: db, role: &Map.get(@roles, &1, "delegate"))

    for t <- ~w(box a b c),
        do: {:ok, _} = Records.create(r, "m", %{kind: "feature", title: t, project: "app"})

    for n <- 2..4, do: {:ok, :written} = Records.link(r, "m", "FEAT-1", "contains", "FEAT-#{n}")
    %{r: r}
  end

  defp verb(r, act, args, caller \\ "m"), do: Verb.call(r, caller, Map.put(args, "act", act))

  defp plan(r, steps, more \\ %{}, caller \\ "m") do
    args = %{"key" => "p", "project" => "app", "seen" => seen(r), "steps" => steps}
    verb(r, "plan", Map.merge(args, more), caller)
  end

  defp seen(r) do
    {:ok, %{seen: seen}} = Records.list(r, %{limit: 1})
    seen
  end

  defp order(r) do
    {:ok, text} = verb(r, "list", %{"linked" => %{"key" => "FEAT-1", "type" => "contains"}})
    for line <- String.split(text, "\n"), do: line |> String.split() |> Enum.at(1)
  end

  # The fact lines of a page, without who and when, and its last line.
  defp changes(r, args) do
    {:ok, text} = verb(r, "changes", Map.put_new(args, "project", "app"))
    {lines, [last]} = text |> String.split("\n") |> Enum.split(-1)
    {Enum.map(lines, &String.replace(&1, ~r/ by \S+, \d+s ago/, "")), last}
  end

  test "edit changes the title or body, and place the order", %{r: r} do
    edit = %{"key" => "FEAT-2", "title" => "first", "reason" => "clearer"}
    assert verb(r, "edit", edit) == {:ok, "[[FEAT-2]] first (triage)"}
    assert {:ok, _} = verb(r, "edit", %{"key" => "FEAT-2", "body" => "text"})
    assert {:ok, %{record: %{title: "first", body: "text"}}} = Records.get(r, "FEAT-2")

    place = %{"container" => "FEAT-1", "member" => "FEAT-4"}
    assert verb(r, "place", Map.put(place, "before", "FEAT-2")) == {:ok, "placed"}
    assert order(r) == ~w(c first b)
    assert verb(r, "place", Map.put(place, "before", "FEAT-2")) == {:ok, "already"}
    assert verb(r, "place", Map.put(place, "last", true)) == {:ok, "placed"}

    {:ok, _} = verb(r, "create", %{"kind" => "feature", "title" => "d"})
    link = %{"from" => "FEAT-1", "type" => "contains", "to" => "FEAT-5", "before" => "FEAT-3"}
    assert verb(r, "link", link) == {:ok, "[[FEAT-1]] contains [[FEAT-5]]"}
    assert order(r) == ~w(first d b c)
  end

  test "changes are one line each, and the last line says how to go on", %{r: r} do
    since = seen(r)
    long = String.duplicate("why ", 100)
    {:ok, _} = verb(r, "edit", %{"key" => "FEAT-2", "title" => "x", "reason" => "two\nlines"})
    move = %{"key" => "FEAT-2", "status" => "research", "priority" => 1, "reason" => long}
    {:ok, _} = verb(r, "move", move)
    {:ok, _} = verb(r, "link", %{"from" => "FEAT-3", "type" => "blocks", "to" => "FEAT-4"})
    place = %{"container" => "FEAT-1", "member" => "FEAT-4"}
    {:ok, :placed} = Records.place(r, "op", "FEAT-1", "FEAT-3", %{before: "FEAT-2"})
    {:ok, _} = verb(r, "place", Map.put(place, "before", "FEAT-2"))
    {:ok, :released} = Records.place(r, "op", "FEAT-1", "FEAT-3", %{release: true})
    {:ok, _} = verb(r, "place", Map.put(place, "last", true))
    {:ok, _} = verb(r, "unlink", %{"from" => "FEAT-3", "type" => "blocks", "to" => "FEAT-4"})
    {:ok, _} = verb(r, "create", %{"kind" => "feature", "title" => "s", "project" => "site"})
    {:ok, _} = verb(r, "create", %{"kind" => "knowledge", "title" => "n"})
    newest = seen(r)

    {all, last} = changes(r, %{"after" => since})
    assert last == "after: #{newest - 2}"
    {moved, rest} = Enum.split_with(all, &(&1 =~ "why"))

    assert rest -- Enum.filter(rest, &(&1 =~ "prioritized")) == [
             "edited [[FEAT-2]]: two lines",
             "linked [[FEAT-3]] blocks [[FEAT-4]]",
             "placed [[FEAT-3]] in [[FEAT-1]] before [[FEAT-2]]",
             "placed [[FEAT-4]] in [[FEAT-1]] before [[FEAT-2]]",
             "released [[FEAT-3]] in [[FEAT-1]]",
             "placed [[FEAT-4]] in [[FEAT-1]] last",
             "unlinked [[FEAT-3]] blocks [[FEAT-4]]"
           ]

    # A long reason is cut, and shown to be.
    assert Enum.any?(moved, &(&1 =~ "moved [[FEAT-2]] triage -> research: why"))
    assert Enum.all?(moved, &(String.ends_with?(&1, "…") and String.length(&1) < 260))

    # Page by page it is the same list.
    pages =
      Stream.unfold(since, fn
        nil ->
          nil

        at ->
          {lines, last} = changes(r, %{"after" => at, "limit" => 3})
          [_, next, more] = ~r/^after: (\d+)(, more)?$/ |> Regex.run(last) |> pad()
          {lines, if(more == ", more", do: String.to_integer(next))}
      end)

    assert Enum.concat(pages) == all

    assert {["created [[FEAT-5]] (triage)"], _} = changes(r, %{"project" => "site"})
    assert {["created [[KB-1]]"], _} = changes(r, %{"project" => ""})
    assert {two, _} = changes(r, %{"project" => "*", "after" => newest - 2})
    assert length(two) == 2
    assert {[], "after: 99999"} = changes(r, %{"after" => 99_999})

    # With no limit given a page has one too.
    for n <- 1..60, do: {:ok, _} = verb(r, "edit", %{"key" => "FEAT-2", "title" => "t#{n}"})
    assert {page, last} = changes(r, %{"after" => newest})
    assert length(page) == 50
    assert last == "after: #{newest + 50}, more"

    for {args, field} <- [
          {%{}, :project},
          {%{"project" => 1}, :project},
          {%{"project" => "app", "limit" => 51}, :limit},
          {%{"project" => "app", "limit" => "9"}, :limit},
          {%{"project" => "app", "after" => -1}, :after}
        ],
        do: assert(verb(r, "changes", args) == {:refused, {:bad, field}})
  end

  defp pad([all, next]), do: [all, next, nil]
  defp pad(all), do: all

  test "a read ends with its `seen` only when asked", %{r: r} do
    now = seen(r)

    for {act, args} <- [
          {"list", %{"limit" => 2}},
          {"search", %{"text" => "box"}},
          {"get", %{"key" => "FEAT-1"}}
        ] do
      {:ok, plain} = verb(r, act, args)
      refute plain =~ "seen"
      {:ok, text} = verb(r, act, Map.put(args, "seen", true))
      assert text |> String.split("\n") |> List.last() == "seen: #{now}"
    end
  end

  test "a plan of every act, its names as in the single acts", %{r: r} do
    steps = [
      %{
        "act" => "create",
        "kind" => "feature",
        "title" => "new",
        "project" => "app",
        "ref" => "n"
      },
      %{
        "act" => "link",
        "from" => "FEAT-1",
        "type" => "contains",
        "to" => %{"ref" => "n"},
        "before" => "FEAT-2"
      },
      %{
        "act" => "place",
        "container" => "FEAT-1",
        "member" => "FEAT-4",
        "before" => %{"ref" => "n"}
      },
      %{"act" => "edit", "key" => %{"ref" => "n"}, "body" => "text"},
      %{"act" => "move", "key" => "FEAT-2", "status" => "research"},
      %{"act" => "unlink", "from" => "FEAT-1", "type" => "contains", "to" => "FEAT-3"}
    ]

    steps = Enum.map(steps, &Map.put(&1, "reason", "r"))
    since = seen(r)
    assert plan(r, steps) == {:ok, "applied; facts: 6; seen: #{since + 6}\nn: [[FEAT-5]]"}
    assert order(r) == ~w(c new a)
    assert {:ok, %{record: %{status: "research"}}} = Records.get(r, "FEAT-2")

    # Sent again, it is the same answer.
    assert plan(r, steps) == {:ok, "applied before; facts: 6; seen: #{since + 6}\nn: [[FEAT-5]]"}
    assert seen(r) == since + 6

    # Another caller wrote what this one has not read: it is told.
    now = seen(r)
    {:ok, _} = Records.edit(r, "op", "FEAT-3", %{title: "x"})
    step = [%{"act" => "edit", "key" => "FEAT-4", "title" => "y", "reason" => "r"}]
    {:ok, text} = plan(r, step, %{"key" => "q", "seen" => now})
    assert text == "applied; facts: 1; seen: #{now}, others wrote since: read changes"
    {:ok, text} = plan(r, step, %{"key" => "q2"})
    assert text == "applied; facts: 0; seen: #{seen(r)}"
  end

  test "a plan of the records with no project names it as its steps do", %{r: r} do
    create = %{
      "act" => "create",
      "kind" => "feature",
      "title" => "n",
      "project" => "",
      "reason" => "r"
    }

    assert {:ok, "applied; facts: 1;" <> _} = plan(r, [create], %{"project" => ""})
    assert {:ok, %{record: %{title: "n", project: nil}}} = Records.get(r, "FEAT-5")
    assert {["created [[FEAT-5]] (triage): r"], _} = changes(r, %{"project" => ""})
  end

  test "each refusal of the library reaches the caller as it is", %{r: r} do
    now = seen(r)
    edit = %{"act" => "edit", "key" => "FEAT-2", "title" => "x", "reason" => "r"}

    bad = %{
      "act" => "link",
      "from" => "FEAT-2",
      "type" => "contains",
      "to" => "FEAT-1",
      "reason" => "r"
    }

    cycle = {:cycle, ["FEAT-2", "FEAT-1", "FEAT-2"]}

    create = %{
      "act" => "create",
      "kind" => "feature",
      "title" => "n",
      "project" => "app",
      "reason" => "r"
    }

    for {steps, reason} <- [
          {[edit, bad], {:step, 1, cycle}},
          {[edit, Map.delete(edit, "reason")], {:step, 1, {:no_reason, "edit"}}},
          {[%{edit | "key" => %{"ref" => "n"}}], {:step, 0, {:no_ref, "n"}}},
          {[edit, %{edit | "act" => "delete"}], {:step, 1, {:bad, :act}}},
          {[Map.delete(edit, "act")], {:step, 0, {:bad, :act}}},
          {[edit, Map.put(edit, "color", 1)], {:step, 1, {:bad, "color"}}},
          {[%{"act" => "move", "key" => "FEAT-2", "to" => "research", "reason" => "r"}],
           {:step, 0, {:bad, "to"}}},
          {[edit, Map.put(create, "asked", true)], {:step, 1, {:bad, "asked"}}},
          {[edit, Map.delete(create, "project")], {:step, 1, {:bad, :project}}},
          {[edit, %{create | "project" => ""}], {:step, 1, {:bad, :project}}},
          {[], {:bad, :steps}},
          {["x"], {:bad, :steps}},
          {nil, {:bad, :steps}},
          {List.duplicate(edit, 51), {:too_many, %{steps: 51, max: 50}}}
        ],
        do: assert(plan(r, steps) == {:refused, reason})

    body = String.duplicate("b", 262_144)
    large = List.duplicate(Map.put(edit, "body", body), 5)
    assert {:refused, {:too_large, %{bodies: 1_310_720, max: 1_048_576}}} = plan(r, large)

    assert plan(r, [edit], %{"key" => nil}) == {:refused, {:bad, :key}}
    assert plan(r, [edit], %{"seen" => true}) == {:refused, {:bad, :seen}}
    assert plan(r, [edit], %{"project" => nil}) == {:refused, {:bad, :project}}
    assert plan(r, [edit], %{}, "d") == {:refused, {:not_a_mover, "d"}}
    assert verb(r, "edit", Map.delete(edit, "title")) == {:refused, {:bad, :change}}
    assert seen(r) == now

    {:ok, _} = Records.edit(r, "op", "FEAT-2", %{title: "z"})
    part = %{step: 0, key: "FEAT-2", part: :text, fact: now + 1}

    assert plan(r, [edit], %{"seen" => now}) ==
             {:refused, {:changed, %{newest: now + 1, parts: [part]}}}

    # A single act's refusal is the same one.
    {:ok, :written} = Records.link(r, "m", "FEAT-2", "blocks", "FEAT-3")
    place = %{"container" => "FEAT-1", "member" => "FEAT-3", "before" => "FEAT-2"}
    order = {:block_order, %{container: "FEAT-1", pairs: [{"FEAT-2", "FEAT-3"}], placed: []}}
    assert verb(r, "place", place) == {:refused, order}
    assert verb(r, "place", place, "d") == {:refused, {:not_a_mover, "d"}}
    step = Map.merge(place, %{"act" => "place", "reason" => "r"})
    assert plan(r, [step]) == {:refused, {:step, 0, order}}
  end

  test "no field of a call or a step makes its caller another, or the operator", %{r: r} do
    {:ok, :placed} = Records.place(r, "op", "FEAT-1", "FEAT-4", %{before: "FEAT-2"})
    held = {:operator_placed, ["FEAT-4"]}
    place = %{"container" => "FEAT-1", "member" => "FEAT-4", "last" => true, "reason" => "r"}
    step = Map.put(place, "act", "place")

    for {name, value} <- [
          {"by", "op"},
          {"caller", "op"},
          {"role", "operator"},
          {"placed_by", "operator"}
        ] do
      claim = %{name => value}
      # Beside the act it is read by none; in a step it is refused.
      assert verb(r, "place", Map.merge(place, claim)) == {:refused, held}
      assert plan(r, [step], claim) == {:refused, {:step, 0, held}}
      assert plan(r, [Map.merge(step, claim)]) == {:refused, {:step, 0, {:bad, name}}}
      assert verb(r, "place", Map.merge(place, claim), "d") == {:refused, {:not_a_mover, "d"}}

      # What it may do is a main's: its fact says so, and the place holds nobody.
      own = %{"container" => "FEAT-1", "member" => "FEAT-2", "reason" => "r"}
      assert {:ok, "placed"} = verb(r, "place", own |> Map.put("last", true) |> Map.merge(claim))
      back = Map.merge(own, %{"act" => "place", "before" => "FEAT-3"})
      assert {:ok, "applied; facts: 1;" <> _} = plan(r, [back], Map.put(claim, "key", name))
    end

    {:ok, %{facts: facts}} = Records.changes(r, "app", since: seen(r) - 8)
    assert length(facts) == 8
    assert Enum.all?(facts, &(&1.by == "m"))
    {:ok, %{records: rows}} = Records.list(r, %{linked: %{key: "FEAT-1", type: "contains"}})
    assert for(%{placed_by: "operator", key: k} <- rows, do: k) == ["FEAT-4"]

    release = %{"container" => "FEAT-1", "member" => "FEAT-4", "release" => true, "reason" => "r"}
    assert verb(r, "place", release) == {:refused, held}
    assert plan(r, [Map.put(release, "act", "place")]) == {:refused, {:step, 0, held}}
  end
end
