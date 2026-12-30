defmodule CodingAgentFramework.Jobs.PoolHoldsTest do
  # A job under an operator's hold of its pool host.
  # `CodingAgentFramework.Jobs.PoolSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.PoolSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Scheduler}

  @subject_lease_wait 300

  setup {CodingAgentFramework.Jobs.PoolSetup, :pool_hosts}

  # F-465, `Pool.tla`'s Hold with `end` and Tell: the operator holds the job's host and asks its
  # work to end. The job reads live at its next slice, its lease reads marked, and it is ended
  # on its host as a cancel ends it; its lease is released once that end is read.
  test "Tell: a hold that asks end ends a running job through its lease, and it answers held",
       c do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:answer, run(c, "wait-h1", pool(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-h1")
    %{lease: fence} = row(c, "wait-h1")

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "the operator's", end: true)
    assert_receive {:answer, {:unknown, {:held, ^fence}}}, scaled(10_000)

    await(
      fn ->
        Jobs.cue(c.jobs, %{topic: "jobs"})
        if row(c, "wait-h1").state == "canceled", do: {:ok, :ended}
      end,
      scaled(5_000)
    )

    assert {:ok, %{end_asked: "held"}} = released(c, "wait-h1")
    refute ran?(c, "wait-h1")

    # The host stays held: the next run waits in the queue and is refused at its wait, unplaced.
    assert {:refused, {:lease, _}} = run(c, "h2", pool(lease_wait: @subject_lease_wait))
    refute ran?(c, "h2")
  end

  # F-465, `Pool.tla`'s `End` for any marked lease (`StopEnds`): the job's waiter is gone, so
  # its row is owed and no wait reads its lease. The settle reads it, and ends the job.
  test "StopEnds: a hold that asks end ends a running job whose waiter is gone", c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    waiter = spawn(fn -> run(c, "wait-g1", pool(lease_read: 300)) end)
    {:ok, _} = running(c, "wait-g1")
    Process.exit(waiter, :kill)
    await(fn -> if row(c, "wait-g1").late == "owed", do: {:ok, :owed} end, scaled(5_000))

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "the operator's", end: true)

    await(
      fn ->
        Jobs.cue(c.jobs, %{topic: "jobs"})
        if row(c, "wait-g1").state == "canceled", do: {:ok, :ended}
      end,
      scaled(5_000)
    )

    assert {:ok, %{end_asked: "held"}} = released(c, "wait-g1")
    refute ran?(c, "wait-g1")
  end

  # F-716: the operator holds a host with `end` that answers nothing, as one powered off: its
  # sshd is stopped, so ssh connects and never gets an answer. No read of it blocks: each is
  # bounded, the waiter is told lost once the beat expires, and the lease is released
  # `host_lost` past the pool's bound. Then the host reads drained.
  test "a held host that answers nothing: its marked lease ends lost, then released, drained",
       c do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:answer, run(c, "wait-p1", pool(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-p1")
    %{lease: fence} = row(c, "wait-p1")
    # A failed assertion still lets the stopped sshd go on, so its end at exit is not held.
    pid = c.dir |> Path.join("sshd-a/sshd.pid") |> File.read!() |> String.trim()
    on_exit(fn -> System.cmd(program!(:kill), ["-CONT", pid]) end)

    # A session that sshd had only just started waits for its stopped parent, and never ends. So
    # an sshd stopped with a session goes on until it is stopped with none.
    await(fn ->
      signal(c, "a", "STOP")

      case stopped?(pid) && sessions(pid) do
        false ->
          {:not_yet, :running}

        [] ->
          {:ok, :quiet}

        open ->
          signal(c, "a", "CONT")
          {:not_yet, open}
      end
    end)

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "power off", end: true)
    assert {:ok, [%{host: "a", state: :draining, open: 1}]} = Scheduler.held_hosts(c.scheduler)

    # The host cannot end the job, so the mark waits; the beat expires and the lease is lost.
    refute_receive {:answer, _}, 1_000
    Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
    assert_receive {:answer, {:unknown, {:lost, ^fence}}}, scaled(10_000)

    # Past the pool's bound the lease is released `host_lost`: the host is drained.
    Agent.update(c.world, &%{&1 | now: &1.now + 600_000})
    assert {:ok, %{released_by: "host_lost", end_asked: "held"}} = released(c, "wait-p1")
    assert {:ok, [%{host: "a", state: :drained, open: 0}]} = Scheduler.held_hosts(c.scheduler)
    File.write!(Path.join(c.dir, "go"), "")
  end

  # `Pool.tla`'s `KeptUnlessEnded`: a hold that does not ask end marks nothing, and the job
  # running on the host goes on to its own end.
  test "KeptUnlessEnded: a hold that keeps the work lets a running job finish", c do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:answer, run(c, "wait-k1", pool(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-k1")

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "the operator's")
    # Several slices read the lease, unmarked: the job goes on.
    refute_receive {:answer, _}, 1_000
    assert %{state: "running", late: nil} = row(c, "wait-k1")

    File.write!(Path.join(c.dir, "go"), "")
    assert_receive {:answer, {:ok, %{exit: 0}}}, scaled(10_000)
    assert ran?(c, "wait-k1")
    assert {:ok, %{end_asked: nil}} = released(c, "wait-k1")
  end

  # `kill` answers before its signal took effect. Until then sshd may still take a connection, which
  # a count of its sessions made too early misses (F-1085).
  defp stopped?(pid) do
    {stat, 0} = System.cmd(program!(:ps), ["-o", "stat=", "-p", pid])
    String.starts_with?(stat, "T")
  end

  # The connections a stopped sshd had taken before its STOP: each is a process of its own, which
  # goes on and can still answer a read. The stopped sshd reaps none, so an ended one stays `Z`.
  defp sessions(pid) do
    # Every process, picked by its parent here: macOS's ps has no `--ppid` (F-822).
    {out, 0} = System.cmd(program!(:ps), ["-A", "-o", "ppid=,stat="])

    for line <- String.split(out, "\n"),
        [^pid, stat] <- [String.split(line)],
        not String.starts_with?(stat, "Z"),
        do: stat
  end
end
