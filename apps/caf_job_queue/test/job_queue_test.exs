defmodule CodingAgentFramework.JobQueueTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.JobQueue.{Claim, Table}
  alias CodingAgentFramework.{Store, TestHost}

  doctest Table
  doctest Claim

  @claim_bound 30_000
  @beat_bound 3_600_000
  @lost 3_600_000

  defp path, do: Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")

  defp ask(key, fields \\ []) do
    Map.merge(
      %{
        module: "Runs",
        kind: :heavy,
        key: key,
        owner: %{pid: "<0.1.0>"},
        where: %{host: "w"},
        units: 1,
        repeats: true,
        timeout: 600_000,
        payload: %{command: "mix test"}
      },
      Map.new(fields)
    )
  end

  defp running(db, key, fields \\ []) do
    {:ok, job} = Table.ask(db, ask(key, fields), 1_000)
    {:ok, fence} = Table.grant(db, job.id, "w", 2_000)
    {:ok, :running} = Claim.claim(db, {job.id, fence}, "runs:w")
    {job.id, fence}
  end

  defp row(db, id) do
    {:ok, job} = Table.fetch(db, id)
    job
  end

  test "an ask is idempotent by its key, and a new job follows an ended one" do
    {:ok, db} = Table.open(path())
    {:ok, a} = Table.ask(db, ask("k"), 1_000)
    {:ok, fence} = Table.grant(db, a.id, "w", 2_000)

    # The same key finds the same row: its place, its grant and its fence, under a new owner.
    {:ok, again} = Table.ask(db, ask("k", owner: %{pid: "<0.2.0>"}), 5_000)
    assert {again.id, again.first, again.state, again.fence} == {a.id, 1_000, :granted, fence}
    assert again.owner == %{"pid" => "<0.2.0>"}

    # Another key, kind or module is another job.
    {:ok, other} = Table.ask(db, ask("k", kind: :light), 5_000)
    assert other.id != a.id

    {:ok, :running} = Claim.claim(db, {a.id, fence}, "runs:w")
    {:ok, :done} = Claim.finish(db, {a.id, fence}, :done, 0)
    {:ok, next} = Table.ask(db, ask("k"), 9_000)
    assert {next.state, next.first} == {:queued, 9_000} and next.id != a.id
  end

  test "an ask with no run timeout, or one out of shape, is refused before any row" do
    {:ok, db} = Table.open(path())

    for bad <- [nil, 0, -5, 1.5, "60"] do
      assert Table.ask(db, ask("k", timeout: bad), 1_000) == {:bad, :timeout}
    end

    assert Table.ask(db, Map.delete(ask("k"), :timeout), 1_000) == {:bad, :timeout}
    assert Table.ask(db, ask("k", kind: :landing), 1_000) == {:bad, :repeats}
    assert Store.query(db, "SELECT count(*) FROM job_queue", []) == [[0]]
  end

  test "the fence: a claim, beat or finish under an old fence is refused stale" do
    {:ok, db} = Table.open(path())
    {:ok, job} = Table.ask(db, ask("k"), 1_000)
    {:ok, old} = Table.grant(db, job.id, "w", 2_000)
    assert Table.withdraw(db, 2_000 + @claim_bound, @claim_bound, 0) == [job.id]
    {:ok, new} = Table.grant(db, job.id, "m", 40_000)
    assert new == old + 1

    assert Claim.claim(db, {job.id, old}, "late") == {:refused, :stale}
    assert Claim.claim(db, {job.id, new}, "jobs:m") == {:ok, :running}
    assert Claim.beat(db, {job.id, old}, :live) == {:refused, :stale}
    assert Claim.finish(db, {job.id, old}, :done, 0) == {:refused, :stale}
    assert Claim.beat(db, {job.id, new}, :live) == {:ok, :live}
    assert row(db, job.id).worker == "jobs:m"

    # A cancel's mark is read at the beat; the worker then finishes canceled with a reason.
    Store.update(db, "job_queue", job.id, end_asked: "canceled")
    assert Claim.beat(db, {job.id, new}, :live) == {:ok, {:end_asked, "canceled"}}
    assert Claim.finish(db, {job.id, new}, :canceled, nil) == {:bad, :reason}
    assert Claim.finish(db, {job.id, new}, :canceled, :canceled) == {:ok, :canceled}
    assert Claim.beat(db, {job.id, new}, :live) == {:refused, :stale}
  end

  test "the run timeout: the worker finishes failed timeout, and a late finish is stale" do
    {:ok, db} = Table.open(path())
    {id, fence} = running(db, "k")
    assert Claim.finish(db, {id, fence}, :failed, :timeout) == {:ok, :failed}
    assert Claim.finish(db, {id, fence}, :done, 0) == {:refused, :stale}
    assert %{state: :failed, reason: "timeout", timeout: 600_000} = row(db, id)
  end

  test "the withdraw: an unclaimed grant goes back to queued at its place" do
    {:ok, db} = Table.open(path())
    {:ok, job} = Table.ask(db, ask("k"), 1_000)
    {:ok, fence} = Table.grant(db, job.id, "w", 2_000)

    assert Table.withdraw(db, 2_000 + @claim_bound - 1, @claim_bound, 0) == []
    # After a restart at 20 s the bound counts from the start, so its worker can still claim.
    assert Table.withdraw(db, 2_000 + @claim_bound, @claim_bound, 20_000) == []
    assert Table.withdraw(db, 20_000 + @claim_bound, @claim_bound, 20_000) == [job.id]
    assert %{state: :queued, first: 1_000, host: nil, fence: ^fence} = row(db, job.id)
    assert Claim.claim(db, {job.id, fence}, "late") == {:refused, :stale}
  end

  test "the sweep after a restart: work read gone or unbeaten past the bound leaves running" do
    path = path()
    {:ok, db} = Table.open(path)
    {heavy, _} = running(db, "heavy")
    {start, _} = running(db, "start", kind: :start, repeats: false)
    {gone, gone_fence} = running(db, "gone", repeats: false)
    {:ok, :gone} = Claim.beat(db, {gone, gone_fence}, :gone)
    :ok = Store.let_go(db)

    # The node starts again, reads the rows, and sweeps with its start as `since`.
    {:ok, db} = Table.open(path)
    since = System.os_time(:millisecond)
    assert Table.sweep(db, since, @beat_bound, since) == [{gone, :failed}]
    assert %{state: :failed, reason: "worker_gone"} = row(db, gone)

    assert Table.sweep(db, since + @beat_bound, @beat_bound, since) ==
             Enum.sort([{heavy, :queued}, {start, :failed}])

    assert %{state: :queued, first: 1_000, worker: nil} = row(db, heavy)
    assert %{state: :failed, reason: "worker_gone"} = row(db, start)
  end

  test "the lost release: granted jobs go back at once, running ones only past the lost bound" do
    {:ok, db} = Table.open(path())
    {run, fence} = running(db, "run")
    {land, _} = running(db, "land", kind: :landing, repeats: false)
    {:ok, waiting} = Table.ask(db, ask("waiting"), 1_000)
    {:ok, _} = Table.grant(db, waiting.id, "w", 2_000)

    assert Table.host_lost(db, "w", 10_000) == %{withdrawn: [waiting.id], marked: [run, land]}
    assert row(db, waiting.id).state == :queued
    # A marked job is the lost release's, never the sweep's, and its units stay held.
    assert Table.sweep(db, 10_000 + @beat_bound * 2, @beat_bound, 0) == []
    assert Table.release_lost(db, "w", 10_000 + @lost - 1, @lost) == []

    assert Table.release_lost(db, "w", 10_000 + @lost, @lost) ==
             Enum.sort([{run, :queued}, {land, :failed}])

    assert %{state: :failed, reason: "host_lost"} = row(db, land)
    assert %{state: :queued, first: 1_000, lost_at: nil} = row(db, run)
    assert Claim.finish(db, {run, fence}, :done, 0) == {:refused, :stale}
  end

  test "a host that beats again within the lost bound keeps its running jobs" do
    {:ok, db} = Table.open(path())
    {run, fence} = running(db, "run")
    assert %{marked: [^run]} = Table.host_lost(db, "w", 10_000)
    assert Table.host_back(db, "w") == [run]
    assert Table.release_lost(db, "w", 10_000 + @lost, @lost) == []
    assert Claim.finish(db, {run, fence}, :done, 0) == {:ok, :done}
  end

  test "one writer and two claimers: one grant is claimed once" do
    path = path()
    {:ok, db} = Table.open(path)
    {:ok, job} = Table.ask(db, ask("k"), 1_000)
    {:ok, fence} = Table.grant(db, job.id, "w", 2_000)
    parent = self()

    claimers =
      for name <- ["one", "two"] do
        Task.async(fn ->
          {:ok, own} = Table.open(path)
          send(parent, {:ready, self()})
          receive do: (:go -> :ok)
          answer = Claim.claim(own, {job.id, fence}, name)
          :ok = Store.let_go(own)
          {name, answer}
        end)
      end

    pids =
      for _ <- claimers do
        assert_receive {:ready, pid}
        pid
      end

    Enum.each(pids, &send(&1, :go))
    answers = Task.await_many(claimers, TestHost.scaled(5_000))

    assert Enum.sort(Enum.map(answers, &elem(&1, 1))) == [{:ok, :running}, {:refused, :stale}]
    {winner, _} = Enum.find(answers, &match?({_, {:ok, _}}, &1))
    assert row(db, job.id).worker == winner
  end
end
