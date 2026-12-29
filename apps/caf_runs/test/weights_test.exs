defmodule CodingAgentFramework.Runs.WeightsTest do
  @moduledoc """
  The processor weight of a run that holds a lease (F-1004, `model/tla/RunWeight.tla`): the real
  wrapper and `Scheduler`. The tests tagged `:systemd_user` run on the host's own user systemd, in
  scopes named by the test's own directory. In the others a stand-in plays `systemctl`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Holder, Host, Programs, Runs, Scheduler, ScopeStandIn}
  alias CodingAgentFramework.{Shell, SystemdUser}
  alias CodingAgentFramework.Runs.Weights

  @moduletag :capture_log

  # How long the shim's question before a 0 may take, in seconds. A stand-in plays its end.
  @subject_question 15

  doctest Weights

  setup do
    {:ok, dir: test_dir()}
  end

  describe "on the user's systemd" do
    @describetag :systemd_user

    setup %{dir: dir} do
      {:ok, systemd} = SystemdUser.find()
      own = Host.local("test", program!(:kill), scope: :systemd_user)

      paths = %{
        systemd_run: bus(dir, "run", systemd.run, systemd),
        systemctl: bus(dir, "ctl", systemd.ctl, systemd),
        busctl: systemd.bus
      }

      programs = programs(own, paths)
      {:ok, holder} = Holder.new(programs, Path.join(dir, "d"))

      {:ok, runs} =
        Runs.new(dir, programs, [
          %{match: ~r/^make\b/, class: :heavy},
          %{match: ~r/^\. "\S*command-toolu_1[02]"$/, class: :landing}
        ])

      ctx = %{dir: dir, systemd: systemd, holder: holder, runs: runs, programs: programs}

      on_exit(fn ->
        SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", "--", Holder.run_scopes(holder)])
        SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", "--", unit(holder)])
      end)

      {:ok, ctx}
    end

    test "a run has a scope of its own with the weight, and a child it leaves loses it", ctx do
      s = serve(ctx)
      child = Path.join(ctx.dir, "child")

      command = """
      cat /proc/$$/cgroup > '#{ctx.dir}/group'
      #{program!(:sh)} -c 'echo $$ > "#{child}.tmp"; #{program!(:mv)} "#{child}.tmp" "#{child}"
        exec #{program!(:sleep)} 600' >/dev/null 2>&1 </dev/null &
      #{shell_until_file(child)}
      echo out; exit 3
      """

      assert {:ok, %{status: 0, output: "out\nended 3\n"}} = in_agent(ctx, "toolu_1", command)
      assert [%{id: id} = lease] = Scheduler.leases(s)
      run = Holder.run_unit(ctx.holder, "fix-1", "#{id}") <> ".scope"
      assert File.read!(Path.join(ctx.dir, "group")) =~ "/#{run}\n"
      assert %{class: "heavy"} = lease
      # The agent's scope ended with the wrapper's shell, and the child's is bound to it.
      assert {:ok, _} = await(fn -> gone(ctx, run) end, scaled(15_000))
    end

    test "the weight goes back when the lease does, while the run's child lives", ctx do
      s = serve(ctx)
      done = Path.join(ctx.dir, "done")

      command = "#{program!(:sleep)} 600 >/dev/null 2>&1 </dev/null & exit 0"
      after_run = "#{shell_until_file(done)}\n"
      agent = Task.async(fn -> in_agent(ctx, "toolu_2", command, after_run) end)

      assert {:ok, %{id: id}} = await(fn -> released(s) end, scaled(20_000))
      run = Holder.run_unit(ctx.holder, "fix-1", "#{id}") <> ".scope"
      assert show(ctx, run, "CPUWeight") == "200"
      assert show(ctx, run, "BindsTo") == unit(ctx.holder)
      assert show(ctx, run, "TimeoutStopUSec") == "10s"
      assert show(ctx, unit(ctx.holder), "CPUWeight") == "[not set]"

      start_supervised!({Weights, holder: ctx.holder, lease: &Scheduler.lease(s, &1)})

      lowered = fn ->
        if show(ctx, run, "CPUWeight") == "100", do: {:ok, :lowered}, else: :raised
      end

      assert {:ok, :lowered} = await(lowered, scaled(10_000))

      File.write!(done, "")
      assert {:ok, %{status: 0}} = Task.await(agent, scaled(20_000))
    end

    test "a run in a scope of its own keeps its command's code and its input", ctx do
      serve(ctx)

      for code <- [0, 2, 7] do
        command = "cat /proc/$$/cgroup; read -r line; echo \"got $line\"; exit #{code}"
        assert {:ok, %{status: ^code, output: out}} = outside(ctx, "toolu_c#{code}", command)
        assert out =~ ".run-"
        assert out =~ "got a line\n"
      end
    end

    # `Own.signal/3` signals one pid, the one that holds the lease.
    test "a landing's run has its own weight, and none when only another class has one", ctx do
      s = serve(ctx, "both", %{heavy: 200, landing: 300})
      ctl = "'#{ctx.programs.paths.systemctl}' --user show --property=CPUWeight --value -- "
      own = ctl <> "\"$(sed 's|.*/||' /proc/$$/cgroup)\""

      assert {:ok, %{output: "300\nended 0\n"}} = in_agent(ctx, "toolu_10", own, "", "landing")
      free = fn -> gone(ctx, unit(ctx.holder)) end
      assert {:ok, _} = await(free, scaled(15_000))
      assert {:ok, %{output: "200\nended 0\n"}} = in_agent(ctx, "toolu_11", own)
      assert {:ok, _} = await(free, scaled(15_000))
      assert [_, _] = Scheduler.leases(s)

      serve(ctx, "heavy")
      assert {:ok, %{output: out}} = in_agent(ctx, "toolu_12", own, "", "landing")
      assert out == "[not set]\nended 0\n"
    end

    test "a TERM to the run's own pid alone reaches its command", ctx do
      s = serve(ctx)
      up = Path.join(ctx.dir, "up")
      got = Path.join(ctx.dir, "got")

      command =
        "trap 'echo TERM >> \"#{got}\"; exit 0' TERM; echo > '#{up}'; " <>
          "while :; do #{program!(:sleep)} 0.05; done"

      run = Task.async(fn -> outside(ctx, "toolu_p1", command) end)
      assert {:ok, _} = await(fn -> File.read(up) end, scaled(20_000))
      [%{holder: holder}] = Scheduler.leases(s)
      [pid] = Regex.run(~r/\d+/, inspect(holder))
      assert {:ok, %{status: 0}} = kill(pid)
      assert {:ok, %{status: 143}} = Task.await(run, scaled(20_000))
      assert File.read!(got) == "TERM\n"
    end

    # The command answers 0 to TERM, as a VM does, or ignores it. The reader is in no scope.
    # systemd kills a scope 10 s after its TERM, which a loaded host may need to hand it on.
    test "a run stopped with its scope or its agent's never reads as done", ctx do
      s = serve(ctx)
      up = Path.join(ctx.dir, "up")

      for {id, answer, stops, codes} <- [
            {"toolu_s1", "exit 0", :run, [143, 137]},
            {"toolu_s2", "exit 0", :agent, [143, 137]},
            {"toolu_s3", "", :run, [137]}
          ] do
        command =
          "trap '#{answer}' TERM; echo > '#{up}'; while :; do #{program!(:sleep)} 0.05; done"

        run = Task.async(fn -> outside(ctx, id, command) end)
        assert {:ok, _} = await(fn -> File.read(up) end, scaled(20_000))
        %{id: lease} = Enum.find(Scheduler.leases(s), &(&1.request_id == "run:" <> id))
        own = Holder.run_unit(ctx.holder, "fix-1", "#{lease}") <> ".scope"
        assert show(ctx, own, "ActiveState") == "active"
        unit = if stops == :run, do: own, else: unit(ctx.holder)

        stop = ["--user", "stop", "--no-block", "--", unit]
        assert {:ok, %{status: 0}} = SystemdUser.run(ctx.systemd, ctx.systemd.ctl, stop)
        assert {:ok, %{status: code}} = Task.await(run, scaled(40_000))
        assert code in codes, "#{id} ended #{code}"

        File.rm!(up)
        stop = ["--user", "stop", "--", unit(ctx.holder)]
        SystemdUser.run(ctx.systemd, ctx.systemd.ctl, stop)
        assert {:ok, _} = await(fn -> gone(ctx, unit(ctx.holder)) end, scaled(15_000))
      end
    end

    test "a run alone in its scope, or outside an agent's, runs with no weight", ctx do
      serve(ctx)
      alone = [Runs.wrapper(ctx.runs), "heavy", "toolu_3", "fix-1", "--", "echo out"]
      assert {:ok, %{status: 0, output: out}} = scope(ctx, alone)
      assert out =~ "caf-run: this run has no processor weight: no other process"
      assert out =~ "\nout\n"

      # It may be told that it is queued: the run before may still hold the one slot.
      assert {:ok, %{status: 0, output: out}} =
               Shell.run(
                 host(),
                 Runs.wrapper(ctx.runs),
                 ["heavy", "toolu_4" | Enum.drop(alone, 3)],
                 timeout: scaled(20_000)
               )

      assert out =~ ~r/^out$/m
      refute out =~ "processor weight"
    end

    test "a 0 that systemd does not vouch for is 143, and the line says the command's own", ctx do
      asked = Path.join(ctx.dir, "asked")

      body = """
      case "$*" in *GetUnitByPID*) echo "$*" > '#{asked}'; exit 1 ;; esac
      exec #{ctx.systemd.bus} "$@"
      """

      busctl = script(ctx.dir, "bus-asked", body)
      {:ok, programs} = Programs.new(ctx.programs.host, %{ctx.programs.paths | busctl: busctl})
      serve(%{ctx | programs: programs}, "asked")
      assert {:ok, %{status: 0, output: out}} = in_agent(ctx, "toolu_q1", "echo out")

      assert out =~
               "out\ncaf-run: exit 143, but the command itself ended with 0: the user systemd"

      assert out =~ "\nended 143\n"
      assert File.read!(asked) =~ "--timeout=#{@subject_question} "

      # A command that failed has its own code, and nothing is asked.
      File.rm!(asked)
      assert {:ok, %{output: out}} = in_agent(ctx, "toolu_q2", "exit 2")
      assert out =~ ~r/^ended 2$/m
      refute out =~ "exit 143"
      refute File.exists?(asked)
    end

    test "a user systemd that refuses or does not answer never fails a run", ctx do
      for {id, body, why} <- [
            {"toolu_5", "exit 1", "made no scope for it"},
            {"toolu_6", "exec #{program!(:sleep)} 600", "did not answer in 3 s"}
          ] do
        busctl = script(ctx.dir, "bus-#{id}", body)
        {:ok, programs} = Programs.new(ctx.programs.host, %{ctx.programs.paths | busctl: busctl})
        serve(%{ctx | programs: programs}, id)
        assert {:ok, %{status: 0, output: out}} = in_agent(ctx, id, "echo out")
        assert out =~ "caf-run: this run has no processor weight: the user systemd #{why}\n"
        assert out =~ "\nout\nended 0\n"
      end
    end
  end

  describe "a pass" do
    setup %{dir: dir} do
      shown = for id <- [1, 2, 4, 5, 6], do: "Id=caf-x-a.run-#{id}.scope\nCPUWeight=200\n\n"
      File.write!(ScopeStandIn.raised(dir), [shown, "Id=caf-x-b.run-3.scope\nCPUWeight=100\n"])
      {:ok, holder} = Holder.new(ScopeStandIn.programs(dir), dir)
      {:ok, holder: holder}
    end

    test "lowers each raised scope whose lease is released or not there, and no other", ctx do
      # Lease 3's scope is not raised, so nothing asks for it.
      lease = fn
        1 -> {:ok, %{outcome: "granted", released_at: nil}}
        2 -> {:ok, %{outcome: "granted", released_at: 9}}
        4 -> {:refused, {:no_lease, 4}}
        5 -> {:unknown, :timeout}
        6 -> {:refused, :no_scheduler}
      end

      log =
        capture_log(fn ->
          state_of(start_supervised!({Weights, holder: ctx.holder, lease: lease}))
        end)

      assert ScopeStandIn.sets(ctx.dir) == [set(2), set(4)]
      assert log =~ "run-5.scope stays, its lease is not read: {:unknown, :timeout}"
      assert log =~ "run-6.scope stays, its lease is not read: {:refused, :no_scheduler}"
    end

    test "a cue makes it read again", ctx do
      answer = start_supervised!({Agent, fn -> {:unknown, :timeout} end})
      lease = fn _id -> Agent.get(answer, & &1) end
      weights = start_supervised!({Weights, holder: ctx.holder, lease: lease})
      state_of(weights)
      assert ScopeStandIn.sets(ctx.dir) == []

      Agent.update(answer, fn _ -> {:ok, %{outcome: "granted", released_at: 9}} end)
      :ok = Weights.cue(weights, %{topic: "scheduler:ws"})
      # The cue's own message comes before the second ask.
      state_of(weights)
      state_of(weights)
      assert ScopeStandIn.sets(ctx.dir) == Enum.map([1, 2, 4, 5, 6], &set/1)
    end
  end

  defp set(id), do: "--user set-property --runtime -- caf-x-a.run-#{id}.scope CPUWeight=100"

  defp unit(holder), do: Holder.unit(holder, "fix-1") <> ".scope"

  defp released(s) do
    case Scheduler.leases(s) do
      [%{released_at: at} = lease] when is_integer(at) -> {:ok, lease}
      other -> {:held, other}
    end
  end

  # The `Scheduler` with the plug before it, and the wrapper written for them with a weight.
  defp serve(ctx, name \\ "leases", weight \\ %{heavy: 200}) do
    opts = [db: Path.join(ctx.dir, name <> ".db"), host: "ws", resources: %{"slot" => 1}]
    opts = opts ++ [holders: %{"run" => &Runs.states(ctx.runs, &1)}, interval: 50]
    s = start_supervised!(Supervisor.child_spec({Scheduler, opts}, id: {:scheduler, name}))
    secret = runs_secret()
    units = fn _class, _, _ -> {:ok, %{"slot" => 1}} end
    plug = {Runs.Plug, scheduler: fn -> s end, units: units, secret: secret, policy: ctx.runs}
    bandit = {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
    server = start_supervised!(Supervisor.child_spec(bandit, id: {:http, name}))
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    opts = [weight: weight, scopes: Holder.unit(ctx.holder, "")]
    :ok = Runs.prepare(ctx.runs, ctx.programs, port, secret, opts)
    s
  end

  # A shell plays the agent, in a scope of its name, and starts the wrapper as its child.
  defp in_agent(ctx, id, command, more \\ "", class \\ "heavy") do
    path = Path.join(ctx.dir, "command-" <> id)
    File.write!(path, command)
    wrapper = Runs.wrapper(ctx.runs)

    scope(ctx, [
      program!(:sh),
      "-c",
      "'#{wrapper}' #{class} #{id} fix-1 -- '. \"#{path}\"' 2>&1\necho \"ended $?\"\n" <> more
    ])
  end

  # The wrapper with its parent in no scope of the agent's, which reads the wrapper's own exit. A
  # second process keeps the agent's scope.
  defp outside(ctx, id, command) do
    path = Path.join(ctx.dir, "command-" <> id)
    File.write!(path, command)
    line = Path.join(ctx.dir, "line")
    File.write!(line, "a line\n")
    wrapper = Runs.wrapper(ctx.runs)

    text = """
    #{program!(:sleep)} 600 >/dev/null 2>&1 </dev/null &
    exec '#{wrapper}' heavy #{id} fix-1 -- '. "#{path}"' < '#{line}'
    """

    answer = scope(ctx, [program!(:sh), "-c", text])
    # What keeps the scope ends with it, so the next run of the test has the name.
    if match?({:ok, %{status: status}} when status < 128, answer) do
      stop = ["--user", "stop", "--", unit(ctx.holder)]
      SystemdUser.run(ctx.systemd, ctx.systemd.ctl, stop)
    end

    answer
  end

  defp scope(ctx, argv) do
    own = ["--user", "--scope", "--quiet", "--collect", "--unit=" <> unit(ctx.holder), "--"]

    Shell.run(host(), ctx.programs.paths.systemd_run, own ++ argv, timeout: scaled(30_000))
  end

  defp show(ctx, unit, property) do
    args = ["--user", "show", "--property=" <> property, "--value", "--", unit]
    {:ok, %{status: 0, output: out}} = SystemdUser.run(ctx.systemd, ctx.systemd.ctl, args)
    String.trim(out)
  end

  defp gone(ctx, unit),
    do: if(show(ctx, unit, "LoadState") == "not-found", do: {:ok, :gone}, else: :loaded)

  defp bus(dir, name, program, systemd) do
    env = "#{program!(:env)} XDG_RUNTIME_DIR=#{systemd.runtime}"
    script(dir, "user-" <> name, ~s(exec #{env} #{program} "$@"))
  end

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!#{program!(:sh)}\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end
end
