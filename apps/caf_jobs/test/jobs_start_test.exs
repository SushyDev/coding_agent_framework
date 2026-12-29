defmodule CodingAgentFramework.JobsStartTest do
  # A job started by key, which wakes its starter.
  # `CodingAgentFramework.JobsSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.JobsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Jobs

  @subject_cut_timeout 500

  setup {CodingAgentFramework.JobsSetup, :hosts}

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
    {:ok, timeout} = start(c, "t", ["wait"], timeout: @subject_cut_timeout)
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
    # A read of the host that ran out of time is taken again at the next cue.
    cue = fn -> Jobs.cue(c.jobs, %{topic: :host}) end
    end_of = fn -> receive(do: ({:ended, %{job: ^id} = e} -> {:ok, e}), after: (0 -> nil)) end
    {:ok, told} = await_cued(c.jobs, cue, end_of, scaled(15_000))
    assert %{reason: "done", read: read} = told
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
end
