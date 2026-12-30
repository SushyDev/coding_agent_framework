defmodule CodingAgentFramework.HostStarts do
  @moduledoc """
  What an instance knows of a host when an agent is to start there (F-891, unit 7f): the functions that
  `CodingAgentFramework.Delegates.OnHost` and `CodingAgentFramework.HostSeats.Moves` are given. A pure
  module over the config and the parts it is handed. The two ask at other times. `asked/4` answers the tool at
  once, so it reads only what is here. `now/3` is for a step that goes to the host, and may have to find the
  host's programs first.
  """

  alias CodingAgentFramework.{HostGit, Hosts, HostSeats, Link, Logins, Mains, Programs, Scheduler}
  alias CodingAgentFramework.{Sessions, Shell, Store}
  alias CodingAgentFramework.Sessions.Worktree

  # The bounds of a fetch of the trunk and of a git that reads this host's repository alone.
  @fetch 60_000
  @git 10_000

  @doc """
  Why `host` takes no new work now, or nil. An agent has no known length, and quiet hours end none, so only
  this moment counts.
  """
  @spec closed(GenServer.server() | nil, String.t()) :: nil | HostSeats.Moves.closed()
  def closed(nil, _host), do: {:unknown, :no_scheduler}

  def closed(scheduler, host) do
    case Scheduler.open(scheduler, host, 0) do
      :ok -> nil
      {:refused, {kind, _} = why} when kind in [:held, :quiet] -> why
      {_, why} -> {:unknown, why}
    end
  end

  @doc "The `host:` of `CodingAgentFramework.Delegates.OnHost`. `db` has the logins that each host told."
  @spec asked(map, Store.db(), GenServer.server() | nil, term) ::
          {:ok, map} | {:refused, {:no_node, term}}
  def asked(c, db, scheduler, name) do
    case c.hosts[name] do
      %{node: node} = entry ->
        logins = Logins.Hosts.rows(db)
        logged_in = for {{^name, account}, %{state: "logged_in"}} <- logins, do: account

        {:ok,
         %{
           cap: node[:cap],
           lend: entry[:lend] || [],
           logged_in: Enum.sort(logged_in),
           closed: closed(scheduler, name),
           permission_mode: Sessions.permission_mode(:headless, c.permission_modes),
           viewer: c.viewer
         }}

      _ ->
        {:refused, {:no_node, name}}
    end
  end

  @doc """
  The `host:` of `CodingAgentFramework.HostSeats.Moves`. `parts` has `link:` and `reach:`, functions of a host that
  answer its link and what `CodingAgentFramework.Hosts.reach/4` does, and `local:`, the programs here. A host
  whose config lost its `cap` takes no start, and the ends of its agents go on.
  """
  @spec now(map, %{link: fun, reach: fun, local: Programs.t()}, String.t()) ::
          {:ok, HostSeats.Moves.host()} | {:refused, term} | {:unknown, term}
  def now(c, parts, name) do
    with {:ok, node} <- node_of(c, name),
         {:ok, link} <- parts.link.(name),
         {:ok, status} <- Link.status(link),
         {:ok, %{programs: programs}} <- parts.reach.(name) do
      projects =
        for {project, _} <- c.projects, {:ok, here} <- [project(c, project)], into: %{} do
          {project, %{local: parts.local, host: programs, dir: node.home, project: here}}
        end

      told = if status.state == :up, do: status, else: %{commit: nil, runs_with: nil}
      at = %{cap: node[:cap] || 0, node: told.commit, runs_with: told.runs_with}
      {:ok, Map.merge(at, %{link: link, projects: projects})}
    end
  end

  @doc """
  The full id of the commit that a new branch of the project `name` begins at: its remote's trunk as fetched
  now, as for a start here. A fetch that fails refuses the start.
  """
  @spec base(map, Programs.t(), pid, String.t()) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def base(c, programs, reaper, name) do
    with {:ok, project} <- project(c, name),
         {:ok, %{env: env, git: git}} <- Programs.take(programs, [:env, :git]),
         run = &git(programs.host, env, &1, &2, timeout: &3, reaper: reaper),
         {:ok, _} <- fetch(run, git, project) do
      what = Worktree.base(project) <> "^{commit}"
      read = Shell.git_env() ++ [git, "-C", project.repo, "rev-parse", "--verify", "-q", what]
      run.(:rev_parse, read, @git)
    end
  end

  defp fetch(_run, _git, %{remote: nil}), do: {:ok, :none}

  defp fetch(run, git, project) do
    words = Worktree.remote_env_args(project) ++ [git | Worktree.git(project, :fetch)]
    run.(:fetch, words, @fetch)
  end

  defp git(host, env, name, words, opts) do
    case Shell.run(host, env, words, opts) do
      {:ok, %{status: 0, output: out}} -> {:ok, String.trim(out)}
      {:ok, %{status: n, output: out}} -> {:refused, {:git, name, n, tail(out)}}
      other -> other
    end
  end

  defp tail(out), do: String.slice(out, -min(String.length(out), 200), 200)

  @doc """
  The project `name`'s repository here, as `CodingAgentFramework.HostGit` takes one. Refused
  `{:no_project, name}` for one that the config has not, or whose checkout is not declared.
  """
  @spec project(map, String.t()) ::
          {:ok, HostGit.project()} | {:refused, {:no_project, String.t()}}
  def project(c, name) do
    with {:ok, data} <- Map.fetch(c.projects, name),
         {:ok, project} <- Worktree.project(Mains.project(c.home, name, data)) do
      {:ok, project}
    else
      _ -> {:refused, {:no_project, name}}
    end
  end

  defp node_of(c, name) do
    case c.hosts[name] do
      %{node: _} = entry -> {:ok, Hosts.declare(entry).node}
      _ -> {:refused, {:no_node, name}}
    end
  end
end
