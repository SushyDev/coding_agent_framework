defmodule CodingAgentFramework.Runs.RemotePoolLostTest do
  # A run whose lost job died with no exit, so it is not gone back to (F-920, `LostJob.tla`).
  # The setup is `RemotePoolSetup`'s. Each test is named for the step or rule of
  # `RemotePlace.tla`'s `PoolSpec` it checks, or of the model it names.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemotePoolSetup
  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Jobs, TestHost}

  setup {CodingAgentFramework.RemotePoolSetup, :pool}

  # F-920, `LostJob.tla`'s `LostWaits`: the job died, so nothing of it runs beside the new one.
  test "a lost job that died with no exit is not gone back to: the run goes on with its new job",
       c do
    {t, job} = die_on_a(c, "toolu_g4", :refuses)
    answers(c, "a")
    assert {:ok, _} = await_row(c, job, &(&1.state == "lost"))
    goes_on_b(c, t, "toolu_g4")
  end

  test "LostIsGiven: a run whose new job is never sent ends lost, as its older job did", c do
    {t, job} = die_on_a(c, "toolu_g7", :refuses)
    answers(c, "a")
    assert {:ok, _} = await_row(c, job, &(&1.state == "lost"))
    assert {:ok, :none} = Jobs.result(c.jobs, "run-toolu_g7")
    assert {:ok, :withdrawn} = Jobs.withdraw(c.jobs, "run-toolu_g7-2")
    beat(c, "b")

    assert {:ok, %{status: 69, output: out}} = Task.await(t, scaled(60_000))
    refute out =~ "started on b"
    assert out =~ "caf-run: the run on pool has no end (lost)"
    assert {:ok, %{late: "told"}} = await_row(c, job, &(&1.late == "told"))
    assert {:ok, %{id: ^job}} = Jobs.result(c.jobs, "run-toolu_g7")
  end

  test "a lost job read `lost` before its run hears so is not gone back to either", c do
    {t, job} = die_on_a(c, "toolu_g6", :hangs)

    # The run's own read is held, so the start of its new job is what it hears first.
    assert {:ok, reader} = TestHost.await(&lost_reader/0, &is_pid/1, scaled(20_000))
    :erlang.suspend_process(reader)
    answers(c, "a")

    # `Jobs` may have read the job by itself already, and then refuses this read as ended.
    Jobs.settle(c.jobs, job)
    assert {:ok, _} = await_row(c, job, &(&1.state == "lost"))
    goes_on_b(c, t, "toolu_g6")
  end

  # A run whose job on the quiet host a died with no exit, while the run waits for its job 2.
  defp die_on_a(c, id, quiet) do
    no_beat(c, "b")
    kill = ~s(case "$PWD" in '#{c.dir}/a/'*\) kill -KILL 0 ;; esac; exit 3)
    {t, job} = lose_on_a(c, id, kill, quiet)
    socket = Path.join([c.dir, "a", "jobs", job <> ".sock"])
    assert File.exists?(socket)
    expire_all_but(c, "b")
    no_beat(c, "b")
    assert {:ok, _} = await_row(c, "run-#{id}-2", &(&1.state == "asked"))
    File.write!(Path.join(c.dir, "go"), "")

    # Host a may answer only once the job reads dead: its holder removes the socket a moment after
    # the job's processes died, and a job still read alive is gone back to, rightly.
    gone = fn -> if File.exists?(socket), do: :held, else: {:ok, :gone} end
    assert {:ok, :gone} = TestHost.await(gone, scaled(20_000))
    {t, job}
  end

  defp goes_on_b(c, t, id) do
    assert %{state: "asked"} = row(c, "run-#{id}-2")
    beat(c, "b")
    assert {:ok, %{status: 3, output: out}} = Task.await(t, scaled(60_000))
    refute out =~ "caf-run: following"
    assert out =~ "caf-run: started on b (job run-#{id}-2)\n"
    %{lease: newer} = row(c, "run-#{id}-2")
    assert %{state: "lost", late: "stale", stale: ^newer} = row(c, "run-#{id}-1")
    assert {:ok, %{id: last, code: 3}} = Jobs.result(c.jobs, "run-#{id}")
    assert last == "run-#{id}-2"
  end
end
