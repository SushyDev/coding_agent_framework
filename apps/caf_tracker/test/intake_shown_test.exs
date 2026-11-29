defmodule CodingAgentFramework.IntakeShownTest do
  @moduledoc """
  The `Tracker`'s intake source reads only what its views show (F-318): its read of every row
  answers `Intake.Table.shown/3`'s rows, and the tree and the tool calls read from it answer
  the same as from every row, on a table of old settled rows, before and after a cue by id.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Intake.Table
  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Tracker.{Fold, TableSource, Tree}

  @sessions ~w(s1 s2 s3 s4)
  # Each session's file: a turn under way, a shell after the turn, idle, and a shell whose
  # file changed before the newest Stop.
  @files %{
    "s1" => {"busy", 0},
    "s2" => {"shell", 1_000_000},
    "s3" => {"idle", 1_000_000},
    "s4" => {"shell", 1}
  }

  setup do
    path = Path.join(TestHost.test_dir(), "shown.db")
    {:ok, db} = Table.open(path)
    Store.query(db, "INSERT INTO intake_starts VALUES ('h', 1)", [])
    Store.transaction(db, fn -> Enum.each(1..600, &insert(db, row(&1))) end)
    %{db: db, path: path}
  end

  test "the tree and the tool calls read from the narrow rows answer as from every row", %{
    db: db,
    path: path
  } do
    {:ok, source} = TableSource.open(table: Table, db: path, host: "h", account: "work")
    {:ok, %{rows: whole}} = Table.rows(db, "h", "work")
    {:ok, %{rows: narrow}} = TableSource.read(source, :all)

    assert length(narrow) < length(whole) / 2
    assert Enum.map(narrow, & &1.id) == Enum.map(Table.shown(db, "h", "work"), & &1.id)

    before = fold(whole)
    now = fold(narrow)
    assert same(before, now)

    # The tree shows what the test is about: a count with its start, and calls' own times.
    tree = Tree.agents(Fold.view(now, 2_000_000), all: true)

    assert Enum.any?(
             tree.agents,
             &match?(%{background: %{count: n, since: at}} when n > 0 and at < 200, &1)
           )

    {:ok, calls} = Tree.tool_calls(Fold.view(now, 2_000_000), "m1")
    assert Enum.any?(calls, &is_integer(&1.duration_ms))

    # New rows come by id, as a cue reads them: the two still answer the same.
    ids = for i <- 601..640, do: insert(db, row(i))
    {:ok, %{rows: more}} = TableSource.read(source, ids)
    assert same(read(before, ids, more), read(now, ids, more))
  end

  test "a table of old settled rows reads each session's newest row and few others", %{db: db} do
    shown = Table.shown(db, "h", "work")
    events = Enum.frequencies_by(shown, & &1.event)

    # Of 600 rows: the post-tool rows with a time, the Stops that list a shell or are their
    # session's newest, and each session's newest row; no settled request or prompt but those.
    assert map_size(events) <= 4
    assert Enum.count(shown, &(&1.event in ["PermissionRequest", "UserPromptSubmit"])) <= 4
    assert length(shown) < 300

    for s <- @sessions do
      own = for r <- shown, r.session_id == s, do: r.written_at
      {:ok, newest} = Table.newest(db, "h", "work", s)
      assert Enum.max(own) == newest
    end
  end

  defp same(a, b) do
    va = Fold.view(a, 2_000_000)
    vb = Fold.view(b, 2_000_000)
    names = for s <- @sessions, do: "m" <> String.trim_leading(s, "s")

    Tree.agents(va, all: true) == Tree.agents(vb, all: true) and
      Enum.all?(names, &(Tree.tool_calls(va, &1) == Tree.tool_calls(vb, &1)))
  end

  defp read(fold, ids, rows) do
    {fold, _} = Fold.read(fold, "intake:h:work", ids, {:ok, %{read_at: 2, rows: rows}})
    fold
  end

  # The other sources as the tree reads them: an agent per session, its session file, and a
  # transcript whose calls are the post-tool rows' ids.
  defp fold(events) do
    agents =
      for {s, i} <- Enum.with_index(@sessions, 1) do
        %{id: i, host: "h", name: "m#{i}", kind: "main", parent: nil, project: "p#{i}"}
        |> Map.merge(%{account: "work", session_id: s, status: "running", pid: 100 + i})
        |> Map.put(:proc_start, "Sat Nov 21 09:00:00 2026")
      end

    files =
      for {s, i} <- Enum.with_index(@sessions, 1) do
        {status, at} = @files[s]

        %{id: i, session_id: s, pid: 100 + i, proc_start: "Sat Nov 21 09:00:00 2026"}
        |> Map.merge(%{status: status, status_updated_at: at, alive: :live, updated_at: at})
      end

    transcripts =
      for {s, i} <- Enum.with_index(@sessions, 1) do
        calls =
          for n <- 640..1//-1,
              rem(n, 4) == i - 1,
              do: %{id: "tu#{n}", name: "Bash", started_at: n, ended_at: n + 1, ms: 1}

        %{id: i, account: "work", session_id: s, tools: calls, agent_tools: %{}, last_event_at: 0}
      end

    Fold.new()
    |> Fold.source("sessions:h", {"h", "agents"}, :agents)
    |> Fold.source("registry:h:work", {"h", "work"}, :sessions)
    |> Fold.source("transcripts:h:work", {"h", "work"}, :transcripts)
    |> Fold.source("intake:h:work", {"h", "work"}, :events)
    |> put("sessions:h", agents)
    |> put("registry:h:work", files)
    |> put("transcripts:h:work", transcripts)
    |> put("intake:h:work", events)
  end

  defp put(fold, topic, rows) do
    {fold, _} = Fold.read(fold, topic, :all, {:ok, %{read_at: 1, rows: rows}})
    fold
  end

  # Row `n` of session `s<n mod 4 + 1>`: old settled requests and prompts, Stops that list
  # shells now and then (some ended long ago), post-tool rows with and without a time, and
  # bodies of other shapes. A held request moved late has a time past its later rows.
  defp row(n) do
    s = "s#{rem(n, 4) + 1}"
    at = if rem(n, 97) == 0, do: n + 500, else: n

    {event, data, hold} =
      case rem(div(n, 4), 8) do
        0 -> {"PermissionRequest", "{}", "answered"}
        1 -> {"UserPromptSubmit", ~s({"prompt":"go"}), nil}
        2 -> {"Stop", stop(n), nil}
        3 -> {"PostToolUse", JSON.encode!(%{"tool_use_id" => "tu#{n}", "duration_ms" => n}), nil}
        4 -> {"PostToolUseFailure", JSON.encode!(%{"tool_use_id" => "tu#{n}"}), nil}
        5 -> {"PostToolUse", odd(n), nil}
        6 when n > 520 -> {"Stop", stop(n), nil}
        6 -> {"Stop", odd(n), nil}
        7 -> {"PermissionRequest", "{}", "lost"}
      end

    [s, "k#{n}", event, data, hold, at]
  end

  defp stop(n) do
    tasks =
      cond do
        # A command the newest Stops list that old ones listed too: its `since` is old.
        n > 520 or (n < 200 and rem(n, 3) == 0) -> [%{"id" => "b0", "type" => "shell"}]
        rem(n, 3) == 0 -> [%{"id" => "b#{div(n, 64)}", "type" => "shell"}]
        rem(n, 5) == 0 -> [%{"id" => "a#{n}", "type" => "agent"}, "text"]
        true -> []
      end

    JSON.encode!(%{"background_tasks" => tasks})
  end

  defp odd(n) do
    Enum.at(
      [
        "not json",
        ~s({"background_tasks":{"x":{"id":"b1","type":"shell"}}}),
        ~s([1,2]),
        ~s({"tool_use_id":"tu#{n}","duration_ms":-1}),
        ~s({"tool_use_id":"tu#{n}","duration_ms":1.5})
      ],
      rem(n, 5)
    )
  end

  defp insert(db, [s, key, event, data, hold, at]) do
    [[id]] =
      Store.query(
        db,
        "INSERT INTO intake_events (host, account, key, event, session_id, data, hold, " <>
          "written_at) VALUES ('h', 'work', ?1, ?2, ?3, ?4, ?5, ?6) RETURNING id",
        [key, event, s, data, hold, at]
      )

    id
  end
end
