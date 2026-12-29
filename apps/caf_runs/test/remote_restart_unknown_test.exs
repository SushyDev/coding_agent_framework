defmodule CodingAgentFramework.Runs.RemoteRestartUnknownTest do
  # F-825, `RemoteRun.tla`'s `LeaseUnknown`: a run whose lease request answers unknown.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemoteRestartSetup
  import CodingAgentFramework.TestHost

  setup {CodingAgentFramework.RemoteRestartSetup, :restart}

  # A busy store met after a grant's commit (F-706): the `Scheduler`'s call answers `store_busy`,
  # though the lease's row stands. It is raised from `notify:`, at the first cue of each lease,
  # for the first `times` leases; a lease's later cue, its release, passes.
  defp busy_grants(c, times) do
    {:ok, seen} = Agent.start_link(fn -> [] end)

    notify = fn cue ->
      new =
        Agent.get_and_update(seen, &{Map.get(cue, :ids, []) -- &1, Map.get(cue, :ids, []) ++ &1})

      met = Agent.get(seen, &length(Enum.uniq(&1)))
      if new != [] and met <= times, do: raise(CodingAgentFramework.Store.Busy, waited: 2_001)
      :ok
    end

    Map.put(c, :notify, notify)
  end

  # F-825, `RemoteRun.tla`'s `LeaseUnknown`: the lease request answers unknown before anything
  # was sent, here from a store busy as its grant was told.
  @tag :capture_log
  test "LeaseUnknown: a pool run whose lease request answers unknown asks again, and runs once",
       c do
    c = c |> Map.put(:follow, false) |> busy_grants(1)
    first_tree(c)
    beat(c)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r8", "--pool", ": suite; echo x >> #{marker}; echo ran")

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    # Told to ask again under the real reason, never refused (`not run: …`).
    log = File.read!(err)
    assert [_once] = Regex.scan(~r/caf-run: not granted yet \(store_busy\); asking again/, log)
    refute log =~ "caf-run: not run"
    assert log =~ ~r/caf-run: started on a \(job run-toolu_r8-\d+\)\n/
    # One job ran in all.
    assert File.read!(marker) == "x\n"
    assert {:ok, %{state: "refused"}} = row(c, "run-toolu_r8-1")
    # The grant nobody was told of is held by the refused row, so it is released.
    assert {:ok, :released} = await(fn -> released(c, "job:run-toolu_r8-1") end, scaled(30_000))
  end

  # F-825: the lease request answers unknown at every ask. The wrapper's wait is one clock over
  # all its asks (each ask again sends its first ask's time), so it ends 75 at that one wait,
  # with nothing run, and says why it last waited and for how long (F-874).
  @tag :capture_log
  test "LeaseUnknown: a run whose every lease request answers unknown ends 75 at its one wait",
       c do
    c = c |> Map.merge(%{follow: false, say: 2_000}) |> busy_grants(1_000)
    first_tree(c)
    beat(c)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r9", "--pool --wait 12", ": suite; : > #{marker}")

    assert {:ok, %{status: 75}} = Task.await(run, scaled(90_000))
    log = File.read!(err)
    assert log =~ "caf-run: not granted yet (store_busy); asking again for up to"
    assert log =~ "caf-run: not run: the lease was refused (caller_gone)"
    assert log =~ ~r/caf-run: still waiting after \d+ s \(store_busy\)\n/

    assert [_, waited] =
             Regex.run(~r/caf-run: waited (\d+) s; the last reason: .*store_busy/, log)

    assert String.to_integer(waited) >= 11
    refute File.exists?(marker)

    # It asked more than once (each ask is a new job of the run), every ask under its first
    # ask's time: one clock, never started again by an ask.
    assert {:ok, %{state: "refused"}} = row(c, "run-toolu_r9-1")
    assert {:ok, %{state: "refused"}} = row(c, "run-toolu_r9-2")
    assert [%{asked_at: first}] = granted(c, "job:run-toolu_r9-1")
    assert [%{asked_at: ^first}] = granted(c, "job:run-toolu_r9-2")
  end
end
