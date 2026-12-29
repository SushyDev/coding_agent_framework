defmodule CodingAgentFramework.JobsTest do
  # Each test is named for the Copy.tla property it checks. No remote machine: the ssh host's
  # ssh is a stand-in that drops ssh's own arguments and runs the command here, or, while the
  # test's `down` file exists, exits 255 as a dropped connection does. While `cut-fetch`
  # exists, it drops the connection under a fetch, once part of the file has come.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Jobs.Table
  doctest CodingAgentFramework.Jobs.History
  doctest CodingAgentFramework.Jobs.Holds
  doctest CodingAgentFramework.Jobs.Work
  doctest CodingAgentFramework.Jobs, only: [refusal_class: 1, refused_by: 1, changed: 1]

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Copies, Host, Jobs, Programs, Scheduler, ScopeStandIn, Shell}

  # The place of the numbered copies in these tests (F-923).
  @box %{host: "box", project: "p"}

  setup do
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

  # Under load a read of the job can pass its bound: the answer is unknown, and the row stays owed.
  defp settled_as(jobs, id, state),
    do: await(fn -> Jobs.settle(jobs, id) end, &(&1.state == state), scaled(20_000))

  defp run(c, id, host, args, opts \\ []) do
    {copy, opts} = Keyword.pop(opts, :copy)
    where = %{host: host, project: "p", name: "w", copy: copy}

    opts =
      Keyword.merge([timeout: scaled(10_000), start_timeout: scaled(2_000), interval: 50], opts)

    Jobs.run(c.jobs, id, where, c.wt, [c.bash, Path.join(c.dir, "job") | args], opts)
  end

  defp pid(c, n) do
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

  # A late end, handed on at a cue the way a host's reader cues `Jobs`.
  defp late(jobs) do
    cue = fn -> Jobs.cue(jobs, %{topic: :host}) end

    await_cued(
      jobs,
      cue,
      fn -> receive(do: ({:late, e} -> {:ok, e}), after: (0 -> nil)) end,
      scaled(10_000)
    )
  end

  # Once handed on, a late end is not handed on again at the next cue.
  defp no_second(jobs) do
    Jobs.cue(jobs, %{topic: :host})
    state_of(jobs)
    refute_received {:late, _}
  end

  defp leftovers(c), do: Path.wildcard(Path.join(c.wt, "**/.caf-fetch-*"), match_dot: true)

  defp gone(pid),
    do: await(fn -> if alive?(pid), do: :alive, else: {:ok, :gone} end, scaled(5_000))

  test "the table is a Tracker source of every host's jobs, on the topic Jobs cues" do
    alias CodingAgentFramework.{Jobs.Table, Reader}
    meta = Table.meta()

    assert %{topic: "jobs", scope: {"ws", "jobs"}, kind: :jobs} =
             Reader.describe(meta, host: "ws")

    path = Path.join(test_dir(), "jobs.db")
    {:ok, jobs} = Table.open(path)
    row = %{id: "j1", host: "box", project: "web", name: "fix", state: "running"}
    :ok = Table.put(jobs, row)
    {:ok, db} = Reader.open(meta, path)

    {:ok, %{rows: [%{id: "j1", host: "box", state: "running"}]}} =
      Reader.source_read(meta, db, [host: "ws"], ["j1"])
  end

  for host <- ["test", "box"] do
    test "AnswerIsReal: a job on #{host} answers its own exit code and its log", c do
      assert {:ok, %{exit: 0, log: "job exit in one\n", fetch: :none}} =
               run(c, "j0", unquote(host), ~w(exit 0))

      assert {:ok, %{exit: 3, log: log}} = run(c, "j3", unquote(host), ~w(exit 3))
      assert log =~ "job exit"
      assert {:ok, %{text: "exit in one\n", next: 16}} = Jobs.log(c.jobs, "j3", 4)
      assert %{state: "exited", code: 3} = Enum.find(Jobs.rows(c.jobs), &(&1.id == "j3"))
      assert {:refused, {:job_exists, "j3"}} = run(c, "j3", unquote(host), ~w(exit 0))
    end
  end

  for host <- ["test", "box"] do
    test "BoundedRead: a log read on #{host} from an offset answers at most the bound", c do
      assert {:ok, %{exit: 0}} = run(c, "jc", unquote(host), ~w(chatty))
      # The log is written by dtach's own process, and may still be coming when the exit is known.
      # A read short of the last byte is also `{:ok, log}`: a not-yet answer (F-568).
      assert {:ok, :whole} =
               await(
                 fn ->
                   case Jobs.log(c.jobs, "jc", 150_000, max: 1) do
                     {:ok, %{text: <<_>>}} -> {:ok, :whole}
                     other -> {:not_yet, other}
                   end
                 end,
                 scaled(5_000)
               )

      assert {:ok, %{text: first, next: 100}} = Jobs.log(c.jobs, "jc", 0, max: 100)
      assert byte_size(first) == 100
      assert {:ok, %{text: second, next: 250}} = Jobs.log(c.jobs, "jc", 100, max: 150)
      assert byte_size(second) == 150

      # The log is over 16 KiB (and over a pipe's buffer), so a read with no bound given stops at the default.
      assert {:ok, %{text: text, next: 16_484}} = Jobs.log(c.jobs, "jc", 100)
      assert byte_size(text) == 16_384
      assert String.starts_with?(first <> second, "job chatty in one\nline 0 of")
    end
  end

  for host <- ["test", "box"] do
    test "FetchOnlyNamed: a fetch on #{host} brings back the named paths, and nothing else", c do
      args = ~w(write a.txt changed d/b.txt two c.txt three)
      fetch = ["a.txt", "d/b.txt"]
      assert {:ok, %{exit: 0, fetch: :done}} = run(c, "jf", unquote(host), args, fetch: fetch)
      assert File.read!(Path.join(c.wt, "a.txt")) == "changed\n"
      assert File.read!(Path.join(c.wt, "d/b.txt")) == "two\n"
      refute File.exists?(Path.join(c.wt, "c.txt"))
      assert leftovers(c) == []
    end
  end

  test "ChangeSaid: a run alone in its copy answers what it changed, and its row keeps it", c do
    args = ~w(write a.txt changed d/b.txt two c.txt three)
    opts = [alone: true, fetch: ["d/b.txt"]]
    lost = {:ok, %{count: 2, paths: ["a.txt", "c.txt"]}}
    assert {:ok, %{exit: 0, fetch: :done, changed: ^lost}} = run(c, "j1", "box", args, opts)
    assert Jobs.changed(row(c, "j1")) == lost

    # A job that ran beside others is not compared, and one that changed nothing says so.
    assert {:ok, %{changed: :not_compared}} = run(c, "j2", "box", args)
    assert Jobs.changed(row(c, "j2")) == :not_compared
    assert {:ok, %{changed: {:ok, %{count: 0}}}} = run(c, "j3", "box", ~w(exit 0), alone: true)
  end

  test "ChangeSaid: a run ended at its timeout answers what it changed", c do
    opts = [alone: true, timeout: scaled(500)]

    assert {:unknown, {:timeout, %{changed: {:ok, %{paths: ["a.txt"]}}}}} =
             run(c, "j1", "box", ~w(writewait a.txt job), opts)
  end

  test "EndsWritten: an end read late has its copy compared before the row holds it", c do
    task = Task.async(fn -> run(c, "jl", "box", ~w(writewait a.txt job), alone: true) end)
    {:ok, _} = pid(c, 1)
    {:ok, _} = await(fn -> if row(c, "jl").state == "running", do: {:ok, 1} end, scaled(5_000))
    assert %{changed: "owed"} = row(c, "jl")

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    File.write!(Path.join(c.dir, "fifo"), "4\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/jl.exit"), "4\n", scaled(5_000))
    jobs = start_supervised!({Jobs, c.opts})

    assert {:ok, %{job: "jl", end: {:exit, 4}}} = late(jobs)
    assert {:ok, %{state: "exited"} = row} = settled_as(jobs, "jl", "exited")
    assert Jobs.changed(row) == {:ok, %{count: 1, paths: ["a.txt"]}}
  end

  test "a job runs in the copy its row names, and its late end is compared and fetched there",
       c do
    opts = [run: "r", alone: true, copy: "+copy-1", fetch: ["n.txt"]]
    assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r", @box, [])
    copy = Path.join(c.dir, "box/copies/p/+copy-1/app_alpha")
    task = Task.async(fn -> run(c, "jc", "box", ~w(writewait a.txt job), opts) end)
    {:ok, _} = pid(c, 1)
    {:ok, _} = await(fn -> if row(c, "jc").state == "running", do: {:ok, 1} end, scaled(5_000))
    assert %{name: "w", copy: "+copy-1"} = row(c, "jc")
    # Another job of the worktree, alone, does not find the first one in its own copy.
    assert {:refused, {:copy_busy, "jc"}} = run(c, "jd", "box", ~w(exit 0), opts)
    assert {:ok, %{exit: 0}} = run(c, "je", "box", ~w(exit 0), alone: true)

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    # What the job is to fetch; the compare leaves it out.
    File.write!(Path.join(copy, "n.txt"), "job\n")
    File.write!(Path.join(c.dir, "fifo"), "0\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/jc.exit"), "0\n", scaled(5_000))
    jobs = start_supervised!({Jobs, c.opts})

    assert {:ok, %{job: "jc", end: {:exit, 0}}} = late(jobs)
    assert {:ok, %{state: "exited"} = row} = settled_as(jobs, "jc", "exited")
    assert Jobs.changed(row) == {:ok, %{count: 1, paths: ["a.txt"]}}
    assert {:ok, :done} = Jobs.fetch(jobs, "jc", sync_timeout: scaled(5_000))
    assert File.read!(Path.join(c.wt, "n.txt")) == "job\n"
    refute File.exists?(Path.join(c.dir, "box/copies/p/w/app_alpha/n.txt"))
  end

  # F-923, CopyPick.tla. A run `r` of box holds a numbered copy.
  describe "a run holds its numbered copy" do
    defp held(jobs, run), do: Jobs.Holds.get(state_of(jobs).db, run, "box")

    # Waits until the hold of `run` reads `state`, at each settle a cue asks for.
    defp held_as(jobs, run, state) do
      read = fn -> with %{state: ^state} = hold <- held(jobs, run), do: {:ok, hold} end
      await_cued(jobs, fn -> Jobs.cue(jobs, %{topic: :host}) end, read, scaled(10_000))
    end

    test "two runs never get one copy, and a run gets the same one again", c do
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "r", @box, ["+copy-2", "+copy-1"])
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "r", @box, ["+copy-1"])
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "q", @box, ["+copy-2", "+copy-1"])
      assert {:ok, "+copy-3"} = Jobs.hold(c.jobs, "s", @box, ["+copy-2", "+copy-1"])
      assert {:refused, {:not_numbered, "w"}} = Jobs.hold(c.jobs, "t", @box, ["w"])
      assert {:refused, :no_hold} = run(c, "q-1", "box", ~w(exit 0), run: "q", copy: "+copy-2")
      assert %{state: "refused"} = row(c, "q-1")
    end

    test "the store itself refuses a second run in a copy", c do
      {:ok, db} = Jobs.Table.open(Path.join(c.dir, "rule.db"))
      {:ok, "+copy-1"} = Jobs.Holds.take(db, Map.put(@box, :run, "r"), [])

      again =
        "INSERT INTO holds (run, host, project, copy, state, over) " <>
          "VALUES ('q', 'box', 'p', '+copy-1', 'held', 0)"

      assert {:badmatch, {:error, "UNIQUE" <> _}} =
               catch_error(CodingAgentFramework.Store.query(db, again, []))
    end

    test "a released copy is free, once no other process works for its run", c do
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r", @box, [])
      Task.await(Task.async(fn -> Jobs.release(c.jobs, "r") end), scaled(5_000))
      # This process still works for the run.
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "q", @box, ["+copy-1"])
      :ok = Jobs.release(c.jobs, "r")
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "s", @box, ["+copy-1"])
      assert {:refused, {:hold_ended, "done"}} = Jobs.hold(c.jobs, "r", @box, [])
    end

    test "an end whose caller died is fetched within the bound, from its own copy", c do
      jobs = bounded(c, scaled(60_000))
      c = %{c | jobs: jobs}
      dead_caller(c, ~w(writewait a.txt job))
      assert {:ok, %{state: "exited"}} = settled_as(jobs, "r-1", "exited")
      # The first settle starts the bound, and the second reads it.
      for _ <- 1..2, do: Jobs.cue(jobs, %{topic: :host})
      assert %{state: "held", until: until} = held(jobs, "r")
      assert is_integer(until)

      # Another run gets another copy, and its files are its own.
      assert {:ok, "+copy-2"} = Jobs.hold(jobs, "q", @box, ["+copy-1"])
      other = [run: "q", copy: "+copy-2"]
      assert {:ok, %{exit: 0}} = run(c, "q-1", "box", ~w(write a.txt other), other)

      assert {:ok, :done} = Jobs.fetch(jobs, "r-1", sync_timeout: scaled(5_000))
      assert File.read!(Path.join(c.wt, "a.txt")) == "job\n"
    end

    test "an end not fetched within the bound gives the copy up, and its fetch is refused", c do
      jobs = bounded(c, 1)
      c = %{c | jobs: jobs}
      dead_caller(c, ~w(writewait a.txt job))
      assert {:ok, %{state: "exited"}} = settled_as(jobs, "r-1", "exited")
      assert {:ok, _} = held_as(jobs, "r", "unfetched")

      assert {:ok, "+copy-1"} = Jobs.hold(jobs, "q", @box, ["+copy-1"])
      other = [run: "q", copy: "+copy-1"]
      assert {:ok, %{exit: 0}} = run(c, "q-1", "box", ~w(write a.txt other), other)

      before = File.read!(Path.join(c.wt, "a.txt"))
      assert {:refused, {:hold_ended, "unfetched"}} = Jobs.fetch(jobs, "r-1", [])
      assert File.read!(Path.join(c.wt, "a.txt")) == before
    end

    test "a run that ends with a job on a host not heard keeps its copy until that job's end",
         c do
      jobs = bounded(c, 1)
      c = %{c | jobs: jobs}
      under_way(c, ["wait"])
      File.write!(Path.join(c.dir, "down"), "")
      # The stop reaches no host, so its end is not known: the job is lost, not ended.
      assert {:ok, :asked} = Jobs.cancel(jobs, "r-1")
      :ok = Jobs.release(jobs, "r")
      assert {:ok, _} = held_as(jobs, "r", "lost")
      assert {:ok, "+copy-2"} = Jobs.hold(jobs, "q", @box, ["+copy-1"])

      File.rm!(Path.join(c.dir, "down"))
      assert {:ok, _} = held_as(jobs, "r", "ended")
      assert %{state: "canceled"} = row(c, "r-1")
      assert {:ok, "+copy-1"} = Jobs.hold(jobs, "s", @box, ["+copy-1"])
    end

    test "a run syncs nothing into its copy while an older job of it is open there", c do
      jobs = bounded(c, scaled(60_000))
      c = %{c | jobs: jobs}
      under_way(c, ["wait"])
      again = [run: "r", copy: "+copy-1"]
      File.write!(Path.join(c.wt, "later.txt"), "later\n")
      assert {:refused, {:copy_busy, "r-1"}} = run(c, "r-2", "box", ~w(exit 0), again)
      refute File.exists?(Path.join(c.dir, "box/copies/p/+copy-1/app_alpha/later.txt"))

      File.write!(Path.join(c.dir, "fifo"), "0\n")
      {:ok, _} = read_when(Path.join(c.dir, "box/jobs/r-1.exit"), "0\n", scaled(5_000))
      assert {:ok, %{state: "exited"}} = settled_as(jobs, "r-1", "exited")
      assert {:ok, %{id: "r-1", stale: nil}} = Jobs.result(jobs, "r")
    end

    test "a job that was stopped marks its copy, and one that exits does not", c do
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r", @box, [])
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "q", @box, ["+copy-1"])
      copies = state_of(c.opts[:copies]).db
      cut = fn copy -> Copies.Table.get(copies, {"box", "p", copy}).trees =~ ~s("cut":true) end
      assert {:ok, %{exit: 3}} = run(c, "q-1", "box", ~w(exit 3), run: "q", copy: "+copy-2")
      refute cut.("+copy-2")

      opts = [run: "r", copy: "+copy-1", timeout: 300]
      assert {:unknown, {:timeout, _}} = run(c, "r-1", "box", ["wait"], opts)
      assert cut.("+copy-1")
    end

    test "two runs of one worktree go side by side in two copies, and each keeps its own", c do
      both = [numbered: true, alone: true]
      # Run `q` has its copy already, so it takes no other one, though `+copy-1` is free.
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "q", @box, ["+copy-2"])
      first = Task.async(fn -> run(c, "r-1", "box", ["wait"], [run: "r"] ++ both) end)
      pid(c, 1)
      assert {:ok, %{exit: 0}} = run(c, "s-1", "box", ~w(exit 0), [run: "s"] ++ both)
      assert {:ok, %{exit: 0}} = run(c, "q-1", "box", ~w(exit 0), [run: "q"] ++ both)

      assert [%{copy: "+copy-1"}, %{copy: "+copy-3"}, %{copy: "+copy-2"}] =
               for(id <- ~w(r-1 s-1 q-1), do: row(c, id))

      assert {:ok, :asked} = Jobs.cancel(c.jobs, "r-1")
      Task.await(first, scaled(20_000))
    end

    test "a run takes the free copy that holds its worktree, and none whose turn is not free",
         c do
      other = Path.join(c.dir, "other")
      File.cp_r!(c.wt, other)

      in_copy = fn id, wt ->
        assert {:ok, %{exit: 0}} = run(%{c | wt: wt}, id, "box", ~w(exit 0), numbered: true)
        row(c, id).copy
      end

      ended = fn id ->
        :ok = Jobs.release(c.jobs, id)
        assert {:ok, _} = held_as(c.jobs, id, "done")
      end

      assert "+copy-1" = in_copy.("r-1", c.wt)
      assert "+copy-2" = in_copy.("q-1", other)
      Enum.each(~w(r-1 q-1), ended)

      # Both are free, and the second holds this worktree.
      assert "+copy-2" = in_copy.("q-2", other)
      ended.("q-2")

      for name <- ~w(+copy-1 +copy-2) do
        box = Map.merge(c.opts[:hosts]["box"], %{project: "p", name: name, tree: "app_alpha"})
        assert {:ok, :taken} = Copies.take(c.opts[:copies], box, "somebody")
      end

      assert "+copy-3" = in_copy.("q-3", other)
    end

    test "a run whose hold on the host ended gets no copy there, and nothing is sent", c do
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r-1", @box, [])
      :ok = Jobs.release(c.jobs, "r-1")
      assert {:ok, _} = held_as(c.jobs, "r-1", "done")

      assert {:refused, {:hold_ended, "done"} = why} =
               run(c, "r-1", "box", ~w(exit 0), numbered: true)

      assert Jobs.refusal_class(why) == :final
      assert %{state: "refused", began: nil} = row(c, "r-1")
      refute File.exists?(Path.join(c.dir, "box/copies/p"))
    end

    # Each reason a placement gives: `Hosts`' find, `Copies`' names, the grant's write and a hold.
    test "every refusal of a placement ends the run, marks its host, or bars the run from it" do
      run = [{:no_checkout, "p"}, {:bad_checkout, "p"}, {:bad_name, "p", ".."}, {:bad_tree, ".."}]

      pair = [
        {:no_facts, "a", ["/etc/caf"]},
        {:no_program, "a", [:dtach]},
        {:no_locale, "a", "C.UTF-8", "ANSI"},
        {:other_locale, "a"},
        {:old_rsync, "a"},
        {:old_git, "a"},
        {:other_netcat, "a"},
        {:no_host, "a"},
        :copy_busy,
        :held
      ]

      unknown = [{:unknown, {:timeout, 5_000}}, {:made_up, "/a/path"}, :made_up, {}, "text"]

      name = &if(is_tuple(&1), do: elem(&1, 0), else: &1)

      for why <- run do
        assert Jobs.refused_by({:placement, why}) == {:run, name.(why)}
        assert Jobs.refusal_class({:placement, why}) == :final
      end

      for why <- pair, do: assert(Jobs.refused_by({:placement, why}) == {:pair, name.(why)})
      for why <- unknown, do: assert(Jobs.refused_by({:placement, why}) == {:pair, :unknown})
      assert Jobs.refused_by({:placement, :host_away}) == {:host, :host_away}
      assert Jobs.refused_by({:start, :not_held}) == {:host, :not_held}

      for why <- [:host_away | pair ++ unknown],
          do: assert(Jobs.refusal_class({:placement, why}) == :wait)
    end

    test "the holds that ended go with the job history", c do
      stop_supervised!(Jobs)
      c = %{c | jobs: start_supervised!({Jobs, c.opts ++ [history_keep: 1]})}

      for n <- 1..3 do
        opts = [numbered: true, history: "k"]
        assert {:ok, %{exit: 0}} = run(c, "r-#{n}", "box", ~w(exit 0), opts)
        :ok = Jobs.release(c.jobs, "r-#{n}")
      end

      assert [nil, %{state: "done"}, %{state: "done"}] =
               for(n <- 1..3, do: held(c.jobs, "r-#{n}"))
    end

    defp bounded(c, bound) do
      stop_supervised!(Jobs)
      start_supervised!({Jobs, c.opts ++ [hold_bound: bound]})
    end

    # Job `r-1` of run `r`, running in its copy, its caller killed.
    defp under_way(c, argv) do
      opts = [run: "r", copy: "+copy-1", fetch: ["a.txt"]]

      {pid, ref} =
        spawn_monitor(fn ->
          {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r", @box, [])
          run(c, "r-1", "box", argv, opts)
        end)

      {:ok, _} = pid(c, 1)
      {:ok, _} = await(fn -> if row(c, "r-1").state == "running", do: {:ok, 1} end, scaled(5_000))
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
    end

    # The same, with the job ended since.
    defp dead_caller(c, argv) do
      under_way(c, argv)
      File.write!(Path.join(c.dir, "fifo"), "0\n")
      {:ok, _} = read_when(Path.join(c.dir, "box/jobs/r-1.exit"), "0\n", scaled(5_000))
    end
  end

  test "NoEditLost: an edit made in the worktree during the job is kept, as a conflict", c do
    args = ~w(writewait a.txt job)
    task = Task.async(fn -> run(c, "je", "box", args, fetch: ["a.txt", "n.txt"]) end)
    {:ok, _} = pid(c, 1)
    File.write!(Path.join(c.wt, "a.txt"), "edit\n")
    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:ok, %{exit: 0, fetch: {:conflict, ["a.txt"]}}} = Task.await(task, scaled(15_000))
    assert File.read!(Path.join(c.wt, "a.txt")) == "edit\n"
    assert File.read!(Path.join(c.dir, "box/copies/p/w/app_alpha/a.txt")) == "job\n"
    assert leftovers(c) == []
  end

  test "AnswerIsReal: a fetch cut by a drop answers unknown and leaves no temporary file", c do
    File.write!(Path.join(c.dir, "cut-fetch"), "")

    assert {:ok, %{exit: 0, fetch: {:unknown, {:fetch, {:ok, %{status: _}}}}}} =
             run(c, "jx", "box", ["big"], fetch: ["big.bin"], sync_timeout: 5_000)

    assert File.exists?(Path.join(c.dir, "down"))
    refute File.exists?(Path.join(c.wt, "big.bin"))
    assert leftovers(c) == []
  end

  # F-1016: only an agent's scope has a stop bound. A job's words stay what they were.
  test "a job runs in a scope of its own, with no stop bound", c do
    stop_supervised!(Jobs)
    hosts = %{"test" => %{programs: ScopeStandIn.programs(c.dir), dir: Path.join(c.dir, "ws")}}
    c = %{c | jobs: start_supervised!({Jobs, Keyword.put(c.opts, :hosts, hosts)})}
    assert {:ok, %{exit: 0}} = run(c, "s1", "test", ~w(exit 0))
    assert [options] = ScopeStandIn.options(c.dir)

    assert ["--user", "--scope", "--collect", "--quiet", "--expand-environment=no", unit] =
             options

    assert unit =~ ~r/^--unit=caf-[0-9a-f]+-s1$/
  end

  # F-312: a job starts at its lease's class's niceness, here and through the ssh host, else at
  # the default; the VM keeps its own.
  @tag :linux_proc
  test "a job runs at its class's niceness, or the default with none", c do
    vm = niceness(System.pid())
    stop_supervised!(Jobs)
    # A host whose programs name no nice still runs its jobs, at its launcher's niceness, and an
    # act says so.
    {:ok, bare} = Programs.new(host(), Map.delete(programs().paths, :nice))
    hosts = Map.put(c.opts[:hosts], "bare", %{programs: bare, dir: Path.join(c.dir, "bare")})
    acts_db = Path.join(c.dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "s1", host: "test", instance: "t"})
    opts = Keyword.put(c.opts, :hosts, hosts) ++ [nice: %{heavy: 12, default: 6}, acts: acts]
    c = %{c | jobs: start_supervised!({Jobs, opts})}

    # Each job's pid file is removed once it is read, so the next job's is the only one.
    for {id, host, opts, n} <- [
          {"n1", "test", heavy(), launched_nice(12)},
          {"n2", "box", [], launched_nice(6)},
          {"n3", "bare", heavy(), vm}
        ] do
      task = Task.async(fn -> run(c, id, host, ["wait"], opts) end)
      {:ok, [pid]} = pid(c, 1)
      assert niceness(pid) == n
      File.rm!(Path.join([c.dir, "pids", pid]))
      File.write!(Path.join(c.dir, "fifo"), "0\n")
      assert {:ok, %{exit: 0}} = Task.await(task, scaled(15_000))
    end

    assert {:ok, [%{target: "job:n3", act: "unlowered", outcome: "not_verified"}]} =
             Acts.rows(acts, actor: "jobs")

    assert niceness(System.pid()) == vm
  end

  test "JobEndsAtTimeout: the host ends a job at its timeout", c do
    assert {:unknown, {:timeout, %{fetch: :none}}} = run(c, "jt", "box", ["wait"], timeout: 500)
    {:ok, [pid]} = pid(c, 1)
    assert {:ok, :gone} = gone(pid)
  end

  test "JobEndsAtTimeout: with the connection down, the call answers dropped and the host still ends the job",
       c do
    task = Task.async(fn -> run(c, "jd", "box", ["wait"], timeout: 1_000) end)
    {:ok, [pid]} = pid(c, 1)
    File.write!(Path.join(c.dir, "down"), "")
    assert {:unknown, :dropped} = Task.await(task, scaled(15_000))
    assert {:ok, :gone} = gone(pid)
    assert File.read!(Path.join(c.dir, "box/jobs/jd.exit")) == "timeout\n"
    File.rm!(Path.join(c.dir, "down"))
    assert {:ok, %{job: "jd", end: {:unknown, :timeout}, fetch: :not_fetched}} = late(c.jobs)
    assert %{state: "timedout", late: "told"} = Enum.find(Jobs.rows(c.jobs), &(&1.id == "jd"))
    no_second(c.jobs)
  end

  describe "run history (F-369)" do
    test "a run with a history key writes one row at its end; past N per key and host the oldest go",
         c do
      stop_supervised!(Jobs)
      jobs = start_supervised!({Jobs, c.opts ++ [history_keep: 2]})
      c = %{c | jobs: jobs}
      suite = [history: "^mix test"]

      assert {:ok, %{exit: 0}} = run(c, "h1", "test", ~w(exit 0), suite)
      assert [row] = Jobs.history(jobs, "^mix test")
      assert %{key: "^mix test", host: "test", job: "h1", ended: "exited", code: 0} = row
      assert is_integer(row.duration) and row.duration >= 0
      assert is_integer(row.at)

      # A run with no key writes none; another key and another host keep rows of their own.
      assert {:ok, %{exit: 0}} = run(c, "h0", "test", ~w(exit 0))
      assert {:ok, %{exit: 0}} = run(c, "hb", "box", ~w(exit 0), suite)
      assert {:ok, %{exit: 0}} = run(c, "hk", "test", ~w(exit 0), history: "lint")

      assert {:ok, %{exit: 3}} = run(c, "h2", "test", ~w(exit 3), suite)
      assert {:ok, %{exit: 0}} = run(c, "h3", "test", ~w(exit 0), suite)

      assert [{"box", "hb", 0}, {"test", "h2", 3}, {"test", "h3", 0}] ==
               jobs
               |> Jobs.history("^mix test")
               |> Enum.map(&{&1.host, &1.job, &1.code})
               |> Enum.sort()

      assert [%{job: "hk"}] = Jobs.history(jobs, "lint")
    end

    test "a timeout is a row with no code; an end read late writes none", c do
      assert {:unknown, {:timeout, _}} =
               run(c, "ht", "box", ["wait"], timeout: 500, history: "suite")

      assert [%{job: "ht", ended: "timedout", code: nil}] = Jobs.history(c.jobs, "suite")

      task = Task.async(fn -> run(c, "hd", "box", ["wait"], timeout: 1_000, history: "suite") end)
      {:ok, _} = pid(c, 2)
      File.write!(Path.join(c.dir, "down"), "")
      assert {:unknown, :dropped} = Task.await(task, scaled(15_000))
      File.rm!(Path.join(c.dir, "down"))
      assert {:ok, %{job: "hd", end: {:unknown, :timeout}}} = late(c.jobs)
      assert [%{job: "ht"}] = Jobs.history(c.jobs, "suite")
    end

    test "a key that is not a name is refused before any row", c do
      assert {:refused, {:bad, :history}} = run(c, "hx", "test", ~w(exit 0), history: "")
      assert {:refused, {:bad, :history}} = run(c, "hy", "test", ~w(exit 0), history: :suite)
      assert row(c, "hx") == nil
    end
  end

  test "JobGoneAtEnd: a child the command left in its group is ended at the command's exit",
       c do
    assert {:ok, %{exit: 0}} = run(c, "jc", "box", ["child"])
    child = c.dir |> Path.join("child") |> File.read!() |> String.trim()
    assert {:ok, :gone} = gone(child)
  end

  test "AnswerIsReal: a dead socket with no exit file answers no_exit, never a code", c do
    task = Task.async(fn -> run(c, "jn", "box", ["wait"]) end)
    {:ok, [pid]} = pid(c, 1)
    ps = ["-o", "pgid=", "-p", pid]

    {:ok, %{status: 0, output: pgid}} =
      Shell.run(host(), program!(:ps), ps, timeout: scaled(5_000))

    # The wrapper leads the group, and its command line names this test's directory.
    {:ok, %{status: 0}} =
      Shell.run(host(), program!(:kill), ["-KILL", "--", "-" <> String.trim(pgid)],
        timeout: scaled(5_000)
      )

    assert {:unknown, :no_exit} = Task.await(task, scaled(15_000))
    assert %{state: "lost", code: nil} = Enum.find(Jobs.rows(c.jobs), &(&1.id == "jn"))
  end

  test "StartsOnSyncedCopy: a cut sync refuses the run, and nothing runs", c do
    File.write!(Path.join(c.dir, "down"), "")
    assert {:refused, {:sync, _}} = run(c, "js", "box", ~w(exit 0))
    assert File.ls!(Path.join(c.dir, "pids")) == []
    assert %{state: "refused"} = Enum.find(Jobs.rows(c.jobs), &(&1.id == "js"))
  end

  test "JobSettles: a restart ends the call, and the job's row is still settled and handed on",
       c do
    task = Task.async(fn -> run(c, "jr", "box", ["wait"]) end)
    {:ok, _} = pid(c, 1)

    {:ok, _} =
      await(
        fn -> if Enum.any?(Jobs.rows(c.jobs), &(&1.state == "running")), do: {:ok, 1} end,
        scaled(5_000)
      )

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    File.write!(Path.join(c.dir, "fifo"), "4\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/jr.exit"), "4\n", scaled(5_000))
    jobs = start_supervised!({Jobs, c.opts})

    assert {:ok, %{job: "jr", end: {:exit, 4}, fetch: :not_fetched}} = late(jobs)
    assert {:ok, %{state: "exited", code: 4, late: "told"}} = settled_as(jobs, "jr", "exited")
    no_second(jobs)
  end

  test "JobSettles: an exit file read empty reads unknown, never raises, and is read again",
       c do
    task = Task.async(fn -> run(c, "je", "box", ["wait"]) end)
    {:ok, _} = pid(c, 1)

    {:ok, _} =
      await(
        fn -> if Enum.any?(Jobs.rows(c.jobs), &(&1.state == "running")), do: {:ok, 1} end,
        scaled(5_000)
      )

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    exit = Path.join(c.dir, "box/jobs/je.exit")
    File.write!(Path.join(c.dir, "fifo"), "6\n")
    {:ok, _} = read_when(exit, "6\n", scaled(5_000))
    # The wrapper moves a whole file into place; an empty one stands in for a cut write.
    File.write!(exit, "")
    jobs = start_supervised!({Jobs, c.opts})

    assert {:unknown, _} = Jobs.settle(jobs, "je")
    assert %{state: "running"} = Enum.find(Jobs.rows(jobs), &(&1.id == "je"))
    File.write!(exit, "6\n")

    # `Jobs`' own settle, queued at its start, may write the end first; this one is then refused.
    case Jobs.settle(jobs, "je") do
      {:ok, row} -> assert %{state: "exited", code: 6} = row
      refused -> assert refused == {:refused, {:ended, "exited"}}
    end

    assert %{state: "exited", code: 6} = Enum.find(Jobs.rows(jobs), &(&1.id == "je"))
  end

  test "JobSettles: a late end the app could not store stays owed, and is handed again at a cue",
       c do
    task = Task.async(fn -> run(c, "jk", "box", ["wait"]) end)
    {:ok, _} = pid(c, 1)

    {:ok, _} =
      await(
        fn -> if Enum.any?(Jobs.rows(c.jobs), &(&1.state == "running")), do: {:ok, 1} end,
        scaled(5_000)
      )

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    File.write!(Path.join(c.dir, "fifo"), "5\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/jk.exit"), "5\n", scaled(5_000))
    File.write!(Path.join(c.dir, "unknown-once"), "")
    jobs = start_supervised!({Jobs, c.opts})

    # The first hand-on gets unknown, so the row stays owed and is handed again at a cue; the
    # second is stored, and the row is told. (A cue may already have come between the two.)
    assert {:ok, %{job: "jk", end: {:exit, 5}}} = late(jobs)
    assert {:ok, %{job: "jk", end: {:exit, 5}}} = late(jobs)
    state_of(jobs)
    assert %{state: "exited", late: "told"} = Enum.find(Jobs.rows(jobs), &(&1.id == "jk"))
    no_second(jobs)
  end

  # F-576, Job.tla: a job started by key. `Jobs` here wakes the test as the app wakes a starter.
  defp keyed(c) do
    stop_supervised!(Jobs)
    boot(c)
  end

  defp boot(c) do
    test = self()

    on_end = fn told ->
      send(test, {:ended, told})
      :ok
    end

    %{c | jobs: start_supervised!({Jobs, c.opts ++ [on_end: on_end]})}
  end

  defp start(c, key, args, opts \\ []) do
    # Each key has a copy of its own: two syncs of one copy take turns, and a held turn refuses.
    where = %{host: Keyword.get(opts, :host, "box"), project: "p", name: "w" <> key}

    opts =
      Keyword.merge([timeout: scaled(10_000), start_timeout: scaled(2_000), interval: 50], opts)

    Jobs.start(c.jobs, key, where, c.wt, [c.bash, Path.join(c.dir, "job") | args], opts)
  end

  defp ended(id) do
    assert_receive {:ended, %{job: ^id} = told}, scaled(15_000)
    told
  end

  defp running(c, id) do
    {:ok, _} =
      await(fn ->
        if match?({:ok, %{state: "running"}}, Jobs.read(c.jobs, id)), do: {:ok, :running}
      end)
  end

  test "Job: a start answers its id at once; its key is refused while live, free after", c do
    c = keyed(c)
    assert {:ok, id} = start(c, "k1", ["wait"], starter: "app-main", fetch: ["a.txt"])
    assert {:refused, {:live, ^id}} = start(c, "k1", ~w(exit 0))
    assert {:ok, other} = start(c, "k2", ~w(exit 0))
    assert %{reason: "done"} = ended(other)
    running(c, id)
    File.write!(Path.join(c.dir, "fifo"), "0\n")

    assert %{key: "k1", starter: "app-main", reason: "done", read: read} = ended(id)
    assert %{exit: 0, fetch: %{"fetched" => ["a.txt"]}, state: "exited"} = read
    assert String.ends_with?(read.log, ".log")
    assert {:ok, ^read} = Jobs.read(c.jobs, id)

    assert {:ok, again} = start(c, "k1", ~w(exit 0))
    assert again != id
    assert %{reason: "done"} = ended(again)
    # One wake per end: a cue finds nothing left to tell.
    Jobs.cue(c.jobs, %{topic: :host})
    state_of(c.jobs)
    refute_received {:ended, _}
  end

  test "Job: each end has its reason", c do
    c = keyed(c)
    {:ok, lost} = start(c, "l", ["wait"])
    running(c, lost)
    {:ok, [pid]} = pid(c, 1)
    # The wrapper's group killed from outside: no exit file is written.
    {group, 0} = System.cmd(program!(:ps), ["-o", "pgid=", "-p", pid])
    {_, 0} = System.cmd(program!(:kill), ["-KILL", "-" <> String.trim(group)])
    assert %{reason: "host_lost", read: %{state: "lost"}} = ended(lost)

    {:ok, failed} = start(c, "f", ~w(exit 3))
    assert %{reason: "failed", read: %{exit: 3}} = ended(failed)
    {:ok, timeout} = start(c, "t", ["wait"], timeout: 500)
    assert %{reason: "timeout", read: %{exit: nil}} = ended(timeout)
    {:ok, never} = start(c, "n", ~w(exit 0), host: "nowhere")
    assert %{reason: "not_run", read: %{state: "refused", fetch: fetch}} = ended(never)
    assert %{"not_fetched" => _} = fetch
  end

  test "Job: a cancel by id ends the job canceled", c do
    c = keyed(c)
    {:ok, id} = start(c, "c", ["wait"])
    running(c, id)
    assert {:ok, :asked} = Jobs.cancel(c.jobs, id)
    assert %{reason: "canceled", read: %{state: "canceled"}} = ended(id)
  end

  test "Job: a restart mid-run settles the row, wakes once, and reads the same after", c do
    c = keyed(c)
    {:ok, id} = start(c, "r", ["wait"], fetch: ["a.txt"])
    running(c, id)
    stop_supervised!(Jobs)
    File.write!(Path.join(c.dir, "fifo"), "0\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/#{id}.exit"), "0\n", scaled(5_000))

    c = boot(c)
    Jobs.cue(c.jobs, %{topic: :host})
    assert %{reason: "done", read: read} = ended(id)
    assert %{exit: 0, fetch: %{"not_fetched" => "late"}} = read

    # A restart between the tell and its mark tells again, which the app's Mailbox key drops
    # (Job.tla's `Tell`, `Woken`); once marked, no restart tells again.
    woke = fn -> if Enum.any?(Jobs.rows(c.jobs), &(&1.woke == "told")), do: {:ok, :told} end
    {:ok, _} = await(woke)
    c = keyed(c)
    assert {:ok, ^read} = Jobs.read(c.jobs, id)
    Jobs.cue(c.jobs, %{topic: :host})
    state_of(c.jobs)
    refute_received {:ended, _}
  end

  test "Job: a timeout over an hour is taken, one over a day refused", c do
    c = keyed(c)
    assert {:ok, id} = start(c, "h", ~w(exit 0), timeout: 2 * 3_600_000)
    assert %{reason: "done"} = ended(id)
    too_long = Jobs.max_timeout() + 1
    assert {:refused, {:bad, :timeout}} = start(c, "d", ~w(exit 0), timeout: too_long)
    assert {:refused, {:bad, :key}} = start(c, "", ~w(exit 0))
  end

  # A restart ends the fetch's call before it removes its temporary folder; the stand-in for
  # that is the folder left under the worktree of a row whose job had ended.
  test "JobSettles: a restart leaves no fetch folder under a row's worktree, and no other", c do
    assert {:ok, %{exit: 0}} = run(c, "jw", "test", ~w(exit 0))
    stop_supervised!(Jobs)

    other = Path.join(c.dir, "other-wt")
    inside = [".caf-fetch-12345/part", ".caf-fetch-7/d/x"]
    keep = [".caf-fetch-x/y", "sub/.caf-fetch-3/z", "caf-fetch-4/z", "a.txt"]

    for f <- inside ++ keep, do: write_whole_in(c.wt, f)
    write_whole_in(other, ".caf-fetch-9/z")

    jobs = start_supervised!({Jobs, c.opts})
    state_of(jobs)

    assert Path.wildcard(Path.join(c.wt, ".caf-fetch-[0-9]*"), match_dot: true) == []
    for f <- keep, do: assert(File.exists?(Path.join(c.wt, f)))
    assert File.exists?(Path.join(other, ".caf-fetch-9/z"))
  end

  test "JobSettles: a row left asked is handed on once as interrupted, across two restarts", c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))

    :ok =
      Jobs.Table.put(db, %{
        id: "ja",
        host: "test",
        project: "p",
        name: "w",
        state: "asked",
        worktree: c.wt
      })

    jobs = start_supervised!({Jobs, c.opts})
    assert {:ok, %{job: "ja", end: {:refused, :interrupted}, fetch: :not_fetched}} = late(jobs)
    assert %{state: "interrupted", late: "told"} = Enum.find(Jobs.rows(jobs), &(&1.id == "ja"))
    assert File.ls!(Path.join(c.dir, "pids")) == []
    no_second(jobs)

    stop_supervised!(Jobs)
    jobs = start_supervised!({Jobs, c.opts})
    no_second(jobs)
    assert %{state: "interrupted", late: "told"} = Enum.find(Jobs.rows(jobs), &(&1.id == "ja"))
  end

  # No part cues `Jobs`: an end owed is handed again on its own interval, and each write of a
  # row is announced on `jobs`.
  test "JobSettles: on its interval an owed end is handed again with no cue, and each write cues",
       c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    row = %{id: "ji", host: "test", project: "p", name: "w", state: "exited", code: 4}
    :ok = Jobs.Table.put(db, Map.merge(row, %{late: "owed", worktree: c.wt}))
    File.write!(Path.join(c.dir, "unknown-once"), "")
    test = self()
    start_supervised!({Jobs, c.opts ++ [interval: 50, notify: &send(test, {:cue, &1})]})

    assert_receive {:late, %{job: "ji", end: {:exit, 4}}}
    assert_receive {:late, %{job: "ji", end: {:exit, 4}}}
    assert_receive {:cue, %{topic: "jobs", ids: ["ji"]}}
    {:ok, _} = await(fn -> ok_told(db, "ji") end, scaled(5_000))
  end

  # A start writes the rows the stop cut. Each is cued as it is then: the `Tracker` reads only
  # the rows a cue names, so no other job's cue shows them (F-905).
  test "a start cues each row it marks owed", c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    row = %{id: "jr", host: "test", project: "p", name: "w", state: "running", worktree: c.wt}
    :ok = Jobs.Table.put(db, row)
    test = self()
    notify = fn cue -> send(test, {:cue, cue, Jobs.Table.get(db, "jr")}) end
    start_supervised!({Jobs, c.opts ++ [notify: notify]})

    assert_receive {:cue, first, seen}, scaled(5_000)
    assert %{topic: "jobs", ids: ["jr"]} = first
    assert %{state: "running", late: "owed"} = seen
  end

  test "a start's own writes are cued first, then every row by one cue with no ids", c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))

    for n <- 1..5 do
      row = %{id: "js#{n}", host: "test", project: "p", name: "w", state: "running"}
      :ok = Jobs.Table.put(db, Map.put(row, :worktree, c.wt))
    end

    test = self()
    pid = start_supervised!({Jobs, c.opts ++ [notify: &send(test, {:cue, &1})]})
    state_of(pid)
    marked = for _ <- 1..5, do: assert_receive({:cue, %{ids: [_]}})
    assert Enum.sort(for {:cue, %{ids: [id]}} <- marked, do: id) == ~w(js1 js2 js3 js4 js5)
    whole = %{topic: "jobs"}
    assert_received {:cue, ^whole}
    refute_received {:cue, ^whole}
  end

  # F-760, `Copy.tla`'s `GiveBackKept`: a store from before F-746 holds turns marked `starting`
  # for rows that never started. At its start, once its rows are settled, `Jobs` gives back the
  # turn of a row of its own that owes nothing, and leaves every other one.
  test "GiveBackKept: at its start Jobs gives back a kept turn whose row owes nothing", c do
    stop_supervised!(Jobs)
    {:ok, jobs_db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    {:ok, copies_db} = Copies.Table.open(Path.join([c.dir, "copies", "copies.db"]))
    row = %{host: "test", project: "p", name: "w", worktree: c.wt}

    for {id, state, late} <- [{"k1", "interrupted", "told"}, {"k2", "starting", nil}],
        do: :ok = Jobs.Table.put(jobs_db, Map.merge(row, %{id: id, state: state, late: late}))

    :ok = Jobs.Table.put(jobs_db, Map.merge(row, %{id: "k5", state: "refused", late: "told"}))
    until = System.os_time(:millisecond) + 600_000

    # w1 owes nothing; w2's row is owed; w3's holder has no row; w4 is a service's; w5 is a cut
    # sync's, which keeps its `until`.
    for {name, holder, state} <- [
          {"w1", "k1", "starting"},
          {"w2", "k2", "starting"},
          {"w3", "k3", "starting"},
          {"w4", "service:x", "starting"},
          {"w5", "k5", "cut"}
        ] do
      fields = %{holder: holder, state: state, until: if(state == "cut", do: until)}
      :ok = Copies.Table.put(copies_db, {"box", "p", name}, fields)
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # The give-back runs before the start answers any call.
        state_of(start_supervised!({Jobs, c.opts}))
      end)

    turns = Map.new(Copies.turns(c.opts[:copies]), &{&1.name, &1})
    assert %{state: "free", holder: nil} = turns["w1"]
    assert %{state: "starting", holder: "k2"} = turns["w2"]
    assert %{state: "starting", holder: "k3"} = turns["w3"]
    assert %{state: "starting", holder: "service:x"} = turns["w4"]
    assert %{state: "cut", holder: "k5", until: ^until} = turns["w5"]
    assert log =~ "Jobs: gave back the turn of box:p/w1 kept for k1, settled"
    assert log =~ ~s(Jobs: left the starting turn of box:p/w2 for k2: {:owed, "starting", "owed"})
    assert log =~ "Jobs: left the starting turn of box:p/w3 for k3: :no_row"
    refute log =~ "service:x"
    refute log =~ "box:p/w5"
  end

  defp ok_told(db, id),
    do: if(match?(%{late: "told"}, Jobs.Table.get(db, id)), do: {:ok, id})

  test "JobSettles: a file made before the worktree column gains it on open", c do
    path = Path.join(c.dir, "old.db")
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      CREATE TABLE jobs (id TEXT PRIMARY KEY, host TEXT NOT NULL, project TEXT NOT NULL,
        name TEXT NOT NULL, state TEXT NOT NULL, code INTEGER, start_until INTEGER,
        deadline INTEGER, late TEXT);
      INSERT INTO jobs (id, host, project, name, state) VALUES ('jo', 'h', 'p', 'n', 'exited');
      """)

    Exqlite.Sqlite3.close(db)
    {:ok, db} = Jobs.Table.open(path)
    assert %{id: "jo", worktree: nil} = Jobs.Table.get(db, "jo")
    assert {:ok, _} = Jobs.Table.open(path)
  end

  # Schedule.tla: `Jobs` under a `Scheduler` of `resources`, which reads the job rows through
  # `Jobs.Work` and is cued by each write of a row, as the embedding app wires them.
  defp leased(c, resources, more \\ []) do
    stop_supervised!(Jobs)
    {:ok, work} = Jobs.Work.open(c.opts[:dir])
    db = Path.join(c.dir, "leases.db")
    holders = %{"job" => &Jobs.Work.states(work, &1)}
    opts = [db: db, host: "test", resources: resources, holders: holders] ++ more
    scheduler = start_supervised!({Scheduler, opts})
    notify = &Scheduler.cue(scheduler, &1)
    jobs = start_supervised!({Jobs, c.opts ++ [scheduler: scheduler, notify: notify]})
    %{c | jobs: jobs} |> Map.put(:scheduler, scheduler)
  end

  defp heavy(module \\ "p"), do: [lease: %{class: :heavy, module: module, units: %{"slot" => 1}}]

  defp row(c, id), do: Enum.find(Jobs.rows(c.jobs), &(&1.id == id))

  defp lease_of(c, id),
    do: Enum.find(Scheduler.leases(c.scheduler), &(&1.request_id == "job:" <> id))

  defp released(c, id) do
    await(fn -> if lease_of(c, id).released_at, do: {:ok, lease_of(c, id)} end, scaled(5_000))
  end

  test "NoRunUnleased: a job asks for its lease first, runs under it, and its end releases it",
       c do
    c = leased(c, %{"slot" => 1})
    assert {:refused, {:bad, :lease}} = run(c, "jl0", "test", ~w(exit 0))
    assert row(c, "jl0") == nil

    assert {:ok, %{exit: 0}} = run(c, "jl", "test", ~w(exit 0), heavy())
    lease = lease_of(c, "jl")
    assert %{outcome: "granted", class: "heavy", holder: {"job", "jl"}} = lease
    assert %{state: "exited", lease: id} = row(c, "jl")
    assert id == lease.id
    assert {:ok, %{released_by: "monitor"}} = released(c, "jl")
  end

  # F-921, LostJob.tla's `Orphan`: the wrapper of a job is killed alone, and its command ignores
  # the terminal's hang-up. Answers once the wrapper's socket is gone, with the command's pid.
  # The pid file comes before the command's trap, and a hang-up between the two ends it. So this
  # waits for the file that comes after the trap.
  defp orphaned(c, id) do
    deaf = Path.join(c.dir, "deaf")
    {:ok, _} = await(fn -> if File.exists?(deaf), do: {:ok, :deaf} end, scaled(5_000))
    {:ok, [pid]} = pid(c, 1)
    base = Path.join(c.dir, "ws/jobs/#{id}")
    [wrapper | _] = (base <> ".pid") |> File.read!() |> String.split()
    kill(wrapper, "-KILL")
    {:ok, _} = await(fn -> if not File.exists?(base <> ".sock"), do: {:ok, :gone} end)
    pid
  end

  test "RunningHoldsRoom: a job whose wrapper died alone holds its lease while its command runs",
       c do
    c = leased(c, %{"slot" => 1})
    job = Task.async(fn -> run(c, "jo", "test", ["deaf"], heavy()) end)
    pid = orphaned(c, "jo")

    assert {:ok, %{state: "running"}} = settled_as(c.jobs, "jo", "running")
    assert lease_of(c, "jo").released_at == nil
    assert alive?(pid)

    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:unknown, :no_exit} = Task.await(job, scaled(15_000))
    assert %{state: "lost"} = row(c, "jo")
    assert {:ok, _} = released(c, "jo")
  end

  test "OldStops: a cancel ends the command of a job whose wrapper died alone", c do
    c = leased(c, %{"slot" => 1})
    job = Task.async(fn -> run(c, "jk", "test", ["deaf"], heavy()) end)
    pid = orphaned(c, "jk")

    # The command ignores TERM too, so the KILL after it is what ends it.
    assert {:ok, :asked} = Jobs.cancel(c.jobs, "jk")
    assert {:unknown, _canceled} = Task.await(job, scaled(15_000))
    assert {:ok, :gone} = gone(pid)
    assert %{state: "canceled"} = row(c, "jk")
    assert {:ok, _} = released(c, "jk")
  end

  test "OrphanEnds: a job whose wrapper died alone is ended at its timeout, not before", c do
    c = leased(c, %{"slot" => 1})
    job = Task.async(fn -> run(c, "jt", "test", ["deaf"], heavy()) end)
    pid = orphaned(c, "jt")
    # The call ends, as with a restart, so the row is owed and the settle reads it.
    Task.shutdown(job, :brutal_kill)
    {:ok, _} = await(fn -> if row(c, "jt").late == "owed", do: {:ok, :owed} end)

    settle = fn ->
      Jobs.cue(c.jobs, %{topic: :host})
      idle = &match?({:ok, %{work: nil, queued: []}}, &1)
      await(fn -> if idle.(Jobs.host_work(c.jobs)), do: {:ok, :done} end)
    end

    assert {:ok, :done} = settle.()
    assert %{state: "running", cancel: nil} = row(c, "jt")
    assert alive?(pid)

    # Its deadline has passed, by more than the grace.
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    :ok = Jobs.Table.put(db, %{Jobs.Table.get(db, "jt") | deadline: 0})
    assert {:ok, %{job: "jt", end: {:unknown, :timeout}}} = late(c.jobs)
    assert {:ok, :gone} = gone(pid)
    assert %{state: "timedout", cancel: nil} = row(c, "jt")
    assert {:ok, _} = released(c, "jt")
  end

  test "RefusedIsNotFailed: a refused lease is a row that says why and when, and nothing runs",
       c do
    c = leased(c, %{"slot" => 1}, queue_bound: 0)
    assert {:refused, {:lease, {:queue_full, at}}} = run(c, "jq", "test", ~w(exit 0), heavy())
    assert %{state: "refused", reason: "queue_full", retry_at: ^at, lease: nil} = row(c, "jq")
    assert File.ls!(Path.join(c.dir, "pids")) == []
    # A refusal is answered, not owed: nothing is handed on later.
    no_second(c.jobs)
  end

  test "CapacityHolds: a second heavy run waits for the slot, and runs once the first ends", c do
    c = leased(c, %{"slot" => 1})
    first = Task.async(fn -> run(c, "jh1", "test", ["wait"], heavy("a")) end)
    {:ok, _} = pid(c, 1)
    second = Task.async(fn -> run(c, "jh2", "test", ~w(exit 0), heavy("b")) end)
    {:ok, _} = await(fn -> if row(c, "jh2"), do: {:ok, :asked} end, scaled(5_000))
    assert %{state: "asked"} = row(c, "jh2")
    assert lease_of(c, "jh2") == nil

    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(15_000))
    assert {:ok, %{exit: 0}} = Task.await(second, scaled(15_000))
    assert lease_of(c, "jh2").id > lease_of(c, "jh1").id
  end

  test "GangAtomic: a landing takes its slot and its lock in one lease, or none of them", c do
    c = leased(c, %{"slot" => 1, "land:p" => 1})
    heavy = Task.async(fn -> run(c, "jg1", "test", ["wait"], heavy()) end)
    {:ok, _} = pid(c, 1)
    units = %{"slot" => 1, "land:p" => 1}
    landing = [lease: %{class: :landing, module: "p", units: units}]
    land = Task.async(fn -> run(c, "jg2", "test", ~w(exit 0), landing) end)
    {:ok, _} = await(fn -> if row(c, "jg2"), do: {:ok, :asked} end, scaled(5_000))

    # The lock is free, but the slot is not: the landing holds neither while it waits.
    held = fn -> Enum.filter(Scheduler.leases(c.scheduler), &is_nil(&1.released_at)) end
    assert [%{request_id: "job:jg1", units: %{"slot" => 1}}] = held.()

    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:ok, %{exit: 0}} = Task.await(heavy, scaled(15_000))
    assert {:ok, %{exit: 0}} = Task.await(land, scaled(15_000))
    assert %{class: "landing", units: ^units} = lease_of(c, "jg2")
  end

  test "NoRunUnleased: a wrapper that finds its fence taken runs nothing", c do
    c = leased(c, %{"slot" => 1})
    # A late start's stand-in: `Jobs` took the fence before the wrapper came to it.
    File.mkdir_p!(Path.join(c.dir, "ws/jobs"))
    File.touch!(Path.join(c.dir, "ws/jobs/jf.exit.fence"))
    assert {:unknown, :no_exit} = run(c, "jf", "test", ~w(exit 0), heavy())
    assert File.ls!(Path.join(c.dir, "pids")) == []
    assert %{state: "lost"} = row(c, "jf")
    assert {:ok, _} = released(c, "jf")
  end

  test "NoRunUnleased: a cut start is settled never run only once Jobs took its fence", c do
    c = leased(c, %{"slot" => 2})
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    base = %{host: "test", project: "p", name: "w", worktree: c.wt, late: "owed", start_until: 0}
    # Neither start landed: `Jobs` takes the fence, so a start landing later runs nothing.
    :ok = Jobs.Table.put(db, Map.merge(base, %{id: "jn", state: "starting", lease: 1}))
    # The wrapper took the fence, and left no exit file: the job ran, and was lost.
    :ok = Jobs.Table.put(db, Map.merge(base, %{id: "jt", state: "starting", lease: 2}))
    File.mkdir_p!(Path.join(c.dir, "ws/jobs/jt.exit.fence"))

    jobs = start_supervised!({Jobs, c.opts})
    assert {:ok, %{state: "refused"}} = settled_as(jobs, "jn", "refused")
    assert File.regular?(Path.join(c.dir, "ws/jobs/jn.exit.fence"))
    assert {:ok, %{state: "lost"}} = await(fn -> settled(jobs, "jt") end, scaled(5_000))
  end

  # A cut start is read only once its `start_timeout:` has passed, so these tests wait all of it.
  @subject_start 2_000

  # F-922, RemotePlace.tla's `Fence`: the first read that takes a cut start's fence ends the run.
  # Read once more, the fence would say that the job started, or be read until the run's bound.
  test "a cut start is refused by the first read that takes its fence", c do
    c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
    File.touch!(Path.join(c.dir, "cut-start"))
    opts = Keyword.merge(heavy(), timeout: scaled(10_000), start_timeout: @subject_start)

    assert {:refused, {:start, :not_held}} = run(c, "jq", "box", ~w(exit 0), opts)
    assert File.read!(Path.join(c.dir, "revokes")) == "0\n"
    assert %{state: "refused"} = row(c, "jq")
    assert File.ls!(Path.join(c.dir, "pids")) == []
    assert {:ok, _} = released(c, "jq")
  end

  # F-922, RemotePlace.tla's `FenceCut`: on a loaded host the answer of the read that took the
  # fence may be cut. The next read finds a fence, and it is `Jobs`' own.
  test "StartedRan: a cut start whose fence was taken unheard is read as never run", c do
    c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
    File.touch!(Path.join(c.dir, "cut-start"))
    File.touch!(Path.join(c.dir, "cut-revoke"))

    opts = Keyword.merge(heavy(), timeout: scaled(10_000), start_timeout: @subject_start)
    assert {:refused, {:start, :not_held}} = run(c, "jo", "box", ~w(exit 0), opts)
    assert File.exists?(Path.join(c.dir, "revoke-cut"))
    assert File.read!(Path.join(c.dir, "revokes")) == "0\n"
    assert %{state: "refused"} = row(c, "jo")
    assert File.ls!(Path.join(c.dir, "pids")) == []
    assert {:ok, _} = released(c, "jo")

    # The start lands after all: its wrapper is kept out by the fence, as by its own kind.
    fence = Path.join(c.dir, "box/jobs/jo.exit.fence")
    assert {_, 1} = System.cmd(program!(:mkdir), [fence], stderr_to_stdout: true)
  end

  # F-728, Job.tla's ReadsAnswered: the settle reads an owed row's job on its host in a work of
  # its own, so `Jobs` answers a read while that work waits on the host, and records the end the
  # work read once the host answers.
  test "ReadsAnswered: a read answers while the host work waits, and the end it read is recorded",
       c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    row = %{id: "jh", host: "box", project: "p", name: "w", state: "running", worktree: c.wt}
    :ok = Jobs.Table.put(db, Map.put(row, :late, "owed"))
    File.mkdir_p!(Path.join(c.dir, "box/jobs"))
    File.write!(Path.join(c.dir, "box/jobs/jh.exit"), "3\n")
    File.write!(Path.join(c.dir, "hold"), "")
    jobs = start_supervised!({Jobs, c.opts})

    held = fn -> if File.exists?(Path.join(c.dir, "held")), do: {:ok, :held} end
    {:ok, :held} = await(held, scaled(5_000))
    assert {:ok, %{work: :settle}} = Jobs.host_work(jobs)
    assert {:ok, %{id: "jh", state: "running"}} = Jobs.read(jobs, "jh")
    # The read answered before the work's own bound ended its wait on the host.
    refute File.exists?(Path.join(c.dir, "cut"))

    File.rm!(Path.join(c.dir, "hold"))
    assert {:ok, %{job: "jh", end: {:exit, 3}}} = late(jobs)
    assert {:ok, %{state: "exited", code: 3, late: "told"}} = Jobs.row(jobs, "jh")
  end

  defp settled(jobs, id) do
    case Jobs.settle(jobs, id) do
      {:ok, %{state: "lost"}} = lost -> lost
      _ -> nil
    end
  end

  test "JobSettles: a caller that ends while its lease is queued leaves its row interrupted", c do
    c = leased(c, %{"slot" => 1})
    first = Task.async(fn -> run(c, "jc1", "test", ["wait"], heavy()) end)
    {:ok, _} = pid(c, 1)
    caller = Task.async(fn -> run(c, "jc2", "test", ~w(exit 0), heavy()) end)
    {:ok, _} = await(fn -> if row(c, "jc2"), do: {:ok, :asked} end, scaled(5_000))
    Task.shutdown(caller, :brutal_kill)

    assert {:ok, %{job: "jc2", end: {:refused, :interrupted}}} = late(c.jobs)
    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(15_000))
    # Its request was refused once its caller died, and never granted (F-276): a row when it
    # was queued first, none when the Scheduler read the call after the kill (F-306).
    case lease_of(c, "jc2") do
      nil -> :ok
      row -> assert %{outcome: "refused", reason: "caller_gone"} = row
    end
  end

  describe "a busy store (F-469)" do
    # Another connection holds the jobs file's write lock past `Store.busy_bound/0`: a cue's
    # settle and an interval's tick are skipped and counted, `Jobs` lives on, a call answers
    # `store_busy`, and the next cue hands the late end on and writes it told.
    test "a cue's settle and a tick are skipped, a call answers store_busy, the next cue settles",
         c do
      stop_supervised!(Jobs)
      path = Path.join(c.opts[:dir], "jobs.db")
      {:ok, db} = Jobs.Table.open(path)
      # An end already written, whose hand-on a crash cut: the settle hands it on and writes it.
      row = %{id: "jl", host: "test", project: "p", name: "w", worktree: c.wt, start_until: 0}
      :ok = Jobs.Table.put(db, Map.merge(row, %{state: "lost", late: "owed"}))
      Exqlite.Sqlite3.close(db)
      # The start's own settle hands it on; it is owed again for the cue under the hold.
      jobs = start_supervised!({Jobs, c.opts ++ [interval: 60_000]})
      assert_receive {:late, %{job: "jl"}}, scaled(10_000)
      state_of(jobs)
      {:ok, db} = Jobs.Table.open(path)
      :ok = Jobs.Table.put(db, %{Jobs.Table.get(db, "jl") | late: "owed"})
      Exqlite.Sqlite3.close(db)

      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(path) end)

      skips =
        skips_of(jobs, "Jobs", fn ->
          Jobs.cue(jobs, %{topic: :host})
          assert %{busy: %{skipped: 1, streak: 1}} = :sys.get_state(jobs, scaled(30_000))
          send(jobs, :tick)
          assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(jobs, scaled(30_000))
        end)

      assert skips == 1
      assert {:unknown, :store_busy} = run(%{c | jobs: jobs}, "jx", "test", ~w(exit 0))

      :ok = CodingAgentFramework.Store.let_go(held)
      # Each skipped settle told the app before its write met the lock: a late end is handed on
      # at least once, as after a crash.
      Jobs.cue(jobs, %{topic: :host})
      assert %{busy: %{skipped: 2, streak: 0}} = :sys.get_state(jobs, scaled(30_000))
      assert %{late: "told"} = row(%{c | jobs: jobs}, "jl")
    end

    # F-810: the lock is held through the start. The start's settle is skipped and counted, and
    # so is the first `:tick`, which `Reader.loop/1` sends at once with an interval: it is in the
    # mailbox before the state read. `Jobs` lives on; once the lock is gone, a cue hands the
    # late end on and writes it told.
    test "the start's settle meets a busy store, is skipped, and the next cue settles", c do
      stop_supervised!(Jobs)
      path = Path.join(c.opts[:dir], "jobs.db")
      {:ok, db} = Jobs.Table.open(path)
      row = %{id: "js", host: "test", project: "p", name: "w", worktree: c.wt, start_until: 0}
      :ok = Jobs.Table.put(db, Map.merge(row, %{state: "lost", late: "owed"}))
      Exqlite.Sqlite3.close(db)
      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(path) end, scaled(10_000))

      {jobs, log} =
        ExUnit.CaptureLog.with_log(fn ->
          jobs = start_supervised!({Jobs, c.opts ++ [interval: 60_000]})
          assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(jobs, scaled(30_000))
          jobs
        end)

      assert log =~ "Jobs skipped a tick"
      assert %{late: "owed"} = row(%{c | jobs: jobs}, "js")
      :ok = CodingAgentFramework.Store.let_go(held)
      Jobs.cue(jobs, %{topic: :host})
      assert_receive {:late, %{job: "js"}}, scaled(10_000)
      assert %{busy: %{streak: 0}} = :sys.get_state(jobs, scaled(30_000))
      assert %{late: "told"} = row(%{c | jobs: jobs}, "js")
    end

    # F-810: the marks are a guarded step of their own. Two earlier `asked` rows: the start marks
    # both, hands the first one's end on and writes it told, then the second one's told write
    # meets a trigger that aborts it with SQLite's busy text. The settle goes back, the marks do
    # not. The first `:tick` (`Reader.loop/1` sends it at once) settles again and meets the same
    # trigger: the second is handed on once per pass, the first only once. After the trigger,
    # the next cue hands on only the second, and the first still reads told.
    test "a busy write after the marks keeps them: an end handed on is not handed on again", c do
      stop_supervised!(Jobs)
      path = Path.join(c.opts[:dir], "jobs.db")
      {:ok, db} = Jobs.Table.open(path)
      row = %{host: "test", project: "p", name: "w", worktree: c.wt, start_until: 0}

      for id <- ["r1", "r2"],
          do: :ok = Jobs.Table.put(db, Map.merge(row, %{id: id, state: "asked"}))

      CodingAgentFramework.Store.query(
        db,
        "CREATE TRIGGER cut BEFORE INSERT ON jobs WHEN NEW.id = 'r2' AND NEW.late = 'told' " <>
          "BEGIN SELECT RAISE(ABORT, 'database is locked'); END",
        []
      )

      {jobs, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          jobs = start_supervised!({Jobs, c.opts ++ [interval: 60_000]})
          assert %{marks: [], busy: %{streak: 2}} = :sys.get_state(jobs, scaled(30_000))
          jobs
        end)

      assert_received {:late, %{job: "r1"}}
      assert_received {:late, %{job: "r2"}}
      assert_received {:late, %{job: "r2"}}
      refute_received {:late, _}
      CodingAgentFramework.Store.query(db, "DROP TRIGGER cut", [])
      Exqlite.Sqlite3.close(db)
      Jobs.cue(jobs, %{topic: :host})
      assert_receive {:late, %{job: "r2"}}, scaled(10_000)
      assert %{busy: %{streak: 0}} = :sys.get_state(jobs, scaled(30_000))
      refute_received {:late, %{job: "r1"}}
      c = %{c | jobs: jobs}
      assert %{state: "interrupted", late: "told"} = row(c, "r1")
      assert %{late: "told"} = row(c, "r2")
    end

    # F-920, LostJob.tla's `LostIsGiven`: what a restart finds of a run whose job was lost. The
    # request not sent ends with the restart, so the lost job is the run's end; a newer job that
    # was sent holds the end itself.
    test "a restart gives a run whose job was lost its one end", c do
      stop_supervised!(Jobs)
      {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
      base = %{host: "test", project: "p", name: "w", worktree: c.wt, late: "owed"}
      sent = Map.merge(base, %{began: 1, start_until: 0})
      lost = Map.merge(sent, %{state: "lost", lease: 1})
      :ok = Jobs.Table.put(db, Map.merge(lost, %{id: "qa", run: "q"}))
      asked = %{id: "qb", run: "q", state: "asked", late: nil}
      :ok = Jobs.Table.put(db, Map.merge(base, asked))
      passed = %{id: "sa", run: "s", stale: 2, late: "stale"}
      :ok = Jobs.Table.put(db, Map.merge(lost, passed))
      newer = %{id: "sb", run: "s", state: "exited", code: 0, lease: 2}
      :ok = Jobs.Table.put(db, Map.merge(sent, newer))
      Exqlite.Sqlite3.close(db)

      jobs = start_supervised!({Jobs, c.opts})
      ends = for _ <- 1..3, {:ok, late} = late(jobs), do: {late.job, late.end}

      assert Enum.sort(ends) ==
               [
                 {"qa", {:unknown, :no_exit}},
                 {"qb", {:refused, :interrupted}},
                 {"sb", {:exit, 0}}
               ]

      assert {:ok, %{id: "qa"}} = Jobs.result(jobs, "q")
      assert {:ok, %{id: "sb"}} = Jobs.result(jobs, "s")
      no_second(jobs)
    end

    # F-810: the lock is held through a restart. `Jobs` starts, as its start no longer writes
    # the rows the restart ended. An earlier start's `asked` row reads `asked`, and a call that
    # writes answers `store_busy`, until the lock is gone; then a cue marks it interrupted.
    test "an earlier start's asked row is marked interrupted once the lock is gone", c do
      stop_supervised!(Jobs)
      path = Path.join(c.opts[:dir], "jobs.db")
      {:ok, db} = Jobs.Table.open(path)
      row = %{id: "ja", host: "test", project: "p", name: "w", worktree: c.wt, start_until: 0}
      :ok = Jobs.Table.put(db, Map.put(row, :state, "asked"))
      Exqlite.Sqlite3.close(db)
      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(path) end, scaled(10_000))

      {jobs, log} =
        ExUnit.CaptureLog.with_log(fn ->
          jobs = start_supervised!({Jobs, c.opts ++ [interval: 60_000]})

          assert %{marks: [%{id: "ja", state: "interrupted"}]} =
                   :sys.get_state(jobs, scaled(30_000))

          jobs
        end)

      assert log =~ "Jobs skipped a tick"
      c = %{c | jobs: jobs}
      assert %{state: "asked", late: nil} = row(c, "ja")
      assert {:unknown, :store_busy} = run(c, "jx", "test", ~w(exit 0))
      :ok = CodingAgentFramework.Store.let_go(held)

      marked = fn ->
        with %{state: "interrupted", late: late} = r when late in ~w(owed told) <- row(c, "ja"),
             do: {:ok, r}
      end

      assert {:ok, _} =
               await_cued(jobs, fn -> Jobs.cue(jobs, %{topic: :host}) end, marked, scaled(15_000))
    end
  end

  describe "a run's fence (F-371, RemoteRun.tla's ResultIsNewest)" do
    # The run's first grant on box (fence 1) waits on the fifo; box stops answering; the run is
    # granted again on the workstation's host (fence 2) and its job there ends; then box
    # answers again and its job ends. Answers the first call's answer.
    defp regrant(c, first, second, opts) do
      c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
      run = [run: "r", timeout: 30_000] ++ opts
      a = Task.async(fn -> run(c, "ra", "box", first, heavy() ++ run) end)
      {:ok, _} = pid(c, 1)

      {:ok, _} =
        await(fn -> if row(c, "ra").state == "running", do: {:ok, :running} end, scaled(5_000))

      File.write!(Path.join(c.dir, "down"), "")

      assert {:ok, %{exit: 0} = b} = run(c, "rb", "test", second, heavy() ++ run)
      assert lease_of(c, "rb").id > lease_of(c, "ra").id

      File.rm!(Path.join(c.dir, "down"))
      File.write!(Path.join(c.dir, "fifo"), "0\n")
      {c, Task.await(a, scaled(30_000)), b}
    end

    test "the older grant's late end is its own row's, stale, and the run's end is the newer's",
         c do
      {c, a, _b} = regrant(c, ["wait"], ~w(exit 0), [])
      fence = lease_of(c, "rb").id
      assert {:unknown, {:stale, ^fence}} = a
      assert %{state: "exited", code: 0, stale: ^fence, run: "r"} = row(c, "ra")
      assert %{state: "exited", stale: nil} = row(c, "rb")
      assert {:ok, %{id: "rb", lease: ^fence}} = Jobs.result(c.jobs, "r")
      # The stale end still releases its lease.
      assert {:ok, _} = released(c, "ra")
      no_second(c.jobs)
    end

    test "the older grant's fetch writes nothing into the run's worktree", c do
      fetch = [fetch: ["a.txt"]]
      {_c, a, b} = regrant(c, ~w(writewait a.txt from-a), ~w(write a.txt from-b), fetch)
      assert %{fetch: :done} = b
      assert {:unknown, {:stale, _}} = a
      assert File.read!(Path.join(c.wt, "a.txt")) == "from-b\n"
      assert leftovers(c) == []
    end

    test "an older grant's owed end is not handed on; the newer grant's is the run's", c do
      c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
      run = [run: "r"] ++ heavy()
      a = Task.async(fn -> run(c, "ra", "box", ["wait"], [timeout: 1_000] ++ run) end)
      {:ok, _} = pid(c, 1)
      File.write!(Path.join(c.dir, "down"), "")
      assert {:unknown, :dropped} = Task.await(a, scaled(15_000))

      assert {:ok, %{exit: 0}} = run(c, "rb", "test", ~w(exit 0), run)
      File.rm!(Path.join(c.dir, "down"))
      # A cue settles the owed row once box answers again, as a host's reader cues `Jobs`.
      stale = fn ->
        Jobs.cue(c.jobs, %{topic: :host})
        with %{late: "stale"} <- row(c, "ra"), do: {:ok, :stale}
      end

      {:ok, _} = await(stale)
      assert %{state: "timedout", stale: stale} = row(c, "ra")
      assert stale == lease_of(c, "rb").id
      refute_received {:late, _}
      assert {:ok, %{id: "rb"}} = Jobs.result(c.jobs, "r")
    end

    test "a run's late end under its current fence is the run's, and a grant after it is refused",
         c do
      c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
      run = [run: "r"] ++ heavy()
      a = Task.async(fn -> run(c, "ra", "box", ["wait"], [timeout: 1_000] ++ run) end)
      {:ok, _} = pid(c, 1)
      File.write!(Path.join(c.dir, "down"), "")
      assert {:unknown, :dropped} = Task.await(a, scaled(15_000))
      assert {:ok, :none} = Jobs.result(c.jobs, "r")
      File.rm!(Path.join(c.dir, "down"))

      # Nothing newer was granted: the late end is the run's, and is handed on as the run's.
      assert {:ok, %{job: "ra", run: "r", end: {:unknown, :timeout}}} = late(c.jobs)
      assert {:ok, %{id: "ra", stale: nil}} = Jobs.result(c.jobs, "r")

      # A grant that comes after the run's end (one asked while the run waited in the queue
      # again) is refused, and its lease released; nothing runs.
      assert {:refused, {:run_ended, "ra"}} = run(c, "rb", "test", ~w(exit 0), run)
      assert %{state: "refused", reason: "run_ended"} = row(c, "rb")
      assert {:ok, _} = released(c, "rb")
      # Only the first job ever started.
      assert [_] = File.ls!(Path.join(c.dir, "pids"))
    end

    test "a single run is its own: its end is the run's, as before", c do
      c = leased(c, %{"slot" => 1})
      assert {:ok, %{exit: 0}} = run(c, "j1", "test", ~w(exit 0), heavy())
      assert %{run: nil, stale: nil, lease: lease} = row(c, "j1")
      assert {:ok, %{id: "j1", lease: ^lease}} = Jobs.result(c.jobs, "j1")
      assert {:refused, {:no_run, "nope"}} = Jobs.result(c.jobs, "nope")
      assert {:refused, {:bad, :run}} = run(c, "j2", "test", ~w(exit 0), [run: ""] ++ heavy())
      assert row(c, "j2") == nil
    end
  end

  defp write_whole_in(root, file) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "x")
  end
end
