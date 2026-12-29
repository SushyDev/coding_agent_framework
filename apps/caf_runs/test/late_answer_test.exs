defmodule CodingAgentFramework.Runs.LateAnswerTest do
  # F-874: a pool run that never had a job sent, whose `Jobs` did not answer one call. `Jobs` is
  # a stand-in that knows no job of the run and answers every other call as a busy one does, so
  # the plug and the follow are real and nothing here is timed but the follow's own deadline.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Runs, Shell}

  @subject_long_wait 60_000
  @subject_short_wait 1_000

  defmodule BusyJobs do
    use GenServer

    def init(nil), do: {:ok, nil}

    def handle_call({:of_run, _run}, _from, s), do: {:reply, [], s}
    def handle_call({:history, _key}, _from, s), do: {:reply, [], s}
    def handle_call({:result, run}, _from, s), do: {:reply, {:refused, {:no_run, run}}, s}
    def handle_call(_request, _from, s), do: {:reply, {:unknown, {:jobs, :timeout}}, s}
  end

  setup do
    dir = test_dir()
    heavy = [%{match: ~r/^: suite\b/, class: :heavy, pool: true, name: "suite"}]
    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)
    jobs = start_supervised!(%{id: :jobs, start: {GenServer, :start_link, [BusyJobs, nil]}})
    # The kind's bound, far under the run's wait of 60 s, as 600 s is under one of an hour.
    follow = [dir: Path.join(dir, "follow"), jobs: jobs, interval: 50, floor: 300]
    follow = start_supervised!({Runs.Follow, follow})
    secret = runs_secret()

    opts =
      Runs.Plug.init(
        scheduler: fn -> nil end,
        units: fn _, _, _ -> {:ok, %{}} end,
        pool_units: fn _, _, _ -> {:ok, %{}} end,
        secret: secret,
        policy: runs,
        jobs: fn -> jobs end,
        follow: fn -> follow end,
        where: fn _, _ -> {:ok, %{project: "p", name: "fix-1", worktree: dir}} end,
        away: 100,
        poll: 20
      )

    %{dir: dir, opts: opts, secret: secret, follow: follow, runs: runs}
  end

  # The last line the plug answers a wrapper's ask of these fields.
  defp ask(c, more) do
    fields = %{class: "heavy", id: "t1", agent: "fix-1", pid: "1", start: "x", again: "0"}
    body = URI.encode_query(Map.merge(fields, Map.new(more)))

    conn =
      Plug.Test.conn(:post, "/runs", body)
      |> Plug.Conn.put_req_header("x-caf-secret", c.secret)
      |> Runs.Plug.call(c.opts)

    conn.resp_body |> String.split("\n", trim: true) |> List.last()
  end

  test "a run with nothing sent, whose Jobs did not answer, is asked again, never followed to a deadline",
       c do
    first = ask(c, pool: "1", cmd: ": suite", cwd: c.dir, wait: "60")

    # A wrapper told `follow` asks for no lease again: it reads the run's row until that ends.
    then = if first == "follow", do: ask(c, follow: "run-t1", again: "1")

    assert {"retry jobs " <> _, nil} = {first, then}
  end

  # The follow's floor is 300 ms, and it reads its rows each 50 ms.
  test "a run with nothing sent is refused at its own wait, not at its kind's bound before it",
       c do
    now = System.os_time(:millisecond)
    run = %{agent: "fix-1", key: nil, class: :heavy, command: ": suite", first: now - 10_000}

    {:ok, long} =
      Runs.Follow.ask(c.follow, Map.merge(run, %{id: "run-long", wait: @subject_long_wait}))

    {:ok, short} =
      Runs.Follow.ask(c.follow, Map.merge(run, %{id: "run-short", wait: @subject_short_wait}))

    assert long.deadline_at == run.first + 60_000
    assert short.deadline_at == run.first + 1_000

    # `short`'s wait passed, so it is refused at the next read, which leaves `long` queued.
    assert {:ok, %{state: "refused", line: "refused deadline -"}} =
             Runs.Follow.wait(c.follow, "run-short", scaled(10_000))

    assert {:ok, %{state: "queued"}} = Runs.Follow.row(c.follow, "run-long")

    # Once its job started, its deadline is its kind's bound from then.
    :ok = Runs.Follow.sent(c.follow, "run-long", "run-long-1", 1)
    assert {:ok, %{state: "sent", deadline_at: at}} = Runs.Follow.row(c.follow, "run-long")
    assert at < run.first + 60_000
  end

  # Nobody listens on the port: this listener's, closed.
  test "a wrapper that nobody answers says so on its schedule, and at its end", c do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    opts = [unanswered: 5_000, say: 2_000]
    :ok = Runs.prepare(c.runs, programs(), port, c.secret, opts)

    sh = ~s('#{Runs.wrapper(c.runs)}' heavy toolu_n1 fix-1 -- 'echo ran' 2>&1)
    sh = Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(60_000))
    assert {:ok, %{status: 75, output: out}} = sh

    why = "the framework did not answer"
    assert [_ | _] = said = Regex.scan(~r/caf-run: still waiting after (\d+) s \(#{why}\)\n/, out)
    # At most one line each 2 s, though it asks each second.
    times = for [_, s] <- said, do: String.to_integer(s)
    assert Enum.all?(Enum.zip([0 | times], times), fn {a, b} -> b - a >= 2 end)

    assert out =~
             ~r/caf-run: not run: no lease \(#{why}\); try again\ncaf-run: waited \d+ s; the last reason: #{why}\n\z/
  end
end
