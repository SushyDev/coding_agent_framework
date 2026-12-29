defmodule CodingAgentFramework.Runs.RemoteWorkstationTest do
  # F-619, `Pool.tla`'s `GrantWs` from the caller's side: the agent's wrapper asks the plug for
  # a pool run, and the pool grants the workstation, a member too. The wrapper runs the command
  # in its own worktree under the lease, as a local run: the test starts no `Hosts` and no
  # sshd, so no ssh, copy or forward could serve it. host_b is a member that never beats. An
  # operator's hold of the workstation keeps the pool off it until released (F-624).
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Copies, Jobs, Runs, Scheduler, Shell}

  @subject_max_wait 500

  @gb 1_000_000_000

  setup do
    dir = test_dir()
    secret = runs_secret()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)

    heavy = [%{match: ~r/^: suite\b/, class: :heavy, pool: true, name: "suite"}]
    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)
    {:ok, work} = Jobs.Work.open(Path.join(dir, "jobs"))

    workstation = %{os: "linux", cores: 8, mem: 32 * @gb, has: [], units: %{"slot" => 1}}

    scheduler =
      start_supervised!({
        Scheduler,
        # A pool run nothing takes is refused at once, not after the default wait.
        db: Path.join(dir, "leases.db"),
        host: "ws",
        resources: %{"slot" => 1},
        holders: %{"job" => &Jobs.Work.states(work, &1), "run" => &Runs.states(runs, &1)},
        interval: 100,
        max_wait: @subject_max_wait,
        pool: [hosts: ["host_b"], beats: fn -> [] end, workstation: workstation]
      })

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha"}}
      )

    jobs =
      start_supervised!(
        {Jobs,
         dir: Path.join(dir, "jobs"),
         copies: copies,
         hosts: %{},
         on_late_end: fn _ -> :ok end,
         scheduler: scheduler,
         notify: &Scheduler.cue(scheduler, &1),
         interval: 200,
         pool_lost: 600_000}
      )

    plug = [
      scheduler: fn -> scheduler end,
      # The tree's units: a heavy run's slot, and none for a pool run (F-623).
      units: fn :heavy, _agent, _place -> {:ok, %{"slot" => 1}} end,
      pool_units: fn :heavy, _agent, _place -> {:ok, %{}} end,
      secret: secret,
      host: "ws",
      policy: runs,
      jobs: fn -> jobs end,
      where: fn "fix-1", _cwd -> {:ok, %{project: "p", name: "fix-1", worktree: wt}} end,
      away: 300,
      poll: 50,
      beat: 200,
      pool_timeout: scaled(30_000)
    ]

    server =
      start_supervised!(
        {Bandit, plug: {Runs.Plug, plug}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    :ok = Runs.prepare(runs, programs(), port, secret)
    %{wt: wt, runs: runs, jobs: jobs, scheduler: scheduler}
  end

  # The call as Claude Code runs it once the policy rewrote it, in the agent's worktree.
  defp wrapped(c, id, command) do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    sh = "cd '#{c.wt}' && #{line}"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(90_000))
  end

  test "GrantWs: a pool run granted the workstation runs in the worktree, with no ssh", c do
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_w1", ": suite; echo \"on $PWD\"")
    assert out =~ "on #{c.wt}\n"
    refute out =~ "started on"

    # The lease was the wrapper's, on this host, with its heavy slot; the job's row took the
    # grant (its fence) and ended with nothing sent.
    assert [%{host: "ws", holder: {"run", _}, units: %{"slot" => 1}}] =
             Scheduler.leases(c.scheduler)

    assert {:ok, %{state: "refused", reason: "local"}} = Jobs.row(c.jobs, "run-toolu_w1-1")
  end

  test "NoPlaceOnHeld: a held workstation is passed over, and a release grants it again", c do
    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "ws", "the operator's")

    # host_b never beats and the workstation is held: nothing takes the run by its deadline.
    assert {:ok, %{status: 75, output: out}} = wrapped(c, "toolu_h1", ": suite; echo ran")
    refute out =~ "ran\n"
    assert [] = for(%{outcome: "granted"} = row <- Scheduler.leases(c.scheduler), do: row)

    assert {:ok, :released} = Scheduler.release_host(c.scheduler, "ws")
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_h2", ": suite; echo ran")
    assert out =~ "ran\n"

    assert [%{host: "ws", holder: {"run", _}}] =
             for(%{outcome: "granted"} = row <- Scheduler.leases(c.scheduler), do: row)
  end
end
