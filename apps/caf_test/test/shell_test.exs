defmodule CodingAgentFramework.ShellTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Host, Programs, Shell}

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
