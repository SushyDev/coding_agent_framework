defmodule CodingAgentFramework.Runs.RunFolder do
  @moduledoc """
  Where the instance keeps the tree of a heavy run that goes to another host (F-891, unit 10d;
  `model/tla/RunFolder.tla`): numbered folders of the run's agent. `CodingAgentFramework.Runs.RunTree` made
  the commit on the agent's host. `CodingAgentFramework.Runs.HostRuns.take_folder/2` gives a run its number.

  | In `<dir>/<agent>/<number>/` | What |
  |---|---|
  | `lock` | Held by each step here. A step can outlive the instance that began it |
  | `tree` | The tree, a repository of its own that reads the project's through git's alternates |
  | `mark` | The run and commit whose tree is whole, then the step that said so. It is the last write |

  **The tree is as the agent has it.** Its `HEAD` is the commit that the agent's branch was at, and what was not
  committed is changed or untracked there. What the agent had staged is not staged. The project's repository gets
  no object and no ref.

  A folder that is whole for another run is changed to the new tree, so only what differs is fetched and
  written. One without a mark is made afresh. Nothing in it but the run's tree is kept.

      at = %{dir: "/srv/caf/parts/run-folders", repo: "/srv/app", programs: programs}
      run = %{agent: "app-fix", folder: 1, key: "mac toolu_1", commit: commit}
      from = %{url: "mac:/srv/node/run-trees/toolu_1/repo.git", upload_pack: "git-upload-pack", env: []}
      {:ok, worktree} = RunFolder.fill(at, run, from, timeout: 60_000)
  """

  alias CodingAgentFramework.Runs.LockedFolder

  @typedoc """
  `dir`: the folder of all agents' folders, on this machine, which nothing else writes in. `repo`: the project's
  repository here, which only `fill/4` reads.
  """
  @type at :: %{
          required(:dir) => String.t(),
          required(:programs) => CodingAgentFramework.Programs.t(),
          optional(:repo) => String.t()
        }
  @type run :: %{agent: String.t(), folder: pos_integer, key: String.t(), commit: String.t()}
  @typedoc "Where the commit is: git's address of the repository, its other half there, and git's variables."
  @type from :: %{url: String.t(), upload_pack: String.t(), env: [{String.t(), String.t()}]}

  # As `Runs` takes an agent's name.
  @agent ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/
  @number ~r/\A[1-9][0-9]{0,8}\z/
  @commit ~r/\A[0-9a-f]{40,64}\z/

  # The mark goes first, so a folder that is cut from here on is taken for no run's.
  @fill ~S"""
  c=$1 k=$2 n=$3 s=$4 u=$5 p=$6 t=$f/tree x=
  T() { "$g" -C "$t" "$@"; }
  mark() { printf '%s\n%s\n' "$k" "$n" > "$f/mark" || say "failed mark"; say whole; }
  [ -e "$f/mark" ] && { IFS= read -r x < "$f/mark" || x=; }
  [ "$x" = "$k" ] && mark
  "$r" -f -- "$f/mark" || say "failed remove"
  [ -n "$x" ] || "$r" -rf -- "$t" || say "failed remove"
  o=$("$g" -C "$s" rev-parse --path-format=absolute --git-path objects) || say "failed objects"
  "$g" init -q --template= "$t" >&2 || say "failed init"
  printf '%s\n' "$o" > "$t/.git/objects/info/alternates" || say "failed alternates"
  T fetch --quiet --no-tags --no-write-fetch-head --no-recurse-submodules --no-auto-maintenance \
    "--upload-pack=$p" "$u" "+$c:refs/caf/run" >&2 || say "failed fetch"
  h=$(T rev-parse -q --verify "$c^1^{commit}") || say "failed parent"
  T read-tree --reset -u "$c" >&2 || say "failed tree"
  T clean -ffdxq >&2 || say "failed clean"
  T update-ref --no-deref HEAD "$h" >&2 || say "failed head"
  T reset -q >&2 || say "failed index"
  mark
  """
  # The rows were read after the mark. With another mark now, a step has been here since.
  @remove ~S"""
  x=
  [ -e "$f/mark" ] && x=$(while IFS= read -r l; do printf '%s\n' "$l"; done < "$f/mark")
  [ "$x" = "$1" ] || say changed
  "$r" -f -- "$f/mark" && "$r" -rf -- "$f" >&2 || say "failed remove"
  say gone
  """

  @doc """
  Brings `run.commit` and makes the run's folder its tree, or finds it whole. Answers the worktree.

  Options: `:timeout` (required), in ms, bounds it. `:lock_wait`, in ms, is how long it waits for another step
  in the folder, half the timeout by default; past it the answer is `{:refused, :busy}`. After any refusal and
  any `:unknown` the same call goes on. `{:refused, :gone}`: a removal was there first, so ask again.
  """
  @spec fill(at, run, from, keyword) :: {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def fill(at, run, from, opts) do
    folder = Path.join([at.dir, run.agent, "#{run.folder}"])
    # Another one at each step, also after a restart: `remove/4` compares it.
    said = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    words = [run.commit, "#{run.key} #{run.commit}", said, at.repo, from.url, from.upload_pack]

    with :ok <- good(run),
         :ok <- LockedFolder.made(at.dir),
         :ok <- LockedFolder.made(Path.dirname(folder)),
         :ok <- LockedFolder.made(folder),
         {:ok, "whole"} <-
           LockedFolder.step(at.programs, folder, @fill, words, folder, opts, from.env) do
      {:ok, worktree(at, run.agent, run.folder)}
    else
      {:ok, "gone"} -> {:refused, :gone}
      other -> other
    end
  end

  @doc "The worktree of the run's folder, as `fill/4` answers it."
  @spec worktree(at, String.t(), pos_integer) :: String.t()
  def worktree(at, agent, folder), do: Path.join([at.dir, agent, "#{folder}", "tree"])

  defp good(run) do
    cond do
      not (run.agent =~ @agent) -> {:refused, {:bad, :agent}}
      not ("#{run.folder}" =~ @number) -> {:refused, {:bad, :folder}}
      not (run.commit =~ @commit) -> {:refused, {:bad, :commit}}
      run.key =~ ~r/[\r\n]/ -> {:refused, {:bad, :key}}
      true -> :ok
    end
  end

  @doc """
  Removes each folder that is `free?.(agent, number)`: its agent is gone, and no open run holds it. It looks at
  the folders that are there, so also after a lost store. Only an answer `true` removes. A run that took the
  folder after `free?` was asked keeps it (`LateRemoval`), and it is then in neither list.

  Only a folder at `<dir>/<agent>/<number>` is one: a link, a file and any other name stay. The options are
  `fill/4`'s, for each folder. Answers those removed, and those that are `left`, each with why.
  """
  @spec sweep(at, (String.t(), pos_integer -> boolean), keyword) ::
          {:ok, %{removed: [folder], left: [{folder, term}]}} | {:refused, term}
        when folder: {String.t(), pos_integer}
  def sweep(at, free?, opts) do
    with {:ok, agents} <- folders(at.dir, @agent) do
      found =
        for agent <- agents,
            {:ok, numbers} <- [folders(Path.join(at.dir, agent), @number)],
            number <- numbers,
            do: {agent, String.to_integer(number)}

      gone = for one <- found, answer = remove(at, one, free?, opts), do: {one, answer}
      # An agent's own folder goes with its last one. It is refused while one is there.
      for agent <- agents, do: File.rmdir(Path.join(at.dir, agent))

      {:ok,
       %{
         removed: for({one, :ok} <- gone, do: one),
         left: for({one, why} <- gone, why not in [:ok, :held], do: {one, why})
       }}
    end
  end

  defp remove(at, {agent, number}, free?, opts) do
    folder = Path.join([at.dir, agent, "#{number}"])

    # In this order: a run that comes between the two reads has another mark.
    with {:ok, mark} <- mark(folder),
         {true, _} <- {free?.(agent, number) == true, :free},
         {:ok, "gone"} <-
           LockedFolder.step(at.programs, folder, @remove, [mark], folder, opts) do
      :ok
    else
      {false, _} -> :held
      {:ok, "changed"} -> :held
      other -> other
    end
  end

  defp mark(folder) do
    case File.read(Path.join(folder, "mark")) do
      {:ok, text} -> {:ok, String.trim_trailing(text, "\n")}
      {:error, :enoent} -> {:ok, ""}
      {:error, why} -> {:refused, {:folder, why}}
    end
  end

  defp folders(dir, shape) do
    folder? = &match?({:ok, %{type: :directory}}, File.lstat(Path.join(dir, &1)))

    case File.ls(dir) do
      {:ok, names} ->
        {:ok, for(name <- Enum.sort(names), name =~ shape, folder?.(name), do: name)}

      {:error, :enoent} ->
        {:ok, []}

      {:error, why} ->
        {:refused, {:folder, why}}
    end
  end
end
