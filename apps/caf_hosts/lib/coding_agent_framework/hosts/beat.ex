defmodule CodingAgentFramework.Hosts.Beat do
  @moduledoc """
  The beat of one pool host (`docs/design.md`, "Hosts"; `model/tla/Pool.tla`'s `Register` and
  `Beat`; F-368): a process per host the app declares with `pool: true`, which the tree starts
  after `CodingAgentFramework.Hosts`, under no name.

  The framework pulls the beat (decided): no listener runs on the host. At its start and then
  each `interval` after the last beat ended, the process runs `Hosts.Measure.script/0` once
  over the host's own `Shell` connection, bounded by the pool's `timeout`, and hands what it
  read to `Hosts.beat/3`, which judges it and writes the host's row. A beat that cannot be
  read (no answer within the bound, an output without the host's cores or memory) writes
  nothing, so the row goes late and then expires by time alone. Its first beat is the host's
  registration; a host that expired registers again with its next beat.

  Options: `:hosts`, the `Hosts` part; `:name`, the host's name there; `:reaper`
  (`Shell.Reaper`), optional; `:notify`, optional, called with `{:beat, name, outcome}` after
  each beat, `outcome` `Hosts.beat/3`'s answer or why nothing was read; `:proc` and
  `:revision` and `:cgroup`, the paths read on the host (`/proc`, `/etc/caf-host/revision` and
  `/sys/fs/cgroup`), which a test points at files of its own.

      {:ok, _} = Beat.start_link(hosts: hosts, name: "mac")
  """

  use GenServer

  alias CodingAgentFramework.{Hosts, Hosts.Measure, Shell}

  @sh "/bin/sh"

  @doc "Starts one host's beat (see the module doc)."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    s = %{
      hosts: Keyword.fetch!(opts, :hosts),
      name: Keyword.fetch!(opts, :name),
      reaper: opts[:reaper],
      notify: Keyword.get(opts, :notify, fn _ -> :ok end),
      proc: Keyword.get(opts, :proc, "/proc"),
      revision: Keyword.get(opts, :revision, "/etc/caf-host/revision"),
      cgroup: Keyword.get(opts, :cgroup, "/sys/fs/cgroup")
    }

    {:ok, s, {:continue, :beat_of}}
  end

  # The design's "A start waits on nothing" (F-739): the call to `Hosts` comes after the start,
  # and an answer other than the host's beat stops this process, which its supervisor restarts.
  @impl true
  def handle_continue(:beat_of, s) do
    case Hosts.beat_of(s.hosts, s.name) do
      {:ok, beat} ->
        send(self(), :beat)
        {:noreply, Map.merge(beat, s)}

      other ->
        {:stop, other, s}
    end
  end

  @impl true
  def handle_info(:beat, s) do
    outcome =
      with {:ok, measured} <- read(s) do
        Hosts.beat(s.hosts, s.name, measured)
      end

    s.notify.({:beat, s.name, outcome})
    Process.send_after(self(), :beat, s.interval)
    {:noreply, s}
  end

  defp read(s) do
    opts = [timeout: s.timeout] ++ if(s.reaper, do: [reaper: s.reaper], else: [])

    case Shell.run(s.host, @sh, Measure.args(s.path, s.proc, s.revision, s.cgroup), opts) do
      {:ok, %{status: 0, output: out}} ->
        Measure.parse(out)

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:sh, status, String.slice(out, 0, 200)}}

      other ->
        other
    end
  end
end
