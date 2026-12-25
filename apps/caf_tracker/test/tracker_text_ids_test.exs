defmodule CodingAgentFramework.TrackerTextIdsTest do
  # A table whose ids are texts, as `Jobs`' are, is read by the ids its cues name (F-905), and
  # what a view then shows is what a read of every row gives.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Reader, Store, TestHost, Tracker, TrackerSetup}
  alias CodingAgentFramework.Tracker.{Fold, TableSource}

  defmodule Texts do
    def meta do
      %{
        schema: "CREATE TABLE IF NOT EXISTS texts (id TEXT PRIMARY KEY, v INTEGER);",
        table: "texts",
        reads: nil,
        columns: [:id, :v],
        scope: [],
        topic: "texts",
        host_topic: false,
        group: "texts",
        kind: :jobs,
        name: nil
      }
    end
  end

  # `TableSource`, telling the test what each read asks for.
  defmodule Source do
    @behaviour CodingAgentFramework.Tracker.Source
    alias CodingAgentFramework.Tracker.TableSource

    @impl true
    def open(opts), do: with({:ok, s} <- TableSource.open(opts), do: {:ok, {s, opts[:test]}})
    @impl true
    defdelegate describe(opts), to: TableSource
    @impl true
    def read({source, test}, ids) do
      send(test, {:read, ids})
      TableSource.read(source, ids)
    end
  end

  setup do
    path = Path.join(TestHost.test_dir(), "texts.db")
    {:ok, db} = Reader.open(Texts.meta(), path)
    for n <- 1..40, do: Store.insert(db, "texts", id: "t#{n}", v: 0)
    opts = [table: Texts, db: path, host: "h", test: self()]

    start = fn ->
      sources = [sources: [{Source, opts}], clock: fn -> 0 end, timer: false]

      TrackerSetup.loaded(sources, fn opts ->
        with({:ok, t} <- Tracker.start_link(opts), do: t)
      end)
    end

    tracker = start.()

    assert_received {:read, :all}
    %{db: db, opts: opts, start: start, tracker: tracker}
  end

  test "random writes and deletes, cued by text id, show what every row shows", ctx do
    for n <- 1..120 do
      ids = for _ <- 1..Enum.random(1..3), uniq: true, do: "t#{Enum.random(1..50)}"

      for id <- ids do
        if Enum.random(1..4) == 1,
          do: Store.query(ctx.db, "DELETE FROM texts WHERE id = ?1", [id]),
          else: Store.upsert(ctx.db, "texts", id: id, v: n)
      end

      Tracker.cue(ctx.tracker, %{topic: "texts", ids: ids})
      assert shown(ctx) == every(ctx)
      assert_received {:read, ^ids}
    end

    refute_received {:read, :all}
  end

  test "a cue of no id reads no row, and one with no list of ids reads every row", ctx do
    Tracker.cue(ctx.tracker, %{topic: "texts", pressure: :ok, ids: []})
    shown(ctx)
    refute_received {:read, :all}
    Tracker.cue(ctx.tracker, %{topic: "texts"})
    shown(ctx)
    assert_received {:read, :all}
  end

  test "a write whose cue was lost is shown after a restart, which reads every row", ctx do
    Store.upsert(ctx.db, "texts", id: "t1", v: 7)
    refute shown(ctx) == every(ctx)
    GenServer.stop(ctx.tracker)
    again = ctx.start.()
    assert_received {:read, :all}
    assert shown(%{ctx | tracker: again}) == every(ctx)
  end

  test "a write whose cue was lost is shown by the next cue that names no ids", ctx do
    Store.upsert(ctx.db, "texts", id: "t1", v: 7)
    Tracker.cue(ctx.tracker, %{topic: "texts", ids: ["t2"]})
    refute shown(ctx) == every(ctx)
    Tracker.cue(ctx.tracker, %{topic: "texts"})
    assert shown(ctx) == every(ctx)
  end

  defp shown(ctx) do
    {:ok, view} = Tracker.view(ctx.tracker)
    Enum.sort(view[{"h", "texts"}].jobs)
  end

  defp every(ctx) do
    {:ok, source} = TableSource.open(ctx.opts)
    %{topic: topic, scope: scope, kind: kind} = TableSource.describe(ctx.opts)
    fold = Fold.source(Fold.new(), topic, scope, kind)
    {fold, _} = Fold.read(fold, topic, :all, TableSource.read(source, :all))
    Enum.sort(Fold.view(fold, 0)[scope].jobs)
  end
end
