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
  - **A run on another host** (unit 10e; `model/tla/HostLog.tla`): the order names its job. The job's log comes
    to a file here, `CodingAgentFramework.Runs.RunLog`. It is made before that order is stored, and removed
    before the run's end is, so a stop between the two does the step again. A log that no open run knows goes
    `keep:` ms after its last write.
  - **Before the instance is told**, the caller makes the snapshot of the agent's worktree (`Runs.RunTree`), so
    this process waits for no git. The snapshots that no open run has go at each look, and so at the start.
  - **With the link down** a run waits, and its connection hears `queued (no link to the instance since …)`.

  Options: `path:`, the node's store; `write:`, a function of a function, as `Link.Node.write/2`; `orders:`,
  a function that answers all orders there; `up?:`, whether the link is up; `fence:`, a function of an agent
  that answers the fence of its start, or nil; `states:`, as `CodingAgentFramework.Runs.states/2` of its keys;
  `logs:`, the folder of the logs; `trees:`, as `Runs.RunTree` takes it; `worktree:`, a function of an
  agent that answers the folder of its worktree, or nil; `every:`, 2,000; `keep:`, 7 days; and `again_after:`, 5,000.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Runs.{NodeRuns, Plug, RunLog, RunTree}
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Queued

  # Over the bound of the one `ps` that a look may run.
  @call 10_000
  # A removal of a snapshot waits this long for a step that still writes it, and is tried again.
  @removal [timeout: 3_000, lock_wait: 200]

  @typedoc """
  What is known of a run: the last `line`, or nil; `since`, when the link went down, or nil; and for a run on
  another host its `job`, `host`, `size` and `gap`, as `NodeRuns` has them, with `logs`, where its log is. `keeps` is
  the row's, and empty for a row whose order this node took before it kept that.
  """
  @type said :: %{
          line: String.t() | nil,
          since: integer | nil,
          job: String.t() | nil,
          host: String.t() | nil,
          size: non_neg_integer | nil,
          gap: String.t() | nil,
          keeps: String.t() | nil,
          logs: String.t()
        }

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Asks for `run`: `%{run, agent, pid, start, class, command, place, wait}`. Answers `{:ok, said}`, what is
  known of it. Until its end came, the caller then gets `{:node_run, id, said}` for each change.
  `{:snapshot, trees, worktree}`: the caller makes the run's snapshot, and then calls `ready/3`.
  `{:refused, :used}` is an id of another process, `{:refused, :no_agent}` an agent that does not run here.
  """
  @spec ask(pid, map) ::
          {:ok, said}
          | {:snapshot, RunTree.at(), String.t() | nil}
          | {:refused, term}
          | {:unknown, term}
  def ask(asker, run), do: call(asker, {:ask, run})

  @doc """
  Tells the instance of `run`, with the commit of its snapshot or nil, and joins it. The answers are `ask/2`'s. One
  that was told before keeps the first commit.
  """
  @spec ready(pid, map, String.t() | nil) :: {:ok, said} | {:refused, term} | {:unknown, term}
  def ready(asker, run, commit), do: call(asker, {:ready, run, commit})

  @doc """
  Joins the run `id` of `process` (`NodeRuns.process/1`) again, as `ask/2` does, and stores nothing. A run that
  has no row is `{:unknown, :no_run}`: after a lost store the instance's order brings it back.
  """
  @spec follow(pid, String.t(), String.t()) :: {:ok, said} | {:refused, term} | {:unknown, term}
  def follow(asker, id, process), do: call(asker, {:follow, id, process})

  @doc """
  The open run that `id` names (`NodeRuns.named/2`), and whether the link is up. `{:refused, {:no_run, id}}` for one that
  is over, or whose process is gone and that is over at the next look.
  """
  @spec open(pid, String.t()) ::
          {:ok, NodeRuns.row(), boolean} | {:refused, term} | {:unknown, term}
  def open(asker, id), do: call(asker, {:open, id})

  defp call(asker, request) do
    GenServer.call(asker, request, @call)
  catch
    :exit, {:timeout, _} -> {:unknown, :no_answer}
    :exit, _gone -> {:unknown, :no_asker}
  end

  @doc "Whether this is the last that is said of a run. A place in the queue is not, nor a note or a start elsewhere."
  @spec answer?(said | NodeRuns.row()) :: boolean
  def answer?(%{line: nil}), do: false
  def answer?(%{job: job, size: size}) when job != nil, do: size != nil
  def answer?(%{line: line}), do: not String.starts_with?(line, ["queued", "note "])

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

        s =
          Map.new(
            ~w(write orders up? fence states logs trees worktree)a,
            &{&1, Keyword.fetch!(opts, &1)}
          )

        bounds = [every: 2_000, keep: 7 * 24 * 3_600_000, again_after: 5_000]
        s = for {key, usual} <- bounds, into: s, do: {key, Keyword.get(opts, key, usual)}
        # `waits`: the connection of each run with no answer, by the run's id.
        {:ok,
         linked(Map.merge(s, %{db: db, waits: %{}, since: nil, left: [], timer: nil, again: nil}))}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:ask, run}, {pid, _}, s) do
    with nil <- NodeRuns.get(s.db, run.run),
         {:fence, fence} when is_integer(fence) <- {:fence, s.fence.(run.agent)},
         {:ok, _} <- s.write.(&NodeRuns.ask(&1, run, fence)) do
      {:reply, {:snapshot, s.trees, s.worktree.(run.agent)}, watched(s)}
    else
      row when is_map_key(row, :state) -> joined(s, row, pid, NodeRuns.process(run))
      {:fence, nil} -> {:reply, {:refused, :no_agent}, s}
      # One that may be stored is joined when its wrapper asks again.
      not_stored -> {:reply, not_stored, s}
    end
  rescue
    e in Store.Busy -> {:reply, {:unknown, e}, s}
  end

  def handle_call({:ready, run, commit}, {pid, _}, s) do
    with {:ok, _} <- s.write.(&NodeRuns.ready(&1, run, commit)),
         do: joined(s, NodeRuns.get(s.db, run.run), pid, NodeRuns.process(run)),
         else: (not_stored -> {:reply, not_stored, s})
  rescue
    e in Store.Busy -> {:reply, {:unknown, e}, s}
  end

  def handle_call({:follow, id, process}, {pid, _}, s) do
    joined(s, NodeRuns.get(s.db, id), pid, process)
  rescue
    e in Store.Busy -> {:reply, {:unknown, e}, s}
  end

  def handle_call({:open, id}, _from, s) do
    with %{} = row <- NodeRuns.named(s.db, id),
         process = NodeRuns.process(row),
         false <- s.states.([process])[process] == :ended do
      {:reply, {:ok, row, s.up?.()}, s}
    else
      _none_or_gone -> {:reply, {:refused, {:no_run, id}}, s}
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

  defp joined(s, nil, _pid, _process), do: {:reply, {:unknown, :no_run}, s}

  defp joined(s, row, pid, process) do
    cond do
      row.state == "over" or NodeRuns.process(row) != process -> {:reply, {:refused, :used}, s}
      # Its connection was cut before the instance was told.
      row.tree == nil -> {:reply, {:snapshot, s.trees, s.worktree.(row.agent)}, s}
      answer?(row) -> {:reply, {:ok, said(s, row)}, s}
      true -> {:reply, {:ok, said(s, row)}, waits(s, row.run, pid, process)}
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
      {true, nil} -> s
      {true, _} -> all_told(%{s | since: nil})
      {false, nil} -> all_told(%{s | since: System.system_time(:millisecond)})
      {false, _} -> s
    end
  end

  defp all_told(s), do: s.waits |> Map.keys() |> Enum.reduce(s, &tell/2)

  defp said(s, nil),
    do: said(s, %{line: nil, job: nil, on_host: nil, size: nil, gap: nil, keeps: nil})

  defp said(s, row) do
    said = Map.merge(Map.take(row, [:line, :job, :size, :gap]), %{since: s.since, logs: s.logs})
    said = Map.put(said, :host, row.on_host)
    said = Map.put(said, :keeps, row.keeps || if(row.line || row.job, do: ""))

    # One that has its answer, or goes elsewhere, does not wait for the link.
    if s.since == nil or row.job != nil or answer?(row),
      do: said,
      else: %{said | line: "queued (no link to the instance since #{Plug.time(s.since)})"}
  end

  defp look_now(s) do
    with {:ok, orders} <- s.orders.(),
         {:ok, s} <- take(s, NodeRuns.due(s.db, orders), orders),
         {:ok, s} <- see_ends(s, NodeRuns.live(s.db)),
         {:ok, %{left: left}} <- RunTree.sweep(s.trees, open(s), @removal) do
      watched(%{s | left: left})
    else
      why -> again(s, why)
    end
  rescue
    e in Store.Busy -> again(s, e)
  end

  defp open(s), do: Enum.map(NodeRuns.live(s.db), & &1.run)

  defp take(s, [], _orders), do: {:ok, s}

  # Stored first, then told (rule 3).
  defp take(s, due, orders) do
    taken = fn db ->
      NodeRuns.prune(db, orders, s.keep)
      Enum.flat_map(due, &NodeRuns.take(db, &1))
    end

    with :ok <- make(s, due),
         {:ok, _} <- s.write.(taken),
         do: {:ok, due |> Enum.map(& &1.body["run"]) |> Enum.uniq() |> Enum.reduce(s, &tell/2)}
  end

  # The file of a job that starts. For a run that is over there is none: its wrapper is gone. A name that no file
  # can have never gets one, so its order is taken, and the run's end says that the log is missing.
  defp make(s, due) do
    RunLog.sweep(s.logs, open(s), s.keep)

    Enum.find_value(due, :ok, fn
      %{body: %{"job" => job, "run" => run} = body} when is_binary(job) ->
        over? = match?(%{state: "over"}, NodeRuns.get(s.db, run))
        made = if over? or body["size"], do: :ok, else: RunLog.make(s.logs, run, job)
        if not match?({:refused, {:bad, _}}, made) and made != :ok, do: made

      _on_this_host ->
        nil
    end)
  end

  defp tell(run, s) do
    case {s.waits[run], NodeRuns.get(s.db, run)} do
      {nil, _} ->
        s

      # After a lost store: the order brings the row.
      {_, nil} ->
        s

      {{pid, _, process}, row} ->
        row =
          if NodeRuns.process(row) == process,
            do: row,
            else: %{row | line: "refused used -", job: nil}

        send(pid, {:node_run, run, said(s, row)})
        if answer?(row), do: left(s, run), else: s
    end
  end

  defp see_ends(s, []), do: {:ok, s}

  defp see_ends(s, rows) do
    states = s.states.(Enum.map(rows, &NodeRuns.process/1))

    case Enum.filter(rows, &(states[NodeRuns.process(&1)] == :ended)) do
      [] ->
        {:ok, s}

      gone ->
        # First, as a stop in between then finds the row open, and removes them again.
        for %{run: run} <- gone, do: RunLog.remove(s.logs, run)

        with {:ok, _} <- s.write.(fn db -> Enum.flat_map(gone, &NodeRuns.over(db, &1)) end),
             do: {:ok, Enum.reduce(gone, s, &hang_up/2)}
    end
  end

  # The `curl` of a wrapper that was killed lives on, and holds the output that its caller reads.
  defp hang_up(%{run: run}, s) do
    said = %{said(s, nil) | line: "refused caller_gone -"}
    with {pid, _, _} <- s.waits[run], do: send(pid, {:node_run, run, said})
    left(s, run)
  end

  defp watched(%{timer: nil} = s) do
    if NodeRuns.live(s.db) == [] and s.left == [],
      do: s,
      else: %{s | timer: Process.send_after(self(), :watch, s.every)}
  end

  defp watched(s), do: s

  defp again(s, why) do
    Logger.warning("Runs: a node's runs wait #{s.again_after} ms: #{inspect(why)}")
    %{s | again: Queued.again({:unknown, why}, s.again, :look, s.again_after)}
  end
end
