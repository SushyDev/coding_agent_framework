defmodule CodingAgentFramework.StopShellsTest do
  @moduledoc """
  The shells a session's `Stop` rows list are read once, as each row enters the `Tracker`'s view
  (F-935), from a real `Intake` table: at the first read of every row and at a cue's read by id.
  So is each post-tool row's own time, which the tool calls show.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Intake.Table
  alias CodingAgentFramework.{Store, TestHost, Tracker, TrackerSetup}
  alias CodingAgentFramework.Tracker.TableSource

  @topic "intake:h:work"
  @said String.duplicate("said ", 400)

  defmodule Memory do
    @moduledoc false
    @behaviour CodingAgentFramework.Tracker.Source

    @impl true
    def open(opts), do: {:ok, opts[:row]}

    @impl true
    def describe(opts), do: Map.new(Keyword.take(opts, [:topic, :scope, :kind]))

    @impl true
    def read(row, _ids), do: {:ok, %{read_at: 1, rows: [row]}}
  end

  setup do
    path = Path.join(TestHost.test_dir(), "intake.db")
    {:ok, db} = Table.open(path)
    Store.query(db, "INSERT INTO intake_starts VALUES ('h', 1)", [])
    # Two rows of the first read: "b1" is listed since 100.
    add(db, body(["b1"]), 100)
    add(db, body(["b1", "b2"]), 200)
    add(db, timed("tu1", 40), 100, "PostToolUse")
    # Posted before the session moved from another account.
    add(db, timed("tu0", 30), 90, "PostToolUse", "old")

    agent = %{id: 1, host: "h", name: "main", kind: "main", parent: nil, project: "app"}
    agent = Map.merge(agent, %{account: "work", status: "running", session_id: "s1"})
    calls = for i <- 3..0//-1, do: %{id: "tu#{i}", name: "Bash", started_at: i, ended_at: i}
    agents = %{"sub" => [%{id: "tu1", name: "Bash", started_at: 1, ended_at: 1}]}
    transcript = %{id: 1, account: "work", session_id: "s1", tools: calls, agent_tools: agents}

    sources = [
      {Memory, topic: "sessions:h", scope: {"h", "agents"}, kind: :agents, row: agent},
      {Memory, topic: "transcripts:h", scope: {"h", "work"}, kind: :transcripts, row: transcript},
      {TableSource, table: Table, db: path, host: "h", account: "work"},
      {TableSource, table: Table, db: path, host: "h", account: "old"}
    ]

    tracker =
      TrackerSetup.loaded([sources: sources, timer: false], &start_supervised!({Tracker, &1}))

    %{db: db, tracker: tracker}
  end

  test "a look decodes no body, and a cue's read only the body of its row", ctx do
    assert %{count: 2} = background(ctx)
    session = trace(ctx)

    background(ctx)
    assert decoded(session, ctx.tracker) == 0

    cue(ctx, add(ctx.db, body(["b2"]), 300))
    assert %{count: 1, since: 200} = background(ctx)
    background(ctx)
    assert decoded(session, ctx.tracker) == 1
    :trace.session_destroy(session)
  end

  test "a row's body is not kept, whichever way it came; its list is", ctx do
    id = add(ctx.db, body(["b3"]), 300)
    cue(ctx, id)
    {:ok, view} = Tracker.view(ctx.tracker, parts: [:events])
    rows = for %{row: %{event: "Stop"} = row} <- view[{"h", "work"}].events, do: row
    rows = Enum.sort_by(rows, & &1.id)

    assert Enum.map(rows, & &1.shells) == [["b1"], ["b1", "b2"], ["b3"]]
    assert %{id: ^id, event: "Stop", written_at: 300, data: data} = List.last(rows)
    # `data` is still a Stop input's JSON that lists the shells.
    assert JSON.decode!(data) == %{"background_tasks" => [%{"id" => "b3", "type" => "shell"}]}
    refute Enum.any?(rows, &(&1.data =~ "said"))
  end

  test "a row that comes by id is the newest", ctx do
    assert background(ctx) == %{count: 2, since: 100, source: "stop", groups: nil}
    cue(ctx, add(ctx.db, body(["b2", "b3"]), 300))
    assert background(ctx) == %{count: 2, since: 200, source: "stop", groups: nil}
  end

  test "a row that comes late with an older time moves since and not the count", ctx do
    cue(ctx, add(ctx.db, body(["b2", "b9"]), 50))
    assert background(ctx) == %{count: 2, since: 50, source: "stop", groups: nil}
  end

  test "a Stop that lists none after ones that did shows none", ctx do
    cue(ctx, add(ctx.db, body([]), 300))
    assert background(ctx) == %{count: 0, since: nil, source: "stop", groups: nil}
  end

  test "a body that is no JSON, or has another shape, lists none", ctx do
    for {body, i} <- Enum.with_index(["not json", "[1]", ~s({"background_tasks":{}}), nil]) do
      cue(ctx, add(ctx.db, body, 300 + i))
      assert background(ctx) == %{count: 0, since: nil, source: "stop", groups: nil}
    end

    # The rows before are still there for a later list.
    cue(ctx, add(ctx.db, body(["b1"]), 400))
    assert background(ctx) == %{count: 1, since: 100, source: "stop", groups: nil}
  end

  test "a call for the tool calls decodes no body, and a cue's read only the body of its row",
       ctx do
    assert %{"tu0" => 30, "tu1" => 40, "tu2" => nil} = durations(ctx)
    session = trace(ctx)
    durations(ctx)
    assert decoded(session, ctx.tracker) == 0

    cue(ctx, add(ctx.db, timed("tu2", 50), 300, "PostToolUseFailure"))
    assert %{"tu1" => 40, "tu2" => 50} = durations(ctx)
    durations(ctx)
    assert decoded(session, ctx.tracker) == 1
    :trace.session_destroy(session)
  end

  test "a subagent's calls show their own times", ctx do
    assert durations(ctx, "sub") == %{"tu1" => 40}
  end

  test "a post-tool body that is no JSON, or has another shape, gives no time", ctx do
    bodies = ["not json", "[1]", timed("tu2", -1), timed("tu2", 1.5), timed(2, 5), nil]

    for body <- bodies do
      cue(ctx, add(ctx.db, body, 300, "PostToolUse"))
      assert %{"tu0" => 30, "tu1" => 40, "tu2" => nil, "tu3" => nil} = durations(ctx)
    end
  end

  defp timed(id, ms), do: JSON.encode!(%{tool_use_id: id, tool_name: "Bash", duration_ms: ms})

  defp durations(ctx, agent \\ "main") do
    {:ok, calls} = Tracker.tool_calls(ctx.tracker, agent)
    Map.new(calls, &{&1.id, &1.duration_ms})
  end

  defp trace(ctx) do
    session = :trace.session_create(:stop_shells, self(), [])
    :trace.function(session, {JSON, :decode, 1}, true, [])
    :trace.process(session, ctx.tracker, true, [:call])
    session
  end

  defp background(ctx) do
    {:ok, %{agents: [%{name: "main", background: background}]}} = Tracker.agents(ctx.tracker)
    background
  end

  defp cue(ctx, id), do: Tracker.cue(ctx.tracker, %{topic: @topic, ids: [id]})

  # The decodes traced since the last count: every trace message sent before the marker is here.
  defp decoded(session, tracker) do
    ref = :trace.delivered(session, tracker)
    assert_receive {:trace_delivered, ^tracker, ^ref}
    count(tracker, 0)
  end

  defp count(tracker, n) do
    receive do
      {:trace, ^tracker, :call, {JSON, :decode, _}} -> count(tracker, n + 1)
    after
      0 -> n
    end
  end

  defp body(ids) do
    tasks = for id <- ids, do: %{id: id, type: "shell", command: "sleep 30"}
    tasks = tasks ++ [%{id: "a1", type: "agent"}]
    JSON.encode!(%{last_assistant_message: @said, background_tasks: tasks})
  end

  defp add(db, body, at, event \\ "Stop", account \\ "work") do
    key = "#{event}:#{System.unique_integer([:positive])}"
    row = %{key: key, event: event, session_id: "s1", data: body, problem: nil, hold: nil}
    {:new, id} = Table.insert(db, "h", account, row, at)
    id
  end
end
