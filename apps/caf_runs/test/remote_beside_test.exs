defmodule CodingAgentFramework.Runs.RemoteBesideTest do
  # Sibling checkouts in a run's group (F-611, F-615, Beside.tla), end to end: the agent's wrapper
  # names them with `--beside`, the plug runs the command on the other host as a job, and each
  # sibling is synced beside the run's own tree before the job starts. The host is a test sshd of
  # this test's own on 127.0.0.1 (TestSshd), whose "remote host" is this machine.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Copies, Jobs, Programs, Runs, Shell, TestSshd}

  @git [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  setup tags do
    dir = test_dir()
    secret = runs_secret()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: @git)
    File.write!(Path.join(wt, "a.txt"), "one\n")

    sshd = TestSshd.start(Path.join(dir, "sshd"))
    {:ok, remote} = Programs.new(sshd.host, programs().paths)

    # F-617: a sibling `lib_delta` whose step installs, and `lib_bad` whose step fails.
    install = [program!(:sh), "-c", "echo installed > installed"]
    fail = [program!(:sh), "-c", "echo no registry; exit 3"]

    setups = %{
      "p" => %{
        timeout: scaled(30_000),
        beside: %{
          "lib_delta" => [%{dir: ".", argv: install, key: ["lib.txt"]}],
          "lib_bad" => [%{dir: ".", argv: fail, key: ["lib.txt"]}]
        }
      }
    }

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha"},
         setups: setups}
      )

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
      # Each agent's copy is named as the agent, so two agents have two groups.
      where: fn agent, _cwd -> {:ok, %{project: "p", name: agent, worktree: wt}} end,
      away: 5_000,
      poll: 50,
      beat: 200
    ]

    # A test's own plug options, as `@tag plug: [...]`.
    plug = plug ++ Map.get(tags, :plug, [])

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
  defp wrapped(c, id, command, beside, agent \\ "fix-1") do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: agent, tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    flags = Enum.map_join(beside, "", &" --beside #{Shell.shell_quote(&1)}")
    line = String.replace(line, " --host ", flags <> " --host ", global: false)
    assert line =~ "--host 'box'"
    sh = "cd '#{c.wt}' && #{line}"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(60_000))
  end

  # The run's group on the host: a numbered copy of project "p".
  defp group(c, copy), do: Path.join([c.dir, "box", "copies", "p", copy])

  test "the wrapper's argument loop takes --beside as a case arm", c do
    assert File.read!(Runs.wrapper(c.runs)) =~ ~r/\n\s+--beside\) /
  end

  test "StartsAfterSiblings: the command on the host reads each sibling beside its tree", c do
    a = checkout(c, "lib_beta", "from beta\n")
    b = checkout(c, "lib_gamma", "from gamma\n")
    command = ": mix test; #{program!(:cat)} ../lib_beta/lib.txt ../lib_gamma/lib.txt"

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_b1", command, [a, b])
    assert out =~ "caf-run: started on box (job run-toolu_b1)\n"
    assert out =~ "from beta\nfrom gamma\n"
    assert {:ok, %{state: "exited", code: 0}} = Jobs.row(c.jobs, "run-toolu_b1")
    # One turn, the group's, given back; no row per sibling.
    assert [%{name: "+copy-1", state: "free", holder: nil}] = Copies.turns(c.copies)
  end

  # F-711: the plug's bounds reach the run's sync. A usual bound of 1 ms cuts any sync, so the
  # first run passes only by the first bound, and the second is refused at its sync.
  @tag plug: [sync_timeout: 1, first_sync_timeout: scaled(30_000)]
  test "a run's first sync to its host has the first bound, a later one the usual", c do
    command = ": mix test; #{program!(:cat)} a.txt"
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_b20", command, [])
    assert out =~ "one\n"
    assert {:ok, %{status: status, output: out}} = wrapped(c, "toolu_b21", command, [])
    assert status != 0
    assert {:ok, %{state: "refused", reason: reason}} = Jobs.row(c.jobs, "run-toolu_b21")
    # F-1009: the row's reason names the step, and the wrapper's line is as before. F-1012: the
    # bound has passed when the push is due, so nothing is sent.
    assert reason =~ "step: :push", out
    assert reason =~ "ms: 0"
    assert out =~ "caf-run: not run (sync:timeout)\n"
  end

  test "ResolvesInGroup: a sibling's build finds the own tree at ../<checkout name>", c do
    a = checkout(c, "lib_beta", "from beta\n")
    # As a sibling's build does: it changes into its own checkout and reads its neighbor by the
    # project's checkout name, which is not the worktree's.
    command = ": mix test; cd ../lib_beta && #{program!(:cat)} ../app_alpha/a.txt lib.txt"

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_b6", command, [a])
    assert out =~ "one\nfrom beta\n"
    assert File.ls!(group(c, "+copy-1")) |> Enum.sort() == ["app_alpha", "lib_beta"]
  end

  test "OneRunPerGroup: two runs of one project get two groups, each with its sibling", c do
    a = checkout(c, "lib_beta", "from beta\n")
    command = ": mix test; #{program!(:cat)} ../lib_beta/lib.txt"

    # The second run has its copy while the first one runs, so the two never share one.
    assert {:ok, "+copy-2"} =
             Jobs.hold(c.jobs, "run-toolu_b8", %{host: "box", project: "p"}, ["+copy-2"])

    for {copy, id} <- [{"+copy-1", "toolu_b7"}, {"+copy-2", "toolu_b8"}] do
      assert {:ok, %{status: 0, output: out}} = wrapped(c, id, command, [a])
      assert out =~ "from beta\n"
      assert File.read!(Path.join([group(c, copy), "lib_beta", "lib.txt"])) == "from beta\n"
      assert File.read!(Path.join([group(c, copy), "app_alpha", "a.txt"])) == "one\n"
    end

    assert ["+copy-1", "+copy-2"] = Copies.turns(c.copies) |> Enum.map(& &1.name) |> Enum.sort()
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
    # The group's turn went back, so the next run of the worktree is not refused.
    assert [%{name: "+copy-1", state: "free"}] = Copies.turns(c.copies)
  end

  test "StartsSetUp: a sibling's setup step runs before the command, which reads what it made",
       c do
    a = checkout(c, "lib_delta", "from delta\n")
    command = ": mix test; #{program!(:cat)} ../lib_delta/installed"

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_s1", command, [a])
    assert out =~ "installed\n"
    assert File.exists?(Path.join([group(c, "+copy-1"), ".caf-setup", "lib_delta", "0"]))
    assert [%{name: "+copy-1", state: "free"}] = Copies.turns(c.copies)
  end

  test "a sibling's failing setup step refuses the run, named, and nothing ran", c do
    a = checkout(c, "lib_bad", "from bad\n")
    marker = Path.join(c.dir, "ran")

    assert {:ok, %{status: 75, output: out}} =
             wrapped(c, "toolu_s2", ~s(: mix test; : > "#{marker}"), [a])

    assert out =~ "caf-run: not run (setup:lib_bad:exit_3)\n"
    refute File.exists?(marker)
    refute File.exists?(Path.join([group(c, "+copy-1"), ".caf-setup", "lib_bad", "0"]))
    assert {:ok, %{state: "refused"}} = Jobs.row(c.jobs, "run-toolu_s2")
    assert [%{name: "+copy-1", state: "free"}] = Copies.turns(c.copies)
  end

  test "a sibling named as the own checkout, a relative one or a duplicate is refused before any row",
       c do
    a = checkout(c, "lib_beta", "a\n")
    other = Path.join([c.dir, "elsewhere", "lib_beta"])

    for {beside, why, id} <- [
          {[Path.join(c.dir, "app_alpha")], "own", "toolu_b3"},
          {["lib_beta"], "path", "toolu_b4"},
          {[a, other], "duplicate", "toolu_b5"}
        ] do
      assert {:ok, %{status: 75, output: out}} = wrapped(c, id, ": mix test", beside)
      assert out =~ "caf-run: not run (bad_beside:#{why})\n"
      assert {:refused, {:no_job, _}} = Jobs.row(c.jobs, "run-" <> id)
    end
  end
end
