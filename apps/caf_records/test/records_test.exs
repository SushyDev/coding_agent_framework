defmodule CodingAgentFramework.RecordsTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Extension, Records}
  alias CodingAgentFramework.Records.{Status, Table}
  alias CodingAgentFramework.Records.Extension, as: Verb

  doctest Status
  doctest Table
  doctest Verb

  @roles %{"op" => "operator", "app-main" => "main", "app-fix" => "delegate"}

  defp start(opts \\ []) do
    me = self()
    db = Path.join(test_dir(), "records.db")

    base = [
      db: db,
      notify: &send(me, {:cue, &1}),
      role: &Map.get(@roles, &1, "delegate"),
      prefixes: %{"app" => "CAT"}
    ]

    {:ok, records} = Records.start_link(Keyword.merge(base, opts))
    records
  end

  defp feature(r, title, more \\ %{}) do
    {:ok, rec} = Records.create(r, "app-main", Map.merge(%{kind: "feature", title: title}, more))
    rec
  end

  defp verb(r, args, caller \\ "app-main"), do: Verb.call(r, caller, args)

  test "each kind has one sequence, a delete is a tombstone, and a key is never handed out twice" do
    db = Path.join(test_dir(), "records.db")
    r = start(db: db)
    assert %{key: "FEAT-1", status: "triage"} = feature(r, "One")
    assert_receive {:cue, %{topic: "records", ids: [_]}}

    assert {:ok, %{key: "KB-1", status: nil}} =
             Records.create(r, "app-main", %{kind: "knowledge", title: "A"})

    assert %{key: "FEAT-2"} = feature(r, "Two")

    assert {:ok, %{deleted_at: at}} = Records.delete(r, "op", "FEAT-2", "asked twice")
    assert is_integer(at)
    assert %{key: "FEAT-3"} = feature(r, "Three")
    assert {:ok, %{record: %{key: "FEAT-2", deleted_at: ^at}}} = Records.lookup(r, "FEAT-2")

    # The sequence is read from the file again by a new writer.
    GenServer.stop(r)
    r = start(db: db)
    assert %{key: "FEAT-4"} = feature(r, "Four")

    assert {:refused, {:bad, :title}} =
             Records.create(r, "app-main", %{kind: "feature", title: "a\nb"})

    assert {:refused, {:bad, :kind}} = Records.create(r, "app-main", %{kind: "epic", title: "x"})

    assert {:refused, {:bad, :priority}} =
             Records.create(r, "app-main", %{kind: "proof", title: "x", priority: 1})
  end

  test "a lookup takes a key, a prefixed key while the project has the prefix, or an alias" do
    r = start()
    feature(r, "In app", %{project: "app"})
    feature(r, "Elsewhere", %{project: "other"})

    assert {:ok, %{form: :key, record: %{prefixed: "CAT-FEAT-1"}}} = Records.lookup(r, "FEAT-1")
    assert {:ok, %{form: :prefixed, record: %{key: "FEAT-1"}}} = Records.lookup(r, "CAT-FEAT-1")
    assert {:refused, {:no_record, "CAT-FEAT-2"}} = Records.lookup(r, "CAT-FEAT-2")
    assert {:refused, {:no_record, "FEAT-9"}} = Records.lookup(r, "FEAT-9")

    assert :ok = Records.add_alias(r, "D-458", "FEAT-1")
    assert :ok = Records.add_alias(r, "D-458", "FEAT-1")

    # An alias of a key's shape, prefixed or not, would give a lookup two answers.
    for name <- ~w(FEAT-12 CAT-FEAT-12 KB-3 X1-REL-4),
        do: assert({:refused, {:bad, :alias}} = Records.add_alias(r, name, "FEAT-1"))

    assert {:refused, {:alias_taken, "D-458"}} = Records.add_alias(r, "D-458", "FEAT-2")
    assert {:ok, %{form: :alias, record: %{key: "FEAT-1"}}} = Records.lookup(r, "D-458")

    # An alias names a tombstone too.
    Records.delete(r, "op", "FEAT-1", "gone")
    assert {:ok, %{form: :alias, record: %{deleted_at: at}}} = Records.lookup(r, "D-458")
    assert is_integer(at)
  end

  test "a contains link that closes a cycle is refused with its path, however indirect" do
    r = start()
    for t <- ~w(a b c), do: feature(r, t)

    assert {:ok, :written} = Records.link(r, "app-main", "FEAT-1", "contains", "FEAT-2")
    assert {:ok, :already} = Records.link(r, "app-main", "FEAT-1", "contains", "FEAT-2")
    assert {:ok, :written} = Records.link(r, "app-main", "FEAT-2", "contains", "FEAT-3")

    assert {:refused, {:cycle, ["FEAT-3", "FEAT-1", "FEAT-2", "FEAT-3"]}} =
             Records.link(r, "app-main", "FEAT-3", "contains", "FEAT-1")

    assert {:refused, {:cycle, ["FEAT-1", "FEAT-1"]}} =
             Records.link(r, "app-main", "FEAT-1", "contains", "FEAT-1")

    # Another type is no containment.
    assert {:ok, :written} = Records.link(r, "app-main", "FEAT-3", "blocks", "FEAT-1")
    assert {:refused, {:bad, :type}} = Records.link(r, "app-main", "FEAT-3", "owns", "FEAT-1")

    assert {:refused, {:no_record, "KB-7"}} =
             Records.link(r, "app-main", "FEAT-3", "relates", "KB-7")
  end

  test "two link calls asked together that each close half of a cycle: one is refused" do
    for i <- 1..20 do
      r = start(db: Path.join(test_dir(), "race-#{i}.db"))
      feature(r, "a")
      feature(r, "b")

      [x, y] =
        [{"FEAT-1", "FEAT-2"}, {"FEAT-2", "FEAT-1"}]
        |> Enum.map(fn {a, b} ->
          Task.async(fn -> Records.link(r, "app-main", a, "contains", b) end)
        end)
        |> Task.await_many(scaled(5_000))

      assert Enum.sort([elem(x, 0), elem(y, 0)]) == [:ok, :refused]
      GenServer.stop(r)
    end
  end

  test "a delete keeps every link, which reads broken until someone unlinks it" do
    r = start()
    feature(r, "Feature")
    {:ok, _} = Records.create(r, "app-fix", %{kind: "proof", title: "Screens", body: "two shots"})
    {:ok, :written} = Records.link(r, "app-fix", "PRF-1", "proves", "FEAT-1")

    {:ok, _} = Records.delete(r, "op", "PRF-1", "wrong shots")

    assert {:ok, %{links: [%{type: "proves", direction: :in, record: proof}]}} =
             Records.get(r, "FEAT-1")

    assert proof.key == "PRF-1" and proof.title == "Screens" and is_integer(proof.deleted_at)

    {:ok, text} = verb(r, %{"act" => "get", "key" => "FEAT-1"})
    assert text =~ "in proves [[PRF-1]] Screens (deleted) broken"

    assert {:refused, {:deleted, "PRF-1"}} =
             Records.link(r, "app-fix", "PRF-1", "relates", "FEAT-1")

    assert {:ok, :removed} = Records.unlink(r, "op", "PRF-1", "proves", "FEAT-1")
    assert {:ok, :gone} = Records.unlink(r, "op", "PRF-1", "proves", "FEAT-1")
  end

  test "a status moves only along the table, by hand with a reason, each move in the history" do
    r = start()
    feature(r, "Work")

    assert {:ok, %{status: "research"}} =
             Records.move(r, "app-main", "FEAT-1", %{to: "research", reason: "unclear"})

    assert {:refused, {:not_allowed, %{from: "research", to: "landed", allowed: allowed}}} =
             Records.move(r, "op", "FEAT-1", %{to: "landed", reason: "done"})

    assert allowed == ~w(triage development blocked dropped)

    assert {:refused, {:no_reason, "FEAT-1"}} =
             Records.move(r, "op", "FEAT-1", %{to: "triage", reason: " "})

    assert {:refused, {:not_a_mover, "app-fix"}} =
             Records.move(r, "app-fix", "FEAT-1", %{to: "triage", reason: "x"})

    # Blocked goes back only to where it was blocked from.
    {:ok, %{status: "blocked", blocked_from: "research"}} =
      Records.move(r, "op", "FEAT-1", %{to: "blocked", reason: "waits on a login"})

    assert {:refused, {:not_allowed, %{allowed: ["research", "dropped"]}}} =
             Records.move(r, "op", "FEAT-1", %{to: "development", reason: "x"})

    {:ok, %{status: "research", blocked_from: nil}} =
      Records.move(r, "op", "FEAT-1", %{to: "research", reason: "logged in"})

    {:ok, %{priority: 2}} = Records.move(r, "app-main", "FEAT-1", %{priority: 2})

    for {to, why} <- [{"development", "b"}, {"test", "c"}, {"landing", "d"}, {"landed", "e"}],
        do: {:ok, %{status: ^to}} = Records.move(r, "op", "FEAT-1", %{to: to, reason: why})

    # Landed is final.
    assert {:refused, {:not_allowed, %{allowed: []}}} =
             Records.move(r, "op", "FEAT-1", %{to: "dropped", reason: "revert"})

    {:ok, facts} = Records.history(r, "FEAT-1")
    moves = for %{fact: "moved"} = f <- facts, do: {f.from_status, f.to_status, f.mover, f.reason}

    assert moves == [
             {"triage", "research", "main", "unclear"},
             {"research", "blocked", "operator", "waits on a login"},
             {"blocked", "research", "operator", "logged in"},
             {"research", "development", "operator", "b"},
             {"development", "test", "operator", "c"},
             {"test", "landing", "operator", "d"},
             {"landing", "landed", "operator", "e"}
           ]

    assert Enum.all?(
             facts,
             &(&1.fact != "moved" or
                 Status.allowed?(&1.from_status, &1.to_status, "research", &1.mover))
           )

    Records.create(r, "app-main", %{kind: "knowledge", title: "k"})

    assert {:refused, {:not_a_feature, "KB-1"}} =
             Records.move(r, "op", "KB-1", %{to: "test", reason: "x"})
  end

  test "the backlog lists by status and priority, fifty at most, with a cursor" do
    r = start()

    for n <- 1..60,
        do: feature(r, "Item #{n}", if(n in [7, 9], do: %{priority: 10 - n}, else: %{}))

    {:ok, _} = Records.move(r, "op", "FEAT-60", %{to: "dropped", reason: "no"})

    {:ok, %{records: recs, count: 59, cursor: 50}} = Records.list(r, %{status: "triage"})
    assert Enum.map(Enum.take(recs, 3), & &1.key) == ~w(FEAT-9 FEAT-7 FEAT-1)
    {:ok, %{records: rest, cursor: nil}} = Records.list(r, %{status: "triage", after: 50})
    assert length(rest) == 9
    assert {:ok, %{count: 1}} = Records.list(r, %{status: ["dropped"]})
    assert {:refused, {:bad, :status}} = Records.list(r, %{status: "done"})

    {:ok, :written} = Records.link(r, "app-main", "FEAT-1", "contains", "FEAT-2")

    assert {:ok, %{records: [%{key: "FEAT-2"}]}} =
             Records.list(r, %{linked: %{key: "FEAT-1", type: "contains", direction: "out"}})

    assert {:ok, %{records: [%{key: "FEAT-1"}]}} =
             Records.list(r, %{linked: %{key: "FEAT-2", type: "contains", direction: "in"}})
  end

  test "the verb's answers are light: one line a record, no ids, a body only when asked" do
    r = start()

    {:ok, "[[FEAT-1]] Dark mode (triage)"} =
      verb(r, %{"act" => "create", "kind" => "feature", "title" => "Dark mode"})

    body = Enum.map_join(1..40, "\n", &"line #{&1} of a long article about themes")

    {:ok, "[[KB-1]] Themes"} =
      verb(r, %{"act" => "create", "kind" => "knowledge", "title" => "Themes", "body" => body})

    {:ok, "[[KB-1]] relates [[FEAT-1]]"} =
      verb(r, %{"act" => "link", "from" => "KB-1", "type" => "relates", "to" => "FEAT-1"})

    {:ok, get} = verb(r, %{"act" => "get", "key" => "FEAT-1"})
    assert [_head, "by app-main, " <> _, "in relates [[KB-1]] Themes"] = String.split(get, "\n")
    refute get =~ "line 1"

    {:ok, get} = verb(r, %{"act" => "get", "key" => "KB-1", "body" => true})
    assert get =~ "line 40 of a long"

    {:ok, found} = verb(r, %{"act" => "search", "text" => "LINE 7 OF"})
    assert found == "[[KB-1]] Themes\n  > line 7 of a long article about themes"

    for n <- 2..70,
        do: verb(r, %{"act" => "create", "kind" => "feature", "title" => "Feature number #{n}"})

    {:ok, list} = verb(r, %{"act" => "list", "kind" => "feature"})
    lines = String.split(list, "\n")
    assert length(lines) == 51
    assert List.last(lines) == "50 of 70; after: 50"
    # About 40 bytes a record: the answer stays far under what a page of rows would cost.
    assert byte_size(list) < 2_200

    {:ok, "[[FEAT-2]] Feature number 2 (research, p1)"} =
      verb(r, %{
        "act" => "move",
        "key" => "FEAT-2",
        "status" => "research",
        "reason" => "x",
        "priority" => 1
      })

    assert {:refused, {:bad, :act}} = verb(r, %{"act" => "delete", "key" => "FEAT-2"})
    assert {:unknown, :no_records} = Verb.call(nil, "a", %{"act" => "get"})
  end

  test "a caller's input of any shape is refused, and the writer lives on" do
    r = start()
    feature(r, "One")

    refusals = [
      {:list, fn -> Records.list(r, %{project: %{"a" => 1}}) end, {:bad, :project}},
      {:list, fn -> Records.list(r, %{kind: ["feature"]}) end, {:bad, :kind}},
      {:list, fn -> Records.list(r, %{status: [%{}]}) end, {:bad, :status}},
      {:list, fn -> Records.list(r, %{linked: %{key: 1, type: "contains"}}) end, {:bad, :linked}},
      {:list, fn -> Records.list(r, %{after: 1.5}) end, {:bad, :after}},
      {:list, fn -> Records.list(r, %{after: Integer.pow(2, 70)}) end, {:bad, :after}},
      {:list, fn -> Records.list(r, %{limit: "9"}) end, {:bad, :limit}},
      {:list, fn -> Records.list(r, [:x]) end, {:bad, :filter}},
      {:search, fn -> Records.search(r, nil) end, {:bad, :text}},
      {:search, fn -> Records.search(r, "") end, {:bad, :text}},
      {:search, fn -> Records.search(r, ["x"]) end, {:bad, :text}},
      {:create, fn -> Records.create(r, %{}, %{kind: "feature", title: "x"}) end, {:bad, :by}},
      {:create, fn -> Records.create(r, "a", [:x]) end, {:bad, :fields}},
      {:create, fn -> Records.create(r, "a", %{kind: "feature", title: "x", meta: %{a: {1}}}) end,
       {:bad, :meta}},
      {:create, fn -> Records.create(r, "a", %{kind: "feature", title: "x", meta: [1]}) end,
       {:bad, :meta}},
      {:create,
       fn ->
         Records.create(r, "a", %{kind: "feature", title: "x", priority: Integer.pow(2, 70)})
       end, {:bad, :priority}},
      {:create, fn -> Records.create(r, "a", %{kind: "feature", title: 7}) end, {:bad, :title}},
      {:link, fn -> Records.link(r, "a", %{}, "contains", "FEAT-1") end, {:no_record, %{}}},
      {:link, fn -> Records.link(r, "a", "FEAT-1", ["contains"], "FEAT-1") end, {:bad, :type}},
      {:move, fn -> Records.move(r, "app-main", "FEAT-1", [:x]) end, {:bad, :change}},
      {:move, fn -> Records.move(r, "app-main", "FEAT-1", %{to: %{}, reason: "x"}) end,
       {:not_allowed,
        %{from: "triage", to: %{}, allowed: ~w(research development blocked dropped)}}},
      {:delete, fn -> Records.delete(r, "op", "FEAT-1", 5) end, {:bad, :reason}},
      {:get, fn -> Records.get(r, {:a}) end, {:no_record, {:a}}},
      {:request, fn -> GenServer.call(r, {:drop_all}) end, {:bad, :request}}
    ]

    for {_, ask, why} <- refusals, do: assert({:refused, ^why} = ask.())

    assert {:refused, {:bad, :text}} = Verb.call(r, "app-main", %{"act" => "search"})

    assert {:refused, {:bad, :linked}} =
             Verb.call(r, "app-main", %{"act" => "list", "linked" => 3})

    assert Process.alive?(r)
    assert {:ok, %{count: 1}} = Records.list(r, %{})
  end

  test "a get shows at most fifty links of a type, with their count" do
    r = start()
    for n <- 1..56, do: feature(r, "F#{n}")

    for n <- 2..56,
        do: {:ok, :written} = Records.link(r, "app-main", "FEAT-1", "relates", "FEAT-#{n}")

    {:ok, :written} = Records.link(r, "app-main", "FEAT-2", "blocks", "FEAT-1")

    {:ok, %{links: links, link_counts: counts}} = Records.get(r, "FEAT-1")
    assert length(links) == 51
    assert counts == %{{"relates", :out} => 55, {"blocks", :in} => 1}

    {:ok, text} = verb(r, %{"act" => "get", "key" => "FEAT-1"})
    lines = String.split(text, "\n")
    assert "relates: 50 of 55" in lines
    assert "in blocks [[FEAT-2]] F2 (triage)" in lines
    assert length(lines) == 2 + 51 + 1
  end

  test "the verb is one tool named as its bundle, which the endpoint's check takes" do
    bundle = Verb.bundle([scope: %{roles: [:main]}], fn _ -> nil end)

    assert {:ok, [%{name: "records", scope: %{roles: [:main]}}]} =
             Extension.check([bundle], ["message"], 10_000)
  end
end
