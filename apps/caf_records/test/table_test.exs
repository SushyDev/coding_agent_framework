defmodule CodingAgentFramework.Records.TableTest do
  # F-558: an app's own status table and guards (`Records.tla`'s Records_AppTable).
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Records

  @closed ~w(done dropped)

  # An embedding app's table: no final state, and done and dropped reopen to the backlog.
  @table %{
    states: ~w(backlog active blocked done dropped),
    finals: [],
    create: "backlog",
    edges: [
      {"backlog", "active", :event},
      {"active", "backlog", :hand},
      {"backlog", "blocked", :hand},
      {"active", "blocked", :hand},
      {"blocked", :left, :hand},
      {"active", "done", :hand},
      {"backlog", "dropped", :hand},
      {"active", "dropped", :hand},
      {"blocked", "dropped", :hand},
      {"done", "backlog", :hand},
      {"dropped", "backlog", :hand}
    ],
    events: %{"builder" => "active"}
  }

  # The app's guards: a start needs a priority, done needs its evidence, and done and drop
  # need every child closed.
  defmodule Guard do
    def guard(record, %{from: "backlog", to: "active"}, _links, _opts),
      do: if(record.priority, do: :ok, else: {:refused, :no_priority})

    def guard(record, %{to: to}, links, opts) when to in ["done", "dropped"] do
      open =
        for %{type: "contains", direction: :out, record: child} <- links,
            child.status not in opts[:closed],
            do: child.key

      cond do
        open != [] ->
          {:refused, {:open_children, open}}

        to == "done" and not is_map_key(record.meta || %{}, "evidence") ->
          {:refused, :no_evidence}

        true ->
          :ok
      end
    end

    def guard(_record, _move, _links, _opts), do: :ok
  end

  defp start(opts \\ []) do
    base = [
      db: Path.join(test_dir(), "records.db"),
      role: fn _ -> "main" end,
      table: @table,
      guards: {Guard, closed: @closed}
    ]

    {:ok, records} = Records.start_link(Keyword.merge(base, opts))
    records
  end

  defp item(r, title, more \\ %{}) do
    {:ok, rec} = Records.create(r, "app-main", Map.merge(%{kind: "feature", title: title}, more))
    rec.key
  end

  defp move(r, key, to), do: Records.move(r, "app-main", key, %{to: to, reason: "test"})

  test "an app's table moves along its edges, keeps the state left, and reopens done" do
    r = start()
    key = item(r, "Search", %{priority: 1, meta: %{"evidence" => "PRF-1"}})

    assert {:ok, %{record: %{status: "backlog"}}} = Records.lookup(r, key)

    assert {:ok, %{to: ["active", "blocked", "dropped"]}} = Records.moves(r, "app-main", key)
    assert {:ok, %{status: "active"}} = move(r, key, "active")
    assert {:ok, %{status: "blocked", blocked_from: "active"}} = move(r, key, "blocked")
    assert {:ok, %{to: ["active", "dropped"]}} = Records.moves(r, "app-main", key)

    assert {:refused,
            {:not_allowed, %{from: "blocked", to: "backlog", allowed: ["active", "dropped"]}}} =
             move(r, key, "backlog")

    assert {:ok, %{status: "active"}} = move(r, key, "active")
    assert {:ok, %{status: "done"}} = move(r, key, "done")

    # Done is no final state here: it reopens, to the backlog only.
    assert {:refused, {:not_allowed, %{allowed: ["backlog"]}}} = move(r, key, "active")
    assert {:ok, %{status: "backlog"}} = move(r, key, "backlog")

    assert {:ok, history} = Records.history(r, key)
    moves = for %{fact: "moved"} = f <- history, do: {f.from_status, f.to_status, f.mover}

    assert moves == [
             {"backlog", "active", "main"},
             {"active", "blocked", "main"},
             {"blocked", "active", "main"},
             {"active", "done", "main"},
             {"done", "backlog", "main"}
           ]

    assert {:ok, %{records: [_]}} = Records.list(r, %{status: "backlog"})
    assert {:refused, {:bad, :status}} = Records.list(r, %{status: "triage"})
  end

  test "a guard's refusal is the move's answer and writes no history row" do
    r = start()
    key = item(r, "Unranked")
    {:ok, before} = Records.history(r, key)

    assert {:refused, :no_priority} = move(r, key, "active")
    assert {:ok, %{priority: 2}} = Records.move(r, "app-main", key, %{priority: 2})
    assert {:ok, %{status: "active"}} = move(r, key, "active")
    assert {:refused, :no_evidence} = move(r, key, "done")

    {:ok, after_moves} = Records.history(r, key)
    assert length(after_moves) == length(before) + 2
    assert {:ok, %{record: %{status: "active"}}} = Records.lookup(r, key)
  end

  test "a guard reads the links the write sees: a child linked as its parent closes" do
    r = start()

    for round <- 1..20 do
      parent = item(r, "Parent #{round}", %{priority: 1, meta: %{"evidence" => "x"}})
      child = item(r, "Child #{round}")
      {:ok, _} = move(r, parent, "active")

      link = Task.async(fn -> Records.link(r, "app-main", parent, "contains", child) end)
      done = Task.async(fn -> move(r, parent, "done") end)
      linked = Task.await(link, scaled(5_000))
      closed = Task.await(done, scaled(5_000))

      # Both pass only when the move was written before the link; then the guard saw no child.
      assert {:ok, :written} = linked

      case closed do
        {:ok, %{status: "done"}} ->
          {:ok, history} = Records.history(r, parent)
          assert Enum.any?(history, &(&1.to_status == "done"))

        {:refused, {:open_children, [^child]}} ->
          assert {:ok, %{record: %{status: "active"}}} = Records.lookup(r, parent)
      end
    end
  end

  test "a bad table or bad guards are refused at the start" do
    Process.flag(:trap_exit, true)
    db = Path.join(test_dir(), "bad.db")

    bad = fn changes -> Records.start_link(db: db, table: Map.merge(@table, changes)) end

    assert {:error, {:bad, {:unknown_state, "review"}}} =
             bad.(%{edges: [{"backlog", "review", :hand}]})

    assert {:error, {:bad, {:final_edge, {"done", "backlog"}}}} = bad.(%{finals: ["done"]})
    assert {:error, {:bad, {:create, "triage"}}} = bad.(%{create: "triage"})
    assert {:error, {:bad, {:unknown_state, "landed"}}} = bad.(%{finals: ["landed"]})
    assert {:error, {:bad, :table}} = Records.start_link(db: db, table: %{states: []})
    assert {:error, {:bad, :guards}} = Records.start_link(db: db, guards: {String, []})
  end

  test "no table is caf's feature table, landed final" do
    r = start(table: nil, guards: nil)
    key = item(r, "Default")
    assert {:ok, %{record: %{status: "triage"}}} = Records.lookup(r, key)

    assert {:ok, %{to: ["research", "development", "blocked", "dropped"]}} =
             Records.moves(r, "app-main", key)
  end

  test "a blocks link that closes a cycle is refused with its path" do
    r = start()
    [a, b, c] = for t <- ~w(A B C), do: item(r, t)
    assert {:ok, :written} = Records.link(r, "app-main", a, "blocks", b)
    assert {:ok, :written} = Records.link(r, "app-main", b, "blocks", c)
    assert {:refused, {:cycle, [^c, ^a, ^b, ^c]}} = Records.link(r, "app-main", c, "blocks", a)
    assert {:refused, {:cycle, [^a, ^a]}} = Records.link(r, "app-main", a, "blocks", a)
    # Another type is its own graph.
    assert {:ok, :written} = Records.link(r, "app-main", c, "contains", a)
  end
end
