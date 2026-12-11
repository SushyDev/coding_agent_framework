defmodule CodingAgentFramework.Records.KeysTest do
  # F-578: a feature's type and the feature kind's key words, per instance (`Records.tla`'s
  # Records_Types: KeyResolvesForever, TypeInSet, TypedWhenRequired).
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Records, Store}
  alias CodingAgentFramework.Records.Keys
  alias CodingAgentFramework.Records.Extension, as: Verb

  doctest Keys

  @work [types: ~w(bug task), type_required: true, key_word: "WORK", aliases: ["WORK"]]

  defp start(name, opts) do
    db = Path.join(test_dir(), "#{name}.db")
    spec = Supervisor.child_spec({Records, [db: db] ++ opts}, id: name)
    start_supervised!(spec)
  end

  defp create(r, fields),
    do: Records.create(r, "app-main", Map.merge(%{kind: "feature", title: "A task"}, fields))

  test "the default instance shows FEAT, takes no type and reads no other word" do
    r = start(:default, [])

    assert {:ok, %{key: "FEAT-1", type: nil}} = create(r, %{})
    assert {:refused, {:bad, :type}} = create(r, %{type: "bug"})
    assert {:refused, {:no_record, "WORK-1"}} = Records.get(r, "WORK-1")
    assert {:refused, {:bad, :type}} = Records.list(r, %{type: "bug"})
    assert {:ok, "[[FEAT-1]] A task (triage)"} = Verb.call(r, "app-main", %{"act" => "list"})
  end

  test "two instances with different words and types run side by side" do
    default = start(:default, [])
    work = start(:work, @work)

    assert {:ok, %{key: "FEAT-1"}} = create(default, %{})
    assert {:ok, %{key: "WORK-1", type: "bug"}} = create(work, %{type: "bug"})
    assert {:refused, {:bad, :type}} = create(default, %{type: "bug"})
  end

  test "a create takes a type in the set, refuses one outside it, and one missing when required" do
    r = start(:work, @work)

    assert {:refused, {:missing, :type}} = create(r, %{})
    assert {:refused, {:bad, :type}} = create(r, %{type: "chore"})
    assert {:ok, %{key: "WORK-1", type: "bug"}} = create(r, %{type: "bug"})
    # Another kind has no type.
    assert {:refused, {:bad, :type}} = create(r, %{kind: "knowledge", type: "bug"})
    assert {:ok, %{key: "KB-1"}} = create(r, %{kind: "knowledge"})

    # Not required: a feature with no type is valid.
    open = start(:open, types: ~w(bug task))
    assert {:ok, %{key: "FEAT-1", type: nil}} = create(open, %{})
  end

  test "an update sets or changes the type within the set, kept in the history" do
    r = start(:work, @work)
    {:ok, _} = create(r, %{type: "bug"})

    assert {:refused, {:bad, :type}} = Records.move(r, "app-main", "WORK-1", %{type: "chore"})
    assert {:ok, %{type: "task"}} = Records.move(r, "app-main", "FEAT-1", %{type: "task"})
    assert {:ok, history} = Records.history(r, "WORK-1")
    assert %{fact: "typed", reason: "bug -> task"} = List.last(history)

    assert {:ok, "[[WORK-1]] A task (triage, type bug)"} =
             Verb.call(r, "app-main", %{"act" => "move", "key" => "WORK-1", "type" => "bug"})
  end

  test "a list filters by type, and the verb passes the type through" do
    r = start(:work, @work)
    {:ok, _} = create(r, %{type: "bug", title: "Login fails"})
    {:ok, _} = create(r, %{type: "task", title: "Write the guide"})

    assert {:ok, %{records: [%{key: "WORK-1"}], count: 1}} = Records.list(r, %{type: "bug"})
    assert {:ok, %{count: 2}} = Records.list(r, %{type: ~w(bug task)})
    assert {:refused, {:bad, :type}} = Records.list(r, %{type: "chore"})

    assert {:ok, "[[WORK-3]] Fix it (triage, type bug)"} =
             Verb.call(r, "app-main", %{
               "act" => "create",
               "kind" => "feature",
               "title" => "Fix it",
               "type" => "bug"
             })

    assert {:ok, list} = Verb.call(r, "app-main", %{"act" => "list", "type" => "bug"})

    assert list ==
             "[[WORK-1]] Login fails (triage, type bug)\n[[WORK-3]] Fix it (triage, type bug)"
  end

  test "FEAT-n and every alias word name one row; link and get work by either" do
    r = start(:work, Keyword.merge(@work, aliases: ~w(WORK TASK), prefixes: %{"app" => "CAT"}))
    {:ok, a} = create(r, %{type: "bug", project: "app"})
    {:ok, _} = create(r, %{type: "task"})

    for text <- ~w(FEAT-1 WORK-1 TASK-1 CAT-FEAT-1 CAT-WORK-1) do
      assert {:ok, %{record: %{id: id, key: "WORK-1"}}} = Records.lookup(r, text)
      assert id == a.id
    end

    assert {:ok, :written} = Records.link(r, "app-main", "FEAT-1", "contains", "WORK-2")
    assert {:ok, :already} = Records.link(r, "app-main", "TASK-1", "contains", "FEAT-2")

    assert {:refused, {:cycle, ["WORK-2", "WORK-1", "WORK-2"]}} =
             Records.link(r, "app-main", "FEAT-2", "contains", "WORK-1")

    assert {:ok, text} = Verb.call(r, "app-main", %{"act" => "get", "key" => "FEAT-1"})
    assert text =~ "contains [[WORK-2]]"
    # A word key is no alias, so no import takes one.
    assert {:refused, {:bad, :alias}} = Records.add_alias(r, "TASK-9", "WORK-1")
  end

  test "a record written before types existed stays untyped, resolves and links" do
    db = Path.join(test_dir(), "old.db")

    # The records table as it was before the type column.
    {:ok, old} =
      Store.open(db, """
      CREATE TABLE records (
        id INTEGER PRIMARY KEY, kind TEXT NOT NULL, number INTEGER NOT NULL, project TEXT,
        title TEXT NOT NULL, body TEXT, status TEXT, blocked_from TEXT, priority INTEGER,
        meta TEXT, created_by TEXT NOT NULL, created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, deleted_at INTEGER, UNIQUE (kind, number));
      """)

    Store.insert(old, "records",
      kind: "feature",
      number: 1,
      title: "Old work",
      status: "triage",
      created_by: "app",
      created_at: 1,
      updated_at: 1
    )

    r = start_supervised!({Records, [db: db] ++ @work})

    assert {:ok, %{record: %{key: "WORK-1", type: nil}}} = Records.get(r, "WORK-1")
    assert {:ok, %{key: "WORK-2"}} = create(r, %{type: "task"})
    assert {:ok, :written} = Records.link(r, "app-main", "WORK-1", "contains", "FEAT-2")
    assert {:ok, %{type: "bug"}} = Records.move(r, "app-main", "FEAT-1", %{type: "bug"})
  end

  test "bad words and types stop the start" do
    Process.flag(:trap_exit, true)
    db = Path.join(test_dir(), "bad.db")
    bad = fn opts -> Records.start_link([db: db] ++ opts) end

    assert {:error, {:bad, :types}} = bad.(types: ["bug", "bug"])
    assert {:error, {:bad, :types}} = bad.(types: [""])
    assert {:error, {:bad, :type_required}} = bad.(type_required: true)
    assert {:error, {:bad, :key_word}} = bad.(key_word: "work")
    assert {:error, {:bad, :aliases}} = bad.(aliases: ["KB"])
  end
end
