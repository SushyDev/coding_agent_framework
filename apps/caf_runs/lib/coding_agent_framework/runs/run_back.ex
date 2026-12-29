defmodule CodingAgentFramework.Runs.RunBack do
  @moduledoc """
  The files of `caf-run --fetch` that come back to the agent's worktree on another host (F-891, unit 10f;
  `model/tla/RunBack.tla`). `CodingAgentFramework.Jobs` brought them to the run's folder here.

  **What a path was** is kept with the run's snapshot (`CodingAgentFramework.Runs.RunTree`), in the file `back` of
  the run's folder there: nothing, a file by its hash and whether it can be run, or a link by its target. The
  snapshot's commit can't say it, since git may ignore the path.

  **`bring/4`** is one rsync and one step on that host. Each holds the lock of the run's folder, and does nothing
  once that folder is gone, so nothing comes after the run's end:

  1. The rsync writes to `<worktree>/.caf-fetch-<n>`, which `git status` does not show. One that was cut goes on
     where it was.
  2. The step takes one path after the other. It renames the file into place only if the path is still as it was.
     Else that path is a conflict, and the agent's file stays. A path that has the run's file already is done.

  Only files and links come back, and only to the worktree, as `CodingAgentFramework.Copies.fetch/5` has it on the
  instance's own host. A path that is a folder is refused, and so is one that a linked folder leads out, or that is on
  another file system or in a repository of its own. A file that the run did not leave changes nothing.

  Between the comparison and the rename of one file the agent can still write it, and that write is lost. The two
  are two programs of one `sh` apart.

      at = %{dir: "/srv/node/run-trees", programs: theirs, here: ours, out: "/srv/caf/parts/host-runs"}
      :done = RunBack.bring(at, "toolu_1", {"/srv/caf/folders/app-fix/1/tree", ["out.json"]}, timeout: 60_000)
  """

  alias CodingAgentFramework.{Host, Programs, Shell}
  alias CodingAgentFramework.Runs.LockedFolder

  @typedoc "As `RunTree`'s, with `here`, the programs of this machine, and `out`, a folder of this machine."
  @type at :: %{dir: String.t(), programs: Programs.t(), here: Programs.t(), out: String.t()}

  @run ~r/\A[A-Za-z0-9_-]{1,128}\z/
  # What the other side of the rsync says when the run's folder is gone. rsync hides its exit code.
  @gone "caf-run-back: gone"

  # `state p` says in `a` what is at the path p of the worktree. A link is hashed as git keeps it, by its target.
  @state ~S"""
  tab=$(printf '\t')
  state() {
    if [ -L "$w/$1" ]; then
      "$r" -f -- "$f/link"
      a=$(export GIT_INDEX_FILE="$f/link" GIT_OBJECT_DIRECTORY="$f/repo.git/objects"
        "$g" -C "$w" update-index --add -- "$1" && "$g" -C "$w" ls-files -s) || a=other
      a=${a%%"$tab"*}
    elif [ -f "$w/$1" ]; then
      a=$("$g" -C "$w" hash-object --no-filters -- "$1") || a=other
      [ "$a" = other ] || [ ! -x "$w/$1" ] || a="$a x"
    elif [ -e "$w/$1" ]; then a=other
    else a=absent; fi
  }
  """

  # The end of the run's snapshot. $4 is the folder's number, then come the paths.
  @doc false
  def record do
    @state <>
      ~S"""
      if [ "$#" -gt 4 ]; then
        n=$4; shift 4
        printf '%s\n%s\n' "$w" "$n" > "$f/back" || say "failed back"
        for p; do
          state "$p"
          printf '%s\t%s\n' "$a" "$p" >> "$f/back" || say "failed back"
        done
      fi
      """
  end

  # Before the run's folder is removed: what an rsync left. The name is checked, as a file says it.
  @doc false
  def clear do
    ~S"""
    if [ -e "$f/back" ]; then
      { IFS= read -r w; IFS= read -r n; } < "$f/back" || say "failed back"
      case $n in ''|*[!0-9]*) ;; *) "$r" -rf -- "$w/.caf-fetch-$n" >&2 || say "failed remove" ;; esac
    fi
    """
  end

  @receive ~S"""
  k=$1 f=$2 s=$3 h=$4 x=$5; shift 5
  [ -e "$f/lock" ] || { echo 'caf-run-back: gone' >&2; exit 1; }
  exec "$k" -E 75 -w "$s" "$f/lock" "$h" -c "$x" caf-run-back "$f" "$@"
  """
  # `whole` is the last write, and only after an rsync that was not cut. It goes first, as a cut one may leave a part
  # under a file's own name.
  @received ~S"""
  f=$1 m=$2 r=$3 c=$4; shift 4
  [ -e "$f/back" ] || { echo 'caf-run-back: gone' >&2; exit 1; }
  { IFS= read -r w; IFS= read -r n; } < "$f/back" || exit 1
  b=$w/.caf-fetch-$n
  "$m" -p "$b/files" && printf '*\n' > "$b/.gitignore" && cd "$b/files" && "$r" -f -- "$b/whole" || exit 1
  "$c" "$@" || exit
  : > "$b/whole"
  """

  @place ~S"""
  m=$1 v=$2
  [ -e "$f/back" ] || say gone
  { IFS= read -r w; IFS= read -r n; } < "$f/back" || say "failed back"
  d=.caf-fetch-$n b=$w/.caf-fetch-$n/files c=
  [ -e "$w/$d/whole" ] || say again
  root=$(cd -P -- "$w" && pwd -P) || say "failed folder"
  # The worktree that git finds from a folder. git does not look past the end of a file system, so the same answer as
  # from the worktree's top means the same file system. On another one `mv` would copy.
  top() { "$g" -C "$1" rev-parse --show-toplevel; }
  t=$(top "$w") || say "failed top"
  # The last folder on the way that is there, with its links followed.
  inside() {
    l=$w p=$1
    while :; do
      case $p in */*) ;; *) break ;; esac
      if [ ! -e "$l/${p%%/*}" ]; then
        [ ! -L "$l/${p%%/*}" ] || return 1
        break
      fi
      l=$l/${p%%/*} p=${p#*/}
    done
    l=$(cd -P -- "$l" && pwd -P) || return 1
    case $l/ in "$root"/*) ;; *) return 1 ;; esac
  }
  { read -r _; read -r _
    while IFS= read -r line; do
      was=${line%%"$tab"*} path=${line#*"$tab"}
      [ -e "$b/$path" ] || [ -L "$b/$path" ] || continue
      if [ -d "$b/$path" ] && [ ! -L "$b/$path" ]; then say "unfit folder"; fi
      inside "$path" || say "unfit link"
      state "$path"; now=$a
      state "$d/files/$path"
      [ "$a" != other ] || say "failed state"
      [ "$now" != "$a" ] || continue
      if [ "$now" != "$was" ] || [ "$now" = other ]; then c=1; continue; fi
      to=$w/$path
      "$m" -p -- "${to%/*}" >&2 || say "failed folder"
      [ "$(top "${to%/*}")" = "$t" ] || say "unfit mount"
      # `mv` would go into the folder that a link names. Any other link it replaces at once.
      if [ -L "$to" ] && [ -d "$to" ]; then "$r" -f -- "$to" || say "failed remove"; fi
      "$v" -f -- "$b/$path" "$to" >&2 || say "failed rename"
    done; } < "$f/back"
  "$r" -rf -- "$w/$d" >&2 || say "failed remove"
  [ -z "$c" ] || say conflict
  say done
  """

  @doc """
  Brings `paths` from the folder `from` here into the worktree of `run`. `:timeout`, in ms, is required and bounds
  each of the two commands; `:lock_wait`, half of it by default, is how long each waits for another step.

  Answers `:done`; `:conflict`, when at least one path was the agent's own by now, and the others came;
  `{:refused, why}`, which stays so; or `{:unknown, why}`: the same call goes on.
  """
  @spec bring(at, String.t(), {String.t(), [String.t()]}, keyword) ::
          :done | :conflict | {:refused, term} | {:unknown, term}
  def bring(at, run, {from, paths}, opts) do
    left = Enum.filter(paths, &match?({:ok, _}, File.lstat(Path.join(from, &1))))

    cond do
      not (run =~ @run) -> {:refused, {:bad, :run}}
      # Else every path would read as one that the run did not leave.
      not File.dir?(from) -> {:refused, {:no_folder, from}}
      left == [] -> :done
      true -> with :ok <- send_there(at, run, from, left, opts), do: place(at, run, opts)
    end
  end

  defp send_there(at, run, from, paths, opts) do
    list = Path.join(at.out, "back-#{System.unique_integer([:positive])}")

    with {:ok, p} <- Programs.take(at.programs, [:sh, :flock, :mkdir, :rm, :rsync]),
         {:ok, here} <- Programs.take(at.here, [:rsync, :sh]),
         :ok <- File.mkdir_p(at.out),
         :ok <- File.write(list, Enum.join(paths, <<0>>)) do
      secs = :erlang.float_to_binary(lock_wait(opts) / 1000, decimals: 3)
      words = [p.flock, Path.join(at.dir, run), secs, p.sh, @received, p.mkdir, p.rm, p.rsync]
      side = Shell.remote_line(at.programs.host, [p.sh, "-c", @receive, "caf-run-back" | words])
      {shell, to} = reach(at.programs.host, here.sh)

      args =
        ["-lpt", "--partial", "--files-from=" <> list, "--from0", "-e", shell] ++
          ["--rsync-path=" <> side, from <> "/", to <> ":./"]

      sent = Shell.run(at.here.host, here.rsync, args, Keyword.take(opts, [:timeout]))
      File.rm(list)

      case sent do
        {:ok, %{status: 0}} ->
          :ok

        {:ok, %{output: out}} ->
          if out =~ @gone, do: {:refused, :gone}, else: {:unknown, {:rsync, out}}

        cut ->
          {:unknown, {:rsync, cut}}
      end
    else
      {:error, why} -> {:unknown, {:out, why}}
      refused -> refused
    end
  end

  # rsync splits `-e` on whitespace and honors quotes. For this machine a `sh` stands in for ssh.
  defp reach(%Host{reach: :local}, sh),
    do: {quoted([sh, "-c", ~s(shift; exec "$0" -c "$*"), sh]), "localhost"}

  defp reach(%Host{reach: {:ssh, ssh, dest}} = host, _sh),
    do: {quoted([ssh | Host.ssh_options(host)] ++ ["-o", "BatchMode=yes"]), dest}

  defp quoted(words), do: Enum.map_join(words, " ", &Shell.shell_quote/1)

  defp place(at, run, opts) do
    folder = Path.join(at.dir, run)

    with {:ok, p} <- Programs.take(at.programs, [:mkdir, :mv]) do
      words = [p.mkdir, p.mv]

      case LockedFolder.step(at.programs, folder, @state <> @place, words, at.dir, opts) do
        {:ok, "done"} -> :done
        {:ok, "conflict"} -> :conflict
        {:ok, "gone"} -> {:refused, :gone}
        {:ok, "unfit " <> why} -> {:refused, {:unfit, why}}
        other -> {:unknown, {:place, other}}
      end
    end
  end

  defp lock_wait(opts),
    do: Keyword.get_lazy(opts, :lock_wait, fn -> div(Keyword.fetch!(opts, :timeout), 2) end)
end
