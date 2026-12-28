defmodule CodingAgentFramework.Runs.RunTree do
  @moduledoc """
  The tree of a heavy run that goes to another host: a snapshot of the agent's worktree, made on the
  agent's own host (F-891, unit 10d; `model/tla/RunTree.tla`).

  It is a commit on the worktree's `HEAD`, with what is not committed and the new files in it. **What git
  does not ignore goes to the other host with a run**, a stray `.env` too. The set is the one that
  `CodingAgentFramework.Copies` sends.

  The commit lies in a bare repository of the run's own, which reads the worktree's repository through
  git's alternates:

  | In `<dir>/<run>/` | What |
  |---|---|
  | `lock` | Held by each step here. A step can outlive the node that began it |
  | `repo.git` | The run's objects, and `refs/caf/run`. That ref is the last write: with it the snapshot is whole |
  | `index-<n>` | A copy of the worktree's index, for one step |
  | `back` | What each path of the run's `--fetch` was, written before the ref (`CodingAgentFramework.Runs.RunBack`) |

  So the worktree's repository gets no object and no ref, its index is not written, and nothing is left
  once the folder is gone. Another host fetches the commit from `repo.git/1`.

  A whole snapshot is never made again: the run is the tree as it was when the agent asked. The caller
  writes the run's row before `snap/4`, forgets it after `remove/3`, and calls `sweep/3` at its start.

      at = %{dir: "/srv/node/run-trees", programs: programs}
      {:ok, commit} = RunTree.snap(at, "toolu_1", "/srv/ws/app-fix", timeout: 30_000)
      :ok = RunTree.remove(at, "toolu_1", timeout: 30_000)
  """

  alias CodingAgentFramework.{Programs, Shell}
  alias CodingAgentFramework.Runs.{LockedFolder, RunBack}

  @typedoc "`dir`: the folder of all runs' trees, on this machine, which nothing else writes in."
  @type at :: %{dir: String.t(), programs: Programs.t()}

  # As `Runs.Plug` takes a run's id.
  @run ~r/\A[A-Za-z0-9_-]{1,128}\z/
  @ref "refs/caf/run"
  # The exclude is a fetch's temporary folder, which `Copies` leaves out too.
  @snap ~S"""
  w=$1 i=$2 ref=$3 d=$f/repo.git
  G() { "$g" --git-dir="$d" "$@"; }
  T() { GIT_INDEX_FILE=$i GIT_OBJECT_DIRECTORY=$d/objects "$g" -C "$w" "$@"; }
  c=$(G rev-parse -q --verify "$ref^{commit}" 2>/dev/null) && { "$r" -f -- "$i"; say "whole $c"; }
  "$r" -rf -- "$d" || say "failed remove"
  o=$("$g" -C "$w" rev-parse --path-format=absolute --git-path objects) || say "failed objects"
  h=$("$g" -C "$w" rev-parse -q --verify "HEAD^{commit}") || say "failed head"
  "$g" init -q --bare --template= "$d" >&2 || say "failed init"
  G config uploadpack.allowTipSHA1InWant true >&2 || say "failed config"
  printf '%s\n' "$o" > "$d/objects/info/alternates" || say "failed alternates"
  T add -A -- . ':(top,exclude,glob).caf-fetch-[0-9]*/**' >&2 || say "failed add"
  t=$(T write-tree) || say "failed tree"
  c=$(T -c user.name=caf -c user.email=caf@localhost commit-tree --no-gpg-sign -p "$h" -m caf-run "$t") ||
    say "failed commit"
  "$r" -f -- "$i"
  """
  @whole ~S"""
  G update-ref "$ref" "$c" >&2 || say "failed ref"
  say "whole $c"
  """
  @remove ~S"""
  "$r" -rf -- "$f" >&2 || say "failed remove"
  say gone
  """

  @no_folder 3
  @there """
  [ -d "$2" ] || exit #{@no_folder}
  exec "$1" "--git-dir=$2" cat-file -e "$3"
  """

  @doc "The repository of a run's snapshot, from which another host fetches its commit."
  @spec repo(at, String.t()) :: String.t()
  def repo(at, run), do: Path.join([at.dir, run, "repo.git"])

  @doc """
  Makes the snapshot of `worktree` for `run`, or finds the whole one, and answers its commit.

  Options: `:timeout` (required), in ms, bounds each command. `:lock_wait`, in ms, is how long it waits for
  another step of the run, half the timeout by default; past it the answer is `{:refused, :busy}`. A
  `{:refused, {:git, step, text}}` left no whole snapshot. After an `:unknown` the same call says how it is.
  `:fetch`, none by default, are the paths that `RunBack` may bring back.
  """
  @spec snap(at, String.t(), String.t(), keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def snap(at, run, worktree, opts) do
    folder = Path.join(at.dir, run)
    index = Path.join(folder, "index-#{System.unique_integer([:positive])}")
    # Another one after a restart too, as the agent's worktree outlives it.
    back = ["#{System.os_time(:microsecond)}" | Keyword.get(opts, :fetch, [])]
    script = @snap <> RunBack.record() <> @whole

    with :ok <- named(run),
         :ok <- LockedFolder.made(at.dir),
         :ok <- LockedFolder.made(folder),
         :ok <- copy_index(at, worktree, index, opts),
         {:ok, "whole " <> commit} <-
           step(at, folder, script, [worktree, index, @ref | back], opts) do
      {:ok, commit}
    else
      {:ok, "gone"} -> {:refused, :gone}
      other -> other
    end
  end

  @doc """
  Whether the host still has the snapshot `commit` of `run`. A fetch that failed does not say it: the way there may
  be cut. `:timeout` is required.
  """
  @spec there?(at, String.t(), String.t(), keyword) :: {:ok, boolean} | {:unknown, term}
  def there?(at, run, commit, opts) do
    with {:ok, p} <- Programs.take(at.programs, [:env, :sh, :git]) do
      args =
        Shell.git_env([]) ++ [p.sh, "-c", @there, "caf-run-tree", p.git, repo(at, run), commit]

      case Shell.run(at.programs.host, p.env, args, Keyword.take(opts, [:timeout])) do
        {:ok, %{status: 0}} -> {:ok, true}
        # The folder is not there, or git says that the commit is not.
        {:ok, %{status: status}} when status in [1, @no_folder] -> {:ok, false}
        other -> {:unknown, other}
      end
    end
  end

  @doc """
  Removes all that `run` has here. `:ok` too when there is nothing. The options are `snap/4`'s. A link in
  the folder's place is refused `{:bad, :folder}` and left as it is.
  """
  @spec remove(at, String.t(), keyword) :: :ok | {:refused, term} | {:unknown, term}
  def remove(at, run, opts) do
    folder = Path.join(at.dir, run)

    with :ok <- named(run),
         {:ok, %{type: :directory}} <- File.lstat(folder),
         {:ok, "gone"} <- step(at, folder, RunBack.clear() <> @remove, [folder], opts) do
      :ok
    else
      {:error, :enoent} -> :ok
      {:error, why} -> {:refused, {:folder, why}}
      {:ok, _not_a_folder} -> {:refused, {:bad, :folder}}
      other -> other
    end
  end

  @doc """
  Removes the folder of each run that is not in `runs`, as after a lost store. Only a folder directly in
  `dir` with a run's name is one: a link, a file and any other name stay. Answers the runs removed, and
  those that are `left`, each with why.
  """
  @spec sweep(at, [String.t()], keyword) ::
          {:ok, %{removed: [String.t()], left: [{String.t(), term}]}} | {:refused, term}
  def sweep(at, runs, opts) do
    case File.ls(at.dir) do
      {:ok, names} ->
        found = for name <- Enum.sort(names -- runs), folder?(at, name), do: name

        {removed, left} =
          found |> Enum.map(&{&1, remove(at, &1, opts)}) |> Enum.split_with(&(elem(&1, 1) == :ok))

        {:ok, %{removed: Enum.map(removed, &elem(&1, 0)), left: left}}

      {:error, :enoent} ->
        {:ok, %{removed: [], left: []}}

      {:error, why} ->
        {:refused, {:folder, why}}
    end
  end

  defp folder?(at, name),
    do: name =~ @run and match?({:ok, %{type: :directory}}, File.lstat(Path.join(at.dir, name)))

  defp named(run), do: if(run =~ @run, do: :ok, else: {:refused, {:bad, :run}})

  # Without the index each file would be read again. The copy keeps its time, read first: git takes a file
  # as unchanged only when the index is younger than it.
  defp copy_index(at, worktree, copy, opts) do
    args = ["-C", worktree, "rev-parse", "--path-format=absolute", "--git-path", "index"]

    with {:ok, p} <- Programs.take(at.programs, [:env, :git]),
         {:ok, %{status: 0, output: out}} <-
           Shell.run(
             at.programs.host,
             p.env,
             Shell.git_env() ++ [p.git | args],
             Keyword.take(opts, [:timeout])
           ),
         file = String.trim_trailing(out, "\n"),
         {:ok, %{mtime: time}} <- File.stat(file, time: :posix),
         :ok <- File.cp(file, copy),
         :ok <- File.touch(copy, time) do
      :ok
    else
      {:ok, %{output: out}} -> {:refused, {:git, "index", String.trim(out)}}
      {:error, why} -> {:refused, {:index, why}}
      other -> other
    end
  end

  # git looks for no repository above the first word, the worktree.
  defp step(at, folder, script, [worktree | _] = words, opts),
    do: LockedFolder.step(at.programs, folder, script, words, Path.dirname(worktree), opts)
end
