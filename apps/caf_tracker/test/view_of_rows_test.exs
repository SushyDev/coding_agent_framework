defmodule CodingAgentFramework.ViewOfRowsTest do
  # A view of the agents some rows belong to (F-886), against the whole view filtered by the join
  # rule as this file writes it out, over folds made by random series of reads.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.{Tracker, TrackerSetup}
  alias CodingAgentFramework.Tracker.{Fold, Join, Tree}

  doctest Join

  @hosts ["h1", "h2"]
  @accounts ["a", "b"]
  @sources for(h <- @hosts, do: {"sessions:#{h}", {h, "agents"}, :agents}) ++
             for(h <- @hosts, do: {"stream:#{h}", {h, "stream"}, :stream}) ++
             for(h <- @hosts, do: {"delegates:#{h}", {h, "delegates"}, :delegates}) ++
             for(
               h <- @hosts,
               a <- @accounts,
               {word, kind} <- [transcripts: :transcripts, registry: :sessions, intake: :events],
               do: {"#{word}:#{h}:#{a}", {h, a}, kind}
             ) ++
             [
               {"turn_costs:h1", {"h1", "turn_costs"}, :turn_costs},
               {"scheduler:h1", {"h1", "leases"}, :leases}
             ]

  defp empty,
    do: Enum.reduce(@sources, Fold.new(), fn {t, s, k}, f -> Fold.source(f, t, s, k) end)

  # One shape for every kind, as each kind's key reads only its own columns.
  defp row({_topic, {host, _}, kind}, id) do
    session = member_of(["s1", "s2", "s3", "s4", nil, 7])

    map =
      fixed_map(%{
        id: constant(id),
        host: if(kind == :agents, do: constant(host), else: member_of(@hosts)),
        name: if(kind == :agents, do: constant("n#{id}"), else: member_of(["n1", "n2", "n3"])),
        kind: member_of(["main", "delegate"]),
        role: member_of(["delegate", "parent"]),
        parent: constant("main"),
        project: constant("app"),
        status: member_of(["running", "ended"]),
        account: member_of(@accounts),
        session_id: session,
        session: session,
        pid: member_of([1, 2, nil, "1"]),
        proc_start: member_of(["Sat  1", "Sat 1", "Sun 2", nil, 5]),
        gone: constant(false),
        idle: boolean(),
        requests: constant(%{}),
        written_at: integer(1..9)
      })

    # A row with no id, and one that is no map, are held too.
    if kind == :agents,
      do: frequency([{9, map}, {1, constant(:junk)}]),
      else: frequency([{8, map}, {1, constant(:junk)}, {1, map(map, &Map.delete(&1, :id))}])
  end

  defp read do
    gen all(
          source <- member_of(@sources),
          ids <- map(list_of(integer(1..5), max_length: 6), &Enum.uniq/1),
          rows <- fixed_list(Enum.map(ids, &row(source, &1))),
          absent <- list_of(integer(1..5), max_length: 2),
          whole <- boolean(),
          failed <- frequency([{6, constant(false)}, {1, constant(true)}])
        ) do
      outcome = if failed, do: {:unknown, :busy}, else: {:ok, %{read_at: 1, rows: rows}}
      {elem(source, 0), if(whole, do: :all, else: Enum.uniq(ids ++ absent)), outcome}
    end
  end

  defp fold(reads),
    do: Enum.reduce(reads, empty(), fn {t, i, o}, f -> elem(Fold.read(f, t, i, o), 0) end)

  # The join rule, written out: whether an entry of the whole view belongs to an agent's row.
  defp own?(kind, _scope, %{row: %{} = r}, a) when kind in [:transcripts, :events],
    do: is_binary(r.session_id) and {r.account, r.session_id} == {a.account, a.session_id}

  defp own?(:turn_costs, _scope, %{row: %{} = r}, a),
    do: is_binary(r.session_id) and r.session_id == a.session_id

  defp own?(:stream, _scope, %{row: %{} = r}, a),
    do: is_binary(r.session) and r.session == a.session_id

  defp own?(:delegates, _scope, %{row: %{} = r}, a), do: {r.host, r.name} == {a.host, a.name}

  defp own?(:sessions, scope, e, a),
    do: is_integer(e.pid) and e.pid == a.pid and scope == {a.host, a.account} and same?(e, a)

  defp own?(_kind, _scope, _entry, _agent), do: false

  defp same?(entry, agent), do: words(entry.proc_start) == words(agent.proc_start)
  defp words(start), do: if(is_binary(start), do: String.split(start), else: [])

  # `fold.view_of` as the whole view answers it: each entry kept or not by the rule above.
  defp expected(whole, named) do
    entries =
      for {scope, part} <- whole, {kind, es} <- part, is_list(es), e <- es, do: {kind, scope, e}

    agents = for {:agents, _, e} <- entries, do: e

    owners =
      for key <- Enum.uniq(named) do
        case Enum.find(entries, fn {_, _, e} -> e.key == key end) do
          nil -> {key, nil}
          {:agents, _, e} -> {key, [e]}
          {k, s, e} -> {key, for(%{row: %{} = r} = a <- agents, own?(k, s, e, r), do: a)}
        end
      end

    chosen = for {_, [_ | _] = es} <- owners, e <- es, uniq: true, do: e
    rows = for %{row: %{} = r} <- chosen, do: r

    view =
      Map.new(whole, fn {scope, part} ->
        {scope,
         Map.new(part, fn
           {:agents, es} -> {:agents, Enum.filter(es, &(&1 in chosen))}
           {k, es} when is_list(es) -> {k, Enum.filter(es, &Enum.any?(rows, own(k, scope, &1)))}
           other -> other
         end)}
      end)

    %{
      view: view,
      missing: for({key, nil} <- owners, do: key),
      past_bound: [],
      joined:
        for({key, es} when es != nil <- owners, into: %{}, do: {key, Enum.map(es, & &1.key)})
    }
  end

  # A kind's rows come in no promised order, but for the session files (`Fold.view/3`).
  defp sorted(%{view: view} = answer) do
    sort = fn
      {:sessions, es} -> {:sessions, es}
      {k, es} when is_list(es) -> {k, Enum.sort_by(es, & &1.key)}
      other -> other
    end

    view = Map.new(view, fn {scope, part} -> {scope, Map.new(part, sort)} end)
    joined = Map.new(answer.joined, fn {key, agents} -> {key, Enum.sort(agents)} end)
    %{answer | view: view, joined: joined}
  end

  defp own(kind, scope, entry), do: &own?(kind, scope, entry, &1)

  property "a view of rows is the whole view filtered by the join rule, over any reads" do
    topics = for {t, _, _} <- @sources, do: t

    check all(
            reads <- list_of(read(), max_length: 40),
            named <- list_of(tuple({member_of(topics), integer(1..6)}), max_length: 5),
            max_runs: 300
          ) do
      fold = fold(reads)
      whole = Fold.view(fold, 5)
      answer = Fold.view_of(fold, 5, :all, named)
      assert sorted(answer) == sorted(expected(whole, named))

      # The tree of the chosen agents is their part of the whole tree: `Tree` joins by one rule.
      tree = Tree.agents(answer.view, all: true).agents
      names = for a <- tree, do: {a.host, a.name}
      all = Tree.agents(whole, all: true).agents
      assert tree == Enum.filter(all, &({&1.host, &1.name} in names))

      # Some kinds alone choose the same agents, and leave the other kinds out.
      some = Fold.view_of(fold, 5, [:stream], named)
      assert some.view[{"h1", "stream"}].stream == answer.view[{"h1", "stream"}].stream
      refute Map.has_key?(some.view[{"h1", "agents"}], :agents)
      assert Map.delete(some, :view) == Map.delete(answer, :view)
    end
  end

  property "after any reads the index is the one made from the rows there are" do
    check all(reads <- list_of(read(), max_length: 60), max_runs: 300) do
      fold = fold(reads)

      for {topic, scope, kind} <- @sources do
        made =
          for {id, row} <- fold.rows[topic], key <- Join.keys(kind, scope, row), reduce: %{} do
            acc -> Map.update(acc, key, %{id => true}, &Map.put(&1, id, true))
          end

        assert fold.index[topic] == made
      end
    end
  end

  defp agent(id, more),
    do: Map.merge(%{id: id, host: "h1", name: "n#{id}", account: "a", session_id: "s#{id}"}, more)

  defp put(fold, topic, ids, rows),
    do: elem(Fold.read(fold, topic, ids, {:ok, %{read_at: 1, rows: rows}}), 0)

  defp names(%{view: view}),
    do: for({_, p} <- view, %{row: r} <- p[:agents] || [], do: r.name) |> Enum.sort()

  test "an agent keeps only the rows of the session and account its row names now" do
    old = %{id: 7, account: "a", session_id: "s1"}
    moved = %{id: 8, account: "b", session_id: "s1"}

    fold =
      empty()
      |> put("sessions:h1", :all, [agent(1, %{})])
      |> put("transcripts:h1:a", :all, [old])
      |> put("transcripts:h1:b", :all, [moved])

    named = [in_a, in_b] = [{"transcripts:h1:a", 7}, {"transcripts:h1:b", 8}]
    one = Fold.view_of(fold, 1, :all, named)
    assert one.joined == %{in_a => [{"sessions:h1", 1}], in_b => []}
    assert names(one) == ["n1"]

    # The agent moves to the other account, then goes on in a new session.
    fold = put(fold, "sessions:h1", [1], [agent(1, %{account: "b"})])
    joined = Fold.view_of(fold, 1, :all, named).joined
    assert joined == %{in_a => [], in_b => [{"sessions:h1", 1}]}
    fold = put(fold, "sessions:h1", [1], [agent(1, %{session_id: "s2"})])
    none = Fold.view_of(fold, 1, :all, named)
    assert {none.joined, none.missing} == {%{in_a => [], in_b => []}, []}
    assert names(none) == []
  end

  test "a row chooses every agent of its session, on two hosts; an agent's row only itself" do
    fold =
      empty()
      |> put("sessions:h1", :all, [agent(1, %{session_id: "s"}), agent(2, %{session_id: "s"})])
      |> put("sessions:h2", :all, [agent(3, %{host: "h2", session_id: "s"})])
      |> put("transcripts:h1:a", :all, [%{id: 7, account: "a", session_id: "s"}])

    assert names(Fold.view_of(fold, 1, :all, [{"transcripts:h1:a", 7}])) == ["n1", "n2", "n3"]
    one = Fold.view_of(fold, 1, :all, [{"sessions:h1", 2}])
    assert names(one) == ["n2"]
    assert [%{key: {_, 7}}] = one.view[{"h1", "a"}].transcripts
  end

  # A session file's row is its file's, so the process it names, and so its agent, can change.
  # The cue names only the file's row. As `Tracker.view/2` says, the caller names beside it the
  # agent rows its last answer joined the row to, and each of them reads as in the whole tree.
  describe "a session file that passes from agent A to another process" do
    @file_row {"registry:h1:a", 7}
    @a {"sessions:h1", 1}
    @b {"sessions:h1", 2}

    defp parent(id, start, more \\ %{}) do
      row = %{kind: "delegate", role: "parent", parent: "main", project: "app"}
      row = Map.merge(row, %{status: "running", pid: 70, proc_start: start})
      agent(id, Map.merge(row, more))
    end

    defp file(fold, start, more \\ %{}) do
      row = %{id: 7, pid: 70, proc_start: start, alive: :live, status: "busy", session_id: "s1"}
      put(fold, "registry:h1:a", [7], [Map.merge(row, more)])
    end

    defp of_a do
      fold = empty() |> put("sessions:h1", :all, [parent(1, "Sat 1")]) |> file("Sat 1")
      answer = Fold.view_of(fold, 1, :all, [@file_row])
      assert answer.joined == %{@file_row => [@a]}
      assert states(answer) == %{"n1" => "working"}
      {fold, answer.joined}
    end

    defp states(%{view: view}),
      do: Map.new(Tree.agents(view, all: true).agents, &{&1.name, &1.state})

    # The next refresh on the row's cue: the row, and the agents it was last joined to.
    defp next(fold, joined) do
      answer = Fold.view_of(fold, 1, :all, [@file_row | joined[@file_row]])
      whole = states(%{view: Fold.view(fold, 1)})
      assert states(answer) == Map.take(whole, Map.keys(states(answer)))
      answer
    end

    test "/clear keeps the process, so the same agent" do
      {fold, joined} = of_a()
      answer = fold |> file("Sat 1", %{session_id: "s9", status: "idle"}) |> next(joined)
      assert answer.joined[@file_row] == [@a]
      assert states(answer) == %{"n1" => "idle"}
    end

    test "a pid used again, the file read before A's end: A turns unread with no cue" do
      {fold, joined} = of_a()
      fold = fold |> put("sessions:h1", [2], [parent(2, "Sun 2")]) |> file("Sun 2")
      # The file's row alone does not reach A.
      assert states(Fold.view_of(fold, 1, :all, [@file_row])) == %{"n2" => "working"}
      answer = next(fold, joined)
      assert answer.joined == %{@file_row => [@b], @a => [@a]}
      assert states(answer) == %{"n1" => "unread", "n2" => "working"}
    end

    test "a pid used again, A's end read first: A has its own cue, and the file changes nothing" do
      {fold, joined} = of_a()
      fold = put(fold, "sessions:h1", [1], [parent(1, "Sat 1", %{status: "stopped"})])
      assert states(Fold.view_of(fold, 1, :all, [@a])) == %{"n1" => "gone"}
      fold = fold |> put("sessions:h1", [2], [parent(2, "Sun 2")]) |> file("Sun 2")
      assert states(next(fold, joined)) == %{"n1" => "gone", "n2" => "working"}
    end

    test "a file whose start is no longer read belongs to none, then to A again" do
      {fold, joined} = of_a()
      fold = file(fold, nil, %{alive: :unknown})
      answer = next(fold, joined)
      assert answer.joined[@file_row] == []
      assert states(answer) == %{"n1" => "unread"}
      assert states(fold |> file("Sat 1") |> next(answer.joined)) == %{"n1" => "working"}
    end

    test "A, then no start, then B between two answers" do
      {fold, joined} = of_a()
      fold = put(fold, "sessions:h1", [2], [parent(2, "Sun 2")])
      answer = fold |> file(nil) |> file("Sun 2") |> next(joined)
      assert states(answer) == %{"n1" => "unread", "n2" => "working"}
    end

    test "a deleted row's id given to another file between two answers" do
      {fold, joined} = of_a()
      fold = put(fold, "sessions:h1", [2], [parent(2, "Sun 2", %{pid: 71})])
      gone = put(fold, "registry:h1:a", [7], [])
      assert %{missing: [@file_row]} = answer = next(gone, joined)
      assert states(answer) == %{"n1" => "unread"}
      answer = gone |> file("Sun 2", %{pid: 71}) |> next(joined)
      assert states(answer) == %{"n1" => "unread", "n2" => "working"}
    end
  end

  @many 5_000

  test "a row of an agent goes with each host's row of its name" do
    there = fn id, host, fence ->
      row = %{id: id, name: id, host: host, fence: fence, here: false, state: "idle"}

      Map.merge(row, %{project: "a", parent: "m", why: nil, since: nil})
      |> Map.merge(%{account: "a", session_id: nil})
    end

    fold =
      empty()
      |> Fold.source("host_agents:mac", {"mac", "host_agents"}, :host_agents)
      |> Fold.source("host_agents:box", {"box", "host_agents"}, :host_agents)
      |> put("sessions:h1", :all, [agent(1, %{kind: "delegate", parent: "m", status: "ended"})])
      |> put("host_agents:mac", :all, [there.("n1", "mac", 1), there.("n2", "mac", 2)])
      |> put("host_agents:box", :all, [there.("n1", "box", 3)])

    whole = Tree.agents(Fold.view(fold, 1, :all)).agents |> Enum.filter(&(&1.name == "n1"))
    assert [%{host: "box"}] = whole

    for row <- [{"sessions:h1", 1}, {"host_agents:mac", "n1"}, {"host_agents:box", "n1"}],
        do: assert(Tree.agents(Fold.view_of(fold, 1, :all, [row]).view).agents == whole)
  end

  test "the work and the answer of one row do not grow with the fold" do
    agents = for i <- 1..@many, do: agent(i, %{})
    transcripts = for i <- 1..@many, do: %{id: i, account: "a", session_id: "s#{i}"}

    fold =
      empty() |> put("sessions:h1", :all, agents) |> put("transcripts:h1:a", :all, transcripts)

    {:reductions, before} = Process.info(self(), :reductions)
    answer = Fold.view_of(fold, 1, :all, [{"transcripts:h1:a", 70}])
    {:reductions, later} = Process.info(self(), :reductions)
    assert names(answer) == ["n70"]
    assert later - before < @many
  end

  defmodule Memory do
    @moduledoc false
    @behaviour CodingAgentFramework.Tracker.Source

    @impl true
    def open(opts), do: {:ok, Map.new(opts[:rows], &{&1.id, &1})}

    @impl true
    def describe(opts), do: %{topic: opts[:topic], scope: opts[:scope], kind: opts[:kind]}

    @impl true
    def read(rows, :all), do: {:ok, %{read_at: 1, rows: Map.values(rows)}}
    def read(rows, ids), do: {:ok, %{read_at: 1, rows: Enum.flat_map(ids, &List.wrap(rows[&1]))}}
  end

  # A turn stays under the account it ran on (F-892), and its agent's row names the newest one.
  test "an agent that moved to another account keeps its turns from before the move" do
    source = fn topic, scope, kind, rows ->
      {Memory, topic: topic, scope: {"h1", scope}, kind: kind, rows: rows}
    end

    turns = [
      %{id: 1, account: "a", session_id: "s1"},
      %{id: 2, account: "b", session_id: "s1"},
      %{id: 3, account: "b", session_id: "s2"}
    ]

    opts = [
      timer: false,
      clock: fn -> 10 end,
      sources: [
        source.("sessions:h1", "agents", :agents, [agent(1, %{account: "b"})]),
        source.("turn_costs:h1", "turn_costs", :turn_costs, turns)
      ]
    ]

    t = TrackerSetup.loaded(opts, &start_supervised!({Tracker, &1}))
    before = {"turn_costs:h1", 1}
    assert {:ok, answer} = Tracker.view(t, rows: [before])
    assert answer.joined == %{before => [{"sessions:h1", 1}]}
    assert names(answer) == ["n1"]
    shown = for e <- answer.view[{"h1", "turn_costs"}].turn_costs, do: e.row.id
    assert Enum.sort(shown) == [1, 2]
  end

  test "Tracker.view/2 takes rows beside parts, and refuses a topic no source has by name" do
    source = fn topic, scope, kind, rows ->
      {Memory, topic: topic, scope: {"h1", scope}, kind: kind, rows: rows}
    end

    transcripts = for i <- 1..3, do: %{id: i, account: "a", session_id: "s#{i}"}

    opts = [
      timer: false,
      clock: fn -> 10 end,
      sources: [
        source.("sessions:h1", "agents", :agents, [agent(1, %{}), agent(2, %{})]),
        source.("transcripts:h1:a", "a", :transcripts, transcripts)
      ]
    ]

    t = TrackerSetup.loaded(opts, &start_supervised!({Tracker, &1}))
    {:ok, whole} = Tracker.view(t)
    named = [{"transcripts:h1:a", 2}, {"transcripts:h1:a", 3}, {"sessions:h1", 9}]

    assert {:ok, answer} = Tracker.view(t, rows: named)
    assert sorted(answer) == sorted(expected(whole, named))
    assert answer.missing == [{"sessions:h1", 9}]

    assert answer.joined ==
             %{{"transcripts:h1:a", 2} => [{"sessions:h1", 2}], {"transcripts:h1:a", 3} => []}

    assert names(answer) == ["n2"]

    assert {:ok, %{view: part}} = Tracker.view(t, rows: named, parts: [:transcripts])
    assert part[{"h1", "agents"}] == Map.take(whole[{"h1", "agents"}], [:sources, :age])
    assert [%{key: {_, 2}}] = part[{"h1", "a"}].transcripts

    assert {:ok, %{view: none, missing: [], joined: joined}} = Tracker.view(t, rows: [])
    assert joined == %{}
    assert none[{"h1", "agents"}] == %{whole[{"h1", "agents"}] | agents: []}

    assert Tracker.view(t, rows: [{"x:h1", 1}, {"sessions:h1", 1}]) ==
             {:refused, {:unknown_topics, ["x:h1"]}}

    for bad <- [:all, [1], [{:topic, 1}]],
        do: assert(Tracker.view(t, rows: bad) == {:refused, {:bad, :rows}})
  end
end
