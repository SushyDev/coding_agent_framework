defmodule CodingAgentFramework.Runs.RemoteTimeoutTest do
  # A run's own timeout (F-734), end to end: `caf-run --timeout <seconds>` travels with the
  # request, and the host ends the job at it in place of the plug's `remote_timeout:`. The host
  # is a test sshd of this test's own on 127.0.0.1 (TestSshd), whose "remote host" is this
  # machine. The plug's default is shrunk to 2 s here, so a job of a few seconds passes it.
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
      # The default run timeout, shrunk, and the stated bound a wrapper may name.
      remote_timeout: 2_000,
      max_timeout: 60_000,
      away: 5_000,
      poll: 50,
      beat: 200
    ]

    server =
      start_supervised!(
        {Bandit, plug: {Runs.Plug, plug}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    :ok = Runs.prepare(runs, programs(), port, secret, remote_timeout: 2_000)
    %{dir: dir, wt: wt, runs: runs}
  end

  # The call as Claude Code runs it once the policy rewrote it, in the agent's worktree, with
  # `env` before it (`CAF_RUN_TIMEOUT=…`) and `flags` given to the wrapper first.
  defp wrapped(c, id, command, flags, env \\ "") do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    assert line =~ "--host 'box'"
    line = String.replace(line, "--host 'box'", "#{flags} --host 'box'")
    sh = "cd '#{c.wt}' && #{env}#{line} 2>&1"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: 60_000)
  end

  test "a job past its --timeout is ended by the host, and the line names the timeout", c do
    # The job would outlive the test; the host ends it at 1 s, well under the plug's 2 s.
    assert {:ok, %{status: 124, output: out}} =
             wrapped(c, "toolu_t1", ": mix test; #{program!(:sleep)} 30", "--timeout 1")

    assert out =~ "caf-run: started on box"
    assert out =~ "caf-run: the job on box passed its timeout of 1 s, and the host ended it"
  end

  test "a job under a --timeout longer than the default is not cut at the default", c do
    # The job runs 4 s, twice the plug's default of 2 s, under its own timeout of 30 s.
    assert {:ok, %{status: 0, output: out}} =
             wrapped(
               c,
               "toolu_t2",
               ": mix test; #{program!(:sleep)} 4 && echo finished",
               "--timeout 30"
             )

    assert out =~ "finished"
    refute out =~ "passed its timeout"
  end

  test "CAF_RUN_TIMEOUT stands for the flag, and the default still cuts a run that names none",
       c do
    assert {:ok, %{status: 0, output: out}} =
             wrapped(
               c,
               "toolu_t3",
               ": mix test; #{program!(:sleep)} 4 && echo finished",
               "",
               "CAF_RUN_TIMEOUT=30 "
             )

    assert out =~ "finished"

    assert {:ok, %{status: 124, output: out}} =
             wrapped(c, "toolu_t4", ": mix test; #{program!(:sleep)} 30", "")

    assert out =~ "caf-run: the job on box passed its timeout of 2 s, and the host ended it"
  end

  test "a timeout past the plug's bound is refused bad_timeout, and nothing ran", c do
    assert {:ok, %{status: 75, output: out}} =
             wrapped(c, "toolu_t5", ": mix test; echo ran", "--timeout 61")

    assert out =~ "caf-run: not run (bad_timeout)"
    refute out =~ "started on box"
    refute out =~ ~r/^ran$/m
  end

  test "the ask carries the timeout in ms, and a field out of shape is bad_timeout" do
    fields = %{
      "class" => "heavy",
      "id" => "toolu_1",
      "agent" => "fix-1",
      "pid" => "42",
      "start" => "Thu Nov 19 01:00:00 2026",
      "host" => "box",
      "cmd" => ": mix test",
      "cwd" => "/w"
    }

    assert {:ok, %{timeout: 14_400_000}} = Runs.ask(Map.put(fields, "timeout", "14400"))
    assert {:ok, %{timeout: nil}} = Runs.ask(Map.put(fields, "timeout", ""))

    for bad <- ["0", "-1", "1.5", "123456789"],
        do: assert(Runs.ask(Map.put(fields, "timeout", bad)) == {:refused, {:bad, :timeout}})
  end

  test "a timeout out of shape exits 64 before any ask", c do
    for bad <- ["0", "1.5", "x", "100000000"] do
      assert {:ok, %{status: 64, output: out}} =
               wrapped(c, "toolu_t6", ": mix test", "--timeout #{bad}")

      assert out =~ "caf-run: a timeout (--timeout or CAF_RUN_TIMEOUT) is whole seconds"
    end
  end
end
