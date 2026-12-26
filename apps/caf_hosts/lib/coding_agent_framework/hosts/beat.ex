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

  The first beat that fails is logged as a warning, with its reason and how long it took. The
  failures after it are not, until a beat is good again (F-913). So a host that expired says why
  once, and one that is off for a night fills no log.

  Options: `:hosts`, the `Hosts` part; `:name`, the host's name there; `:reaper`
  (`Shell.Reaper`), optional; `:notify`, optional, called with `{:beat, name, outcome}` after
  each beat, `outcome` `Hosts.beat/3`'s answer or why nothing was read; `:again_after`, the ms
  after which a start that `Hosts` did not answer asks again (default 5 000); `:proc` and
  `:revision` and `:cgroup`, the paths read on the host (`/proc`, `/etc/caf-host/revision` and
  `/sys/fs/cgroup`), which a test points at files of its own.

      {:ok, _} = Beat.start_link(hosts: hosts, name: "mac")
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.{Hosts, Hosts.Measure, Shell, Store.Queued}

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
      cgroup: Keyword.get(opts, :cgroup, "/sys/fs/cgroup"),
      again_after: Keyword.get(opts, :again_after, 5_000),
      # The timer that asks `Hosts` again at a start it did not answer (`Queued.again/4`).
      again: nil,
      failing: false
    }

    {:ok, s, {:continue, :beat_of}}
  end

  # The design's "A start waits on nothing" (F-739): the call to `Hosts` comes after the start,
  # and a refusal stops this process, which its supervisor restarts. An unknown, as by a `Hosts`
  # that waits for a busy store, leaves the question owed (F-940). It serves no call; the host has
  # no new beat meanwhile, as with a host that does not answer (`Pool.tla`'s `Late`).
  @impl true
  def handle_continue(:beat_of, s), do: beat_of(s)

  defp beat_of(s) do
    case Hosts.beat_of(s.hosts, s.name) do
      {:ok, beat} ->
        send(self(), :beat)
        {:noreply, Map.merge(beat, s)}

      {:refused, _} = refused ->
        {:stop, refused, s}

      {:unknown, why} = unknown ->
        if s.again == nil do
          Logger.warning(
            "caf: the beat of pool host #{s.name} has not started: #{inspect(why)}; it asks " <>
              "again each #{s.again_after} ms"
          )
        end

        {:noreply, %{s | again: Queued.again(unknown, s.again, :beat_of, s.again_after)}}
    end
  end

  @impl true
  def handle_info(:beat_of, s), do: beat_of(s)

  def handle_info(:beat, s) do
    from = System.monotonic_time(:millisecond)

    outcome =
      with {:ok, measured} <- read(s) do
        Hosts.beat(s.hosts, s.name, measured)
      end

    s = logged(s, outcome, System.monotonic_time(:millisecond) - from)
    s.notify.({:beat, s.name, outcome})
    Process.send_after(self(), :beat, s.interval)
    {:noreply, s}
  end

  defp logged(s, {:ok, _row}, _took), do: %{s | failing: false}
  defp logged(%{failing: true} = s, _failed, _took), do: s

  defp logged(s, failed, took) do
    Logger.warning(
      "caf: the beat of pool host #{s.name} failed after #{took} ms: #{inspect(failed)}; " <>
        "its next failures are not logged until a beat is good again"
    )

    %{s | failing: true}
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
