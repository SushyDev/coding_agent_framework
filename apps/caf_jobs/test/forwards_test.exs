defmodule CodingAgentFramework.Jobs.ForwardsTest do
  # A job's forwards (F-330, Copy.tla's StartsWithForwards, FailedForwardRefuses and
  # ForwardEndsWithJob) over a real ssh connection: a test sshd of this test's own on
  # 127.0.0.1 (TestSshd), whose "remote host" is this machine. A stand-in ssh cannot carry an
  # `-R` forward. The listeners are the test's own sockets; the job reaches them through the
  # variables its run was given.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Jobs.Forwards

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Jobs, Programs, TestSshd}

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: env)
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
    test = self()

    late = fn late_end ->
      send(test, {:late, late_end})
      :ok
    end

    opts = [dir: Path.join(dir, "jobs"), copies: copies, hosts: hosts, on_late_end: late]
    %{dir: dir, wt: wt, jobs: start_supervised!({Jobs, opts})}
  end

  defp run(c, id, script, forwards) do
    where = %{host: "box", project: "p", name: "w"}
    argv = [program!(:sh), "-c", script]
    Jobs.run(c.jobs, id, where, c.wt, argv, timeout: 30_000, forwards: forwards)
  end

  # A listener of the test's own: each connection's bytes, once it closes, come to the test.
  # The run's check that the socket listens connects and sends nothing, so an empty one is not
  # told.
  defp listen(address) do
    test = self()

    {:ok, l} =
      case address do
        {:unix, path} -> :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false])
        :tcp -> :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      end

    pid = spawn_link(fn -> accept(l, test) end)
    :ok = :gen_tcp.controlling_process(l, pid)
    {:ok, port} = :inet.port(l)
    port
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

  defp remote_dir(c, id, n), do: Path.join([c.dir, "box", "jobs", "#{id}.f#{n}"])

  test "StartsWithForwards: a job reaches a Unix socket of this machine through its variables",
       c do
    local = Path.join(c.dir, ".s.PGSQL.5432")
    listen({:unix, local})
    nc = program!(:nc)

    forward = %{unix: local, env: [{"PGHOST", :dir}, {"PGPORT", "5432"}]}
    script = ~s(printf "hello unix" | #{nc} -N -U "$PGHOST/.s.PGSQL.$PGPORT")

    assert {:ok, %{exit: 0}} = run(c, "fu", script, [forward])
    assert_receive {:bytes, "hello unix"}, scaled(5_000)
  end

  test "StartsWithForwards: a job reaches a TCP listener through the port the host allocated",
       c do
    port = listen(:tcp)
    nc = program!(:nc)

    forward = %{tcp: {"127.0.0.1", port}, env: [{"DB_HOST", :host}, {"DB_PORT", :port}]}
    script = ~s([ "$DB_PORT" != #{port} ] && printf "hello tcp" | #{nc} -N "$DB_HOST" "$DB_PORT")

    assert {:ok, %{exit: 0}} = run(c, "ft", script, [forward])
    assert_receive {:bytes, "hello tcp"}, scaled(5_000)
  end

  test "FailedForwardRefuses: a forward whose local socket does not exist refuses the job", c do
    local = Path.join(c.dir, "absent.sock")
    marker = Path.join(c.dir, "ran")
    forward = %{unix: local, env: [{"SOCK", :path}]}

    assert {:refused, {:forward, {:no_listener, ^local, :enoent}}} =
             run(c, "fm", ~s(: > "#{marker}"), [forward])

    refute File.exists?(marker)
    assert {:ok, %{state: "refused"}} = Jobs.row(c.jobs, "fm")
    refute File.exists?(remote_dir(c, "fm", 0))
  end

  test "ForwardEndsWithJob: once the job has ended, its remote socket is gone", c do
    local = Path.join(c.dir, "db.sock")
    listen({:unix, local})
    seen = Path.join(c.dir, "seen")
    forward = %{unix: local, env: [{"SOCK", :path}]}

    assert {:ok, %{exit: 0}} =
             run(c, "fe", ~s([ -S "$SOCK" ] && echo "$SOCK" > "#{seen}"), [forward])

    remote = String.trim(File.read!(seen))
    assert remote == Path.join(remote_dir(c, "fe", 0), "db.sock")
    refute File.exists?(remote)
    refute File.exists?(remote_dir(c, "fe", 0))
  end

  test "ForwardEndsWithJob: a forward whose call is gone ends with its job, on the host", c do
    local = Path.join(c.dir, "db.sock")
    listen({:unix, local})
    release = Path.join(c.dir, "release")
    forward = %{unix: local, env: [{"SOCK", :path}]}
    sleep = program!(:sleep)
    script = ~s(while [ ! -e "#{release}" ]; do #{sleep} 0.1; done)
    caller = spawn(fn -> run(c, "fg", script, [forward]) end)
    socket = Path.join(remote_dir(c, "fg", 0), "db.sock")

    # The job runs with its forward up; then its call's process ends, as at a restart.
    assert :ok = until(fn -> match?({:ok, %{state: "running"}}, Jobs.row(c.jobs, "fg")) end)
    assert File.exists?(socket)
    Process.exit(caller, :kill)
    File.write!(release, "")

    # Nothing of the framework ends it: the remote side sees the job gone and ends the ssh.
    assert :ok = until(fn -> not File.exists?(remote_dir(c, "fg", 0)) end)
  end

  # A bounded wait on an announced event: a file or a row the test reads.
  defp until(check, left \\ 200) do
    cond do
      check.() -> :ok
      left == 0 -> :timeout
      true -> pause_then(check, left)
    end
  end

  defp pause_then(check, left) do
    receive do
    after
      50 -> until(check, left - 1)
    end
  end

  test "a forward's shape it cannot read is refused before any row", c do
    assert {:refused, {:bad, :forwards}} = run(c, "fb", "true", [%{unix: "rel.sock", env: []}])
    assert {:refused, {:no_job, "fb"}} = Jobs.row(c.jobs, "fb")
  end
end
