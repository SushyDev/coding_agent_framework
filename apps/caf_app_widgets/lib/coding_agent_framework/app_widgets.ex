defmodule CodingAgentFramework.AppWidgets do
  @moduledoc """
  Keeps the widgets an app posts into an agent's conversation for events outside its
  transcript (F-479; `docs/design.md`, "Widgets"): a run ending, a proof attached, a landing.
  A pure module over one table of `caf.db`, `app_widgets`: it starts no process and keeps no
  connection (`Store.write/3`, `Store.snapshot/2`). Ids are in commit order because every
  insert takes the write lock first and no insert names its own id.

  A posted widget is shown in the agent's conversation (`Transcripts.conversation/3`'s
  `app_widgets:`), merged with its entries by time. Nothing is delivered to the agent and
  nothing is written into its transcript, so it costs the agent no tokens.

  Each row has an id from one sequence that never gives an id twice (`AUTOINCREMENT`), and
  rows are committed one writer at a time, so a reader that has seen id `n` has seen every
  row with an id below it. The conversation's cursors rely on that (`read/3`).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "caf.db")
      iex> alias CodingAgentFramework.AppWidgets
      iex> AppWidgets.post(path, "app-main", %{at: 5, kind: "show.run", data: %{run: 7}, ref: "run-7"})
      {:ok, :posted}
      iex> AppWidgets.post(path, "app-main", %{at: 5, kind: "show.run", data: %{run: 7}, ref: "run-7"})
      {:ok, :already}
      iex> {:ok, %{widgets: [%{widget: w}]}} = AppWidgets.read(path, "app-main", {:after, 0, 10})
      iex> {w.kind, w.ref, w.at, w.source, w.data}
      {"show.run", "run-7", 5, "app", %{"run" => 7}}
  """

  alias CodingAgentFramework.{Store, Widget}

  @schema """
  CREATE TABLE IF NOT EXISTS app_widgets (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    agent TEXT NOT NULL,
    ref TEXT,
    at INTEGER NOT NULL,
    kind TEXT NOT NULL,
    data TEXT NOT NULL,
    posted_at INTEGER NOT NULL);
  CREATE UNIQUE INDEX IF NOT EXISTS app_widgets_ref ON app_widgets (agent, ref);
  CREATE INDEX IF NOT EXISTS app_widgets_at ON app_widgets (agent, at, id);
  """

  # The most bytes of JSON a widget's `data` may take: a few KB, so a page stays small. The
  # same bound as an app's show tool's widget (F-478).
  @max_data 4_096
  @max_ref 128
  # A kind is a short dotted name; `at` is ms since the epoch, within SQLite's integer.
  @max_kind 64
  @max_at 9_223_372_036_854_775_807

  @columns [:id, :ref, :at, :kind, :data]

  @doc """
  Posts a widget into `agent`'s conversation, in the database at `path`. `widget` is `%{at,
  kind, data}` and an optional `ref`:

  - `at`: the event's time in ms, an integer of 0 or more;
  - `kind`: `"show.<name>"`, the app's own namespace;
  - `data`: a map of JSON values (string or atom keys; strings, numbers, booleans, nil, and
    lists and maps of them), at most 4,096 bytes as JSON;
  - `ref`: the app's own name for the event (a proof id, a run id), at most 128 bytes, or nil.

  Answers `{:ok, :posted}`; `{:ok, :already}` when `agent` has a widget of that `ref`, which
  is kept as it was, so a post again after an unknown answer is safe; a post with no `ref` is
  always its own widget. `{:refused, {:bad, field}}` names the first field out of shape
  (`:agent`, `:widget`, `:kind`, `:at`, `:ref`, `:data`), `{:refused, {:sqlite, reason}}` a
  database that cannot be opened, and `{:unknown, {:app_widget, text}}` a statement that
  failed, so the row may or may not be written.
  """
  @spec post(String.t(), String.t(), map) ::
          {:ok, :posted | :already} | {:refused, term} | {:unknown, term}
  def post(path, agent, widget) do
    with {:ok, fields} <- check(agent, widget) do
      insert = &Store.insert(&1, "app_widgets", fields, "ON CONFLICT DO NOTHING RETURNING id")

      case Store.write(path, @schema, insert) do
        {:ok, [[_id]]} -> {:ok, :posted}
        {:ok, []} -> {:ok, :already}
        refused -> refused
      end
    end
  rescue
    exception -> {:unknown, {:app_widget, Exception.message(exception)}}
  end

  defp check(agent, _widget) when not is_binary(agent) or agent == "",
    do: {:refused, {:bad, :agent}}

  defp check(agent, %{at: at, kind: kind, data: data} = widget) do
    ref = Map.get(widget, :ref)

    cond do
      not (is_binary(kind) and byte_size(kind) <= @max_kind and kind =~ ~r/\Ashow\.[a-z0-9_.]+\z/) ->
        {:refused, {:bad, :kind}}

      not (is_integer(at) and at in 0..@max_at) ->
        {:refused, {:bad, :at}}

      not (ref == nil or (is_binary(ref) and String.valid?(ref) and byte_size(ref) in 1..@max_ref)) ->
        {:refused, {:bad, :ref}}

      true ->
        with {:ok, json} <- data(data) do
          now = System.os_time(:millisecond)
          {:ok, [agent: agent, ref: ref, at: at, kind: kind, data: json, posted_at: now]}
        end
    end
  end

  defp check(_agent, _widget), do: {:refused, {:bad, :widget}}

  defp data(data) when is_map(data) and not is_struct(data) do
    with true <- json?(data),
         {:ok, text} <- encode(data),
         true <- byte_size(text) <= @max_data do
      {:ok, text}
    else
      _ -> {:refused, {:bad, :data}}
    end
  end

  defp data(_data), do: {:refused, {:bad, :data}}

  # A struct is a map to `is_map/1` but no JSON value: a date inside one is refused here, not
  # shown as whatever an encoder makes of it.
  defp json?(v) when is_struct(v), do: false

  defp json?(v) when is_map(v),
    do: Enum.all?(v, fn {k, x} -> (is_binary(k) or is_atom(k)) and json?(x) end)

  defp json?(v) when is_list(v), do: Enum.all?(v, &json?/1)
  defp json?(v) when is_binary(v), do: String.valid?(v)
  defp json?(v) when is_number(v) or is_boolean(v) or is_nil(v), do: true
  defp json?(_v), do: false

  defp encode(data) do
    {:ok, JSON.encode!(data)}
  rescue
    _ -> :error
  end

  @doc """
  Reads `agent`'s widgets from the database at `path`, in one read of one instant, as
  `Transcripts.conversation/3` asks for them by its `app_widgets:` function. Each widget is
  `%{id, widget}`: its row's id and its envelope (`CodingAgentFramework.Widget`, `source:
  "app"`, `data` as JSON decodes it, with string keys).

  - `{:after, id, limit}`: the widgets with an id above `id`, by id, at most `limit`: what was
    posted since a read that saw `id`, whatever its `at`.
  - `{:before, split, upper, lower, limit}`: the widgets with an id of at most `split` (nil for
    every row now), below `upper` by `{at, id}` (nil for no bound), and with an `at` of at least
    `lower` (nil for no bound), newest first by `{at, id}`, at most `limit`.

  Answers `{:ok, %{widgets: widgets, top: top}}`, `top` the highest id of any row now (0 for
  none, and for no database yet), or `{:refused, {:sqlite, reason}}`.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "caf.db")
      iex> alias CodingAgentFramework.AppWidgets
      iex> {:ok, :posted} = AppWidgets.post(path, "a", %{at: 1, kind: "show.x", data: %{}})
      iex> {:ok, :posted} = AppWidgets.post(path, "a", %{at: 9, kind: "show.y", data: %{}})
      iex> {:ok, %{widgets: ws, top: 2}} = AppWidgets.read(path, "a", {:before, nil, nil, 5, 10})
      iex> Enum.map(ws, & &1.widget.kind)
      ["show.y"]
  """
  @spec read(String.t(), String.t(), tuple) :: {:ok, map} | {:refused, term}
  def read(path, agent, query) do
    none = %{widgets: [], top: 0}

    # No file yet is no widget yet: the first post makes it, with ids from 1.
    if File.regular?(path),
      do:
        Store.snapshot(path, fn db, tables ->
          if "app_widgets" in tables, do: rows(db, agent, query), else: none
        end),
      else: {:ok, none}
  end

  defp rows(db, agent, query) do
    [[top]] = Store.query(db, "SELECT COALESCE(MAX(id), 0) FROM app_widgets", [])
    %{widgets: Enum.map(select(db, agent, query, top), &widget/1), top: top}
  end

  defp select(db, agent, {:after, id, limit}, _top),
    do:
      Store.select(db, "app_widgets", @columns, "agent = ?1 AND id > ?2 ORDER BY id LIMIT ?3", [
        agent,
        id,
        limit
      ])

  defp select(db, agent, {:before, split, upper, lower, limit}, top) do
    {upper_at, upper_id} = upper || {nil, nil}

    where = """
    agent = ?1 AND id <= ?2
    AND (?3 IS NULL OR at < ?3 OR (at = ?3 AND id < ?4))
    AND (?5 IS NULL OR at >= ?5)
    ORDER BY at DESC, id DESC LIMIT ?6
    """

    Store.select(db, "app_widgets", @columns, where, [
      agent,
      split || top,
      upper_at,
      upper_id,
      lower,
      limit
    ])
  end

  defp widget(row) do
    data = JSON.decode!(row.data)
    %{id: row.id, widget: %{Widget.new(row.kind, row.ref, row.at, data) | source: "app"}}
  end
end
