defmodule CodingAgentFramework.Store.Places do
  @moduledoc """
  Where a framework home keeps its databases, relative to the home. The app opens each file at
  these places and the home move reads it there (F-817), so the two never disagree: a drain
  that read a table in a file the app does not use would find it empty and let the move start
  under a running service.

  `caf.db` holds the agents, their starts and the delegates. A part with its own directory
  keeps its file inside it: `parts/jobs/jobs.db` and `parts/services/services.db`.

      iex> alias CodingAgentFramework.Store.Places
      iex> {Places.caf_db(), Places.part(:jobs), Places.file(:jobs), Places.db(:services)}
      {"caf.db", "parts/jobs", "jobs.db", "parts/services/services.db"}
  """

  @parts %{
    jobs: {"parts/jobs", "jobs.db"},
    runs: {"parts/runs", "runs.db"},
    services: {"parts/services", "services.db"}
  }

  @doc "The home's shared database file."
  @spec caf_db() :: String.t()
  def caf_db, do: "caf.db"

  @doc "The one database file of a node's home (F-891), which has no `caf.db`."
  @spec node_db() :: String.t()
  def node_db, do: "node.db"

  @doc "The file of the claims the app's `Scheduler` keeps."
  @spec claims_db() :: String.t()
  def claims_db, do: "claims.db"

  @doc """
  Where the trees of runs that go to another host are (F-891). Not under `parts/`: a tree may hold a
  project's own databases.
  """
  @spec run_folders() :: String.t()
  def run_folders, do: "run-folders"

  @doc """
  Whether `path`, relative to the home, is a database file of the framework's own: `caf.db`,
  `node.db`, `claims.db`, or a file under `parts/`. A home move refuses a value it cannot read in such a
  file, and only lists one in another, such as a project's own database in a checkout (F-815).

      iex> alias CodingAgentFramework.Store.Places
      iex> Enum.map(["caf.db", "parts/mcp/mcp.db", "projects/app/dev.db"], &Places.ours?/1)
      [true, true, false]
  """
  @spec ours?(String.t()) :: boolean
  def ours?(path),
    do: path in [caf_db(), node_db(), claims_db()] or String.starts_with?(path, "parts/")

  @doc "The parts that keep a database in a directory of their own."
  @spec parts() :: [atom]
  def parts, do: Map.keys(@parts)

  @doc "Part `name`'s directory, relative to the home."
  @spec part(atom) :: String.t()
  def part(name), do: elem(Map.fetch!(@parts, name), 0)

  @doc "Part `name`'s database file, inside its directory."
  @spec file(atom) :: String.t()
  def file(name), do: elem(Map.fetch!(@parts, name), 1)

  @doc "Part `name`'s database file, relative to the home."
  @spec db(atom) :: String.t()
  def db(name), do: Path.join(part(name), file(name))
end
