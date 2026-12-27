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
             Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(60_000))

    assert File.read!(err) == "caf-run: the run ended 0; its log was not read\n"
    assert [first, again] = Agent.get(c.agent, & &1.asks)
    assert {first["again"], again["again"]} == {"0", "1"}

    assert {again["id"], again["pid"], again["start"]} ==
             {"toolu_a1", first["pid"], first["start"]}
  end

  # F-894, `RemoteRun.tla`'s `ChangeTold`: the end line's field says what the run changed.
  for {line, status, said} <- [
        {"ended exit 3 fetch done changed unknown", 3,
         "whether the run changed files on box is not known"},
        {"ended exit 0 fetch none changed 1 a changed unknown", 0,
         "the run changed 1 file(s) on box, not brought back: a changed unknown"},
        {"ended timeout 5 fetch none changed 2 a, b", 124,
         "the run changed 2 file(s) on box, not brought back: a, b"}
      ] do
    test "ChangeTold: the wrapper reads `#{line}`", c do
      {status, err} = answered(c, unquote(line))
      assert status == unquote(status)
      assert err =~ "caf-run: #{unquote(said)}\n"
    end
  end

  test "ChangeTold: an unknown end whose reason holds the word is said whole", c do
    {status, err} = answered(c, "ended unknown sync changed 2 words")
    assert status == 69
    assert err =~ "has no end (sync changed 2 words)"
    refute err =~ "the run changed"
  end

  # F-894, `RemoteRun.tla`'s `LightSaysChange`: a light run that changed a file, or may have, never
  # reads as its command's own end.
  for {line, status, said} <- [
        {"ended exit 0 fetch none changed 1 a", 73,
         "the command ended 0; a light run may change"},
        {"ended exit 3 fetch none changed unknown", 73, "the command ended 3; a light run may"},
        {"ended exit 3 fetch none", 3, ""},
        {"ended timeout 5 fetch none changed 1 a", 124, "the run changed 1 file(s)"},
        {"ended unknown lost", 69, "has no end (lost)"}
      ] do
    test "LightSaysChange: a light run reads `#{line}`", c do
      {status, err} = answered(c, unquote(line), "--as x --pool light")
      assert status == unquote(status)
      assert err =~ unquote(said)
    end
  end

  test "Here: a light run answered `here` runs in the worktree and keeps its code", c do
    command = "pwd > ran; exit 4"

    {status, err} =
      answered(c, "here no host takes it now: b full", "--as x --pool light", command)

    assert {status, err} == {4, "caf-run: no host takes it now: b full; running here\n"}
    assert File.read!(Path.join(c.wt, "ran")) == c.wt <> "\n"

    assert {4, ""} = answered(c, "here", "--as x light", command)

    assert %{"as" => "x", "class" => "light", "cmd" => ^command} =
             List.last(Agent.get(c.agent, & &1.asks))
  end

  # The wrapper's exit and errors once its one ask is answered `line`.
  defp answered(c, line, how \\ "--host box heavy", command \\ ": pinned") do
    Agent.update(c.agent, &%{&1 | answers: [line <> "\n"]})
    err = Path.join(c.dir, "err")
    w = Runs.wrapper(c.runs)
    sh = ~s(cd '#{c.wt}' && '#{w}' #{how} toolu_a2 fix-1 -- '#{command}' 2> '#{err}')

    {:ok, %{status: status}} =
      Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(60_000))

    {status, File.read!(err)}
  end
end
