defmodule CodingAgentFramework.Link.Listener do
  @moduledoc """
  The node's Unix socket, and a process for each connection to it, which is a carrier of
  `CodingAgentFramework.Link.Node` (`model/tla/Carrier.tla`). The host opens no port: the
  instance's ssh comes to this socket.

  A new connection takes the place of the one before, even while that one looks open: a host that
  slept keeps a dead one. `Link.Node` lets the older one go, and its process closes its socket.

      {:ok, _} = Link.Listener.start_link(path: "/var/lib/caf/link/node.sock", node: node)

  Its folder is made with mode 0700, and the socket gets 0600. A start is refused with:

  - `{:folder_open, dir, mode}`: the folder is there, and others may enter it. Its mode, such as
    `"755"`, is not changed, since the folder may be there for something else too.
  - `{:not_a_folder, dir}`: another kind of file has the folder's name.
  - `{:path_too_long, path, 103}`: macOS allows 104 bytes with the NUL, and Linux 108.
  - `{:in_use, path}`: a process answers there.
  - `{:not_a_socket, path}`: another kind of file has the name.

  A socket that refuses a connection was left by a node that died, and is replaced. That question is
  a connection too: a second node started on a live one's path is refused, but it cuts the first
  one's link once, and the instance dials again.
  """

  use GenServer

  alias CodingAgentFramework.Link.Listener.Connection

  @longest 103
  @connect 1_000
  # The acceptor waits in turns, since no wait here is without a bound.
  @accept 60_000

  @doc """
  Where a node with this home listens. Both sides ask here, so the instance dials what the node
  opened.

      iex> CodingAgentFramework.Link.Listener.path("/var/lib/caf/node")
      "/var/lib/caf/node/link/node.sock"
  """
  @spec path(String.t()) :: String.t()
  def path(home), do: Path.join(home, "link/node.sock")

  @doc "Starts it. Options: `path:`, the socket, and `node:`, the `Link.Node`."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    # So a stop runs `terminate/2`, which takes the socket away.
    Process.flag(:trap_exit, true)
    path = Keyword.fetch!(opts, :path)
    node = Keyword.fetch!(opts, :node)

    with :ok <- short(path),
         :ok <- folder(Path.dirname(path)),
         :ok <- free(path),
         {:ok, listen} <- listen(path) do
      me = self()
      spawn_link(fn -> accept(listen, node, me) end)
      {:ok, %{path: path, listen: listen}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  defp short(path) when byte_size(path) > @longest,
    do: {:refused, {:path_too_long, path, @longest}}

  defp short(_), do: :ok

  defp folder(dir) do
    with {:error, :enoent} <- File.stat(dir),
         :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700) do
      :ok
    else
      {:ok, %{type: :directory, mode: mode}} when Bitwise.band(mode, 0o077) == 0 ->
        :ok

      {:ok, %{type: :directory, mode: mode}} ->
        {:refused, {:folder_open, dir, mode |> Bitwise.band(0o777) |> Integer.to_string(8)}}

      {:ok, _} ->
        {:refused, {:not_a_folder, dir}}

      {:error, reason} ->
        {:refused, {:folder, dir, reason}}
    end
  end

  # That the file is there says nothing: only a refused connection shows that nobody listens.
  defp free(path) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      {:ok, %{type: :other}} -> dead(path)
      {:ok, _} -> {:refused, {:not_a_socket, path}}
      {:error, reason} -> {:refused, {:socket, path, reason}}
    end
  end

  defp dead(path) do
    case :gen_tcp.connect({:local, path}, 0, [:binary, active: false], @connect) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        {:refused, {:in_use, path}}

      {:error, :econnrefused} ->
        File.rm!(path)
        :ok

      {:error, reason} ->
        {:refused, {:socket, path, reason}}
    end
  end

  defp listen(path) do
    options = [:binary, active: false, ifaddr: {:local, path}, backlog: 8]

    # The folder lets nobody else in between the two steps.
    with {:ok, listen} <- :gen_tcp.listen(0, options), :ok <- File.chmod(path, 0o600) do
      {:ok, listen}
    else
      {:error, reason} -> {:refused, {:socket, path, reason}}
    end
  end

  defp accept(listen, node, listener) do
    case :gen_tcp.accept(listen, @accept) do
      {:ok, socket} ->
        {:ok, pid} = Connection.start(socket, node, listener)
        # It may have ended already.
        if :gen_tcp.controlling_process(socket, pid) == :ok,
          do: send(pid, :yours),
          else: :gen_tcp.close(socket)

        accept(listen, node, listener)

      {:error, :timeout} ->
        accept(listen, node, listener)

      {:error, reason} ->
        exit({:accept, reason})
    end
  end

  @impl true
  def handle_info({:EXIT, _, reason}, s), do: {:stop, reason, s}

  @impl true
  def terminate(_, s) do
    # The file goes first: once the socket is closed, a new node may already have its own there.
    File.rm(s.path)
    :gen_tcp.close(s.listen)
  end
end

defmodule CodingAgentFramework.Link.Listener.Connection do
  @moduledoc false
  # One connection to the node's socket, a carrier as `Link.Side` says. Its exit is the cut.
  use GenServer

  alias CodingAgentFramework.Link
  alias CodingAgentFramework.Link.Wire

  # What a peer that reads nothing may hold up.
  @send 10_000

  def start(socket, node, listener), do: GenServer.start(__MODULE__, {socket, node, listener})

  @impl true
  def init({socket, node, listener}) do
    Process.monitor(listener)
    {:ok, %{socket: socket, node: node, rest: ""}}
  end

  @impl true
  def handle_info(message, s), do: Wire.hushed(fn -> info(message, s) end)

  defp info(:yours, s) do
    # Its pid, once: a name may be free by the time a line is sent, and `send/2` takes no `:via`.
    case GenServer.whereis(s.node) do
      nil -> {:stop, {:shutdown, :no_link}, s}
      node -> join(%{s | node: node})
    end
  end

  defp info({:tcp, _, bytes}, s) do
    with {:ok, lines, rest} <- Wire.lines(s.rest, bytes),
         _ = Enum.each(lines, &send(s.node, {:link_in, self(), &1})),
         :ok <- more(s) do
      {:noreply, %{s | rest: rest}}
    else
      no -> {:stop, {:shutdown, no}, s}
    end
  end

  defp info({:link_out, _, line}, s) do
    case :gen_tcp.send(s.socket, [line, "\n"]) do
      :ok -> {:noreply, s}
      no -> {:stop, {:shutdown, no}, s}
    end
  end

  defp info({:link_close, _, reason}, s), do: {:stop, {:shutdown, reason}, s}
  defp info({:tcp_closed, _}, s), do: {:stop, {:shutdown, :closed}, s}
  defp info({:tcp_error, _, reason}, s), do: {:stop, {:shutdown, reason}, s}
  # The listener or the node ended.
  defp info({:DOWN, _, _, _, _}, s), do: {:stop, {:shutdown, :node_ended}, s}

  defp join(s) do
    Process.monitor(s.node)
    :ok = :inet.setopts(s.socket, send_timeout: @send, send_timeout_close: true)

    with :ok <- Link.Node.connect(s.node, self()), :ok <- more(s) do
      {:noreply, s}
    else
      no -> {:stop, {:shutdown, no}, s}
    end
  end

  defp more(s), do: :inet.setopts(s.socket, active: :once)

  @impl true
  def format_status(status), do: Wire.hide(status)

  @impl true
  def terminate(_, s), do: :gen_tcp.close(s.socket)
end
