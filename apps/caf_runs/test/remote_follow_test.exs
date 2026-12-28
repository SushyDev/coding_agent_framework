defmodule CodingAgentFramework.Runs.RemoteFollowTest do
  # F-456, `RunFollow.tla`: a run on another host is a durable row that `Runs.Follow` follows
  # after every start. A stop while its job runs no longer ends its wrapper 69: the wrapper reads
  # its run's row by run id through the restart, and ends with the job's exit and its fetched
  # files, whether the job ended after the restart or during it. A job its host has no record of
  # is run again once, under a new fence, only when its kind is safe to repeat; otherwise the run
  # is lost, its waiter told. A passed deadline with the job alive moves the deadline on.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemoteFollowSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Programs, Runs, TestSshd}

  setup {CodingAgentFramework.RemoteFollowSetup, :follow}

  test "a restart while a sent job runs: the wrapper ends with the job's exit and fetched files",
       c do
    port = first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f1.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; exit 3)

    run = Task.async(fn -> wrapped(c, "toolu_f1", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f1"), scaled(10_000))

    :ok = stop_supervised(:tree)
    # The drain ends the stream `follow`, never 69: the wrapper reads its run's row.
    {:ok, _} = read_when(err, started("toolu_f1") <> following("toolu_f1"), scaled(10_000))
    tree(c, port)
    File.write!(gate, "go\n")

    assert {:ok, %{status: 3, output: ""}} = Task.await(run, scaled(90_000))
    assert File.read!(Path.join(c.wt, "out.txt")) == "result\n"

    assert File.read!(err) ==
             started("toolu_f1") <> following("toolu_f1") <> "caf-run: fetch done\n"

    assert {:ok, %{state: "ended", line: "ended exit 3 fetch done"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f1")
  end

  test "ChangeTold: the wrapper names what the run changed, and keeps the command's exit", c do
    first_tree(c)
    err = Path.join(c.dir, "f20.err")
    command = ~s(: mix test; echo lost > lost.txt; echo result > out.txt; exit 3)

    assert {:ok, %{status: 3, output: ""}} = wrapped(c, "toolu_f20", command, err)
    refute File.exists?(Path.join(c.wt, "lost.txt"))

    assert File.read!(err) ==
             started("toolu_f20") <>
               "caf-run: the run changed 1 file(s) on box, not brought back: lost.txt\n" <>
               "caf-run: fetch done\n"
  end

  test "a restart after the job ended: the end is adopted at boot", c do
    port = first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f2.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; ) <>
        ~s(echo lost > lost.txt; echo ended > '#{gate}.done'; exit 4)

    run = Task.async(fn -> wrapped(c, "toolu_f2", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f2"), scaled(10_000))

    :ok = stop_supervised(:tree)
    # The job ends on its host while the framework is down.
    File.write!(gate, "go\n")
    {:ok, _} = read_when(gate <> ".done", "ended\n", scaled(10_000))
    tree(c, port)

    assert {:ok, %{status: 4, output: ""}} = Task.await(run, scaled(90_000))
    assert File.read!(Path.join(c.wt, "out.txt")) == "result\n"
    line = "ended exit 4 fetch done changed 1 lost.txt"
    assert_receive {:told, %{run: "run-toolu_f2", what: :ended, line: ^line}}, scaled(5_000)
    assert File.read!(err) =~ "the run changed 1 file(s) on box, not brought back: lost.txt\n"
  end

  test "a job its host has no record of, of a kind safe to repeat, is run again once under a new fence",
       c do
    c = %{c | follow: c.follow ++ [safe: fn _class, cmd -> cmd =~ ~r/^: mix test/ end]}
    first_tree(c)
    once = Path.join(c.dir, "once")
    err = Path.join(c.dir, "f3.err")

    # The first job ends its own process group, its wrapper included: no pid, no status file.
    command =
      ~s(: mix test; if [ -e '#{once}' ]; then echo second > out.txt; exit 0; fi; ) <>
        ~s(echo > '#{once}'; kill -KILL 0)

    assert {:ok, %{status: 0, output: ""}} = wrapped(c, "toolu_f3", command, err)
    assert File.read!(Path.join(c.wt, "out.txt")) == "second\n"
    assert_receive {:told, %{run: "run-toolu_f3", what: :rerun, line: "rerun run-toolu_f3-2"}}
    assert_receive {:told, %{run: "run-toolu_f3", what: :ended, line: "ended exit 0 fetch done"}}

    jobs = part(c.tab, :jobs)
    assert {:ok, %{state: "lost", lease: first}} = Jobs.row(jobs, "run-toolu_f3")
    assert {:ok, %{state: "exited", code: 0, lease: second}} = Jobs.row(jobs, "run-toolu_f3-2")
    assert is_integer(first) and is_integer(second) and second != first

    assert {:ok, %{reruns: 1, job: "run-toolu_f3-2", state: "ended"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f3")

    # The rerun is a run of its own in `Jobs`, and its copy is free too (F-923).
    for run <- ["run-toolu_f3", "run-toolu_f3-2"] do
      ended = fn ->
        hold = Jobs.Holds.get(state_of(jobs).db, run, "box")
        if hold.state in ~w(done ended), do: {:ok, hold}, else: hold
      end

      assert {:ok, %{copy: "+copy-" <> _}} = await(ended)
    end
  end

  test "a run of a kind not safe to repeat is never run again: it is lost, its waiter told", c do
    first_tree(c)
    err = Path.join(c.dir, "f4.err")
    command = ~s(: mix test; kill -KILL 0)

    assert {:ok, %{status: 69, output: ""}} = wrapped(c, "toolu_f4", command, err)

    assert File.read!(err) ==
             started("toolu_f4") <>
               following("toolu_f4") <>
               "caf-run: the run on box has no end (lost); its job may still run there\n" <>
               "caf-run: fetch not_fetched\n"

    assert_receive {:told, %{run: "run-toolu_f4", what: :lost, line: "ended unknown lost"}}
    refute_received {:told, %{what: :rerun}}
    assert {:refused, {:no_job, _}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f4-2")

    assert {:ok, %{reruns: 0, state: "lost"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f4")
  end

  # F-920, `LostJob.tla`'s `LostIsGiven`: the run had asked again when it was cut. A restart ended
  # that request, unsent, so the run's end is its lost job's.
  test "a run whose job was lost and whose next request was never sent ends lost", c do
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f8.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; kill -KILL 0)
    run = Task.async(fn -> wrapped(c, "toolu_f8", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))

    {:ok, db} = Jobs.Table.open(Path.join([c.dir, "jobs", "jobs.db"]))
    job = Jobs.Table.get(db, "run-toolu_f8")
    next = %{id: "run-toolu_f8-2", run: "run-toolu_f8", state: "interrupted", late: "told"}
    :ok = Jobs.Table.put(db, Map.merge(job, Map.merge(next, %{lease: nil, began: nil})))
    File.write!(gate, "go\n")

    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))
    assert_receive {:told, %{run: "run-toolu_f8", what: :lost, line: "ended unknown lost"}}
    assert {:ok, %{state: "lost"}} = Runs.Follow.row(part(c.tab, :follow), "run-toolu_f8")
  end

  test "a passed deadline with the job alive moves the deadline on", c do
    c = %{c | follow: c.follow ++ [floor: 300]}
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f5.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; exit 0)
    run = Task.async(fn -> wrapped(c, "toolu_f5", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    follow = part(c.tab, :follow)

    # Until its row reads sent, its deadline counts the run's own wait (F-874).
    sent = fn ->
      case Runs.Follow.row(follow, "run-toolu_f5") do
        {:ok, %{state: "sent"} = row} -> {:ok, row}
        other -> {:waiting, other}
      end
    end

    {:ok, %{deadline_at: first}} = await(sent, scaled(10_000))

    assert {:ok, %{state: "sent", deadline_at: later}} =
             await(
               fn ->
                 case Runs.Follow.row(follow, "run-toolu_f5") do
                   {:ok, %{deadline_at: at} = row} when at > first -> {:ok, row}
                   other -> {:same, other}
                 end
               end,
               scaled(10_000)
             )

    assert later > first
    File.write!(gate, "go\n")
    assert {:ok, %{status: 0}} = Task.await(run, scaled(60_000))
  end

  test "a rerun is never sent while a start of the run may still land: the run is lost", c do
    # A second host that never answers holds an older start of the run, written as `Jobs` would.
    # The follow reads the last job sent (F-913), so a newer start would be waited for instead.
    far = TestSshd.start(Path.join(c.dir, "far"))
    {:ok, far_programs} = Programs.new(far.host, programs().paths)
    TestSshd.stop(far)
    hosts = Map.put(c.hosts, "far", %{programs: far_programs, dir: Path.join(c.dir, "far-box")})
    safe = [safe: fn _class, cmd -> cmd =~ ~r/^: mix test/ end]
    c = %{c | hosts: hosts, follow: c.follow ++ safe}
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f6.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; kill -KILL 0)
    run = Task.async(fn -> wrapped(c, "toolu_f6", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))

    {:ok, db} = Jobs.Table.open(Path.join([c.dir, "jobs", "jobs.db"]))
    job = Jobs.Table.get(db, "run-toolu_f6")
    later = System.os_time(:millisecond) + 600_000
    other = Path.join(c.dir, "other")
    pending = %{job | id: "run-toolu_f6-0", host: "far", state: "starting", run: "run-toolu_f6"}
    :ok = Jobs.Table.put(db, %{pending | worktree: other, start_until: later, deadline: later})
    File.write!(gate, "go\n")

    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))
    assert_receive {:told, %{run: "run-toolu_f6", what: :lost, line: "ended unknown lost"}}
    refute_received {:told, %{what: :rerun}}
    assert {:refused, {:no_job, _}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f6-2")

    assert {:ok, %{reruns: 0, state: "lost"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f6")
  end

  test "a tell that failed is told again at the next read of the rows", c do
    tries = :counters.new(1, [])
    me = self()

    tell = fn told ->
      :counters.add(tries, 1, 1)

      if :counters.get(tries, 1) == 1 do
        {:unknown, :busy}
      else
        send(me, {:told, told})
        :ok
      end
    end

    c = %{c | follow: Keyword.put(c.follow, :tell, tell)}
    first_tree(c)
    err = Path.join(c.dir, "f7.err")

    assert {:ok, %{status: 0}} = wrapped(c, "toolu_f7", ": mix test; echo ok > out.txt", err)
    assert_receive {:told, %{run: "run-toolu_f7", what: :ended}}, scaled(5_000)
    assert :counters.get(tries, 1) == 2
    follow = part(c.tab, :follow)

    assert {:ok, %{told: 1}} =
             await(
               fn ->
                 case Runs.Follow.row(follow, "run-toolu_f7") do
                   {:ok, %{told: 1} = row} -> {:ok, row}
                   other -> {:untold, other}
                 end
               end,
               scaled(5_000)
             )
  end
end
