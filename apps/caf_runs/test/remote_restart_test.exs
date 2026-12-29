defmodule CodingAgentFramework.Runs.RemoteRestartTest do
  # F-414, `RemoteRun.tla`'s `Reask` and `RestartEndsNoWaiter`: a run on another host or the
  # pool, still waiting for its lease when the node stops, is told `retry stopping …`, and its
  # wrapper asks again once the node is back, as a new job of its run (the job id's next `n`);
  # it is granted once and runs once. A run whose job was sent is never started again: its end
  # is the run's, as F-371 reads it. F-418 (`SchedulerEnds`): the `Scheduler` alone ending is told
  # `retry scheduler_gone …` the same way, and so (F-419) is one that ended before the request was
  # queued.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemoteRestartSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Scheduler, Shell}

  setup {CodingAgentFramework.RemoteRestartSetup, :restart}

  # Waits for the run's first job to be asked of the `Scheduler`.
  defp asked(c, job) do
    asked = fn ->
      case row(c, job) do
        {:ok, %{state: "asked"}} -> {:ok, :asked}
        other -> {:waiting, other}
      end
    end

    assert {:ok, :asked} = await(asked, scaled(30_000))
  end

  # The wrapper's first line after the `Scheduler`'s end: told to ask again, never refused
  # (`not run: …`). Answers the wall-clock time it was read, after the first ask.
  defp told(err) do
    assert {:ok, said} = await(fn -> File.read(err) end, &(&1 =~ "caf-run: not "), scaled(30_000))
    assert said =~ "caf-run: not granted yet (scheduler_gone)"
    System.os_time(:millisecond)
  end

  # The run told to ask again ran once, as its next job, granted once with its first ask's time.
  defp ran_once(c, id, {run, err, marker}, told) do
    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    log = File.read!(err)
    retry = ~r/caf-run: not granted yet \(scheduler_gone\); asking again for up to \d+ s\n/
    assert [_once] = Regex.scan(retry, log)
    refute log =~ "(stopping)"
    assert log =~ "caf-run: started on a (job run-#{id}-2)\n"
    assert File.read!(marker) == "x\n"

    # The first job sent nothing: its call wrote it `refused`, or the next `Jobs` read it
    # `interrupted` when its own `Jobs` was stopping. It holds no grant.
    assert {:ok, %{state: state}} = row(c, "run-#{id}-1")
    assert state in ~w(refused interrupted)
    assert {:ok, %{id: second}} = Jobs.result(part(c.tab, :jobs), "run-#{id}")
    assert second == "run-#{id}-2"
    assert granted(c, "job:run-#{id}-1") == []
    assert [%{host: "a", asked_at: first}] = granted(c, "job:run-#{id}-2")
    assert first < told
  end

  # Waits for the run's first job to be asked of the `Scheduler`, then stops the node.
  defp stop_while_asked(c, job) do
    asked(c, job)
    :ok = stop_supervised(:tree)
  end

  test "Reask: a pool run waiting for its grant through a stop asks again, is granted once and runs once",
       c do
    port = first_tree(c)
    marker = Path.join(c.dir, "ran")
    # No beat of the pool host yet: the run waits in the queue for its grant.
    {run, err} = wrapper(c, "toolu_r1", "--pool", ": suite; echo x >> #{marker}; echo ran")
    stop_while_asked(c, "run-toolu_r1-1")
    stopped = System.os_time(:millisecond)

    tree(c, port)
    beat(c)

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    log = File.read!(err)
    assert log =~ ~r/caf-run: not granted yet \(stopping\); asking again for up to \d+ s\n/
    assert log =~ "caf-run: started on a (job run-toolu_r1-2)\n"
    assert File.read!(marker) == "x\n"

    # The first job sent nothing and held no lease; the second is the run's one grant and end.
    assert {:ok, %{state: "interrupted"}} = row(c, "run-toolu_r1-1")
    assert {:ok, %{id: "run-toolu_r1-2"}} = Jobs.result(part(c.tab, :jobs), "run-toolu_r1")
    assert granted(c, "job:run-toolu_r1-1") == []
    assert [%{host: "a", asked_at: first}] = granted(c, "job:run-toolu_r1-2")
    assert first < stopped
  end

  test "Reask: a --host run waiting for its slot through a stop asks again, in its first ask's place",
       c do
    :ets.insert(c.tab, {:hold, true})
    port = first_tree(c)

    hold = %{
      id: "hold",
      class: :heavy,
      module: "test",
      units: %{"slot" => 1},
      holder: {"hold", "h1"},
      where: %{host: "box"},
      wait: scaled(60_000)
    }

    assert {:ok, _} = Scheduler.request(part(c.tab, :scheduler), hold)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r2", "--host box", ": pinned; echo x >> #{marker}; echo ran")
    stop_while_asked(c, "run-toolu_r2")
    stopped = System.os_time(:millisecond)

    tree(c, port)
    :ets.delete(c.tab, :hold)

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    assert File.read!(err) =~ "caf-run: started on box (job run-toolu_r2-2)\n"
    assert File.read!(marker) == "x\n"
    assert {:ok, %{state: "interrupted"}} = row(c, "run-toolu_r2")
    assert {:ok, %{state: "exited", run: "run-toolu_r2"}} = row(c, "run-toolu_r2-2")
    assert granted(c, "job:run-toolu_r2") == []
    # The ask again carried the first ask's time, so the Scheduler queued it from then.
    assert [%{asked_at: first}] = granted(c, "job:run-toolu_r2-2")
    assert first < stopped
  end

  # F-418, `RemoteRun.tla`'s `SchedulerEnds`. In the app's tree the `Scheduler`'s end and the
  # drain that `rest_for_one` stops after it race for a waiting run; here the plug follows no
  # drain, so the run's own call reads the end first, as when it wins that race.
  test "SchedulerEnds: a pool run waiting for its grant when only the Scheduler ends asks again, once",
       c do
    c = Map.put(c, :follow, false)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    # No beat of the pool host yet: the run waits in the queue for its grant.
    {run, err} = wrapper(c, "toolu_r5", "--pool", ": suite; echo x >> #{marker}; echo ran")
    asked(c, "run-toolu_r5-1")
    scheduler = part(c.tab, :scheduler)
    {:ok, _call} = await(fn -> queued(scheduler) end, scaled(30_000))
    killed = System.os_time(:millisecond)
    Process.exit(scheduler, :kill)

    # Its first line after the end: told to ask again, never refused (`not run: …`).
    assert {:ok, said} = await(fn -> File.read(err) end, &(&1 =~ "caf-run: not "), scaled(30_000))
    assert said =~ "caf-run: not granted yet (scheduler_gone)"
    beat(c)

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    log = File.read!(err)
    assert log =~ ~r/caf-run: not granted yet \(scheduler_gone\); asking again for up to \d+ s\n/
    refute log =~ "(stopping)"
    assert log =~ "caf-run: started on a (job run-toolu_r5-2)\n"
    assert File.read!(marker) == "x\n"

    # The first job sent nothing: its call wrote it `refused`, or, when `Jobs` was already
    # stopping with the `Scheduler`'s end, the next `Jobs` read it `interrupted`. The second is
    # the run's one grant and end, asked with the first ask's time.
    assert {:ok, %{state: state}} = row(c, "run-toolu_r5-1")
    assert state in ~w(refused interrupted)
    assert {:ok, %{id: "run-toolu_r5-2"}} = Jobs.result(part(c.tab, :jobs), "run-toolu_r5")
    assert granted(c, "job:run-toolu_r5-1") == []
    assert [%{host: "a", asked_at: first}] = granted(c, "job:run-toolu_r5-2")
    assert first < killed
  end

  # F-419: the `Scheduler` ends during the job's lease request's call, before the request is
  # queued; the call exits, `{:unknown, {:exit, :killed}}`. The `Scheduler` is held still
  # (`:sys.suspend/1`) so the call is surely in it when it ends. No drain is followed, as above.
  test "a pool run whose Scheduler ends during its lease request asks again, once", c do
    c = Map.put(c, :follow, false)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    scheduler = part(c.tab, :scheduler)
    :ok = :sys.suspend(scheduler)
    {run, err} = wrapper(c, "toolu_r6", "--pool", ": suite; echo x >> #{marker}; echo ran")
    {:ok, _call} = await(fn -> requesting(scheduler) end, scaled(30_000))
    Process.exit(scheduler, :kill)

    told = told(err)
    beat(c)
    ran_once(c, "toolu_r6", {run, err, marker}, told)
  end

  # F-419: the `Scheduler` is already gone when the job asks for its lease: `Jobs` still holds
  # its pid, as in the moment before `rest_for_one` restarts `Jobs` after it. Only the
  # `Scheduler` is stopped, so `Jobs` answers `no_scheduler`; then both come back.
  test "a pool run asked while its Scheduler is already gone asks again, once", c do
    first_tree(c)
    sup = part(c.tab, :sup)
    :ok = Supervisor.terminate_child(sup, :scheduler)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r7", "--pool", ": suite; echo x >> #{marker}; echo ran")

    told = told(err)
    {:ok, _} = Supervisor.restart_child(sup, :scheduler)
    # `Jobs` again, with the new `Scheduler`'s pid (`rest_for_one` restarts the drain after it).
    Process.exit(part(c.tab, :jobs), :kill)
    beat(c)
    ran_once(c, "toolu_r7", {run, err, marker}, told)
  end

  test "a pool run whose job was sent is not asked again: its end is the run's, as F-371 reads it",
       c do
    beat(c)
    port = first_tree(c)
    gate = Path.join(c.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    command = ": suite; echo x >> #{gate}.ran; read -r x < #{gate}; echo after"
    {run, err} = wrapper(c, "toolu_r3", "--pool", command)
    {:ok, _} = read_when(gate <> ".ran", "x\n", scaled(30_000))
    :ok = stop_supervised(:tree)

    # Sent, its end line lost at the stop: unknown (69), never 0 and never `retry`.
    assert {:ok, %{status: 69}} = Task.await(run, scaled(60_000))
    refute File.read!(err) =~ "asking again"
    assert File.read!(err) =~ "not followed to its end (stopping)"

    tree(c, port)
    File.write!(gate, "go\n")
    jobs = part(c.tab, :jobs)
    ended = &match?(%{id: "run-toolu_r3-1", state: "exited"}, &1)
    assert {:ok, _} = await(fn -> Jobs.result(jobs, "run-toolu_r3") end, ended, scaled(20_000))

    # F-759: the job's row keeps the wrapper that asked, its pid and start time.
    assert {:ok, %{caller: caller}} = row(c, "run-toolu_r3-1")
    assert [_pid, _start] = String.split(caller, " ", parts: 2)

    # Another wrapper's ask again under the id is refused, never handed the run's end.
    assert ask_again(c, port, "toolu_r3", command, "1 x") == "refused run_exists -"

    # The same wrapper asked again (`again=1`) starts nothing: it reads the run's end late,
    # with none of its log, so the line says `unread` (69), never the code as the exit.
    assert ask_again(c, port, "toolu_r3", command, caller) ==
             "ended unread 0 fetch not_fetched late"

    assert File.read!(gate <> ".ran") == "x\n"
    assert {:refused, {:no_job, _}} = row(c, "run-toolu_r3-2")
  end

  # F-745, `RemoteRun.tla`'s `Reuse`: another caller's first ask under that id never started a
  # job, so it is refused (75), never handed the older run's exit 0.
  test "NoCodeUnstarted: a first ask under an id whose run ended exit 0 is refused, nothing run",
       c do
    beat(c)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    command = ": suite; echo x >> #{marker}"
    {run, _err} = wrapper(c, "toolu_r8", "--pool", command)
    assert {:ok, %{status: 0}} = Task.await(run, scaled(60_000))
    assert File.read!(marker) == "x\n"

    {reused, err} = wrapper(c, "toolu_r8", "--pool --fetch out.txt", command)
    assert {:ok, %{status: 75, output: ""}} = Task.await(reused, scaled(60_000))
    assert File.read!(err) == "caf-run: not run (run_exists)\n"
    assert File.read!(marker) == "x\n"
    assert {:refused, {:no_job, _}} = row(c, "run-toolu_r8-2")
  end

  # The wrapper's ask again, as it sends one after an ask with no answer: `again=1`, from the
  # wrapper `holder` names, its pid and start time.
  defp ask_again(c, port, id, command, holder) do
    [pid, start] = String.split(holder, " ", parts: 2)

    fields = [
      class: "heavy",
      id: id,
      agent: "fix-1",
      pid: pid,
      start: start,
      again: "1",
      pool: "1",
      cmd: command,
      cwd: c.wt
    ]

    form = Enum.flat_map(fields, fn {k, v} -> ["--data-urlencode", "#{k}=#{v}"] end)
    header = ["-H", "x-caf-secret: #{c.secret}", "http://127.0.0.1:#{port}/runs"]
    args = ["-sN", "--max-time", "30"] ++ form ++ header
    {:ok, %{output: out}} = Shell.run(host(), program!(:curl), args, timeout: scaled(40_000))
    # The stream's last line is its answer; a beat before it is a bare newline.
    out |> String.split("\n", trim: true) |> List.last()
  end

  test "a run on another host asked with no live drain is told to ask again, and ends at its wait",
       c do
    first_tree(c)
    :ok = Supervisor.terminate_child(part(c.tab, :sup), :drain)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r4", "--host box --wait 3", ": pinned; : > #{marker}")

    assert {:ok, %{status: 75}} = Task.await(run, scaled(60_000))
    log = File.read!(err)
    assert log =~ "caf-run: not granted yet (stopping)"
    # F-653: a run on a named host sends no place key, and its wait's end says none was kept.
    assert log =~
             "caf-run: not run: the lease was refused (caller_gone); its place was not kept " <>
               "(no --place); try again after"

    refute File.exists?(marker)
    assert {:refused, {:no_job, _}} = row(c, "run-toolu_r4")
  end
end
