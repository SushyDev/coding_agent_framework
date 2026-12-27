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

  So the worktree's repository gets no object and no ref, its index is not written, and nothing is left
  once the folder is gone. Another host fetches the commit from `repo.git/1`.

  A whole snapshot is never made again: the run is the tree as it was when the agent asked. The caller
  writes the run's row before `snap/4`, forgets it after `remove/3`, and calls `sweep/3` at its start.

      at = %{dir: "/srv/node/run-trees", programs: programs}
      {:ok, commit} = RunTree.snap(at, "toolu_1", "/srv/ws/app-fix", timeout: 30_000)
      :ok = RunTree.remove(at, "toolu_1", timeout: 30_000)
  """

  alias CodingAgentFramework.{Programs, Shell}

  @typedoc "`dir`: the folder of all runs' trees, on this machine, which nothing else writes in."
  @type at :: %{dir: String.t(), programs: Programs.t()}

  # As `Runs.Plug` takes a run's id.
  @run ~r/\A[A-Za-z0-9_-]{1,128}\z/
  @ref "refs/caf/run"
  # Its answer is the last line that starts so; what git printed comes before it.
  @mark "caf-run-tree "

  # A step that waited may find that the folder went meanwhile: its lock is then no longer there.
  @locked ~S"""
  k=$1 f=$2 w=$3 s=$4 x=$5; shift 4
  "$k" -E 75 -w "$w" "$f/lock" "$s" -c "$x" "$@"; s=$?
  [ "$s" = 75 ] && echo "caf-run-tree busy"
  exit "$s"
  """
  @common ~S"""
  f=$1 g=$2 r=$3 w=$4 i=$5 ref=$6 d=$f/repo.git
  say() { printf '\ncaf-run-tree %s\n' "$1"; exit 0; }
  [ -e "$f/lock" ] || say gone
  """
  # The exclude is a fetch's temporary folder, which `Copies` leaves out too.
  @snap ~S"""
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
  G update-ref "$ref" "$c" >&2 || say "failed ref"
  say "whole $c"
  """
  @remove ~S"""
  "$r" -rf -- "$f" >&2 || say "failed remove"
  say gone
  """

  @doc "The repository of a run's snapshot, from which another host fetches its commit."
  @spec repo(at, String.t()) :: String.t()
  def repo(at, run), do: Path.join([at.dir, run, "repo.git"])

  @doc """
  Makes the snapshot of `worktree` for `run`, or finds the whole one, and answers its commit.

  Options: `:timeout` (required), in ms, bounds each command. `:lock_wait`, in ms, is how long it waits for
  another step of the run, half the timeout by default; past it the answer is `{:refused, :busy}`. A
  `{:refused, {:git, step, text}}` left no whole snapshot. After an `:unknown` the same call says how it is.
  """
  @spec snap(at, String.t(), String.t(), keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def snap(at, run, worktree, opts) do
    folder = Path.join(at.dir, run)
    index = Path.join(folder, "index-#{System.unique_integer([:positive])}")

    with :ok <- named(run),
         :ok <- made(at.dir),
         :ok <- made(folder),
         :ok <- copy_index(at, worktree, index, opts),
         {:ok, "whole " <> commit} <- step(at, folder, @snap, [worktree, index], opts) do
      {:ok, commit}
    else
      {:ok, "gone"} -> {:refused, :gone}
      other -> other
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
         {:ok, "gone"} <- step(at, folder, @remove, ["", ""], opts) do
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

  # Another user of the host reads nothing here: the tree may hold what git does not ignore.
  defp made(dir) do
    with {:error, :eexist} <- File.mkdir(dir),
         {:ok, %{type: :directory}} <- File.lstat(dir) do
      :ok
    else
      :ok -> with {:error, why} <- File.chmod(dir, 0o700), do: {:refused, {:folder, why}}
      {:error, why} -> {:refused, {:folder, why}}
      {:ok, _not_a_folder} -> {:refused, {:bad, :folder}}
    end
  end

  # Without the index each file would be read again. The copy keeps its time, read first: git takes a file
  # as unchanged only when the index is younger than it.
  defp copy_index(at, worktree, copy, opts) do
    args = ["-C", worktree, "rev-parse", "--path-format=absolute", "--git-path", "index"]

    with {:ok, p} <- Programs.take(at.programs, [:env, :git]),
         {:ok, %{status: 0, output: out}} <-
           Shell.run(at.programs.host, p.env, Shell.git_env() ++ [p.git | args], bound(opts)),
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

  # git never looks above the worktree for a repository, so one that lost its `.git` is no part of another.
  defp step(at, folder, script, words, opts) do
    wait = Keyword.get_lazy(opts, :lock_wait, fn -> div(Keyword.fetch!(opts, :timeout), 2) end)
    secs = :erlang.float_to_binary(wait / 1000, decimals: 3)

    with {:ok, p} <- Programs.take(at.programs, [:env, :sh, :git, :flock, :rm]) do
      env = Shell.git_env([{"GIT_CEILING_DIRECTORIES", Path.dirname(hd(words))}])
      locked = [p.sh, "-c", @locked, "caf-run-tree", p.flock, folder, secs, p.sh]
      args = [@common <> script, "caf-run-tree", folder, p.git, p.rm] ++ words ++ [@ref]
      at.programs.host |> Shell.run(p.env, env ++ locked ++ args, bound(opts)) |> answer()
    end
  end

  defp bound(opts), do: Keyword.take(opts, [:timeout])

  # A step's own word ends its output. Without it the step may have done anything, or nothing.
  defp answer({:ok, %{status: status, output: out}}) do
    case Regex.run(~r/\A(.*)^#{@mark}([^\n]+)\n?\z/ms, out) do
      [_, _, "busy"] -> {:refused, :busy}
      [_, text, "failed " <> step] -> {:refused, {:git, step, String.trim(text)}}
      [_, _, word] -> {:ok, word}
      nil -> {:unknown, {:no_answer, status, out}}
    end
  end

  defp answer(other), do: other
end
