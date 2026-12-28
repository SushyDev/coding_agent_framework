defmodule CodingAgentFramework.TestPostgres do
  @moduledoc """
  A PostgreSQL server of the calling test's own (F-372), as a pool host's (F-378): devenv's
  server, its data and its one socket in the test's directory, no TCP address, and this user
  its one role by peer authentication. It runs under coreutils' `timeout` (600 s), so a test VM
  that dies leaves it for at most that long; `stop/1`, which `start/1` registers with
  `on_exit`, ends it at once (a fast shutdown) and waits for it to go.

      pg = TestPostgres.start(dir)
      pg.published  # the file a host entry's `postgres:` names: socket dir, port, psql
      TestPostgres.query(pg, "SELECT 1")
      #=> {:ok, "1\\n"}
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias CodingAgentFramework.TestHost

  @port "5432"

  @doc "Starts the server in `dir` (made if needed) and waits until it answers a query."
  def start(dir) do
    data = Path.join(dir, "data")
    run = Path.join(dir, "run")
    File.mkdir_p!(run)
    File.chmod!(run, 0o700)
    initdb = ["-D", data, "--auth=peer", "--encoding=UTF8", "--no-locale", "--no-sync"]
    {_, 0} = System.cmd(TestHost.program!(:initdb), initdb, stderr_to_stdout: true)

    sleep = TestHost.program!(:sleep)
    timeout = Path.join(Path.dirname(TestHost.physical!(sleep)), "timeout")
    settings = ~w(listen_addresses= fsync=off unix_socket_permissions=0700)
    server = [TestHost.program!(:postgres), "-D", data, "-k", run, "-p", @port]
    args = ["600" | server] ++ Enum.flat_map(settings, &["-c", &1])
    exe = ~S(exec "$@" >"$0" 2>&1 </dev/null)

    os_port =
      Port.open({:spawn_executable, TestHost.program!(:sh)}, [
        :binary,
        :exit_status,
        args: ["-c", exe, Path.join(dir, "server.log"), timeout | args]
      ])

    {:os_pid, pid} = Port.info(os_port, :os_pid)
    published = Path.join(dir, "published")
    File.write!(published, "#{run}\t#{@port}\t#{TestHost.program!(:psql)}\n")
    pg = %{pid: pid, data: data, run: run, port: @port, published: published}

    # A new cluster is about 40 MB, and the VM's directory may be in memory.
    on_exit(fn ->
      stop(pg)
      File.rm_rf!(data)
    end)

    {:ok, _} = TestHost.await(fn -> query(pg, "SELECT 1") end, TestHost.scaled(30_000))
    pg
  end

  @doc "Runs `sql` against database `db` (`postgres` by default): `{:ok, output}` or `{:error, output}`."
  def query(pg, sql, db \\ "postgres") do
    args = ["-X", "-A", "-t", "-q", "-v", "ON_ERROR_STOP=1", "-h", pg.run, "-p", pg.port]

    case System.cmd(TestHost.program!(:psql), args ++ ["-d", db, "-c", sql],
           stderr_to_stdout: true
         ) do
      {out, 0} -> {:ok, out}
      {out, _} -> {:error, out}
    end
  end

  @doc "The databases whose names start with `prefix`, sorted."
  def databases(pg, prefix) do
    {:ok, out} = query(pg, "SELECT datname FROM pg_database ORDER BY datname")
    out |> String.split("\n", trim: true) |> Enum.filter(&String.starts_with?(&1, prefix))
  end

  @doc "Ends the server (`timeout` passes SIGINT on: a fast shutdown) and waits for it to go."
  def stop(%{pid: pid, data: data}) do
    System.cmd(TestHost.program!(:kill), ["-INT", Integer.to_string(pid)], stderr_to_stdout: true)
    pidfile = Path.join(data, "postmaster.pid")

    TestHost.await(
      fn -> if File.exists?(pidfile), do: :running, else: {:ok, :gone} end,
      TestHost.scaled(10_000)
    )

    :ok
  end
end
