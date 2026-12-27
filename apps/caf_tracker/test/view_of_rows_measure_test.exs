defmodule CodingAgentFramework.ViewOfRowsMeasureTest do
  # What a view of rows costs beside the whole view, and the index per cue (F-886), at 40 agents
  # and at 1,290, of which 40 run. It prints its numbers and asserts no time.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{TestHost, Tracker, TrackerSetup}
  alias CodingAgentFramework.Tracker.{Fold, Tree}

  @moduletag :measure
  @running 40
  @start "Thu Dec 24 09:00:00 2026"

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

  defp agent(i) do
    base = %{id: i, host: "h", name: "agent-#{i}", kind: "delegate", role: "delegate"}
    status = if i <= @running, do: "running", else: "ended"
    note = ~s({"note":"#{String.duplicate("n", 200)}"})

    Map.merge(base, %{parent: "main", project: "app", account: "a", session_id: "session-#{i}"})
    |> Map.merge(%{
      status: status,
      pid: 1_000 + i,
      proc_start: @start,
      cwd: "/w/#{i}",
      meta: note
    })
  end

  # A transcript's row with its newest 100 calls.
  defp transcript(i) do
    tools =
      for t <- 1..100,
          do: %{id: "tu-#{i}-#{t}", name: "Bash", started_at: t, ended_at: t + 1, ms: 1}

    %{id: i, account: "a", session_id: "session-#{i}", path: "/t/#{i}.jsonl", tools: tools}
    |> Map.merge(%{agent_tools: %{}, subagents: %{}, files: %{}, shells: %{}, last_event_at: 1})
  end

  defp event(i, n) do
    data = ~s({"tool_use_id":"tu-#{i}","duration_ms":5})
    row = %{id: i, account: "a", session_id: "session-#{rem(i, n) + 1}", written_at: i}
    Map.merge(row, %{event: "PostToolUse", data: data})
  end

  defp sources(n) do
    stream = &%{id: &1, session: "session-#{&1}", gone: &1 > @running, idle: false, requests: %{}}
    file = &%{id: &1, pid: 1_000 + &1, proc_start: @start, alive: :live}

    for {topic, scope, kind, rows} <- [
          {"sessions:h", "agents", :agents, Enum.map(1..n, &agent/1)},
          {"stream:h", "stream", :stream, Enum.map(1..n, stream)},
          {"transcripts:h:a", "a", :transcripts, Enum.map(1..n, &transcript/1)},
          {"registry:h:a", "a", :sessions, Enum.map(1..@running, file)},
          {"intake:h:a", "a", :events, Enum.map(1..(n * 10), &event(&1, n))}
        ],
        do: {Memory, topic: topic, scope: {"h", scope}, kind: kind, rows: rows}
  end

  defp reductions(pid), do: pid |> Process.info(:reductions) |> elem(1)

  # The median time of 9 calls, the `Tracker`'s reductions per call, and the answer's words.
  defp call(t, opts) do
    before = reductions(t)
    times = for _ <- 1..9, do: elem(:timer.tc(fn -> {:ok, _} = Tracker.view(t, opts) end), 0)
    work = div(reductions(t) - before, 9)
    {:ok, answer} = Tracker.view(t, opts)
    words = :erts_debug.flat_size(answer)
    "#{Enum.at(Enum.sort(times), 4)} us, #{work} reductions, #{words} words"
  end

  # The cost in the fold of one cue that changes the row: the median of 9 batches of 500.
  defp cue(fold, topic, row, change) do
    reads = for i <- 1..500, do: {:ok, %{read_at: i, rows: [change.(row, i)]}}
    read = &elem(Fold.read(&2, topic, [7], &1), 0)
    before = reductions(self())
    batch = fn -> Enum.reduce(reads, fold, read) end
    times = for _ <- 1..9, do: elem(:timer.tc(batch), 0) / 500
    work = div(reductions(self()) - before, 9 * 500)
    [least | _] = sorted = Enum.sort(times)

    "#{Float.round(Enum.at(sorted, 4), 2)} us (least #{Float.round(least, 2)}), #{work} reductions"
  end

  # The fold with a topic's rows of a kind with no key, so nothing of them is indexed.
  defp plain(fold, topic) do
    fold = put_in(fold, [Access.key(:sources), topic, :kind], :no_key)
    put_in(fold, [Access.key(:index), topic], %{})
  end

  for n <- [40, 1_290] do
    test "a view of rows and the index at #{n} agents" do
      n = unquote(n)
      opts = [sources: sources(n), timer: false, clock: fn -> 10 end]
      t = TrackerSetup.loaded(opts, &start_supervised!({Tracker, &1}))
      parts = [parts: Tree.kinds()]
      named = &for i <- 1..&1, do: {"transcripts:h:a", i}
      fold = TestHost.state_of(t).fold
      say = &IO.puts("measure #{n} agents: #{&1}: #{&2}")

      say.("load", inspect(TestHost.read_load!()))
      say.("whole view", call(t, parts))
      say.("one row", call(t, [rows: named.(1)] ++ parts))
      say.("five rows", call(t, [rows: named.(5)] ++ parts))
      say.("no row", call(t, [rows: []] ++ parts))

      # Flat sizes count shared terms each time, so the index's is its upper bound.
      # `:erts_debug.size/1` counts them once and did not end in minutes on 1,290 agents.
      say.("flat words of the rows", :erts_debug.flat_size(fold.rows))
      say.("flat words of the index", :erts_debug.flat_size(fold.index))

      for {topic, row, name, change} <- [
            {"transcripts:h:a", transcript(7), "transcript", &Map.put(&1, :last_event_at, &2)},
            {"sessions:h", agent(7), "agent", &Map.put(&1, :updated_at, &2)},
            {"sessions:h", agent(7), "agent in a new session", &%{&1 | session_id: "n#{&2}"}}
          ] do
        say.("a cue of one #{name}, indexed", cue(fold, topic, row, change))
        say.("a cue of one #{name}, not indexed", cue(plain(fold, topic), topic, row, change))
      end

      assert {:ok, %{missing: []}} = Tracker.view(t, rows: named.(5))
    end
  end
end
