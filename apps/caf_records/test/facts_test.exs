defmodule CodingAgentFramework.Records.FactsTest do
  # F-883: every write to a record leaves one fact, a write of nothing none, and a title or a
  # body is changed by `edit`, which keeps the old text.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Records, Store}

  # The records' tables as caf wrote them before F-883.
  @old_schema """
  CREATE TABLE IF NOT EXISTS records (
    id INTEGER PRIMARY KEY, kind TEXT NOT NULL, number INTEGER NOT NULL, project TEXT,
    title TEXT NOT NULL, body TEXT, status TEXT, blocked_from TEXT, priority INTEGER, meta TEXT,
    created_by TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
    deleted_at INTEGER, UNIQUE (kind, number));
  CREATE TABLE IF NOT EXISTS records_facts (
    id INTEGER PRIMARY KEY, record INTEGER NOT NULL, fact TEXT NOT NULL, from_status TEXT,
    to_status TEXT, priority INTEGER, mover TEXT, by TEXT NOT NULL, reason TEXT,
    at INTEGER NOT NULL);
  CREATE INDEX IF NOT EXISTS records_facts_record ON records_facts (record);
  CREATE TABLE IF NOT EXISTS record_links (
    id INTEGER PRIMARY KEY, from_id INTEGER NOT NULL, to_id INTEGER NOT NULL, type TEXT NOT NULL,
    by TEXT NOT NULL, at INTEGER NOT NULL, UNIQUE (from_id, to_id, type));
  CREATE INDEX IF NOT EXISTS record_links_to ON record_links (to_id);
  CREATE TABLE IF NOT EXISTS record_aliases (
    alias TEXT PRIMARY KEY, record INTEGER NOT NULL, at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_sequences (kind TEXT PRIMARY KEY, next INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_marks (
    source TEXT PRIMARY KEY, agent TEXT NOT NULL, account TEXT, session_id TEXT, text TEXT,
    at INTEGER NOT NULL,
    record INTEGER, no_request TEXT, by TEXT, marked_at INTEGER);
  CREATE INDEX IF NOT EXISTS record_marks_open ON record_marks (agent, at)
    WHERE record IS NULL AND no_request IS NULL;
  CREATE TABLE IF NOT EXISTS record_places (source TEXT PRIMARY KEY, place INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_events (
    source TEXT PRIMARY KEY, outcome TEXT NOT NULL, record INTEGER, at INTEGER NOT NULL);
  CREATE INDEX IF NOT EXISTS record_events_pending ON record_events (source)
    WHERE outcome = 'pending';
  """

  @roles %{"op" => "operator", "app-main" => "main"}

  defp start(db) do
    me = self()

    {:ok, records} =
      Records.start_link(
        db: db,
        notify: &send(me, {:cue, &1}),
        role: &Map.get(@roles, &1, "delegate"),
        types: ~w(bug task)
      )

    records
  end

  setup do
    db = Path.join(test_dir(), "records.db")
    %{db: db, r: start(db)}
  end

  defp create(r, title, more \\ %{}) do
    fields = Map.merge(%{kind: "feature", title: title}, more)
    {:ok, rec} = Records.create(r, "app-main", fields)
    rec.key
  end

  defp history(r, key) do
    {:ok, facts} = Records.history(r, key)
    facts
  end

  defp words(r, key), do: Enum.map(history(r, key), & &1.fact)

  test "a link and an unlink each leave one fact, in the history of both ends", %{r: r} do
    a = create(r, "Step", %{project: "app"})
    b = create(r, "Item", %{project: "site"})

    assert {:ok, :written} = Records.link(r, "app-fix", a, "contains", b)
    assert {:ok, :removed} = Records.unlink(r, "op", a, "contains", b)

    assert [%{fact: "created"}, linked, unlinked] = history(r, a)
    assert [%{fact: "created"}, ^linked, ^unlinked] = history(r, b)

    assert %{fact: "linked", by: "app-fix", key: ^a, type: "contains", other: ^b} = linked
    assert %{project: "app", other_project: "site", mover: nil, reason: nil} = linked
    assert %{fact: "unlinked", by: "op", key: ^a, type: "contains", other: ^b} = unlinked
    assert unlinked.id > linked.id
  end

  test "a link already there, an unlink of nothing and a refused link leave no fact", %{r: r} do
    a = create(r, "A")
    b = create(r, "B")

    assert {:ok, :gone} = Records.unlink(r, "op", a, "blocks", b)
    assert {:ok, :written} = Records.link(r, "op", a, "blocks", b)
    assert {:ok, :already} = Records.link(r, "op", a, "blocks", b)
    assert {:refused, {:cycle, _}} = Records.link(r, "op", b, "blocks", a)

    assert words(r, a) == ~w(created linked)
    assert words(r, b) == ~w(created linked)
  end

  test "a proof's link is its own fact, before the move it makes", %{r: r} do
    a = create(r, "Work")
    {:ok, _} = Records.move(r, "op", a, %{to: "development", reason: "go"})
    {:ok, %{key: p}} = Records.create(r, "app-main", %{kind: "proof", title: "Shots"})

    assert {:ok, :written} = Records.link(r, "app-main", p, "proves", a)
    assert words(r, a) == ~w(created moved linked moved)
    assert words(r, p) == ~w(created linked)
  end

  test "a link of a deleted record is unlinked with its fact", %{r: r} do
    a = create(r, "A")
    b = create(r, "B")
    {:ok, :written} = Records.link(r, "op", a, "contains", b)
    {:ok, _} = Records.delete(r, "op", b, "twice")

    assert {:ok, :removed} = Records.unlink(r, "op", a, "contains", b)
    assert words(r, b) == ~w(created linked deleted unlinked)
  end

  test "a delete is the operator's alone", %{r: r, db: db} do
    a = create(r, "A")

    for by <- ~w(app-main app-fix),
        do: assert({:refused, :operator_only} = Records.delete(r, by, a, "mine"))

    assert words(r, a) == ~w(created)
    assert {:ok, %{deleted_at: at}} = Records.delete(r, "op", a, "twice")
    assert is_integer(at)
    assert words(r, a) == ~w(created deleted)

    # Without a `role:` everyone is a main, so no name deletes.
    {:ok, plain} = Records.start_link(db: db <> "-plain")
    {:ok, %{key: b}} = Records.create(plain, "op", %{kind: "feature", title: "B"})
    assert {:refused, :operator_only} = Records.delete(plain, "op", b, nil)
  end

  test "an alias leaves one fact, and one already there none", %{r: r} do
    a = create(r, "A")
    assert :ok = Records.add_alias(r, "D-458", a)
    assert :ok = Records.add_alias(r, "D-458", a)
    assert {:refused, {:alias_taken, "D-458"}} = Records.add_alias(r, "D-458", create(r, "B"))

    assert [%{fact: "created"}, %{fact: "aliased", reason: "D-458", by: "app"}] = history(r, a)
  end

  test "a type change keeps the reason its caller gave", %{r: r} do
    a = create(r, "A", %{type: "bug"})
    {:ok, _} = Records.move(r, "app-main", a, %{type: "task", reason: "no fault"})
    {:ok, _} = Records.move(r, "app-main", a, %{type: "bug"})

    # The type it has already is no write.
    assert {:ok, %{type: "bug"}} = Records.move(r, "app-main", a, %{type: "bug"})
    assert [_, %{reason: "bug -> task: no fault"}, %{reason: "task -> bug"}] = history(r, a)
  end

  test "an edit changes the title, the body or both, and its fact keeps the old text", %{r: r} do
    a = create(r, "Dark mode", %{body: "first", project: "app"})
    assert_receive {:cue, _}

    assert {:ok, %{title: "Dark theme", body: "first"}} =
             Records.edit(r, "app-main", a, %{title: " Dark theme ", reason: "its name"})

    assert_receive {:cue, %{topic: "records", ids: [_]}}
    assert {:ok, %{title: "Dark theme", body: nil}} = Records.edit(r, "op", a, %{body: nil})
    assert {:ok, %{body: "b"}} = Records.edit(r, "op", a, %{title: "Night", body: "b"})

    assert [_, one, two, three] = history(r, a)
    assert %{fact: "edited", by: "app-main", reason: "its name", project: "app"} = one
    assert {one.old_title, one.old_body} == {"Dark mode", "first"}
    assert {two.old_title, two.old_body} == {"Dark theme", "first"}
    assert {three.old_title, three.old_body} == {"Dark theme", nil}

    # The new text is what a lookup and a search read.
    assert {:ok, %{record: %{title: "Night"}}} = Records.lookup(r, a)
    assert {:ok, %{count: 0}} = Records.search(r, "Dark")
  end

  test "an edit to the same text writes nothing", %{r: r} do
    a = create(r, "A", %{body: "b"})
    {:ok, %{record: before}} = Records.lookup(r, a)
    assert_receive {:cue, _}

    assert {:ok, %{key: ^a}} = Records.edit(r, "op", a, %{title: "A", body: "b", reason: "x"})
    assert {:ok, %{record: ^before}} = Records.lookup(r, a)
    assert words(r, a) == ~w(created)
    refute_received {:cue, _}
  end

  test "an edit is refused with its reason, and nothing is written", %{r: r} do
    a = create(r, "A", %{body: "b"})
    gone = create(r, "Gone")
    {:ok, _} = Records.delete(r, "op", gone, nil)

    for {by, key, change, why} <- [
          {"op", a, %{}, {:bad, :change}},
          {"op", a, %{reason: "x"}, {:bad, :change}},
          {"op", a, [title: "x"], {:bad, :change}},
          {"op", a, %{title: nil}, {:bad, :title}},
          {"op", a, %{title: "x\ny", body: "c"}, {:bad, :title}},
          {"op", a, %{title: "x", body: 7}, {:bad, :body}},
          {"op", a, %{title: "x", reason: 7}, {:bad, :reason}},
          {"app-fix", a, %{title: "x"}, {:not_a_mover, "app-fix"}},
          {"", a, %{title: "x"}, {:bad, :by}},
          {"op", "FEAT-9", %{title: "x"}, {:no_record, "FEAT-9"}},
          {"op", gone, %{title: "x"}, {:deleted, gone}}
        ],
        do: assert({:refused, ^why} = Records.edit(r, by, key, change))

    assert {:ok, %{record: %{title: "A", body: "b"}}} = Records.lookup(r, a)
    assert words(r, a) == ~w(created)
  end

  test "a body of more than 262144 bytes is refused, counted in bytes", %{r: r} do
    most = String.duplicate("é", 131_072)
    over = {:too_long, :body, 262_144}
    a = create(r, "A", %{body: most})

    fields = %{kind: "knowledge", title: "B", body: most <> "x"}
    assert {:refused, ^over} = Records.create(r, "op", fields)
    assert {:refused, ^over} = Records.edit(r, "op", a, %{title: "C", body: most <> "x"})
    assert {:ok, %{record: %{title: "A", body: ^most}}} = Records.lookup(r, a)
    assert words(r, a) == ~w(created)
  end

  test "a longer body stored before still reads, and its title is still edited", %{r: r, db: db} do
    a = create(r, "A")
    long = String.duplicate("x", 300_000)
    {:ok, file} = Store.open(db, "")
    Store.query(file, "UPDATE records SET body = ?1", [long])

    assert {:ok, %{record: %{body: ^long}}} = Records.get(r, a)
    assert {:ok, %{title: "B", body: ^long}} = Records.edit(r, "op", a, %{title: "B"})
    assert {:refused, {:too_long, :body, _}} = Records.edit(r, "op", a, %{body: long})
    assert {:ok, %{body: "short"}} = Records.edit(r, "op", a, %{body: "short"})
    assert [_, %{old_body: ^long}, %{old_body: ^long}] = history(r, a)
  end

  test "a file made before opens, reads as it did, and its facts gain their project" do
    path = Path.join(test_dir(), "old.db")
    {:ok, db} = Store.open(path, @old_schema)

    for {id, title, project} <- [{1, "Parent", "app"}, {2, "Child", nil}] do
      Store.insert(db, "records",
        id: id,
        kind: "feature",
        number: id,
        project: project,
        title: title,
        body: "text #{id}",
        status: "triage",
        created_by: "app-main",
        created_at: 1,
        updated_at: 1
      )

      Store.insert(db, "records_facts",
        record: id,
        fact: "created",
        to_status: "triage",
        by: "app-main",
        at: 1
      )
    end

    Store.insert(db, "record_links", from_id: 1, to_id: 2, type: "contains", by: "op", at: 2)
    Store.insert(db, "record_aliases", alias: "D-1", record: 1, at: 2)
    :ok = Exqlite.Sqlite3.close(db)

    # Opened twice: the second open finds every column there.
    for _ <- 1..2 do
      r = start(path)

      assert {:ok, %{record: parent, links: [link], link_counts: counts}} =
               Records.get(r, "FEAT-1")

      assert %{title: "Parent", body: "text 1", status: "triage", project: "app"} = parent
      assert %{type: "contains", direction: :out, record: %{key: "FEAT-2"}} = link
      assert counts == %{{"contains", :out} => 1}
      assert {:ok, %{form: :alias}} = Records.lookup(r, "D-1")
      assert {:ok, %{count: 2}} = Records.list(r, %{})

      # The link made before has no fact, and each fact reads as it was written.
      assert [%{id: 1, fact: "created", to_status: "triage", by: "app-main", at: 1} = one] =
               history(r, "FEAT-1")

      assert %{key: "FEAT-1", project: "app", other: nil, type: nil, old_title: nil} = one
      assert [%{id: 2, project: nil}] = history(r, "FEAT-2")
      GenServer.stop(r)
    end

    r = start(path)
    assert {:ok, :removed} = Records.unlink(r, "op", "FEAT-1", "contains", "FEAT-2")
    assert {:ok, %{title: "Root"}} = Records.edit(r, "op", "FEAT-1", %{title: "Root"})
    assert words(r, "FEAT-1") == ~w(created unlinked edited)
    assert create(r, "Next") == "FEAT-3"
  end
end
