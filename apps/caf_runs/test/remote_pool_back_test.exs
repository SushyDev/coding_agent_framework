defmodule CodingAgentFramework.Runs.RemotePoolBackTest do
  # A run that goes back to its lost job once the job's host answers (F-913, `LostJob.tla`).
  # The setup is `RemotePoolSetup`'s. Each test is named for the step or rule of
  # `RemotePlace.tla`'s `PoolSpec` it checks, or of the model it names.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemotePoolSetup
  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Jobs, Runs, TestHost}

  setup {CodingAgentFramework.RemotePoolSetup, :pool}

  defp times(out, text), do: length(String.split(out, text)) - 1

  @tag pool_units: %{"slot" => 1}, say: 200
  test "Back: a run whose lost job holds the unit its request waits for says so, and follows that job again",
       c do
    # The wrapper writes to a file, so the test sees the line as soon as it is said.
    said = Path.join(c.dir, "said")
    {t, job} = lose_on_a(c, "toolu_g1", "exit 3", :refuses, "exec >'#{said}' 2>&1;")
    expire_all_but(c, "b")

    # Host b is free, but the one slot is the lost job's own.
    assert {:ok, _} = await_row(c, "run-toolu_g1-2", &(&1.state == "asked"))
    assert {:ok, _} = queued(c, ["job:run-toolu_g1-2"])

    waits =
      ~r/caf-run: run-toolu_g1-2 waited \d+ s: the queue read its request at position 1; the run's own lost job #{job} on a holds slot\n/

    assert {:ok, _} = TestHost.await(fn -> File.read(said) end, &(&1 =~ waits), scaled(20_000))

    # The host answers its reads and still sends no beat: its lease keeps the lost mark.
    answers(c, "a")
    assert {:ok, _} = await_row(c, "run-toolu_g1-2", &(&1.reason == "withdrawn"))
    assert {:ok, %{state: "running"}} = await_row(c, job, &(&1.late == nil))
    assert %{lost_at: at, released_at: nil} = lease(c, "job:" <> job)
    assert is_integer(at)
    File.write!(Path.join(c.dir, "go"), "")

    assert {:ok, %{status: 3}} = Task.await(t, scaled(60_000))
    out = File.read!(said)
    assert times(out, "caf-run: #{job} lost on a; asking the pool again\n") == 1
    assert times(out, "caf-run: following #{job} on a again\n") == 1

    # Its log goes on from where it stopped, and nothing ran on b.
    assert {times(out, "first\n"), times(out, "on #{c.dir}/a/")} == {1, 1}
    refute out =~ "started on b"
    assert {:refused, {:no_job, _}} = Jobs.row(c.jobs, "run-toolu_g1-3")
    assert {:ok, %{id: ^job, code: 3, stale: nil}} = Jobs.result(c.jobs, "run-toolu_g1")
  end

  # F-924, `ScriptCut.tla`'s Mark: the end of the wrapper would end the request's place.
  @tag pool_units: %{"slot" => 1}, follow: true
  test "PlaceIsKept: a run that asks the pool again reads queued and is not marked cut", c do
    {t, job} = lose_on_a(c, "toolu_g9", "exit 3", :refuses)
    id = "run-toolu_g9"
    {:ok, %{caller: caller}} = Runs.Follow.row(c.follow, id)
    called = fn -> Runs.Follow.called(c.follow, [caller]) end
    assert {:ok, _} = TestHost.await(called, &match?([%{state: "sent"}], &1), scaled(20_000))
    expire_all_but(c, "b")

    assert {:ok, _} = queued(c, ["job:#{id}-2"])
    assert {:ok, [%{id: ^id, state: "queued", said: :open}]} = called.()
    assert {:ok, %{state: "sent", job: asked}} = Runs.Follow.row(c.follow, id)
    assert asked == id <> "-2"
    assert Runs.Follow.mark_cut(c.follow, [caller]) == {:refused, {:queued, [id]}}
    assert {:ok, %{cut_at: nil}} = Runs.Follow.row(c.follow, id)

    # The lost job is the run's again, so nothing waits in the queue for it.
    answers(c, "a")
    assert {:ok, _} = TestHost.await(called, &match?([%{state: "sent"}], &1), scaled(20_000))
    assert {:ok, %{job: ^job}} = Runs.Follow.row(c.follow, id)
    assert :ok = Runs.Follow.mark_cut(c.follow, [caller])
    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 3}} = Task.await(t, scaled(60_000))
  end

  test "EndUnread: a lost job that ended while nobody listened gives its whole log and its exit",
       c do
    no_beat(c, "b")
    {t, job} = lose_on_a(c, "toolu_g2", "echo x > '#{c.dir}/ended'; exit 3", :refuses)
    expire_all_but(c, "b")
    no_beat(c, "b")
    assert {:ok, _} = await_row(c, "run-toolu_g2-2", &(&1.state == "asked"))

    File.write!(Path.join(c.dir, "go"), "")
    ended = fn -> {:ok, File.exists?(Path.join(c.dir, "ended"))} end
    assert {:ok, true} = TestHost.await(ended, & &1, scaled(20_000))
    answers(c, "a")

    assert {:ok, %{status: 3, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "caf-run: following #{job} on a again\n"
    assert {times(out, "first\n"), times(out, "on #{c.dir}/a/")} == {1, 1}
    refute out =~ "unread"
    assert %{state: "refused"} = row(c, "run-toolu_g2-2")
  end

  test "a run whose read of its lost job is killed reads it again, and follows that job", c do
    no_beat(c, "b")
    {t, job} = lose_on_a(c, "toolu_g5", "exit 3", :hangs)
    expire_all_but(c, "b")
    no_beat(c, "b")
    assert {:ok, _} = await_row(c, "run-toolu_g5-2", &(&1.state == "asked"))

    # Host a answers nothing, so a read of it is under way for its whole bound.
    assert {:ok, reader} = TestHost.await(&lost_reader/0, &is_pid/1, scaled(20_000))
    ref = Process.monitor(reader)
    Process.exit(reader, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, scaled(5_000)

    answers(c, "a")
    assert {:ok, _} = await_row(c, "run-toolu_g5-2", &(&1.reason == "withdrawn"))
    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 3, output: out}} = Task.await(t, scaled(60_000))
    assert times(out, "caf-run: following #{job} on a again\n") == 1
  end

  test "a run that went back and lost its host once more asks the pool again", c do
    no_beat(c, "b")
    {t, job} = lose_on_a(c, "toolu_g3", "exit 3", :refuses)
    expire_all_but(c, "b")
    no_beat(c, "b")
    assert {:ok, _} = await_row(c, "run-toolu_g3-2", &(&1.state == "asked"))
    answers(c, "a")
    assert {:ok, _} = await_row(c, "run-toolu_g3-2", &(&1.reason == "withdrawn"))
    assert {:ok, _} = await_row(c, job, &(&1.late == nil))

    # Its lease still has the mark, so the first read that fails loses it.
    go_quiet(c, "a", :refuses)
    assert {:ok, _} = await_row(c, "run-toolu_g3-3", &(&1.state == "asked"))
    beat(c, "b")

    assert {:ok, %{status: 3, output: out}} = Task.await(t, scaled(60_000))
    assert times(out, "caf-run: #{job} lost on a; asking the pool again\n") == 2
    assert times(out, "caf-run: following #{job} on a again\n") == 1
    assert out =~ "caf-run: started on b (job run-toolu_g3-3)\n"

    # Its newest job was sent, so the older one is stopped once its host is back.
    answers(c, "a")
    assert {:ok, %{state: "canceled"}} = await_row(c, job, & &1.stale)
    assert {:ok, %{id: "run-toolu_g3-3"}} = Jobs.result(c.jobs, "run-toolu_g3")
  end
end
