defmodule CodingAgentFramework.Runs.NodeRunsTest do
  # A heavy command of a node's agent under a lease of the instance (F-891, unit 10b), named after the rules
  # of `model/tla/HostRun.tla`. The wrapper, its `sh`, `curl` and `ps`, the plug and its port are real. The
  # test plays the link and the instance: it reads the node's facts and writes the orders.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Own, Runs, Shell, Store}
  alias CodingAgentFramework.Runs.{LogLines, NodeAsker, NodeOwn, NodePlug, NodeRuns}

  doctest LogLines
  doctest NodeRuns
  doctest NodePlug

  # `Own`, whose proof needs a scope of systemd. The processes and the signal are real.
  defmodule OwnStandIn do
    @moduledoc false
    def prove(at, caller, {:pid, pid}),
      do: if(caller == at.owner, do: {:ok, %{pid: pid, start: 1}}, else: {:refused, :not_own})

    def owner(at, key), do: tap({:ok, at.owner}, fn _ -> send(at.test, {:owner, key}) end)

    def signal(at, %{pid: pid}, :term) do
      if at[:stays], do: nil, else: {_, 0} = System.cmd(at.kill, ["-TERM", "#{pid}"])
      send(at.test, {:signal, pid})
      {:ok, %{pid: pid, signal: :term, sent: true, gone: !at[:stays]}}
    end
  end

  @secret "node-s3cret"
  # Longer than a wrapper takes to ask, and short enough to wait for.
  @subject_wait 3
  # How often a wrapper is told that the link is down.
  @subject_note 200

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
      logs: Path.join(ctx.dir, "run-logs"),
      trees: %{dir: Path.join(ctx.dir, "run-trees"), programs: ctx[:programs] || programs()},
      worktree: fn _agent -> ctx[:tree] end,
      every: 50,
      again_after: 50
    ]

    start = {GenServer, :start_link, [NodeAsker, opts, [name: name(self())]]}
    start_supervised!(%{id: :asker, start: start, restart: :temporary})
  end

  defp listen(%{runs: runs} = ctx) do
    test = self()

    opts = [
      runs: fn -> find(test) end,
      owner: ctx[:owner],
      secret: @secret,
      beat: 100,
      tail: 20,
      note_every: @subject_note
    ]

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
  defp wrapped(ctx, id, command, opts \\ "", to \\ "") do
    err = Path.join(ctx.dir, "#{id}.err")

    cd = if ctx[:tree], do: "cd '#{ctx.tree}' && "

    line =
      ~s(#{cd}exec '#{Runs.wrapper(ctx.runs)}' #{opts} heavy #{id} app-fix -- "$1" #{to} 2> '#{err}')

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
  defp order(ctx, %{agent: agent, fence: fence, body: body}, line, more \\ %{}) do
    body = body |> Map.take(~w(run pid start class)) |> Map.put("line", line) |> Map.merge(more)

    Agent.update(ctx.link, fn s ->
      order = %{n: length(s.orders) + 1, agent: agent, kind: "run", fence: fence, body: body}
      %{s | orders: s.orders ++ [order]}
    end)

    if asker = find(), do: NodeAsker.look(asker)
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
    # A host with no scopes proves no name, and says so.
    assert asked.body["owner"] == "typed"
    assert asked.body["wait"] > 0

    # The secret is in a file that the user alone reads, and in no command line.
    {shown, 0} = System.cmd(program!(:ps), ["-A", "-ww", "-o", "args="])
    assert shown =~ "runs.curl"
    refute shown =~ @secret
    assert %{mode: mode} = File.stat!(Path.join(ctx.dir, "runs.curl"))
    assert Bitwise.band(mode, 0o777) == 0o600

    order(ctx, asked, "queued (position 2)")
    said(run, "caf-run: queued (position 2)\n")
    order(ctx, asked, "note waits 60 s: fetch; asked again each 5 s")
    said(run, "caf-run: waits 60 s: fetch; asked again each 5 s\n")
    order(ctx, asked, "granted 7")

    # The connection ends as the command begins, and that is no end. Two looks see the process.
    {:ok, _} = await(fn -> if waiting() == %{}, do: {:ok, :left}, else: {:not_yet, waiting()} end)
    for _ <- 1..2, do: looked()
    assert facts(ctx, "run_over") == []

    write_pipe!(gate, "go\n")
    assert ended(run) == {0, "#{asked.body["pid"]}\ngo\n"}
    fact(ctx, "run_over", "toolu_1")
    looked()
    assert [%{fence: 2, body: %{"run" => "toolu_1"}}] = facts(ctx, "run_over")
    assert [%{about: 1}, %{about: 2}, %{about: 3}] = facts(ctx, "done")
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
    write_pipe!(gate, "go\n")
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

  # A run on another host, named after the rules of `model/tla/HostLog.tla`. The test appends as the instance
  # does. The wrapper's output goes to a file, so the test sees each line as it is printed.
  defp elsewhere(ctx, id, opts \\ "") do
    run = wrapped(ctx, id, "mix test", opts, "> '#{ctx.dir}/#{id}.out'")
    {Map.put(run, :out, Path.join(ctx.dir, "#{id}.out")), fact(ctx, "run", id)}
  end

  defp job(asked, n \\ 1), do: "run-#{asked.body["run"]}-#{n}"

  defp started(ctx, asked, n \\ 1) do
    job = job(asked, n)
    order(ctx, asked, "started on box (job #{job})", %{"job" => job, "host" => "box"})

    {:ok, _} =
      await(fn -> if File.exists?(log(ctx, asked, n)), do: {:ok, :on}, else: :not_yet end)
  end

  defp log(ctx, asked, n \\ 1),
    do: Path.join([ctx.dir, "run-logs", asked.body["run"], job(asked, n) <> ".log"])

  defp append(ctx, asked, text, n \\ 1), do: File.write!(log(ctx, asked, n), text, [:append])

  defp ends(ctx, asked, size, more \\ %{}, line \\ "ended exit 3 fetch none"),
    do:
      order(
        ctx,
        asked,
        line,
        Map.merge(%{"job" => job(asked), "host" => "box", "size" => size}, more)
      )

  defp printed(run, text) do
    {:ok, _} =
      await(fn -> if File.read!(run.out) == text, do: {:ok, text}, else: {:not_yet, text} end)
  end

  # The connection ends, and the wrapper asks again.
  defp cut(ctx) do
    :ok = stop_supervised(:asker)
    asker!(ctx)
    {:ok, _} = await(fn -> if waiting() == %{}, do: :not_yet, else: {:ok, :back} end)
  end

  test "a log is printed byte by byte as it is, however it was cut, and the end comes after it",
       ctx do
    {run, asked} = elsewhere(ctx, "toolu_1")
    order(ctx, asked, "queued (position 2)")
    started(ctx, asked)
    said(run, "caf-run: started on box (job run-toolu_1-1)")

    # In a character of two bytes, in a line that is written over, and in a last text without a newline.
    append(ctx, asked, "one\nca\xC3")
    printed(run, "one\n")
    cut(ctx)
    append(ctx, asked, "\xA9\n10%\r2")
    printed(run, "one\ncaé\n")
    cut(ctx)
    append(ctx, asked, "0%\r\n\nla")
    printed(run, "one\ncaé\n10%\r20%\r\n\n")
    cut(ctx)
    append(ctx, asked, "st")

    all = "one\ncaé\n10%\r20%\r\n\nlast"
    ends(ctx, asked, byte_size(all))
    assert ended(run) == {3, ""}
    assert File.read!(run.out) == all
    refute File.read!(run.err) =~ "missing"
    fact(ctx, "run_over", "toolu_1")
    refute File.exists?(Path.dirname(log(ctx, asked)))
    assert [_] = facts(ctx, "run")
  end

  test "an end that came while the node was down is told after the whole log", ctx do
    {run, asked} = elsewhere(ctx, "toolu_1")
    started(ctx, asked)
    append(ctx, asked, "one\n")
    printed(run, "one\n")
    :ok = stop_supervised(:asker)
    append(ctx, asked, "two\nthree")
    ends(ctx, asked, 13)
    asker!(ctx)
    assert ended(run) == {3, ""}
    assert File.read!(run.out) == "one\ntwo\nthree"
  end

  test "the end says what of the log is missing, and the exit code stays the job's", ctx do
    code = "; the exit code is the job's own"

    for {id, size, more, line, status, note} <- [
          {"a", 1238, %{}, "ended exit 3 fetch none", 3,
           "1234 bytes at the end of the log are missing here#{code}"},
          {"b", 4, %{"gap" => "unread"}, "ended exit 3 fetch none", 3,
           "the rest of the log could not be read, after 4 bytes#{code}"},
          {"c", 4, %{"gap" => "cut"}, "ended exit 3 fetch none", 3,
           "the log is cut here after 4 bytes; the whole log is on box (job run-c-1)"},
          {"d", 1238, %{}, "ended unknown lost", 69,
           "1234 bytes at the end of the log are missing here"}
        ] do
      {run, asked} = elsewhere(ctx, id)
      started(ctx, asked)
      append(ctx, asked, "one\n")
      ends(ctx, asked, size, more, line)
      assert ended(run) == {status, ""}
      assert File.read!(run.out) == "one\n"
      assert "caf-run: #{note}" in String.split(File.read!(run.err), "\n")
    end
  end

  test "a second job in the place of a lost one is printed from its own first line", ctx do
    {run, asked} = elsewhere(ctx, "toolu_1")
    started(ctx, asked)
    append(ctx, asked, "one\ntwo\n")
    printed(run, "one\ntwo\n")
    started(ctx, asked, 2)
    append(ctx, asked, "again\n", 2)
    printed(run, "one\ntwo\nagain\n")
    cut(ctx)
    append(ctx, asked, "last\n", 2)
    ends(ctx, asked, 11, %{"job" => job(asked, 2)})
    assert ended(run) == {3, ""}
    assert File.read!(run.out) == "one\ntwo\nagain\nlast\n"
  end

  test "with the link down a run elsewhere goes on, and its wrapper says why nothing comes",
       ctx do
    {run, asked} = elsewhere(ctx, "toolu_1")
    started(ctx, asked)
    up(ctx, false)
    said(run, "; the run on box goes on, and its log comes when the link is back\n")
    assert File.read!(run.err) =~ "caf-run: no link since "
    up(ctx, true)
    append(ctx, asked, "one\n")
    ends(ctx, asked, 4)
    assert ended(run) == {3, ""}
    assert File.read!(run.out) == "one\n"
  end

  # Rule 4 of `HostRun.tla`: the same step removes the log.
  test "a wrapper that is killed while the node is down is over, and its log is gone", ctx do
    {run, asked} = elsewhere(ctx, "toolu_1")
    started(ctx, asked)
    append(ctx, asked, "one\n")
    :ok = stop_supervised(:asker)
    {_, 0} = System.cmd(program!(:kill), ["-KILL", asked.body["pid"]])
    assert {status, ""} = ended(run)
    assert status != 0
    asker!(ctx)
    fact(ctx, "run_over", "toolu_1")
    refute File.exists?(Path.dirname(log(ctx, asked)))
  end

  test "an ask with no count gets the log from its first line, one with a count the rest", ctx do
    sleeper = Port.open({:spawn_executable, program!(:sleep)}, args: ["600"])
    {:os_pid, pid} = Port.info(sleeper, :os_pid)
    {start, 0} = System.cmd(program!(:ps), ["-o", "lstart=", "-p", "#{pid}"], env: ps_env())
    {:ok, process} = Runs.caller("#{pid}", start)
    [_, start] = String.split(process, " ", parts: 2)
    body = %{"run" => "toolu_9", "pid" => "#{pid}", "start" => start, "class" => "heavy"}
    asked = %{agent: "app-fix", fence: 2, body: body}

    fields = %{
      "class" => "heavy",
      "id" => "toolu_9",
      "agent" => "app-fix",
      "follow" => "run-toolu_9"
    }

    fields = Map.merge(fields, %{"pid" => "#{pid}", "start" => start})
    opts = NodePlug.init(runs: fn -> find() end, owner: nil, secret: @secret)

    follow = fn more ->
      conn = Plug.Test.conn(:post, "/runs", URI.encode_query(Map.merge(fields, more)))
      conn |> Plug.Conn.put_req_header("x-caf-secret", @secret) |> NodePlug.call(opts)
    end

    assert follow.(%{}).resp_body == "unknown no_run\n"
    started(ctx, asked)
    append(ctx, asked, "one\ntwo\nlast")
    ends(ctx, asked, 12)
    looked()
    first = "started on box (job run-toolu_9-1)\nfollowed\no one\no two\n"
    rest = "p last\nended exit 3 fetch none\n"
    assert follow.(%{}).resp_body == first <> "\n" <> rest
    assert follow.(%{"got" => "1", "job" => "run-toolu_9-1"}).resp_body == "o two\n\n" <> rest
    assert follow.(%{"got" => "2", "job" => "run-toolu_9-0"}).resp_body == first <> "\n" <> rest
    {_, 0} = System.cmd(program!(:kill), ["-KILL", "#{pid}"])
  end

  # The snapshot of the agent's worktree, named after the rules of `model/tla/RunTree.tla`.
  defp killer(more \\ %{}) do
    at = Map.merge(%{owner: "app-fix", kill: program!(:kill), test: self()}, more)
    test = self()
    %{own: {OwnStandIn, at}, runs: fn -> find(test) end}
  end

  # HostLog.tla's rule 9.
  test "`kill_own` by run ends the wrapper that waits, once, and the run is told over", ctx do
    run = wrapped(ctx, "toolu_1", "echo ran")
    asked = fact(ctx, "run", "toolu_1")
    own = killer()
    other = killer(%{owner: "app-two"})
    assert NodeOwn.prove(own, "app-two", {:run, "toolu_1"}) == {:refused, :not_own}
    # The row says "app-fix", as the wrapper typed it. The process is another's.
    assert NodeOwn.prove(other, "app-fix", {:run, "toolu_1"}) == {:refused, :not_own}

    {:ok, proof} = NodeOwn.prove(own, "app-fix", {:run, "run-toolu_1"})
    key = "#{asked.body["pid"]} #{asked.body["start"]}"
    assert_received {:owner, ^key}
    assert NodeOwn.signal(own, proof, :kill) == {:refused, {:bad, :signal}}
    refute_received {:signal, _}

    pid = String.to_integer(asked.body["pid"])
    # No job on another host is known, so nothing is said of one.
    assert NodeOwn.signal(own, proof, :term) ==
             {:ok, %{run: "run-toolu_1", pid: pid, signal: :term, sent: true, gone: true}}

    assert_received {:signal, ^pid}
    assert {status, ""} = ended(run)
    assert status != 0
    no_run = {:refused, {:no_run, "run-toolu_1"}}
    assert NodeOwn.prove(own, "app-fix", {:run, "run-toolu_1"}) == no_run
    fact(ctx, "run_over", "toolu_1")
    assert NodeOwn.prove(own, "app-fix", {:run, "run-toolu_1"}) == no_run
    assert [_only] = facts(ctx, "run_over")
    refute_received {:signal, _}
  end

  # The real `Own`, over a `/proc` and a tree of groups of the test's own. A wrapper is put in the scope of the agent
  # that `is` names as it asks. Its process and its start time are the host's.
  defp scoped(ctx, is) do
    {:ok, holder} = Holder.new(programs(), Path.join(ctx.dir, "holders"))
    [proc, groups] = for name <- ~w(proc groups), do: Path.join(ctx.dir, name)
    for dir <- [holder.dir, proc], do: File.mkdir_p!(dir)
    # The agent's own program, no parent of the wrapper.
    File.write!(Path.join(holder.dir, "app-fix.pid"), "1 Sat Nov 7 09:00:00 2026\n")
    if is == :unread, do: File.write!(Path.join(proc, "stat"), "btime 1\n")
    if is != :unread, do: File.ln_s!("/proc/stat", Path.join(proc, "stat"))
    agent = if is == :unread, do: "app-fix", else: is
    group = if agent, do: Holder.unit(holder, agent) <> ".scope", else: "session-3.scope"

    {:ok, own} =
      Own.new(holder, proc: proc, cgroups: groups, control_group: &{:ok, "/" <> &1 <> ".scope"})

    owner = fn process ->
      [pid, _start] = String.split(process, " ", parts: 2)
      for dir <- [Path.join(proc, pid), Path.join(groups, group)], do: File.mkdir_p!(dir)
      File.ln_s!("/proc/#{pid}/stat", Path.join([proc, pid, "stat"]))
      File.write!(Path.join([proc, pid, "cgroup"]), "0::/#{group}\n")
      File.write!(Path.join([groups, group, "cgroup.procs"]), pid <> "\n")
      Own.owner(own, process)
    end

    listen(Map.put(ctx, :owner, owner))
    test = self()
    %{own: {Own, own}, runs: fn -> find(test) end}
  end

  # RunOwner.tla's ProvenIsTrue.
  @tag :linux_proc
  test "a run in its own agent's name is proven, and `kill_own` by its id ends it", ctx do
    own = scoped(ctx, "app-fix")
    run = wrapped(ctx, "toolu_1", "echo ran")
    assert %{agent: "app-fix", body: %{"owner" => "proven"}} = fact(ctx, "run", "toolu_1")

    assert {:refused, :not_own} = NodeOwn.prove(own, "app-two", {:run, "run-toolu_1"})
    assert {:ok, proof} = NodeOwn.prove(own, "app-fix", {:run, "run-toolu_1"})

    assert {:ok, %{run: "run-toolu_1", sent: true, gone: true}} =
             NodeOwn.signal(own, proof, :term)

    assert {status, ""} = ended(run)
    assert status != 0
    fact(ctx, "run_over", "toolu_1")
    assert {:refused, {:no_run, _}} = NodeOwn.prove(own, "app-fix", {:run, "run-toolu_1"})
  end

  for {is, line} <- [
        {"app-two",
         "not_your_name the wrapper's line names app-fix, and you are app-two; " <>
           "call the command again without the wrapper in front"},
        {nil,
         "no_owner the wrapper runs in no agent's scope; run the command from your own Bash call"},
        {:unread, "owner_unread whose process the wrapper is could not be read; try again"}
      ] do
    @tag :linux_proc
    test "a run whose name is not proven is refused, and takes no id: #{inspect(is)}", ctx do
      scoped(ctx, unquote(is))
      run = wrapped(ctx, "toolu_1", "echo no")
      assert ended(run) == {75, ""}
      assert File.read!(run.err) == "caf-run: not run (#{unquote(line)})\n"
      assert Agent.get(ctx.link, & &1.facts) == []
      assert NodeRuns.get(Agent.get(ctx.link, & &1.db), "toolu_1") == nil
    end
  end

  test "`kill_own` of a run elsewhere says what comes next, and promises nothing while it is there",
       ctx do
    {run, asked} = elsewhere(ctx, "toolu_1")
    started(ctx, asked)
    # By its job's id too, as the wrapper printed it.
    job = job(asked)
    stays = killer(%{stays: true})
    {:ok, proof} = NodeOwn.prove(stays, "app-fix", {:run, job})
    assert {:ok, %{gone: false} = said} = NodeOwn.signal(stays, proof, :term)
    refute is_map_key(said, :job)

    own = killer()
    assert {:ok, %{linked: true} = proof} = NodeOwn.prove(own, "app-fix", {:run, job})
    up(ctx, false)
    assert {:ok, %{linked: false} = later} = NodeOwn.prove(own, "app-fix", {:run, job})
    assert {:ok, %{job: "will be asked to end"}} = NodeOwn.signal(stays_gone(), proof, :term)

    # The node ends between the signal and the fact. The next one tells it, from the row.
    :ok = stop_supervised(:asker)

    assert {:ok, %{gone: true, job: "will be asked to end once the link is back"}} =
             NodeOwn.signal(own, later, :term)

    assert {status, ""} = ended(run)
    assert status != 0
    assert facts(ctx, "run_over") == []
    assert NodeOwn.prove(own, "app-fix", {:run, job}) == {:unknown, :no_asker}
    asker!(ctx)
    fact(ctx, "run_over", "toolu_1")
    assert [_only] = facts(ctx, "run_over")
  end

  # Its signal reaches a process that is gone already.
  defp stays_gone, do: killer(%{kill: program!(true)})

  defp worktree(ctx, more \\ %{}) do
    tree = Path.join(ctx.dir, "tree")
    File.mkdir!(tree)

    for args <- [["init", "-q"], ["commit", "-q", "--allow-empty", "-m", "first"]],
        do: git(tree, args)

    File.write!(Path.join(tree, "a.txt"), "one\n")
    ctx = Map.merge(ctx, Map.merge(%{tree: tree}, more))
    :ok = stop_supervised(:asker)
    asker!(ctx)
    ctx
  end

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    who = ["-c", "user.name=t", "-c", "user.email=t@t"]
    {out, 0} = System.cmd(program!(:git), ["-C", dir | who ++ args], env: env)
    out
  end

  # A git whose `write-tree` waits once, until the test opens the gate.
  defp slow_git(ctx) do
    gate = Path.join(ctx.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    path = Path.join(ctx.dir, "git")

    File.write!(path, """
    #!#{program!(:sh)}
    case " $* " in *' write-tree '*)
      [ -e '#{gate}.on' ] || { echo > '#{gate}.on'; read -r _ < '#{gate}'; } ;;
    esac
    exec '#{program!(:git)}' "$@"
    """)

    File.chmod!(path, 0o755)
    worktree(ctx, %{programs: programs(host(), %{git: path}), gate: gate})
  end

  defp in_git(ctx) do
    on = ctx.gate <> ".on"
    {:ok, _} = await(fn -> if File.exists?(on), do: {:ok, :on}, else: :not_yet end)
  end

  defp trees(ctx) do
    case File.ls(Path.join(ctx.dir, "run-trees")) do
      {:ok, names} -> names
      {:error, :enoent} -> []
    end
  end

  defp no_trees(ctx) do
    {:ok, _} =
      await(fn -> if trees(ctx) == [], do: {:ok, :gone}, else: {:not_yet, trees(ctx)} end)
  end

  test "the fact names the commit of the agent's tree as it was, and the commit goes with the run",
       ctx do
    ctx = worktree(ctx)
    run = wrapped(ctx, "toolu_1", "cat a.txt")
    asked = fact(ctx, "run", "toolu_1")
    File.write!(Path.join(ctx.tree, "a.txt"), "two\n")
    repo = Path.join(ctx.dir, "run-trees/toolu_1/repo.git")
    assert git(repo, ["show", asked.body["commit"] <> ":a.txt"]) == "one\n"
    order(ctx, asked, "granted 7")
    assert ended(run) == {0, "two\n"}
    refute File.read!(run.err) =~ "here only"
    fact(ctx, "run_over", "toolu_1")
    no_trees(ctx)
  end

  # Rule 8.
  test "the paths to fetch go with the commit, and an older instance fetches nothing", ctx do
    ctx = worktree(ctx)
    run = wrapped(ctx, "toolu_1", "make", "--fetch a.txt --fetch out/x")
    asked = fact(ctx, "run", "toolu_1")
    assert %{"fetch" => "a.txt\nout/x", "commit" => commit} = asked.body
    assert is_binary(commit)
    started(ctx, asked)
    ends(ctx, asked, 0)
    assert {3, _} = ended(run)
    said(run, "caf-run: fetch not_fetched unknown\n")
  end

  @options "--timeout 90 --data 'suite 7'"

  # Rule 8 of `HostRun.tla`.
  test "a timeout and data go to the instance, and a run whose orders name them goes on", ctx do
    {run, asked} = elsewhere(ctx, "toolu_1", @options)
    assert %{"timeout" => 90_000, "data" => "suite 7"} = asked.body
    keeps = %{"keeps" => ["timeout", "data"]}
    order(ctx, asked, "queued (position 2)", keeps)
    said(run, "caf-run: queued (position 2)\n")
    order(ctx, asked, nil, Map.merge(keeps, %{"job" => job(asked), "host" => "box"}))
    said(run, "caf-run: started on box (job run-toolu_1-1)")
    ends(ctx, asked, 0, keeps, "ended timeout 90 fetch none")
    assert ended(run) == {124, ""}
    said(run, "passed its timeout of 90 s, and the host ended it")
  end

  for {what, line, more} <- [
        {"queued", "queued (position 2)", %{}},
        {"granted here", "granted 7", %{}},
        {"started elsewhere", nil, %{"job" => "run-toolu_1-1", "host" => "box"}},
        {"kept in part", "granted 7", %{"keeps" => ["timeout"]}}
      ] do
    test "an older instance that drops an option gets no run past its first order: #{what}",
         ctx do
      run = wrapped(ctx, "toolu_1", "echo ran", @options)
      asked = fact(ctx, "run", "toolu_1")
      order(ctx, asked, unquote(line), unquote(Macro.escape(more)))
      assert ended(run) == {75, ""}
      lost = if unquote(what) == "kept in part", do: "--data", else: "--timeout --data"

      said(
        run,
        "caf-run: not run (not_kept #{lost}: an instance of an older release took the run"
      )

      fact(ctx, "run_over", "toolu_1")
    end
  end

  test "a node that lost its store sees all the same that an option is not kept", ctx do
    run = wrapped(ctx, "toolu_1", "echo ran", @options)
    asked = fact(ctx, "run", "toolu_1")
    :ok = stop_supervised(:asker)
    Agent.update(ctx.link, &tap(&1, fn s -> Store.query(s.db, "DELETE FROM node_runs", []) end))
    order(ctx, asked, "granted 7")
    asker!(ctx)
    assert ended(run) == {75, ""}
    said(run, "not_kept --timeout --data")
  end

  test "an older instance's own refusal is told as it is", ctx do
    run = wrapped(ctx, "toolu_1", "echo ran", @options)
    order(ctx, fact(ctx, "run", "toolu_1"), "refused bad_place -")
    assert ended(run) == {75, ""}
    said(run, "caf-run: not run (bad_place)\n")
  end

  test "an option out of its bounds is refused, and the instance hears nothing", ctx do
    for {id, opts, why} <- [
          {"a", "--timeout 86401", "bad_timeout"},
          {"b", "--data '#{String.duplicate("x", 2_001)}'", "bad_data"},
          {"c", "--data 'one\ntwo'", "bad_data"}
        ] do
      run = wrapped(ctx, id, "echo ran", opts)
      assert ended(run) == {75, ""}
      said(run, "caf-run: not run (#{why})\n")
    end

    assert Agent.get(ctx.link, & &1.facts) == []
  end

  test "a path that leads out of the worktree is refused, and the instance hears nothing", ctx do
    ctx = worktree(ctx)
    File.ln_s!(ctx.dir, Path.join(ctx.tree, "way"))

    for {id, path} <- [{"a", "way/x"}, {"b", "../x"}] do
      run = wrapped(ctx, id, "echo ran", "--fetch #{path}")
      assert ended(run) == {75, ""}
      said(run, "bad_fetch")
    end

    assert facts(ctx, "run") == []
  end

  test "a run with no snapshot has its own host alone, and says why", ctx do
    plain = Path.join(ctx.dir, "plain")
    File.mkdir!(plain)
    :ok = stop_supervised(:asker)
    asker!(Map.put(ctx, :tree, plain))

    for {id, tree, why} <- [
          {"a", plain, "no copy of the worktree: git index failed"},
          {"b", ctx.dir, "its folder is not the agent's worktree"}
        ] do
      run = wrapped(Map.put(ctx, :tree, tree), id, "echo ran")
      asked = fact(ctx, "run", id)
      assert %{"commit" => nil} = asked.body
      said(run, "caf-run: here only (#{why})\n")
      # It is no answer: the wrapper waits on, is told its place, and asks a new node again.
      order(ctx, asked, "queued (position 2)")
      said(run, "caf-run: queued (position 2)\n")
      :ok = stop_supervised(:asker)
      said(run, "caf-run: not granted yet (node_restart); asking again for up to ")
      asker!(Map.put(ctx, :tree, plain))
      assert Task.yield(run.task, 0) == nil
      order(ctx, asked, "granted 7")
      assert ended(run) == {0, "ran\n"}
      assert [_, _] = String.split(File.read!(run.err), "here only")
    end
  end

  # Rules 1 to 4.
  test "a node that ends during a snapshot tells of the run once, with its commit", ctx do
    ctx = slow_git(ctx)
    run = wrapped(ctx, "toolu_1", "echo ran")
    in_git(ctx)
    :ok = stop_supervised(:asker)
    asker!(ctx)
    looked()
    assert trees(ctx) == ["toolu_1"]
    assert facts(ctx, "run") == []
    File.write!(ctx.gate, "go\n")
    asked = fact(ctx, "run", "toolu_1")
    assert asked.body["commit"] =~ ~r/\A[0-9a-f]{40}\z/
    order(ctx, asked, "granted 7")
    assert ended(run) == {0, "ran\n"}
    assert [_] = facts(ctx, "run")
  end

  # Rules 5 and 6.
  test "a run that is killed during its snapshot is told to nobody, and leaves nothing", ctx do
    ctx = slow_git(ctx)
    run = wrapped(ctx, "toolu_1", "echo no")
    in_git(ctx)
    %{pid: pid} = NodeRuns.get(Agent.get(ctx.link, & &1.db), "toolu_1")
    {_, 0} = System.cmd(program!(:kill), ["-KILL", pid])
    fact(ctx, "run_over", "toolu_1")
    assert trees(ctx) == ["toolu_1"]
    File.write!(ctx.gate, "go\n")
    no_trees(ctx)
    assert {status, ""} = ended(run)
    assert status != 0
    assert facts(ctx, "run") == []
  end

  # The bound of the wrapper's first `curl` is its wait, and 5 s.
  test "a job that outlives its wrapper's wait is followed, and no line comes twice", ctx do
    {run, asked} = elsewhere(ctx, "toolu_1", "--wait #{@subject_wait}")
    started(ctx, asked)
    append(ctx, asked, "one\n")
    printed(run, "one\n")
    {:ok, _} = await(fn -> followed(run) end, scaled(20_000))
    append(ctx, asked, "two\n")
    ends(ctx, asked, 8)
    assert ended(run) == {3, ""}
    assert File.read!(run.out) == "one\ntwo\n"
    assert [_, _] = String.split(File.read!(run.err), "following run-toolu_1 on pool to its end")
  end

  defp followed(run) do
    if File.read!(run.err) =~ "caf-run: following ", do: {:ok, :on}, else: :not_yet
  end

  test "an order whose name can have no file holds up no other, and its end says so", ctx do
    {bad, asked} = elsewhere(ctx, "toolu_1")
    {good, other} = elsewhere(ctx, "toolu_2")
    more = %{"job" => "a/b", "host" => "box"}
    order(ctx, asked, "started on box (job a/b)", more)
    started(ctx, other)
    append(ctx, other, "one\n")
    ends(ctx, other, 4)
    assert ended(good) == {3, ""}
    order(ctx, asked, "ended exit 3 fetch none", Map.put(more, "size", 4))
    assert ended(bad) == {3, ""}
    said(bad, "caf-run: 4 bytes at the end of the log are missing here")
  end

  test "a store of a build before the runs on other hosts gets the new columns", ctx do
    path = Path.join(ctx.dir, "old.db")

    {:ok, old} =
      Store.open(path, """
      CREATE TABLE node_runs (run TEXT PRIMARY KEY, agent TEXT NOT NULL,
        fence INTEGER NOT NULL, pid TEXT NOT NULL, start TEXT NOT NULL, state TEXT NOT NULL,
        line TEXT, over_at INTEGER);
      """)

    row = [run: "toolu_1", agent: "app-fix", fence: 2, pid: "42", start: "Mon", state: "open"]
    Store.insert(old, "node_runs", row)
    {:ok, db} = NodeRuns.open(path)

    assert %{state: "open", job: nil, size: nil, gap: nil, tree: "none"} =
             NodeRuns.get(db, "toolu_1")
  end

  test "what this host cannot do yet is refused by its name, and stores nothing", ctx do
    beside = {"--beside /srv/sibling", "--beside"}

    for {opts, what} <- [{"--host box", "--host"}, {"--pool", "--pool"}, beside] do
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
