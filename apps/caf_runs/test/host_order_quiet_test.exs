defmodule CodingAgentFramework.Runs.HostOrderQuietTest do
  # A host order and the workstation's quiet window (F-621, F-624): the plug reads
  # `Scheduler.held_hosts/2`, which lists a member in its quiet window beside the operator's
  # holds, so the order passes the workstation over while its window holds and uses it again
  # once the window ends. The `Scheduler`'s clock is the test's, and the workstation is a pool
  # member with a window from 00:00 to 08:30 UTC. host_a, the order's first host, is held by
  # the operator throughout, so no ssh is made: the run is the workstation's or none.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Runs, Scheduler, Shell}

  @gb 1_000_000_000

  setup do
    dir = test_dir()
    secret = runs_secret()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)

    heavy = [%{match: ~r/^: suite\b/, class: :heavy, host: ["host_a", "ws"]}]
    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)
    {:ok, clock} = Agent.start_link(fn -> at("03:00") end)

    workstation = %{os: "linux", cores: 8, mem: 32 * @gb, has: [], units: %{"slot" => 1}}

    scheduler =
      start_supervised!({
        Scheduler,
        # A quiet window needs the tick; nothing here waits on it.
        db: Path.join(dir, "leases.db"),
        host: "ws",
        resources: %{"slot" => 1, {"slot", "host_a"} => 1},
        holders: %{"run" => &Runs.states(runs, &1)},
        clock: fn -> Agent.get(clock, & &1) end,
        interval: 3_600_000,
        pool: [
          hosts: ["host_b"],
          beats: fn -> [] end,
          workstation: workstation,
          quiet: %{"ws" => [%{from: "00:00", to: "08:30", tz: "Etc/UTC"}]}
        ]
      })

    plug = [
      scheduler: fn -> scheduler end,
      units: fn :heavy, _agent, _place -> {:ok, %{"slot" => 1}} end,
      secret: secret,
      host: "ws",
      policy: runs,
      jobs: fn -> nil end,
      where: fn "fix-1", _cwd -> {:ok, %{project: "p", name: "fix-1", worktree: wt}} end,
      away: 300,
      poll: 50,
      beat: 200
    ]

    server =
      start_supervised!(
        {Bandit, plug: {Runs.Plug, plug}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    :ok = Runs.prepare(runs, programs(), port, secret)
    %{wt: wt, runs: runs, scheduler: scheduler, clock: clock}
  end

  # Wall-clock ms of a UTC time of day on 2026-12-14.
  defp at(time) do
    {:ok, t, 0} = DateTime.from_iso8601("2026-12-14T#{time}:00Z")
    DateTime.to_unix(t, :millisecond)
  end

  # The call as Claude Code runs it once the policy rewrote it, in the agent's worktree: its
  # exit status, its output and its error output.
  defp wrapped(c, id, command) do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    assert line =~ "--host 'host_a'"
    {out, err} = {Path.join(c.wt, id <> ".out"), Path.join(c.wt, id <> ".err")}
    sh = "cd '#{c.wt}' && #{line} > '#{out}' 2> '#{err}'"

    {:ok, %{status: status}} =
      Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(40_000))

    {status, File.read!(out), File.read!(err)}
  end

  # F-1003: a lifted host is in the list of held hosts, and is not held.
  test "a host order uses a quiet workstation once its window is lifted", c do
    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "host_a", "the operator's")
    assert {:ok, {:lifted, _until}} = Scheduler.release_host(c.scheduler, "ws")

    assert {0, "ran\n", "caf-run: host_a held; running on ws\n"} =
             wrapped(c, "toolu_q3", ": suite; echo ran")
  end

  # F-1010: a person's text is one line, bounded, and names no file of the worktree.
  test "the reason of a hold is printed as it was written, on one line", c do
    why = "  * is\nhot " <> String.duplicate("x", 300)
    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "host_a", why)
    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "ws", "place * until")

    assert {75, "", err} = wrapped(c, "toolu_q4", ": suite; echo ran")
    said = "* is hot " <> String.duplicate("x", 190)
    assert err == "caf-run: not run (held host_a: #{said}; ws: place * until)\n"
  end

  test "a hold that the `Scheduler` answers is said to be the operator's" do
    assert Runs.Plug.refused({:held, "too\nhot"}, nil) ==
             "refused held - by the operator: too hot"

    at = at("08:30")

    assert Runs.Plug.refused({:held, "hot"}, at) ==
             "refused held #{Runs.Plug.time(at)} by the operator: hot"
  end

  test "a quiet workstation is passed over by a host order, and used once its window ends", c do
    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "host_a", "the operator's")

    assert {:ok, [%{host: "host_a", why: "the operator's"}, %{host: "ws", why: :quiet}]} =
             Scheduler.held_hosts(c.scheduler)

    # 03:00: host_a held and the workstation quiet, so no host of the order is open. The line says
    # why of each (F-1010).
    until = Runs.Plug.time(at("08:30"))
    assert {75, "", err} = wrapped(c, "toolu_q1", ": suite; echo ran")
    assert err == "caf-run: not run (held host_a: the operator's; ws: quiet until #{until})\n"
    assert Scheduler.leases(c.scheduler) == []

    # 12:00: the window has ended, and the workstation takes the run under its slot.
    Agent.update(c.clock, fn _ -> at("12:00") end)
    assert {:ok, [%{host: "host_a"}]} = Scheduler.held_hosts(c.scheduler)

    assert {0, "ran\n", "caf-run: host_a held; running on ws\n"} =
             wrapped(c, "toolu_q2", ": suite; echo ran")

    assert [%{units: %{"slot" => 1}, holder: {"run", _}}] = Scheduler.leases(c.scheduler)
  end
end
