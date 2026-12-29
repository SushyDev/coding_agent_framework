defmodule CodingAgentFramework.Runs.RemoteRestartLateTest do
  # F-874, `RemoteRun.tla`: a request or a grant that the `Scheduler` or `Jobs` reads late or never.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemoteRestartSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  setup {CodingAgentFramework.RemoteRestartSetup, :restart}

  # Waits until `ms` passed by the clock, for a test whose cause is a bound that passes.
  defp passes(ms) do
    at = System.monotonic_time(:millisecond) + ms

    left = fn ->
      left = at - System.monotonic_time(:millisecond)
      if left <= 0, do: {:ok, :passed}, else: {:waiting, left}
    end

    assert {:ok, :passed} = await(left, scaled(ms + 10_000))
  end

  # F-874, `RemoteRun.tla`'s `LateStands`: a `Scheduler` that reads its mailbox later than 5 s,
  # held still (`:sys.suspend/1`) until the request is 6 s old. The run's one request keeps its
  # place there and stands once it is read. Given up at 5 s, it would be read as nobody's, and
  # the run's next request would start at the mailbox's end.
  test "LateStands: a pool run's request read late stands in the queue, and is the one that runs",
       c do
    c = Map.merge(c, %{follow: false, say: 1_000})
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    scheduler = part(c.tab, :scheduler)
    :ok = :sys.suspend(scheduler)
    {run, err} = wrapper(c, "toolu_l1", "--pool", ": suite; echo x >> #{marker}; echo ran")
    {:ok, _call} = await(fn -> requesting(scheduler) end, scaled(30_000))
    passes(6_000)

    # It says why it waits, and how long, as notes that are no start and no end.
    unread = ~r/caf-run: run-toolu_l1-1 waited \d+ s: the queue has not read its request\n/
    assert {:ok, said} = await(fn -> File.read(err) end, &(&1 =~ unread), scaled(30_000))
    refute said =~ "not granted yet"
    refute said =~ "started on"
    :ok = :sys.resume(scheduler)

    # No host beats yet, so a request that was read and stands is in the queue.
    {:ok, %{open: open}} = Scheduler.open_runs(scheduler, module: "fix-1")
    queued = for run <- open, do: {run.id, run.state}
    said = "queued: #{inspect(queued)}; said: #{File.read!(err)}"
    assert queued == [{"job:run-toolu_l1-1", :queued}], said
    read = ~r/caf-run: run-toolu_l1-1 waited \d+ s: the queue read its request at position 1\n/
    assert {:ok, _} = await(fn -> File.read(err) end, &(&1 =~ read), scaled(30_000))

    beat(c)
    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    assert File.read!(err) =~ "caf-run: started on a (job run-toolu_l1-1)\n"
    assert File.read!(marker) == "x\n"
    assert [_one] = granted(c, "job:run-toolu_l1-1")
  end

  # F-874: a request never read ends at the run's own wait, 75, as one job and one request; it is
  # not told to ask again with a new one.
  test "a pool run whose request is never read ends 75 at its wait, with one request", c do
    c = Map.put(c, :follow, false)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    scheduler = part(c.tab, :scheduler)
    :ok = :sys.suspend(scheduler)
    {run, err} = wrapper(c, "toolu_l2", "--pool --wait 8", ": suite; : > #{marker}")
    assert {:ok, %{status: 75}} = Task.await(run, scaled(90_000))

    {:messages, calls} = Process.info(scheduler, :messages)
    asks = for {:"$gen_call", _, {:request, %{id: "job:" <> id}, _, _}} <- calls, do: id
    :ok = :sys.resume(scheduler)
    assert asks == ["run-toolu_l2-1"]

    log = File.read!(err)
    assert log =~ "caf-run: not run: the lease was refused (caller_gone)"
    assert log =~ ~r/caf-run: waited \d+ s; the last reason: caller_gone\n/
    refute log =~ "not granted yet"
    refute File.exists?(marker)
    assert {:ok, %{state: "refused", reason: "caller_gone"}} = row(c, "run-toolu_l2-1")
    # Read after it all, it holds nothing.
    assert {:ok, %{open: []}} = Scheduler.open_runs(scheduler, module: "fix-1")
    assert granted(c, "job:run-toolu_l2-1") == []
  end

  # F-874, `RemoteRun.tla`'s `JobsUnknown` and `NoSecondStart`: the grant's call to `Jobs` gives
  # up at 5 s, and `Jobs` reads it only later. The run's process has ended by then, so the old
  # job never starts, its lease is released, and the run's next job runs alone.
  test "JobsUnknown: a grant Jobs reads after its call gave up is released, and the next job runs once",
       c do
    c = Map.put(c, :follow, false)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_l3", "--pool", ": suite; echo x >> #{marker}; echo ran")
    scheduler = part(c.tab, :scheduler)
    {:ok, call} = await(fn -> queued(scheduler) end, scaled(30_000))
    ended = Process.monitor(call)
    jobs = part(c.tab, :jobs)
    :ok = :sys.suspend(jobs)
    beat(c)

    # Its call gave up with the grant in hand, and its process ended: nothing can send the job.
    assert_receive {:DOWN, ^ended, :process, _, _}, scaled(30_000)
    {:messages, calls} = Process.info(jobs, :messages)
    assert Enum.any?(calls, &match?({:"$gen_call", _, {:lease, "run-toolu_l3-1", _, _}}, &1))
    :ok = :sys.resume(jobs)

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    log = File.read!(err)
    assert log =~ "caf-run: not granted yet (jobs); asking again"
    refute log =~ "following"
    refute log =~ "(job run-toolu_l3-1)"
    assert log =~ "caf-run: started on a (job run-toolu_l3-2)\n"
    assert File.read!(marker) == "x\n"
    assert {:ok, %{state: "interrupted"}} = row(c, "run-toolu_l3-1")
    assert {:ok, :released} = await(fn -> released(c, "job:run-toolu_l3-1") end, scaled(30_000))
  end
end
