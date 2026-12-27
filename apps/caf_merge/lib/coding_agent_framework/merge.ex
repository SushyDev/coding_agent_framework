defmodule CodingAgentFramework.Merge do
  @moduledoc """
  Squash-merges a pull request of a project's own repository into its trunk once the app's
  check passes (`docs/design.md`, "The agent's surface"; `model/tla/Merge.tla`). A pure module:
  it starts no process. `CodingAgentFramework.MCP` serves it to main sessions as the `merge`
  tool.

  **The repository** is the project's `origin`, the repository its stacks land on, read as
  `owner/name` from a GitHub URL (`repo/1`). A call names only the pull request's number, so no
  other repository is reachable. Owners and names compare without case, as GitHub's do.

  **A merge** (`merge/4`) goes in this order:

  1. no check configured: refused `:no_merge_check`, and nothing is read;
  2. it reads the pull request. Merged already, it answers as "Merged already" below. Closed,
     it is refused `:not_mergeable`;
  3. a base other than the project's trunk is refused `{:not_trunk, base}`, and a head in
     another repository, a fork's, is refused `:fork`;
  4. the app's check, `check.(args)`, answers `:ok` or `{:refused, reason}`, and its refusal is
     the answer. `args` holds `caller`, `project`, `repo`, `pr`, and what it read: `sha` (the
     head), `base`, `head_repo`, `head_ref` and `title`;
  5. it claims the pull request's head in `Acts` (`Acts.claim/6`, act `merge`, state
     `head:<sha>`), so one head takes one request, and a second claim is refused as `Acts`
     refuses it;
  6. it reads the pull request again. A head or a base that changed since the check frees the
     row and is refused `:head_moved` or `{:not_trunk, base}`, since nothing was sent;
  7. it asks GitHub's API to squash it, with the head read as the precondition `sha`
     (`PUT repos/<repo>/pulls/<n>/merge`). The commit's words are the framework's: the title
     read at the check with ` (#<n>)`, on one line of at most 200 bytes (`title/2`), and an
     empty message, so nothing edited after the check reaches the commit. GitHub refuses a head
     that moved (409, `:head_moved`) and a pull request it cannot merge (405, `:not_mergeable`);
     either frees the row's head (`free: true`), since nothing merged;
  8. merged, it settles the row `verified` at once, with `branch: "owed"` in its detail;
  9. it finishes the branch, as below.

  **The branch** (`model/tla/MergeBranch.tla`, `CodingAgentFramework.Merge.Branch`). GitHub
  closes every open pull request whose base is a branch that is deleted. So each of them is
  pointed at the merged one's own base first, and the branch is deleted only when none is left.
  The answer says what became of it: `branch` is `"deleted"`, `"gone"`, `"unsafe_name"` or
  `"kept"`, and `moved` names the pull requests on a new base. A kept branch has `why`, and up
  to 20 requests still on it as `left`, of `left_count`. The merge is told as merged all the
  same.

  This work has a row of its own in `Acts`, act `merge_branch`, state `branch:<sha>`:
  `verified` once done, `not_verified` with the branch kept. All its calls together take at
  most `branch_timeout`; then the branch is kept with `{:unknown, :branch_timeout}`. A later
  `merge/4` of the same pull request finishes a branch that was kept, or whose work a restart
  cut. While another call works on it, that later call is refused `{:claimed, by}`. A merge
  that a build without this row settled `verified` counts as done.

  **A known limit.** GitHub's merge takes no base as a precondition. A person who retargets the
  pull request between the second read and GitHub's merge gets it merged into the new base.
  `Merge.tla`'s `MergedTrunk` names that window.

  An answer that does not come (gh's exit with no HTTP status, a 5xx, a body that does not
  decode, the timeout) settles the row `unknown` with its head kept claimed: the call answers
  `{:unknown, reason}`, and a second call reads the pull request first, so it never sends a
  second request.

  **Merged already.** A later call that reads the pull request merged answers
  `{:ok, %{sha: sha, pr: n}}` when a merge row of its own on that pull request is unsettled
  (`acted` or `interrupted`) or settled `unknown`, and writes that reading as a settled row.
  Such a row's request may be the one that merged it, and its caller never heard: the retry
  answers what the first call would have, and finishes the branch. With no such row it answers `{:ok, :already_merged}`.

  **gh** runs on the programs' host as `env`, with the home's tool environment (`env:`,
  `CodingAgentFramework.ToolHome.env/2`), so its login is the home's own: no `GH_TOKEN` or
  `GH_HOST` the VM holds reaches it. Each call is `gh api --method <m> --include <path>`, its
  status read from the first line. `Shell` merges gh's stderr into its output, so a body that
  does not decode is read as no answer.

      {:ok, merge} = Merge.new(programs: programs, env: ToolHome.env(home, ssh), acts: acts,
        projects: %{"app" => %{origin: "git@github.com:owner/app.git", trunk: "main"}},
        check: &App.merge_check/1)
      Merge.merge(merge, "app-main", "app", 12)
      #=> {:ok, %{sha: "5d1c…", pr: 12, branch: "deleted", moved: [13]}}
  """

  alias CodingAgentFramework.{Acts, Programs, Shell}
  alias CodingAgentFramework.Merge.Branch

  @enforce_keys [:programs, :env, :acts, :projects, :check, :timeout, :branch_timeout]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}
  @type answer ::
          {:ok, :already_merged}
          | {:ok, %{:sha => String.t(), :pr => pos_integer, optional(atom) => term}}
          | {:refused, term}
          | {:unknown, term}

  # A gh call's bound: one HTTP request to GitHub.
  @timeout 30_000
  # The bound of all the calls after a merge, for its branch.
  @branch_timeout 120_000
  # gh reads these before its own config; the home's login alone must answer.
  @unset ~w(GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST GH_REPO)
  @quiet ["GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1", "NO_COLOR=1"]
  @github ~r{\A(?:git@github\.com:|ssh://git@github\.com/|https://github\.com/)([\w.-]+)/([\w.-]+?)(?:\.git)?/?\z}
  # An `Acts` row of a merge that may have landed: its answer lost, or a restart cut it.
  @maybe ~w(acted interrupted)
  # The detail of a merge whose branch has a row of its own, or is still to get one.
  @owed %{branch: "owed"}
  # GitHub caps a commit title near here; the framework's own cap keeps it one short line.
  @title_max 200
  # A branch name the framework deletes: these characters alone, so its path names one ref.
  @safe_ref ~r{\A[A-Za-z0-9._/-]+\z}

  @doc """
  The app's check as a config names it, `merge_check: {module, opts}` (config is data, F-188):
  `module.merge_check(args, opts, part)` gets the map `check` gets, the config's `opts`, and
  `part`, the live lookup of a part's process by its key. It answers `:ok` or
  `{:refused, reason}`.
  """
  @callback merge_check(args :: map, opts :: term, part :: (atom -> pid | nil)) ::
              :ok | {:refused, term}

  @doc """
  Whether `module` implements `merge_check/3`.

      iex> CodingAgentFramework.Merge.implemented?(Enum)
      false
  """
  @spec implemented?(module) :: boolean
  def implemented?(module) when is_atom(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :merge_check, 3)

  @doc """
  The merger. Options: `programs` (`CodingAgentFramework.Programs` with `gh` and `env`), `env`
  (the tool environment, `[{name, value}]`), `acts` (the instance's `Acts`), `projects` (project
  name to `%{origin: origin, trunk: branch}`), `check` (the app's check, a function of one map,
  or nil: every merge is then refused `:no_merge_check`), `timeout` (ms per gh call,
  #{@timeout} by default), and `branch_timeout` (ms for all the calls that finish a branch,
  #{@branch_timeout} by default). Refused `{:no_program, names}` or `{:bad, key}`.
  """
  @spec new(keyword) :: {:ok, t} | {:refused, term}
  def new(opts) do
    check = Keyword.get(opts, :check)
    timeout = Keyword.get(opts, :timeout, @timeout)
    bound = Keyword.get(opts, :branch_timeout, @branch_timeout)

    with {:ok, _} <- Programs.take(Keyword.fetch!(opts, :programs), [:gh, :env]),
         true <- is_nil(check) or is_function(check, 1) or {:refused, {:bad, :check}},
         true <- (is_integer(timeout) and timeout > 0) or {:refused, {:bad, :timeout}},
         true <- (is_integer(bound) and bound > 0) or {:refused, {:bad, :branch_timeout}} do
      {:ok,
       %__MODULE__{
         programs: Keyword.fetch!(opts, :programs),
         env: Keyword.fetch!(opts, :env),
         acts: Keyword.fetch!(opts, :acts),
         projects: Keyword.fetch!(opts, :projects),
         check: check,
         timeout: timeout,
         branch_timeout: bound
       }}
    end
  end

  @doc """
  The GitHub repository an `origin` names, `owner/name`, or `{:refused, {:not_github, origin}}`.
  An owner or a name of dots alone names no repository.

      iex> CodingAgentFramework.Merge.repo("git@github.com:owner/app.git")
      {:ok, "owner/app"}
      iex> CodingAgentFramework.Merge.repo("https://github.com/owner/app")
      {:ok, "owner/app"}
      iex> CodingAgentFramework.Merge.repo("/srv/git/app.git")
      {:refused, {:not_github, "/srv/git/app.git"}}
      iex> CodingAgentFramework.Merge.repo("git@github.com:../app.git")
      {:refused, {:not_github, "git@github.com:../app.git"}}
  """
  @spec repo(String.t()) :: {:ok, String.t()} | {:refused, term}
  def repo(origin) do
    with [_, owner, name] <- Regex.run(@github, origin || ""),
         false <- dots?(owner) or dots?(name) do
      {:ok, "#{owner}/#{name}"}
    else
      _ -> {:refused, {:not_github, origin}}
    end
  end

  defp dots?(word), do: String.trim(word, ".") == ""

  @doc """
  The squash's commit title: `title` on one line with ` (#<pr>)`, at most 200 bytes, cut at a
  character, never inside one.

      iex> CodingAgentFramework.Merge.title("merge: a tool\\nsecond line", 12)
      "merge: a tool second line (#12)"
  """
  @spec title(String.t() | nil, pos_integer) :: String.t()
  def title(title, pr) do
    suffix = " (#" <> Integer.to_string(pr) <> ")"
    line = (title || "") |> String.replace(~r/[\x00-\x1f\x7f]+/, " ") |> String.trim()
    cut(line, @title_max - byte_size(suffix)) <> suffix
  end

  defp cut(text, max) when byte_size(text) <= max, do: text
  defp cut(text, max), do: text |> String.slice(0..-2//1) |> cut(max)

  @doc """
  The API path of branch `ref`, `{:ok, "git/refs/heads/<ref>"}`, each segment percent-encoded,
  or `:unsafe` when its name could reach another ref: a character outside `A-Z a-z 0-9 . _ / -`,
  a `..`, a leading `/`, or a trailing `/` or `.lock`.

      iex> CodingAgentFramework.Merge.ref_path("feature/x")
      {:ok, "git/refs/heads/feature/x"}
      iex> CodingAgentFramework.Merge.ref_path("main#x")
      :unsafe
  """
  @spec ref_path(String.t()) :: {:ok, String.t()} | :unsafe
  def ref_path(ref) when is_binary(ref) do
    if Regex.match?(@safe_ref, ref) and not String.contains?(ref, "..") and
         not String.starts_with?(ref, "/") and not String.ends_with?(ref, ["/", ".lock"]) do
      segments = for seg <- String.split(ref, "/"), do: URI.encode(seg, &URI.char_unreserved?/1)
      {:ok, "git/refs/heads/" <> Enum.join(segments, "/")}
    else
      :unsafe
    end
  end

  def ref_path(_ref), do: :unsafe

  @doc """
  Merges pull request `pr` of `project`'s repository for main session `caller`, as the module's
  doc says. The caller is a main session of `project`: the MCP tool checks that first.
  """
  @spec merge(t, String.t(), String.t(), term) :: answer
  def merge(%__MODULE__{check: nil}, _caller, _project, _pr), do: {:refused, :no_merge_check}

  def merge(%__MODULE__{} = m, caller, project, pr) when is_integer(pr) and pr > 0 do
    with {:ok, %{origin: origin, trunk: trunk}} <-
           Map.fetch(m.projects, project) |> or_refuse({:no_project, project}),
         {:ok, repo} <- repo(origin),
         {:ok, pull} <- pull(m, repo, pr) do
      target = "github:#{repo}/pull/#{pr}"
      args = Map.merge(%{caller: caller, project: project, repo: repo, pr: pr}, read(pull))

      cond do
        pull["merged"] == true -> merged(m, args, target, pull)
        pull["state"] != "open" -> {:refused, :not_mergeable}
        args.base != trunk -> {:refused, {:not_trunk, args.base}}
        not same?(args.head_repo, repo) -> {:refused, :fork}
        true -> checked(m, args, target)
      end
    end
  end

  def merge(%__MODULE__{}, _caller, _project, _pr), do: {:refused, {:bad, :pr}}

  defp or_refuse({:ok, value}, _why), do: {:ok, value}
  defp or_refuse(:error, why), do: {:refused, why}

  # What the check is given and the request names: the pull request as read once.
  defp read(pull) do
    %{
      sha: pull["head"]["sha"],
      base: get_in(pull, ["base", "ref"]),
      head_repo: get_in(pull, ["head", "repo", "full_name"]),
      head_ref: pull["head"]["ref"],
      title: pull["title"]
    }
  end

  defp same?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same?(_a, _b), do: false

  defp pull(m, repo, pr) do
    case api(m, "GET", "repos/#{repo}/pulls/#{pr}", []) do
      {:ok, 200, %{"head" => %{"sha" => sha}} = pull} when is_binary(sha) -> {:ok, pull}
      {:ok, 404, _} -> {:refused, :no_pr}
      {:ok, status, _} -> github(status)
      other -> other
    end
  end

  # Merged already: ours when a row of ours may have landed it, so a retry after a lost answer
  # answers what the first call would have.
  defp merged(m, args, target, pull) do
    sha = pull["merge_commit_sha"]

    with {:ok, rows} <- Acts.rows(m.acts, target: target, act: "merge"),
         {:ok, branches} <- Acts.rows(m.acts, target: target, act: "merge_branch") do
      maybe? = Enum.any?(rows, &maybe?/1)

      if maybe? do
        Acts.record(m.acts, args.caller, target, :merge, :verified, [answer: sha, detail: @owed],
          state: "merged:#{sha}"
        )
      end

      case owed(rows, branches) do
        nil when maybe? -> {:ok, %{sha: sha, pr: args.pr}}
        nil -> {:ok, :already_merged}
        head -> later(m, %{args | sha: head}, target, sha)
      end
    end
  end

  defp maybe?(row), do: row.status in @maybe or row.outcome == "unknown"

  # The head whose branch is still to finish, from the newest row of ours that may have merged
  # it. Nil: no row is ours, the branch is done, or a build without the branch's own row settled
  # the merge `verified`.
  defp owed(rows, branches) do
    rows = Enum.map(rows, &{&1, JSON.decode!(&1.detail || "{}")})
    old? = fn {row, detail} -> row.outcome == "verified" and detail["branch"] != "owed" end

    unless Enum.any?(branches, &(&1.outcome == "verified")) or Enum.any?(rows, old?) do
      heads =
        for {row, %{"sha" => sha}} <- rows, maybe?(row) or row.outcome == "verified", do: sha

      List.last(heads)
    end
  end

  # A head in another repository has no branch here, whatever this one has of its name.
  defp later(m, args, target, sha) do
    with true <- same?(args.head_repo, args.repo) or :fork,
         {:ok, done} <- branch(m, args, target) do
      {:ok, Map.merge(%{sha: sha, pr: args.pr}, done)}
    else
      :fork -> {:ok, %{sha: sha, pr: args.pr, branch: "fork", moved: []}}
      # Another call finished it since the rows were read.
      {:refused, {:already_claimed, _}} -> {:ok, %{sha: sha, pr: args.pr}}
      other -> other
    end
  end

  # `MergeBranch.tla`'s Claim to its End. A later call takes over a kept branch and a cut row:
  # a change made twice is one change, and the delete is held by the head read before it.
  defp branch(m, args, target) do
    job = %{repo: args.repo, ref: args.head_ref, sha: args.sha, base: args.base}
    claim = [detail: job, over: :unverified]

    with {:ok, id} <-
           Acts.claim(m.acts, args.caller, target, "branch:#{args.sha}", :merge_branch, claim) do
      ends = now() + m.branch_timeout
      done = Branch.finish(&within(m, ends, &1, &2, &3), job)
      outcome = if done.branch == "kept", do: :not_verified, else: :verified
      fields = [acted: true, reason: done[:why], detail: Map.merge(job, done)]
      Acts.settle(m.acts, id, outcome, fields)
      {:ok, done}
    end
  end

  defp within(m, ends, method, path, fields) do
    case ends - now() do
      left when left > 0 -> api(%{m | timeout: min(m.timeout, left)}, method, path, fields)
      _ -> {:unknown, :branch_timeout}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp checked(m, args, target) do
    detail = Map.take(args, [:repo, :pr, :sha, :base, :head_repo, :head_ref, :title])

    with :ok <- check(m.check, args),
         {:ok, id} <-
           Acts.claim(m.acts, args.caller, target, "head:#{args.sha}", :merge, detail: detail) do
      reread(m, id, args, target)
    end
  end

  defp check(check, args) do
    case check.(args) do
      :ok -> :ok
      {:refused, _} = refused -> refused
      other -> {:refused, {:merge_check, {:bad_answer, other}}}
    end
  rescue
    e -> {:refused, {:merge_check, {:raised, Exception.message(e)}}}
  catch
    kind, reason -> {:refused, {:merge_check, {kind, reason}}}
  end

  # GitHub's merge has no base precondition: the last read before the request closes all of
  # the window but the time to the request itself (`Merge.tla`'s Reread). Nothing is sent yet,
  # so every refusal here frees the head.
  defp reread(m, id, args, target) do
    case pull(m, args.repo, args.pr) do
      {:ok, pull} ->
        case read(pull) do
          %{sha: sha} when sha != args.sha -> refuse(m, id, :head_moved)
          %{base: base} when base != args.base -> refuse(m, id, {:not_trunk, base})
          _ -> put(m, id, args, target)
        end

      {_, why} ->
        refuse(m, id, why)
    end
  end

  defp put(m, id, %{repo: repo, pr: pr} = args, target) do
    fields = [
      merge_method: "squash",
      sha: args.sha,
      commit_title: title(args.title, pr),
      commit_message: ""
    ]

    case api(m, "PUT", "repos/#{repo}/pulls/#{pr}/merge", fields) do
      {:ok, 200, %{"sha" => merged}} when is_binary(merged) ->
        # `acted/4` merges its detail into the claim's; `settle/5` would write over it. Both
        # come before the branch's calls, so a call cut there leaves the merge told.
        Acts.acted(m.acts, id, answer: merged, detail: @owed)
        Acts.settle(m.acts, id, :verified)

        done =
          case branch(m, args, target) do
            {:ok, done} -> done
            {_, why} -> %{branch: "kept", why: why, moved: [], left: [], left_count: 0}
          end

        {:ok, Map.merge(%{sha: merged, pr: pr}, done)}

      {:ok, 409, _} ->
        refuse(m, id, :head_moved)

      {:ok, 405, _} ->
        refuse(m, id, :not_mergeable)

      {:ok, status, _} when status in 400..499 ->
        refuse(m, id, {:github, status})

      {:ok, status, body} ->
        lost(m, id, {:github, status, body})

      {:refused, why} ->
        refuse(m, id, why)

      {:unknown, why} ->
        lost(m, id, why)
    end
  end

  # Nothing merged: the head is free for a later claim (`Merge.tla`'s Answer).
  defp refuse(m, id, why) do
    Acts.settle(m.acts, id, :failed, reason: why, free: true)
    {:refused, why}
  end

  # The request may have landed: the head stays claimed (`Merge.tla`'s Lose).
  defp lost(m, id, why) do
    Acts.settle(m.acts, id, :unknown, reason: why, acted: true)
    {:unknown, why}
  end

  defp github(status) when status in 400..499, do: {:refused, {:github, status}}
  defp github(status), do: {:unknown, {:github, status}}

  # One gh call: `{:ok, status, body}` with a JSON body decoded (an empty one is nil), or
  # `Shell`'s refusal (nothing ran) or unknown, or unknown when no status came.
  defp api(m, method, path, fields) do
    {:ok, %{gh: gh, env: env}} = Programs.take(m.programs, [:gh, :env])
    unset = Enum.flat_map(@unset, &["-u", &1])
    set = for {name, value} <- m.env, do: "#{name}=#{value}"
    words = for {name, value} <- fields, w <- ["-f", "#{name}=#{value}"], do: w
    argv = unset ++ set ++ @quiet ++ [gh, "api", "--method", method, "--include", path] ++ words

    case Shell.run(m.programs.host, env, argv, timeout: m.timeout) do
      {:ok, %{output: output}} -> response(output)
      other -> other
    end
  end

  # gh's `--include` writes the status line, the headers and a blank line before the body. Its
  # own errors go to stderr, which `Shell` merges after the body.
  defp response(output) do
    case Regex.run(~r"\AHTTP/\S+ (\d{3})[^\n]*\n.*?\r?\n\r?\n(.*)\z"s, output) do
      [_, status, body] -> {:ok, String.to_integer(status), decode(body)}
      nil -> {:unknown, {:no_answer, String.slice(output, 0, 500)}}
    end
  end

  defp decode(body) do
    case JSON.decode(String.trim(body)) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end
end
