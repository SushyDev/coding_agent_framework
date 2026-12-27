defmodule CodingAgentFramework.TestDbs.Projects do
  @moduledoc """
  Each project's test database server, for an app whose projects use different servers (F-705).
  A pure module: `reset/3` finds the caller's project and calls `TestDbs.reset/3` with that
  project's `TestDbs`. `MCP`'s `test_dbs:` option takes `{TestDbs.Projects, t}` as it takes
  `{TestDbs, t}`.

  The caller's project is read with the app's `project_of` function at each call, so no
  argument of a call chooses it. A caller with no project, or whose project declares no
  server, is refused `:no_test_dbs`, and nothing runs. A project whose server can't be used has
  the refusal in its place, `{:refused, reason}`, which `reset/3` and `env/3` answer.

      iex> alias CodingAgentFramework.{Host, TestDbs}
      iex> {:ok, app} = TestDbs.new(host: Host.local("laptop", "/bin/kill"), socket: "/run/pg",
      ...>   port: "5432", psql: "/bin/psql", instance: "0a1b2c3d", timeout: 10_000)
      iex> t = TestDbs.Projects.new(%{"app" => app}, fn _agent -> "docs" end)
      iex> TestDbs.Projects.reset(t, "docs-fix", :all_own)
      {:refused, :no_test_dbs}
      iex> TestDbs.Projects.env(t, "docs-fix", "docs")
      []
      iex> TestDbs.Projects.env(t, "app-fix", "app")
      [{"CAF_DB_PREFIX", "caf_0a1b2c3d_af78d83bd_"}]
  """

  alias CodingAgentFramework.TestDbs

  @enforce_keys [:servers, :project_of]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          servers: %{String.t() => TestDbs.t() | {:refused, term}},
          project_of: (String.t() -> String.t() | nil)
        }

  @doc """
  The servers by project name, and `project_of`, a function of an agent's name that answers
  its project's name or nil.
  """
  @spec new(%{String.t() => TestDbs.t() | {:refused, term}}, (String.t() -> String.t() | nil)) ::
          t
  def new(servers, project_of) when is_map(servers) and is_function(project_of, 1),
    do: %__MODULE__{servers: servers, project_of: project_of}

  @doc "`TestDbs.reset/3` on the caller's project's server, or `{:refused, :no_test_dbs}`."
  @spec reset(t, String.t(), TestDbs.target()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def reset(%__MODULE__{} = t, agent, target) do
    case Map.fetch(t.servers, t.project_of.(agent)) do
      {:ok, {:refused, _} = refused} -> refused
      {:ok, server} -> TestDbs.reset(server, agent, target)
      :error -> {:refused, :no_test_dbs}
    end
  end

  @doc """
  The variables agent `agent` of `project` launches with: `TestDbs.env/2` for a project that
  declares a server, else none.

      iex> no = {:refused, {:bad, :instance}}
      iex> t = CodingAgentFramework.TestDbs.Projects.new(%{"app" => no}, fn _agent -> "app" end)
      iex> CodingAgentFramework.TestDbs.Projects.env(t, "app-fix", "app")
      {:refused, {:bad, :instance}}
  """
  @spec env(t, String.t(), String.t() | nil) :: [{String.t(), String.t()}] | {:refused, term}
  def env(%__MODULE__{} = t, agent, project) do
    case Map.fetch(t.servers, project) do
      {:ok, {:refused, _} = refused} -> refused
      {:ok, server} -> TestDbs.env(server, agent)
      :error -> []
    end
  end
end
