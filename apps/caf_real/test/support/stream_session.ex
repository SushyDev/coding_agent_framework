defmodule CodingAgentFramework.StreamSession do
  @moduledoc """
  One headless Claude Code session (`-p`, stream-json in and out) with no tree, for the CLI
  tier's recordings (F-884). It owns the program's stdin and stdout and puts each stdout line
  into a `CodingAgentFramework.Timeline` as it comes, from `:stdout`, and the exit, from `:exit`.
  Its end closes the program's stdin, which ends the program.
  """
  use GenServer

  alias CodingAgentFramework.Timeline

  @doc "Options: `claude:` the program, `args:`, `cwd:` and `timeline:`."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Writes one JSON line to the session's stdin."
  def write(session, line), do: GenServer.call(session, {:write, line})

  @doc "The program's process id on this host."
  def os_pid(session), do: GenServer.call(session, :os_pid)

  @impl true
  def init(opts) do
    port =
      Port.open({:spawn_executable, opts[:claude]}, [
        :binary,
        :exit_status,
        {:args, opts[:args]},
        {:cd, opts[:cwd]},
        {:line, 65_536}
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {:ok, %{port: port, os_pid: os_pid, timeline: opts[:timeline], part: ""}}
  end

  @impl true
  def handle_call({:write, line}, _from, s) do
    Port.command(s.port, [JSON.encode!(line), "\n"])
    {:reply, :ok, s}
  end

  def handle_call(:os_pid, _from, s), do: {:reply, s.os_pid, s}

  @impl true
  def handle_info({port, {:data, {:noeol, text}}}, %{port: port} = s),
    do: {:noreply, %{s | part: s.part <> text}}

  def handle_info({port, {:data, {:eol, text}}}, %{port: port} = s) do
    case JSON.decode(s.part <> text) do
      {:ok, %{} = event} ->
        what = Enum.join(for(k <- ~w(type subtype), v = event[k], do: v), "/")
        Timeline.add(s.timeline, :stdout, what, event)

      _ ->
        Timeline.add(s.timeline, :stdout, "not_json", s.part <> text)
    end

    {:noreply, %{s | part: ""}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = s) do
    Timeline.add(s.timeline, :exit, status, nil)
    {:noreply, s}
  end
end
