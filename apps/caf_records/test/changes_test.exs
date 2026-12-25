defmodule CodingAgentFramework.Records.ChangesTest do
  # F-883 (`RecordPlans.tla`): `changes/3` pages through the facts of a project, missing none and
  # repeating none, and a read's `seen` is where its own changes begin.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Records

  setup do
    {:ok, r} = Records.start_link(db: Path.join(test_dir(), "records.db"))
    %{r: r}
  end

  defp create(r, title, project \\ nil) do
    fields = %{kind: "feature", title: title, project: project, body: "text"}
    {:ok, rec} = Records.create(r, "m", fields)
    rec.key
  end

  defp pages(r, project, limit, since \\ 0) do
    {:ok, page} = Records.changes(r, project, since: since, limit: limit)
    assert length(page.facts) <= limit
    if page.more, do: page.facts ++ pages(r, project, limit, page.next), else: page.facts
  end

  defp ids(facts), do: Enum.map(facts, & &1.id)

  test "the pages of a project give each of its facts once, in order", %{r: r} do
    for n <- 1..7, do: create(r, "A#{n}", "app")
    for n <- 1..3, do: create(r, "S#{n}", "site")
    {:ok, _} = Records.move(r, "m", "FEAT-2", %{to: "development", reason: "go"})
    {:ok, _} = Records.edit(r, "m", "FEAT-9", %{title: "S2b"})

    for limit <- [1, 2, 3, 8, 200] do
      assert ids(pages(r, "app", limit)) == Enum.to_list(1..7) ++ [11]
      assert ids(pages(r, "site", limit)) == [8, 9, 10, 12]
      assert ids(pages(r, :all, limit)) == Enum.to_list(1..12)
    end

    # A page that ends at the last fact says there is no more.
    assert {:ok, %{next: 11, more: false}} = Records.changes(r, "app", limit: 8)
    assert {:ok, %{next: 10, more: true}} = Records.changes(r, "site", limit: 3)
  end

  test "a fact written between two pages is on a later one", %{r: r} do
    create(r, "A", "app")
    create(r, "B", "app")
    assert {:ok, %{next: 1, more: true}} = Records.changes(r, "app", limit: 1)
    create(r, "C", "app")

    assert {:ok, %{facts: facts, next: 3, more: false}} = Records.changes(r, "app", since: 1)
    assert Enum.map(facts, & &1.key) == ~w(FEAT-2 FEAT-3)
    assert {:ok, %{facts: [], next: 3, more: false}} = Records.changes(r, "app", since: 3)
    # A `since` past every fact is kept, so its reader misses nothing written later.
    assert {:ok, %{facts: [], next: 90, more: false}} = Records.changes(r, "app", since: 90)
  end

  test "a link between two projects is one fact, in the changes of both", %{r: r} do
    a = create(r, "A", "app")
    b = create(r, "B", "site")
    c = create(r, "C")
    d = create(r, "D", "app")
    {:ok, :written} = Records.link(r, "m", a, "contains", b)
    {:ok, :written} = Records.link(r, "m", b, "relates", c)
    {:ok, :written} = Records.link(r, "m", a, "contains", d)

    assert ids(pages(r, "app", 2)) == [1, 4, 5, 7]
    assert ids(pages(r, "site", 2)) == [2, 5, 6]
    # Of no project: the record's own fact and the link to it, and no other project's fact.
    assert ids(pages(r, nil, 2)) == [3, 6]
    assert ids(pages(r, :all, 2)) == Enum.to_list(1..7)
    assert pages(r, "other", 2) == []

    assert {:ok, %{facts: [%{key: ^a, other: ^b, type: "contains"} = fact]}} =
             Records.changes(r, "site", since: 4, limit: 1)

    assert %{fact: "linked", project: "app", other_project: "site", by: "m"} = fact
  end

  test "an edit's change has the old title and not the old body", %{r: r} do
    a = create(r, "A", "app")
    {:ok, _} = Records.edit(r, "m", a, %{title: "B", body: "new"})

    assert {:ok, %{facts: [fact]}} = Records.changes(r, "app", since: 1)
    assert %{fact: "edited", old_title: "A"} = fact
    refute is_map_key(fact, :old_body)
    assert {:ok, [_, %{old_body: "text"}]} = Records.history(r, a)
  end

  test "a list, a search and a get answer the newest fact's id, of any project", %{r: r} do
    assert {:ok, %{records: [], seen: 0}} = Records.list(r, %{})
    a = create(r, "A", "app")
    create(r, "B", "site")

    assert {:ok, %{seen: 2, count: 1}} = Records.list(r, %{project: "app"})
    assert {:ok, %{seen: 2}} = Records.search(r, "A")
    assert {:ok, %{seen: 2}} = Records.get(r, a)

    {:ok, _} = Records.move(r, "m", a, %{priority: 1})
    assert {:ok, %{facts: [%{fact: "prioritized"}]}} = Records.changes(r, "app", since: 2)
    assert {:ok, %{seen: 3}} = Records.get(r, a)
  end

  test "a project, a since, a limit or an option that is none is refused", %{r: r} do
    for project <- ["", :app, 1, ["app"]],
        do: assert({:refused, {:bad, :project}} = Records.changes(r, project))

    for since <- [-1, nil, "1", 1.0, 9_223_372_036_854_775_808],
        do: assert({:refused, {:bad, :since}} = Records.changes(r, :all, since: since))

    for limit <- [0, 201, nil, "5"],
        do: assert({:refused, {:bad, :limit}} = Records.changes(r, :all, limit: limit))

    for opts <- [[after: 1], %{since: 1}, nil],
        do: assert({:refused, {:bad, :opts}} = Records.changes(r, :all, opts))
  end
end
