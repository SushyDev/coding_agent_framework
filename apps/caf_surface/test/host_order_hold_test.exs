defmodule CodingAgentFramework.HostOrderHoldTest do
  # An operator's hold in a host order (F-624, `RemotePlace.tla`'s `NoPlaceOnHeld` and
  # `HeldOnlyWhenAllHeld`): the plug reads the `Scheduler`'s holds before it chooses, passes a
  # held host over with a line that says so, and never places a run on one; with every host
  # held the run is refused `held`. Two other hosts, host_a and host_b, are stand-ins: each
  # one's ssh drops ssh's own arguments and runs the command here, and exits 255 as ssh does for
  # a host it cannot reach while the test's `down-<host>` file exists. The workstation is ws.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, Host, Hosts, Jobs, Runs, Scheduler, Shell}

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {_, 0} = System.cmd(program!(:git), ["-C", repo, "init", "-q"], env: git)

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- Hosts.needs(Host.local("x", "/bin/kill")),
        do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    # `Programs.find/3` names the kernel with `uname -s`, which coreutils has beside kill.
    File.ln_s!(Path.join(Path.dirname(program!(:kill)), "uname"), Path.join(bin, "uname"))

    entries =
      Map.new(["host_a", "host_b"], fn name ->
        ssh = Path.join(dir, "ssh-" <> name)

        File.write!(ssh, """
        #!#{program!(:bash)}
        [ -e "#{dir}/down-#{name}" ] && exit 255
        while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
        shift
        PATH="#{bin}" exec #{program!(:sh)} -c "$*"
        """)

        File.chmod!(ssh, 0o755)
        host = Host.ssh(name, ssh, name, program!(:kill))
        {name, %{host: host, dir: Path.join(dir, name)}}
      end)

    # Every heavy run here names its hosts in order, the workstation among them.
    heavy = [
      %{match: ~r/^mix test\b/, class: :heavy, host: ["host_a", "host_b", "ws"]},
      %{match: ~r/^make\b/, class: :heavy, host: ["host_a", "ws", "host_b"]}
    ]

    {:ok, config} =
      Config.new(
        home: Path.join(dir, "home"),
        instance: "hold-#{System.unique_integer([:positive])}",
        programs: Map.drop(programs().paths, [:gh, :ssh, :ssh_keygen]),
        env: %{path: "/nonexistent"},
        user: user(),
        agents: false,
        projects: %{"app" => %{origin: repo, trunk: "main", dir: "app_alpha"}},
        hosts: entries,
        resources: %{"seat" => 4, "slot" => 1, {"slot", "host_a"} => 1, {"slot", "host_b"} => 1},
        heavy: heavy,
        pressure: calm_pressure(dir)
      )

    File.mkdir_p!(config.home)
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))

    secret = runs_secret()
    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)
    known = Runs.known(%{repo => "app"}, Path.join(dir, "worktrees"), ["app"])

    opts = [
      scheduler: fn -> parts.scheduler end,
      units: fn :heavy, _agent, _place -> {:ok, %{"slot" => 1}} end,
      secret: secret,
      host: "ws",
      policy: runs,
      jobs: fn -> parts.jobs end,
      where: fn _agent, cwd -> Runs.folder(known, cwd) end,
      held: &Hosts.held(parts.hosts, &1),
      away: 1_000,
      poll: 50,
      beat: 200
    ]

    server =
      start_supervised!(
        {Bandit, plug: {Runs.Plug, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    :ok = Runs.prepare(runs, programs(), port, secret)

    %{dir: dir, repo: repo, runs: runs, jobs: parts.jobs, scheduler: parts.scheduler}
    |> Map.merge(%{hosts: parts.hosts})
  end

  # The wrapper as the app's lander calls it, with no agent, on host_a, the order's first host:
  # its exit status, its output and its error output.
  defp own(c, id, command) do
    wrapper = "'#{Runs.wrapper(c.runs)}' --host 'host_a'"
    line = "#{wrapper} heavy '#{id}' 'run-app' -- '#{command}'"
    {out, err} = {Path.join(c.dir, id <> ".out"), Path.join(c.dir, id <> ".err")}
    sh = "cd '#{c.repo}' && #{line} > '#{out}' 2> '#{err}'"

    {:ok, %{status: status}} =
      Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(40_000))

    {status, File.read!(out), File.read!(err)}
  end

  defp hold(c, host), do: {:ok, :held} = Scheduler.hold_host(c.scheduler, host, "the operator's")

  # The hosts the run's leases name: a job's lease its `slot@<host>`, the wrapper's own `slot`.
  defp leased(c) do
    for %{outcome: "granted", units: units} <- Scheduler.leases(c.scheduler),
        {key, _} <- units,
        do: if(key == "slot", do: "ws", else: String.replace_prefix(key, "slot@", ""))
  end

  test "a held host is passed over with a line, and a release uses it again", c do
    hold(c, "host_a")

    assert {0, "here\n", "caf-run: host_a held; running on host_b\n" <> started} =
             own(c, "h1", "mix test >/dev/null 2>&1; echo here")

    assert started == "caf-run: started on host_b (job run-h1)\n"
    assert leased(c) == ["host_b"]

    # Released, host_a is the order's first again; nothing was kept of it to pass it over.
    assert {:ok, :released} = Scheduler.release_host(c.scheduler, "host_a")

    assert {0, "here\n", "caf-run: started on host_a (job run-h2)\n"} =
             own(c, "h2", "mix test >/dev/null 2>&1; echo here")

    assert leased(c) == ["host_b", "host_a"]
  end

  test "a held workstation is passed over by the host order", c do
    # host_a held and the workstation after it held too: the run goes to host_b.
    hold(c, "host_a")
    hold(c, "ws")

    assert {0, "here\n", "caf-run: host_a held; running on host_b\n" <> _started} =
             own(c, "h3", "make -v >/dev/null 2>&1; echo here")

    assert leased(c) == ["host_b"]

    # host_a released but away: the workstation, held, is still passed over for host_b.
    assert {:ok, :released} = Scheduler.release_host(c.scheduler, "host_a")
    File.write!(Path.join(c.dir, "down-host_a"), "")
    assert {:refused, {:host_away, "host_a"}} = Hosts.reach(c.hosts, "host_a", :place, 2_000)

    assert {0, "here\n", "caf-run: host_a away; running on host_b\n" <> _started} =
             own(c, "h4", "make -v >/dev/null 2>&1; echo here")

    assert leased(c) == ["host_b", "host_b"]

    # The workstation released: it is the first host not away, and the run is a local one.
    assert {:ok, :released} = Scheduler.release_host(c.scheduler, "ws")

    assert {0, "here\n", "caf-run: host_a away; running on ws\n"} =
             own(c, "h5", "make -v >/dev/null 2>&1; echo here")

    assert leased(c) == ["host_b", "host_b", "ws"]
  end

  test "with every host held the run is refused held, and nothing ran or was leased", c do
    for host <- ["host_a", "host_b", "ws"], do: hold(c, host)

    assert {75, "", err} = own(c, "h6", "mix test; echo ran")
    assert err =~ "caf-run: not run (held host_a: "
    assert Jobs.rows(c.jobs) == []
    assert Scheduler.leases(c.scheduler) == []
  end

  test "a hold beats away: a held host is never placed, though every host open is away", c do
    # host_b held; host_a away, and ws held: host_a is the only host open, so it is placed as
    # F-304 places the first, its placement finds it away, and nothing after it is open.
    hold(c, "host_b")
    hold(c, "ws")
    File.write!(Path.join(c.dir, "down-host_a"), "")

    assert {75, "", err} = own(c, "h7", "mix test; echo ran")
    assert err =~ "caf-run: not run (held host_b: "
    assert leased(c) == []
  end
end
