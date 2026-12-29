defmodule CodingAgentFramework.Runs.RemoteFollowCutTest do
  # F-559, F-562 and F-879: what ends the wrapper of a followed run or its stream, and which of
  # these cancels the job: a cut, a host that is away, an INT, a KILL, the owner.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemoteFollowSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Programs, Runs, Shell, TestSshd}

  setup {CodingAgentFramework.RemoteFollowSetup, :follow}

  test "a cut of a followed run's stream keeps its job, and the follow reads its real end", c do
    port = first_tree(c)
    :ok = through_proxy(c, port, "followed\n")
    gate = gate(c)
    err = Path.join(c.dir, "f9.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; exit 3)

    run = Task.async(fn -> wrapped(c, "toolu_f9", command, err) end)
    assert_receive {:marked, relay}, scaled(30_000)
    cut(c, relay)

    # The stream's process ended with no cancel: the job runs on under its lease.
    jobs = part(c.tab, :jobs)
    assert {:ok, %{state: "running", cancel: nil}} = Jobs.row(jobs, "run-toolu_f9")
    # F-562: the row keeps why the write failed: the wrapper's side closed.
    assert {:ok, %{cut: "closed"}} = Runs.Follow.row(part(c.tab, :follow), "run-toolu_f9")
    File.write!(gate, "go\n")

    # The wrapper's follow asks read the run's real end, which the follow read from the host.
    assert {:ok, %{status: 3, output: ""}} = Task.await(run, scaled(60_000))
    assert File.read!(Path.join(c.wt, "out.txt")) == "result\n"

    assert File.read!(err) ==
             started("toolu_f9") <> following("toolu_f9") <> "caf-run: fetch done\n"

    assert {:ok, %{state: "exited", code: 3, cancel: nil}} = Jobs.row(jobs, "run-toolu_f9")

    assert {:ok, %{state: "ended", line: "ended exit 3 fetch done"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f9")
  end

  test "a cut of a run nobody follows still cancels its job", c do
    c = Map.put(c, :plug, follow: nil)
    port = first_tree(c)
    :ok = through_proxy(c, port, "started on box")
    gate = gate(c)
    err = Path.join(c.dir, "f10.err")
    command = ~s(: mix test; read -r x < '#{gate}'; echo after > '#{gate}.after')
    run = Task.async(fn -> wrapped(c, "toolu_f10", command, err) end)
    assert_receive {:marked, relay}, scaled(30_000)
    cut(c, relay)

    jobs = part(c.tab, :jobs)
    assert {:ok, %{cancel: "asked"}} = Jobs.row(jobs, "run-toolu_f10")
    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))

    assert File.read!(err) ==
             started("toolu_f10") <>
               "caf-run: the run on box was cut off; its job may still run there\n" <>
               "caf-run: fetch not_fetched\n"

    assert {:ok, %{state: "canceled"}} =
             await(
               fn ->
                 case Jobs.row(jobs, "run-toolu_f10") do
                   {:ok, %{state: "canceled"} = row} -> {:ok, row}
                   other -> {:running, other}
                 end
               end,
               scaled(15_000)
             )

    refute File.exists?(gate <> ".after")
  end

  # F-562: the host's ssh through a stand-in that exits 255, as ssh does for a host it cannot
  # reach, while the test's `down` file exists, and runs the real ssh otherwise.
  defp with_down(c) do
    sshd = TestSshd.start(Path.join(c.dir, "sshd-down"))
    {:ssh, ssh, dest} = sshd.host.reach
    down = Path.join(c.dir, "down")
    stand_in = Path.join(c.dir, "ssh")

    File.write!(
      stand_in,
      "#!#{program!(:sh)}\n[ -e '#{down}' ] && exit 255\nexec #{ssh} \"$@\"\n"
    )

    File.chmod!(stand_in, 0o755)
    {:ok, remote} = Programs.new(%{sshd.host | reach: {:ssh, stand_in, dest}}, programs().paths)
    hosts = %{"box" => %{programs: remote, dir: Path.join(c.dir, "box-down")}}
    Map.merge(c, %{hosts: hosts, down: down})
  end

  # F-562: the wrapper as Claude Code runs it, in a process group of its own, so the test can
  # send the group an INT, as a person's Ctrl-C does. Answers the task and the group's file.
  defp grouped(c, id, command, err, more \\ "") do
    pre = Runs.pre_tool_use(c.runs, nil)

    event = %{
      agent: "fix-1",
      tool_name: "Bash",
      tool_use_id: id,
      tool_input: %{"command" => command}
    }

    {:allow, updated_input: %{"command" => line}} = pre.(event)
    line = String.replace(line, " --host ", "#{more} --host ", global: false)
    group = Path.join(c.dir, id <> ".group")
    sh = "cd '#{c.wt}' || exit 1; set -m; #{line} 2> '#{err}' & echo $! > '#{group}'; wait $!"

    task =
      Task.async(fn ->
        Shell.run(host(), program!(:bash), ["-c", sh], timeout: scaled(60_000))
      end)

    {task, group}
  end

  defp job_state(jobs, id, state) do
    await(
      fn ->
        case Jobs.row(jobs, id) do
          {:ok, %{state: ^state} = row} -> {:ok, row}
          other -> {:waiting, other}
        end
      end,
      scaled(15_000)
    )
  end

  test "a followed run whose host goes away keeps its job, and reads its end once it is back",
       c do
    c = c |> with_down() |> Map.put(:plug, away: 500)
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f11.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; exit 3)

    run = Task.async(fn -> wrapped(c, "toolu_f11", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f11"), scaled(10_000))
    File.write!(c.down, "")

    # The stream gave up at the away bound with no cancel: the wrapper follows the run's row.
    {:ok, _} = read_when(err, started("toolu_f11") <> following("toolu_f11"), scaled(15_000))
    jobs = part(c.tab, :jobs)
    assert {:ok, %{state: "running", cancel: nil}} = Jobs.row(jobs, "run-toolu_f11")
    follow = part(c.tab, :follow)
    assert {:ok, %{state: "sent", cut: "host_away"}} = Runs.Follow.row(follow, "run-toolu_f11")

    File.write!(gate, "go\n")
    File.rm!(c.down)

    assert {:ok, %{status: 3, output: ""}} = Task.await(run, scaled(60_000))
    assert File.read!(Path.join(c.wt, "out.txt")) == "result\n"

    assert File.read!(err) ==
             started("toolu_f11") <> following("toolu_f11") <> "caf-run: fetch done\n"

    assert {:ok, %{state: "exited", code: 3, cancel: nil}} = Jobs.row(jobs, "run-toolu_f11")
  end

  test "the wrapper's INT asks its followed run's cancel, and the job reads canceled", c do
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f12.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after > '#{gate}.after')

    {run, group} = grouped(c, "toolu_f12", command, err)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f12"), scaled(10_000))

    # Only the run's own agent cancels it.
    plug =
      Runs.Plug.init(
        scheduler: fn -> nil end,
        units: fn _, _, _ -> {:ok, %{}} end,
        secret: c.secret,
        follow: fn -> part(c.tab, :follow) end,
        jobs: fn -> part(c.tab, :jobs) end
      )

    other =
      Plug.Test.conn(:post, "/runs", "cancel=run-toolu_f12&agent=fix-2")
      |> Plug.Conn.put_req_header("x-caf-secret", c.secret)
      |> Runs.Plug.call(plug)

    assert other.resp_body == "refused not_yours -\n"
    assert {:ok, %{state: "running", cancel: nil}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f12")

    {:ok, pgid} = await(fn -> whole_line(group) end)

    {:ok, %{status: 0}} =
      Shell.run(host(), program!(:kill), ["-INT", "--", "-" <> pgid], timeout: scaled(5_000))

    assert {:ok, %{status: 130}} = Task.await(run, scaled(30_000))

    assert File.read!(err) ==
             started("toolu_f12") <> "caf-run: interrupted; cancel asked run-toolu_f12\n"

    jobs = part(c.tab, :jobs)
    assert {:ok, %{cancel: "asked"}} = job_state(jobs, "run-toolu_f12", "canceled")

    assert {:ok, %{state: "ended", line: "ended unknown canceled"}} =
             await(
               fn ->
                 case Runs.Follow.row(part(c.tab, :follow), "run-toolu_f12") do
                   {:ok, %{state: "ended"} = row} -> {:ok, row}
                   other -> {:open, other}
                 end
               end,
               scaled(15_000)
             )

    refute File.exists?(gate <> ".after")
  end

  test "an INT after the stream was cut cancels the job the follow reads", c do
    port = first_tree(c)
    :ok = through_proxy(c, port, "followed\n")
    gate = gate(c)
    err = Path.join(c.dir, "f13.err")
    command = ~s(: mix test; read -r x < '#{gate}'; echo after > '#{gate}.after')
    {run, group} = grouped(c, "toolu_f13", command, err)
    assert_receive {:marked, relay}, scaled(30_000)
    cut(c, relay)
    {:ok, _} = read_when(err, started("toolu_f13") <> following("toolu_f13"), scaled(10_000))

    {:ok, pgid} = await(fn -> whole_line(group) end)
    kill = ["-INT", "--", "-" <> pgid]
    {:ok, %{status: 0}} = Shell.run(host(), program!(:kill), kill, timeout: scaled(5_000))
    assert {:ok, %{status: 130}} = Task.await(run, scaled(30_000))

    assert File.read!(err) ==
             started("toolu_f13") <>
               following("toolu_f13") <> "caf-run: interrupted; cancel asked run-toolu_f13\n"

    jobs = part(c.tab, :jobs)
    assert {:ok, %{cancel: "asked"}} = job_state(jobs, "run-toolu_f13", "canceled")
    refute File.exists?(gate <> ".after")
  end

  # F-879, `KeptCancel.tla`: the ask meets a framework that is down, and the wrapper's mark is
  # taken at the next start.
  test "an INT while the framework is down cancels the job at its next start", c do
    port = first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f14.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after > '#{gate}.after')

    {run, group} = grouped(c, "toolu_f14", command, err)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f14"), scaled(10_000))
    :ok = stop_supervised(:tree)
    text = started("toolu_f14") <> following("toolu_f14")
    {:ok, _} = read_when(err, text, scaled(10_000))

    signal(group, "-INT")
    assert {:ok, %{status: 130}} = Task.await(run, scaled(30_000))
    assert File.read!(err) == text <> "caf-run: interrupted; unknown no_answer\n"
    assert [_mark] = File.ls!(Runs.cancels(c.runs))

    tree(c, port)
    line = "ended unknown canceled"
    assert_receive {:told, %{run: "run-toolu_f14", line: ^line}}, scaled(30_000)
    assert {:ok, %{state: "canceled"}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f14")
    assert File.ls!(Runs.cancels(c.runs)) == []
    refute File.exists?(gate <> ".after")
  end

  # F-879: a wrapper that vanished asked no cancel. The run goes on, and its owner ends it.
  test "a KILL of the wrapper alone cancels nothing, and the run's owner then ends it", c do
    test = self()

    owner = fn caller ->
      send(test, {:owner_of, caller})
      {:ok, "app-fix"}
    end

    c = Map.put(c, :plug, owner: owner)
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f15.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after > '#{gate}.after')

    {run, group} = grouped(c, "toolu_f15", command, err)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f15"), scaled(10_000))
    {follow, jobs} = {part(c.tab, :follow), part(c.tab, :jobs)}
    {:ok, [stream]} = ThousandIsland.connection_pids(part(c.tab, :listener))
    watch = Process.monitor(stream)

    signal(group, "-KILL")
    assert {:ok, %{status: 137}} = Task.await(run, scaled(30_000))
    assert_receive {:DOWN, ^watch, :process, _, _}, scaled(10_000)
    assert File.ls!(Runs.cancels(c.runs)) == []
    assert {:ok, %{state: "running", cancel: nil}} = Jobs.row(jobs, "run-toolu_f15")

    # The wrapper's own process is what the owner is read by, and the copy's name is another.
    assert_received {:owner_of, caller}
    row = Runs.Follow.row(follow, "run-toolu_f15")
    assert {:ok, %{owner: "app-fix", agent: "fix-1", caller: ^caller, cancel: nil}} = row
    assert {:ok, %{owner: "app-fix", name: "fix-1"}} = Jobs.row(jobs, "run-toolu_f15")

    assert {:ok, :kept, _} = Runs.Follow.cancel(follow, "run-toolu_f15", :owner)
    line = "ended unknown canceled"
    assert_receive {:told, %{run: "run-toolu_f15", line: ^line}}, scaled(30_000)
    assert {:ok, %{state: "canceled"}} = Jobs.row(jobs, "run-toolu_f15")
    refute File.exists?(gate <> ".after")
  end

  # F-888, `ScriptCut.tla`: the command that waited is gone, and the run goes on to its end.
  test "a cut run's results are owed at its end, and the app reads the job's whole log", c do
    c = Map.put(c, :follow, c.follow ++ [owes: 60_000])
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "c1.err")
    go = "read -r x < '#{gate}'; echo after; echo made > out.txt; exit 2"
    command = ": mix test; echo held; echo held > '#{gate}.ran'; #{go}"
    more = " --data 'suite 7' --fetch out.txt"
    {run, group} = grouped(c, "toolu_c1", command, err, more)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_c1"), scaled(10_000))
    {follow, jobs} = {part(c.tab, :follow), part(c.tab, :jobs)}
    {:ok, %{caller: caller}} = Runs.Follow.row(follow, "run-toolu_c1")
    called = Runs.Follow.called(follow, [caller])
    assert {:ok, [%{state: "sent", data: "suite 7", said: :open}]} = called
    {:ok, [stream]} = ThousandIsland.connection_pids(part(c.tab, :listener))
    watch = Process.monitor(stream)

    :ok = Runs.Follow.mark_cut(follow, [caller])
    signal(group, "-KILL")
    assert {:ok, %{status: 137}} = Task.await(run, scaled(30_000))
    assert_receive {:DOWN, ^watch, :process, _, _}, scaled(10_000)
    test = self()

    results = fn run ->
      {:ok, path} = run.log
      send(test, {:results, run, File.read!(path)})
      {:ok, "1 of 2 tests failed"}
    end

    opts = [follow: follow, dir: Path.join(c.dir, "results"), results: results, interval: 100]
    # In pieces shorter than the log.
    start_supervised!({Runs.Results, opts ++ [log: &Jobs.log(jobs, &1, &2, max: 4)]})
    File.write!(gate, "go\n")
    assert_receive {:results, run, "held\nafter\n"}, scaled(60_000)
    assert %{id: "run-toolu_c1", exit: 2, fetched: ["out.txt"], data: "suite 7"} = run
    assert File.read!(Path.join(c.wt, "out.txt")) == "made\n"

    written = fn ->
      case Runs.Follow.row(follow, "run-toolu_c1") do
        {:ok, %{results: "written"} = row} -> {:ok, row}
        other -> {:waiting, other}
      end
    end

    {:ok, row} = await(written, scaled(10_000))
    assert %{results_text: "1 of 2 tests failed", job: "run-toolu_c1", host: "box"} = row
    refute_received {:told, _}
  end

  test "an owner's cancel of a run whose wrapper still reads ends that wrapper too", c do
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f16.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after > '#{gate}.after')

    run = Task.async(fn -> wrapped(c, "toolu_f16", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f16"), scaled(10_000))
    assert {:ok, :kept, _} = Runs.Follow.cancel(part(c.tab, :follow), "run-toolu_f16", :owner)
    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))

    assert File.read!(err) ==
             started("toolu_f16") <>
               following("toolu_f16") <>
               "caf-run: the run on box has no end (canceled); its job may still run there\n" <>
               "caf-run: fetch not_fetched\n"

    refute File.exists?(gate <> ".after")
  end

  defp signal(group, name) do
    {:ok, pgid} = await(fn -> whole_line(group) end)
    args = [name, "--", "-" <> pgid]
    {:ok, %{status: 0}} = Shell.run(host(), program!(:kill), args, timeout: scaled(5_000))
  end

  defp whole_line(path) do
    case File.read(path) do
      {:ok, text} -> if String.ends_with?(text, "\n"), do: {:ok, String.trim(text)}, else: :short
      other -> other
    end
  end
end
