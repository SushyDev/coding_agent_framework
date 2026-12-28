defmodule CodingAgentFramework.TestSshd do
  @moduledoc """
  A real sshd of the calling test's own, on `127.0.0.1` and a free port, run as this user with
  its own host key, its own authorized key and no config but its own (F-330). A stand-in ssh
  runs a command but cannot carry an `-R` forward; this one does. It logs in only this user,
  so its "remote host" is this machine reached over a real ssh connection. Its host's destination
  names this user, as an entry that names its own user does, so a `pool: true` entry is not
  reached as `caf` (F-380).

  The sshd runs under coreutils' `timeout` (`:bound`, in seconds), so a test VM that dies leaves it
  for at most that long. By default that is 600 s, or `TestHost.stand_in_idle/0` when it is longer:
  on a loaded host a test may wait past 600 s, and its host must still be there.
  `stop/1`, which `start/1` registers with `on_exit`, ends it
  at once by the pid it started.

      sshd = TestSshd.start(dir)
      host = sshd.host  # a Host.ssh/5 whose ssh options name this sshd's port, key and known hosts
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias CodingAgentFramework.{Host, TestHost}

  @doc """
  Starts the sshd in `dir` (made if needed), waits until it accepts a login, and answers
  `%{host: host, port: port, pid: os_pid}`. `name` is the host's name (`"box"` by default).
  """
  def start(dir, opts \\ []) do
    File.mkdir_p!(dir)
    bin = Path.dirname(Path.expand(TestHost.physical!(TestHost.program!(:ssh))))
    keygen = TestHost.program!(:ssh_keygen)

    for k <- ~w(hk ck),
        do: {_, 0} = System.cmd(keygen, ~w(-q -t ed25519 -N) ++ ["", "-f", Path.join(dir, k)])

    File.cp!(Path.join(dir, "ck.pub"), Path.join(dir, "ak"))
    port = TestHost.free_port()

    File.write!(Path.join(dir, "sshd_config"), """
    Port #{port}
    ListenAddress 127.0.0.1
    HostKey #{dir}/hk
    AuthorizedKeysFile #{dir}/ak
    PidFile #{dir}/sshd.pid
    StrictModes no
    UsePAM no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    """)

    timeout = Path.join(Path.dirname(TestHost.physical!(TestHost.program!(:sleep))), "timeout")
    bound = Integer.to_string(Keyword.get(opts, :bound, max(600, TestHost.stand_in_idle())))
    args = [bound, Path.join(bin, "sshd"), "-D", "-e", "-f", Path.join(dir, "sshd_config")]
    log = Path.join(dir, "sshd.log")

    # The sshd's output goes to its log, not to this port, so nothing it prints waits on a pipe.
    sh = TestHost.program!(:sh)
    exe = ~S(exec "$@" >"$0" 2>&1 </dev/null)

    os_port =
      Port.open({:spawn_executable, sh}, [
        :binary,
        :exit_status,
        args: ["-c", exe, log, timeout | args]
      ])

    {:os_pid, pid} = Port.info(os_port, :os_pid)
    sshd = %{port: port, pid: pid, os_port: os_port}
    on_exit(fn -> stop(sshd) end)

    options = [
      "-F",
      "/dev/null",
      "-p",
      Integer.to_string(port),
      "-i",
      Path.join(dir, "ck"),
      "-o",
      "UserKnownHostsFile=#{dir}/known_hosts",
      "-o",
      "StrictHostKeyChecking=no",
      "-o",
      "IdentitiesOnly=yes"
    ]

    host =
      Host.ssh(
        Keyword.get(opts, :name, "box"),
        TestHost.program!(:ssh),
        user() <> "@127.0.0.1",
        TestHost.program!(:kill),
        options: options
      )

    :ok = await_login(host, 100)
    Map.put(sshd, :host, host)
  end

  # The user this VM runs as, whom the sshd logs in: sshd sets `USER` and `LOGNAME`, and so does a
  # systemd unit.
  defp user, do: System.get_env("USER") || System.fetch_env!("LOGNAME")

  @doc "Ends the sshd by the pid `start/1` started it with."
  def stop(%{pid: pid}) do
    System.cmd(TestHost.program!(:kill), ["-TERM", Integer.to_string(pid)],
      stderr_to_stdout: true
    )

    :ok
  end

  # An announced event: a login that runs `true`. Each try is bounded by ssh's own timeout.
  defp await_login(_host, 0), do: raise("the test sshd never accepted a login")

  defp await_login(host, left) do
    {:ssh, ssh, dest} = host.reach

    args =
      host.options ++
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=2", "--", dest, TestHost.program!(true)]

    case System.cmd(ssh, args, stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      _ ->
        Process.sleep(50)
        await_login(host, left - 1)
    end
  end
end
