defmodule CodingAgentFramework.JobsSetup do
  @moduledoc """
  Each test is named for the Copy.tla property it checks. No remote machine: the ssh host's
  ssh is a stand-in that drops ssh's own arguments and runs the command here, or, while the
  test's `down` file exists, exits 255 as a dropped connection does. While `cut-fetch`
  exists, it drops the connection under a fetch, once part of the file has come.
  """
  import CodingAgentFramework.TestHost
  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias CodingAgentFramework.{Copies, Host, Jobs, Programs}

  @doc "The setup of each test: the worktree, the job's program, the host's ssh and the `Jobs`."
  def hosts(_ctx) do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: env)
    File.write!(Path.join(wt, "a.txt"), "one\n")
    File.mkdir_p!(Path.join(dir, "pids"))
    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(dir, "fifo")])

    bash = program!(:bash)
    # The job: it records its pid, then exits with a code, waits on the fifo, leaves a child,
    # writes files in the copy (and then waits on the fifo), or writes a 4 MB file.
    write_whole(Path.join(dir, "job"), """
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    echo "job $1 in $(#{program!(:cat)} a.txt)"
    case $1 in
      exit) exit "$2" ;;
      write) shift; while [ $# -gt 1 ]; do
          case $1 in */*) #{program!(:mkdir)} -p "${1%/*}" ;; esac; echo "$2" > "$1"; shift 2; done; exit 0 ;;
      writewait) echo "$3" > "$2"; set -- wait ;;
      deaf) trap '' HUP TERM; : > "#{dir}/deaf"; set -- wait ;;
      chatty) i=0; while [ $i -lt 5000 ]; do echo "line $i of a long log, padded to forty"; i=$((i+1)); done; exit 0 ;;
      big) echo 1 > big.bin; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21; do
          #{program!(:cat)} big.bin big.bin > big.new; #{program!(:mv)} big.new big.bin; done; exit 0 ;;
    esac
    case $1 in
      wait) exec #{bash} -c 'read -r -t #{stand_in_idle()} l <> "$1"; exit "${l:-9}"' "$0" "#{dir}/fifo" ;;
      child) #{bash} -c ': > "#{dir}/pids/$$"; echo $$ > "#{dir}/child.new"; #{program!(:mv)} "#{dir}/child.new" "#{dir}/child"; read -r -t #{stand_in_idle()} l <> "#{dir}/fifo"' "$0" &
        #{shell_until_file("#{dir}/child")}; exit 0 ;;
    esac
    """)

    write_whole(Path.join(dir, "ssh"), """
    #!#{bash}
    [ -e "#{dir}/down" ] && exit 255
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    cmd="$*"
    # Under `cut-fetch`, the fetch's sender is slowed, and the connection drops once part of
    # the file has come into the fetch's temporary directory (bounded at 10 s).
    case $cmd in *--sender*) [ -e "#{dir}/cut-fetch" ] && {
      cmd=${cmd/--server /--server --bwlimit=1000 }
      for ((i = 0; i < 500; i++)); do
        for f in "#{wt}"/.caf-fetch-*/.big.bin.* "#{wt}"/.caf-fetch-*/big.bin; do
          [ -s "$f" ] && { : > "#{dir}/down"; break 2; }
        done
        #{program!(:sleep)} 0.02
      done & } ;;
    esac
    # Under `cut-start`, a job's start never reaches the host. Under `cut-revoke`, the read that
    # takes a cut start's fence runs there once, and its answer is cut (F-922). `revokes` has a
    # line for each such read that was answered.
    case $cmd in
      *caf-job*) [ ! -e "#{dir}/cut-start" ] || exit 255 ;;
      *caf-revoke*) [ ! -e "#{dir}/cut-revoke" ] || {
        #{program!(:mv)} "#{dir}/cut-revoke" "#{dir}/revoke-cut"
        #{program!(:sh)} -c "$cmd" >/dev/null; exit 255; } ;;
    esac
    # While `hold` exists, the read of a job's exit file waits, as on a slow host: `held` says
    # it waits, and `cut` that the read's own bound ended it first (F-728).
    case $cmd in *caf-exit*) [ -e "#{dir}/hold" ] && {
      trap ': > "#{dir}/cut"; exit 143' TERM; : > "#{dir}/held"
      #{shell_while_file("#{dir}/hold")}; trap - TERM; } ;;
    esac
    # A drop cuts a command under way too: its output stops, every process of it ends, as a
    # closed connection ends them, and ssh exits 255. Its tree is walked by parent pid, each
    # process stopped before its children are read; a process dtach holds has left the tree.
    end_tree() {
      kill -STOP "$1" 2>/dev/null
      for k in $(#{program!(:ps)} -A -o pid=,ppid= | while read -r c pp; do [ "$pp" = "$1" ] && echo "$c"; done); do
        end_tree "$k"
      done
      kill -KILL "$1" 2>/dev/null
    }
    #{program!(:sh)} -c "$cmd" <&0 & p=$!
    while kill -0 $p 2>/dev/null; do
      [ -e "#{dir}/down" ] && { end_tree $p; exit 255; }
      #{program!(:sleep)} 0.05
    done
    wait $p; status=$?
    case $cmd in *caf-revoke*) echo $status >> "#{dir}/revokes" ;; esac
    exit $status
    """)

    File.chmod!(Path.join(dir, "ssh"), 0o755)
    box = Host.ssh("box", Path.join(dir, "ssh"), "box", program!(:kill))
    {:ok, remote} = Programs.new(box, programs().paths)

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha", "web" => "/src/web"}}
      )

    hosts = %{
      "test" => %{programs: programs(), dir: Path.join(dir, "ws")},
      "box" => %{programs: remote, dir: Path.join(dir, "box")}
    }

    test = self()
    # The app's answer: unknown (not stored) once while `unknown-once` exists, else `:ok`.
    late = fn late_end ->
      send(test, {:late, late_end})
      if File.rm(Path.join(dir, "unknown-once")) == :ok, do: {:unknown, :no_mailbox}, else: :ok
    end

    opts = [dir: Path.join(dir, "jobs"), copies: copies, hosts: hosts, on_late_end: late]
    %{dir: dir, wt: wt, jobs: start_supervised!({Jobs, opts}), opts: opts, bash: bash}
  end

  defp write_whole(path, text) do
    File.write!(path <> ".new", text)
    File.rename!(path <> ".new", path)
  end

  @doc """
  Under load a read of the job can pass its bound: the answer is unknown, and the row stays owed.
  """
  def settled_as(jobs, id, state),
    do: await(fn -> Jobs.settle(jobs, id) end, &(&1.state == state), scaled(20_000))

  @doc """
  Runs job `id` on `host`, its command the job's program with `args`.
  """
  def run(c, id, host, args, opts \\ []) do
    {copy, opts} = Keyword.pop(opts, :copy)
    where = %{host: host, project: "p", name: "w", copy: copy}

    opts =
      Keyword.merge([timeout: scaled(10_000), start_timeout: scaled(2_000), interval: 50], opts)

    Jobs.run(c.jobs, id, where, c.wt, [c.bash, Path.join(c.dir, "job") | args], opts)
  end

  @doc """
  The pids of the jobs' commands, once there are `n`.
  """
  def pid(c, n) do
    await(
      fn ->
        case File.ls!(Path.join(c.dir, "pids")) do
          pids when length(pids) >= n -> {:ok, pids}
          _ -> :none
        end
      end,
      scaled(5_000)
    )
  end

  @doc """
  A late end, handed on at a cue the way a host's reader cues `Jobs`.
  """
  def late(jobs) do
    cue = fn -> Jobs.cue(jobs, %{topic: :host}) end

    await_cued(
      jobs,
      cue,
      fn -> receive(do: ({:late, e} -> {:ok, e}), after: (0 -> nil)) end,
      scaled(10_000)
    )
  end

  @doc """
  Once handed on, a late end is not handed on again at the next cue.
  """
  def no_second(jobs) do
    Jobs.cue(jobs, %{topic: :host})
    state_of(jobs)
    refute_received {:late, _}
  end

  @doc """
  The fetch folders left under the worktree.
  """
  def leftovers(c), do: Path.wildcard(Path.join(c.wt, "**/.caf-fetch-*"), match_dot: true)

  @doc """
  Waits until process `pid` is gone.
  """
  def gone(pid),
    do: await(fn -> if alive?(pid), do: :alive, else: {:ok, :gone} end, scaled(5_000))

  @doc """
  The option that asks for a heavy lease of `module`.
  """
  def heavy(module \\ "p"), do: [lease: %{class: :heavy, module: module, units: %{"slot" => 1}}]

  @doc """
  The row of job `id`, or `nil`.
  """
  def row(c, id), do: Enum.find(Jobs.rows(c.jobs), &(&1.id == id))
end
