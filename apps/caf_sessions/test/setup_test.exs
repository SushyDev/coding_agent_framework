defmodule CodingAgentFramework.Sessions.SetupTest do
  # Each test is named for the rule of HostSeat.tla that it checks. The commands are real programs, each
  # in its test's own folder.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Holder.Process, as: Held
  alias CodingAgentFramework.Sessions.Setup

  setup do
    dir = test_dir()
    %{dir: dir, sh: program!(:sh), env: %{"PATH" => Path.dirname(program!(:sleep))}}
  end

  # A command of `sh`, whose folder is the worktree.
  defp sh(ctx, script), do: [ctx.sh, "-c", script]

  defp run(ctx, commands, opts \\ []) do
    me = self()

    given = [
      until: System.monotonic_time(:millisecond) + scaled(20_000),
      keep: fn group ->
        send(me, {:kept, group})
        :ok
      end,
      stop?: fn -> false end,
      reaper: nil,
      grace: 300
    ]

    {programs, opts} = Keyword.pop(opts, :programs, programs())
    Setup.run(programs, %{setup: commands, env: ctx.env}, ctx.dir, Keyword.merge(given, opts))
  end

  defp kept do
    assert_received {:kept, {_pid, _start} = group}
    group
  end

  defp soon(ms), do: System.monotonic_time(:millisecond) + ms
  defp read(ctx, file), do: File.read!(Path.join(ctx.dir, file))

  # A zombie that `kill` finds can be reaped before `ps` lists it, which reads as unknown: asked again.
  # A process that still runs answers at once.
  defp gone?(group) do
    read = fn ->
      with {:unknown, _} = other <- Held.left(programs(), [group], timeout: scaled(10_000)),
           do: {:not_yet, other}
    end

    {:ok, left} = await(read)
    left == []
  end

  test "the commands run in turn, in the worktree, and see the project's variables alone", ctx do
    System.put_env("CAF_SETUP_TEST", "the node's own")
    on_exit(fn -> System.delete_env("CAF_SETUP_TEST") end)
    ctx = put_in(ctx.env["COLOR"], "blue")
    commands = [sh(ctx, "echo one > log"), [program!(:env)] ++ sh(ctx, "export -p > seen")]
    assert run(ctx, commands ++ [sh(ctx, "echo three >> log")]) == :ok
    assert read(ctx, "log") == "one\nthree\n"

    names =
      for [_, name] <- Regex.scan(~r/^(?:export|declare -x) (\w+)/m, read(ctx, "seen")), do: name

    assert Enum.sort(names -- ~w(PWD OLDPWD SHLVL _)) == ["COLOR", "PATH"]
  end

  test "a group is kept before its command runs, and one that can't be kept runs nothing", ctx do
    log = Path.join(ctx.dir, "log")
    me = self()

    keep = fn group ->
      send(me, {:ran?, group, File.exists?(log)})
      if group, do: :busy, else: :ok
    end

    assert {:unknown, {:setup_not_kept, :busy}} = run(ctx, [sh(ctx, "echo x > log")], keep: keep)
    assert_received {:ran?, {pid, _start} = group, false}
    assert is_integer(pid)
    assert gone?(group)
    refute File.exists?(log)
  end

  # F-1028: this process does not trap exits, and the shell is dead when its line is written.
  test "rule 12: a shell that is gone before its command began ran nothing, and a second try works",
       ctx do
    me = self()

    keep = fn group ->
      send(me, {:kept, group})

      with {pid, _start} <- group do
        kill(pid, "-KILL")
        {:ok, :gone} = await(fn -> if alive?(pid), do: :alive, else: {:ok, :gone} end)
      end

      :ok
    end

    commands = [sh(ctx, "echo x >> log")]
    assert {:unknown, {:setup_not_begun, text}} = run(ctx, commands, keep: keep)
    assert text =~ "echo x"
    refute File.exists?(Path.join(ctx.dir, "log"))
    assert gone?(kept())
    assert_received {:kept, nil}
    refute_received _

    assert run(ctx, commands) == :ok
    assert read(ctx, "log") == "x\n"
  end

  test "a caller that dies once the group is kept leaves nothing that ran", ctx do
    me = self()

    keep = fn group ->
      send(me, {:kept, group})
      Process.exit(self(), :kill)
    end

    {_pid, ref} = spawn_monitor(fn -> run(ctx, [sh(ctx, "echo x > log")], keep: keep) end)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, scaled(20_000)
    group = kept()
    {:ok, _} = await(fn -> if gone?(group), do: {:ok, :gone}, else: {:not_yet, :lives} end)
    refute File.exists?(Path.join(ctx.dir, "log"))
  end

  test "a command that fails is refused with the end of what it printed, and ends the setup",
       ctx do
    lines =
      ~S|i=0; while [ $i -lt 900 ]; do echo "line $i"; i=$((i+1)); done; printf '\377'; exit 3|

    fails = sh(ctx, lines)
    assert {:refused, {:setup, text, 3, out}} = run(ctx, [fails, sh(ctx, "echo x > log")])
    assert text =~ "line $i"
    assert byte_size(out) < 2_010 and out =~ "line 899" and String.valid?(out)
    refute File.exists?(Path.join(ctx.dir, "log"))
    assert gone?(kept())
    assert_received {:kept, nil}
  end

  test "rule 11: a command past its time is ended, also when it ignores TERM", ctx do
    slow = sh(ctx, "trap '' TERM; sleep 180")
    # A loaded host may use most of this before the command begins.
    assert {:refused, {:setup, _, :timeout, ""}} = run(ctx, [slow], until: soon(scaled(4_000)))

    assert gone?(kept())
    assert {:refused, {:setup, _, :timeout, ""}} = run(ctx, [slow], until: soon(0))
  end

  test "rule 10: what a command left in the background is ended before the next one", ctx do
    leaves = sh(ctx, "(trap '' TERM; sleep 180) >/dev/null 2>&1 & echo ok > log")
    assert run(ctx, [leaves]) == :ok
    assert read(ctx, "log") == "ok\n"
    assert gone?(kept())
  end

  test "rule 10: an end stops the setup, and any other news does not", ctx do
    {:ok, answers} = Agent.start_link(fn -> [false, false, true] end)
    stop? = fn -> Agent.get_and_update(answers, fn [a | rest] -> {a, rest} end) end
    for _ <- 1..2, do: send(self(), :look)
    commands = [sh(ctx, "sleep 180"), sh(ctx, "echo x > log")]
    assert run(ctx, commands, stop?: stop?) == {:refused, :given_up}
    assert gone?(kept())
    refute File.exists?(Path.join(ctx.dir, "log"))
    assert run(ctx, commands, stop?: fn -> true end) == {:refused, :given_up}
  end

  test "rule 11: a group that can't be read is unknown, never gone and never signaled", ctx do
    # `ps` answers until the command has begun.
    path = Path.join(ctx.dir, "ps")

    File.write!(
      path,
      ~s(#!#{ctx.sh}\n[ -e "#{ctx.dir}/up" ] && exit 9\nexec "#{program!(:ps)}" "$@"\n)
    )

    File.chmod!(path, 0o755)
    blind = %{programs() | paths: Map.put(programs().paths, :ps, path)}
    leaves = sh(ctx, "sleep 180 >/dev/null 2>&1 & : > up")
    assert {:unknown, {:setup_left, _}} = run(ctx, [leaves], programs: blind)
    group = kept()
    refute_received {:kept, nil}
    refute gone?(group)

    # Asked again with a `ps` that answers, it ends it.
    assert Setup.end_group(programs(), group, grace: 300) == :ok
    assert gone?(group)
  end

  # F-1042: the kernel finds a group that `ps` lists no more a moment later.
  test "rule 11: a group that can't be read once is read again", ctx do
    path = Path.join(ctx.dir, "ps")

    File.write!(path, """
    #!#{ctx.sh}
    [ -e "#{ctx.dir}/up" ] && [ ! -e "#{ctx.dir}/once" ] && { : > "#{ctx.dir}/once"; exit 0; }
    exec "#{program!(:ps)}" "$@"
    """)

    File.chmod!(path, 0o755)
    once = %{programs() | paths: Map.put(programs().paths, :ps, path)}
    leaves = sh(ctx, "sleep 180 >/dev/null 2>&1 & : > up")
    assert run(ctx, [leaves], programs: once, grace: scaled(5_000)) == :ok
    assert File.exists?(Path.join(ctx.dir, "once"))
  end

  test "rule 11: a group that lives after KILL is told with its processes", ctx do
    # This host's `kill` reaches nothing, as for a process that can't die.
    deaf = put_in(programs().host.kill, program!(true))
    leaves = sh(ctx, "sleep 180 >/dev/null 2>&1 &")

    assert {:unknown, {:setup_left, [%{pid: _, name: _} | _]}} =
             run(ctx, [leaves], programs: deaf)

    assert Setup.end_group(programs(), kept(), grace: 300) == :ok
  end

  test "a number that another program has now is never signaled", ctx do
    {:ok, started} = CodingAgentFramework.Shell.start(host(), ctx.sh, ["-c", "read x"], [])
    # The same number, begun at another time.
    assert Setup.end_group(programs(), {started.pgid, "Sat Nov 7 09:00:00 2026"}, grace: 300) ==
             :ok

    refute_received {_, {:exit_status, _}}
    Port.command(started.port, "\n")
    assert {:ok, %{status: 0}} = CodingAgentFramework.Shell.finish(started, scaled(5_000), :kill)
  end
end
