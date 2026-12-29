defmodule CodingAgentFramework.RunsTest do
  @moduledoc """
  Heavy commands under a lease (F-171, `Schedule.tla`'s shape `Native`): the `PreToolUse`
  rewrite, and the wrapper itself, run with the real `sh`, `curl` and `ps` against a real
  `Scheduler` behind `Runs.Plug` on a real port.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Runs, Scheduler, Shell}

  @subject_class_wait 60_000
  @subject_plug_max_wait 10_000
  @subject_plug_wait 300
  @subject_deadline_wait 200
  @subject_ask_wait 1_000
  @subject_asked_wait 1_500

  doctest Runs
  doctest Runs.Plug
  doctest Runs.Follow
  doctest Runs.Table

  defp runs(dir, heavy \\ [%{match: ~r/^make\b/, class: :heavy}]) do
    {:ok, runs} = Runs.new(dir, programs(), heavy)
    runs
  end

  describe "the rewrite" do
    setup do
      {:ok, runs: runs("/srv/the home")}
    end

    defp bash(command, extra \\ %{}) do
      %{
        agent: "fix-1",
        tool_name: "Bash",
        tool_use_id: "toolu_01A",
        tool_input: Map.merge(%{"command" => command}, extra)
      }
    end

    test "a heavy Bash call runs under the wrapper; every other field stays", %{runs: runs} do
      pre = Runs.pre_tool_use(runs, nil)
      event = bash("make test && echo 'done'", %{"run_in_background" => true, "timeout" => 9})

      assert {:allow, updated_input: input} = pre.(event)

      assert input == %{
               "command" =>
                 ~S('/srv/the home/bin/caf-run' heavy 'toolu_01A' 'fix-1' -- ) <>
                   ~S('make test && echo '\''done'\'''),
               "run_in_background" => true,
               "timeout" => 9
             }

      # The wrapped call is not wrapped again.
      assert pre.(bash(input["command"])) == :pass
    end

    test "the app answers first: a deny stands, a pass or a correction is rewritten",
         %{runs: runs} do
      deny = Runs.pre_tool_use(runs, fn _ -> {:deny, "not here"} end)
      assert deny.(bash("make")) == {:deny, "not here"}

      fix = fn _ ->
        {:allow, updated_input: %{"command" => "make -j2"}, additional_context: "c"}
      end

      assert {:allow, [updated_input: %{"command" => c}, additional_context: "c"]} =
               Runs.pre_tool_use(runs, fix).(bash("make"))

      assert c =~ "-- 'make -j2'"

      crash = Runs.pre_tool_use(runs, fn _ -> raise "boom" end)
      assert {:allow, _} = crash.(bash("make"))
    end

    # F-1001: an allow once covers the framework's wrap of the call, and no input of the app's own.
    test "wraps?/3 knows the rewrite of the call itself, and no other input", %{runs: runs} do
      call = bash("make", %{"timeout" => 9})
      {:allow, updated_input: own} = Runs.pre_tool_use(runs, nil).(call)
      assert Runs.wraps?(runs, call, own)

      fix = fn _ -> {:allow, updated_input: %{"command" => "make -j2", "timeout" => 9}} end
      {:allow, updated_input: corrected} = Runs.pre_tool_use(runs, fix).(call)
      refute Runs.wraps?(runs, call, corrected)

      refute Runs.wraps?(runs, call, call.tool_input)
      refute Runs.wraps?(runs, call, %{own | "timeout" => 10})
      refute Runs.wraps?(runs, %{call | tool_use_id: "toolu_02B"}, own)
      refute Runs.wraps?(runs, bash("ls"), %{"command" => "ls"})
    end

    # F-992: `Intake` takes a correction with no decision too, and its heavy command took no lease.
    test "a pass with options is rewritten as an allow with them is", %{runs: runs} do
      wrapped = &"'/srv/the home/bin/caf-run' heavy 'toolu_01A' 'fix-1' -- '#{&1}'"
      fixed = %{"command" => "make -j2", "timeout" => 9}

      for word <- [:pass, :allow] do
        answer = fn opts, command ->
          Runs.pre_tool_use(runs, fn _ -> {word, opts} end).(bash(command))
        end

        # The command that would run is judged, not the one the agent sent.
        assert answer.([updated_input: fixed, additional_context: "c"], "ls") ==
                 {:allow,
                  updated_input: %{fixed | "command" => wrapped.("make -j2")},
                  additional_context: "c"}

        assert answer.([additional_context: "c"], "make") ==
                 {:allow,
                  updated_input: %{"command" => wrapped.("make")}, additional_context: "c"}

        # An unknown key costs no lease.
        assert answer.([other: 1], "make") ==
                 {:allow, updated_input: %{"command" => wrapped.("make")}}
      end
    end

    test "an answer whose command is not heavy is the app's, options and all", %{runs: runs} do
      light = [updated_input: %{"command" => "ls"}, additional_context: "c"]

      for word <- [:pass, :allow, :ask],
          {opts, command} <- [
            {light, "make"},
            {[additional_context: "c"], "ls"},
            {[other: 1], "ls"}
          ] do
        pre = Runs.pre_tool_use(runs, fn _ -> {word, opts} end)
        assert pre.(bash(command)) == {word, opts}
      end
    end

    test "a deny, an ask and an answer out of shape stand for a heavy command", %{runs: runs} do
      heavy = [updated_input: %{"command" => "make -j2"}]

      for answer <- [
            {:deny, "no"},
            {:deny, "no", additional_context: "c"},
            :ask,
            {:ask, heavy},
            {:pass, [1]},
            {:pass, %{}},
            {:allow, [1]},
            :other
          ] do
        assert Runs.pre_tool_use(runs, fn _ -> answer end).(bash("make")) == answer
      end
    end

    test "what is not heavy, not Bash, or of no known agent is the app's answer",
         %{runs: runs} do
      pre = Runs.pre_tool_use(runs, fn _ -> :ask end)
      assert pre.(bash("ls")) == :ask
      assert Runs.pre_tool_use(runs, nil).(bash("ls")) == :pass
      assert Runs.pre_tool_use(runs, nil).(%{bash("make") | tool_name: "Read"}) == :pass
      assert Runs.pre_tool_use(runs, nil).(%{bash("make") | agent: nil}) == :pass
    end
  end

  # F-348: a pattern matched anywhere took a heredoc's body or a `grep`'s argument for the
  # command it names.
  describe "a heavy entry's pattern is anchored at the command's start" do
    test "an unanchored string or Regex is refused with its index" do
      refused = &{:refused, {:bad, :heavy, {:unanchored, &1}}}
      new = &Runs.new("/srv/caf", programs(), &1)

      assert new.([%{match: "mix test", class: :heavy}]) == refused.(0)
      assert new.([%{match: ~r/\bmix test\b/, class: :heavy}]) == refused.(0)

      assert new.([%{match: "^make", class: :heavy}, %{match: ~r/mix/, class: :heavy}]) ==
               refused.(1)

      assert Runs.heavy([%{match: "\\Amix test", class: :heavy}]) |> elem(0) == :ok
    end

    # F-349: `anchored` holds the start whatever `m` says, so a multiline pattern passes and
    # still never matches a later line.
    test "a multiline pattern is compiled anchored and matches only the first line" do
      for match <- [~r/^mix test/m, "^(?m)mix test", ~r/\A(?im:mix) test/, ~r/^(?i-m)mix test/] do
        runs = runs("/srv/caf", [%{match: match, class: :heavy}])
        assert Runs.class(runs, "mix test") == {:ok, :heavy}
        assert Runs.class(runs, "echo done\nmix test") == :none
      end

      {:ok, [%{match: r, hosts: nil}]} = Runs.heavy([%{match: ~r/^mix/im, class: :heavy}])
      assert Enum.sort(Regex.opts(r)) == [:anchored, :caseless, :multiline]
      assert Regex.match?(r, "MIX test")
    end

    # F-349: `^` binds to one branch of an alternation; `anchored` binds every branch.
    test "every branch of an alternation is anchored at the command's start" do
      alt = runs("/srv/caf", [%{match: "^make|mix test", class: :heavy}])
      assert Runs.class(alt, "grep 'mix test' f") == :none
      assert Runs.class(alt, "mix test") == {:ok, :heavy}
      assert Runs.class(alt, "make all") == {:ok, :heavy}
      assert Runs.class(alt, "cd /w && mix test") == :none

      group = runs("/srv/caf", [%{match: ~r/^(a|b)|mix test/, class: :heavy}])
      assert Runs.class(group, "grep 'mix test' f") == :none
      assert Runs.class(group, "mix test --seed 0") == {:ok, :heavy}
      assert Runs.class(group, "b x") == {:ok, :heavy}
      assert Runs.class(group, "echo b; mix test") == :none
    end

    test "each refusal names its entry's index" do
      ok = %{match: "^x", class: :heavy}
      at = &Runs.heavy([ok, &1])

      assert at.(:entry) == {:refused, {:bad, :heavy, {:entry, 1}}}
      assert at.(%{match: "^x"}) == {:refused, {:bad, :heavy, {:entry, 1}}}
      assert at.(%{match: "^x", class: :slow}) == {:refused, {:bad, :heavy, {:entry, 1}}}
      assert at.(%{match: "^(", class: :heavy}) == {:refused, {:bad, :heavy, {:regex, 1}}}
      assert at.(%{match: "(", class: :heavy}) == {:refused, {:bad, :heavy, {:regex, 1}}}
      assert at.(%{match: 1, class: :heavy}) == {:refused, {:bad, :heavy, {:regex, 1}}}
      assert at.(%{match: "y", class: :heavy}) == {:refused, {:bad, :heavy, {:unanchored, 1}}}
      assert at.(Map.put(ok, :host, "")) == {:refused, {:bad, :heavy, {:host, 1}}}
      assert at.(Map.put(ok, :host, ["a", "a"])) == {:refused, {:bad, :heavy, {:host, 1}}}
      bad = [%{unix: "rel.sock", env: []}]
      assert at.(Map.put(ok, :forwards, bad)) == {:refused, {:bad, :heavy, {:forwards, 1}}}
      assert Runs.heavy(:none) == {:refused, {:bad, :heavy}}
    end

    test "`^` is the command's own start: a heredoc or a grep holding the words is not heavy" do
      runs = runs("/srv/caf", [%{match: "^mix test", class: :heavy}])
      assert Runs.class(runs, "mix test --seed 0") == {:ok, :heavy}
      assert Runs.class(runs, "cd /w && mix test") == :none
      assert Runs.class(runs, "cat <<EOF\nmix test\nEOF") == :none
      assert Runs.class(runs, "grep 'mix test' f") == :none
      assert Runs.class(runs, "echo done\nmix test") == :none

      # A command run from another directory is taken when the pattern says so.
      cd = runs("/srv/caf", [%{match: ~S"^(cd \S+ && )?mix test", class: :heavy}])
      assert Runs.class(cd, "cd /w && mix test") == {:ok, :heavy}
      assert Runs.class(cd, "mix test") == {:ok, :heavy}
      assert Runs.class(cd, "cd /w && cat <<EOF\nmix test\nEOF") == :none
    end
  end

  describe "a heavy entry's needs and its history key (F-369)" do
    test "each needs field reads into the entry, and every other has its default" do
      read = fn needs ->
        {:ok, [entry]} = Runs.heavy([%{match: "^mix test", class: :heavy, needs: needs}])
        entry.needs
      end

      default = %{
        os: nil,
        host: nil,
        whole: false,
        cores: 1,
        mem_per_core: 0,
        has: [],
        share: nil
      }

      {:ok, [plain]} = Runs.heavy([%{match: "^mix test", class: :heavy}])
      assert plain.needs == default

      for {field, value} <- [
            os: "linux",
            os: "darwin",
            host: "mac",
            whole: true,
            cores: 8,
            mem_per_core: 2_147_483_648,
            has: ["browser", "postgres"]
          ],
          do: assert(read.(%{field => value}) == Map.put(default, field, value))

      all = %{os: "darwin", host: "mac", whole: true, cores: 4, mem_per_core: 1024, has: ["pg"]}
      all = Map.put(all, :share, %{cores: 2, mem_per_core: 1024})
      assert read.(all) == all
    end

    test "each bad needs field, or an unknown one, refuses with its index" do
      ok = %{match: "^x", class: :heavy}
      at = &Runs.heavy([ok, ok, Map.put(ok, :needs, &1)])

      for bad <- [
            %{os: "macos"},
            %{os: :linux},
            %{host: ""},
            %{host: ["a"]},
            %{whole: 1},
            %{cores: 0},
            %{cores: "2"},
            %{mem_per_core: -1},
            %{mem_per_core: 1.5},
            %{has: "browser"},
            %{has: [""]},
            %{has: [:browser]},
            %{gpu: 1},
            [cores: 2],
            "linux"
          ],
          do: assert(at.(bad) == {:refused, {:bad, :heavy, {:needs, 2}}}, inspect(bad))

      share = %{cores: 2, mem_per_core: 0}
      assert at.(%{whole: true, share: share}) == {:refused, {:bad, :heavy, {:share, 2}}}
    end

    test "an entry with a host keeps working beside a named host in its needs" do
      runs =
        runs("/srv/caf", [%{match: "^mix test", class: :heavy, host: "mac", needs: %{host: "b"}}])

      assert Runs.place(runs, "mix test") == {:ok, :heavy, "mac"}
      assert {:ok, %{hosts: ["mac"], needs: %{host: "b"}}} = Runs.entry(runs, "mix test")
    end

    test "the history key is the entry's name, else its pattern's source" do
      {:ok, [a, b, c]} =
        Runs.heavy([
          %{match: "^mix test", class: :heavy},
          %{match: ~r/^mix dialyzer/, class: :heavy},
          %{match: "^make", class: :heavy, name: "make-suite"}
        ])

      assert {a.key, b.key, c.key} == {"^mix test", "^mix dialyzer", "make-suite"}

      for bad <- ["", 1, :suite],
          do:
            assert(
              Runs.heavy([%{match: "^x", class: :heavy, name: bad}]) ==
                {:refused, {:bad, :heavy, {:name, 0}}}
            )
    end
  end

  describe "the wrapper" do
    setup do
      dir = test_dir()
      runs = runs(dir)
      {:ok, dir: dir, runs: runs, secret: runs_secret()}
    end

    # A Scheduler on one slot, its owner of a run's lease the process itself, read every 50 ms.
    defp serve(%{dir: dir, runs: runs} = ctx, opts \\ []) do
      {plug_opts, opts} = Keyword.pop(opts, :plug, [])
      {prepare_opts, opts} = Keyword.pop(opts, :prepare, [])

      {:ok, s} =
        Scheduler.start_link(
          [
            db: Path.join(dir, "leases.db"),
            host: "ws",
            resources: %{"slot" => 1},
            holders: %{"run" => &Runs.states(runs, &1)},
            interval: 50
          ] ++ opts
        )

      listen(ctx, fn -> s end, plug_opts, prepare_opts)
      s
    end

    defp listen(%{runs: runs, secret: secret}, scheduler, plug_opts, prepare_opts \\ []) do
      plug =
        {Runs.Plug,
         [
           scheduler: scheduler,
           units: fn :heavy, _, _ -> {:ok, %{"slot" => 1}} end,
           secret: secret
         ] ++ plug_opts}

      server =
        start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      :ok = Runs.prepare(runs, programs(), port, secret, prepare_opts)
    end

    # F-350: the `Scheduler` under the test's own supervisor, found by the plug the way the
    # app's tree finds it, by asking the supervisor, so a restart hands it a new pid.
    defp tree(%{dir: dir, runs: runs} = ctx, restart, plug_opts) do
      opts = [
        db: Path.join(dir, "leases.db"),
        host: "ws",
        resources: %{"slot" => 1},
        holders: %{"run" => &Runs.states(runs, &1)},
        interval: 50
      ]

      child = Supervisor.child_spec({Scheduler, opts}, restart: restart)
      start = {Supervisor, :start_link, [[child], [strategy: :one_for_one]]}
      sup = start_supervised!(%{id: :tree, type: :supervisor, start: start})

      find = fn ->
        case Supervisor.which_children(sup) do
          [{_, pid, _, _}] when is_pid(pid) -> pid
          _ -> nil
        end
      end

      :ok = listen(ctx, find, plug_opts)
      find
    end

    # The first wrapper holds the one slot until the gate opens; the second queues behind it.
    defp held_and_queued(ctx) do
      gate = Path.join(ctx.dir, "gate")
      {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
      held = ~s(echo held > '#{gate}.ran'; exec cat '#{gate}')
      first = Task.async(fn -> wrapped(ctx.runs, "toolu_a", held) end)
      {:ok, _} = read_when(gate <> ".ran", "held")

      err = Path.join(ctx.dir, "second.err")
      cmd = ~s('#{Runs.wrapper(ctx.runs)}' heavy toolu_b fix-1 -- 'echo second' 2> '#{err}')

      second =
        Task.async(fn ->
          Shell.run(host(), program!(:sh), ["-c", cmd], timeout: scaled(20_000))
        end)

      assert {:ok, _} = read_when(err, "caf-run: queued (position 1)\n")
      %{gate: gate, first: first, second: second, err: err}
    end

    defp kill!(pid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, scaled(5_000)
    end

    defp wrapped(runs, id, command, timeout \\ scaled(20_000)) do
      Shell.run(host(), Runs.wrapper(runs), ["heavy", id, "fix-1", "--", command],
        timeout: timeout
      )
    end

    defp released?(s, id) do
      case Enum.find(Scheduler.leases(s), &(&1.request_id == "run:" <> id)) do
        %{released_at: at} = lease when is_integer(at) -> {:ok, lease}
        other -> {:held, other}
      end
    end

    test "the command's own output and exit code, and its end releases the lease once", ctx do
      s = serve(ctx)

      assert {:ok, %{status: 3, output: "out\nerr\n"}} =
               wrapped(ctx.runs, "toolu_1", "echo out; echo err >&2; exit 3")

      assert {:ok, lease} = await(fn -> released?(s, "toolu_1") end)

      assert %{class: "heavy", module: "fix-1", holder: {"run", _}, released_by: "monitor"} =
               lease

      # The same id again takes no second slot: its lease was used.
      assert {:ok, %{status: 75, output: out}} = wrapped(ctx.runs, "toolu_1", "echo again")
      assert out =~ "caf-run: not run: the lease was refused (used)\n"
      refute out =~ "again\n"
    end

    # F-312: a granted command runs at its class's niceness, and the VM keeps its own.
    @tag :linux_proc
    test "a granted command runs at its class's niceness", ctx do
      vm = niceness(System.pid())
      serve(ctx, prepare: [nice: %{heavy: 14, delegate: 3}])

      assert {:ok, %{status: 0, output: out}} =
               wrapped(ctx.runs, "toolu_n", ~s[read -r s < /proc/$$/stat; echo "${s##*) }"])

      assert out |> String.split(" ") |> Enum.at(16) |> String.to_integer() == launched_nice(14)
      assert niceness(System.pid()) == vm

      assert {:refused, :bad_nice} =
               Runs.prepare(ctx.runs, programs(), 4790, ctx.secret, nice: %{heavy: 20})
    end

    test "queued: one line while it waits, then it runs once the slot is free", ctx do
      s = serve(ctx)
      gate = Path.join(ctx.dir, "gate")
      {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))

      held = ~s(echo held > '#{gate}.ran'; exec cat '#{gate}')
      first = Task.async(fn -> wrapped(ctx.runs, "toolu_a", held) end)

      {:ok, _} = read_when(gate <> ".ran", "held")

      err = Path.join(ctx.dir, "second.err")
      cmd = ~s('#{Runs.wrapper(ctx.runs)}' heavy toolu_b fix-1 -- 'echo second' 2> '#{err}')

      second =
        Task.async(fn ->
          Shell.run(host(), program!(:sh), ["-c", cmd], timeout: scaled(20_000))
        end)

      assert {:ok, "caf-run: queued (position 1)\n"} =
               read_when(err, "caf-run: queued (position 1)\n")

      write_pipe!(gate, "go\n")
      assert {:ok, %{status: 0, output: "go\n"}} = Task.await(first, scaled(30_000))
      assert {:ok, %{status: 0, output: "second\n"}} = Task.await(second, scaled(30_000))
      assert File.read!(err) == "caf-run: queued (position 1)\n"
      assert {:ok, _} = await(fn -> released?(s, "toolu_b") end)
    end

    # F-350: the plug watches the `Scheduler` while its wrapper waits. After a restart it asks
    # the new one again under the same id; the slot freed, the wrapper is granted once and runs.
    test "queued through a restart of the Scheduler: asked again, granted once, and run", ctx do
      find = tree(ctx, :permanent, [])
      q = held_and_queued(ctx)
      old = find.()
      kill!(old)

      {:ok, new} =
        await(fn ->
          case find.() do
            pid when is_pid(pid) and pid != old -> {:ok, pid}
            other -> {:none, other}
          end
        end)

      # The plug asked again: the new `Scheduler` holds the request.
      {:ok, _} =
        await(fn ->
          case Scheduler.waiting(new) do
            %{"slot" => 1} -> {:ok, :held}
            other -> {:none, other}
          end
        end)

      File.write!(q.gate, "go\n")
      assert {:ok, %{status: 0, output: "go\n"}} = Task.await(q.first, scaled(20_000))
      assert {:ok, %{status: 0, output: "second\n"}} = Task.await(q.second, scaled(20_000))
      assert File.read!(q.err) == "caf-run: queued (position 1)\n"

      assert [%{outcome: "granted"}] =
               Enum.filter(Scheduler.leases(new), &(&1.request_id == "run:toolu_b"))
    end

    # F-350: the ledger is the truth. A grant written for the id before the `Scheduler` ended,
    # its message never sent, is what the new one answers the plug's second ask with: that
    # lease, no second one, and the request queued nowhere.
    test "asked again, a request whose row already reads granted takes that lease", ctx do
      db = Path.join(ctx.dir, "leases.db")
      opts = [db: db, host: "ws", resources: %{"slot" => 1}]

      s1 =
        start_supervised!(Supervisor.child_spec({Scheduler, opts}, id: :s1, restart: :temporary))

      current = start_supervised!({Agent, fn -> s1 end})

      plug =
        Runs.Plug.init(
          scheduler: fn -> Agent.get(current, & &1) end,
          units: fn :heavy, _, _ -> {:ok, %{"slot" => 1}} end,
          secret: ctx.secret,
          beat: 60_000,
          rejoin: 10_000
        )

      post = fn id, pid ->
        body = "class=heavy&id=#{id}&agent=fix-1&pid=#{pid}&start=x&again=0"

        Plug.Test.conn(:post, "/runs", body)
        |> Plug.Conn.put_req_header("x-caf-secret", ctx.secret)
        |> Runs.Plug.call(plug)
      end

      assert %{resp_body: "granted 1\n"} = post.("toolu_a", "41")
      second = Task.async(fn -> post.("toolu_b", "42") end)

      {:ok, _} =
        await(fn ->
          case Scheduler.waiting(s1) do
            %{"slot" => 1} -> {:ok, :queued}
            other -> {:none, other}
          end
        end)

      :ok = Agent.update(current, fn _ -> nil end)
      kill!(s1)

      # The grant the ended `Scheduler` wrote and never told.
      {:ok, table} = Scheduler.Table.open(db)
      req = %{id: "run:toolu_b", class: :heavy, module: "fix-1", account: nil}
      req = Map.merge(req, %{units: %{"slot" => 1}, holder: {"run", "42 x"}, asked_at: 0})
      {:ok, lease} = Scheduler.Table.grant(table, req, %{"slot" => 2}, %{}, 1)

      s2 = start_supervised!(Supervisor.child_spec({Scheduler, opts}, id: :s2))
      :ok = Agent.update(current, fn _ -> s2 end)

      assert %{resp_body: body} = Task.await(second, scaled(20_000))
      assert body == "queued (position 1)\ngranted #{lease.id}\n"
      assert Scheduler.waiting(s2) == %{"slot" => 0}

      assert [%{id: id, outcome: "granted"}] =
               Enum.filter(Scheduler.leases(s2), &(&1.request_id == "run:toolu_b"))

      assert id == lease.id
    end

    # F-292: the wrapper's own wait is its request's deadline. The class waits a minute, the
    # plug's own wait is 300 ms: a wrapper with a longer wait keeps its place past the plug's,
    # one with none is refused at the plug's, and each is refused `caller_gone` at its own.
    test "a wrapper's own wait keeps its place past the plug's, and is refused caller_gone at it",
         ctx do
      serve(ctx,
        max_wait: @subject_class_wait,
        plug: [wait: @subject_plug_wait, max_wait: @subject_plug_max_wait]
      )

      gate = Path.join(ctx.dir, "gate")
      {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
      held = ~s(echo held > '#{gate}.ran'; exec cat '#{gate}')
      first = Task.async(fn -> wrapped(ctx.runs, "toolu_a", held) end)
      {:ok, _} = read_when(gate <> ".ran", "held")

      wrapper = Runs.wrapper(ctx.runs)
      sh = fn cmd -> Shell.run(host(), program!(:sh), ["-c", cmd], timeout: scaled(20_000)) end
      err = Path.join(ctx.dir, "kept.err")

      kept =
        Task.async(fn ->
          sh.(~s('#{wrapper}' --wait 8 heavy toolu_w fix-1 -- 'echo kept' 2> '#{err}'))
        end)

      assert {:ok, _} = read_when(err, "caf-run: queued (position 1)\n")

      # Behind it, one with no wait, then one whose wait comes from the environment.
      assert {:ok, %{status: 75, output: plain}} =
               sh.(~s('#{wrapper}' heavy toolu_p fix-1 -- 'echo plain'))

      # F-653: a wait that ends with no place key says its place was not kept.
      assert plain =~
               "caf-run: not run: the lease was refused (caller_gone); its place was not kept " <>
                 "(no --place); try again after "

      from = System.monotonic_time(:millisecond)

      assert {:ok, %{status: 75, output: env}} =
               sh.(~s(CAF_RUN_WAIT=1 '#{wrapper}' heavy toolu_e fix-1 -- 'echo env'))

      assert env =~ "caf-run: not run: the lease was refused (caller_gone)"
      assert System.monotonic_time(:millisecond) - from >= 1_000

      # The first's place was kept all along: the slot goes to it.
      write_pipe!(gate, "go\n")
      assert {:ok, %{status: 0, output: "go\n"}} = Task.await(first, scaled(20_000))
      assert {:ok, %{status: 0, output: out}} = Task.await(kept, scaled(20_000))
      assert out == "kept\n" and File.read!(err) == "caf-run: queued (position 1)\n"

      # A wait over the plug's bound is refused at once, and one out of shape is a usage error.
      assert {:ok, %{status: 75, output: long}} =
               sh.(~s('#{wrapper}' --wait 11 heavy toolu_l fix-1 -- 'echo long'))

      assert long =~ "caf-run: not run (long_wait)\n"

      for bad <- ["0", "1.5", "010", "abc"] do
        assert {:ok, %{status: 64}} =
                 sh.(~s(CAF_RUN_WAIT='#{bad}' '#{wrapper}' heavy toolu_b fix-1 -- 'echo bad'))
      end
    end

    # F-451: a run with a place key whose wait ends is told its place is kept; its caller asks
    # again under the key (here from the environment) and goes before a run that asked after it.
    test "a run asked again under its place key keeps its place before a later run", ctx do
      s = serve(ctx, max_wait: @subject_class_wait)
      gate = Path.join(ctx.dir, "gate")
      {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
      held = ~s(echo held > '#{gate}.ran'; exec cat '#{gate}')
      first = Task.async(fn -> wrapped(ctx.runs, "toolu_a", held) end)
      {:ok, _} = read_when(gate <> ".ran", "held")

      wrapper = Runs.wrapper(ctx.runs)
      sh = fn cmd -> Shell.run(host(), program!(:sh), ["-c", cmd], timeout: scaled(20_000)) end

      ended =
        Task.async(fn ->
          sh.(~s('#{wrapper}' --place fix-1.run-42 --wait 5 heavy toolu_p fix-1 -- 'echo p'))
        end)

      {:ok, _} =
        await(fn -> if Scheduler.waiting(s) == %{"slot" => 1}, do: {:ok, 1}, else: {:no, 0} end)

      err = Path.join(ctx.dir, "later.err")

      later =
        Task.async(fn -> sh.(~s('#{wrapper}' heavy toolu_l fix-1 -- 'echo l' 2> '#{err}')) end)

      assert {:ok, _} = read_when(err, "caf-run: queued (position 2)\n")

      assert {:ok, %{status: 75, output: out}} = Task.await(ended, scaled(20_000))
      assert out =~ "caf-run: not run: the lease was refused (caller_gone); try again after "

      assert out =~
               ~r/caf-run: its place is kept until \S+Z for an ask with --place fix-1\.run-42\n/

      again = Path.join(ctx.dir, "again.err")

      cmd =
        ~s(CAF_RUN_PLACE=fix-1.run-42 '#{wrapper}' heavy toolu_q fix-1 -- 'echo q' 2> '#{again}')

      asked = Task.async(fn -> sh.(cmd) end)
      assert {:ok, _} = read_when(again, "caf-run: queued (position 1)\n")

      write_pipe!(gate, "go\n")
      assert {:ok, %{status: 0}} = Task.await(first, scaled(20_000))
      assert {:ok, %{status: 0, output: "q\n"}} = Task.await(asked, scaled(20_000))
      assert {:ok, %{status: 0, output: "l\n"}} = Task.await(later, scaled(20_000))

      [q, l] =
        for id <- ["run:toolu_q", "run:toolu_l"],
            do: Enum.find(Scheduler.leases(s), &(&1.request_id == id and &1.outcome == "granted"))

      assert q.id < l.id

      # A key out of shape is refused by name, and nothing runs.
      assert {:ok, %{status: 75, output: "caf-run: not run (bad_place)\n"}} =
               sh.(~s('#{wrapper}' --place 'a b' heavy toolu_x fix-1 -- 'echo x'))
    end

    # F-1052: the wait's end names the hold, and the place kept for the run beside it.
    test "a run under a hold of this host's own leases says so, and keeps its place", ctx do
      s = serve(ctx, max_wait: @subject_class_wait)
      assert {:ok, :held} = Scheduler.hold_host(s, "ws", "disk  full", own: true)
      cmd = "--place fix-1.run-42 --wait 1 heavy toolu_h fix-1 -- 'echo h'"
      sh = ["-c", "'#{Runs.wrapper(ctx.runs)}' " <> cmd]

      assert {:ok, %{status: 75, output: out}} =
               Shell.run(host(), program!(:sh), sh, timeout: scaled(20_000))

      assert out =~ "caf-run: queued (position 1; held by the operator: disk full)\n"
      assert out =~ "the lease was refused (held by the operator: disk full); try again after "
      assert out =~ ~r/its place is kept until \S+Z for an ask with --place fix-1\.run-42\n/
    end

    # F-888: the caller's own text, which goes on the run's row.
    test "a run's data is one line of text, 2 000 bytes at most, on another host only" do
      fields = %{
        "class" => "heavy",
        "id" => "t",
        "agent" => "fix-1",
        "pid" => "1",
        "start" => "x"
      }

      there = Map.merge(fields, %{"host" => "box", "cmd" => "make", "cwd" => "/w"})
      most = String.duplicate("a", 2_000)

      for {data, kept} <- [{"suite 7", "suite 7"}, {most, most}, {"", nil}],
          do: assert({:ok, %{data: ^kept}} = Runs.ask(Map.put(there, "data", data)))

      for bad <- [most <> "a", "a\nb", "a\rb", <<"a", 255>>],
          do: assert(Runs.ask(Map.put(there, "data", bad)) == {:refused, {:bad, :data}})

      assert {:ok, %{data: nil}} = Runs.ask(Map.put(fields, "data", "suite 7"))
    end

    # F-452: the kept place a `retry` line gave, both fields or neither, only under a key.
    test "a taken place's fields are read together, and only under a place key" do
      fields = %{"class" => "heavy", "id" => "t", "agent" => "fix-1", "pid" => "1"}
      fields = Map.merge(fields, %{"start" => "x", "place" => "fix-1.run-42"})

      assert {:ok, %{taken: %{at: 5_000, kept: 2}}} =
               Runs.ask(Map.merge(fields, %{"at" => "5000", "kept" => "2"}))

      assert {:ok, %{taken: nil}} = Runs.ask(Map.merge(fields, %{"at" => "", "kept" => ""}))

      for more <- [
            %{"at" => "5000"},
            %{"at" => "5000", "kept" => "0"},
            %{"at" => "x", "kept" => "1"},
            %{"at" => "5000", "kept" => "1", "place" => ""}
          ] do
        assert {:refused, {:bad, :taken}} = Runs.ask(Map.merge(fields, more))
      end
    end

    # F-653: a pool run carries its place key to its job's lease; a run on a named host none.
    test "a place key is read for a run on the pool, and refused for one on a named host" do
      fields = %{"class" => "heavy", "id" => "t", "agent" => "fix-1", "pid" => "1"}
      fields = Map.merge(fields, %{"start" => "x", "place" => "fix-1.run-42"})
      fields = Map.merge(fields, %{"cmd" => ": suite", "cwd" => "/w"})

      assert {:ok, %{pool: true, place_key: "fix-1.run-42"}} =
               Runs.ask(Map.put(fields, "pool", "1"))

      assert {:refused, {:bad, :place}} = Runs.ask(Map.put(fields, "host", "box"))
    end

    # F-276: barred, the request waits in the queue and its line says why; at its deadline,
    # still barred, the refusal carries the level and the reading that set it.
    test "refused: one line with the whole reason and its time, exit 75, nothing run", ctx do
      serve(ctx,
        pressure: [source: {:level, fn -> {:ok, 4} end}, interval: 60_000],
        max_wait: @subject_deadline_wait
      )

      ran = Path.join(ctx.dir, "ran")

      assert {:ok, %{status: 75, output: out}} =
               wrapped(ctx.runs, "toolu_p", ~s(echo ran > '#{ran}'))

      assert out =~
               ~r/\Acaf-run: queued \(position 1; pressure severe: level 4 at 4\)\ncaf-run: not run: the lease was refused \(pressure severe: level 4 at 4\); try again after 20\d\d-/

      refute File.exists?(ran)
    end

    test "a kill of the running command releases its lease", ctx do
      s = serve(ctx)
      ran = Path.join(ctx.dir, "ran")
      held = ~s(echo held > '#{ran}'; exec '#{program!(:sleep)}' 60)
      run = Task.async(fn -> wrapped(ctx.runs, "toolu_k", held) end)
      {:ok, _} = read_when(ran, "held")

      {:held, %{holder: {"run", key}}} = released?(s, "toolu_k")
      [pid, _start] = String.split(key, " ", parts: 2)
      {:ok, _} = kill(pid, "-KILL")

      assert {:ok, %{released_by: "monitor"}} = await(fn -> released?(s, "toolu_k") end)
      assert {:ok, %{status: status}} = Task.await(run, scaled(20_000))
      assert status != 0
      assert run_state(ctx.runs, key) == :ended
    end

    # F-442: the sweep reads a run's holder by its pid and its start time, so a pid another
    # program has now is not taken for the holder: that holder is gone.
    test "a pid reused by another program is not taken for the holder", ctx do
      s = serve(ctx)
      ran = Path.join(ctx.dir, "ran")
      held = ~s(echo held > '#{ran}'; exec '#{program!(:sleep)}' 60)
      run = Task.async(fn -> wrapped(ctx.runs, "toolu_r", held) end)
      {:ok, _} = read_when(ran, "held")
      {:held, %{holder: {"run", key}}} = released?(s, "toolu_r")
      [pid, _start] = String.split(key, " ", parts: 2)
      reused = pid <> " Thu Jan  1 00:00:00 1970"

      assert run_state(ctx.runs, key) == :live
      assert run_state(ctx.runs, reused) == :ended

      {:ok, seats} =
        Scheduler.start_link(
          db: Path.join(ctx.dir, "seats.db"),
          host: "ws",
          resources: %{"seat" => 2},
          holders: %{"run" => &Runs.states(ctx.runs, &1)},
          interval: 50
        )

      lease = fn id, key ->
        %{id: id, class: :heavy, module: "m", units: %{"seat" => 1}, holder: {"run", key}}
      end

      {:ok, _} = Scheduler.request(seats, lease.("run:own", key))
      {:ok, _} = Scheduler.request(seats, lease.("run:reused", reused))

      assert {:ok, %{released_by: "monitor"}} = await(fn -> released?(seats, "reused") end)
      assert {:held, _} = released?(seats, "own")

      {:ok, _} = kill(pid, "-KILL")
      assert {:ok, %{released_by: "monitor"}} = await(fn -> released?(seats, "own") end)
      Task.await(run, scaled(20_000))
    end

    # F-944: one ps for all the pids that /proc does not tell, however many.
    test "many holders are told by one ps, each by its pid and its start time", ctx do
      asked = Path.join(ctx.dir, "asked")
      ps = Path.join(ctx.dir, "counted-ps")
      ran = "echo asked >> '#{asked}'\nexec '#{program!(:ps)}' \"$@\"\n"
      File.write!(ps, "#!#{program!(:sh)}\n" <> ran)
      File.chmod!(ps, 0o755)

      opts = [env: ctx.runs.env, ps: ctx.runs.ps, timeout: scaled(5_000)]
      pid = String.to_integer(System.pid())
      {:ok, start} = CodingAgentFramework.Holder.Process.started(host(), pid, opts)
      other = "Thu Jan  1 00:00:00 1970"

      {:ok, %{output: gone}} =
        Shell.run(host(), program!(:sh), ["-c", "echo $$"], timeout: scaled(5_000))

      # Another program's pid or nobody's: ended either way.
      none = ["#{String.trim(gone)} #{other}" | for(n <- 1..20, do: "#{n} #{other}")]
      keys = ["#{pid} #{start}", "#{pid} #{other}", "no key" | none]

      assert Runs.states(%{ctx.runs | proc: nil, ps: ps}, keys) ==
               Map.new(none, &{&1, :ended})
               |> Map.merge(%{
                 "#{pid} #{start}" => :live,
                 "#{pid} #{other}" => :ended,
                 "no key" => {:unknown, {:bad_key, "no key"}}
               })

      assert File.read!(asked) == "asked\n"
    end

    # F-957: ps fails for its whole list over one such pid, on macOS from 100 000 on.
    test "a pid no host gives hides no other holder, and the largest one is asked", ctx do
      opts = [env: ctx.runs.env, ps: ctx.runs.ps, timeout: scaled(5_000)]
      pid = String.to_integer(System.pid())
      {:ok, start} = CodingAgentFramework.Holder.Process.started(host(), pid, opts)
      largest = CodingAgentFramework.Holder.Process.largest_pid(:os.type())
      other = "Thu Jan  1 00:00:00 1970"
      [over, huge] = never = for n <- [largest + 1, 4_294_967_296], do: "#{n} #{other}"
      by_ps = %{ctx.runs | proc: nil}

      assert Runs.states(by_ps, ["#{pid} #{start}", "#{largest} #{other}" | never]) == %{
               "#{pid} #{start}" => :live,
               "#{largest} #{other}" => :ended,
               over => {:unknown, :ps},
               huge => {:unknown, :ps}
             }

      # Where /proc is, it tells that the pid is not there.
      told = if File.dir?("/proc/self"), do: :ended, else: {:unknown, :ps}
      assert Runs.states(%{ctx.runs | proc: "/proc"}, never) == %{over => told, huge => told}
    end

    test "a request whose pid no host of its kind gives is refused by name" do
      fields = %{"class" => "heavy", "id" => "t", "agent" => "fix-1", "start" => "x"}

      for {kind, largest} <- [{{:unix, :darwin}, 99_999}, {{:unix, :linux}, 4_194_304}] do
        assert {:ok, _} = Runs.ask(Map.put(fields, "pid", "#{largest}"), kind)
        over = Map.put(fields, "pid", "#{largest + 1}")
        assert Runs.ask(over, kind) == {:refused, {:bad, :pid}}
      end

      assert Runs.ask(Map.put(fields, "pid", "4194305")) == {:refused, {:bad, :pid}}
    end

    # F-442: on this machine /proc is read before ps, so a ps that fails, as under load, turns
    # neither a live run whose start /proc gives nor a gone pid into unknown.
    test "a failing ps hides neither a live run nor a gone one on this machine", ctx do
      s = serve(ctx)
      ran = Path.join(ctx.dir, "ran")
      held = ~s(echo held > '#{ran}'; exec '#{program!(:sleep)}' 60)
      run = Task.async(fn -> wrapped(ctx.runs, "toolu_q", held) end)
      {:ok, _} = read_when(ran, "held")
      {:held, %{holder: {"run", key}}} = released?(s, "toolu_q")
      [pid, _start] = String.split(key, " ", parts: 2)
      broken = %{ctx.runs | ps: Path.join(ctx.dir, "no-ps")}

      case :os.type() do
        {:unix, :linux} ->
          assert run_state(broken, key) == :live
          # A start /proc does not give is left to ps, which fails: unknown, never ended.
          assert run_state(broken, pid <> " Thu Jan  1 00:00:00 1970") == {:unknown, :ps}

        _ ->
          assert run_state(broken, key) == {:unknown, :ps}
      end

      # Without /proc, ps alone: its failure is unknown.
      assert run_state(%{broken | proc: nil}, key) == {:unknown, :ps}

      {:ok, _} = kill(pid, "-KILL")
      Task.await(run, scaled(20_000))

      if :os.type() == {:unix, :linux} do
        gone = fn -> if run_state(broken, key) == :ended, do: {:ok, :ended} end
        assert {:ok, :ended} = await(gone)
      end
    end

    # F-302: an unknown answer is no answer. The wrapper asks again until its bound, then
    # exits 75 and nothing ran, unless its caller set CAF_RUN_UNLEASED=1.
    test "with no Scheduler it asks again until its bound, then exits 75 and runs nothing", ctx do
      test = self()

      plug =
        {Runs.Plug,
         scheduler: fn ->
           send(test, :asked)
           nil
         end,
         units: fn _, _, _ -> {:ok, %{"slot" => 1}} end,
         secret: ctx.secret}

      server =
        start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      :ok = Runs.prepare(ctx.runs, programs(), port, ctx.secret, unanswered: 2_000)
      mark = Path.join(ctx.dir, "ran-n")

      assert {:ok, %{status: 75, output: out}} =
               wrapped(ctx.runs, "toolu_n", "touch '#{mark}'; echo ran")

      assert [end_line, "caf-run: waited " <> _] = String.split(out, "\n", trim: true)
      assert end_line == "caf-run: not run: no lease (no_scheduler); try again"
      refute File.exists?(mark)
      # It asked more than once: a restart of the app's tree inside the bound is ridden out.
      assert_received :asked
      assert_received :asked

      sh = fn cmd -> Shell.run(host(), program!(:sh), ["-c", cmd], timeout: scaled(20_000)) end
      wrapper = Runs.wrapper(ctx.runs)

      assert {:ok, %{status: 0, output: open}} =
               sh.(~s(CAF_RUN_UNLEASED=1 '#{wrapper}' heavy toolu_u fix-1 -- 'echo ran'))

      assert open == "caf-run: no lease (no_scheduler); the command runs without one\nran\n"
    end

    # The no-answer bound is by the clock (F-217): the wrapper asks once a second, so it sees
    # the bound pass at its next ask, one second and a late wake after it at most. The wakes and
    # the shells it starts are later on a loaded host.
    test "with no answer it asks again until its bound by the clock, then exits 75", ctx do
      # A listener that hangs up on every ask: an answer never comes, and no other test's
      # server can take the port.
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

      {:ok, port} = :inet.port(listener)
      spawn_link(fn -> hang_up(listener) end)
      :ok = Runs.prepare(ctx.runs, programs(), port, ctx.secret, unanswered: 2_000)

      from = System.monotonic_time(:millisecond)
      assert {:ok, %{status: 75, output: out}} = wrapped(ctx.runs, "toolu_d", "echo ran")
      waited = System.monotonic_time(:millisecond) - from

      assert [end_line, "caf-run: waited " <> _] = String.split(out, "\n", trim: true)
      assert end_line == "caf-run: not run: no lease (the framework did not answer); try again"

      assert waited in 2_000..(2_000 + scaled(1_500))
    end

    # One ask is bounded (F-218): curl's `--max-time` is the plug's `:wait` and 5 s. An intake
    # that accepts and never answers holds each ask to that bound, and the wrapper takes it as
    # no answer: it asks again while its no-answer bound lasts, then exits 75 (F-302).
    test "an ask the intake never answers ends at its bound, and counts as no answer", ctx do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

      {:ok, port} = :inet.port(listener)
      test = self()
      spawn_link(fn -> stall(listener, test, []) end)
      # A bound of 1 s and the 5 s past it: 6 s an ask.
      :ok =
        Runs.prepare(ctx.runs, programs(), port, ctx.secret,
          wait: @subject_ask_wait,
          unanswered: 1_000
        )

      from = System.monotonic_time(:millisecond)

      assert {:ok, %{status: 75, output: out}} =
               wrapped(ctx.runs, "toolu_s", "echo ran", 40_000)

      waited = System.monotonic_time(:millisecond) - from
      assert [end_line, "caf-run: waited " <> _] = String.split(out, "\n", trim: true)
      assert end_line == "caf-run: not run: no lease (the framework did not answer); try again"

      # Two asks were accepted: the first was cut at its bound and, the no-answer bound being
      # 1 s, the wrapper asked once more after a second's pause. Each bound has 3 s, scaled, of
      # slack for the late wakes of a sleep and of curl's timer under load, and 0.1 s below for
      # the few ms between a curl's start and its accept.
      assert_received {:accepted, first}
      assert_received {:accepted, second}
      refute_received {:accepted, _}
      assert (second - first) in 6_900..(7_000 + scaled(3_000))

      # No ask ran past its bound: the run is two asks, each cut at 6 s, and a pause.
      assert waited in 12_900..(13_000 + scaled(3_000))
    end

    test "the wrapper's ask bound is the plug's wait and 5 s; a bad wait is refused", ctx do
      :ok = Runs.prepare(ctx.runs, programs(), 4790, ctx.secret)
      assert File.read!(Runs.wrapper(ctx.runs)) =~ "asked='605.000'\n"

      :ok = Runs.prepare(ctx.runs, programs(), 4790, ctx.secret, wait: @subject_asked_wait)
      assert File.read!(Runs.wrapper(ctx.runs)) =~ "asked='6.500'\n"

      assert {:refused, :bad_wait} = Runs.prepare(ctx.runs, programs(), 4790, ctx.secret, wait: 0)

      assert {:refused, :bad_wait} =
               Runs.prepare(ctx.runs, programs(), 4790, ctx.secret, wait: 1.5)
    end

    test "a bound that is not a positive integer is refused", ctx do
      assert {:refused, :bad_unanswered} =
               Runs.prepare(ctx.runs, programs(), 4790, ctx.secret, unanswered: 0)
    end
  end

  defp hang_up(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, conn} ->
        :gen_tcp.close(conn)
        hang_up(listener)

      {:error, _} ->
        :ok
    end
  end

  describe "the folder a run no agent asks for is placed by (F-307)" do
    # A checkout and a worktrees directory on the real filesystem, each a git work tree root.
    setup do
      dir = test_dir()
      checkout = Path.join(dir, "checkout")
      worktrees = Path.join(dir, "worktrees")
      tree = Path.join([worktrees, "app", "fix-2"])
      for d <- [checkout, tree], do: git_dir!(d)
      known = Runs.known(%{checkout => "app"}, worktrees, ["app"])
      {:ok, dir: dir, checkout: checkout, tree: tree, known: known}
    end

    test "a plain subfolder of the checkout is still +checkout", c do
      lib = Path.join(c.checkout, "lib/deep")
      File.mkdir_p!(lib)

      assert {:ok, %{project: "app", name: "+checkout", worktree: c.checkout}} ==
               Runs.folder(c.known, lib)

      assert {:ok, %{name: "fix-2", worktree: tree}} =
               Runs.folder(c.known, Path.join(c.tree, "."))

      assert tree == c.tree
    end

    test "a worktree nested in the checkout or in a worktree is its own folder (F-460)", c do
      nested = Path.join(c.checkout, ".claude/worktrees/agent-1")
      vendor = Path.join(c.tree, "vendor")
      File.mkdir_p!(Path.join(nested, "lib"))
      git_dir!(Path.join(vendor, "lib"))
      File.write!(Path.join(nested, ".git"), "gitdir: #{c.checkout}/.git/worktrees/agent-1\n")

      # The git top level of each, as `git rev-parse --show-toplevel` names it, never the
      # checkout or worktree that holds it.
      own = %{project: "app", name: "+checkout+.claude+worktrees+agent-1", worktree: nested}

      for cwd <- [nested, Path.join(nested, "lib")],
          do: assert({:ok, own} == Runs.folder(c.known, cwd))

      inner = Path.join(vendor, "lib")

      assert {:ok, %{project: "app", name: "fix-2+vendor+lib", worktree: inner}} ==
               Runs.folder(c.known, inner)

      # The folders above the nested ones are still the copies they are in.
      assert {:ok, %{name: "+checkout"}} = Runs.folder(c.known, Path.join(c.checkout, ".claude"))
      assert {:ok, %{name: "fix-2"}} = Runs.folder(c.known, vendor)
    end

    test "a nested worktree whose folders hold a + is refused, so no two share a name", c do
      # `a+b/c` and `a/b+c` would both be named `+checkout+a+b+c`.
      for nested <- ["a+b/c", "a/b+c"] do
        dir = Path.join(c.checkout, nested)
        git_dir!(dir)
        assert {:refused, :no_worktree} == Runs.folder(c.known, dir)
      end
    end

    test "a nested worktree reached through a symlink in the checkout is its own folder", c do
      nested = Path.join(c.checkout, ".claude/worktrees/w1")
      git_dir!(nested)
      File.ln_s!(".claude/worktrees", Path.join(c.checkout, "wt"))

      written = Path.join(c.checkout, "wt/w1")

      assert {:ok, %{name: "+checkout+wt+w1", worktree: ^written}} =
               Runs.folder(c.known, written)

      # One whose top level leads outside the root is refused.
      outside = Path.join(c.dir, "elsewhere")
      git_dir!(outside)
      File.ln_s!(outside, Path.join(c.checkout, "away"))
      assert {:refused, :no_worktree} == Runs.folder(c.known, Path.join(c.checkout, "away"))
    end

    test "a root reached through a symlink accepts the physical cwd", c do
      link = Path.join(c.dir, "link")
      File.ln_s!(c.dir, link)
      checkouts = %{Path.join(link, "checkout") => "app"}
      known = Runs.known(checkouts, Path.join(link, "worktrees"), ["app"])
      File.mkdir_p!(Path.join(c.checkout, "lib"))

      # The physical cwd is placed in the root's resolved form, the one it is under.
      assert {:ok, %{project: "app", name: "+checkout", worktree: c.checkout}} ==
               Runs.folder(known, Path.join(c.checkout, "lib"))

      # As written it matches too, in the form written.
      written = Path.join([link, "worktrees", "app", "fix-2"])
      assert {:ok, %{worktree: ^written}} = Runs.folder(known, written)
      assert {:ok, %{worktree: tree}} = Runs.folder(known, c.tree)
      assert tree == c.tree
    end

    test "a symlink inside the cwd that points outside its root is refused", c do
      outside = Path.join(c.dir, "outside")
      File.mkdir_p!(Path.join(outside, "deep"))
      File.ln_s!(outside, Path.join(c.checkout, "out"))
      File.ln_s!(outside, Path.join(c.tree, "out"))
      File.ln_s!(Path.join(c.checkout, "lib"), Path.join(c.checkout, "in"))
      File.mkdir_p!(Path.join(c.checkout, "lib"))

      for cwd <-
            [Path.join(c.checkout, "out"), Path.join(c.checkout, "out/deep")] ++
              [Path.join(c.tree, "out")] do
        assert {:refused, :no_worktree} == Runs.folder(c.known, cwd)
      end

      # One that stays inside is followed, and a folder outside that leads in is not matched.
      assert {:ok, %{name: "+checkout"}} = Runs.folder(c.known, Path.join(c.checkout, "in"))
      File.ln_s!(c.checkout, Path.join(outside, "back"))
      assert {:refused, :no_worktree} == Runs.folder(c.known, Path.join(outside, "back"))
    end

    test "a symlink cannot place a run of a nested worktree in the checkout's copy", c do
      # `<checkout>/s` leads into the nested tree w1. As written, no `.git` is on the way to
      # `s`, but its physical folder is in w1, so the checkout's copy is the wrong tree.
      nested = Path.join(c.checkout, ".claude/worktrees/w1")
      git_dir!(nested)
      File.mkdir_p!(Path.join(nested, "lib"))
      File.ln_s!(Path.join(nested, "lib"), Path.join(c.checkout, "s"))

      assert {:refused, :no_worktree} == Runs.folder(c.known, Path.join(c.checkout, "s"))

      # The same folder as the kernel reaches it is w1's own copy.
      assert {:ok, %{name: "+checkout+.claude+worktrees+w1"}} =
               Runs.folder(c.known, Path.join(nested, "lib"))
    end

    test "a .git that is not a repository is passed over, as git passes it over", c do
      # A `.git` folder with no HEAD, and a `.git` file that names no gitdir.
      fake_dir = Path.join(c.checkout, "fixtures/dir")
      fake_file = Path.join(c.checkout, "fixtures/file")
      File.mkdir_p!(Path.join(fake_dir, ".git/objects"))
      File.mkdir_p!(fake_file)
      File.write!(Path.join(fake_file, ".git"), "not a repository\n")

      for cwd <- [fake_dir, fake_file] do
        assert {:ok, %{project: "app", name: "+checkout", worktree: c.checkout}} ==
                 Runs.folder(c.known, cwd)
      end

      # Below a fake one, a real nested worktree is still found.
      inner = Path.join(fake_dir, "inner")
      File.mkdir_p!(inner)
      File.write!(Path.join(inner, ".git"), "gitdir: #{c.checkout}/.git/worktrees/inner\n")

      assert {:ok, %{name: "+checkout+fixtures+dir+inner", worktree: ^inner}} =
               Runs.folder(c.known, inner)
    end

    test "a nested copy's name past 250 bytes is refused by name", c do
      # `+checkout+` and a folder of 240 bytes is 250, the most; one byte more is refused.
      fits = Path.join(c.checkout, String.duplicate("a", 240))
      long = Path.join(c.checkout, String.duplicate("b", 241))
      for d <- [fits, long], do: git_dir!(d)

      assert {:ok, %{name: name}} = Runs.folder(c.known, fits)
      assert byte_size(name) == 250

      name = "+checkout+" <> String.duplicate("b", 241)
      assert {:refused, {:name_too_long, ^name}} = Runs.folder(c.known, long)
    end
  end

  # A git directory as git reads one: a `.git` folder that holds `HEAD`.
  defp git_dir!(dir) do
    File.mkdir_p!(Path.join(dir, ".git"))
    File.write!(Path.join(dir, ".git/HEAD"), "ref: refs/heads/main\n")
  end

  # A stand-in intake that accepts each connection, tells the test when, and never answers or
  # closes it: the sockets stay open with this process.
  defp stall(listener, test, held) do
    case :gen_tcp.accept(listener) do
      {:ok, conn} ->
        send(test, {:accepted, System.monotonic_time(:millisecond)})
        stall(listener, test, [conn | held])

      {:error, _} ->
        :ok
    end
  end

  test "the endpoint refuses a wrong secret and a request out of shape" do
    secret = runs_secret()

    opts =
      Runs.Plug.init(
        scheduler: fn -> nil end,
        units: fn _, _, _ -> {:ok, %{}} end,
        secret: secret
      )

    post = fn body, secret ->
      Plug.Test.conn(:post, "/runs", body)
      |> Plug.Conn.put_req_header("x-caf-secret", secret)
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> Runs.Plug.call(opts)
    end

    assert post.("class=heavy", "wrong").status == 401
    assert %{status: 200, resp_body: "refused bad_class -\n"} = post.("class=main", secret)
  end

  defp run_state(runs, key), do: runs |> Runs.states([key]) |> Map.fetch!(key)

  defp await(fun), do: CodingAgentFramework.TestHost.await(fun, scaled(10_000))
end
