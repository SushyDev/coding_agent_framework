defmodule CodingAgentFramework.ShellTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Host, InputGate, Programs, Shell}

  @subject_cut 100

  doctest Shell
  doctest Host
  doctest Programs

  test "a program's status and output come back, a non-zero exit included" do
    assert {:ok, %{status: 0, output: "a b\n"}} =
             Shell.run(host(), program!(:echo), ["a b"], timeout: scaled(5_000))

    assert {:ok, %{status: 3, output: "err\n"}} =
             Shell.run(host(), program!(:sh), ["-c", "echo err >&2; exit 3"],
               timeout: scaled(5_000)
             )
  end

  # F-279: a paste's text reaches tmux by stdin. The stdin stays open, so the reader is told
  # the length; past the bound nothing runs.
  test "input goes to the program's stdin, and input past the bound runs nothing" do
    text = "it's\nline two\n" <> String.duplicate("é", 4_000)

    assert {:ok, %{status: 0, output: ^text}} =
             Shell.run(host(), program!(:head), ["-c", "#{byte_size(text)}"],
               timeout: scaled(5_000),
               input: text
             )

    long = String.duplicate("x", Shell.input_max() + 1)

    assert {:refused, {:input, :too_long}} =
             Shell.run(host(), program!(:head), ["-c", "1"], timeout: scaled(5_000), input: long)
  end

  # F-1023: the write to an input nobody reads any more fails, and with it the port.
  describe "input the program leaves unread" do
    # What `run/4` answers a caller of its own, and what is left in that caller's mailbox. The
    # write waits for `wait`.
    defp fed(script, args, wait, trap) do
      call = fn ->
        Process.flag(:trap_exit, trap)
        opts = [timeout: scaled(5_000), input: "the input\n", reaper: {:via, InputGate, wait}]
        answer = Shell.run(host(), program!(:sh), ["-c", script | args], opts)
        exit({:answered, answer, Process.info(self(), :messages)})
      end

      {pid, ref} = spawn_monitor(call)
      assert_receive {:DOWN, ^ref, :process, ^pid, why}, scaled(10_000)
      why
    end

    # The program closes its input and lives on, so the end of its group is seen too.
    test "is told to a caller that lives on, and leaves it no message and no program" do
      for trap <- [false, true] do
        pidfile = Path.join(test_dir(), "pid-#{trap}")
        script = ~s(echo no way in; exec <&-; echo $$ > "$0"; exec "$1" 60)

        closed = fn ->
          with {:ok, <<_, _::binary>> = pid} <- File.read(pidfile),
               {:messages, [_ | _]} <- Process.info(self(), :messages),
               do: {:ok, pid}
        end

        wait = fn -> {:ok, _} = await(closed) end

        log =
          capture_log(fn ->
            assert fed(script, [pidfile, program!(:sleep)], wait, trap) ==
                     {:answered, {:unknown, :input_left}, {:messages, []}}
          end)

        # Why it read nothing, and never what it did not read.
        assert log =~ ~S(left its input unread; it had printed "no way in\n")
        refute log =~ "the input"
        pid = pidfile |> File.read!() |> String.trim()
        gone = fn -> if alive?(pid), do: :alive, else: {:ok, :gone} end
        assert {:ok, :gone} = await(gone)
      end
    end

    test "does not hide a status that came before the write" do
      wait = fn ->
        ended = fn ->
          {:links, links} = Process.info(self(), :links)
          if links == [], do: {:ok, :ended}, else: {:not_yet, links}
        end

        {:ok, :ended} = await(ended)
      end

      assert fed("echo up; exit 3", [], wait, false) ==
               {:answered, {:ok, %{status: 3, output: "up\n"}}, {:messages, []}}
    end
  end

  test "input leaves the caller no message of the port, by an exit or a timeout" do
    Process.flag(:trap_exit, true)
    script = ["-c", "read a; echo $a; exit 3"]

    assert {:ok, %{status: 3, output: "go\n"}} =
             Shell.run(host(), program!(:sh), script, timeout: scaled(5_000), input: "go\n")

    refute_received _

    # Without the flag: at a timeout the ports of the two `kill` runs leave their exits.
    Process.flag(:trap_exit, false)

    assert {:unknown, {:timeout, @subject_cut}} =
             Shell.run(host(), program!(:cat), [], timeout: @subject_cut, input: "go\n")

    refute_received _
  end

  # The port is the caller's again after the write: it closes with the caller, and `cat` ends.
  test "a program given input meets the end of it when its caller is killed" do
    dir = test_dir()
    script = ~s(read a; : > "$0/read"; "$1" > "$0/rest"; : > "$0/ended")
    args = ["-c", script, dir, program!(:cat)]
    opts = [timeout: scaled(30_000), input: "go\n"]
    caller = spawn(fn -> Shell.run(host(), program!(:sh), args, opts) end)
    assert {:ok, _} = await(fn -> File.read(Path.join(dir, "read")) end)

    linked = fn ->
      {:links, links} = Process.info(caller, :links)
      if links == [], do: {:not_yet, links}, else: {:ok, :linked}
    end

    assert {:ok, :linked} = await(linked)
    refute File.exists?(Path.join(dir, "ended"))
    Process.exit(caller, :kill)
    assert {:ok, _} = await(fn -> File.read(Path.join(dir, "ended")) end)
  end

  # F-1064: the pipe is full at the write, so the port queues the input until the program reads.
  describe "input the pipe has no room for" do
    # A run whose program waits for the file `go` and then runs `script`. Before its own write,
    # the caller fills the pipe, whose size differs by host. It does so once the program is up: the
    # VM's own words to start it come by the same pipe, and must be read by then. The port has
    # less queued than what makes it busy, so that write does not wait. The caller ends with the
    # answer and its mailbox.
    defp queued(dir, script) do
      fill = fn ->
        {:links, [port]} = Process.info(self(), :links)
        {:ok, _} = await(fn -> File.read(Path.join(dir, "up")) end)
        :ok = fill(port)
        File.write!(Path.join(dir, "filled"), "")
      end

      script = ~s(: > "$0/up"; #{shell_until_file("$0/go")}; ) <> script
      args = ["-c", script, dir, program!(:cat)]
      opts = [timeout: scaled(30_000), input: "go\n", reaper: {:via, InputGate, fill}]

      caller =
        spawn(fn ->
          answer = Shell.run(host(), program!(:sh), args, opts)
          exit({:answered, answer, Process.info(self(), :messages)})
        end)

      ref = Process.monitor(caller)
      assert {:ok, _} = await(fn -> File.read(Path.join(dir, "filled")) end)
      {caller, ref}
    end

    defp fill(port) do
      Port.command(port, String.duplicate("x", 4_096))
      if Port.info(port, :queue_size) == {:queue_size, 0}, do: fill(port), else: :ok
    end

    defp links(caller, wanted) do
      check = fn ->
        {:links, links} = Process.info(caller, :links)
        if length(links) == wanted, do: {:ok, links}, else: {:not_yet, links}
      end

      assert {:ok, _} = await(check)
    end

    test "still ends the program with its caller, once it is read" do
      dir = test_dir()
      script = ~s(read a; : > "$0/read"; "$1" > "$0/rest"; : > "$0/ended")
      {caller, _ref} = queued(dir, script)
      links(caller, 0)
      File.write!(Path.join(dir, "go"), "")
      assert {:ok, _} = await(fn -> File.read(Path.join(dir, "read")) end)
      links(caller, 1)
      refute File.exists?(Path.join(dir, "ended"))
      Process.exit(caller, :kill)
      assert {:ok, _} = await(fn -> File.read(Path.join(dir, "ended")) end)
    end

    test "does not end the caller when the program never reads it" do
      dir = test_dir()

      {why, _log} =
        with_log(fn ->
          {caller, ref} = queued(dir, "exit 3")
          links(caller, 0)
          File.write!(Path.join(dir, "go"), "")
          assert_receive {:DOWN, ^ref, :process, ^caller, why}, scaled(10_000)
          why
        end)

      # The port tells the status or the failed write, whichever it sees first (F-930).
      assert {:answered, answer, {:messages, []}} = why
      assert answer in [{:ok, %{status: 3, output: ""}}, {:unknown, :input_left}]
    end
  end

  test "nothing runs from a relative path or a missing one" do
    assert {:refused, {:not_absolute, "echo"}} =
             Shell.run(host(), "echo", [], timeout: scaled(5_000))

    assert {:refused, {:cannot_start, "/nonexistent/x", _}} =
             Shell.run(host(), "/nonexistent/x", [], timeout: scaled(5_000))
  end

  test "a program past its timeout is killed and its outcome is unknown" do
    pidfile = Path.join(test_dir(), "pid")
    script = ~s(echo $$ > "$0"; exec #{program!(:cat)})
    # The program writes its pid within it, also on a loaded host.
    ms = scaled(300)

    assert {:unknown, {:timeout, ^ms}} =
             Shell.run(host(), program!(:sh), ["-c", script, pidfile], timeout: ms)

    {:ok, pid} = File.read(pidfile)

    assert {:ok, :gone} =
             await(fn -> if alive?(String.trim(pid)), do: :alive, else: {:ok, :gone} end)
  end

  # F-330: a program that lives beside its caller, ended by its own exit or by the caller.
  test "a started program's exit and output come to finish; one past the wait is killed" do
    sh = program!(:sh)
    {:ok, started} = Shell.start(host(), sh, ["-c", "echo up"], [])
    assert {:ok, %{status: 0, output: "up\n"}} = Shell.finish(started, 5_000, :kill)

    pidfile = Path.join(test_dir(), "pid")
    script = ~s(echo $$ > "$0"; exec #{program!(:cat)})
    {:ok, started} = Shell.start(host(), sh, ["-c", script, pidfile], [])
    assert {:ok, :killed} = Shell.finish(started, scaled(300), :kill)
    {:ok, pid} = File.read(pidfile)

    assert {:ok, :gone} =
             await(fn -> if alive?(String.trim(pid)), do: :alive, else: {:ok, :gone} end)

    assert {:refused, {:not_ssh, "test"}} = Shell.start(host(), sh, ["-c", "true"], ssh: ["-N"])
  end

  # F-891, new-18: with input still queued, the port never tells the status.
  test "a started program's end is told, also when it left input unread" do
    Process.flag(:trap_exit, true)
    script = ["-c", "read go; exit 3"]
    {:ok, %{port: port} = started} = Shell.start(host(), program!(:sh), script, [])
    Port.command(port, "go\n")
    assert_receive {^port, {:exit_status, _}} = message, scaled(5_000)
    assert {:exited, 3} = Shell.ended(started, message)

    {:ok, %{port: port} = started} = Shell.start(host(), program!(:sh), script, [])
    # More than a pipe holds, in one write, so the port still has some of it when `sh` ends.
    Port.command(port, ["go\n", String.duplicate("x", 1_048_576)])

    # The first end counts. Most often the write fails first, and the status never comes. Under
    # load, the port can read the status and `sh`'s closed output before it retries the write:
    # then the status comes first and the failed write's exit after it (F-930).
    first =
      receive do
        {^port, {:exit_status, _}} = message -> message
        {:EXIT, ^port, _} = message -> message
      after
        scaled(5_000) -> flunk("the port never told the end of sh")
      end

    assert Shell.ended(started, first) in [{:exited, 3}, {:exited, :input_left}]

    # The port's own exit is the last message it sends, and it follows a status. Past it, a
    # second end of either kind would be told twice.
    if match?({_, {:exit_status, _}}, first), do: assert_receive({:EXIT, ^port, _}, scaled(5_000))
    refute_received {^port, {:exit_status, _}}
    refute_received {:EXIT, ^port, _}
    assert :no = Shell.ended(started, {:EXIT, self(), :normal})
  end

  # F-1028: the owner does not trap exits, so a failed write must not reach it by the link.
  test "a line told to a started program is read, or surely was not" do
    sh = program!(:sh)
    {:ok, started} = Shell.start(host(), sh, ["-c", "read go; echo $go; exit 3"], [])
    assert Shell.tell(started, "go\n") == :ok

    assert {:ok, %{status: 3, output: "go\n"}} = Shell.finish(started, scaled(5_000), :kill)

    # It closed its input and lives on: the write fails.
    script = "exec <&-; echo closed; exec \"$0\" 60"
    {:ok, started} = Shell.start(host(), sh, ["-c", script, program!(:sleep)], [])
    port = started.port
    assert_receive {^port, {:data, "closed\n"}}, scaled(5_000)
    assert Shell.tell(started, "go\n") == {:refused, :input_left}
    assert alive?(started.pgid)
    kill(started.pgid)

    # It ended, and its port is closed: there is no write.
    {:ok, started} = Shell.start(host(), sh, ["-c", "exit 3"], [])
    ended = fn -> if Port.info(started.port), do: {:not_yet, :open}, else: {:ok, :closed} end
    assert {:ok, :closed} = await(ended)
    assert Shell.tell(started, "go\n") == {:refused, :input_left}
    refute_received _
  end

  test "on this machine a program runs as given; over ssh every word is quoted, in a UTF-8 locale" do
    assert {:ok, {"/run/x", ["a;b"]}} = Shell.command(host(), "/run/x", ["a;b"])
    box = Host.ssh("box", "/run/bin/ssh", "agent@box", program!(:kill))

    assert {:ok, {"/run/bin/ssh", ["-o", "BatchMode=yes", "--", "agent@box", remote]}} =
             Shell.command(box, "/run/x", ["a;b", "$HOME", "K=v w"])

    # F-332: a command over ssh starts in the host's locale, C.UTF-8 unless the host names one.
    assert remote == "LC_ALL='C.UTF-8' LANG='C.UTF-8' '/run/x' 'a;b' '$HOME' 'K=v w'"

    mac = Host.ssh("mac", "/run/bin/ssh", "mac", program!(:kill), locale: "en_US.UTF-8")
    assert {:ok, {_, [_, _, _, _, line]}} = Shell.command(mac, "/run/x", [])
    assert line == "LC_ALL='en_US.UTF-8' LANG='en_US.UTF-8' '/run/x'"
    assert_raise MatchError, fn -> Host.ssh("mac", "/run/bin/ssh", "mac", "/k", locale: "a b") end

    # F-155: the home's ssh config and known hosts go before the destination.
    home = ["-F", "/caf/ssh/config", "-o", "UserKnownHostsFile=/caf/ssh/known_hosts"]
    box = Host.ssh("box", "/run/bin/ssh", "agent@box", program!(:kill), options: home)
    assert {:ok, {"/run/bin/ssh", args}} = Shell.command(box, "/run/x", [])

    assert args ==
             home ++
               [
                 "-o",
                 "BatchMode=yes",
                 "--",
                 "agent@box",
                 "LC_ALL='C.UTF-8' LANG='C.UTF-8' '/run/x'"
               ]
  end

  test "programs are found as absolute paths by the host's shell" do
    assert {:ok, programs} = Programs.find(host(), [:tmux, :dtach])
    assert {:ok, "/" <> _} = Programs.fetch(programs, :tmux)
    assert {:refused, {:unknown_names, [:vim]}} = Programs.find(host(), [:tmux, :vim])
    assert {:refused, {:bad_paths, %{tmux: "tmux"}}} = Programs.new(host(), %{tmux: "tmux"})

    # F-155: the host's operating system, which bounds a launch's argument, read beside the
    # paths by `uname -s`, and a local host's given paths take this VM's own.
    assert Programs.os(programs) == Programs.local_os()
    assert Programs.local_os() in [:darwin, :linux]
    assert {:ok, given} = Programs.new(host(), %{})
    assert Programs.os(given) == Programs.local_os()
    assert {:ok, linux} = Programs.new(host(), %{}, os: :linux)
    assert Programs.os(linux) == :linux
  end

  # F-336: the os is read from its own line, wherever it comes. This host's ssh prints a banner
  # line before the command's output, as a login message can.
  test "the os is read from its own line when another line comes first" do
    dir = test_dir()
    ssh = Path.join(dir, "ssh")

    File.write!(ssh, """
    #!#{program!(:sh)}
    while :; do case $1 in -o) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    echo 'welcome to the host'
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh, 0o755)
    box = Host.ssh("box", ssh, "box", program!(:kill))

    assert {:ok, programs} = Programs.find(box, [:tmux])
    assert Programs.os(programs) == Programs.local_os()
    assert {:ok, "/" <> _} = Programs.fetch(programs, :tmux)
  end
end
