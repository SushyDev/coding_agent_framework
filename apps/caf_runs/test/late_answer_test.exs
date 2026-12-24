defmodule CodingAgentFramework.Runs.LateAnswerTest do
  # F-874: a pool run that never had a job sent, whose `Jobs` did not answer one call. `Jobs` is
  # a stand-in that knows no job of the run and answers every other call as a busy one does, so
  # the plug and the follow are real and nothing here is timed but the follow's own deadline.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Runs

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

    %{dir: dir, opts: opts, secret: secret}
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

    assert {"retry " <> _, nil} = {first, then}
  end
end
