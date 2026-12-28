defmodule CodingAgentFramework.Runs.RemotePoolAgainTest do
  # A run whose host is away, lost or held: asked again on the other host, or ended.
  # The setup is `RemotePoolSetup`'s. Each test is named for the step or rule of
  # `RemotePlace.tla`'s `PoolSpec` it checks, or of the model it names.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemotePoolSetup
  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Jobs, Scheduler, TestSshd}

  setup {CodingAgentFramework.RemotePoolSetup, :pool}

  test "Refuse: a placement refused after the grant is asked again, and runs on the other host",
       c do
    beat(c, "b", free_cores: 8)
    TestSshd.stop(c.sshd["b"])
    t = Task.async(fn -> wrapped(c, "toolu_p2", ": suite; echo \"on $PWD\"") end)

    # The first grant goes to b, whose placement finds it away; once b's beat is gone the run
    # is granted a.
    assert {:ok, _} = await_row(c, "run-toolu_p2-1", &(&1.state == "refused"))
    assert %{host: "b", reason: "host_away"} = row(c, "run-toolu_p2-1")
    no_beat(c, "b")

    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    # F-629: the stage and the host are said before the ask again.
    assert out =~ "caf-run: run-toolu_p2-1 on b: ssh failed (placement:host_away); wait\n"
    assert out =~ "caf-run: run-toolu_p2-1 placement host_away; asking the pool again\n"
    assert out =~ ~r/caf-run: started on a \(job run-toolu_p2-\d+\)\n/
    assert out =~ "on #{c.dir}/a/"

    {:ok, %{id: last}} = Jobs.result(c.jobs, "run-toolu_p2")
    rows = Enum.filter(Jobs.rows(c.jobs), &(&1.run == "run-toolu_p2"))

    assert [%{id: ^last, host: "a", state: "exited"}] =
             Enum.reject(rows, &(&1.state == "refused"))

    assert Enum.all?(rows -- [row(c, last)], &(&1.host == "b" and &1.reason == "host_away"))
  end

  test "Regrant: a run whose host goes quiet and expires is asked again under its next job id, and the older job is stopped",
       c do
    beat(c, "a", free_cores: 8)
    t = Task.async(fn -> wrapped(c, "toolu_l1", waits_on_a(c, "suite")) end)

    assert {:ok, _} = await_row(c, "run-toolu_l1-1", &(&1.state == "running"))
    assert %{host: "a"} = row(c, "run-toolu_l1-1")
    go_quiet(c, "a", :hangs)
    expire_all_but(c, "b")

    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "caf-run: run-toolu_l1-1 lost on a; asking the pool again\n"
    assert out =~ "caf-run: started on b (job run-toolu_l1-2)\n"
    assert out =~ "on #{c.dir}/b/"
    %{lease: newer} = row(c, "run-toolu_l1-2")
    assert {:ok, %{id: "run-toolu_l1-2"}} = Jobs.result(c.jobs, "run-toolu_l1")

    # The host comes back with the older job still running there: it is stopped, since the newer
    # was sent (F-913), and its end is its row's, stale.
    answers(c, "a")
    assert {:ok, %{state: "canceled", stale: ^newer}} = await_row(c, "run-toolu_l1-1", & &1.stale)
    assert {:ok, %{id: "run-toolu_l1-2"}} = Jobs.result(c.jobs, "run-toolu_l1")
  end

  # Far past the plug's away bound of 300 ms, at which nothing may end.
  @subject_past_away 2_000

  test "a pool run is not ended at the away bound: it waits for its job's answer", c do
    no_beat(c, "b")
    t = Task.async(fn -> wrapped(c, "toolu_w1", waits_on_a(c, "suite")) end)

    assert {:ok, _} = await_row(c, "run-toolu_w1-1", &(&1.state == "running"))
    TestSshd.stop(c.sshd["a"])

    # Its log reads fail far past the plug's 300 ms away bound, and its lease holds: no end.
    assert Task.yield(t, @subject_past_away) == nil
    assert %{state: "running"} = row(c, "run-toolu_w1-1")

    # Its lease lost, it is asked again on b, and the wrapper gets that end.
    expire_all_but(c, "b")
    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    refute out =~ "host_away"
    assert out =~ "caf-run: run-toolu_w1-1 lost on a; asking the pool again\n"
    assert out =~ "caf-run: started on b (job run-toolu_w1-2)\n"
    File.write!(Path.join(c.dir, "go"), "")
  end

  # F-465: the operator holds the run's host and asks its work to end. The wrapper hears the
  # run's end as lost held, and the run is not asked again.
  test "a run whose host is held with end ends lost held, not asked again", c do
    no_beat(c, "b")
    t = Task.async(fn -> wrapped(c, "toolu_h1", waits_on_a(c, "suite")) end)

    assert {:ok, _} = await_row(c, "run-toolu_h1-1", &(&1.state == "running"))
    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "the operator's", end: true)

    assert {:ok, %{status: 69, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "(lost held)"
    refute out =~ "asking the pool again"
    assert {:ok, %{state: "canceled"}} = await_row(c, "run-toolu_h1-1", &(&1.state == "canceled"))
    assert [_one] = Enum.filter(Jobs.rows(c.jobs), &(&1.run == "run-toolu_h1"))
  end
end
