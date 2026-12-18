defmodule CodingAgentFramework.DepsBump do
  @moduledoc """
  Changes one Hex package's entry in `mix.lock`, in the caller's own worktree, and records it
  with the audit that follows (`docs/design.md`, "The agent's surface"). A pure module: it
  starts no process. `CodingAgentFramework.MCP` serves it as the `deps_bump` tool.

  An agent that ran `mix deps.update`, `mix deps.unlock` or a hand edit of the lock was denied
  as destructive: nothing bounded how much of the lock changed. This tool runs one named update
  and checks what changed.

  **A bump** (`bump/6`) goes in this order:

  1. the package's name is a Hex name (`[a-z][a-z0-9_]*`), so no flag such as `--all` is
     taken, and `version`, when given, is a plain version: else `{:bad, :package}` or
     `{:bad, :version}`;
  2. the worktree holds `mix.exs` (else `:no_mix_project`) and `mix.lock` with a Hex entry for
     the package (else `{:not_locked, package}` or `{:not_hex, package}`): a new dependency is
     not this tool's;
  3. with a `version`, every requirement on the package must allow it, each read from the
     project's `mix.exs` files and from the other lock entries' dependencies: else
     `{:outside_requirement, req}`. The tool never edits a requirement;
  4. it claims the worktree's lock in `Acts` (act `deps_bump`, state `lock:<sha256>`), so two
     bumps of one lock never run at once;
  5. it runs `mix deps.update <package>` in the worktree, within `timeout`;
  6. it compares the lock's entries. Only the package's entry, and entries of its own
     dependencies (those its old or its new entry names), may differ: anything wider is
     refused `{:wider, names}`. An unchanged lock is refused `{:unchanged, version}`, and a
     version other than the one asked `{:resolved, version}`;
  7. it runs `mix hex.audit`, and `mix deps.audit` when the lock holds `mix_audit`, and keeps
     what each printed and its exit status. An audit's finding does not undo the bump: it is
     in the answer for the caller to act on.

  Any refusal after step 5, a failed `mix` and a timeout write the lock's old bytes back.
  The `deps` folder may keep what the update fetched; the next `mix deps.get` makes it match.
  A timeout answers `{:unknown, :timeout}`.

  **The record.** The claim is settled `verified` with the package, both versions, the lock's
  changed lines (`diff`) and the audit. A refusal after the claim settles it `failed` and frees
  its state, since the lock is as it was.

  **The environment** is the caller's project's (`projects:`), as its agent's launch has it,
  so Hex's cache and `mix` are the agent's own. `mix` is found on that environment's `PATH` by
  the `env` program, since it is the agent's tool, not one of the framework's.

      {:ok, bump} = DepsBump.new(programs: programs, acts: acts,
        projects: %{"app" => %{env: %{"PATH" => "/bin", "HOME" => "/home/me"}}})
      DepsBump.bump(bump, "app-unit", "app", "/work/app/app-unit", "jason", nil)
      #=> {:ok, %{package: "jason", from: "1.4.3", to: "1.4.4", audit: %{hex: …, deps: :absent}}}
  """

  alias CodingAgentFramework.{Acts, Programs, Shell}

  @enforce_keys [:programs, :acts, :projects, :timeout]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}
  @type answer ::
          {:ok, %{package: String.t(), from: String.t(), to: String.t(), audit: map}}
          | {:refused, term}
          | {:unknown, term}

  # A fetch from Hex can take minutes on a slow network; past this the update is ended.
  @timeout 300_000
  # The most of one command's output kept: its tail.
  @max_output 16_384
  @package ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @version ~r/\A\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z/
  @entry ~r/^\s*"([^"]+)":\s*(.*?),?\s*$/m

  @doc """
  The bumper. Options: `programs` (`CodingAgentFramework.Programs` of the workstation, with
  `env`), `acts` (the instance's `Acts`), `projects` (project name to `%{env: env}`, the
  environment its agents run with, a map or `{name, value}` pairs) and `timeout` (ms each
  `mix` command may take, #{@timeout} by default). Refused `{:no_program, :env}` or
  `{:bad, key}`.
  """
  @spec new(keyword) :: {:ok, t} | {:refused, term}
  def new(opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    projects = Keyword.fetch!(opts, :projects)

    with {:ok, _} <- Programs.fetch(Keyword.fetch!(opts, :programs), :env),
         true <- (is_integer(timeout) and timeout > 0) or {:refused, {:bad, :timeout}},
         true <- is_map(projects) or {:refused, {:bad, :projects}} do
      {:ok,
       %__MODULE__{
         programs: Keyword.fetch!(opts, :programs),
         acts: Keyword.fetch!(opts, :acts),
         projects: projects,
         timeout: timeout
       }}
    end
  end

  @doc """
  Bumps `package` in the lock of `worktree`, the caller's own, of `project`: to the newest
  version its requirements allow when `version` is nil, or else to exactly `version`, which
  must be that newest. See the module's doc for the steps and refusals.
  """
  @spec bump(t, String.t(), String.t(), Path.t(), String.t(), String.t() | nil) :: answer
  def bump(%__MODULE__{} = b, caller, project, worktree, package, version) do
    lock_path = Path.join(worktree, "mix.lock")

    with :ok <- check_args(package, version),
         true <- File.regular?(Path.join(worktree, "mix.exs")) or {:refused, :no_mix_project},
         {:ok, env} <- env(b, project),
         {:ok, old_bytes} <- read_lock(lock_path, package),
         {:ok, old} <- parse_lock(old_bytes),
         {:ok, from} <- hex_version(old, package),
         :ok <- allowed(worktree, old, package, version),
         {:ok, claim} <- claim(b, caller, worktree, old_bytes, package, version) do
      outcome = update(b, env, worktree, package, old, old_bytes, version)
      settle(b, claim, lock_path, old_bytes, package, from, outcome)
    end
  end

  defp check_args(package, version) do
    cond do
      not (is_binary(package) and package =~ @package) ->
        {:refused, {:bad, :package}}

      not (is_nil(version) or (is_binary(version) and version =~ @version)) ->
        {:refused, {:bad, :version}}

      true ->
        :ok
    end
  end

  defp env(b, project) do
    case b.projects do
      %{^project => %{env: env}} -> {:ok, Enum.sort(Enum.map(env, fn {k, v} -> "#{k}=#{v}" end))}
      _ -> {:refused, {:unknown_project, project}}
    end
  end

  defp read_lock(path, package) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :enoent} -> {:refused, {:not_locked, package}}
      {:error, reason} -> {:unknown, {:lock, reason}}
    end
  end

  defp hex_version(lock, package) do
    case lock do
      %{^package => %{kind: "hex", version: v}} -> {:ok, v}
      %{^package => _} -> {:refused, {:not_hex, package}}
      _ -> {:refused, {:not_locked, package}}
    end
  end

  defp allowed(_worktree, _lock, _package, nil), do: :ok

  defp allowed(worktree, lock, package, version) do
    reqs = requirements(worktree, lock, package)

    Enum.find_value(reqs, :ok, fn req ->
      case Version.parse_requirement(req) do
        {:ok, r} ->
          if Version.match?(version, r), do: nil, else: {:refused, {:outside_requirement, req}}

        :error ->
          {:refused, {:bad_requirement, req}}
      end
    end)
  end

  @doc """
  Every requirement on `package`: those the worktree's `mix.exs` and `apps/*/mix.exs` give
  it, and those of the other entries of the parsed lock that depend on it. Read with
  `Code.string_to_quoted/2`, never evaluated.
  """
  @spec requirements(Path.t(), map, String.t()) :: [String.t()]
  def requirements(worktree, lock, package) do
    files = [
      Path.join(worktree, "mix.exs") | Path.wildcard(Path.join(worktree, "apps/*/mix.exs"))
    ]

    in_files =
      Enum.flat_map(files, fn file ->
        with {:ok, text} <- File.read(file), {:ok, ast} <- quoted(text) do
          ast |> deps_in() |> Enum.flat_map(fn {n, r} -> if n == package, do: [r], else: [] end)
        else
          _ -> []
        end
      end)

    in_lock =
      for {name, %{deps: deps}} <- lock, name != package, {^package, r} <- deps, do: r

    Enum.uniq(in_files ++ in_lock)
  end

  defp claim(b, caller, worktree, bytes, package, version) do
    state = "lock:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    detail = %{package: package, version: version}
    Acts.claim(b.acts, caller, worktree, state, :deps_bump, detail: detail)
  end

  defp update(b, env, worktree, package, old, old_bytes, version) do
    with {:ok, _} <- mix(b, env, worktree, ["deps.update", package]),
         {:ok, new_bytes} <- read_lock(Path.join(worktree, "mix.lock"), package),
         {:ok, new} <- parse_lock(new_bytes),
         {:ok, to} <- hex_version(new, package),
         true <- to != old[package].version or {:refused, {:unchanged, to}},
         true <- is_nil(version) or to == version or {:refused, {:resolved, to}},
         diff = diff(old_bytes, new_bytes),
         :ok <- narrow(diff, package, old, new) do
      {:ok, %{to: to, diff: diff, audit: audit(b, env, worktree, new)}}
    end
  end

  defp mix(b, env, worktree, args) do
    {:ok, path} = Programs.fetch(b.programs, :env)
    argv = ["-i" | env] ++ ["mix" | args]
    opts = [timeout: b.timeout, cd: worktree, max_output: @max_output]

    case Shell.run(b.programs.host, path, argv, opts) do
      {:ok, %{status: 0} = r} -> {:ok, r}
      {:ok, %{status: s, output: out}} -> {:refused, {:mix_failed, hd(args), s, out}}
      {:unknown, {:timeout, _}} -> {:unknown, :timeout}
      other -> other
    end
  end

  defp audit(b, env, worktree, lock) do
    deps =
      if Map.has_key?(lock, "mix_audit"), do: ran(b, env, worktree, "deps.audit"), else: :absent

    %{hex: ran(b, env, worktree, "hex.audit"), deps: deps}
  end

  # An audit's exit says what it found; only a run that did not end is not its answer.
  defp ran(b, env, worktree, task) do
    case mix(b, env, worktree, [task]) do
      {:ok, %{status: s, output: out}} -> %{status: s, output: out}
      {:refused, {:mix_failed, _, s, out}} -> %{status: s, output: out}
      other -> %{status: nil, output: inspect(other)}
    end
  end

  defp narrow(diff, package, old, new) do
    own = [package | Map.keys(old[package].deps_map) ++ Map.keys(new[package].deps_map)]

    case for(%{name: n} <- diff, n not in own, do: n) do
      [] -> :ok
      wider -> {:refused, {:wider, Enum.sort(wider)}}
    end
  end

  @doc """
  The entries whose line differs between two locks, by name: `%{name, from, to}`, each the
  entry's text, or nil where it is absent.

      iex> CodingAgentFramework.DepsBump.diff(~s(%{\\n  "a": {1},\\n}\\n), ~s(%{\\n  "a": {2},\\n}\\n))
      [%{name: "a", from: "{1}", to: "{2}"}]
  """
  @spec diff(binary, binary) :: [
          %{name: String.t(), from: String.t() | nil, to: String.t() | nil}
        ]
  def diff(old, new) do
    {a, b} = {lines(old), lines(new)}

    for name <- Enum.sort(Enum.uniq(Map.keys(a) ++ Map.keys(b))),
        a[name] != b[name],
        do: %{name: name, from: a[name], to: b[name]}
  end

  defp lines(bytes), do: Map.new(Regex.scan(@entry, bytes), fn [_, n, e] -> {n, e} end)

  defp settle(b, claim, lock_path, old_bytes, package, from, outcome) do
    case outcome do
      {:ok, %{to: to, diff: diff, audit: audit}} ->
        detail = %{package: package, from: from, to: to, diff: diff, audit: audit}
        Acts.settle(b.acts, claim, :verified, acted: true, detail: detail)
        {:ok, %{package: package, from: from, to: to, audit: audit}}

      failed ->
        restored = File.write(lock_path, old_bytes)
        detail = %{package: package, from: from, restored: restored == :ok}
        Acts.settle(b.acts, claim, :failed, free: true, reason: reason(failed), detail: detail)
        if restored == :ok, do: failed, else: {:unknown, {:not_restored, restored, failed}}
    end
  end

  defp reason({_, why}), do: why

  @doc """
  The lock's entries, by name: each `%{kind, version, deps, deps_map}`, where `deps` is the
  `{name, requirement}` pairs its dependencies list. Read with `Code.string_to_quoted/2`, never
  evaluated, and with no atom made: a name stays a string. A lock that is not a map of such
  entries is `{:refused, :bad_lock}`.

      iex> lock = ~s(%{"a": {:hex, :a, "1.0.0", "x", [:mix], [{:b, "~> 2.0", [hex: :b]}], "hexpm", "y"}})
      iex> {:ok, %{"a" => a}} = CodingAgentFramework.DepsBump.parse_lock(lock)
      iex> {a.kind, a.version, a.deps}
      {"hex", "1.0.0", [{"b", "~> 2.0"}]}
  """
  @spec parse_lock(binary) :: {:ok, map} | {:refused, :bad_lock}
  def parse_lock(bytes) do
    with {:ok, {:%{}, _, pairs}} <- quoted(bytes) do
      {:ok, Map.new(pairs, fn {k, v} -> {name(k), entry(v)} end)}
    else
      _ -> {:refused, :bad_lock}
    end
  rescue
    _ in [FunctionClauseError, MatchError, ArgumentError] -> {:refused, :bad_lock}
  end

  defp entry({:{}, _, [kind | rest]}) do
    {version, deps} =
      case {name(kind), rest} do
        {"hex", [_, v, _, _, deps | _]} when is_binary(v) and is_list(deps) ->
          {v, dep_pairs(deps)}

        _ ->
          {nil, []}
      end

    %{kind: name(kind), version: version, deps: deps, deps_map: Map.new(deps)}
  end

  defp dep_pairs(deps) do
    for {:{}, _, [n, r | _]} <- deps, is_binary(r), do: {name(n), r}
  end

  # The deps a `mix.exs` names: `{:name, "req"}` and `{:name, "req", opts}` anywhere in it.
  # Walked by hand: the tagged atoms are no AST that `Macro` knows.
  defp deps_in({{__MODULE__, :atom, n}, r}) when is_binary(r), do: [{n, r}]
  defp deps_in({:{}, _, [{__MODULE__, :atom, n}, r, _]}) when is_binary(r), do: [{n, r}]
  defp deps_in({__MODULE__, :atom, _}), do: []
  defp deps_in(t) when is_tuple(t), do: t |> Tuple.to_list() |> deps_in()
  defp deps_in(l) when is_list(l), do: Enum.flat_map(l, &deps_in/1)
  defp deps_in(_), do: []

  # Every atom the text names stays a tagged string, so a worktree's file makes no atom.
  defp quoted(text) do
    Code.string_to_quoted(text,
      emit_warnings: false,
      static_atoms_encoder: fn n, _meta -> {:ok, {__MODULE__, :atom, n}} end
    )
  end

  defp name({__MODULE__, :atom, n}), do: n
  defp name(n) when is_binary(n), do: n
end
