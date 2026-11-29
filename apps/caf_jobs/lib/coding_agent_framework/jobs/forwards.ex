defmodule CodingAgentFramework.Jobs.Forwards do
  @moduledoc """
  A job's forwards (F-330, `model/tla/Copy.tla`'s `JfOpens` … `JfEnds`): sockets of this
  machine that a job on another host reaches through an ssh connection of its own.

  A forward is a map:

    * `%{unix: path, env: env}`: a Unix socket at `path` on this machine. On the host it is
      `<dir>/jobs/<job>.f<n>/<basename of path>`, so a client that finds its socket by a
      directory and a name (a database client's directory and port) finds it there;
    * `%{tcp: {host, port}, env: env}`: a TCP listener at `host:port` of this machine. On the
      host it is `127.0.0.1:<port the host's sshd allocates>`.

  `env` is a list of `{name, value}` the job's environment gets: `value` is `:path` (the
  remote socket's path), `:dir` (its directory), `:host` or `:port` (a TCP forward's remote
  address), or a string as it is. For example, a database whose socket is
  `/run/user/1000/x/.s.PGSQL.55434`:

      forwards: [
        %{unix: "/run/user/1000/x/.s.PGSQL.55434",
          env: [{"PGHOST", :dir}, {"PGPORT", "55434"}]}
      ]

  **The connection.** `open/4` checks that each local socket listens (a connect on this
  machine), makes each remote directory, and starts the job's own ssh with an `-R` per
  forward, `ExitOnForwardFailure` and `StreamLocalBindUnlink`. Its remote command checks that
  each socket is there and prints `up`, then waits on the host for the job's wrapper: for its
  record until `until` seconds pass, then until its pid with that start time is gone. Then it
  removes the remote directories and exits, and the connection ends with it, with or without
  the framework. So a forward never outlives its job, and nothing of it leaks: the ssh is a
  program of this machine whose remote end ends it.

  It is a second connection beside `Shell`'s commands, which each run their own ssh and end at
  once: no command of the job lives from before its start to its end, so none can carry it.

  On a host reached on this machine, no connection is opened: the job reads the local sockets
  themselves, and `env` names them.
  """

  alias CodingAgentFramework.Shell

  # A Unix socket path's limit on macOS is 104 bytes with its NUL; Linux allows 108.
  @path_max 103
  @call 5_000
  @connect 1_000

  # $1 sleep, $2 ps, $3 rm, $4 the rounds of 0.2 s to wait for the record, $5 the record; then
  # each remote socket. Checks each is there, says `up`, waits for the job to be gone, and
  # removes each socket's directory.
  @remote ~S"""
  z=$1 p=$2 r=$3 n=$4 f=$5; shift 5
  for x in "$@"; do [ -S "$x" ] || { echo "missing $x"; exit 3; }; done
  echo up
  i=0
  while [ ! -s "$f" ] && [ "$i" -lt "$n" ]; do i=$((i + 1)); "$z" 0.2; done
  if read -r q t < "$f" 2>/dev/null; then
    t=$(echo $t)
    while u=$(LC_ALL=C TZ=UTC "$p" -o lstart= -p "$q" 2>/dev/null) && [ "$(echo $u)" = "$t" ]; do
      "$z" 0.5
    done
  fi
  for x in "$@"; do "$r" -rf -- "${x%/*}"; done
  echo gone
  """
  # $1 dtach, $2 rm, $3 mkdir, $4 the job's socket, $5 its record; then each directory. An
  # earlier hold's record goes only while its socket does not answer, as `Holder.Process` does,
  # so the remote command never waits on another job's record.
  @prepare ~S"""
  d=$1 r=$2 m=$3 s=$4 f=$5; shift 5
  if [ -e "$s" ] && "$d" -p "$s" </dev/null >/dev/null 2>&1; then echo live; exit 0; fi
  "$r" -f -- "$f" || exit 1
  for x in "$@"; do "$r" -rf -- "$x" && "$m" -p "$x" || exit 1; done
  echo ready
  """

  @type forward :: %{
          optional(:unix) => String.t(),
          optional(:tcp) => {String.t(), pos_integer},
          env: [{String.t(), :path | :dir | :host | :port | String.t()}]
        }

  @doc """
  Checks the shape of `forwards`: `:ok`, or `{:refused, {:bad, :forwards}}` before anything is
  written.

      iex> CodingAgentFramework.Jobs.Forwards.check([%{unix: "/run/db/.s.PGSQL.5432",
      ...>   env: [{"PGHOST", :dir}, {"PGPORT", "5432"}]}])
      :ok
      iex> CodingAgentFramework.Jobs.Forwards.check([%{tcp: {"127.0.0.1", 0}, env: []}])
      {:refused, {:bad, :forwards}}
  """
  @spec check(term) :: :ok | {:refused, {:bad, :forwards}}
  def check(forwards) when is_list(forwards) do
    if Enum.all?(forwards, &valid?/1), do: :ok, else: {:refused, {:bad, :forwards}}
  end

  def check(_), do: {:refused, {:bad, :forwards}}

  defp valid?(%{unix: path, env: env} = f) when map_size(f) == 2 and is_binary(path),
    do: Path.type(path) == :absolute and env_ok?(env, [:path, :dir])

  defp valid?(%{tcp: {host, port}, env: env} = f)
       when map_size(f) == 2 and is_binary(host) and is_integer(port) and port in 1..65_535,
       do: env_ok?(env, [:host, :port])

  defp valid?(_), do: false

  defp env_ok?(env, parts) when is_list(env) do
    Enum.all?(env, fn
      {name, v} when is_binary(name) and name != "" -> is_binary(v) or v in parts
      _ -> false
    end)
  end

  defp env_ok?(_, _), do: false

  @doc """
  Opens job `ctx`'s forwards on its host, within `timeout` ms, and answers the connection and
  the environment the job's start adds: `{:ok, %{conn: conn, env: env}}`. `until` is how long,
  in seconds, the remote side waits for the job's record: past the start's deadline. `conn` is
  nil when there is nothing to open. Refusals, each before anything of the job is sent:
  `{:refused, {:forward, {:no_listener, local, reason}}}` (a local socket that does not
  listen), `{:forward, {:path_too_long, path}}`, `{:forward, {:live, name}}` (the job's socket
  answers), `{:forward, {:host, other}}` (the directories could not be made), `{:forward,
  {:failed, output}}` (the ssh exited before it was up: a remote bind that failed, or no
  connection), `{:forward, {:timeout, ms}}` (not up in time: ended).
  """
  @spec open(map, [forward], pos_integer, pos_integer, keyword) ::
          {:ok, %{conn: Shell.started() | nil, env: list}} | {:refused, term}
  def open(ctx, forwards, until, timeout, opts \\ [])

  def open(_ctx, [], _until, _timeout, _opts), do: {:ok, %{conn: nil, env: []}}

  def open(ctx, forwards, until, timeout, opts) do
    host = ctx.programs.host

    with :ok <- listening(forwards) do
      case host.reach do
        :local -> {:ok, %{conn: nil, env: Enum.flat_map(forwards, &local_env/1)}}
        {:ssh, _, _} -> remote(ctx, host, forwards, until, timeout, opts)
      end
    end
  end

  @doc """
  Whether the connection is still up: no exit of it has reached the caller. Reads no output.
  """
  @spec up?(Shell.started() | nil) :: boolean
  def up?(nil), do: true

  def up?(%{port: port}) do
    receive do
      {^port, {:exit_status, _}} = exited ->
        send(self(), exited)
        false
    after
      0 -> true
    end
  end

  @doc """
  Ends the call's hold of the connection. With `ended: true` (the job's end was read), the
  remote side is waiting to end it, so this waits `wait` ms for that, then ends the ssh and
  removes the remote directories itself. Otherwise the job may still run: the ssh is left to
  its remote side, which ends it with the job.
  """
  @spec close(Shell.started() | nil, map, boolean, non_neg_integer) :: :ok
  def close(conn, ctx, ended, wait \\ @call)
  def close(nil, _ctx, _ended, _wait), do: :ok

  def close(conn, ctx, true, wait) do
    case Shell.finish(conn, wait, :kill) do
      {:ok, %{status: 0}} -> :ok
      _ -> remove(ctx, Map.get(conn, :dirs, []))
    end
  end

  def close(conn, _ctx, false, _wait) do
    Shell.finish(conn, 0, :detach)
    :ok
  end

  defp remove(_ctx, []), do: :ok

  defp remove(ctx, dirs) do
    Shell.run(ctx.programs.host, ctx.programs.paths.rm, ["-rf", "--" | dirs], timeout: @call)
    :ok
  end

  # A connect on this machine: a socket file with no listener, or a port no one holds, refuses.
  defp listening(forwards) do
    Enum.find_value(forwards, :ok, fn f ->
      case connect(f) do
        :ok -> nil
        {:error, reason} -> {:refused, {:forward, {:no_listener, local(f), reason}}}
      end
    end)
  end

  defp connect(%{unix: path}), do: try_connect({:local, path}, 0)
  defp connect(%{tcp: {host, port}}), do: try_connect(String.to_charlist(host), port)

  defp try_connect(address, port) do
    case :gen_tcp.connect(address, port, [:binary, active: false], @connect) do
      {:ok, socket} -> :gen_tcp.close(socket)
      {:error, _} = error -> error
    end
  end

  defp local(%{unix: path}), do: path
  defp local(%{tcp: {host, port}}), do: "#{host}:#{port}"

  defp local_env(%{unix: path, env: env}),
    do: values(env, %{path: path, dir: Path.dirname(path)})

  defp local_env(%{tcp: {host, port}, env: env}),
    do: values(env, %{host: host, port: Integer.to_string(port)})

  defp values(env, parts),
    do: Enum.map(env, fn {name, v} -> {name, if(is_binary(v), do: v, else: parts[v])} end)

  # Each forward's place on the host: a Unix socket's directory and path, or a TCP forward.
  defp places(ctx, forwards) do
    forwards
    |> Enum.with_index()
    |> Enum.map(fn
      {%{unix: path} = f, i} ->
        dir = "#{ctx.base}.f#{i}"
        Map.merge(f, %{dir: dir, remote: Path.join(dir, Path.basename(path))})

      {f, _i} ->
        f
    end)
  end

  defp remote(ctx, host, forwards, until, timeout, opts) do
    places = places(ctx, forwards)
    sockets = for %{remote: r} <- places, do: r
    dirs = for %{dir: d} <- places, do: d

    with :ok <- short(sockets),
         :ok <- prepare(ctx, dirs),
         {:ok, conn} <- start(ctx, host, places, sockets, until, opts) do
      conn = Map.put(conn, :dirs, dirs)

      case await_up(conn, places, timeout) do
        {:ok, env} ->
          {:ok, %{conn: conn, env: env}}

        {:refused, _} = refused ->
          Shell.finish(conn, 0, :kill)
          remove(ctx, dirs)
          refused
      end
    end
  end

  defp short(sockets) do
    case Enum.find(sockets, &(byte_size(&1) > @path_max)) do
      nil -> :ok
      path -> {:refused, {:forward, {:path_too_long, path}}}
    end
  end

  defp prepare(ctx, dirs) do
    %{sh: sh, rm: rm, mkdir: mkdir} = ctx.programs.paths
    record = Path.join(ctx.dir, ctx.name <> ".pid")

    args = [
      "-c",
      @prepare,
      "caf-forwards",
      ctx.holder.dtach,
      rm,
      mkdir,
      ctx.socket,
      record | dirs
    ]

    case Shell.run(ctx.programs.host, sh, args, timeout: @call) do
      {:ok, %{status: 0, output: "ready\n"}} -> :ok
      {:ok, %{status: 0, output: "live\n"}} -> {:refused, {:forward, {:live, ctx.name}}}
      other -> {:refused, {:forward, {:host, other}}}
    end
  end

  defp start(ctx, host, places, sockets, until, opts) do
    %{sh: sh, sleep: sleep, ps: ps, rm: rm} = ctx.programs.paths
    record = Path.join(ctx.dir, ctx.name <> ".pid")
    rounds = Integer.to_string(until * 5)
    args = ["-c", @remote, "caf-forward", sleep, ps, rm, rounds, record | sockets]

    ssh =
      ["-o", "ExitOnForwardFailure=yes", "-o", "StreamLocalBindUnlink=yes"] ++
        ["-o", "LogLevel=INFO"] ++ Enum.flat_map(places, &["-R", spec(&1)])

    case Shell.start(host, sh, args, ssh: ssh, reaper: opts[:reaper]) do
      {:ok, conn} -> {:ok, conn}
      {:refused, reason} -> {:refused, {:forward, {:failed, reason}}}
    end
  end

  defp spec(%{unix: local, remote: remote}), do: "#{remote}:#{local}"
  defp spec(%{tcp: {host, port}}), do: "127.0.0.1:0:#{host}:#{port}"

  # Up once the remote side says so and the sshd has allocated every TCP forward's port, which
  # ssh prints in the order the forwards were asked for.
  defp await_up(%{port: port}, places, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    tcp = Enum.count(places, &Map.has_key?(&1, :tcp))
    read_up(port, deadline, timeout, "", places, tcp)
  end

  defp read_up(port, deadline, timeout, text, places, tcp) do
    ports = Regex.scan(~r/Allocated port (\d+) for remote forward/, text, capture: :all_but_first)

    if Regex.match?(~r/(^|\n)up\n/, text) and length(ports) >= tcp do
      {:ok, remote_env(places, List.flatten(ports))}
    else
      receive do
        {^port, {:data, data}} ->
          read_up(port, deadline, timeout, text <> data, places, tcp)

        {^port, {:exit_status, _}} ->
          {:refused, {:forward, {:failed, String.trim(text)}}}
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          {:refused, {:forward, {:timeout, timeout}}}
      end
    end
  end

  defp remote_env(places, ports) do
    {env, _} =
      Enum.flat_map_reduce(places, ports, fn
        %{remote: r, env: env}, ports ->
          {values(env, %{path: r, dir: Path.dirname(r)}), ports}

        %{tcp: _, env: env}, [p | ports] ->
          {values(env, %{host: "127.0.0.1", port: p}), ports}
      end)

    env
  end
end
