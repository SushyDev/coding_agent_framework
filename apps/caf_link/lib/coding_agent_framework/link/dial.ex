defmodule CodingAgentFramework.Link.Dial do
  @moduledoc """
  One ssh to a host's node, and the carrier of `CodingAgentFramework.Link` while it lives
  (`model/tla/Carrier.tla`). `CodingAgentFramework.Link.Carrier` starts it, and another when it
  ends.

  ssh runs `nc -N -U <socket>` on the host, which joins ssh's input and output to the node's
  socket. ssh could forward a local socket to the node's with no program there, but then a node
  that does not run looks like a connection that ends without a word, ssh lives on after the node
  closed, and a killed ssh leaves its local socket behind. With `nc` everything ends together, and
  its text says why. `-N` ends the node's connection when ssh's input ends.

  Its exit is the cut, `{:shutdown, reason}`:

  - `{:unreachable, text}`: ssh never got there; `text` is ssh's own.
  - `{:key_refused, text}`: the host refuses the key.
  - `{:host_key, text}`: the host's own key is not the known one.
  - `{:no_node, text}`: nobody listens on the socket, so the node does not run.
  - `:no_hello`: nothing agreed on a hello in time.
  - `{:ended, status, text}`: it ended after a hello, or in a way not named here. ssh ends with 255
    when the connection broke, and with 0 when the node closed it. `status` is `:input_left` when
    ssh ended with rows still on their way to it (`Shell.ended/2`). After a hello `text` is empty,
    since what came last may be half of a person's message.
  - what `Link` let it go for (`:replaced`, `:bad_line`, …), or `:no_link`. `:store_busy` is also
    the answer of a `Link` that is closed (`Link.Side`), and `:removed` that of one whose host a person
    removed.
  """

  use GenServer, restart: :temporary

  alias CodingAgentFramework.{Link, Shell}
  alias CodingAgentFramework.Link.Wire
  alias CodingAgentFramework.Shell.Reaper

  # The end of what ssh and a login shell printed, which says why.
  @text 500

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, {self(), opts})

  @impl true
  def init({carrier, opts}) do
    # So a stop runs `terminate/2`, which ends the ssh.
    Process.flag(:trap_exit, true)
    s = Map.take(opts, [:link, :reaper, :last_word])

    s =
      Map.merge(s, %{carrier: carrier, rest: "", text: "", ssh: nil, begun: false, heard: false})

    {:ok, s, {:continue, opts}}
  end

  @impl true
  def handle_continue(opts, s) do
    # Its pid, once: a name may be free by the time a line is sent, and `send/2` takes no `:via`.
    s = %{s | link: GenServer.whereis(s.link)}
    if s.link, do: Process.monitor(s.link)
    words = ssh_words(opts)
    args = ["-N", "-U", opts.socket]

    # The link is asked first: no ssh goes to a host that was removed.
    with {:link, link} when link != nil <- {:link, s.link},
         {:connect, s, :ok} <- {:connect, s, wanted(link)},
         {:ok, ssh} <- Shell.start(opts.host, opts.nc, args, ssh: words, reaper: s.reaper),
         s = %{s | ssh: ssh},
         {:connect, s, :ok} <- {:connect, s, Link.connect(s.link, self())} do
      Process.send_after(self(), :no_hello, opts.hello)
      # `Port.command/2` waits while ssh takes no more, and this process must not.
      port = ssh.port
      {:noreply, Map.put(s, :writer, spawn_link(fn -> write(port) end))}
    else
      {:link, nil} -> {:stop, {:shutdown, :no_link}, s}
      {:connect, s, {:refused, {:sqlite, :busy}}} -> {:stop, {:shutdown, :store_busy}, s}
      {:connect, s, {:refused, :removed}} -> {:stop, {:shutdown, :removed}, s}
      {:connect, s, _} -> {:stop, {:shutdown, :no_link}, s}
      {:refused, reason} -> {:stop, {:shutdown, reason}, s}
    end
  end

  # A store that can't be read does not say that the host is still wanted.
  defp wanted(link) do
    case Link.status(link) do
      {:ok, %{state: :removed}} -> {:refused, :removed}
      {:ok, _} -> :ok
      no -> no
    end
  end

  # A master that ssh shares with others would outlive the ssh that is ended here.
  defp ssh_words(%{connect: connect, keepalive: {every, times}}) do
    for option <- [
          "ConnectTimeout=#{connect}",
          "ServerAliveInterval=#{every}",
          "ServerAliveCountMax=#{times}",
          "ControlMaster=no",
          "ControlPath=none",
          "LogLevel=ERROR"
        ],
        word <- ["-o", option],
        do: word
  end

  # The window of `Link.Side` bounds what waits here.
  defp write(port) do
    receive do
      line -> Port.command(port, [line, "\n"])
    end

    write(port)
  rescue
    # The port is closed: ssh ended.
    ArgumentError -> :ok
  end

  @impl true
  def handle_info(message, s), do: Wire.hushed(fn -> info(message, s) end)

  defp info({port, {:data, bytes}}, %{ssh: %{port: port}} = s) do
    case Wire.lines(s.rest, bytes) do
      {:ok, lines, rest} -> {:noreply, Enum.reduce(lines, %{s | rest: rest}, &line/2)}
      {:refused, reason} -> {:stop, {:shutdown, reason}, s}
    end
  end

  # The instance speaks only once it read a hello.
  defp info({:link_out, _, line}, s) do
    unless s.heard, do: send(s.carrier, {:hello, self()})
    send(s.writer, line)
    {:noreply, %{s | heard: true}}
  end

  # ssh prints its last word to where the rows come, maybe right behind half a row. `Link` cannot
  # read that, but the reason is that ssh ended.
  defp info({:link_close, _, :bad_line}, s) do
    Process.send_after(self(), :no_end, s.last_word)
    {:noreply, s}
  end

  defp info(:no_end, s), do: {:stop, {:shutdown, :bad_line}, s}
  defp info({:link_close, _, reason}, s), do: {:stop, {:shutdown, reason}, s}
  defp info(:no_hello, %{heard: false} = s), do: {:stop, {:shutdown, :no_hello}, s}
  defp info(:no_hello, s), do: {:noreply, s}
  defp info({:DOWN, _, _, _, _}, s), do: {:stop, {:shutdown, :no_link}, s}
  defp info({:EXIT, _, _} = message, s), do: maybe_ended(message, s)
  defp info({_, {:exit_status, _}} = message, s), do: maybe_ended(message, s)

  # ssh that left input unread has ended or is about to.
  defp maybe_ended(message, s) do
    case Shell.ended(s.ssh, message) do
      {:exited, status} -> ended(status, s)
      :no -> {:noreply, s}
    end
  end

  defp ended(status, %{ssh: %{pgid: pgid}} = s) do
    if s.reaper && pgid, do: Reaper.drop(s.reaper, pgid)
    # Its pid may be another process's from now on.
    {:stop, {:shutdown, why(status, String.trim(s.text <> s.rest), s.heard)}, %{s | ssh: nil}}
  end

  # A login shell may print before the hello. From the hello on every line counts, also before `Link`
  # answered it: one that was lost would hold up all rows behind it, so `Link` reads it and cuts.
  defp line(line, s) do
    if s.begun or String.starts_with?(line, "{") do
      send(s.link, {:link_in, self(), line})
      %{s | begun: true}
    else
      %{s | text: tail(s.text <> line <> "\n")}
    end
  end

  defp tail(text) when byte_size(text) <= @text, do: text
  defp tail(text), do: binary_part(text, byte_size(text), -@text)

  defp why(status, _, true), do: {:ended, status, ""}

  defp why(255, text, false) do
    cond do
      text =~ "Permission denied" -> {:key_refused, text}
      text =~ "Host key verification failed" -> {:host_key, text}
      true -> {:unreachable, text}
    end
  end

  # A login shell may have printed before it.
  defp why(status, text, false),
    do: if(status == 1 and text =~ ~r/^nc: /m, do: {:no_node, text}, else: {:ended, status, text})

  @impl true
  def format_status(status), do: Wire.hide(status)

  @impl true
  def terminate(_, %{ssh: nil}), do: :ok
  def terminate(_, %{ssh: ssh}), do: Shell.finish(ssh, 0, :kill)
end
