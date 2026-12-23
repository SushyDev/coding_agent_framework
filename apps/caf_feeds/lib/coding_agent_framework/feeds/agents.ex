defmodule CodingAgentFramework.Feeds.Agents do
  @moduledoc """
  The read of the feed of agents and delegates (`docs/design.md`, "Feeds"): a pure module. It
  reads one host's rows of `agents` and `delegates` with the file's clock, in one read
  transaction, as entries with a version and a scope. `net/3` turns them into one
  subscription's upserts and deletes. The feed process that sends them is not built yet.

  An entry's key is `{:agent, name}` or `{:delegate, id}`, and its `row` is the row's fed
  columns (`Sessions.Table.fed/0`, `Delegates.Table.fed/0`).

  **A delegate's scope is its agent row's.** `delegates` keeps no project: a delegate row
  takes the project and name of the agent row of its name, when that row is a delegate's and
  the delegate row is the newest of its name. An older row of a name used again is an earlier
  run's, so it is in no scope but `:all`. So is a row whose agent row is not yet written; it
  enters its scope when that row comes.

  **A delegate's version is the largest of its own, its name's other delegate rows' and its
  agent row's.** A change of any of them can change its scope, and in `Feed.tla` a row whose
  scope changes has a version above the feed's position. So a project change is the model's
  put of the agent's key and of each of its delegates' keys, at one version.
  """

  alias CodingAgentFramework.{Delegates, Sessions, Store}
  alias CodingAgentFramework.Store.Clock

  @type key :: {:agent, String.t()} | {:delegate, integer}
  @type scope :: {:project, String.t()} | {:agent, String.t()} | :all
  @type entry :: %{
          key: key,
          version: Clock.version(),
          project: String.t() | nil,
          agent: String.t() | nil,
          row: map
        }
  @type read :: %{version: Clock.version(), born: String.t(), entries: [entry]}

  @tables ["agents", "delegates", "feed_clock"]

  @doc """
  Every entry of `host` and the clock, in one read transaction of the file at `path`: a
  snapshot. Answers `{:refused, {:sqlite, :busy}}` when the store stays busy, and
  `{:refused, {:missing, tables}}` before the writers have made their tables.
  """
  @spec snapshot(String.t(), String.t()) :: {:ok, read} | {:refused, term}
  def snapshot(path, host), do: read(path, host, -1)

  @doc """
  The entries of `host` whose version is above `position`, and the clock, in one read
  transaction of the file at `path`. Answers as `snapshot/2` does.
  """
  @spec read(String.t(), String.t(), integer) :: {:ok, read} | {:refused, term}
  def read(path, host, position) do
    answer =
      Store.snapshot(path, fn db, tables ->
        case @tables -- MapSet.to_list(tables) do
          [] -> {:ok, read_in(db, host, position)}
          missing -> {:refused, {:missing, missing}}
        end
      end)

    with {:ok, inner} <- answer, do: inner
  end

  @doc """
  `read/3` inside a read transaction its caller holds on `db`, such as `Store.snapshot/2`'s.
  """
  @spec read_in(Store.db(), String.t(), integer) :: read
  def read_in(db, host, position) do
    %{version: version, born: born} = Clock.clock(db)

    %{
      version: version,
      born: born,
      entries: agents(db, host, position) ++ delegates(db, host, position)
    }
  end

  defp agents(db, host, position) do
    fed = Sessions.Table.fed()
    sql = "SELECT version, #{Enum.join(fed, ",")} FROM agents WHERE host = ?1 AND version > ?2"

    for [version | values] <- Store.query(db, sql, [host, position]) do
      row = Map.new(Enum.zip(fed, values))

      %{
        key: {:agent, row.name},
        version: version,
        project: row.project,
        agent: row.name,
        row: row
      }
    end
  end

  # Every row of each name that changed, or whose agent row changed, since a change of one can
  # move the others' scope.
  defp delegates(db, host, position) do
    fed = Delegates.Table.fed()
    columns = Enum.map_join(fed, ",", &"d.#{&1}")

    sql = """
    SELECT d.id, d.version, a.version, a.kind, a.project, #{columns} FROM delegates d
    LEFT JOIN agents a ON a.host = d.host AND a.name = d.name
    WHERE d.host = ?1 AND d.name IN (
      SELECT name FROM delegates WHERE host = ?1 AND version > ?2
      UNION SELECT name FROM agents WHERE host = ?1 AND version > ?2)
    """

    db
    |> Store.query(sql, [host, position])
    |> Enum.map(fn [id, own, agent, kind, project | values] ->
      row = Map.new(Enum.zip(fed, values))
      %{id: id, own: own, agent: agent, kind: kind, project: project, row: row}
    end)
    |> Enum.group_by(& &1.row.name)
    |> Enum.flat_map(fn {name, rows} -> Enum.map(rows, &delegate(&1, name, rows)) end)
  end

  defp delegate(d, name, rows) do
    newest = rows |> Enum.map(& &1.id) |> Enum.max()
    version = Enum.max([d.agent || 0 | Enum.map(rows, & &1.own)])
    own? = d.kind == "delegate" and d.id == newest

    %{
      key: {:delegate, d.id},
      version: version,
      project: if(own?, do: d.project),
      agent: if(own?, do: name),
      row: d.row
    }
  end

  @doc """
  Whether `entry` is in `scope`. `:all` holds every entry; a project holds the entries of that
  project; an agent holds its own row and its delegate rows.

      iex> entry = %{key: {:agent, "a"}, version: 1, project: "app", agent: "a", row: %{}}
      iex> CodingAgentFramework.Feeds.Agents.in_scope?(entry, {:project, "app"})
      true
      iex> CodingAgentFramework.Feeds.Agents.in_scope?(%{entry | project: nil}, {:project, "app"})
      false
  """
  @spec in_scope?(entry, scope) :: boolean
  def in_scope?(_entry, :all), do: true
  def in_scope?(entry, {:project, project}), do: entry.project == project
  def in_scope?(entry, {:agent, name}), do: entry.agent == name

  @doc """
  One subscription's net change from `entries`: an upsert for each entry in `scope`, and a
  delete `:left_scope` for each entry out of it whose key the subscriber holds (`known`).
  Answers the upserts, the deletes and the keys the subscriber holds after them.
  """
  @spec net([entry], scope, MapSet.t(key)) ::
          {[{key, Clock.version(), map}], [{key, Clock.version(), :left_scope}], MapSet.t(key)}
  def net(entries, scope, known) do
    Enum.reduce(entries, {[], [], known}, fn e, {ups, dels, known} ->
      cond do
        in_scope?(e, scope) ->
          {[{e.key, e.version, e.row} | ups], dels, MapSet.put(known, e.key)}

        e.key in known ->
          {ups, [{e.key, e.version, :left_scope} | dels], MapSet.delete(known, e.key)}

        true ->
          {ups, dels, known}
      end
    end)
    |> then(fn {ups, dels, known} -> {Enum.reverse(ups), Enum.reverse(dels), known} end)
  end
end
