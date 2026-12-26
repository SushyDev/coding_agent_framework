defmodule CodingAgentFramework.Deploy.Switch do
  @moduledoc """
  A switch of a host's node to a release that is built there (F-891, `model/tla/NodeRelease.tla`). A pure
  module: its two scripts run on the host over ssh, and `run/1` waits in the process that calls it.

  **The script** takes the lock of the keeper and of the removal, makes `current` the `previous` if it is
  good, names the new release, and asks the host's service for a restart. When the last start was of this
  release already, it asks for a start alone, which does nothing to a service that runs. It never waits for
  the old node's end. The service's keeper (`nix/host/node/caf-node-keeper.sh`) does the rest, also when the
  instance is gone.

  - Linux: a unit of the user's own systemd, `caf-node.service`. `restart` also when the unit seems to run
    no node: a keeper that found no release is about to end, and a plain start then does nothing.
  - macOS: a job of the system, `org.caf.node`, which only root may restart. So the script asks launchd for
    the keeper's pid, reads that process's command, and sends TERM only to a keeper of this home. launchd
    starts it again. A job that runs nothing needs no word, as launchd tries every 10 s.

  **The yes** is a hello of the release, on a link that is up, heard since the call began. A hello counts
  from there and not from the script's end, since a fast node says it before the script's answer is back.
  One of before the call counts only when the script found this release open. A hello of another release
  ends nothing by itself, as the old node may still say it: then the host's folder decides.
  """

  alias CodingAgentFramework.Deploy.Build
  alias CodingAgentFramework.{Programs, Shell}

  @unit "caf-node.service"
  @label "org.caf.node"
  # 30 s for the old node to stop, 60 s for the new one to open, and a failed start and the dial.
  @hello 180_000
  # The script waits 30 s for the lock.
  @script_ms 60_000
  @read_ms 15_000

  @script ~S"""
  set -u
  commit=$1 home=$2 unit=$3 label=$4 node=$2/node
  answer() { echo "caf-switch: $*"; exit 0; }
  put() {
    printf '%s\n' "$2" >"$node/.$1.new" && sync "$node/.$1.new" &&
      mv -fT "$node/.$1.new" "$node/$1" && sync "$node"
  }
  point() {
    ln -sfn "releases/$2" "$node/.$1.new" && mv -fT "$node/.$1.new" "$node/$1" && sync "$node"
  }
  job() { launchctl print "system/$label" 2>/dev/null; }
  # The keeper's pid, or nothing when the job runs none. It fails for a pid that launchd does not tell.
  # The job's own lines have one tab, and those of its parts, with the same names, two. The profile has no
  # `sed`.
  keeper() {
    told=$(job) || return 1
    pid='' state='' tab=$(printf '\t')
    while IFS= read -r line; do
      case $line in
        "${tab}pid = "*) pid=${line#*= } ;;
        "${tab}state = "*) state=${line#*= } ;;
      esac
    done <<END
  $told
  END
    [ -n "$pid" ] || [ "$state" != running ]
  }
  # A pid may be another process's by now, so its command is read before the signal.
  stop_keeper() {
    for _ in 1 2; do
      keeper || return 1
      [ -n "$pid" ] || return 0
      case "$(ps -ww -o command= -p "$pid") " in
        *caf-node-keeper*" $home "*) kill -TERM "$pid" && return 0 ;;
      esac
    done
    return 1
  }

  [ -d "$node/releases/$commit" ] || answer not_built
  if [ "$(uname -s)" = Darwin ]; then
    PATH=$PATH:/bin # launchctl's, which the user's profile does not have
    job >/dev/null || answer no_service "$label"
    keeper || answer no_pid
    runs() { keeper && [ -n "$pid" ]; }
    ask() { [ "$1" = start ] || stop_keeper || answer no_keeper; }
  else
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    loaded=$(systemctl --user show -p LoadState --value "$unit" 2>&1) || answer no_systemd "$loaded"
    [ "$loaded" = loaded ] || answer no_service "$unit"
    runs() { [ "$(systemctl --user is-active "$unit")" = active ]; }
    # What it starts gets no copy of the lock (9).
    ask() { said=$(systemctl --user --no-block "$1" "$unit" 2>&1 9>&-) || answer not_asked "$said"; }
  fi

  # A redirection that fails must not end this shell, so the file is tried first.
  (: >>"$node/lock") 2>/dev/null || answer no_lock
  (
    flock -w 30 9 || answer lock_held
    [ -d "$node/releases/$commit" ] || answer not_built
    current=$(readlink "$node/current") || current=''
    current=${current##*/}
    release='' booted='' start=''
    [ ! -e "$node/began" ] || read -r release booted _ start <"$node/began"
    if [ "$current" != "$commit" ]; then
      if [ -n "$current" ] && [ -e "$node/releases/$current/good" ]; then
        point previous "$current" || answer not_written previous
      fi
      [ "$(cat "$node/failed" 2>/dev/null)" != "$commit" ] || rm -f "$node/failed" || answer not_written failed
      # Its first word stays, since that release may run and the removal keeps it.
      [ -z "$release" ] || put began "$release $booted 0 $start" || answer not_written began
      point current "$commit" || answer not_written current
    fi
    if [ "$release" != "$commit" ]; then
      ask restart
    # `clean` names a start that was asked to stop, so that node is about to leave.
    elif runs && [ -e "$node/open" ] && [ "$(cat "$node/clean" 2>/dev/null)" != "$start" ]; then
      answer open
    else
      ask start
    fi
    answer asked
  ) 9>"$node/lock"
  """

  @read ~S"""
  current=$(readlink "$1/node/current")
  echo "caf-switch: folder ${current##*/} $(cat "$1/node/failed" 2>/dev/null)"
  """

  @type link :: %{state: term, commit: String.t() | nil, hello: reference | nil}
  @type answer :: {:ok, :running} | {:refused, term} | {:unknown, term}

  @doc """
  Makes the node of a host run the release `commit`, and answers once a hello says so. Options:

  - `programs:`, the host's; `home:`, the node's home there; `commit:`.
  - `link:`, a function that reads the host's link: `{:ok, t:link/0}`, or why it is not to be read.
  - `wait:`, a function that waits at most the ms it gets for a change of a link: `:ok`, or the answer when
    there is nothing more to wait for. The caller subscribed to the changes before, so none is missed.
  - `hello:`, how long to wait for the hello, #{div(@hello, 1000)} s if none is given.

  The answers beside `{:ok, :running}`. Nothing changed on the host for the first line of them:

  - `{:refused, {:not_built, commit} | {:no_service, name} | {:no_systemd, text} | :no_pid | :no_lock |
    {:lock_held, ms}}`, what `Deploy.Build.commit/1` refuses, and the link's own refusal. `:no_pid` is a Mac
    whose launchd names no pid for a job that runs.
  - `{:refused, {:went_back, to}}`: the release failed, and the host names `to` again.
  - `{:refused, {:keeps_failing, commit}}`: it failed, and there is none before it.
  - `{:refused, {:replaced_by, other}}`: a later switch named another.
  - `{:unknown, {:no_hello, commit}}`: the host answers, and no hello came in time. The same call again
    waits on. `{:unknown, {:link, state}}` when one came and the link does not work.
  - `{:unknown, :no_keeper}`: the release is named, and on a Mac the keeper to end was not found.
  - `{:unknown, {:not_asked, text} | {:not_written, file} | :no_answer | reason}`: the switch may be done in
    part. The same call again finishes it.
  """
  @spec run(keyword) :: answer
  def run(opts) do
    c = Map.new(opts)

    with :ok <- Build.commit(c.commit),
         {:ok, before} <- c.link.(),
         {:ok, found} <- ask(c) do
      # A hello of before the call has this reference, and no later one has.
      old = if found == :asked, do: before.hello
      now = System.monotonic_time(:millisecond)
      heard(c, %{old: old, read: before.hello, until: now + Map.get(c, :hello, @hello)})
    end
  end

  defp heard(c, w) do
    left = w.until - System.monotonic_time(:millisecond)

    case c.link.() do
      {:ok, %{state: :up, commit: commit, hello: hello}}
      when commit == c.commit and hello != w.old ->
        {:ok, :running}

      {:ok, %{hello: hello}} when hello != nil and hello != w.read and left > 0 ->
        with :wait <- folder(c), do: heard(c, %{w | read: hello})

      _ when left > 0 ->
        with :ok <- c.wait.(left), do: heard(c, w)

      link ->
        with :wait <- folder(c), do: late(link, c.commit)
    end
  end

  defp late({:ok, %{state: state, commit: commit}}, commit) when state != :up,
    do: {:unknown, {:link, state}}

  defp late(_, commit), do: {:unknown, {:no_hello, commit}}

  # The host's folder says whether there is still something to wait for. An ssh that fails says nothing.
  defp folder(c) do
    case shell(c, @read, "caf-node-read", [c.home], @read_ms) do
      {:ok, ["folder", current, failed]} -> judge(c.commit, current, failed)
      _ -> :wait
    end
  end

  @doc "The most ms that `run/1` takes: the script, the wait, and the last reads of the folder."
  @spec longest() :: pos_integer
  def longest, do: @script_ms + @hello + 4 * @read_ms

  @doc """
  What the folder's `current` and `failed` say to one who waits for `commit`: `:wait`, or the answer.

      iex> alias CodingAgentFramework.Deploy.Switch
      iex> {Switch.judge("b", "b", ""), Switch.judge("b", "c", "")}
      {:wait, {:refused, {:replaced_by, "c"}}}
      iex> {Switch.judge("b", "a", "b"), Switch.judge("b", "b", "b")}
      {{:refused, {:went_back, "a"}}, {:refused, {:keeps_failing, "b"}}}
  """
  @spec judge(String.t(), String.t(), String.t()) :: :wait | {:refused, term}
  def judge(commit, commit, commit), do: {:refused, {:keeps_failing, commit}}
  def judge(commit, commit, _failed), do: :wait
  def judge(commit, current, commit), do: {:refused, {:went_back, current}}
  def judge(_commit, current, _failed), do: {:refused, {:replaced_by, current}}

  defp ask(c) do
    args = [c.commit, c.home, @unit, @label]

    with {:ok, words} <- shell(c, @script, "caf-node-switch", args, @script_ms) do
      case words do
        ["open"] -> {:ok, :open}
        ["asked"] -> {:ok, :asked}
        ["not_built"] -> {:refused, {:not_built, c.commit}}
        ["no_service", name] -> {:refused, {:no_service, name}}
        ["no_systemd" | text] -> {:refused, {:no_systemd, Enum.join(text, " ")}}
        ["no_pid"] -> {:refused, :no_pid}
        ["no_lock"] -> {:refused, :no_lock}
        ["lock_held"] -> {:refused, {:lock_held, 30_000}}
        ["no_keeper"] -> {:unknown, :no_keeper}
        ["not_written", file] -> {:unknown, {:not_written, file}}
        ["not_asked" | text] -> {:unknown, {:not_asked, Enum.join(text, " ")}}
        other -> {:unknown, {:said, Enum.join(other, " ")}}
      end
    end
  end

  # The words of the script's answer. What else a host prints, as at a login, is no answer.
  defp shell(c, script, name, args, ms) do
    %Programs{host: host, paths: paths} = c.programs

    case Shell.run(host, paths.sh, ["-c", script, name | args], timeout: ms) do
      {:ok, %{status: 255}} ->
        {:unknown, :no_answer}

      {:ok, %{status: status, output: text}} ->
        case Regex.run(~r/^caf-switch: (.*)$/m, text, capture: :all_but_first) do
          [said] -> {:ok, String.split(said, " ")}
          nil -> {:unknown, {:status, status, text}}
        end

      other ->
        other
    end
  end
end
