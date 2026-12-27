defmodule CodingAgentFramework.UnitGit do
  @moduledoc """
  The git acts on an agent's own unit branch and worktree, as declared ops (F-696;
  `docs/design.md`, "Unit git"; `model/tla/UnitPush.tla`). The `unit_git` tool calls `run/3`.
  An agent that ran these acts as raw shell commands was refused by the safety check, which
  cannot tell its own branch from trunk. Here the branch and the worktree come from the
  caller's agent row, never from an argument, so no op can name trunk or another agent's
  branch. A pure module: each op runs git in the caller's process, each command within
  `timeout`.

  The ops:

  - `push`: the worktree's `HEAD` to `<remote>/<own branch>`. A plain push moves the branch
    forward only. With `force_with_lease: true` it is a force push leased against the sha caf
    last recorded for the branch (`--force-with-lease=refs/heads/<branch>:<sha>`): the remote
    takes it only while its branch still holds that sha. With nothing recorded, the lease is
    "the branch is absent", so a first push that must force is refused once anyone else pushed.
    A push the remote took records its sha on the act (`new`), and that is the next lease.
  - `sync`: refused `:dirty` while the worktree has any change, tracked or not, and
    `:rebase_in_progress` while one is. Then `git fetch` and `git rebase <remote>/<trunk>`. On a
    conflict it answers `{:refused, {:conflict, files}}` and leaves the rebase in progress, for
    the agent to resolve and continue, or abort, itself. Nothing is stashed or reset.
  - `remove_worktree`: the tree of `agent` (the caller unless named), through the start's
    `remove` function (`Sessions.tidy/2` with `scope: {:names, [agent]}`, F-689's checks):
    clean, landed or pushed, no job, service, copy or process in it, and no live row. The
    caller's own tree is always refused `{:live, status}`, since its session runs in it; a
    parent may remove its ended delegate's tree. The answer is the queued removal, which the
    sweep makes after reading every check again.

  No argument sets an author, a committer, `-c` config, `--no-verify` or a hooks path: there
  is no such parameter, and an argument the op does not take is refused `{:bad, key}`. The
  repository's own hooks run. Every git runs with the tool environment alone
  (`Shell.git_env/1`), which unsets `GIT_CONFIG_PARAMETERS` and the other variables that
  would point git elsewhere.

  Each op is an act in `Acts` before it runs (actor the caller, act `unit_git_<op>`, target
  `branch:<project>/<branch>` or the tree's agent), settled with its answer, its detail the op,
  branch, and `old` and `new` sha.

      {:ok, git} = UnitGit.new(programs: programs, env: env, acts: acts,
        row: &Sessions.Agents.get(agents, &1), project: &project/1, remove: &remove/1)
      UnitGit.run(git, "app-unit-fix", %{"op" => "push", "force_with_lease" => true})
      #=> {:ok, %{branch: "unit/fix", old: "4e1f…", new: "9a07…", forced: true}}
  """

  alias CodingAgentFramework.{Acts, Programs, Shell}

  @enforce_keys [:programs, :env, :acts, :row, :project, :remove, :timeout]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}

  # One network act (a push or a fetch) on a loaded host.
  @timeout 120_000
  @ops %{
    "push" => ~w(op force_with_lease),
    "sync" => ~w(op),
    "remove_worktree" => ~w(op agent)
  }
  @sha ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/

  @doc """
  The ops' names, as the tool's schema offers them.

      iex> CodingAgentFramework.UnitGit.ops()
      ["push", "remove_worktree", "sync"]
  """
  @spec ops() :: [String.t()]
  def ops, do: Enum.sort(Map.keys(@ops))

  @doc """
  The part. Options: `programs` (`Programs` with `git` and `env`), `env` (the tool
  environment, `[{name, value}]`), `acts`, `row` (an agent's name to its row, a map with
  `project`, `branch`, `cwd` and `parent`, or nil), `project` (a project's name to `{:ok,
  %{trunk: branch, remote: name}}`), `remove` (an agent's name to `Sessions.tidy/2`'s answer
  for that tree alone, or nil: `remove_worktree` is then refused `:no_sessions`), and
  `timeout` (ms per git command, #{@timeout} by default). Refused `{:no_program, names}` or
  `{:bad, key}`.
  """
  @spec new(keyword) :: {:ok, t} | {:refused, term}
  def new(opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    remove = Keyword.get(opts, :remove)

    with {:ok, _} <- Programs.take(Keyword.fetch!(opts, :programs), [:git, :env]),
         true <- is_nil(remove) or is_function(remove, 1) or {:refused, {:bad, :remove}},
         true <- (is_integer(timeout) and timeout > 0) or {:refused, {:bad, :timeout}} do
      {:ok,
       struct!(__MODULE__,
         programs: Keyword.fetch!(opts, :programs),
         env: Keyword.fetch!(opts, :env),
         acts: Keyword.fetch!(opts, :acts),
         row: Keyword.fetch!(opts, :row),
         project: Keyword.fetch!(opts, :project),
         remove: remove,
         timeout: timeout
       )}
    end
  end

  @doc """
  Runs op `args["op"]` for `caller`, as the module's doc says. Answers `{:ok, map}`,
  `{:refused, reason}` or `{:unknown, reason}`.

      iex> CodingAgentFramework.UnitGit.check_args(%{"op" => "push", "no_verify" => true})
      {:refused, {:bad, "no_verify"}}
  """
  @spec run(t, String.t(), map) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def run(%__MODULE__{} = g, caller, args) when is_map(args) do
    with {:ok, op} <- check_args(args) do
      if op == "remove_worktree", do: remove(g, caller, args), else: unit(g, caller, op, args)
    end
  end

  @doc "The op `args` names, or the first argument it does not take, refused by name."
  @spec check_args(map) :: {:ok, String.t()} | {:refused, term}
  def check_args(args) do
    keys = @ops[args["op"]]

    cond do
      keys == nil -> {:refused, {:bad, :op}}
      bad = Enum.find(Map.keys(args), &(&1 not in keys)) -> {:refused, {:bad, bad}}
      args["force_with_lease"] not in [nil, true, false] -> {:refused, {:bad, :force_with_lease}}
      not (args["agent"] == nil or is_binary(args["agent"])) -> {:refused, {:bad, :agent}}
      true -> {:ok, args["op"]}
    end
  end

  @doc """
  The commit that `agent`'s branch is at, read in its worktree, for an app's tool that says `commit: true`
  (`CodingAgentFramework.Extension`). An agent whose row names no branch, a main session, has the commit
  of its checkout. `{:ok, nil}` when there is none: no row, no repository, no such branch or no commit yet.
  """
  @spec commit(t, String.t()) :: {:ok, String.t() | nil} | {:refused, term} | {:unknown, term}
  def commit(%__MODULE__{} = g, agent) do
    case g.row.(agent) do
      %{cwd: "/" <> _ = cwd} = row -> commit_at(g, cwd, row[:branch])
      _ -> {:ok, nil}
    end
  end

  defp commit_at(g, cwd, branch) do
    ref = if branch, do: "refs/heads/#{branch}", else: "HEAD"

    # The one message that is read here is git's own in English.
    case git(g, cwd, ["rev-parse", "-q", "--verify", ref <> "^{commit}"], [{"LC_ALL", "C"}]) do
      {:ok, 0, out} ->
        {:ok, String.trim(out)}

      {:ok, 1, _} ->
        {:ok, nil}

      {:ok, status, out} ->
        if out =~ "not a git repository",
          do: {:ok, nil},
          else: {:refused, {:git, "rev-parse", status, last_line(out)}}

      other ->
        failed(other)
    end
  end

  defp unit(g, caller, op, args) do
    with {:ok, row} <- own(g, caller),
         {:ok, project} <- project(g, row.project),
         true <- row.branch != project.trunk or {:refused, :trunk},
         :ok <- on_branch(g, row) do
      target = "branch:#{row.project}/#{row.branch}"
      detail = %{op: op, branch: row.branch, worktree: row.cwd}
      recorded = if op == "push", do: recorded(g, target)

      with {:ok, old} <- git_line(g, row.cwd, ["rev-parse", "HEAD"]),
           {:ok, act} <- Acts.claim(g.acts, caller, target, nil, "unit_git_#{op}", detail: detail) do
        {answer, shas} =
          case op do
            "push" -> push(g, row, project, old, lease(args, recorded))
            "sync" -> sync(g, row, project, old)
          end

        settle(g, act, answer, Map.merge(detail, shas))
        answer
      end
    end
  end

  defp project(g, name) do
    case g.project.(name) do
      {:ok, %{trunk: trunk, remote: remote} = p} when is_binary(trunk) and is_binary(remote) ->
        {:ok, p}

      {:ok, _} ->
        {:refused, {:no_remote, name}}

      other ->
        other
    end
  end

  # The caller's own row: a unit branch in a worktree of its own.
  defp own(g, caller) do
    case g.row.(caller) do
      %{project: p, branch: b, cwd: "/" <> _} = row when is_binary(p) and is_binary(b) ->
        {:ok, row}

      %{} ->
        {:refused, :no_branch}

      nil ->
        {:refused, :no_row}
    end
  end

  # The worktree is on the row's branch: a checkout of any other branch, or none, is refused,
  # so `HEAD` is the agent's own work.
  defp on_branch(g, row) do
    case git(g, row.cwd, ["symbolic-ref", "-q", "--short", "HEAD"]) do
      {:ok, 0, out} ->
        if String.trim(out) == row.branch,
          do: :ok,
          else: {:refused, {:not_own_branch, String.trim(out)}}

      {:ok, 1, _} ->
        with :ok <- not_rebasing(g, row), do: {:refused, {:not_own_branch, :detached}}

      other ->
        failed(other)
    end
  end

  # The sha the newest push the remote took recorded for this branch, or nil for none.
  defp recorded(g, target) do
    case Acts.rows(g.acts, target: target, act: "unit_git_push", outcome: "verified") do
      {:ok, []} -> nil
      {:ok, rows} -> Enum.max_by(rows, & &1.id).detail |> JSON.decode!() |> Map.get("new")
      other -> other
    end
  end

  defp lease(%{"force_with_lease" => true}, {:unknown, _} = unknown), do: unknown
  defp lease(%{"force_with_lease" => true}, {:refused, _} = refused), do: refused
  defp lease(%{"force_with_lease" => true}, recorded), do: {:lease, recorded || ""}
  defp lease(_args, _recorded), do: :plain

  defp push(_g, _row, _project, _head, {kind, _} = no) when kind in [:unknown, :refused],
    do: {no, %{}}

  defp push(g, row, project, head, how) do
    ref = "refs/heads/#{row.branch}"
    force = with {:lease, sha} <- how, do: ["--force-with-lease=#{ref}:#{sha}"], else: (_ -> [])
    words = ["push", "--porcelain"] ++ force ++ [project.remote, "HEAD:#{ref}"]
    shas = %{old: nil, new: head}

    case git(g, row.cwd, words) do
      {:ok, status, out} ->
        case {status, Regex.run(~r/^([ +*=!])\t[^\t]*:#{Regex.escape(ref)}\t(.*)$/m, out)} do
          {0, [_, flag, summary]} ->
            old = old(g, row, flag, summary, how, head)

            {{:ok, %{branch: row.branch, old: old, new: head, forced: flag == "+"}},
             %{shas | old: old}}

          {_, [_, "!", summary]} ->
            {rejected(summary), shas}

          _ ->
            {{:unknown, {:push, last_line(out)}}, shas}
        end

      other ->
        {failed(other), shas}
    end
  end

  # The remote's sha before the push: the lease's for a forced update, the start of the
  # porcelain's `old..new` for a fast-forward, the head itself when it was up to date.
  defp old(_g, _row, "+", _summary, {:lease, sha}, _head), do: sha
  defp old(_g, _row, "*", _summary, _how, _head), do: nil
  defp old(_g, _row, "=", _summary, _how, head), do: head

  defp old(g, row, _flag, summary, _how, _head) do
    with [_, short] <- Regex.run(~r/\A([0-9a-f]+)\.\./, summary),
         {:ok, full} <-
           git_line(g, row.cwd, ["rev-parse", "--verify", "-q", short <> "^{commit}"]),
         do: full,
         else: (_ -> nil)
  end

  defp rejected(summary) do
    cond do
      summary =~ "stale info" -> {:refused, :stale_lease}
      summary =~ ~r/fetch first|non-fast-forward/ -> {:refused, :not_fast_forward}
      summary =~ "remote rejected" -> {:refused, {:remote_rejected, summary}}
      true -> {:refused, {:rejected, summary}}
    end
  end

  defp sync(g, row, project, old) do
    shas = %{old: old, new: old}

    answer =
      with :ok <- clean(g, row),
           :ok <- ran(git(g, row.cwd, ["fetch", "-q", project.remote]), :fetch) do
        onto = "#{project.remote}/#{project.trunk}"
        words = ["-c", "rebase.autoStash=false", "rebase", "-q", onto]

        case git(g, row.cwd, words, [{"GIT_EDITOR", "true"}]) do
          {:ok, 0, _} ->
            with {:ok, new} <- git_line(g, row.cwd, ["rev-parse", "HEAD"]),
                 do: {:ok, %{branch: row.branch, old: old, new: new, onto: onto}}

          {:ok, _, out} ->
            conflict(g, row, out)

          other ->
            failed(other)
        end
      end

    case answer do
      {:ok, %{new: new}} -> {answer, %{shas | new: new}}
      _ -> {answer, shas}
    end
  end

  # No change of any kind, and no rebase left over: a sync never stashes or resets work.
  defp clean(g, row) do
    with :ok <- not_rebasing(g, row),
         {:ok, status} <- git_out(g, row.cwd, ["status", "--porcelain"]),
         do: if(status == "", do: :ok, else: {:refused, :dirty})
  end

  defp not_rebasing(g, row) do
    words = ["rev-parse", "--git-path", "rebase-merge", "--git-path", "rebase-apply"]

    with {:ok, paths} <- git_out(g, row.cwd, words) do
      paths = for p <- String.split(paths, "\n", trim: true), do: Path.expand(p, row.cwd)
      if Enum.any?(paths, &File.dir?/1), do: {:refused, :rebase_in_progress}, else: :ok
    end
  end

  # A rebase stopped on conflicts stays in progress, and the answer names the files.
  defp conflict(g, row, out) do
    case git_out(g, row.cwd, ["diff", "--name-only", "--diff-filter=U"]) do
      {:ok, ""} -> {:refused, {:rebase_failed, last_line(out)}}
      {:ok, files} -> {:refused, {:conflict, String.split(files, "\n", trim: true)}}
      other -> other
    end
  end

  defp remove(%__MODULE__{remove: nil}, _caller, _args), do: {:refused, :no_sessions}

  defp remove(g, caller, args) do
    agent = args["agent"] || caller

    with %{} = row <- g.row.(agent) || {:refused, :no_row},
         true <- agent == caller or row[:parent] == caller or {:refused, :not_your_delegate},
         detail = %{op: "remove_worktree", agent: agent, worktree: row[:cwd]},
         {:ok, act} <-
           Acts.claim(g.acts, caller, agent, nil, "unit_git_remove_worktree", detail: detail) do
      answer =
        case g.remove.(agent) do
          {:ok, [%{path: path, verdict: {:queued, how}}]} -> {:ok, %{removing: path, saved: how}}
          {:ok, [%{verdict: {:keep, why}}]} -> {:refused, why}
          {:ok, []} -> {:refused, :no_worktree}
          {:ok, other} -> {:unknown, {:remove, other}}
          other -> other
        end

      settle(g, act, answer, detail)
      answer
    end
  end

  defp settle(g, act, answer, detail) do
    {outcome, fields} =
      case answer do
        {:ok, _} -> {:verified, acted: true}
        {:refused, why} -> {:failed, reason: why}
        {:unknown, why} -> {:unknown, reason: why, acted: true}
      end

    Acts.settle(g.acts, act, outcome, fields ++ [answer: answer, detail: detail])
  end

  defp ran({:ok, 0, _}, _step), do: :ok
  defp ran({:ok, _, out}, step), do: {:refused, {step, last_line(out)}}
  defp ran(other, _step), do: failed(other)

  defp git_line(g, cwd, words) do
    with {:ok, out} <- git_out(g, cwd, words) do
      if out =~ @sha, do: {:ok, out}, else: {:unknown, {:not_a_sha, out}}
    end
  end

  defp git_out(g, cwd, words) do
    case git(g, cwd, words) do
      {:ok, 0, out} -> {:ok, String.trim(out)}
      {:ok, status, out} -> {:refused, {:git, hd(words), status, last_line(out)}}
      other -> failed(other)
    end
  end

  # One git in the worktree, with the tool environment alone and no terminal prompt.
  defp git(g, cwd, words, set \\ []) do
    {:ok, %{git: git, env: env}} = Programs.take(g.programs, [:git, :env])
    vars = Shell.git_env(g.env ++ [{"GIT_TERMINAL_PROMPT", "0"} | set])

    case Shell.run(g.programs.host, env, vars ++ [git, "-C", cwd | words], timeout: g.timeout) do
      {:ok, %{status: status, output: out}} -> {:ok, status, out}
      other -> other
    end
  end

  defp failed({kind, _} = other) when kind in [:refused, :unknown], do: other
  defp failed(other), do: {:unknown, other}

  defp last_line(out) do
    out |> String.split("\n", trim: true) |> List.last() |> Kernel.||("") |> String.slice(0, 500)
  end
end
