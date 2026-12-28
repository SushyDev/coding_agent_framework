defmodule CodingAgentFramework.HostGit do
  @moduledoc """
  A branch's work between this machine and another host (F-891, `model/tla/HostGit.tla`). An agent
  on a host works in a worktree of that host's own checkout. The host has no login to the git
  forge: this machine pushes to it, over ssh, the commit a start begins at, and fetches what the
  agent committed.

  This module runs git and starts no process. `CodingAgentFramework.HostGit.Starts` holds the rows
  that say which start holds a branch. A call here takes such a row and answers what git did, and
  the caller writes the answer into the rows.

  `at` says where: `local`, this machine's `Programs`; `host`, the host's; `dir`, the framework's
  folder on the host; and `project`, a map with the `name`, the `repo` here, its `trunk`, and the
  `remote` whose trunk is meant, or nil for the local branch.

  | On the host | What it is |
  |---|---|
  | `<dir>/checkouts/<project>.git` | The checkout: bare, so no tree of its own holds a branch. It names no remote |
  | `<dir>/checkouts/<project>.lock` | Held by each step that makes or removes something |
  | `<dir>/worktrees/<project>/<agent>` | An agent's worktree |
  | `refs/caf/starts/<start>/base` | The commit the start begins at, pushed under a name of its own |
  | `refs/caf/starts/<start>/branch` | The branch is this start's. Made and deleted in one step of git with the branch |
  | `refs/caf/starts/<start>/made` | Its worktree is whole, so an agent may have worked in it |
  | `refs/caf/starts/<start>/setting` | The project's setup began in that worktree at this commit, and is not done. No agent worked there |
  | `refs/caf/starts/<start>/setup` | The project's setup is done in that worktree, so it never runs there again |
  | `refs/caf/starts/<start>/use` | The number of the tree's newest use, once it was taken up again |
  | `refs/caf/starts/<start>/gone` | The start is over there: nothing of it is made again |

  Here, `refs/caf/hosts/<host>/<start>/<branch>` is what was fetched last. When an agent rewrote
  its branch, the commit fetched before stays under `refs/caf/was/<host>/<start>/<commit>`.

  **A step may run twice.** An ssh that is cut or given up leaves the host's side running, and the
  caller asks again. Each step can go on from any point an earlier try reached, and a try that
  ends late changes nothing after a newer one: git compares a trunk's old value, and the other
  steps read the start's marks under the lock.

  **Outcomes.** Each call takes `timeout:`, the ms for all it does, and `reaper:` as
  `CodingAgentFramework.Shell.run/4` does. A step under the lock also takes `lock_wait:`, half the
  time by default. Beside its own answers each call may answer:

    * `{:refused, {:missing, names}}`: the host lacks these programs, and nothing ran;
    * `{:refused, :busy}`: another step held the lock for all of `lock_wait:`;
    * `{:refused, {:git, step, words}}`: the host answered, and git there refused the step;
    * `{:unknown, reason}`: the time ran out, or no answer came from the host. It says nothing
      about what is there.

  The programs come from `Programs`, never from the host's `PATH`. macOS has no `flock` of its
  own, so it is one of the names a host must have. The scripts use no option of a tool that only
  GNU has, and git syncs for itself (`core.fsync`), so they need no `sync`.
  """

  alias CodingAgentFramework.{Host, Programs, Shell}
  alias CodingAgentFramework.HostGit.Starts

  @host_needs [:env, :sh, :git, :flock, :mkdir, :rm]
  @output 65_536
  # Its answer is the first line that starts so; what git printed comes before it.
  @mark "caf-host-git "

  # The lock's file is made by flock itself. $1..$6: flock, the lock, the wait in seconds, mkdir,
  # sh, the step; then the step's own words.
  @locked ~S"""
  f=$1 l=$2 w=$3 m=$4 s=$5 x=$6; shift 6
  "$m" -p "${l%/*}" || exit 1
  "$f" -E 75 -w "$w" "$l" "$s" -c "$x" caf-host-git "$@"; s=$?
  [ "$s" = 75 ] && echo "caf-host-git busy"
  exit "$s"
  """
  # What every step has. `has` reads a ref whose commit may be lost, which `show-ref --verify`
  # reads as no ref; a ref git cannot read is never taken for none. `finish` brings a worktree
  # that was begun to its end. It is called only without the `made` mark, so no agent has worked
  # there, and under the lock, so an index.lock found there is a dead git's.
  @common ~S"""
  g=$1 r=$2 d=$3 p=$4 b=$5 m=$6 c=$7 u=$8
  say() { printf 'caf-host-git %s\n' "$1"; exit 0; }
  G() { "$g" --git-dir="$d" "$@"; }
  T() { "$g" -C "$p" "$@"; }
  at() { G rev-parse -q --verify "$1^{commit}" 2>/dev/null; }
  has() {
    G show-ref --exists "$1" >/dev/null 2>&1
    case $? in 0) return 0 ;; 2) return 1 ;; esac
    say "failed read $1"
  }
  # Sets v to the number of the tree's newest use.
  used() {
    v=1; has "$m/use" || return 0
    v=$(G cat-file blob "$m/use") || say "failed use"
  }
  finish() {
    if [ ! -e "$p/.git" ]; then
      G worktree add -q --no-checkout -- "$p" "$b" >&2 || say "failed worktree"
    fi
    [ "$(T symbolic-ref -q HEAD)" = "refs/heads/$b" ] || say path
    i=$(T rev-parse --path-format=absolute --git-path index.lock) || say "failed index"
    "$r" -f -- "$i"
    T reset -q --hard >&2 || say "failed reset"
  }
  # The lines of $1, each without git's two letters: how many, and the first $2, or ten.
  list() {
    n=0 o=
    [ -z "$1" ] || while IFS= read -r y; do
      n=$((n + 1)); [ "$n" -gt "${2:-10}" ] || o="$o
  ${y#???}"
    done <<END
  $1
  END
  }
  """
  # Read before it is written, so a repeat takes no lock of git's.
  @checkout ~S"""
  "$g" init -q --bare --template= "$d" >&2 || say "failed init"
  for k in core.fsync=committed uploadpack.allowAnySHA1InWant=true; do
    [ "$(G config --get "${k%%=*}")" = "${k#*=}" ] || G config "${k%%=*}" "${k#*=}" >&2 ||
      say "failed config"
  done
  say ok
  """
  @make ~S"""
  has "$m/gone" && say gone
  if has "$m/made"; then [ -e "$p/.git" ] && say made; say path; fi
  [ "$(at "$m/base")" = "$c" ] || say no_base
  if ! has "$m/branch"; then
    has "refs/heads/$b" && say branch_held
    if [ -e "$p" ] || [ -L "$p" ]; then say path; fi
    printf 'create %s %s\n' "refs/heads/$b" "$c" "$m/branch" "$c" | G update-ref --stdin >&2 ||
      say "failed branch"
  fi
  finish
  G update-ref "$m/made" "$c" >&2 || say "failed made"
  say made
  """
  @tree ~S"""
  [ -e "$d" ] || say not_made
  has "$m/gone" && say gone
  has "$m/made" || say not_made
  [ -e "$p/.git" ] || say path
  has "$m/setting" && say setting
  say tree
  """
  # $u is `look`, `begin` or `mark`. `setting` is written only in a tree as it was made, so what is
  # changed there from then on is the setup's.
  @setup ~S"""
  [ -e "$d" ] || say not_made
  has "$m/gone" && say gone
  has "$m/made" || say not_made
  [ -e "$p/.git" ] || say path
  has "$m/setup" && say done
  [ "$u" != look ] || say owed
  if [ "$u" = begin ] && has "$m/setting"; then say setting; fi
  c=$(at "$m/made") || say "failed made"
  [ "$(T symbolic-ref -q HEAD)" = "refs/heads/$b" ] || say moved
  [ "$(at "refs/heads/$b")" = "$c" ] || say moved
  x=$(T --no-optional-locks status --porcelain --untracked-files=all) || say "failed status"
  list "$x" 20; [ "$n" = 0 ] || say "dirty $n$o"
  if [ "$u" = begin ]; then
    G update-ref "$m/setting" "$c" >&2 || say "failed setting"
    say setting
  fi
  { printf 'create %s %s\n' "$m/setup" "$c"
    has "$m/setting" && printf 'delete %s\n' "$m/setting"; } | G update-ref --stdin >&2 || say "failed setup"
  say done
  """
  # The branch's mark is read before its tip and after it: the mark lives exactly as long as the
  # branch is this start's, so the tip is this start's too, with no lock taken.
  @tip ~S"""
  has "$m/gone" && say gone
  has "$m/branch" || say not_made
  has "refs/heads/$b" || say no_branch
  t=$(at "refs/heads/$b") || say lost
  [ -z "$c" ] || at "$c" >/dev/null || say lost
  has "$m/branch" || say gone
  say "tip $t"
  """
  @head ~S"""
  [ -e "$d" ] || say not_made
  has "$m/gone" && say gone
  has "$m/branch" || say not_made
  has "refs/heads/$b" || say no_branch
  t=$(at "refs/heads/$b") || say lost
  o=$(G for-each-ref --format='%(objectname) %(refname)' refs/heads) || say "failed list"
  has "$m/branch" || say gone
  say "head $t
  $o"
  """
  # Written only upward, so a late one changes nothing after a newer one.
  @use_again ~S"""
  [ -e "$d" ] || say not_made
  has "$m/gone" && say gone
  has "$m/made" || say not_made
  [ -e "$p/.git" ] || say path
  used
  if [ "$v" -lt "$u" ]; then
    e=$(printf %s "$u" | G hash-object -w --stdin) || say "failed use"
    G update-ref "$m/use" "$e" >&2 || say "failed use"
  fi
  say marked
  """
  # $u is the use that the order names, or `unmade` for a start that was given up and whose end nobody
  # told: that one goes only if no agent can have worked there.
  @remove ~S"""
  over() {
    e=$(G hash-object -w --stdin </dev/null) || say "failed gone"
    { [ -z "$1" ] || printf 'delete %s %s\n' "refs/heads/$b" "$1"
      for k in base branch made setting setup use; do has "$m/$k" && printf 'delete %s\n' "$m/$k"; done
      printf 'create %s %s\n' "$m/gone" "$e"; } | G update-ref --stdin >&2 || say "failed branch"
  }
  has "$m/gone" && say "removed 0"
  if ! has "$m/branch"; then over ""; say "removed 0"; fi
  if has "$m/made"; then
    [ "$u" != unmade ] || say live
    used; [ "$v" -le "$u" ] || say "used $v"
  elif [ -e "$p/.git" ]; then finish; fi
  t=$(at "refs/heads/$b") || say no_branch
  [ "$t" = "$c" ] || say "moved $t"
  n=0 o= q=
  if [ -e "$p/.git" ]; then
    h=$(T symbolic-ref -q HEAD) || say detached
    [ "$h" = "refs/heads/$b" ] || say "on ${h#refs/heads/}"
    x=$(T --no-optional-locks status --porcelain --untracked-files=all) || say "failed status"
    list "$x"
    if [ "$n" != 0 ]; then
      # A setup's files, by its own word alone: that `setup` is not there proves nothing.
      if has "$m/setting" && ! has "$m/setup" && [ "$(at "$m/setting")" = "$t" ]; then q=--force
      else say "dirty $n$o"; fi
    fi
    x=$(T --no-optional-locks status --porcelain --ignored) || say "failed status"
    list "$x"
    G worktree remove $q -- "$p" >&2 || say "failed remove"
  elif [ -e "$p" ]; then say path
  else
    # The folder is gone already. git still lists it after a cut in the middle of its removal.
    G worktree remove -- "$p" >/dev/null 2>&1
  fi
  over "$c"
  say "removed $n$o"
  """

  @type project :: %{
          required(:name) => String.t(),
          required(:repo) => String.t(),
          required(:trunk) => String.t(),
          required(:remote) => String.t() | nil,
          optional(atom) => term
        }
  @type at :: %{local: Programs.t(), host: Programs.t(), dir: String.t(), project: project}
  @typedoc "A bounded list: how many entries, and the first ten."
  @type some :: %{count: non_neg_integer, first: [String.t()]}
  @type refused :: {:refused, term}
  @type unknown :: {:unknown, term}

  @doc """
  The folder of `row`'s worktree on the host.

      iex> at = %{dir: "/srv/caf", project: %{name: "app"}}
      iex> CodingAgentFramework.HostGit.path(at, %{agent: "app-fix"})
      "/srv/caf/worktrees/app/app-fix"
  """
  @spec path(at | map, Starts.row() | map) :: String.t()
  def path(at, row), do: Path.join([at.dir, "worktrees", at.project.name, row.agent])

  @doc """
  How a git here fetches from the repository at `path` on `host`: git's address of it, git's other half
  there, and the variables of the git here.
  """
  @spec source(Programs.t(), String.t()) ::
          {:ok, %{url: String.t(), upload_pack: String.t(), env: [{String.t(), String.t()}]}}
          | refused
  def source(host, path) do
    with {:ok, _} <- needs(host) do
      at = %{host: host}
      {:ok, %{url: url(at, path), upload_pack: side(at, "upload-pack"), env: ssh(at)}}
    end
  end

  @doc """
  The ref here that `row`'s commits are fetched into. The start comes before the branch, so
  start 1 of a branch `a` and start 2 of a branch `a/1` do not clash.

      iex> CodingAgentFramework.HostGit.ref(%{id: 7, host: "box", branch: "fix/1"})
      "refs/caf/hosts/box/7/fix/1"
  """
  @spec ref(Starts.row() | map) :: String.t()
  def ref(row), do: "refs/caf/hosts/#{row.host}/#{row.id}/#{row.branch}"

  @doc """
  Makes the project's checkout on the host, or finds it, and answers its folder. It is empty until
  the first push. Its git syncs a commit's objects and refs before it says that they are written
  (F-891's new-11), so a power loss never leaves a branch at a commit that is not on the disk.
  """
  @spec checkout(at, keyword) :: {:ok, String.t()} | refused | unknown
  def checkout(at, opts) do
    with {:ok, "ok", ""} <- step(at, @checkout, nil, "", opts), do: {:ok, repo(at)}
  end

  @doc """
  `PushTrunk` and `TrunkArrives`: sends trunk, as it is here, to the host, under the ref it has
  here, so `origin/main` means the same to an agent there. It is never forced: git compares the
  value the host has, so a push that arrives after a newer one is refused `{:rejected, words}`.
  """
  @spec push_trunk(at, keyword) :: {:ok, String.t()} | refused | unknown
  def push_trunk(%{project: %{trunk: trunk, remote: remote}} = at, opts) do
    ref = if remote, do: "refs/remotes/#{remote}/#{trunk}", else: "refs/heads/#{trunk}"
    push(at, ref, ref, clock(opts))
  end

  @doc """
  `PushBase`: sends the commit `row` begins at, with every commit it needs that the host lacks,
  under a ref of the start's own. The commit may be on no trunk. Refused `{:no_commit, name}` when
  it is not here.
  """
  @spec push_base(at, Starts.row(), keyword) :: {:ok, String.t()} | refused | unknown
  def push_base(at, row, opts), do: push(at, row.base, marks(row) <> "/base", clock(opts))

  @doc """
  `Make`: the start's branch and worktree on the host, at the commit it was asked to begin at.
  Asked again, it goes on from where the last try stopped, and leaves a worktree that was whole as
  it is. Refused:

    * `:given_up`, by its row, and `:gone`, once the start was removed there;
    * `:no_base`: `push_base/3` did not arrive;
    * `:branch_held`: the host has the branch and it is not this start's. An older start's
      worktree is still there: the caller waits until that one is removed;
    * `{:path, path}`: something else is in the worktree's place. It is left as it is.
  """
  @spec make(at, Starts.row(), keyword) :: {:ok, String.t()} | refused | unknown
  def make(_at, %{given: true}, _opts), do: {:refused, :given_up}

  def make(at, row, opts) do
    case step(at, @make, row, row.base, opts) do
      {:ok, "made", _} -> {:ok, path(at, row)}
      {:ok, "path", _} -> {:refused, {:path, path(at, row)}}
      {:ok, "no_base", _} -> {:refused, :no_base}
      {:ok, "branch_held", _} -> {:refused, :branch_held}
      {:ok, "gone", _} -> {:refused, :gone}
      other -> other
    end
  end

  @doc """
  The folder of the worktree that was made for `row`'s start, read on the host. A node asks before it
  starts an agent: an older start of the same name had the same folder. It reads `row`'s `id`,
  `agent` and `branch`, and of `at` the `host`, the `dir` and the project's `name`. Refused: `:gone`
  once the start was removed there, `:not_made` when its worktree is not whole, and `{:path, path}`
  when the folder is no worktree any more. `{:setting, path}` says that the project's setup began there
  and is not done: it may run there again, and no agent starts there.
  """
  @spec tree(at | map, Starts.row() | map, keyword) ::
          {:ok, String.t()} | {:setting, String.t()} | refused | unknown
  def tree(at, row, opts) do
    case run_host(at, [], @tree, row, "", clock(opts)) do
      {:ok, "tree", _} -> {:ok, path(at, row)}
      {:ok, "setting", _} -> {:setting, path(at, row)}
      {:ok, "gone", _} -> {:refused, :gone}
      {:ok, "not_made", _} -> {:refused, :not_made}
      {:ok, "path", _} -> {:refused, {:path, path(at, row)}}
      other -> other
    end
  end

  @doc """
  Whether the project's setup is `:done` in the worktree of `row`'s start, or `:owed`. It reads what
  `tree/3` reads, and refuses as it does.
  """
  @spec setup(at | map, Starts.row() | map, keyword) :: {:ok, :done | :owed} | refused | unknown
  def setup(at, row, opts) do
    case run_host(at, [], @setup, row, "", clock(opts), "look") do
      {:ok, "done", _} -> {:ok, :done}
      {:ok, "owed", _} -> {:ok, :owed}
      other -> no_setup(at, row, other)
    end
  end

  @doc """
  Writes, before the setup's first command, that it runs in the worktree of `row`'s start
  (`HostGit.tla`, rule 13). From then on a removal takes all uncommitted files there for the setup's. So
  it is refused in a worktree that is not as it was made, with the reasons of `set_up/3`: an agent may have
  worked there. Asked again, it answers `:ok` and looks at nothing.
  """
  @spec begin_setup(at | map, Starts.row() | map, keyword) :: :ok | refused | unknown
  def begin_setup(at, row, opts), do: set(at, row, opts, "begin")

  @doc """
  Marks the setup as done, once its last command ended well and nothing of it runs, and takes the word
  of `begin_setup/3` away in the same step. Asked again, it answers `:ok` and looks at nothing. It looks
  first at what the setup left, and refuses without a mark:

    * `{:dirty, %{count: count, first: names}}`: files that git tracks were changed, or new ones are
      not ignored. A later removal would take them for an agent's work. `first` has 20 at most;
    * `:moved`: the branch has another commit than the start began at, or the worktree left it.
  """
  @spec set_up(at | map, Starts.row() | map, keyword) :: :ok | refused | unknown
  def set_up(at, row, opts), do: set(at, row, opts, "mark")

  defp set(at, row, opts, what) do
    case step(at, @setup, row, "", opts, what) do
      {:ok, said, _} when said in ["done", "setting"] -> :ok
      {:ok, "dirty", rest} -> {:refused, {:dirty, some(rest)}}
      {:ok, "moved", _} -> {:refused, :moved}
      other -> no_setup(at, row, other)
    end
  end

  defp no_setup(_at, _row, {:ok, "gone", _}), do: {:refused, :gone}
  defp no_setup(_at, _row, {:ok, "not_made", _}), do: {:refused, :not_made}
  defp no_setup(at, row, {:ok, "path", _}), do: {:refused, {:path, path(at, row)}}
  defp no_setup(_at, _row, other), do: other

  @doc """
  `Marks`: the start goes on in its worktree, as use `row.use` of it (`Starts.again/2` wrote the number).
  From now on the host refuses each removal that names an earlier use, also one that was given up here
  and still runs there. Its answer goes to `Starts.marked/3`, and only then is the start ordered. After
  `:unknown` the caller asks again with the same row.

  Refused: `:gone` once the start was removed there, `:not_made` when its worktree was never whole, and
  `{:path, path}` when the folder is no worktree any more.
  """
  @spec use_again(at, Starts.row(), keyword) :: :ok | refused | unknown
  def use_again(at, row, opts) do
    case step(at, @use_again, row, "", opts, Integer.to_string(row.use)) do
      {:ok, "marked", _} -> :ok
      {:ok, "gone", _} -> {:refused, :gone}
      {:ok, "not_made", _} -> {:refused, :not_made}
      {:ok, "path", _} -> {:refused, {:path, path(at, row)}}
      other -> other
    end
  end

  @doc """
  `Read`: the commit that the branch of `row`'s start is at, read on the host. A node asks once the
  agent's processes are gone. `branches` has the checkout's other branches with their commits, 50 at
  most, and `more` says how many are not listed. Some are other starts'; an agent may have made the
  rest, and only the instance knows which. It needs of `at` and `row` what `tree/3` does, and refuses
  as `fetch/3` does.
  """
  @spec head(at | map, Starts.row() | map, keyword) ::
          {:ok, %{commit: String.t(), branches: [{String.t(), String.t()}], more: integer}}
          | refused
          | unknown
  def head(at, row, opts) do
    case run_host(at, [], @head, row, "", clock(opts)) do
      {:ok, "head", text} ->
        [commit | lines] = String.split(text, "\n", trim: true)

        others =
          for line <- lines,
              [at, "refs/heads/" <> name] = String.split(line, " ", parts: 2),
              name != row.branch,
              do: {name, at}

        {first, rest} = Enum.split(others, 50)
        {:ok, %{commit: commit, branches: first, more: length(rest)}}

      {:ok, "lost", _} ->
        {:refused, {:lost, row.branch}}

      {:ok, "no_branch", _} ->
        {:refused, {:no_branch, row.branch}}

      {:ok, why, _} when why in ["gone", "not_made"] ->
        {:refused, String.to_existing_atom(why)}

      other ->
        other
    end
  end

  @doc """
  `Fetch`: brings what the start's branch holds now, and answers its commit, for
  `Starts.fetched/3`. The start's ref here is moved once all of it has arrived. When the agent
  rewrote its branch, the ref follows it, and the commit it held stays under
  `refs/caf/was/<host>/<start>/<commit>`, in the same step of git. Refused:

    * `:not_made` before the start's branch is there, and `:gone` once it was removed;
    * `{:no_branch, branch}`: the agent deleted or renamed it;
    * `{:lost, commit}`: the host answers, and the commit that the start's end named (or, before
      that, the branch's own) is not on its disk. The caller writes `:lost`, so a landing says it.
  """
  @spec fetch(at, Starts.row(), keyword) :: {:ok, String.t()} | refused | unknown
  def fetch(at, row, opts) do
    clock = clock(opts)

    case run_host(at, [], @tip, row, row.ended || "", clock) do
      {:ok, "tip", commit} ->
        with :ok <- receive_commit(at, commit, clock),
             :ok <- move(at, row, commit, clock),
             do: {:ok, commit}

      {:ok, "lost", _} ->
        {:refused, {:lost, row.ended || row.branch}}

      {:ok, "no_branch", _} ->
        {:refused, {:no_branch, row.branch}}

      {:ok, "gone", _} ->
        {:refused, :gone}

      {:ok, "not_made", _} ->
        {:refused, :not_made}

      other ->
        other
    end
  end

  @doc """
  Whether what was fetched of the start is `commit` or contains it. It reads this host's repository
  alone. A start of which nothing was fetched has none.
  """
  @spec has(at, Starts.row(), String.t(), keyword) :: {:ok, boolean} | unknown
  def has(_at, %{got: nil}, _commit, _opts), do: {:ok, false}

  def has(at, %{got: got}, commit, opts) do
    clock = clock(opts)

    # A commit that is not here at all is no error, and `merge-base` would answer it as one.
    with {:ok, 0, _} <- local(at, ["cat-file", "-e", commit], clock),
         {:ok, 0, _} <- local(at, ["merge-base", "--is-ancestor", commit, got], clock) do
      {:ok, true}
    else
      {:ok, 1, _} -> {:ok, false}
      {:ok, status, out} -> {:unknown, {:git, :has, status, out}}
      other -> other
    end
  end

  @doc """
  Before a person chooses between the end that was told and the commit that was fetched
  (`Starts.choose/3`): both get a ref here, `refs/caf/kept/<host>/<start>/told/<commit>` and
  `…/fetched/<commit>`. Nothing in this library ever removes those. A told commit that is not here
  is brought by its name, also when no branch of the host has it any more. Answers how many commits
  each has that the other has not.

  Refused `{:not_here, commit}` when the host has the told commit no more.
  """
  @spec keep(at, Starts.row(), keyword) ::
          {:ok, %{told: non_neg_integer, fetched: non_neg_integer}} | refused | unknown
  def keep(at, %{ended: told, got: fetched} = row, opts) do
    clock = clock(opts)
    kept = "refs/caf/kept/#{row.host}/#{row.id}"

    with :ok <- bring(at, row, told, clock),
         refs = [told: told, fetched: fetched],
         lines = for({name, commit} <- refs, do: "update #{kept}/#{name}/#{commit} #{commit}"),
         :ok <- write(at, lines, clock),
         {:ok, 0, counts} <-
           local(at, ["rev-list", "--left-right", "--count", "#{told}...#{fetched}"], clock) do
      [only_told, only_fetched] = counts |> String.split() |> Enum.map(&String.to_integer/1)
      {:ok, %{told: only_told, fetched: only_fetched}}
    else
      {:ok, status, out} -> {:unknown, {:git, :keep, status, out}}
      other -> other
    end
  end

  defp bring(at, row, commit, clock) do
    case local(at, ["rev-parse", "-q", "--verify", commit <> "^{commit}"], clock) do
      {:ok, 0, _} -> :ok
      {:ok, 1, _} -> bring_from_host(at, row, commit, clock)
      {:ok, status, out} -> {:unknown, {:git, :keep, status, out}}
      other -> other
    end
  end

  defp bring_from_host(at, row, commit, clock) do
    case run_host(at, [], @tip, row, commit, clock) do
      {:ok, "tip", _} -> receive_commit(at, commit, clock)
      {:ok, _why, _} -> {:refused, {:not_here, commit}}
      other -> other
    end
  end

  @doc """
  `Remove`: the start's worktree and its branch go from the host, by an order that names the commit
  fetched here last. A person may have chosen another end (`keep/3`): both are here then. Refused by
  its row until its end was told and that commit is here
  (`Starts.here/1`). A start that was given up before it was made goes too, and is never made after.

  Uncommitted work is never deleted. What a setup that failed left is no work: it goes, if the word of
  `begin_setup/3` is there and the branch is still at the commit it names, and `ignored` counts it too. A
  setup that made a commit keeps its files, and a person looks at them. Files that git ignores, such as a
  build's, go with the worktree: `ignored` tells how many entries, a whole folder counting as one, and the
  first ten.
  Removed already answers as removed. Refused, with everything left as it is:

    * `{:dirty, some}`: changed or untracked files, counted, with the first ten;
    * `{:moved, commit}`: the branch has moved past what was fetched;
    * `{:on, branch}` or `:detached`: the worktree is not on the start's branch;
    * `{:used, use}`: the worktree was taken up again after this order was made;
    * `:live`: the start was given up, and an agent may have worked there: its end must be told;
    * `{:no_branch, branch}` and `{:path, path}`: not what the start made.
  """
  @spec remove(at, Starts.row(), keyword) :: {:ok, %{ignored: some}} | refused | unknown
  def remove(at, %{given: true, ended: nil} = row, opts),
    do: removed(at, row, step(at, @remove, row, row.base, opts, "unmade"))

  def remove(at, row, opts) do
    with :ok <- Starts.here(row) do
      removed(
        at,
        row,
        step(at, @remove, row, row.tip || row.ended, opts, Integer.to_string(row.use))
      )
    end
  end

  defp removed(at, row, answer) do
    case answer do
      {:ok, "removed", rest} -> {:ok, %{ignored: some(rest)}}
      {:ok, "dirty", rest} -> {:refused, {:dirty, some(rest)}}
      {:ok, "moved", commit} -> {:refused, {:moved, commit}}
      {:ok, "on", branch} -> {:refused, {:on, branch}}
      {:ok, "detached", _} -> {:refused, :detached}
      {:ok, "live", _} -> {:refused, :live}
      {:ok, "used", use} -> {:refused, {:used, String.to_integer(use)}}
      {:ok, "no_branch", _} -> {:refused, {:no_branch, row.branch}}
      {:ok, "path", _} -> {:refused, {:path, path(at, row)}}
      other -> other
    end
  end

  defp some(text) do
    [count | first] = String.split(text, "\n")
    %{count: String.to_integer(count), first: first}
  end

  # The objects alone, by the commit's id: a branch of that name may by now be another start's.
  # No ref and no FETCH_HEAD is written, so a fetch that is cut leaves nothing to read.
  defp receive_commit(at, commit, clock) do
    with {:ok, from} <- source(at.host, repo(at)),
         args =
           ["fetch", "--quiet", "--no-tags", "--no-prune", "--no-write-fetch-head"] ++
             ["--no-recurse-submodules", "--no-auto-maintenance"] ++
             ["--upload-pack=" <> from.upload_pack, from.url, commit],
         {:ok, 0, _} <- local(at, args, clock, from.env) do
      :ok
    else
      {:ok, status, out} -> {:unknown, {:git, :fetch, status, out}}
      other -> other
    end
  end

  defp move(at, row, commit, clock) do
    case local(at, ["rev-parse", "-q", "--verify", ref(row)], clock) do
      {:ok, 0, ^commit} ->
        :ok

      {:ok, 0, old} ->
        with {:ok, status, _} when status in [0, 1] <-
               local(at, ["merge-base", "--is-ancestor", old, commit], clock) do
          was = "refs/caf/was/#{row.host}/#{row.id}/#{old}"
          keep = if status == 1, do: ["update #{was} #{old}"], else: []
          write(at, ["update #{ref(row)} #{commit} #{old}" | keep], clock)
        end

      {:ok, 1, _} ->
        write(at, ["create #{ref(row)} #{commit}"], clock)

      other ->
        other
    end
    |> case do
      {:ok, status, out} -> {:refused, {:git, "ref", "#{status}: #{out}"}}
      other -> other
    end
  end

  # The refs of one move, all or none. git reads its input to the end, which `Shell` never gives.
  # So `sh` hands it the lines.
  defp write(at, lines, clock) do
    script =
      ~S(g=$1 r=$2; shift 2; printf '%s\n' "$@" | "$g" -c core.fsync=committed -C "$r" ) <>
        "update-ref --stdin"

    %{env: env, sh: sh, git: git} = at.local.paths
    words = Shell.git_env() ++ [sh, "-c", script, "caf-host-git", git, at.project.repo | lines]
    with {:ok, 0, _} <- run(at.local.host, env, words, clock), do: :ok
  end

  # `what`, a commit or a ref here, into `ref` on the host. git's own line about the ref says what
  # became of it, whatever the exit status.
  defp push(at, what, ref, clock) do
    with {:ok, _} <- needs(at.host),
         {:ok, 0, commit} <-
           local(at, ["rev-parse", "-q", "--verify", what <> "^{commit}"], clock),
         args =
           ["-c", "push.gpgSign=false", "push", "--porcelain", "--no-verify", "--no-follow-tags"] ++
             ["--recurse-submodules=no", "--receive-pack=" <> side(at, "receive-pack")] ++
             [url(at, repo(at)), commit <> ":" <> ref],
         {:ok, status, out} <- local(at, args, clock, ssh(at)) do
      case Regex.run(~r/^([ *=!])\t\S+:#{Regex.escape(ref)}\t(.*)$/m, out) do
        [_, "!", words] -> {:refused, {:rejected, words}}
        [_, _, _] when status == 0 -> {:ok, commit}
        _ -> {:unknown, {:git, :push, status, out}}
      end
    else
      {:ok, _status, _out} -> {:refused, {:no_commit, what}}
      other -> other
    end
  end

  # One git command in the project's repository here. What it writes is synced: the host's copy is
  # removed once this one is said to be here.
  defp local(at, args, clock, set \\ []) do
    %{env: env, git: git} = at.local.paths
    words = [git, "-c", "core.fsync=committed", "-C", at.project.repo | args]
    run(at.local.host, env, Shell.git_env(set) ++ words, clock)
  end

  # As `Copies` does: git's own ssh is the host's, with its options; "simple" makes git pass it
  # the destination and the command only.
  defp ssh(%{host: %{host: %Host{reach: {:ssh, ssh, _}} = host}}) do
    words = [ssh | Host.ssh_options(host)] ++ ["-o", "BatchMode=yes"]
    line = Enum.map_join(words, " ", &Shell.shell_quote/1)
    [{"GIT_SSH_COMMAND", line}, {"GIT_SSH_VARIANT", "simple"}]
  end

  defp ssh(_at), do: []

  defp url(%{host: %{host: %Host{reach: {:ssh, _, dest}}}}, path), do: dest <> ":" <> path
  defp url(_at, path), do: path

  # git's other half on the host, by its path there; git adds the checkout's folder to the line.
  defp side(at, command) do
    %{env: env, git: git} = at.host.paths
    Shell.remote_line(at.host.host, [env | Shell.git_env()] ++ awake(at) ++ [git, command])
  end

  defp awake(%{host: %{host: host, paths: paths}}),
    do: Host.awake_argv(host, paths.sh, Map.get(paths, :caffeinate))

  # A step under the checkout's lock.
  defp step(at, script, row, commit, opts, more \\ "") do
    clock = clock(opts)
    wait = Keyword.get_lazy(opts, :lock_wait, fn -> div(clock.timeout, 2) end)

    with {:ok, p} <- needs(at.host) do
      lock = Path.join([at.dir, "checkouts", at.project.name <> ".lock"])
      secs = :erlang.float_to_binary(wait / 1000, decimals: 3)
      held = ["-c", @locked, "caf-host-git", p.flock, lock, secs, p.mkdir, p.sh]
      run_host(at, held, script, row, commit, clock, more)
    end
  end

  # `before` is the lock's words, or none. git never looks for a repository above the worktree's
  # folder, so a folder that lost its `.git` is not read as a part of another one.
  defp run_host(at, before, script, row, commit, clock, more \\ "") do
    with {:ok, p} <- needs(at.host) do
      {path, branch, marks} =
        if row, do: {path(at, row), row.branch, marks(row)}, else: {"", "", ""}

      ceiling = [{"GIT_CEILING_DIRECTORIES", Path.dirname(path)}]
      script = @common <> script
      args = [p.git, p.rm, repo(at), path, branch, marks, commit, more]
      shell = if before == [], do: ["-c", script, "caf-host-git"], else: before ++ [script]
      words = Shell.git_env(ceiling) ++ awake(at) ++ [p.sh | shell] ++ args
      at.host.host |> run(p.env, words, clock) |> answer()
    end
  end

  # A step's own word ends its output. Without it the host may have done anything, or nothing.
  defp answer({:ok, status, out}) do
    case Regex.run(~r/\A(.*?)^#{@mark}(\w+) ?(.*)\z/ms, out) do
      [_, _, "busy", _] -> {:refused, :busy}
      [_, words, "failed", step] -> {:refused, {:git, step, String.trim(words)}}
      [_, _, word, rest] -> {:ok, word, rest}
      nil -> {:unknown, {:no_answer, status, out}}
    end
  end

  defp answer(other), do: other

  defp needs(programs) do
    case Programs.take(programs, @host_needs ++ Host.awake_needs(programs.host)) do
      {:ok, paths} -> {:ok, paths}
      {:refused, {:no_program, names}} -> {:refused, {:missing, names}}
    end
  end

  defp repo(at), do: Path.join([at.dir, "checkouts", at.project.name <> ".git"])
  defp marks(row), do: "refs/caf/starts/#{row.id}"

  # The time of a call that runs several programs: each gets what is left of it.
  defp clock(opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    %{timeout: timeout, until: now() + timeout, reaper: opts[:reaper]}
  end

  defp run(host, program, words, clock) do
    case clock.until - now() do
      left when left > 0 ->
        opts = [timeout: left, reaper: clock.reaper, max_output: @output]

        case Shell.run(host, program, words, opts) do
          {:ok, %{status: status, output: out}} -> {:ok, status, String.trim_trailing(out)}
          {:unknown, {:timeout, _}} -> {:unknown, {:timeout, clock.timeout}}
          other -> other
        end

      _ ->
        {:unknown, {:timeout, clock.timeout}}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
