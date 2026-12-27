defmodule CodingAgentFramework.Copies.Setup do
  @moduledoc """
  Checks, plans and scripts a copy's setup steps (F-617, `model/tla/CopySetup.tla`). A setup step
  is a command that runs in a tree of a run's group after the group's trees are synced, such as
  `npm ci` in a folder of the tree. It installs what git does not track and the build needs.
  A pure module; `CodingAgentFramework.Copies.setup/5` runs a step on the host.

  **Declared** by the embedding app, per project, as the project's `copy_setup`:

      %{
        timeout: 600_000,
        own: [%{dir: "assets", argv: ["/usr/bin/npm", "ci"], key: ["assets/package-lock.json"]}],
        beside: %{"lib_beta" => [%{dir: ".", argv: ["/usr/bin/npm", "ci"], key: ["package-lock.json"]}]}
      }

  `own` holds the steps of the project's own tree. `beside` holds the steps of each sibling
  tree, by its checkout's folder name, and they run only for a run that names that sibling with
  `--beside`. `timeout` (ms, at most an hour) bounds each step. In a step, `dir` is the folder
  the command runs in, relative to the tree (`"."` for the tree itself), `argv` is the command,
  its program an absolute path, and `key` names one or more files, relative to the tree, whose
  content decides whether the step is needed, such as a lockfile.

  **A step leaves no process behind.** One that outlives its command may write in the copy after the
  step ended, also when another run or another worktree has the copy by then. A build server that a
  tool starts by itself must be stopped, or turned off, by the step.

  **The digest** is read on the host, from the synced tree, under the group's lock: the host's
  `git hash-object` of each key file, after a fingerprint of the step's `dir`, `argv` and `key`.
  The workstation's files are not read for it, since they may change between the sync and the
  step. The digest is kept as the step's **marker**, `<group>/.caf-setup/<tree>/<n>` for the
  `n`th step of the tree. It sits in the group, outside every tree, so no sync writes or
  deletes it: a sync writes only `<group>/<tree>`, and no tree's name starts with `.`.

  **A step runs** when its marker does not hold the digest. The host side removes the marker,
  runs the command in `dir`, and writes the digest as the marker only when the command exits 0.
  A step that fails, or stops partway, leaves no marker, so the next run runs it again.

      iex> alias CodingAgentFramework.Copies.Setup
      iex> step = %{dir: ".", argv: ["/usr/bin/npm", "ci"], key: ["package-lock.json"]}
      iex> Setup.check(%{timeout: 60_000, own: [step]}, "app_alpha")
      :ok
      iex> Setup.check(%{timeout: 60_000, beside: %{"app_alpha" => [step]}}, "app_alpha")
      {:bad, {:tree, "app_alpha"}}
      iex> Setup.check(%{timeout: 60_000, own: [%{step | dir: "../x"}]}, "app_alpha")
      {:bad, {:step, :own, 0, :dir}}
  """

  # An hour, the longest a remote run lasts (`Runs.remote_timeout/0`).
  @timeout_max 3_600_000
  @tail_max 2_000
  # A tree's name, as `Copies.beside/2` takes it.
  @tree ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,249}\z/
  @needs [:sh, :env, :mkdir, :flock, :git, :rm, :mv]

  # $1..$7: mkdir, flock, sh, the group's lock, the wait in seconds, the step's script, its
  # marker; then the step's own arguments. The marker's folder is made before the lock. Its
  # errors go to its output (F-629): ssh carries the two apart, so a step's last error could
  # come after the side's own last line, which `outcome/2` reads.
  @host_side ~S"""
  exec 2>&1
  m=$1 f=$2 s=$3 l=$4 w=$5 x=$6 k=$7; shift 7
  "$m" -p "${k%/*}" || exit 4
  "$f" -E 75 -w "$w" "$l" "$s" -c "$x" caf-setup "$k" "$@"; e=$?
  [ "$e" = 75 ] && echo caf-setup: lock not taken
  exit "$e"
  """
  # Under the lock. $1..$8: the marker, git, rm, mv, the tree, the step's folder, the
  # fingerprint, the number of key files; then the key files, then the command. Exits 0 with
  # `ran` or `skipped`, 3 with `failed <status>` or `no_key <path>`, or 4 when the marker cannot
  # be removed or written. It never exits 75, which says the lock was not taken.
  @step ~S"""
  k=$1 g=$2 r=$3 v=$4 t=$5 d=$6 x=$7 n=$8; shift 8
  while [ "$n" -gt 0 ]; do
    h=$(cd "$t" && "$g" hash-object --no-filters -- "$1") ||
      { printf 'caf-setup: no_key %s\n' "$1"; exit 3; }
    x="$x $h"; shift; n=$((n - 1))
  done
  if [ -f "$k" ] && IFS= read -r o < "$k" && [ "$o" = "$x" ]; then
    echo caf-setup: skipped; exit 0
  fi
  "$r" -f -- "$k" || exit 4
  (cd "$t/$d" && exec "$@"); e=$?
  [ "$e" = 0 ] || { printf 'caf-setup: failed %s\n' "$e"; exit 3; }
  printf '%s\n' "$x" > "$k.new" && "$v" -f -- "$k.new" "$k" || exit 4
  echo caf-setup: ran
  """

  @type step :: %{dir: String.t(), argv: [String.t()], key: [String.t()]}
  @type planned :: %{
          tree: String.t(),
          n: non_neg_integer | String.t(),
          dir: String.t(),
          argv: [String.t()],
          key: [String.t()]
        }

  @doc """
  Checks a project's `copy_setup` (the module doc's shape) against `own`, the folder name of the
  project's checkout. `nil` is no setup. Answers `:ok`, or `{:bad, why}` for the first fault:
  `:shape` (not a map of `timeout` and optionally `own` and `beside`, or `own` not a list or
  `beside` not a map of lists), `:timeout` (not an integer from 1 to 3 600 000), `{:tree, name}`
  (a sibling's name that is not one folder, or is the own tree's), or `{:step, tree, i,
  field}` for the `i`th step (from 0) of a tree, `:own` for the own tree, where `field` is
  `:shape` (not exactly `dir`, `argv` and `key`), `:dir`, `:argv` or `:key`.

      iex> CodingAgentFramework.Copies.Setup.check(%{timeout: 0}, "app_alpha")
      {:bad, :timeout}
      iex> CodingAgentFramework.Copies.Setup.check(%{timeout: 1_000, own: [%{dir: ".",
      ...>   argv: ["npm", "ci"], key: ["package-lock.json"]}]}, "app_alpha")
      {:bad, {:step, :own, 0, :argv}}
  """
  @spec check(term, String.t()) :: :ok | {:bad, term}
  def check(nil, _own), do: :ok

  def check(%{timeout: timeout} = setup, own) do
    own_steps = Map.get(setup, :own, [])
    beside = Map.get(setup, :beside, %{})

    cond do
      Map.keys(setup) -- [:timeout, :own, :beside] != [] -> {:bad, :shape}
      not is_list(own_steps) or not is_map(beside) -> {:bad, :shape}
      not Enum.all?(Map.values(beside), &is_list/1) -> {:bad, :shape}
      not (is_integer(timeout) and timeout in 1..@timeout_max) -> {:bad, :timeout}
      true -> trees([{:own, own_steps} | Enum.sort(beside)], own)
    end
  end

  def check(_setup, _own), do: {:bad, :shape}

  defp trees(trees, own) do
    Enum.find_value(trees, :ok, fn {tree, steps} ->
      if tree != :own and not (is_binary(tree) and tree =~ @tree and tree != own),
        do: {:bad, {:tree, tree}},
        else: steps |> Enum.with_index() |> Enum.find_value(&bad_step(tree, &1))
    end)
  end

  defp bad_step(tree, {%{dir: dir, argv: argv, key: key} = step, i}) when map_size(step) == 3 do
    cond do
      not (dir == "." or relative?(dir)) ->
        {:bad, {:step, tree, i, :dir}}

      not argv?(argv) ->
        {:bad, {:step, tree, i, :argv}}

      not (is_list(key) and key != [] and Enum.all?(key, &relative?/1)) ->
        {:bad, {:step, tree, i, :key}}

      true ->
        nil
    end
  end

  defp bad_step(tree, {_step, i}), do: {:bad, {:step, tree, i, :shape}}

  defp argv?([program | _] = argv),
    do: Enum.all?(argv, &is_binary/1) and Path.type(program) == :absolute

  defp argv?(_), do: false

  defp relative?(p) when is_binary(p) and p != "",
    do: Path.type(p) == :relative and Enum.all?(Path.split(p), &(&1 not in [".", ".."]))

  defp relative?(_), do: false

  @doc """
  The steps a run takes, in order, from a checked `copy_setup`: each sibling's in the order the
  run names them (`siblings`, tree names), then the own tree's (`own`, its name). Each step
  names its tree and `n`, its place among that tree's steps, which names its marker. Pure.

      iex> step = %{dir: ".", argv: ["/usr/bin/npm", "ci"], key: ["package-lock.json"]}
      iex> setup = %{timeout: 1_000, own: [step], beside: %{"lib_beta" => [step], "lib_gamma" => [step]}}
      iex> CodingAgentFramework.Copies.Setup.plan(setup, "app_alpha", ["lib_beta"])
      ...> |> Enum.map(&{&1.tree, &1.n})
      [{"lib_beta", 0}, {"app_alpha", 0}]
  """
  @spec plan(map, String.t(), [String.t()]) :: [planned]
  def plan(setup, own, siblings) do
    beside = Map.get(setup, :beside, %{})

    trees =
      for(name <- siblings, do: {name, Map.get(beside, name, [])}) ++
        [{own, Map.get(setup, :own, [])}]

    for {tree, steps} <- trees,
        {step, n} <- Enum.with_index(steps),
        do: Map.merge(step, %{tree: tree, n: n})
  end

  @doc "The host's programs a step needs."
  @spec needs() :: [atom]
  def needs, do: @needs

  @doc """
  The step's marker in its group, `<group>/.caf-setup/<tree>/<n>`. Pure.

      iex> CodingAgentFramework.Copies.Setup.marker("/srv/caf/copies/app_alpha/w", %{tree: "lib_beta", n: 0})
      "/srv/caf/copies/app_alpha/w/.caf-setup/lib_beta/0"
  """
  @spec marker(String.t(), planned) :: String.t()
  def marker(group, %{tree: tree, n: n}), do: Path.join([group, ".caf-setup", tree, "#{n}"])

  @doc """
  The fingerprint of a step's `dir`, `argv` and `key`: the first 16 hex digits of a SHA-256. It
  starts the digest, so a changed step runs again even when its key files are unchanged.
  """
  @spec fingerprint(planned | step) :: String.t()
  def fingerprint(%{dir: dir, argv: argv, key: key}) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary({dir, argv, key}))
    binary_part(Base.encode16(hash, case: :lower), 0, 16)
  end

  @doc """
  The words `env` runs on the host for `step`: the variables `env` gives, then the host side,
  which waits at most `wait` ms for the group's `lock`. `paths` are the host's programs
  (`needs/0`), `tree` the tree's folder and `group` the group's folder on the host. `awake`
  goes between the variables and the host side: an `awake` host's
  `CodingAgentFramework.Host.awake_argv/3` (F-663), none by default.
  """
  @spec words(
          map,
          planned,
          %{tree: String.t(), group: String.t(), lock: String.t()},
          pos_integer,
          [{String.t(), String.t()}],
          [String.t()]
        ) :: [String.t()]
  def words(paths, step, at, wait, env, awake \\ []) do
    secs = :erlang.float_to_binary(wait / 1000, decimals: 3)
    marker = marker(at.group, step)
    side = [paths.mkdir, paths.flock, paths.sh, at.lock, secs, @step, marker]
    inner = [paths.git, paths.rm, paths.mv, at.tree, step.dir, fingerprint(step)]
    keys = ["#{length(step.key)}" | step.key]
    pairs = for {name, value} <- env, do: "#{name}=#{value}"

    pairs ++
      awake ++ [paths.sh, "-c", @host_side, "caf-setup"] ++ side ++ inner ++ keys ++ step.argv
  end

  @doc """
  Reads a step's host side from its `Shell.run/4` outcome, as `Copies.sync/5` reads a sync's:
  `{:ok, :ran | :skipped}`; `{:free, reason}` when the side has exited and holds no lock
  (`{:lock, wait}`, `{:exit, status, tail}` for the command's own failure, `{:no_key, path}`,
  `{:marker, tail}`, or a refusal before it started); or `{:cut, reason}` when it may still run
  on the host (a timeout, a dropped connection, any end it did not print). The side writes its
  errors to its output, so a step's own last error never follows the side's last line.

  The verdict, `caf-setup: ran` or `caf-setup: skipped`, is the side's last line, printed once
  the marker is written or matched. After it, the side exits 0 unless a signal ends it first:
  `flock` or the shell then gives 128 plus the signal, and ssh gives 255 when the side's outer
  shell is killed on the host. So a verdict with status 0 or 128 and over is read as the
  verdict, the step done (F-651). A verdict with status 1 to 127 comes from no end of the side,
  and stays a cut.

      iex> alias CodingAgentFramework.Copies.Setup
      iex> Setup.outcome({:ok, %{status: 0, output: "added 3 packages\\ncaf-setup: ran\\n"}}, 1_000)
      {:ok, :ran}
      iex> Setup.outcome({:ok, %{status: 255, output: "added 3 packages\\ncaf-setup: ran\\n"}}, 1_000)
      {:ok, :ran}
      iex> Setup.outcome({:ok, %{status: 255, output: "caf-setup: skipped\\n"}}, 1_000)
      {:ok, :skipped}
      iex> Setup.outcome({:ok, %{status: 137, output: "caf-setup: ran\\n"}}, 1_000)
      {:ok, :ran}
      iex> Setup.outcome({:ok, %{status: 255, output: "added 3 packages\\n"}}, 1_000)
      {:cut, {:status, 255, "added 3 packages\\n"}}
      iex> Setup.outcome({:ok, %{status: 1, output: "caf-setup: ran\\n"}}, 1_000)
      {:cut, {:status, 1, "caf-setup: ran\\n"}}
      iex> Setup.outcome({:ok, %{status: 3, output: "npm error\\ncaf-setup: failed 1\\n"}}, 1_000)
      {:free, {:exit, 1, "npm error\\ncaf-setup: failed 1\\n"}}
      iex> Setup.outcome({:unknown, {:timeout, 1_000}}, 1_000)
      {:cut, {:timeout, 1_000}}
  """
  @spec outcome(term, pos_integer) :: {:ok, :ran | :skipped} | {:free, term} | {:cut, term}
  def outcome({:ok, %{status: status, output: out}}, wait) do
    case {status, last_line(out)} do
      {s, "caf-setup: ran"} when s == 0 or s >= 128 -> {:ok, :ran}
      {s, "caf-setup: skipped"} when s == 0 or s >= 128 -> {:ok, :skipped}
      {75, "caf-setup: lock not taken"} -> {:free, {:lock, wait}}
      {3, "caf-setup: failed " <> code} -> {:free, {:exit, String.to_integer(code), tail(out)}}
      {3, "caf-setup: no_key " <> path} -> {:free, {:no_key, path}}
      {4, _} -> {:free, {:marker, tail(out)}}
      _ -> {:cut, {:status, status, tail(out)}}
    end
  end

  def outcome({:refused, reason}, _wait), do: {:free, reason}
  def outcome({:unknown, reason}, _wait), do: {:cut, reason}

  defp last_line(out), do: out |> String.split("\n", trim: true) |> List.last()

  defp tail(out) when byte_size(out) > @tail_max,
    do: binary_part(out, byte_size(out) - @tail_max, @tail_max)

  defp tail(out), do: out
end
