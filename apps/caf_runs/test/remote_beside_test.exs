defmodule CodingAgentFramework.Runs.RemoteBesideTest do
  # Sibling checkouts beside a run's copy (F-611, Beside.tla), end to end: the agent's wrapper
  # names them with `--beside`, the plug runs the command on the other host as a job, and each
  # sibling is synced beside the run's copy before the job starts. The host is a test sshd of
  # this test's own on 127.0.0.1 (TestSshd), whose "remote host" is this machine.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Copies, Jobs, Programs, Runs, Shell, TestSshd}

  @git [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  setup do
    dir = test_dir()
    secret = runs_secret()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: @git)
    File.write!(Path.join(wt, "a.txt"), "one\n")

    sshd = TestSshd.start(Path.join(dir, "sshd"))
    {:ok, remote} = Programs.new(sshd.host, programs().paths)
    copies = start_supervised!({Copies, dir: Path.join(dir, "copies"), programs: programs()})
    hosts = %{"box" => %{programs: remote, dir: Path.join(dir, "box")}}
    late = fn _late_end -> :ok end
    opts = [dir: Path.join(dir, "jobs"), copies: copies, hosts: hosts, on_late_end: late]
    jobs = start_supervised!({Jobs, opts})
    heavy = [%{match: ~r/^: mix test\b/, class: :heavy, host: "box"}]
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
    %{dir: dir, wt: wt, jobs: jobs, runs: runs, copies: copies}
  end

  # A sibling checkout of the test's own, with one commit and one file.
  defp checkout(c, name, text) do
    path = Path.join([c.dir, "checkouts", name])
    File.mkdir_p!(path)
    {_, 0} = System.cmd(program!(:git), ["-C", path, "init", "-q"], env: @git)
    File.write!(Path.join(path, "lib.txt"), text)
    {_, 0} = System.cmd(program!(:git), ["-C", path, "add", "lib.txt"], env: @git)
    ident = ["-c", "user.name=t", "-c", "user.email=t@invalid", "-c", "commit.gpgsign=false"]
    {_, 0} = System.cmd(program!(:git), ident ++ ["-C", path, "commit", "-qm", "one"], env: @git)
    path
  end

  # The call as Claude Code runs it once the policy rewrote it, with `--beside` for each of
  # `beside`, in the agent's worktree.
  defp wrapped(c, id, command, beside) do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    flags = Enum.map_join(beside, "", &" --beside #{Shell.shell_quote(&1)}")
    line = String.replace(line, " --host ", flags <> " --host ", global: false)
    assert line =~ "--host 'box'"
    sh = "cd '#{c.wt}' && #{line}"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: 60_000)
  end

  test "the wrapper's argument loop takes --beside as a case arm", c do
    assert File.read!(Runs.wrapper(c.runs)) =~ ~r/\n\s+--beside\) /
  end

  test "StartsAfterSiblings: the command on the host reads each sibling beside its copy", c do
    a = checkout(c, "lib_a", "from a\n")
    b = checkout(c, "lib_b", "from b\n")
    command = ": mix test; #{program!(:cat)} ../lib_a/lib.txt ../lib_b/lib.txt"

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_b1", command, [a, b])
    assert out =~ "caf-run: started on box (job run-toolu_b1)\n"
    assert out =~ "from a\nfrom b\n"
    assert {:ok, %{state: "exited", code: 0}} = Jobs.row(c.jobs, "run-toolu_b1")

    for name <- ["lib_a", "lib_b"] do
      assert %{state: "free", holder: nil} =
               Enum.find(Copies.turns(c.copies), &(&1.name == name))
    end
  end

  test "a sibling that is not a checkout refuses the run, named, and nothing ran", c do
    plain = Path.join([c.dir, "checkouts", "plain"])
    File.mkdir_p!(plain)
    marker = Path.join(c.dir, "ran")

    assert {:ok, %{status: 75, output: out}} =
             wrapped(c, "toolu_b2", ~s(: mix test; : > "#{marker}"), [plain])

    assert out =~ "caf-run: not run (beside:plain:git)\n"
    refute out =~ "started on"
    refute File.exists?(marker)
    assert {:ok, %{state: "refused"}} = Jobs.row(c.jobs, "run-toolu_b2")
  end

  test "a sibling named as the run's copy, a relative one or a duplicate is refused before any row",
       c do
    a = checkout(c, "lib_a", "a\n")
    other = Path.join([c.dir, "elsewhere", "lib_a"])

    for {beside, why, id} <- [
          {[Path.join(c.dir, "fix-1")], "own", "toolu_b3"},
          {["lib_a"], "path", "toolu_b4"},
          {[a, other], "duplicate", "toolu_b5"}
        ] do
      assert {:ok, %{status: 75, output: out}} = wrapped(c, id, ": mix test", beside)
      assert out =~ "caf-run: not run (bad_beside:#{why})\n"
      assert {:refused, {:no_job, _}} = Jobs.row(c.jobs, "run-" <> id)
    end
  end
end
