defmodule CodingAgentFramework.Copies.Table do
  @moduledoc """
  `copies`: one row per copy, keyed by `{host, project, name}`, which `Copies` alone writes. It
  holds the copy's turn (`model/tla/Copy.tla`'s `turn`, durable) and what earlier syncs sent.

  `state` is `free`, or the turn's: `taken`, `syncing` (until the sync's answer), `synced`,
  `starting` (the caller is sending its start), or `cut` (a cut sync's turn, kept until `until`,
  wall-clock ms, when its host side can no longer take the lock). `holder` names the run that
  holds the turn. `sent` is every path a sync may have written into the copy, NUL-separated, each
  relative to the group's folder: `<tree>/<path>` (F-615). `used` is the copy's last use,
  wall-clock ms: its last sync that completed, or its last start (F-667); none for a copy made
  before it was kept. Eviction removes the oldest first. `trees` is for a numbered copy (F-923):
  for each tree in it, as JSON, the `worktree` and the `commit` of its last whole sync, and
  `cut` when a job that did not end by itself may have left a build half done there. A tree with
  no `worktree` holds nobody knows what (`trees/1`).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.Copies.Table.open(path)
      iex> CodingAgentFramework.Copies.Table.get(db, {"laptop", "p", "w"})
      nil
  """

  alias CodingAgentFramework.Store

  @columns ~w(host project name holder state until sent used trees)a
  @schema """
  CREATE TABLE IF NOT EXISTS copies (
    host TEXT NOT NULL, project TEXT NOT NULL, name TEXT NOT NULL, holder TEXT,
    state TEXT NOT NULL, until INTEGER, sent TEXT NOT NULL, used INTEGER,
    trees TEXT,
    PRIMARY KEY (host, project, name));
  """
  # A file made before F-667 gains its last use, and one made before F-923 its trees.
  @added [copies: ["used INTEGER", "trees TEXT"]]

  @type db :: Store.db()
  @type key :: {String.t(), String.t(), String.t()}

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source (F-171): a
  writer's table, read now; topic `copies` (`Copies` cues one topic for every host), scope
  `{host, "copies"}`, rows of kind `:copies`. A copy is keyed by three columns, so each row
  is given the id `<host>/<project>/<name>`, and a cue names no ids: the source reads every
  row. `sent` and `trees` are left out, as a view needs only the turn.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      table: "copies",
      reads: nil,
      columns: @columns -- [:sent, :trees],
      scope: [],
      order: "host, project, name",
      topic: "copies",
      host_topic: false,
      group: "copies",
      kind: :copies,
      name: nil,
      load: &Map.put(&1, :id, "#{&1.host}/#{&1.project}/#{&1.name}")
    }
  end

  @doc "Opens (and creates) the file at `path`, with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc "The row of `key`, or nil."
  @spec get(db, key) :: map | nil
  def get(db, {host, project, name}),
    do: List.first(select(db, "host=?1 AND project=?2 AND name=?3", [host, project, name]))

  @doc "Every row."
  @spec all(db) :: [map]
  def all(db), do: select(db, "1 = 1", [])

  @doc """
  The copies of agent `name`'s worktree of `project`, on any host, whose turn is held (any
  state but `free`): a sync, a start or a cut sync's wait. While one is, the worktree is not
  swept (F-311).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "live.db")
      iex> alias CodingAgentFramework.Copies.Table
      iex> {:ok, db} = Table.open(path)
      iex> Table.put(db, {"h1", "p", "w"}, %{state: "syncing", holder: "j1"})
      iex> Table.put(db, {"h2", "p", "w"}, %{state: "free"})
      iex> Enum.map(Table.live(db, "p", "w"), & &1.host)
      ["h1"]
  """
  @spec live(db, String.t(), String.t()) :: [map]
  def live(db, project, name),
    do: select(db, "project = ?1 AND name = ?2 AND state != 'free'", [project, name])

  @doc """
  Every row of `host`, without `sent`: what an eviction picks from, and what the guards of a
  take and of a removal read (F-667).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "host.db")
      iex> alias CodingAgentFramework.Copies.Table
      iex> {:ok, db} = Table.open(path)
      iex> Table.put(db, {"h1", "p", "w"}, %{state: "free", used: 7})
      iex> Table.put(db, {"h2", "p", "w"}, %{state: "free"})
      iex> Enum.map(Table.of_host(db, "h1"), &{&1.name, &1.used})
      [{"w", 7}]
  """
  @spec of_host(db, String.t()) :: [map]
  def of_host(db, host),
    do:
      Store.select(db, "copies", @columns -- [:sent], "host = ?1 ORDER BY project, name", [host])

  @doc "The first `n` rows by host, project and name, without `sent`: a view's bounded read."
  @spec first(db, pos_integer) :: [map]
  def first(db, n) do
    where = "1 = 1 ORDER BY host, project, name LIMIT ?1"
    Store.select(db, "copies", @columns -- [:sent], where, [n])
  end

  @doc """
  What a row says of each tree in its copy, by the tree's name.

      iex> alias CodingAgentFramework.Copies.Table
      iex> Table.trees(%{trees: ~s({"app":{"worktree":"/w/fix-1","commit":"c1"}})})
      %{"app" => %{"worktree" => "/w/fix-1", "commit" => "c1"}}
      iex> Table.trees(nil)
      %{}
  """
  @spec trees(map | nil) :: %{String.t() => map}
  def trees(%{trees: text}) when is_binary(text), do: JSON.decode!(text)
  def trees(_row), do: %{}

  @doc "Writes row `key` with `fields` (`holder`, `state`, `until`, `sent`, `used`, `trees`)."
  @spec put(db, key, map) :: :ok
  def put(db, {host, project, name}, fields) do
    Store.upsert(db, "copies",
      host: host,
      project: project,
      name: name,
      holder: fields[:holder],
      state: fields.state,
      until: fields[:until],
      sent: fields[:sent] || "",
      used: fields[:used],
      trees: fields[:trees]
    )
  end

  @doc "Removes row `key`."
  @spec delete(db, key) :: :ok
  def delete(db, {host, project, name}) do
    Store.query(db, "DELETE FROM copies WHERE host=?1 AND project=?2 AND name=?3", [
      host,
      project,
      name
    ])

    :ok
  end

  defp select(db, where, args), do: Store.select(db, "copies", @columns, where, args)
end
