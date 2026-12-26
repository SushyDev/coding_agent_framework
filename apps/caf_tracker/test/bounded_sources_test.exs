defmodule CodingAgentFramework.BoundedSourcesTest do
  @moduledoc """
  The `Tracker`'s sources whose whole read is bounded (F-917b). A named id of a source bounded
  by a count, such as the leases, is in `past_bound`: the row may be in its table. A named id
  of every other source is in `missing` as before. `Intake`'s read keeps each session's newest
  calls, and its ids stay in `missing` when the `Tracker` has no row.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Intake.Table
  alias CodingAgentFramework.{Store, TestHost, Tracker, TrackerSetup}
  alias CodingAgentFramework.Tracker.{Fold, TableSource, Tree}

  defmodule Memory do
    @moduledoc "A source of rows in memory; `all:` names the ids its whole read answers."
    @behaviour CodingAgentFramework.Tracker.Source

    @impl true
    def open(opts), do: {:ok, %{rows: Map.new(opts[:rows], &{&1.id, &1}), all: opts[:all]}}

    @impl true
    def describe(opts) do
      %{topic: opts[:topic], scope: opts[:scope], kind: opts[:kind]}
      |> Map.merge(Map.new(Keyword.take(opts, [:bounded])))
    end

    @impl true
    def read(%{rows: rows, all: nil}, :all), do: {:ok, %{read_at: 1, rows: Map.values(rows)}}
    def read(%{rows: rows, all: all}, :all), do: {:ok, %{read_at: 1, rows: rows(rows, all)}}
    def read(%{rows: rows}, ids), do: {:ok, %{read_at: 1, rows: rows(rows, ids)}}

    defp rows(rows, ids), do: Enum.flat_map(ids, &List.wrap(rows[&1]))
  end

  defp agents(rows \\ [%{id: 1, host: "h", name: "m1", account: "work", session_id: "s1"}]),
    do: {Memory, topic: "sessions:h", scope: {"h", "agents"}, kind: :agents, rows: rows}

  defp tracker(sources),
    do:
      TrackerSetup.loaded(
        [sources: sources, timer: false, clock: fn -> 10 end],
        &start_supervised!({Tracker, &1})
      )

  test "an id past a bounded source's read is in past_bound, and not in missing" do
    leases = for id <- 1..4, do: %{id: id, host: "h"}

    # The whole read keeps leases 3 and 4, as a bound of 2 would; 1 and 2 are in the table.
    bounded =
      {Memory,
       topic: "scheduler:h",
       scope: {"h", "leases"},
       kind: :leases,
       rows: leases,
       all: [3, 4],
       bounded: true}

    t = tracker([agents(), bounded])
    named = [{"scheduler:h", 1}, {"scheduler:h", 3}, {"scheduler:h", 9}, {"sessions:h", 9}]

    assert {:ok, answer} = Tracker.view(t, rows: named)
    assert answer.past_bound == [{"scheduler:h", 1}, {"scheduler:h", 9}]
    assert answer.missing == [{"sessions:h", 9}]
    assert answer.joined == %{{"scheduler:h", 3} => []}

    # A cue by id brings the row, as it brings any row.
    Tracker.cue(t, %{topic: "scheduler:h", ids: [1]})

    assert {:ok, %{past_bound: [], missing: [], joined: joined}} =
             Tracker.view(t, rows: [{"scheduler:h", 1}])

    assert joined == %{{"scheduler:h", 1} => []}
  end

  test "a session with more than 200 calls shows its newest calls' times, and its events' ids stay in missing" do
    path = Path.join(TestHost.test_dir(), "calls.db")
    {:ok, db} = Table.open(path)
    Store.query(db, "INSERT INTO intake_starts VALUES ('h', 1)", [])

    ids =
      Store.transaction(db, fn ->
        for n <- 1..250 do
          data = JSON.encode!(%{"tool_use_id" => "tu#{n}", "duration_ms" => n})
          add(db, "s1", "PostToolUse", data, n)
        end
      end)

    stop = add(db, "s1", "Stop", "{}", 251)
    opts = [table: Table, db: path, host: "h", account: "work"]
    refute TableSource.describe(opts).bounded

    # The whole read: each session's 200 newest calls with a time, and its newest row.
    {:ok, source} = TableSource.open(opts)
    {:ok, %{rows: rows}} = TableSource.read(source, :all)
    assert Enum.map(rows, & &1.id) == Enum.drop(ids, 50) ++ [stop]

    tools = for n <- 250..1//-1, do: %{id: "tu#{n}", name: "Bash", started_at: n, ms: 1}
    transcript = %{id: 1, account: "work", session_id: "s1", tools: tools, agent_tools: %{}}
    agent = %{id: 1, host: "h", name: "m1", kind: "main", account: "work", session_id: "s1"}
    agent = Map.put(agent, :status, "running")

    fold =
      Fold.new()
      |> Fold.source("sessions:h", {"h", "agents"}, :agents)
      |> Fold.source("transcripts:h:work", {"h", "work"}, :transcripts)
      |> Fold.source("intake:h:work", {"h", "work"}, :events)
      |> put("sessions:h", [agent])
      |> put("transcripts:h:work", [Map.put(transcript, :last_event_at, 0)])
      |> put("intake:h:work", rows)

    {:ok, calls} = Tree.tool_calls(Fold.view(fold, 1_000), "m1", limit: 200)
    assert Enum.map(calls, & &1.duration_ms) == Enum.to_list(250..51//-1)

    # Through the `Tracker`: the oldest call's row is not in the whole read, and a never
    # written id is not in the table; both are in `missing`, as an event row was before.
    events = {TableSource, opts}
    t = tracker([agents(), events])
    [oldest | _] = ids
    named = [{"intake:h:work", oldest}, {"intake:h:work", stop + 1}]
    assert {:ok, %{missing: ^named, past_bound: []}} = Tracker.view(t, rows: named)

    # A cue brings the row by id.
    Tracker.cue(t, %{topic: "intake:h:work", ids: [oldest]})
    later = {"intake:h:work", stop + 1}

    assert {:ok, %{missing: [^later], past_bound: [], joined: joined}} =
             Tracker.view(t, rows: named)

    assert joined == %{{"intake:h:work", oldest} => [{"sessions:h", 1}]}
  end

  defp add(db, session, event, data, at) do
    row = %{key: "#{event}:#{at}", event: event, session_id: session, data: data}
    {:new, id} = Table.insert(db, "h", "work", Map.merge(row, %{problem: nil, hold: false}), at)
    id
  end

  defp put(fold, topic, rows),
    do: elem(Fold.read(fold, topic, :all, {:ok, %{read_at: 1, rows: rows}}), 0)
end
