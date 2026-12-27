defmodule CodingAgentFramework.Runs.NodeAsker do
  @moduledoc """
  Asks the instance for the leases of the heavy commands that this node's agents run here, and tells it when
  one is over (F-891, unit 10; `model/tla/HostRun.tla`, the node's half). It reads and writes
  `CodingAgentFramework.Runs.NodeRuns`. `CodingAgentFramework.Runs.NodePlug` asks it for a wrapper.

  - **An ask** is a row and the fact `run` in one commit. The same process that asks again joins its row,
    also after a restart of the node. Another process under a run's id is refused `:used`.
  - **An answer** is stored first, then sent to the connection as `{:node_run, id, line}`. A wrapper whose
    connection broke hears it when it asks again.
  - **The end** is told once the process is gone, and at nothing else. The end of its connection says
    nothing, as that ends when the command begins. It looks at each open run's process as it starts, at each
    order, and each `every:` ms while a run is open. A process that can't be read counts as there.
  - **With the link down** a run waits, and its connection hears `queued (no link to the instance since …)`.

  Options: `path:`, the node's store; `write:`, a function of a function, as `Link.Node.write/2`; `orders:`,
  a function that answers all orders there; `up?:`, whether the link is up; `fence:`, a function of an agent
  that answers the fence of its start, or nil; `states:`, as `CodingAgentFramework.Runs.states/2` of its keys;
  `every:`, 2,000; `keep:`, 7 days; and `again_after:`, 5,000.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Runs.{NodeRuns, Plug}
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Queued

  # Over the bound of the one `ps` that a look may run.
  @call 10_000

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Asks for `run`: `%{run, agent, pid, start, class, command, place, wait}`. Answers `{:ok, line}`, the last
  thing that is known of it or nil. Until an answer came, the caller then gets `{:node_run, id, line}`
  for each new line. `{:refused, :used}` is an id of another process, `{:refused, :no_agent}` an agent
  that does not run here.
  """
  @spec ask(pid, map) :: {:ok, String.t() | nil} | {:refused, term} | {:unknown, term}
  def ask(asker, run) do
    GenServer.call(asker, {:ask, run}, @call)
  catch
    :exit, {:timeout, _} -> {:unknown, :no_answer}
    :exit, _gone -> {:unknown, :no_asker}
  end

  @doc "Whether a line ends a run's wait. A place in the queue does not."
  @spec answer?(String.t() | nil) :: boolean
  def answer?(line), do: line != nil and not String.starts_with?(line, "queued")

  @doc "Asks for a look without waiting for it: an order came."
  @spec look(pid) :: :ok
  def look(asker) do
    send(asker, :look)
    :ok
  end

  @doc "The link came up or went down."
  @spec link(pid) :: :ok
  def link(asker), do: GenServer.cast(asker, :link)

  @impl true
  def init(opts) do
    case NodeRuns.open(Keyword.fetch!(opts, :path)) do
      {:ok, db} ->
        send(self(), :look)
        s = Map.new(~w(write orders up? fence states)a, &{&1, Keyword.fetch!(opts, &1)})
        bounds = [every: 2_000, keep: 7 * 24 * 3_600_000, again_after: 5_000]
        s = for {key, usual} <- bounds, into: s, do: {key, Keyword.get(opts, key, usual)}
        # `waits`: the connection of each run with no answer, by the run's id.
        {:ok, linked(Map.merge(s, %{db: db, waits: %{}, since: nil, timer: nil, again: nil}))}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:ask, run}, {pid, _}, s) do
    process = NodeRuns.process(run)

    with nil <- NodeRuns.get(s.db, run.run),
         {:fence, fence} when is_integer(fence) <- {:fence, s.fence.(run.agent)},
         {:ok, _} <- s.write.(&NodeRuns.ask(&1, run, fence)) do
      {:reply, {:ok, no_link(s)}, s |> waits(run.run, pid, process) |> watched()}
    else
      %{state: "open"} = row -> joined(s, row, pid, process)
      %{state: "over"} -> {:reply, {:refused, :used}, s}
      {:fence, nil} -> {:reply, {:refused, :no_agent}, s}
      # One that may be stored is joined when its wrapper asks again.
      not_stored -> {:reply, not_stored, s}
    end
  rescue
    e in Store.Busy -> {:reply, {:unknown, e}, s}
  end

  @impl true
  def handle_cast(:link, s), do: {:noreply, linked(s)}

  @impl true
  def handle_info(:look, s) do
    Queued.take(:look)
    {:noreply, look_now(s)}
  end

  def handle_info(:watch, s), do: {:noreply, look_now(%{s | timer: nil})}

  # The connection ended. That says nothing of the process.
  def handle_info({:DOWN, ref, :process, _, _}, s),
    do: {:noreply, %{s | waits: Map.reject(s.waits, fn {_, {_, of, _}} -> of == ref end)}}

  defp joined(s, row, pid, process) do
    cond do
      NodeRuns.process(row) != process -> {:reply, {:refused, :used}, s}
      answer?(row.line) -> {:reply, {:ok, row.line}, s}
      true -> {:reply, {:ok, no_link(s) || row.line}, waits(s, row.run, pid, process)}
    end
  end

  defp waits(s, run, pid, process) do
    s = left(s, run)
    put_in(s.waits[run], {pid, Process.monitor(pid), process})
  end

  defp left(s, run) do
    {wait, waits} = Map.pop(s.waits, run)
    if wait, do: Process.demonitor(elem(wait, 1), [:flush])
    %{s | waits: waits}
  end

  defp linked(s) do
    case {s.up?.(), s.since} do
      {true, _} ->
        %{s | since: nil}

      {false, nil} ->
        s = %{s | since: System.system_time(:millisecond)}
        for {run, {pid, _, _}} <- s.waits, do: send(pid, {:node_run, run, no_link(s)})
        s

      {false, _} ->
        s
    end
  end

  defp no_link(%{since: nil}), do: nil
  defp no_link(s), do: "queued (no link to the instance since #{Plug.time(s.since)})"

  defp look_now(s) do
    with {:ok, orders} <- s.orders.(),
         {:ok, s} <- take(s, NodeRuns.due(s.db, orders), orders),
         {:ok, s} <- see_ends(s, NodeRuns.live(s.db)) do
      watched(s)
    else
      why -> again(s, why)
    end
  rescue
    e in Store.Busy -> again(s, e)
  end

  defp take(s, [], _orders), do: {:ok, s}

  # Stored first, then told (rule 3).
  defp take(s, due, orders) do
    taken = fn db ->
      NodeRuns.prune(db, orders, s.keep)
      Enum.flat_map(due, &NodeRuns.take(db, &1))
    end

    with {:ok, _} <- s.write.(taken),
         do: {:ok, due |> Enum.map(& &1.body["run"]) |> Enum.uniq() |> Enum.reduce(s, &tell/2)}
  end

  defp tell(run, s) do
    with {pid, _, process} <- s.waits[run],
         row = NodeRuns.get(s.db, run),
         line = if(NodeRuns.process(row) == process, do: row.line, else: "refused used -"),
         true <- line != nil do
      send(pid, {:node_run, run, line})
      if answer?(line), do: left(s, run), else: s
    else
      _nobody_or_nothing -> s
    end
  end

  defp see_ends(s, []), do: {:ok, s}

  defp see_ends(s, rows) do
    states = s.states.(Enum.map(rows, &NodeRuns.process/1))

    case Enum.filter(rows, &(states[NodeRuns.process(&1)] == :ended)) do
      [] ->
        {:ok, s}

      gone ->
        with {:ok, _} <- s.write.(fn db -> Enum.flat_map(gone, &NodeRuns.over(db, &1)) end),
             do: {:ok, Enum.reduce(gone, s, &hang_up/2)}
    end
  end

  # The `curl` of a wrapper that was killed lives on, and holds the output that its caller reads.
  defp hang_up(%{run: run}, s) do
    with {pid, _, _} <- s.waits[run], do: send(pid, {:node_run, run, "refused caller_gone -"})
    left(s, run)
  end

  defp watched(%{timer: nil} = s) do
    if NodeRuns.live(s.db) == [],
      do: s,
      else: %{s | timer: Process.send_after(self(), :watch, s.every)}
  end

  defp watched(s), do: s

  defp again(s, why) do
    Logger.warning("Runs: a node's runs wait #{s.again_after} ms: #{inspect(why)}")
    %{s | again: Queued.again({:unknown, why}, s.again, :look, s.again_after)}
  end
end
