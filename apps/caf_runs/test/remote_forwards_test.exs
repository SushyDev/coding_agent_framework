defmodule CodingAgentFramework.Runs.RemoteForwardsTest do
  # A heavy entry's forwards (F-334), end to end: the agent's wrapper asks the plug, the plug runs
  # the command on the other host as a job whose ssh carries the entry's forwards (F-330,
  # Copy.tla's StartsWithForwards and FailedForwardRefuses). The host is a test sshd of this
  # test's own on 127.0.0.1 (TestSshd), whose "remote host" is this machine; a stand-in ssh cannot
  # carry an `-R` forward. The listener is the test's own Unix socket.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Copies, Jobs, Programs, Runs, Shell, TestSshd}

  setup do
    dir = test_dir()
    secret = runs_secret()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: git)
    File.write!(Path.join(wt, "a.txt"), "one\n")

    sshd = TestSshd.start(Path.join(dir, "sshd"))
    {:ok, remote} = Programs.new(sshd.host, programs().paths)

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha"}}
      )

    hosts = %{"box" => %{programs: remote, dir: Path.join(dir, "box")}}
    late = fn _late_end -> :ok end
    opts = [dir: Path.join(dir, "jobs"), copies: copies, hosts: hosts, on_late_end: late]
    jobs = start_supervised!({Jobs, opts})

    # `mix test` reaches the database's socket; `mix check` names one nothing listens on.
    db = Path.join(dir, ".s.PGSQL.5432")
    absent = Path.join(dir, "absent.sock")

    heavy = [
      %{
        match: ~r/^: mix test\b/,
        class: :heavy,
        host: "box",
        name: "suite",
        forwards: [%{unix: db, env: [{"PGHOST", :dir}, {"PGPORT", "5432"}]}]
      },
      %{
        match: ~r/^: mix check\b/,
        class: :heavy,
        host: "box",
        forwards: [%{unix: absent, env: [{"SOCK", :path}]}]
      }
    ]

    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)

    plug = [
      scheduler: fn -> nil end,
      units: fn :heavy, _agent, _place -> {:ok, %{"slot" => 1}} end,
      secret: secret,
      host: "ws",
      policy: runs,
      jobs: fn -> jobs end,
      where: fn "fix-1", _cwd -> {:ok, %{project: "p", name: "fix-1", worktree: wt}} end,
      away: 5_000,
      poll: 50,
      beat: 200
    ]

    server =
      start_supervised!(
        {Bandit, plug: {Runs.Plug, plug}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    :ok = Runs.prepare(runs, programs(), port, secret)
    %{dir: dir, wt: wt, jobs: jobs, runs: runs, db: db}
  end

  # The call as Claude Code runs it once the policy rewrote it, in the agent's worktree.
  defp wrapped(c, id, command) do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    assert line =~ "--host 'box'"
    sh = "cd '#{c.wt}' && #{line}"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(60_000))
  end

  # A listener of the test's own: each connection's bytes, once it closes, come to the test.
  # The run's check that the socket listens connects and sends nothing, so an empty one is not
  # told.
  defp listen(path) do
    test = self()
    {:ok, l} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false])
    pid = spawn_link(fn -> accept(l, test) end)
    :ok = :gen_tcp.controlling_process(l, pid)
  end

  defp accept(l, test) do
    {:ok, s} = :gen_tcp.accept(l)

    case read_all(s, "") do
      "" -> :ok
      bytes -> send(test, {:bytes, bytes})
    end

    accept(l, test)
  end

  defp read_all(s, acc) do
    case :gen_tcp.recv(s, 0) do
      {:ok, data} -> read_all(s, acc <> data)
      {:error, _} -> acc
    end
  end

  test "StartsWithForwards: the entry's command on the host reaches this machine's socket through its variables",
       c do
    listen(c.db)
    nc = program!(:nc)
    command = ~s(: mix test; printf hello | #{nc} -N -U "$PGHOST/.s.PGSQL.$PGPORT" && echo sent)

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f1", command)
    assert out =~ "caf-run: started on box (job run-toolu_f1)\n"
    assert out =~ "sent\n"
    assert_receive {:bytes, "hello"}, scaled(5_000)
    assert {:ok, %{state: "exited", code: 0}} = Jobs.row(c.jobs, "run-toolu_f1")
    # F-369: the run's time on box is kept under its entry's name.
    assert [%{host: "box", job: "run-toolu_f1", ended: "exited", code: 0}] =
             Jobs.history(c.jobs, "suite")
  end

  test "FailedForwardRefuses: a forward whose socket nothing listens on ends refused, and nothing ran",
       c do
    marker = Path.join(c.dir, "ran")

    assert {:ok, %{status: 75, output: out}} =
             wrapped(c, "toolu_f2", ~s(: mix check; : > "#{marker}"))

    assert out =~ "caf-run: not run (forward_no_listener)\n"
    refute out =~ "started on"
    refute File.exists?(marker)
    assert {:ok, %{state: "refused"}} = Jobs.row(c.jobs, "run-toolu_f2")
    assert Jobs.history(c.jobs, Regex.source(~r/^: mix check\b/)) == []
  end

  test "a heavy entry's forwards out of shape refuse the list at once" do
    bad = [
      %{match: "^mix test", class: :heavy, host: "box", forwards: [%{unix: "rel.sock", env: []}]}
    ]

    assert {:refused, {:bad, :heavy, {:forwards, 0}}} = Runs.new("/srv/caf", programs(), bad)

    for forwards <- [
          :none,
          [%{tcp: {"127.0.0.1", 0}, env: []}],
          [%{unix: "/x", env: [{"A", :port}]}]
        ] do
      entry = %{match: "^mix test", class: :heavy, host: "box", forwards: forwards}
      assert {:refused, {:bad, :heavy, {:forwards, 0}}} = Runs.heavy([entry])
    end
  end
end
