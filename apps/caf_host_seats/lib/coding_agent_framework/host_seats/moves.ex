defmodule CodingAgentFramework.HostSeats.Moves do
  @moduledoc """
  The process of an instance that moves the rows of `CodingAgentFramework.HostSeats` (F-891, unit 7e;
  `model/tla/HostSeat.tla` and `model/tla/HostGit.tla`). It takes a start that waits up to its order: it
  sends trunk and the start's base to the host, makes the worktree there, and writes the order.

  Each host has a pass of its own, in a task with its own connection to the store, and at most one at a
  time. So a host that is off or slow holds up its own starts alone, and never one on this machine. A pass
  takes the starts of its host one by one, the oldest first. One that can't go on says why in its row
  (`HostSeats.waits/3`), and the pass goes on with the next, which may then take the free seat.

  Before anything goes to the host, the pass asks whether the start could be ordered now. So one that
  waits for a seat, for the node's commit or for the end of quiet hours has nothing there.

  A pass begins when the process starts, at `look/2`, and every `every:` ms for each host with a start that
  waits. That is also how a step that failed is tried again. Each step does nothing when it was done before.

  Options:

    * `path:`, the instance's store file, and `commit:`, the app's build;
    * `every:`, in ms;
    * `host:`, `fun.(name)`, what is known of a host now. It runs in the pass, twice for each start: first,
      and again right before the order. It answers `{:ok, t:host/0}`, or a refusal or an unknown, which the
      start then waits for;
    * `notify:`, `fun.(cue)`, gets `host_agents:<host>` for each start whose row changed;
    * `timeout:`, in ms, the bound of each step of git.

  What a start's agent is told stays in the store: the order is built in the link's process. So neither
  this process nor a pass holds it, and a crash of either can't print it.
  """
  use GenServer

  require Logger

  alias CodingAgentFramework.{HostGit, HostSeats, Link}
  alias CodingAgentFramework.HostGit.Starts

  @typedoc """
  A host as it is now: its `cap`, the commit its `node` runs or nil when it is not heard, whether it has
  `quiet` hours, its `link`, and each project's place there, by the project's name.
  """
  @type host :: %{
          cap: pos_integer,
          node: String.t() | nil,
          quiet: boolean,
          link: GenServer.server(),
          projects: %{String.t() => HostGit.at()}
        }

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Something about `host` changed: a start was asked, its node was heard, a seat is free. A pass begins, or
  one more after the one that runs.
  """
  @spec look(GenServer.server(), String.t()) :: :ok
  def look(server, host), do: GenServer.cast(server, {:look, host})

  @impl true
  def init(opts) do
    [path, commit, every, host, notify, timeout] =
      for key <- [:path, :commit, :every, :host, :notify, :timeout], do: Keyword.fetch!(opts, key)

    with {:ok, db} <- HostSeats.open(path),
         {:ok, tasks} <- Task.Supervisor.start_link() do
      given = %{path: path, commit: commit, host: host, notify: notify, timeout: timeout}
      {:ok, %{given: given, db: db, tasks: tasks, every: every, busy: %{}}, {:continue, :all}}
    else
      {_, why} -> {:stop, why}
    end
  end

  @impl true
  def handle_continue(:all, s), do: {:noreply, all(s)}

  @impl true
  def handle_cast({:look, host}, s), do: {:noreply, pass(s, host)}

  @impl true
  def handle_info(:all, s), do: {:noreply, all(s)}

  def handle_info({ref, :passed}, s) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(s, ref)}
  end

  # The reason is in the task's own crash report.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, s) do
    for {host, %{ref: ^ref}} <- s.busy,
        do: Logger.error("host seats: the pass of #{host} ended early")

    {:noreply, ended(s, ref)}
  end

  defp all(s) do
    Process.send_after(self(), :all, s.every)
    hosts = for row <- HostSeats.waiting(s.db), uniq: true, do: row.host
    Enum.reduce(hosts, s, &pass(&2, &1))
  end

  # `again`: something changed while the pass ran, perhaps behind the rows it had read.
  defp pass(s, host) when is_map_key(s.busy, host), do: put_in(s.busy[host].again, true)

  defp pass(s, host) do
    given = s.given
    task = Task.Supervisor.async_nolink(s.tasks, fn -> starts(given, host) end)
    put_in(s.busy[host], %{ref: task.ref, again: false})
  end

  defp ended(s, ref) do
    case Enum.find(s.busy, fn {_host, busy} -> busy.ref == ref end) do
      {host, %{again: true}} -> pass(%{s | busy: Map.delete(s.busy, host)}, host)
      {host, _} -> %{s | busy: Map.delete(s.busy, host)}
      nil -> s
    end
  end

  # In the task. Its connection is closed with it.
  defp starts(given, host) do
    {:ok, db} = HostSeats.open(given.path)
    s = Map.put(given, :db, db)
    # A resume needs the mark of its tree's new use first.
    for %{host: ^host, resumed: false} = row <- HostSeats.waiting(db), do: start(s, row)
    :passed
  end

  defp start(s, row) do
    case up(s, row) do
      {:ok, _numbers} -> cue(s, row)
      {:refused, {:waits, why}} -> waits(s, row, why)
      # It was stopped or given up meanwhile.
      {:refused, {:state, _}} -> :ok
    end
  end

  defp waits(s, row, why) do
    with {:ok, now} <- HostSeats.waits(s.db, row.id, why),
         do: if(now.reason != row.reason, do: cue(s, row))
  end

  defp cue(s, row), do: s.notify.(%{topic: "host_agents:#{row.host}", ids: [row.agent]})

  defp up(s, %{id: id} = row) do
    with {:ok, host} <- host(s, row),
         :ok <- HostSeats.ready(s.db, id, at(s, host)),
         {:ok, place} <- place(host, row),
         {:ok, _} <- HostSeats.prepare(s.db, id),
         :ok <- made(s, place, Starts.get(s.db, id)),
         # The git may have taken minutes.
         {:ok, host} <- host(s, row) do
      at = at(s, host)
      step(:order, Link.write(host.link, &HostSeats.order(&1, id, at)))
    end
  end

  defp host(s, row) do
    case step(:host, s.host.(row.host)) do
      {:ok, %{quiet: true}} -> {:refused, {:waits, :quiet}}
      answer -> answer
    end
  end

  defp at(s, host), do: %{cap: host.cap, node: host.node, commit: s.commit}

  defp place(%{projects: projects}, %{project: name}) do
    with :error <- Map.fetch(projects, name), do: {:refused, {:waits, {:no_project, name}}}
  end

  defp made(s, place, start) do
    opts = [timeout: s.timeout]

    with {:ok, _} <- step(:checkout, HostGit.checkout(place, opts)),
         {:ok, _} <- step(:push_trunk, trunk(place, opts)),
         {:ok, _} <- step(:push_base, HostGit.push_base(place, start, opts)),
         {:ok, _} <- step(:make, HostGit.make(place, start, opts)),
         do: :ok
  end

  # The host has a newer trunk already, from another push.
  defp trunk(place, opts) do
    with {:refused, {:rejected, _}} <- HostGit.push_trunk(place, opts), do: {:ok, :newer}
  end

  defp step(_name, {:ok, _} = ok), do: ok
  defp step(_name, {:refused, {:waits, _}} = waits), do: waits
  defp step(:order, {:refused, {:state, _}} = over), do: over
  defp step(name, {kind, reason}), do: {:refused, {:waits, {name, kind, reason}}}
end
