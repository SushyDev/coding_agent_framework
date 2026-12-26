defmodule CodingAgentFramework.Deploy.Build do
  @moduledoc """
  What a build of a host's node is, as pure functions (F-891, unit 6a; `model/tla/NodeRelease.tla`'s
  `Build`, `BuildCut` and `Publish`). `CodingAgentFramework.Deploy.Builder` runs it.

  **On the host**, under the node's home there:

  | Path | What |
  |---|---|
  | `node/releases/<commit>/` | A built release. It is there only when it is whole |
  | `node/releases/.new-<commit>/` | One being copied. The next build removes it |
  | `node/releases/.old-<commit>/` | One being removed. The next build removes what is left of it |
  | `node/roots/<commit>/` | Links that keep what the release uses in `/nix/store` |

  **The command** is the app's own: it makes a release in the folder `out` of the copy. It runs with
  the commit in `CAF_BUILD_COMMIT`, since a release has no git and a node must say which commit it is.
  Read it in the step that assembles the release, never in a module's body: the compiled files are kept
  from build to build, so a module that did not change keeps the commit of an earlier one.

  **The kept files are of another commit**, so two things come before the command. Every tracked file
  gets a new time: a file comes with the time it had on the instance, which may lie before the last
  build's end, and a compiler that compares times would then keep the old module. And `out` is removed,
  since a release is written over the one before it and would keep that one's files.

  **The roots** are of each store path that a file of the release holds or a link in it leads to. They
  come before the rename, so nothing takes away what a release in its place needs. They
  are links outside the release, as nix finds a root by the path it was made at, and the rename moves
  the release. nix makes them for a user who is not root.

  **The last step removes old releases** (the model's `Remove`). What `current`, `previous` and `began` name
  stays, and the one just built. It reads them under the lock of the switch and the keeper (`flock`, which
  the host has on its PATH), so nothing names a release that goes. The release is built by then, so a
  removal that fails is a line in the log and no failed build.
  """

  alias CodingAgentFramework.Pool.Quiet

  @type config :: %{
          project: String.t(),
          command: [String.t()],
          out: String.t(),
          timeout: pos_integer,
          sync: pos_integer,
          lease_wait: pos_integer,
          cores: pos_integer
        }
  @keys [:project, :command, :out, :timeout, :sync, :lease_wait, :cores]
  # What `Jobs` gives a start to answer, and what is left for its writes and reads.
  @start 5_000
  @slack 30_000

  @script ~S"""
  set -eu
  commit=$1 node=$2 out=$3; shift 3
  place=$node/releases/$commit new=$node/releases/.new-$commit roots=$node/roots/$commit
  [ -d "$place" ] && exit 0
  [ "$(git rev-parse HEAD)" = "$commit" ] || { echo "the copy is not at $commit"; exit 1; }
  mkdir -p "$node/releases" "$roots"
  rm -rf "$node/releases"/.new-* "$node/releases"/.old-* "$out"
  git ls-files -z | xargs -0 touch -h
  "$@"
  [ -d "$out" ] || { echo "the command made no folder $out"; exit 1; }
  cp -RPp "$out" "$new"
  uses=$(grep -rhaoE '/nix/store/[0-9a-z]{32}-[0-9A-Za-z+._?=-]+' "$new") || [ $? = 1 ]
  links=$(find "$new" -type l -exec readlink {} + | grep -oE '/nix/store/[0-9a-z]{32}-[0-9A-Za-z+._?=-]+') || [ $? = 1 ]
  for path in $(printf '%s\n' "$uses" "$links" | sort -u); do
    [ ! -e "$path" ] || nix-store -r "$path" --add-root "$roots/${path##*/}" --indirect >/dev/null
  done
  sync
  mv "$new" "$place"

  # Its lock is a redirection of a subshell: one of `exec` would end `sh` when the file cannot be opened.
  tidy() {
    flock -w 30 9 || return
    began=''
    [ ! -e "$node/began" ] || read -r began _ <"$node/began" || return
    keep=" $commit $began "
    for link in current previous; do
      if to=$(readlink "$node/$link"); then keep="$keep${to##*/} "; fi
    done
    for path in "$node"/releases/*; do
      case $keep in
        *" ${path##*/} "*) ;;
        *) mv "$path" "$node/releases/.old-${path##*/}" || return ;;
      esac
    done
  }
  clear() {
    rm -rf "$node/releases"/.old-* || return
    for path in "$node"/roots/*; do
      [ -e "$node/releases/${path##*/}" ] || rm -rf "$path" || return
    done
  }
  { (tidy) 9>"$node/lock" && clear; } || echo "old releases were not removed; the next build tries again"
  """

  @doc """
  Checks the app's description of its build: `project`, whose checkout has the commits; `command`,
  its program and arguments, found by the host's own `PATH`; `out`, the folder it makes, relative to the
  checkout; `timeout`, `sync` and `lease_wait`, the ms for the command, for one sync of the copy and for
  its place in the pool; and `cores`, what it asks of the pool.

  There is no key for a checkout beside the project's own, nor for a login to a private package: the
  commit would not name the first, and a host has no login for the second.

      iex> alias CodingAgentFramework.Deploy.Build
      iex> config = %{project: "web", command: ["make", "release"], out: "_build/rel/web",
      ...>   timeout: 1_200_000, sync: 600_000, lease_wait: 1_800_000, cores: 4}
      iex> Build.config(config)
      {:ok, config}
      iex> Build.config(%{config | out: "../web"})
      {:refused, {:bad, :out}}
      iex> Build.config(Map.put(config, :beside, ["/src/lib"]))
      {:refused, {:not_a_key, [:beside]}}
  """
  @spec config(term) :: {:ok, config} | {:refused, term}
  def config(%{} = c) do
    cond do
      (extra = Map.keys(c) -- @keys) != [] -> {:refused, {:not_a_key, extra}}
      (missing = @keys -- Map.keys(c)) != [] -> {:refused, {:missing, missing}}
      bad = Enum.find(@keys, &(not good?(&1, c[&1]))) -> {:refused, {:bad, bad}}
      true -> {:ok, c}
    end
  end

  def config(_), do: {:refused, {:bad, :config}}

  defp good?(:project, name), do: is_binary(name) and name != ""
  defp good?(:command, argv), do: is_list(argv) and argv != [] and Enum.all?(argv, &word?/1)

  defp good?(:out, path),
    do:
      word?(path) and Path.type(path) == :relative and
        Path.safe_relative(path) not in [:error, {:ok, ""}]

  defp good?(_number, n), do: is_integer(n) and n > 0

  defp word?(w), do: is_binary(w) and w != "" and not String.contains?(w, <<0>>)

  @doc """
  Whether `commit` is the whole name of a commit. A short one could name another later.

      iex> CodingAgentFramework.Deploy.Build.commit(String.duplicate("a1", 20))
      :ok
      iex> CodingAgentFramework.Deploy.Build.commit("a1b2c3")
      {:refused, {:bad, :commit}}
  """
  @spec commit(term) :: :ok | {:refused, {:bad, :commit}}
  def commit(commit) do
    if is_binary(commit) and commit =~ ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/,
      do: :ok,
      else: {:refused, {:bad, :commit}}
  end

  @doc """
  The longest a build may take from its ask to its end, in ms: its wait for a place in the pool, two
  syncs' time, since the copy's turn may be waited for as well, and the command's.
  """
  @spec longest(config) :: pos_integer
  def longest(c), do: c.lease_wait + 2 * c.sync + @start + c.timeout + @slack

  @doc """
  Whether a build asked for at `now` could still run in one of the host's quiet `windows`. No build runs
  there, and a window ends no running work, so such a build is refused with the window's end.

      iex> alias CodingAgentFramework.Deploy.Build
      iex> night = [%{from: "22:00", to: "06:00", tz: "Etc/UTC"}]
      iex> at = &(&1 |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond))
      iex> Build.quiet(night, at.("2026-12-14T20:00:00Z"), 3_600_000, nil)
      :ok
      iex> Build.quiet(night, at.("2026-12-14T21:30:00Z"), 3_600_000, nil) ==
      ...>   {:refused, {:quiet_hours, at.("2026-12-15T06:00:00Z")}}
      true
  """
  @spec quiet([Quiet.window()], integer, pos_integer, module | nil) ::
          :ok | {:refused, {:quiet_hours, integer | nil}}
  def quiet(windows, now, longest, db) do
    next = Quiet.starts(windows, now, db)

    cond do
      Quiet.quiet?(windows, now, db) ->
        {:refused, {:quiet_hours, Quiet.until(windows, now, db)}}

      next != nil and next <= now + longest ->
        {:refused, {:quiet_hours, Quiet.until(windows, next, db)}}

      true ->
        :ok
    end
  end

  @doc "The `Jobs` key of a build: one runs at a time for a host and a commit."
  @spec key(String.t(), String.t()) :: String.t()
  def key(host, commit), do: "node-build:#{host}:#{commit}"

  @doc """
  The copy a build runs in. A host has one for all its builds, for the compiled files it keeps. No agent's
  name has a dot, so it is no agent's copy.
  """
  @spec copy(config) :: %{project: String.t(), name: String.t()}
  def copy(c), do: %{project: c.project, name: "caf.node"}

  @doc "The job's command: `sh`, the host's own, and `home`, the node's home there."
  @spec argv(config, String.t(), String.t(), String.t()) :: [String.t()]
  def argv(c, sh, home, commit),
    do: [sh, "-c", @script, "caf-node-build", commit, Path.join(home, "node"), c.out | c.command]

  @doc """
  The options of `CodingAgentFramework.Jobs.start/6`. A build is a heavy run of the pool, on its own host
  and no other. It is alone in its copy, so a build of another commit waits for this one's end.
  """
  @spec job(config, String.t(), String.t()) :: keyword
  def job(c, host, commit) do
    [
      timeout: c.timeout,
      start_timeout: @start,
      sync_timeout: c.sync,
      first_sync_timeout: c.sync,
      lease_wait: c.lease_wait,
      alone: true,
      env: [{"CAF_BUILD_COMMIT", commit}],
      lease: %{
        where: :pool,
        needs: %{host: host, cores: c.cores},
        key: nil,
        class: :heavy,
        module: c.project,
        units: %{}
      }
    ]
  end

  @doc """
  A build's answer from its job's row, or nil while the job has not ended.

      iex> alias CodingAgentFramework.Deploy.Build
      iex> Build.answer(%{state: "exited", code: 0, log: "/l"})
      {:ok, :built}
      iex> Build.answer(%{state: "exited", code: 2, log: "/l"})
      {:refused, {:build_failed, "/l"}}
      iex> Build.answer(%{state: "running", code: nil, log: "/l"})
      nil
  """
  @spec answer(map) :: {:ok, :built} | {:refused, term} | {:unknown, term} | nil
  def answer(%{state: "exited", code: 0}), do: {:ok, :built}
  def answer(%{state: "exited"} = row), do: {:refused, {:build_failed, row.log}}
  def answer(%{state: "timedout"} = row), do: {:refused, {:build_timeout, row.log}}
  def answer(%{state: "canceled"}), do: {:refused, :canceled}
  def answer(%{state: "lost"} = row), do: {:unknown, {:host_lost, row.log}}

  def answer(%{state: s} = row) when s in ~w(refused interrupted),
    do: {:refused, {:not_run, row.reason}}

  def answer(_open), do: nil
end
