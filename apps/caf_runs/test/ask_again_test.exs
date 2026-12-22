defmodule CodingAgentFramework.Runs.AskAgainTest do
  # F-759, `RemoteRun.tla`'s `Lost` and `AskAgain`: the wrapper itself, its first ask given no
  # answer, asks again as the same caller (`again=1`, its own pid and start time), and an end
  # read late (`ended unread <code>`) exits 69 and says the code. The plug is a stand-in that
  # answers each ask as the test sets, so the lost answer is certain.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Runs, Shell}

  defmodule StandIn do
    # Answers the asks in turn from the test's list, and keeps each ask's fields.
    @moduledoc false
    import Plug.Conn

    def init(agent), do: agent

    def call(conn, agent) do
      {:ok, body, conn} = read_body(conn)
      fields = URI.decode_query(body)

      answer =
        Agent.get_and_update(agent, fn %{answers: [a | rest], asks: asks} ->
          {a, %{answers: rest, asks: asks ++ [fields]}}
        end)

      send_resp(conn, 200, answer)
    end
  end

  setup do
    dir = test_dir()
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)
    # The first ask's answer is lost (an empty stream); the ask again reads the end late.
    answers = ["", "ended unread 0 fetch not_fetched late\n"]
    {:ok, agent} = Agent.start_link(fn -> %{answers: answers, asks: []} end)

    server =
      start_supervised!(
        {Bandit, plug: {StandIn, agent}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    heavy = [%{match: ~r/^: pinned\b/, class: :heavy, host: "box"}]
    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)
    :ok = Runs.prepare(runs, programs(), port, runs_secret())
    %{dir: dir, wt: wt, runs: runs, agent: agent}
  end

  test "a lost answer is asked again by the same caller, and an end read late exits 69", c do
    err = Path.join(c.dir, "err")
    w = Runs.wrapper(c.runs)
    sh = ~s(cd '#{c.wt}' && '#{w}' --host box heavy toolu_a1 fix-1 -- ': pinned' 2> '#{err}')

    assert {:ok, %{status: 69, output: ""}} =
             Shell.run(host(), program!(:sh), ["-c", sh], timeout: 60_000)

    assert File.read!(err) == "caf-run: the run ended 0; its log was not read\n"
    assert [first, again] = Agent.get(c.agent, & &1.asks)
    assert {first["again"], again["again"]} == {"0", "1"}

    assert {again["id"], again["pid"], again["start"]} ==
             {"toolu_a1", first["pid"], first["start"]}
  end
end
