defmodule CodingAgentFramework.Sessions.Tree do
  @moduledoc """
  How a start makes its worktree, and takes it back when it was not finished (F-901,
  `model/tla/StartTree.tla`). `Sessions` calls it in the start's task; it starts no process of
  its own. `Sessions.Worktree` holds what is pure.

  `add/4` marks the start in the checkout, makes the directory with `git worktree add
  --no-checkout`, fills it with `git reset --hard` under a bound of its own, runs the
  repository's `post-checkout` hook with the arguments git gives it after an add, and removes the
  mark. So a tree with a mark is not finished, and holds no one's work. The mark is a ref:

      refs/caf/adds/<name>-<hash of the path>/made/<branch>    the start made the branch
      refs/caf/adds/<name>-<hash of the path>/found/<branch>   the branch was there before

  It is written in one step of git with the branch it speaks of, and holds the commit the branch
  then stood on.

  An add that fails or passes its bound is taken back, by the same steps `recover/3` runs for a
  mark that an earlier start left:

    * a git that passed its bound is gone first, its whole process group;
    * the directory is renamed to `<worktrees>/.taking-back/<name>-<unique>`, and only when its
      `.git` file is this checkout's, for this path and this branch. An empty one is removed. It is
      never deleted file by file at its path: a deletion that is cut after the `.git` file went
      leaves a directory nobody can tell from a person's;
    * git's record of the path goes;
    * the mark goes, with the branch when the start made it and it still stands on its commit.

  The answer to a start does not wait for the renamed files: `clear/2` deletes them later.
  What could not be taken back is named, and the mark stays, so the next start tries again:

      {:refused, {:worktree, {:add, {:timeout, 300_000}}}}
      {:refused, {:worktree, {:add, {:timeout, 300_000}, left: [git: 4242, path: path, branch: b]}}}
  """

  alias CodingAgentFramework.Sessions.Worktree
  alias CodingAgentFramework.Shell

  @git 10_000
  # F-901: five times the slowest checkout of 20,000 files measured, four at once at nice 19 on
  # a host at 13 times its cores' load (60 s).
  @checkout 300_000
  # How long the end of a killed git's group is awaited.
  @gone 5_000
  # The deletion of what was renamed away. No answer waits for it.
  @clear 300_000
  # The short git commands of the longest start: the mark's read, the list, the path's check, the
  # branch's, the base's, the mark, the add and the mark's end, and twice a taking back of five.
  @steps 18

  # $1 the path, $2 where it is renamed to, $3 that one's folder, $4 the branch, $5 the
  # repository, $6.. git, mv, mkdir and rm. Exits 3 for a directory that is not this start's.
  @aside ~S"""
  p=$1 to=$2 dir=$3 b=$4 repo=$5 git=$6 mv=$7 mkdir=$8 rm=$9
  [ -e "$p" ] || [ -L "$p" ] || exit 0
  [ -d "$p" ] && [ ! -L "$p" ] || exit 3
  "$rm" -d -- "$p" 2>/dev/null && exit 0
  [ -f "$p/.git" ] || exit 3
  common() { "$git" -C "$1" rev-parse --path-format=absolute --git-common-dir; }
  [ "$(common "$p")" = "$(common "$repo")" ] || exit 3
  [ "$("$git" -C "$p" rev-parse --show-toplevel)" = "$p" ] || exit 3
  [ "$("$git" -C "$p" symbolic-ref -q HEAD)" = "refs/heads/$b" ] || exit 3
  "$mkdir" -p -- "$dir" && "$mv" -- "$p" "$to"
  """
  # The lines after git, one a line, are one transaction.
  @refs ~S"""
  git=$1 repo=$2; shift 2
  { echo start; printf '%s\n' "$@"; echo commit; } | "$git" -C "$repo" update-ref --stdin
  """
  # A group's end has no event to wait on. `Shell` ends the loop at its bound.
  @group ~S(while kill -s 0 -- "-$1" 2>/dev/null; do "$2" 0.1 || exit 1; done)
  @clearing ~S"""
  dir=$1 rm=$2
  [ -d "$dir" ] || exit 0
  s=0
  for e in "$dir"/*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    "$rm" -rf -- "$e" || s=1
  done
  exit "$s"
  """

  @typedoc """
  What the commands run with: the host, its `env`, `sh` and `git`, `tools` (`mv`, `mkdir`, `rm` and
  `sleep`, from `Programs.take/2`) and the host's `Shell.Reaper`.
  """
  @type run :: map
  @type tree :: %{path: String.t(), branch: String.t(), aside: String.t()}

  @doc """
  The most a start's worktree takes before its setup, in ms: every git command at its bound, an
  earlier start's tree taken back first, and this one's after. `fetch` is the bound of the fetch
  before a new branch.

      iex> CodingAgentFramework.Sessions.Tree.bound(60_000)
      576_500
  """
  @spec bound(pos_integer) :: pos_integer
  def bound(fetch), do: @steps * Shell.bound(@git) + Shell.bound(fetch) + ends(@checkout)

  defp ends(timeout), do: Shell.bound(timeout) + Shell.bound(@gone)

  @doc """
  The ref a start of the tree at `path` marks itself with, without its last parts.

      iex> CodingAgentFramework.Sessions.Tree.mark("/srv/caf/worktrees/app/fix")
      "refs/caf/adds/fix-770ada3a8efe"
  """
  @spec mark(String.t()) :: String.t()
  def mark(path) do
    hash = :crypto.hash(:sha256, path) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    "refs/caf/adds/#{Path.basename(path)}-#{hash}"
  end

  @doc "Where the trees taken back under the worktrees' `root` wait for their deletion."
  @spec aside(String.t()) :: String.t()
  def aside(root), do: Path.join(root, ".taking-back")

  @doc """
  Takes back what an earlier start of this path left unfinished: `:ok` once nothing of it is
  left, or when there was nothing. A branch of its own that has moved stays, and is an existing
  branch from then on.
  """
  @spec recover(run, map, tree) :: :ok | {:refused, term} | {:unknown, term}
  def recover(run, project, tree) do
    prefix = mark(tree.path)
    format = "--format=%(objectname) %(refname)"

    with {:ok, out} <- git(run, project, ["for-each-ref", format, prefix]) do
      out
      |> String.split("\n", trim: true)
      |> Enum.reduce_while(:ok, fn line, :ok ->
        [base, ref] = String.split(line, " ", parts: 2)

        [kind, branch] =
          ref |> String.replace_prefix(prefix <> "/", "") |> String.split("/", parts: 2)

        case take_back(run, project, %{tree | branch: branch}, {kind, base, ref}) do
          left when left == [] or left == [branch: branch] -> {:cont, :ok}
          left -> {:halt, {:refused, {:worktree, {:half_made, left: left}}}}
        end
      end)
    end
  end

  @doc """
  Adds the worktree at a free path, on its branch, made from the project's trunk when it is not
  there: the mark, the directory, the checkout, the mark's end. The path was read as listed
  nowhere; anything at it, an empty directory too, refuses the start before a step is made.
  `checkout:` is the checkout's bound in ms, 300 s by default, which `bound/1` counts.
  """
  @spec add(run, map, tree, boolean, keyword) :: :ok | {:refused, term} | {:unknown, term}
  def add(run, project, %{path: path, branch: branch} = tree, exists?, opts \\ []) do
    bound = Keyword.get(opts, :checkout, @checkout)
    from = if exists?, do: "refs/heads/" <> branch, else: Worktree.base(project)
    kind = if exists?, do: "found", else: "made"
    ref = Path.join([mark(path), kind, branch])

    with {:ok, out} <- git(run, project, ["rev-parse", "--verify", from <> "^{commit}"]),
         base = String.trim(out),
         new = if(exists?, do: [], else: ["create refs/heads/#{branch} #{base}"]),
         :ok <- refs(run, project, ["create #{ref} #{base}" | new]) do
      with :ok <- step(run, Worktree.git(project, {:add, path, branch}), @git),
           :ok <- checkout(run, path, base, bound),
           :ok <- refs(run, project, ["delete #{ref} #{base}"]) |> why() do
        :ok
      else
        {:running, why, pgid} ->
          own = if exists?, do: [], else: [branch: branch]
          {:refused, {:worktree, {:add, why, left: [git: pgid, path: path] ++ own}}}

        {:failed, why} ->
          case take_back(run, project, tree, {kind, base, ref}) do
            [] -> {:refused, {:worktree, {:add, why}}}
            left -> {:refused, {:worktree, {:add, why, left: left}}}
          end
      end
    end
  end

  defp why(:ok), do: :ok
  defp why({_, why}), do: {:failed, why}

  # A hook that fails does not refuse the start, as git keeps a tree whose hook failed. The hook
  # has what is left of the checkout's bound.
  defp checkout(run, path, head, bound) do
    deadline = now() + bound
    null = String.duplicate("0", byte_size(head))
    hook = ["-C", path, "hook", "run", "--ignore-missing", "post-checkout", "--", null, head, "1"]

    with :ok <- step(run, ["-C", path, "reset", "--quiet", "--hard"], bound) do
      case step(run, hook, max(deadline - now(), 1)) do
        {:failed, {:git, _, _, _}} -> :ok
        other -> other
      end
    end
  end

  # A git that may pass its bound: its group is killed then, and nothing is removed until it is
  # gone. `{:running, why, pgid}` when it did not go in time.
  defp step(run, args, timeout) do
    case Shell.start(run.host, run.env, ["-i", run.git | args], reaper: run.reaper) do
      {:ok, started} ->
        case Shell.finish(started, timeout, :kill) do
          {:ok, %{status: 0}} ->
            :ok

          {:ok, %{status: status, output: out}} ->
            {:failed, {:git, name(args), status, tail(out)}}

          {:ok, _killed} ->
            if gone?(run, started.pgid),
              do: {:failed, {:timeout, timeout}},
              else: {:running, {:timeout, timeout}, started.pgid}
        end

      {:refused, why} ->
        {:failed, why}
    end
  end

  defp gone?(_run, nil), do: false

  defp gone?(run, pgid) do
    args = [run.sh, "-c", @group, "sh", Integer.to_string(pgid), run.tools.sleep]
    match?({:ok, %{status: 0}}, shell(run, args, @gone))
  end

  # TakeTree, Forget and TakeRefs: answers what is left, by its kind; [] is all taken back. The
  # first step that fails is the last, so the mark stands until all before it is gone.
  defp take_back(run, project, %{path: path, branch: branch} = tree, {kind, base, ref}) do
    own = if kind == "made", do: [branch: branch], else: []

    with {:tree, moved} when moved in [:gone, :theirs] <- {:tree, move(run, project, tree)},
         {:list, {:ok, list}} <- {:list, git(run, project, ["worktree" | list()])},
         listed? = Worktree.listed(list, path) != :absent,
         {:tree, true} <- {:tree, moved == :gone or not listed?},
         {:record, true} <- {:record, not listed? or forgotten?(run, project, path)},
         {:list, {:ok, at}} <- {:list, at(run, project, branch)} do
      free? = Worktree.branch_free(list, path, branch) == :ok
      ours? = kind == "made" and at == base and free?
      delete = if ours?, do: ["delete refs/heads/#{branch} #{base}"], else: []

      case refs(run, project, delete ++ ["delete #{ref} #{base}"]) do
        :ok when kind == "made" and at != nil and not ours? -> own
        :ok -> []
        _ -> own ++ [mark: ref]
      end
    else
      {:tree, _} -> [path: path] ++ own
      {:record, _} -> [record: path] ++ own
      {:list, _} -> own ++ [mark: ref]
    end
  end

  defp list, do: ["list", "--porcelain", "-z"]

  defp move(run, project, %{path: path, branch: branch, aside: aside}) do
    to = Path.join(aside, "#{Path.basename(path)}-#{System.os_time()}")
    t = run.tools
    args = [path, to, aside, branch, project.repo, run.git, t.mv, t.mkdir, t.rm]

    case shell(run, [run.sh, "-c", @aside, "sh" | args], @git) do
      {:ok, %{status: 0}} -> :gone
      {:ok, %{status: 3}} -> :theirs
      _ -> :failed
    end
  end

  # Twice forced: git locks a tree while it makes it, and an add that was cut leaves the lock.
  # Never `prune`, which drops the records of other trees too.
  defp forgotten?(run, project, path) do
    args = ["worktree", "remove", "--force", "--force", "--", path]
    match?({:ok, _}, git(run, project, args))
  end

  # The commit the branch is at, nil when it is not there.
  defp at(run, project, branch) do
    ref = "refs/heads/" <> branch

    with {:ok, out} <- git(run, project, ["for-each-ref", "--format=%(objectname)", ref]),
         do: {:ok, if(out == "", do: nil, else: String.trim(out))}
  end

  defp refs(run, project, lines) do
    case shell(run, [run.sh, "-c", @refs, "sh", run.git, project.repo | lines], @git) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{status: s, output: out}} -> {:refused, {:git, :update_ref, s, tail(out)}}
      other -> other
    end
  end

  @doc """
  Deletes the trees taken back, at `aside/1` of the worktrees' root. What is there is the
  framework's by its place. One that is cut or fails goes on at the next call.
  """
  @spec clear(run, String.t()) :: :ok | {:refused, term} | {:unknown, term}
  def clear(run, aside) do
    case shell(run, [run.sh, "-c", @clearing, "sh", aside, run.tools.rm], @clear) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{status: s, output: out}} -> {:refused, {:rm, s, tail(out)}}
      other -> other
    end
  end

  defp git(run, project, args) do
    case shell(run, [run.git, "-C", project.repo | args], @git) do
      {:ok, %{status: 0, output: out}} -> {:ok, out}
      {:ok, %{status: s, output: o}} -> {:refused, {:git, name(args), s, tail(o)}}
      other -> other
    end
  end

  # git's command, as the refusals name it.
  defp name(["-C", _ | args]), do: name(args)
  defp name(["worktree", "add" | _]), do: :add
  defp name(["worktree", "remove" | _]), do: :remove
  defp name(["worktree", "list" | _]), do: :list
  defp name(["reset" | _]), do: :checkout
  defp name([name | _]), do: name

  defp tail(out), do: String.slice(out, -min(String.length(out), 200), 200)

  defp shell(run, args, timeout),
    do: Shell.run(run.host, run.env, ["-i" | args], timeout: timeout, reaper: run.reaper)

  defp now, do: System.monotonic_time(:millisecond)
end
