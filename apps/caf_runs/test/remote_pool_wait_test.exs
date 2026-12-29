defmodule CodingAgentFramework.Runs.RemotePoolWaitTest do
  # A run that waits in the pool's queue: its lines, its place, and its wait's end.
  # The setup is `RemotePoolSetup`'s. Each test is named for the step or rule of
  # `RemotePlace.tla`'s `PoolSpec` it checks, or of the model it names.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemotePoolSetup
  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Scheduler, TestHost}

  setup {CodingAgentFramework.RemotePoolSetup, :pool}

  # F-969: host a is kept for the whole run, and the small one behind it hears so.
  @tag say: 200, whole_after: 1
  test "the waiting lines of a whole run and of one kept off its host name both", c do
    no_beat(c, "b")
    said = &Path.join(c.dir, "said-" <> &1)
    beat(c, "a", free_cores: 8)
    # Another agent's work, as the host of a run's own copy is passed over.
    other = %{id: "other", class: :heavy, module: "m", units: %{}, holder: {"until_go", "x"}}
    other = Map.merge(other, %{where: :pool, needs: %{}, key: nil})
    assert {:ok, %{host: "a"}} = Scheduler.request(c.scheduler, other)

    ask = fn id, command ->
      t = Task.async(fn -> wrapped(c, id, command, "exec >'#{said.(id)}' 2>&1;") end)
      assert {:ok, _} = queued(c, ["job:run-#{id}-1"])
      t
    end

    whole = ask.("toolu_t2", ": all; echo all")
    Agent.update(c.world, &%{&1 | now: &1.now + 1})
    small = ask.("toolu_t3", ": suite; echo small")

    for {id, why} <- [
          {"toolu_t2", "a full: takes no new run until this one starts"},
          {"toolu_t3", "a kept for job:run-toolu_t2-1, which needs the whole host"}
        ] do
      line = ~r/waited \d+ s: the queue read its request at position \d+; #{why}\n/
      read = fn -> File.read(said.(id)) end
      assert {:ok, _} = TestHost.await(read, &(&1 =~ line), scaled(20_000))
    end

    File.write!(Path.join(c.dir, "go"), "")
    for t <- [whole, small], do: assert({:ok, %{status: 0}} = Task.await(t, scaled(60_000)))
  end

  # F-1030: a run that accepts a share hears why it does not start. First host a is another run's
  # only one. Then host b is gone, and it waits for its share. The last case is the next test's.
  @tag say: 200
  test "the waiting lines of a run that accepts a share", c do
    for h <- ["a", "b"], do: beat(c, h, free_cores: 8)

    other = fn id, needs ->
      holder = {"until_go", id}
      base = %{id: id, class: :heavy, module: "m", units: %{}, holder: holder, where: :pool}
      Scheduler.request(c.scheduler, Map.merge(base, %{needs: needs, key: nil}))
    end

    for h <- ["a", "b"], do: assert({:ok, %{host: ^h}} = other.("on_" <> h, %{host: h}))
    assert {:queued, _} = other.("only_a", %{host: "a", cores: 8})

    said = Path.join(c.dir, "said")
    run = fn -> wrapped(c, "toolu_t4", ": either; echo ran", "exec >'#{said}' 2>&1;") end
    run = Task.async(run)

    hears = fn why ->
      line = ~r/waited \d+ s: the queue read its request at position \d+; #{why}\n/
      assert {:ok, _} = TestHost.await(fn -> File.read(said) end, &(&1 =~ line), scaled(20_000))
    end

    hears.("a is kept for a run that no other host takes")
    no_beat(c, "b")
    Scheduler.cue(c.scheduler, %{topic: "jobs"})
    hears.("a full: this run waits for its share there")

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 0}} = Task.await(run, scaled(60_000))
    got = "caf-run: run-toolu_t4-1 has a share of a: 8 cores, 0 MiB per core\n"
    assert [_, after_it] = String.split(File.read!(said), got)
    assert after_it =~ "ran\n"
  end

  test "a run that accepts a share hears that it has the whole host, and a strict one nothing",
       c do
    for h <- ["a", "b"], do: beat(c, h, free_cores: 8)
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_t6", ": either; echo ran")
    assert out =~ ~r/^caf-run: run-toolu_t6-1 has the whole host [ab]\n/m
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_t7", ": all; echo ran")
    refute out =~ "whole host"
  end

  # F-1030: a whole run has host a, so host b is the only one that takes runs and stays open. The
  # run that accepts a share waits for host a, and hears why it does not take b.
  @tag say: 200
  test "the waiting line names the last host that takes runs", c do
    for h <- ["a", "b"], do: beat(c, h, free_cores: 8)
    base = %{class: :heavy, module: "m", units: %{}, where: :pool, key: nil}
    whole = %{id: "whole", holder: {"until_go", "x"}, needs: %{whole: true, host: "a"}}
    assert {:ok, %{host: "a"}} = Scheduler.request(c.scheduler, Map.merge(base, whole))

    said = Path.join(c.dir, "said")
    run = fn -> wrapped(c, "toolu_t5", ": either; echo ran", "exec >'#{said}' 2>&1;") end
    run = Task.async(run)

    line = ~r/position \d+; b stays open, as too few other hosts take runs\n/
    assert {:ok, _} = TestHost.await(fn -> File.read(said) end, &(&1 =~ line), scaled(20_000))

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 0}} = Task.await(run, scaled(60_000))
  end

  # F-653, `Schedule.tla`'s shape "Pool" and `PooledKeepsPlace`: a pool run under a place key
  # whose wait ends keeps its place, as a local run does, and one with no key says it kept none.
  # No member beats, so each request waits for its lease; the clock moves between the asks, so
  # the later run first asked after the kept one.
  @tag pool_units: %{"slot" => 1}
  test "PooledKeepsPlace: a pool run's ended wait keeps its place, and its ask again goes first",
       c do
    no_beat(c, "a")
    no_beat(c, "b")
    key = "CAF_RUN_PLACE=fix-1.suite-1"

    assert {:ok, %{status: 75, output: none}} =
             wrapped(c, "toolu_k0", ": suite; echo k0", "CAF_RUN_WAIT=1")

    assert none =~
             "caf-run: not run: the lease was refused (caller_gone); its place was not kept " <>
               "(no --place); try again after "

    refute none =~ "its place is kept"

    assert {:ok, %{status: 75, output: out}} =
             wrapped(c, "toolu_k1", ": suite; echo k1", "#{key} CAF_RUN_WAIT=1")

    assert out =~ "caf-run: not run: the lease was refused (caller_gone); try again after "

    assert out =~
             ~r/caf-run: its place is kept until \S+Z for an ask with --place fix-1\.suite-1\n/

    assert %{place: "fix-1.suite-1", reason: "caller_gone"} = lease(c, "job:run-toolu_k1-1")
    assert %{state: "refused", reason: "caller_gone"} = row(c, "run-toolu_k1-1")

    tick(c)

    later =
      Task.async(fn -> wrapped(c, "toolu_k2", waits_on_a(c, "suite"), "CAF_RUN_WAIT=60") end)

    assert {:ok, _} = queued(c, ["job:run-toolu_k2-1"])
    tick(c)

    again =
      Task.async(fn ->
        wrapped(c, "toolu_k3", waits_on_a(c, "suite"), "#{key} CAF_RUN_WAIT=60")
      end)

    assert {:ok, _} = queued(c, ["job:run-toolu_k2-1", "job:run-toolu_k3-1"])

    # One member beats again. The one slot is one run's at a time, so the first grant tells the
    # order: the run asked again under the key, ordered by the first ask's time.
    beat(c, "a", free_cores: 8)
    assert {:ok, _} = await_row(c, "run-toolu_k3-1", &(&1.state == "running"))
    assert %{state: "asked"} = row(c, "run-toolu_k2-1")
    # It took the kept place: its row holds the count, one more.
    assert %{kept: 1, outcome: "granted"} = lease(c, "job:run-toolu_k3-1")

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 0, output: first}} = Task.await(again, scaled(60_000))
    assert first =~ "on #{c.dir}/a/"
    assert {:ok, %{status: 0}} = Task.await(later, scaled(60_000))
  end

  # F-653: the `Scheduler` ends a pool run's wait a little late, as under load, when its write
  # of the kept place is slow. The job waits for the lease past the wait, so the wrapper still
  # reads the `Scheduler`'s own refusal and kept place, not the job's `unanswered`.
  test "a pool run's wait that the Scheduler ends late still reads its refusal and kept place",
       c do
    no_beat(c, "a")
    no_beat(c, "b")

    t =
      Task.async(fn ->
        wrapped(c, "toolu_k4", ": suite", "CAF_RUN_PLACE=fix-1.suite-4 CAF_RUN_WAIT=4")
      end)

    assert {:ok, _} = queued(c, ["job:run-toolu_k4-1"])
    :ok = :sys.suspend(c.scheduler)

    assert {:ok, _} =
             TestHost.await(
               fn -> {:ok, elem(Process.info(c.scheduler, :messages), 1)} end,
               fn m -> Enum.any?(m, &match?({:deadline, _}, &1)) end,
               scaled(20_000)
             )

    # The wait is over and the `Scheduler` has not ended it. The hold is the lateness under
    # test, inside the job's 2 s past the wait; before F-653 the job answered by now.
    Process.sleep(500)
    :ok = :sys.resume(c.scheduler)

    assert {:ok, %{status: 75, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "caf-run: not run: the lease was refused (caller_gone); try again after "

    assert out =~
             ~r/caf-run: its place is kept until \S+Z for an ask with --place fix-1\.suite-4\n/

    refute out =~ "unanswered"
    assert %{state: "refused", reason: "caller_gone"} = row(c, "run-toolu_k4-1")
  end

  # The world's clock a second on, so a request asked now is asked after the earlier ones.
  defp tick(c), do: Agent.update(c.world, &%{&1 | now: &1.now + 1_000})
end
