defmodule CodingAgentFramework.Runs.NodeRunsTest do
  # A heavy command of a node's agent under a lease of the instance (F-891, unit 10b), named after the rules
  # of `model/tla/HostRun.tla`. The wrapper, its `sh`, `curl` and `ps`, the plug and its port are real. The
  # test plays the link and the instance: it reads the node's facts and writes the orders.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Runs, Shell, Store}
  alias CodingAgentFramework.Runs.{NodeAsker, NodePlug, NodeRuns}

  doctest NodeRuns
  doctest NodePlug

  @secret "node-s3cret"
  # Longer than a wrapper takes to ask, and short enough to wait for.
  @subject_wait 3

  setup do
    dir = test_dir()
    path = Path.join(dir, "node.db")
    {:ok, runs} = Runs.new(dir, programs(), [])
    {:ok, db} = NodeRuns.open(path)

    # One process writes, as `Link.Node` does. It keeps the facts, the orders and whether the link is up.
    world = %{db: db, facts: [], orders: [], up: true}
    link = start_supervised!({Agent, fn -> world end}, id: :link)

    ctx = %{dir: dir, path: path, runs: runs, link: link}
    asker!(ctx)
    listen(ctx)
    ctx
  end

  # The name is this test's own, so two run in one VM.
  defp name(test), do: :"node_asker_#{:erlang.phash2(test)}"
  defp find(test \\ self()), do: Process.whereis(name(test))

  defp asker!(ctx) do
    opts = [
      path: ctx.path,
      write: &write(ctx.link, &1),
      orders: fn -> {:ok, Agent.get(ctx.link, & &1.orders)} end,
      up?: fn -> Agent.get(ctx.link, & &1.up) end,
      fence: &if(&1 == "app-fix", do: 2),
      states: &Runs.states(ctx.runs, &1),
      every: 50,
      again_after: 50
    ]

    start = {GenServer, :start_link, [NodeAsker, opts, [name: name(self())]]}
    start_supervised!(%{id: :asker, start: start, restart: :temporary})
  end

  defp listen(%{runs: runs}) do
    test = self()
    opts = [runs: fn -> find(test) end, secret: @secret, beat: 100]
    bandit = {Bandit, plug: {NodePlug, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
    {:ok, {_, port}} = bandit |> start_supervised!() |> ThousandIsland.listener_info()
    :ok = Runs.prepare(runs, programs(), port, @secret, tell: true)
  end

  defp write(link, fun) do
    Agent.get_and_update(link, fn s ->
      {:ok, facts} = Store.transaction(s.db, fn -> {:ok, fun.(s.db)} end)
      {{:ok, []}, %{s | facts: s.facts ++ facts}}
    end)
  end

  # The wrapper in a process of its own. Its standard error goes to a file, which the test reads.
  defp wrapped(ctx, id, command, opts \\ "") do
    err = Path.join(ctx.dir, "#{id}.err")
    line = ~s(exec '#{Runs.wrapper(ctx.runs)}' #{opts} heavy #{id} app-fix -- "$1" 2> '#{err}')

    task =
      Task.async(fn ->
        args = ["-c", line, "sh", command]
        Shell.run(host(), program!(:sh), args, timeout: scaled(60_000))
      end)

    %{task: task, err: err}
  end

  defp ended(%{task: task}) do
    {:ok, %{status: status, output: output}} = Task.await(task, scaled(60_000))
    {status, output}
  end

  defp facts(ctx, kind), do: for(%{kind: ^kind} = f <- Agent.get(ctx.link, & &1.facts), do: f)

  defp fact(ctx, kind, run) do
    {:ok, fact} =
      await(fn ->
        case Enum.find(facts(ctx, kind), &(&1.body["run"] == run)) do
          nil -> {:not_yet, Agent.get(ctx.link, & &1.facts)}
          fact -> {:ok, fact}
        end
      end)

    fact
  end

  # The instance's order for the run of a fact.
  defp order(ctx, %{agent: agent, fence: fence, body: body}, line) do
    body = body |> Map.take(~w(run pid start class)) |> Map.put("line", line)

    Agent.update(ctx.link, fn s ->
      order = %{n: length(s.orders) + 1, agent: agent, kind: "run", fence: fence, body: body}
      %{s | orders: s.orders ++ [order]}
    end)

    NodeAsker.look(find())
  end

  defp up(ctx, up?) do
    Agent.update(ctx.link, &%{&1 | up: up?})
    NodeAsker.link(find())
  end

  defp said(run, text) do
    {:ok, _} =
      await(fn ->
        case File.read(run.err) do
          {:ok, got} -> if got =~ text, do: {:ok, got}, else: {:not_yet, got}
          none -> {:not_yet, none}
        end
      end)
  end

  test "a run waits for the instance's word, becomes the command, and is told over once", ctx do
    gate = Path.join(ctx.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    run = wrapped(ctx, "toolu_1", "echo $$; exec cat '#{gate}'", "--place app:suite")
    asked = fact(ctx, "run", "toolu_1")

    assert %{agent: "app-fix", fence: 2} = asked
    assert %{"class" => "heavy", "command" => "echo $$" <> _, "place" => "app:suite"} = asked.body
    assert asked.body["wait"] > 0

    # The secret is in a file that the user alone reads, and in no command line.
    {shown, 0} = System.cmd(program!(:ps), ["-A", "-ww", "-o", "args="])
    assert shown =~ "runs.curl"
    refute shown =~ @secret
    assert %{mode: mode} = File.stat!(Path.join(ctx.dir, "runs.curl"))
    assert Bitwise.band(mode, 0o777) == 0o600

    order(ctx, asked, "queued (position 2)")
    said(run, "caf-run: queued (position 2)\n")
    order(ctx, asked, "granted 7")

    # The connection ends as the command begins, and that is no end. Two looks see the process.
    {:ok, _} = await(fn -> if waiting() == %{}, do: {:ok, :left}, else: {:not_yet, waiting()} end)
    for _ <- 1..2, do: looked()
    assert facts(ctx, "run_over") == []

    File.write!(gate, "go\n")
    assert ended(run) == {0, "#{asked.body["pid"]}\ngo\n"}
    fact(ctx, "run_over", "toolu_1")
    looked()
    assert [%{fence: 2, body: %{"run" => "toolu_1"}}] = facts(ctx, "run_over")
    assert [%{about: 1}, %{about: 2}] = facts(ctx, "done")
    assert [_] = facts(ctx, "run")

    # Another process under the id of a run that was.
    again = wrapped(ctx, "toolu_1", "echo no")
    assert ended(again) == {75, ""}
    said(again, "the lease was refused (used)")
  end

  defp waiting, do: state_of(find()).waits

  defp looked do
    NodeAsker.look(find())
    state_of(find())
  end

  test "a refusal ends the wrapper with its reason, and nothing runs", ctx do
    run = wrapped(ctx, "toolu_1", "echo ran")
    order(ctx, fact(ctx, "run", "toolu_1"), "refused no_member - held: a new disk")
    assert ended(run) == {75, ""}
    said(run, "caf-run: not run (no_member held: a new disk)")
    fact(ctx, "run_over", "toolu_1")
  end

  # Rules 1 and 4.
  test "a node that starts again joins a run that waits, and watches one that runs", ctx do
    gate = Path.join(ctx.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    first = wrapped(ctx, "toolu_1", "echo on > '#{gate}.ran'; exec cat '#{gate}'")
    order(ctx, fact(ctx, "run", "toolu_1"), "granted 7")
    {:ok, _} = await(fn -> if File.exists?(gate <> ".ran"), do: {:ok, :on}, else: :not_yet end)
    second = wrapped(ctx, "toolu_2", "echo two")
    asked = fact(ctx, "run", "toolu_2")

    :ok = stop_supervised(:asker)
    said(second, "not granted yet (node_restart)")
    asker!(ctx)
    order(ctx, asked, "granted 8")
    assert ended(second) == {0, "two\n"}
    assert length(facts(ctx, "run")) == 2

    fact(ctx, "run_over", "toolu_2")
    assert [_only] = facts(ctx, "run_over")
    File.write!(gate, "go\n")
    assert ended(first) == {0, "go\n"}
    fact(ctx, "run_over", "toolu_1")
  end

  # The scope's end kills the command with its agent.
  test "a command that is killed is over, and so is a wrapper that waits", ctx do
    runs = wrapped(ctx, "toolu_1", "echo on > '#{ctx.dir}/on'; exec sleep 600")
    on = fact(ctx, "run", "toolu_1")
    order(ctx, on, "granted 7")
    {:ok, _} = await(fn -> if File.exists?("#{ctx.dir}/on"), do: {:ok, :on}, else: :not_yet end)
    waits = wrapped(ctx, "toolu_2", "echo no")
    asked = fact(ctx, "run", "toolu_2")

    for %{body: %{"pid" => pid}} <- [on, asked],
        do: {_, 0} = System.cmd(program!(:kill), ["-KILL", pid])

    for run <- ["toolu_1", "toolu_2"], do: fact(ctx, "run_over", run)
    # A grant that comes late is given to nobody, and changes nothing.
    order(ctx, asked, "granted 8")
    looked()
    assert NodeRuns.get(Agent.get(ctx.link, & &1.db), "toolu_2").state == "over"
    assert length(facts(ctx, "run_over")) == 2

    for run <- [runs, waits] do
      assert {status, ""} = ended(run)
      assert status != 0
    end
  end

  # Rule 6.
  test "an order for a run that a new store does not know makes its row, and it is watched",
       ctx do
    sleeper = Port.open({:spawn_executable, program!(:sleep)}, args: ["600"])
    {:os_pid, pid} = Port.info(sleeper, :os_pid)
    {start, 0} = System.cmd(program!(:ps), ["-o", "lstart=", "-p", "#{pid}"], env: ps_env())
    {:ok, process} = Runs.caller("#{pid}", start)
    [_, start] = String.split(process, " ", parts: 2)
    body = %{"run" => "toolu_9", "pid" => "#{pid}", "start" => start, "class" => "heavy"}

    order(ctx, %{agent: "gone", fence: 1, body: body}, nil)
    looked()
    assert [%{about: 1, agent: "gone"}] = facts(ctx, "done")
    assert facts(ctx, "run_over") == []
    {_, 0} = System.cmd(program!(:kill), ["-KILL", "#{pid}"])
    assert %{agent: "gone", fence: 1} = fact(ctx, "run_over", "toolu_9")
  end

  defp ps_env, do: [{"LC_ALL", "C"}, {"TZ", "UTC"}]

  test "with the link down a run waits, says so, and ends at its own wait", ctx do
    up(ctx, false)
    run = wrapped(ctx, "toolu_1", "echo no", "--wait #{@subject_wait}")
    said(run, "caf-run: queued (no link to the instance since ")
    assert ended(run) == {75, ""}
    said(run, "the lease was refused (caller_gone)")
    fact(ctx, "run_over", "toolu_1")

    # One that waits hears that the link went, and goes on when it is back.
    up(ctx, true)
    run = wrapped(ctx, "toolu_2", "echo two")
    asked = fact(ctx, "run", "toolu_2")
    up(ctx, false)
    said(run, "no link to the instance")
    up(ctx, true)
    order(ctx, asked, "granted 8")
    assert ended(run) == {0, "two\n"}
  end

  test "what this host cannot do yet is refused by its name, and stores nothing", ctx do
    for {opts, what} <- [{"--host box", "--host"}, {"--pool", "--pool"}] do
      run = wrapped(ctx, "toolu_1", "echo no", opts)
      assert ended(run) == {75, ""}
      said(run, "caf-run: not run (not_on_this_host #{what})")
    end

    line = ~s('#{Runs.wrapper(ctx.runs)}' landing toolu_2 app-fix -- 'echo no' 2>&1)
    {out, 75} = System.cmd(program!(:sh), ["-c", line])
    assert out =~ "not run (not_on_this_host class landing)"

    line = ~s('#{Runs.wrapper(ctx.runs)}' heavy toolu_3 stranger -- 'echo no' 2>&1)
    {out, 75} = System.cmd(program!(:sh), ["-c", line])
    assert out =~ "not run (no_agent)"
    assert Agent.get(ctx.link, & &1.facts) == []
  end
end
