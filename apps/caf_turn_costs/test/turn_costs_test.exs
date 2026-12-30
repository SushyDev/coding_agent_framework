defmodule CodingAgentFramework.TurnCostsTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{InjectedTurns, Reader, Store, TestHost, TestPlan, TurnCosts}
  alias CodingAgentFramework.TurnCosts.Fold

  doctest CodingAgentFramework.TurnCosts
  doctest CodingAgentFramework.TurnCosts.Fold

  # The columns of `agents` the attribution reads, as `Sessions.Table` names them.
  @agents """
  CREATE TABLE IF NOT EXISTS agents (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
    parent TEXT, project TEXT, account TEXT, session_id TEXT, branch TEXT, worktree TEXT);
  CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY, uuid TEXT NOT NULL, kind TEXT);
  """

  setup do
    path = Path.join(TestHost.test_dir(), "caf.db")
    {:ok, db} = Store.open(path, TurnCosts.schema() <> @agents)
    %{path: path, db: db}
  end

  defp agent(db, name, parent, project, session) do
    Store.insert(db, "agents",
      host: "h",
      name: name,
      kind: if(parent, do: "delegate", else: "main"),
      parent: parent,
      project: project,
      account: "work",
      session_id: session,
      branch: "b-#{name}",
      worktree: "/w/#{name}"
    )
  end

  defp usage(input, output, read \\ 0, write \\ 0),
    do: %{input: input, output: output, cache_read: read, cache_write: write}

  defp row(id, at, opts \\ []) do
    calls = Keyword.get(opts, :calls, [])

    Map.merge(
      %{
        message_id: id,
        at: at,
        model: Keyword.get(opts, :model, "opus"),
        subagent: Keyword.get(opts, :subagent),
        chain: Keyword.get(opts, :chain, "u1"),
        cause_kind: Keyword.get(opts, :cause, "operator"),
        cause_id: Keyword.get(opts, :cause_id),
        calls: calls,
        tools: Enum.map(calls, &elem(&1, 1)),
        partial: Keyword.get(opts, :partial, false)
      },
      Keyword.get(opts, :usage, usage(10, 1))
    )
  end

  defp write(db, session, rows, results \\ [], account \\ "work") do
    Store.transaction(db, fn ->
      TurnCosts.write(db, "h", account, session, %{rows: rows, results: results})
    end)
  end

  describe "the write" do
    test "a message written twice is one row with the newest usage and all its calls", %{
      db: db,
      path: path
    } do
      agent(db, "app-main", nil, "app", "s1")
      [id] = write(db, "s1", [row("m1", 100, usage: usage(5, 1), calls: [{"t1", "Read"}])])

      [^id] =
        write(db, "s1", [
          row("m1", 100, usage: usage(5, 9), calls: [{"t1", "Read"}, {"t2", "Bash"}])
        ])

      {:ok, %{rows: [r], totals: totals}} = TurnCosts.read(path, [])

      assert {r.output, r.tools, r.agent, r.project, r.branch} ==
               {9, ["Read", "Bash"], "app-main", "app", "b-app-main"}

      assert totals.turns == 1
    end

    test "the attribution is the first write's, so a later agents row changes no row", %{
      db: db,
      path: path
    } do
      agent(db, "app-main", nil, "app", "s1")
      write(db, "s1", [row("m1", 100)])
      Store.query(db, "UPDATE agents SET branch = 'other'", [])
      write(db, "s1", [row("m1", 100, usage: usage(10, 5)), row("m2", 200)])
      {:ok, %{rows: rows}} = TurnCosts.read(path, [])

      assert Enum.map(rows, &{&1.message_id, &1.branch}) == [
               {"m2", "other"},
               {"m1", "b-app-main"}
             ]
    end

    test "another account's reading changes a row only when it read further", %{
      db: db,
      path: path
    } do
      agent(db, "app-main", nil, "app", "s1")
      calls = [{"t1", "Read"}]
      [id] = write(db, "s1", [row("m1", 100, usage: usage(5, 4), calls: calls)])

      # Cut near the file's end: no cause, a partial mark, and no more of the message.
      cut = [cause: "unknown", chain: nil, partial: true]
      again = row("m1", 100, [usage: usage(5, 4), calls: calls] ++ cut)
      assert [] = write(db, "s1", [again], [{"t1", 7}], "spare")

      calls = calls ++ [{"t2", "Bash"}]
      further = row("m1", 100, [usage: usage(5, 9), calls: calls] ++ cut)
      assert [^id] = write(db, "s1", [further], [], "spare")

      # The first account's file, read late, has less of it.
      write(db, "s1", [row("m1", 100, usage: usage(5, 4), calls: [{"t1", "Read"}])])

      {:ok, %{rows: [r]}} = TurnCosts.read(path, [])

      assert {r.account, r.output, r.tools, r.result_bytes, r.agent} ==
               {"work", 9, ["Read", "Bash"], 7, "app-main"}

      assert {r.cause_kind, r.chain, r.partial} == {"operator", "u1", false}
      {:ok, %{groups: groups}} = TurnCosts.read(path, group_by: [:account])
      assert [%{key: %{account: "work"}, turns: 1, output: 9}] = groups
    end

    test "a result's bytes land on its call's row, nil until then", %{db: db, path: path} do
      write(db, "s1", [row("m1", 100, calls: [{"t1", "Read"}])])
      {:ok, %{rows: [r]}} = TurnCosts.read(path, [])
      assert r.result_bytes == nil
      write(db, "s1", [], [{"t1", 1234}])
      {:ok, %{rows: [r]}} = TurnCosts.read(path, [])
      assert r.result_bytes == 1234
    end

    test "a session with no agents row has no attribution", %{db: db, path: path} do
      write(db, "s9", [row("m1", 100)])
      {:ok, %{rows: [r]}} = TurnCosts.read(path, [])
      assert {r.agent, r.project} == {nil, nil}
    end

    test "a partial row stays partial when a later read writes it again", %{db: db, path: path} do
      write(db, "s1", [row("m1", 100, partial: true)])
      write(db, "s1", [row("m1", 100, usage: usage(10, 7))])
      {:ok, %{rows: [r], partial: partial}} = TurnCosts.read(path, [])
      assert {r.partial, partial} == {true, true}
    end
  end

  describe "the read" do
    test "groups by role and by the step of the call's input", %{db: db, path: path} do
      agent(db, "role-main", nil, "app", "r1")
      agent(db, "role-unit", "role-main", "app", "r2")

      write(db, "r1", [
        row("r1", 1, model: "steps", usage: usage(1, 1, 49_998, 0)),
        row("r2", 2, model: "steps", usage: usage(1, 1, 49_998, 1), subagent: "a1")
      ])

      write(db, "r2", [row("r3", 3, model: "steps", usage: usage(10, 1, 100_000, 20_000))])
      write(db, "r3", [row("r4", 4, model: "steps", usage: usage(1, 1))])

      assert {:ok, %{groups: roles}} = TurnCosts.read(path, group_by: [:role], model: "steps")

      assert Map.new(roles, &{&1.key.role, &1.turns}) ==
               %{"main" => 1, "subagent" => 1, "delegate" => 1, nil => 1}

      assert {:ok, %{groups: steps}} = TurnCosts.read(path, group_by: [:context], model: "steps")

      assert Map.new(steps, &{&1.key.context, &1.turns}) ==
               %{0 => 2, 50_000 => 1, 100_000 => 1}
    end

    setup %{db: db} do
      agent(db, "app-main", nil, "app", "s-main")
      agent(db, "app-unit", "app-main", "app", "s-unit")
      agent(db, "app-unit-review", "app-unit", "app", "s-review")
      agent(db, "web-main", nil, "web", "s-web")

      write(db, "s-main", [
        row("m1", 1_000, cause: "start", calls: [{"a", "Read"}, {"b", "Bash"}]),
        row("m2", 3_600_000, cause: "message", cause_id: "d1", calls: [{"c", "Read"}])
      ])

      write(db, "s-unit", [
        row("m3", 2_000, model: "sonnet", usage: usage(100, 10, 50, 5)),
        row("m4", 2_500, subagent: "ag1", cause: "subagent", cause_id: "tu-9")
      ])

      write(db, "s-review", [row("m5", 3_000, calls: [{"d", "Grep"}])])
      write(db, "s-web", [row("m6", 4_000, model: "sonnet", partial: true)])
      write(db, "s-main", [], [{"a", 10}, {"b", 20}, {"c", 5}, {"d", 7}])
      Store.insert(db, "messages", uuid: "d1", kind: "brief")
      :ok
    end

    defp ids(%{rows: rows}), do: Enum.map(rows, & &1.message_id)

    test "with no group_by answers the rows, newest first, with the message's kind", %{path: path} do
      {:ok, read} = TurnCosts.read(path, [])
      assert ids(read) == ~w(m2 m6 m5 m4 m3 m1)
      assert hd(read.rows).message_kind == "brief"
      assert read.partial == true
      assert read.totals.turns == 6
    end

    test "each filter", %{path: path} do
      read = fn q -> with {:ok, r} <- TurnCosts.read(path, q), do: ids(r) end
      assert read.(agent: "app-unit") == ~w(m4 m3)
      assert read.(agents: ["app-unit", "web-main"]) == ~w(m6 m4 m3)
      assert read.(project: "web") == ~w(m6)
      assert read.(account: "work") |> length() == 6
      assert read.(model: "sonnet") == ~w(m6 m3)
      assert read.(branch: "b-app-unit-review") == ~w(m5)
      assert read.(cause_kind: "subagent") == ~w(m4)
      assert read.(tool: "Read") == ~w(m2 m1)
      assert read.(subagent: true) == ~w(m4)
      assert read.(subagent: false) |> length() == 5
      assert read.(from: 2_000, until: 3_000) == ~w(m4 m3)
      assert read.(project: "app", subagent: false, from: 2_000) == ~w(m2 m5 m3)
    end

    test "partial says whether a row the filters take came from a cut", %{path: path} do
      assert {:ok, %{partial: false}} = TurnCosts.read(path, project: "app")
      assert {:ok, %{partial: true}} = TurnCosts.read(path, project: "web")
    end

    test "include: :delegates takes every agent under one, two levels down", %{path: path} do
      {:ok, r} = TurnCosts.read(path, agent: "app-main", include: :delegates)
      assert ids(r) == ~w(m2 m5 m4 m3 m1)
      {:ok, r} = TurnCosts.read(path, agent: "app-unit", include: :delegates)
      assert ids(r) == ~w(m5 m4 m3)
      {:ok, r} = TurnCosts.read(path, agent: "app-main")
      assert ids(r) == ~w(m2 m1)
    end

    test "each group_by key", %{path: path} do
      keys = ~w(agent parent project account model branch cause_kind chain tool day hour)a

      for key <- keys do
        {:ok, %{groups: groups, totals: totals}} = TurnCosts.read(path, group_by: [key])
        assert Enum.all?(groups, &(Map.keys(&1.key) == [key])), "#{key}"
        assert totals.turns == 6

        unless key == :tool,
          do: assert(Enum.sum(Enum.map(groups, & &1.turns)) == 6, "#{key}")
      end

      {:ok, %{groups: groups}} = TurnCosts.read(path, group_by: [:agent])
      # The most tokens first: app-unit's 100 input and 50 cache read lead.
      assert hd(groups).key == %{agent: "app-unit"}
      assert hd(groups).cache_read == 50

      {:ok, %{groups: groups}} = TurnCosts.read(path, group_by: [:hour])
      assert Enum.map(groups, & &1.key.hour) |> Enum.sort() == ["1970-01-01T00", "1970-01-01T01"]

      {:ok, %{groups: groups}} = TurnCosts.read(path, group_by: [:day, :project])

      assert Enum.sort(Enum.map(groups, & &1.key)) == [
               %{day: "1970-01-01", project: "app"},
               %{day: "1970-01-01", project: "web"}
             ]
    end

    test "grouping by tool counts a turn once per tool and says which it shares", %{path: path} do
      {:ok, %{groups: groups, totals: totals}} =
        TurnCosts.read(path, group_by: [:tool], project: "app")

      by = Map.new(groups, &{&1.key.tool, &1})
      assert {by["Read"].turns, by["Read"].shared_turns, by["Read"].result_bytes} == {2, 1, 15}
      assert {by["Bash"].turns, by["Bash"].shared_turns, by["Bash"].result_bytes} == {1, 1, 20}
      assert {by["Grep"].turns, by["Grep"].shared_turns} == {1, 0}
      assert by[nil].turns == 2
      # The totals count each turn once, its tokens never split.
      assert {totals.turns, totals.input, totals.shared_turns} == {5, 140, 1}
    end

    test "the cursor pages the rows without doubles or gaps", %{path: path} do
      pages =
        Stream.unfold({:start, nil}, fn
          :done ->
            nil

          {_, next} ->
            {:ok, read} = TurnCosts.read(path, limit: 2, next: next)
            {ids(read), if(read.next, do: {:more, read.next}, else: :done)}
        end)
        |> Enum.to_list()

      assert pages == [~w(m2 m6), ~w(m5 m4), ~w(m3 m1)]
    end

    test "the cursor pages the groups", %{path: path} do
      {:ok, first} = TurnCosts.read(path, group_by: [:agent], limit: 3)
      {:ok, second} = TurnCosts.read(path, group_by: [:agent], limit: 3, next: first.next)
      assert second.next == nil
      keys = Enum.map(first.groups ++ second.groups, & &1.key.agent)
      assert Enum.sort(keys) == ~w(app-main app-unit app-unit-review web-main)
    end

    test "a query out of shape is refused by its key", %{path: path} do
      assert TurnCosts.read(path, color: "red") == {:refused, {:bad, :color}}
      assert TurnCosts.read(path, group_by: [:price]) == {:refused, {:bad, :group_by}}
      assert TurnCosts.read(path, limit: 1_001) == {:refused, {:bad, :limit}}
      assert TurnCosts.read(path, include: :delegates) == {:refused, {:bad, :include}}
      assert TurnCosts.read(path, next: "nope") == {:refused, {:bad, :next}}
      assert TurnCosts.read(path, subagent: "yes") == {:refused, {:bad, :subagent}}
      assert TurnCosts.read(path, from: "today") == {:refused, {:bad, :from}}
      {:ok, %{next: rows_cursor}} = TurnCosts.read(path, limit: 1)

      assert TurnCosts.read(path, group_by: [:agent], next: rows_cursor) ==
               {:refused, {:bad, :next}}
    end
  end

  test "a store with no cost table answers none" do
    path = Path.join(TestHost.test_dir(), "empty.db")
    {:ok, _db} = Store.open(path, "CREATE TABLE IF NOT EXISTS t (a TEXT);")
    assert {:ok, %{rows: [], totals: %{turns: 0}, partial: false}} = TurnCosts.read(path, [])
  end

  describe "the fold" do
    test "a cut stream's first prompt is not the session's start" do
      costs = Fold.new() |> Fold.cut(nil)
      costs = Fold.message(costs, nil, %{id: "m0", at: 1, model: nil, usage: nil, calls: []})
      costs = costs |> Fold.uncut(nil) |> Fold.prompt(nil, "u2", "go on")
      costs = Fold.message(costs, nil, %{id: "m1", at: 2, model: nil, usage: nil, calls: []})
      {%{rows: [cut_turn, later]}, _} = Fold.take(costs)
      assert {cut_turn.cause_kind, cut_turn.chain, cut_turn.partial} == {"unknown", nil, true}
      assert {later.cause_kind, later.chain, later.partial} == {"operator", "u2", false}
    end

    test "each cause from its marker" do
      cause = fn costs, text ->
        costs = Fold.prompt(costs, nil, "u", text)
        costs = Fold.message(costs, nil, %{id: text, at: 1, model: nil, usage: nil, calls: []})
        {%{rows: [r]}, costs} = Fold.take(costs)
        {{r.cause_kind, r.cause_id}, costs}
      end

      {start, costs} = cause.(Fold.new(), "hello")
      {message, costs} = cause.(costs, "Do it.\n\n[delivery d-2]")
      {wake, costs} = cause.(costs, "[framework] a message is waiting for you. [wake w-1]")
      {operator, _} = cause.(costs, "and this")

      assert [start, message, wake, operator] == [
               {"start", nil},
               {"message", "d-2"},
               {"wake", "w-1"},
               {"operator", nil}
             ]
    end

    test "each block Claude Code writes into a turn is its own cause, never operator" do
      causes = Map.new(InjectedTurns.all(), fn {name, text} -> {name, Fold.cause(text)} end)

      assert causes == %{
               "cross_session_message" => {"peer", nil},
               "cross_session_while_working" => {"peer", nil},
               "stop_hook_feedback" => {"hook", "Stop"},
               "subagent_handback" => {"task", nil},
               "subagent_handback_bare" => {"task", nil},
               "task_notification" => {"task", "b7q2x9"},
               "task_notification_checkin" => {"task", "b7q2x9"},
               "task_notification_stall" => {"task", "c4r8w1"}
             }

      # The waiter's block carries the rows it delivers: the first names the cause.
      waiter =
        String.replace(
          InjectedTurns.read("stop_hook_feedback"),
          "Add the test before you stop.",
          "From a (reply): Yes. [delivery d-1]\n\nFrom b (notice): Done. [delivery d-2]"
        )

      assert Fold.cause(waiter) == {"message", "d-1"}
    end

    test "a person's text, a paste, a compaction and an unknown shape" do
      paste = ~s(<pasted_content id="p1">\nline one\n</pasted_content id="p1">)
      assert Fold.cause(paste) == {"operator_pasted", nil}
      assert Fold.cause("Read this:\n" <> paste) == {"operator", nil}

      assert Fold.cause("<task-notification>\n</task-notification>\nNow deploy.") ==
               {"operator", nil}

      assert Fold.cause("Old turns. [delivery d-1]", compact: true) == {"compact", nil}
      assert Fold.cause("") == {"unknown", nil}
      assert Fold.cause("<tick>\n1\n</tick>") == {"unknown", nil}
    end

    test "a subagent's turns are its own, caused by the parent's call" do
      costs = Fold.prompt(Fold.new(), "ag1", "su1", "look around")
      line = %{id: "m1", at: 1, model: nil, usage: nil, calls: [], cause: "tu-9"}
      {%{rows: [r]}, _} = Fold.take(Fold.message(costs, "ag1", line))
      assert {r.subagent, r.cause_kind, r.cause_id, r.chain} == {"ag1", "subagent", "tu-9", "su1"}
    end
  end

  # F-900: a day's costs walked every turn the store holds.
  test "a read from a time takes the index on it, and counts what the walk counted", ctx do
    agent(ctx.db, "app-main", nil, "app", "s1")
    times = [nil, -5, 0, 1, 50, 100, 101, nil, 200]
    write(ctx.db, "s1", for({at, n} <- Enum.with_index(times), do: row("m#{n}", at)))

    ids = fn query ->
      {:ok, %{rows: rows, totals: totals}} = TurnCosts.read(ctx.path, query)
      assert totals.turns == length(rows)
      rows |> Enum.map(& &1.message_id) |> Enum.sort()
    end

    # A turn with no time counts as at 0.
    for from <- [nil, -9, 0, 1, 100, 101, 201], until <- [nil, 0, 1, 101, 300] do
      expected =
        for {at, n} <- Enum.with_index(times),
            (at || 0) >= (from || -100) and (at || 0) < (until || 1_000),
            do: "m#{n}"

      assert ids.(from: from, until: until) == expected, inspect({from, until})
    end

    grouped = [from: 100, group_by: [:role, :context]]

    for query <- [[from: 100], [from: 100, until: 200, group_by: [:model]], grouped] do
      plans = TestPlan.plans(Store, ctx.db, fn -> TurnCosts.read(ctx.path, query) end)
      plans = Enum.filter(plans, &(&1 =~ ~r/(SCAN|SEARCH) t /))
      assert length(plans) >= 2

      for plan <- plans do
        assert plan =~ "SEARCH t USING INDEX turn_costs_at (at>?)"
        refute plan =~ "SCAN t\n"
      end
    end
  end

  # F-866: the read sorted every row of the host for its newest hundred.
  test "the newest rows come from an index, those with no time last, as a sort gives them" do
    {:ok, db} = Store.open(Path.join(TestHost.test_dir(), "newest.db"), TurnCosts.schema(), [])

    # Every fifth row has no time, and times repeat, so the id breaks ties. Few enough rows have
    # a time that the hundred reach those with none.
    for n <- 1..130, host <- ["h", "other"] do
      at = if rem(n, 5) > 0 and n < 100, do: rem(n * 7, 40)

      Store.query(
        db,
        "INSERT INTO turn_costs (host, account, session_id, message_id, at, input, output, " <>
          "cache_read, cache_write, subagent, chain, cause_kind, tools, partial, written_at) " <>
          "VALUES (?1, 'a', 's', ?2, ?3, 0, 0, 0, 0, 0, 0, 'start', '[]', 0, 0)",
        [host, "m#{n}", at]
      )
    end

    read = fn -> Reader.source_read(TurnCosts.meta(), db, [host: "h"], :all) end
    assert {:ok, %{rows: rows}} = read.()

    all = Store.query(db, "SELECT id, at FROM turn_costs WHERE host = 'h'", [])
    sorted = Enum.sort_by(all, fn [id, at] -> {-(at || 0), -id} end)
    assert Enum.map(rows, &[&1.id, &1.at]) == Enum.take(sorted, 100)
    assert Enum.any?(rows, &is_nil(&1.at))

    sql = "SELECT * FROM turn_costs WHERE " <> TurnCosts.newest_where()
    plan = Enum.map(Store.query(db, "EXPLAIN QUERY PLAN " <> sql, ["h"]), &List.last/1)
    assert [search] = plan
    assert search =~ "SEARCH turn_costs USING INDEX turn_costs_newest (host=?)"
  end
end
