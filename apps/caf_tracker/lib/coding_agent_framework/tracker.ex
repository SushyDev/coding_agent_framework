defmodule CodingAgentFramework.Tracker do
  @moduledoc """
  The state views read: the fold (`CodingAgentFramework.Tracker.Fold`) of every reader's rows.

  The caller's supervision tree starts one `Tracker` per instance, with no name, and gives it
  its sources as `{module, opts}` (`CodingAgentFramework.Tracker.Source`), such as
  `{Tracker.TableSource, table: Registry.Table, db: path, host: "laptop", account: "work"}`.
  At start it reads every source in full, so a restarted `Tracker` comes back from the tables
  alone. In full is what the views take: a table whose rows outgrow them answers those alone
  (`Intake`'s, `Intake.Table.shown/3`, F-318), and its later rows come by id.

  A reader's cue (`cue/2`, which `Cues` hands it for every topic) names a topic and
  row ids; the `Tracker` re-reads those rows from the table by id. A cue is never the data, so
  cues may come late, twice, out of order or before their rows. An id read and absent is
  dropped: `Intake`'s prune cues the ids it deleted, and so they leave the view (F-341). A cue for a source still
  `:unread`, or one with no list of ids, re-reads the whole topic; a cue for an unknown topic,
  or of no known shape, is dropped.

  When rows change it calls `notify` with `%{topic: "tracker:<host>:<account>", changed: keys}`,
  where `keys` are `{source_topic, id}` (or `{source_topic, :source}` when a source's status
  changed). Per topic it calls at most once a second by the `clock:` it is given, and gathers
  what changed in between into the next call. `notify` must not raise.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> me = self()
      iex> {:ok, tracker} = CodingAgentFramework.Tracker.start_link(
      ...>   sources: [{CodingAgentFramework.Tracker.TableSource,
      ...>              table: CodingAgentFramework.Registry.Table,
      ...>              db: Path.join(dir, "r.db"), host: "laptop", account: "work"}],
      ...>   notify: &send(me, &1))
      iex> {:ok, view} = CodingAgentFramework.Tracker.view(tracker)
      iex> view[{"laptop", "work"}].age
      :unread
      iex> CodingAgentFramework.Tracker.behind(tracker, 60_000)
      {:ok, [{"registry:laptop:work", :unread}]}
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Tracker.{Fold, Tree}

  @second 1_000
  @timeout 5_000
  # A first read slower than this is worth a line: the start of every part after the
  # `Tracker` waits on it (F-856).
  @slow_read 1_000

  @doc """
  Starts a `Tracker`. Options: `sources:` (a list of `{module, opts}`), and optionally
  `notify:` (a function of one cue), `clock:` (a function answering ms of wall time, default
  `System.os_time(:millisecond)`; ages and the once-a-second limit are measured by it) and
  `timer: false` (no timer sends a held cue; the caller calls `flush/2`, as tests do),
  `open_work: [until_flags: [{program, flag}]]` (F-443; default `[]`): the programs, by their
  file's base name, whose `flag` takes whole seconds, so a background command of one names
  its end (`Tree.agents/2`; a call's own `timeout` always does), and
  `name:`, a `GenServer` name the caller gives so an app finds it (a `:via` of the instance's
  own registry; never a global one), and `slow_read:` (ms, default #{@slow_read}): a source
  whose first read at the start takes longer is logged, with its topic, the ms its read and its
  fold took, and its rows (F-856).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Hands the `Tracker` a reader's cue. Never raises and never waits."
  @spec cue(GenServer.server(), term) :: :ok
  def cue(tracker, cue), do: GenServer.cast(tracker, {:cue, cue})

  @doc """
  Hands the `Tracker` a reader's read mark, `%{topic: topic, read_at: at}` (`Reader.mark/3`):
  the source was read at `at`, also when the read wrote nothing. It reads no table and sends no
  `notify`; it only makes the source's age younger (`Fold.mark/3`, F-712). A reader gives it as
  its `read_mark:` option. Never raises and never waits, also when no `Tracker` runs.
  """
  @spec read_mark(GenServer.server(), map) :: :ok
  def read_mark(tracker, mark), do: GenServer.cast(tracker, {:read_mark, mark})

  @doc "What the `Tracker` reads, for `Cues`: every cue; one of no source's topic is dropped."
  @spec reads() :: %{topics: :all, cue: (pid, term -> :ok)}
  def reads, do: %{topics: :all, cue: &cue/2}

  @doc """
  The state per `{host, account}` (`Fold.view/3`), with each source's newest read re-read.
  Option `parts:`, a list of row kinds (`[:agents]`), builds and copies only those kinds' rows,
  each as the whole view has it (F-299): a large source a caller does not read, such as
  `Intake`'s events, is neither built nor copied to it.

      Tracker.view(tracker, parts: [:agents])
      #=> {:ok, %{{"laptop", "agents"} => %{agents: [...], sources: %{...}, age: 120}, ...}}
  """
  @spec view(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def view(tracker, opts \\ []), do: call(tracker, {:view, Keyword.get(opts, :parts, :all)}, opts)

  @doc """
  The tree, read from the view as `view/2` gives it (`CodingAgentFramework.Tracker.Tree`).
  Options: `:timeout`, `all: true` to keep the delegates that ended, and `groups:`, a map of
  host to a function that reads a process's groups on that host (`&StuckBackgrounds.Groups.read(procs, &1)`).
  Each running agent on such a host is read once, in the caller's process, and its
  `background` shows how many groups it leads, or `{:unknown, :no_proc}` on macOS (F-259).

  The tree is folded inside the `Tracker` and only it is copied to the caller, never the view
  it is read from (F-299). With `groups:`, the running agents are first read from the view's
  agents alone, then their groups in the caller, then the tree: two calls, so an agent that
  starts between them shows no groups until the next read.

      Tracker.agents(tracker, groups: %{"laptop" => &Groups.read(procs, &1)})
      #=> {:ok, %{agents: [%{name: "main", background: %{count: 1, groups: 2, …}, …}], …}}
  """
  @spec agents(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def agents(tracker, opts \\ []) do
    with {:ok, groups} <- groups(tracker, Keyword.get(opts, :groups, %{}), opts),
         do: call(tracker, {:tree, [all: opts[:all], groups: groups]}, opts)
  end

  defp groups(_tracker, readers, _opts) when map_size(readers) == 0, do: {:ok, %{}}

  defp groups(tracker, readers, opts) do
    with {:ok, view} <- view(tracker, Keyword.put(opts, :parts, [:agents])) do
      groups =
        for {{host, _name} = key, record} <- Tree.records(view),
            read = readers[host],
            is_function(read, 1),
            into: %{},
            do: {key, read.(record)}

      {:ok, groups}
    end
  end

  @doc """
  The recent tool calls of `agent` (a tree agent's name, or a subagent's `agent_id`), newest
  first, read from the view as `view/2` gives it (`CodingAgentFramework.Tracker.Tree.tool_calls/3`):
  each `%{id, name, started_at, ended_at, ms, duration_ms}` (`ms` is the transcript's result less its call, a batch's wait for calls sent together; `duration_ms` is the call's own time from its post-tool hook, nil with none). Options: `:timeout`, `limit:` (default 50) and
  `host:`. Bounded: a transcript's fold keeps at most 200 calls per agent and 50 subagents per
  session, so no call answers more.

      Tracker.tool_calls(tracker, "app-fix", limit: 10)
      #=> {:ok, [%{id: "toolu_…", name: "Bash", started_at: 1795…, ended_at: nil, ms: nil}, …]}
  """
  @spec tool_calls(GenServer.server(), String.t(), keyword) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def tool_calls(tracker, agent, opts \\ []),
    do: call(tracker, {:tool_calls, agent, Keyword.take(opts, [:limit, :host])}, opts)

  @doc "The sources `:unread`, or whose newest read is older than `bound` ms (`Fold.behind/3`)."
  @spec behind(GenServer.server(), non_neg_integer, keyword) ::
          {:ok, list} | {:refused, term} | {:unknown, term}
  def behind(tracker, bound, opts \\ []), do: call(tracker, {:behind, bound}, opts)

  @doc "Sends every held cue whose second has passed by the clock."
  @spec flush(GenServer.server(), keyword) :: :ok | {:refused, term} | {:unknown, term}
  def flush(tracker, opts \\ []), do: call(tracker, :flush, opts)

  defp call(tracker, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)

    try do
      GenServer.call(tracker, request, timeout)
    catch
      :exit, {:noproc, _} -> {:refused, :no_tracker}
      :exit, {:timeout, _} -> {:unknown, {:timeout, timeout}}
      :exit, {reason, _} -> {:unknown, {:exit, reason}}
    end
  end

  @impl true
  def init(opts) do
    state = %{
      sources: %{},
      fold: Fold.new(),
      notify: Keyword.get(opts, :notify, fn _ -> :ok end),
      clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
      timer: Keyword.get(opts, :timer, true),
      open_work: Keyword.get(opts, :open_work, []),
      last: %{},
      held: %{},
      armed: MapSet.new(),
      slow_read: Keyword.get(opts, :slow_read, @slow_read)
    }

    state = Enum.reduce(Keyword.get(opts, :sources, []), state, &add_source/2)
    {:ok, Enum.reduce(Map.keys(state.sources), state, &reload(&2, &1, :all, :first))}
  end

  # A source that cannot open is still shown, with its problem, rather than stopping the boot.
  defp add_source({module, opts}, state) do
    describe = module.describe(opts)
    fold = Fold.source(state.fold, describe.topic, describe.scope, describe.kind)

    case safe(fn -> module.open(opts) end) do
      {:ok, source} ->
        %{state | fold: fold, sources: Map.put(state.sources, describe.topic, {module, source})}

      other ->
        {fold, _} = Fold.read(fold, describe.topic, [], {:unknown, other})
        %{state | fold: fold}
    end
  end

  @impl true
  def handle_cast({:cue, %{topic: topic, ids: ids}}, state) when is_list(ids) do
    if Enum.all?(ids, &is_integer/1),
      do: {:noreply, cued(state, topic, ids)},
      else: {:noreply, cued(state, topic, :all)}
  end

  def handle_cast({:cue, %{topic: topic}}, state), do: {:noreply, cued(state, topic, :all)}
  def handle_cast({:cue, _}, state), do: {:noreply, state}

  def handle_cast({:read_mark, %{topic: topic, read_at: at}}, state),
    do: {:noreply, %{state | fold: Fold.mark(state.fold, topic, at)}}

  def handle_cast({:read_mark, _}, state), do: {:noreply, state}

  @impl true
  def handle_call({:view, kinds}, _from, state) do
    state = refresh(state)
    {:reply, {:ok, Fold.view(state.fold, state.clock.(), kinds)}, state}
  end

  # The tree and the tool calls are folded here from the kinds they read, so only their answer
  # is copied out. A fold that raises answers unknown and leaves the `Tracker` as it was.
  def handle_call({:tree, opts}, _from, state) do
    state = refresh(state)
    view = Fold.view(state.fold, state.clock.(), Tree.kinds())
    opts = Keyword.put(opts, :open_work, state.open_work)
    {:reply, safe(fn -> {:ok, Tree.agents(view, opts)} end), state}
  end

  def handle_call({:tool_calls, agent, opts}, _from, state) do
    state = refresh(state)
    view = Fold.view(state.fold, state.clock.(), Tree.kinds())
    {:reply, safe(fn -> Tree.tool_calls(view, agent, opts) end), state}
  end

  def handle_call({:behind, bound}, _from, state) do
    state = refresh(state)
    {:reply, {:ok, Fold.behind(state.fold, state.clock.(), bound)}, state}
  end

  def handle_call(:flush, _from, state),
    do: {:reply, :ok, Enum.reduce(Map.keys(state.held), state, &send_due(&2, &1))}

  @impl true
  def handle_info({:flush, topic}, state),
    do: {:noreply, send_due(%{state | armed: MapSet.delete(state.armed, topic)}, topic)}

  # Each source's newest read that wrote, which a read that changed no row does not cue; a quiet
  # reader's idle reads come as read marks instead (`read_mark/2`).
  defp refresh(state), do: Enum.reduce(Map.keys(state.sources), state, &changed(&2, &1, []))

  # A cue's read takes the ids a failed read left too (F-766, `TrackerCue.tla`): a cue is the
  # only word that a row changed, and that row may not be written again for a long time. A view
  # call's own read does not: while the store is busy each owed read could wait out the busy
  # bound, and the view shows the source's problem meanwhile.
  defp cued(state, topic, ids),
    do: changed(state, topic, owing(ids, Fold.owed(state.fold, topic)))

  defp owing(:all, _owed), do: :all
  defp owing(_ids, :all), do: :all
  defp owing(ids, owed), do: Enum.uniq(ids ++ owed)

  defp changed(state, topic, ids) do
    ids = if Fold.status(state.fold, topic) == :unread, do: :all, else: ids
    reload(state, topic, ids)
  end

  defp reload(state, topic, ids, at \\ :later) do
    case state.sources do
      %{^topic => {module, source}} ->
        began = now_us()
        outcome = safe(fn -> module.read(source, ids) end)
        read = now_us()
        failed(topic, ids, outcome)
        {fold, changed} = Fold.read(state.fold, topic, ids, outcome)
        if at == :first, do: slow(state, topic, outcome, read - began, now_us() - read)
        hold(%{state | fold: fold}, topic, changed)

      _ ->
        state
    end
  end

  # One line for a read that failed and so owes ids: the line that tells a stale row's cause.
  defp failed(_topic, [], _outcome), do: :ok
  defp failed(_topic, _ids, {:ok, _}), do: :ok
  defp failed(_topic, _ids, :unread), do: :ok

  defp failed(topic, ids, outcome) do
    owed =
      if ids == :all,
        do: "every row",
        else:
          "#{length(ids)} ids (#{inspect(Enum.take(ids, 10))}#{if length(ids) > 10, do: " …"})"

    Logger.warning("tracker: a read of #{topic} failed, #{owed} owed: #{inspect(outcome)}")
  end

  # One line for a first read past `slow_read`: the read is the query and the decode of its rows,
  # the fold is the view built from them.
  defp slow(state, topic, outcome, read, fold) do
    if read + fold > state.slow_read * 1_000 do
      Logger.warning(
        "tracker: the first read of #{topic} took #{div(read + fold, 1_000)} ms: " <>
          "read #{div(read, 1_000)} ms, fold #{div(fold, 1_000)} ms, #{rows(outcome)}"
      )
    end
  end

  defp rows({:ok, %{rows: rows}}) when is_list(rows), do: "#{length(rows)} rows"
  defp rows({:ok, %{rows: rows}}) when is_map(rows), do: "#{map_size(rows)} rows"
  defp rows(outcome), do: "no rows: #{inspect(outcome, limit: 5)}"

  defp now_us, do: System.monotonic_time(:microsecond)

  defp safe(fun) do
    fun.()
  rescue
    e -> {:unknown, {:raised, Exception.message(e)}}
  end

  defp hold(state, _topic, []), do: state

  defp hold(state, topic, changed) do
    {host, account} = state.fold.sources[topic].scope
    view = "tracker:#{host}:#{account}"

    held =
      Map.update(state.held, view, MapSet.new(changed), &MapSet.union(&1, MapSet.new(changed)))

    send_due(%{state | held: held}, view)
  end

  defp send_due(state, view) do
    now = state.clock.()
    last = state.last[view]

    cond do
      not Map.has_key?(state.held, view) ->
        state

      is_nil(last) or now - last >= @second ->
        state.notify.(%{topic: view, changed: Enum.sort(state.held[view])})
        %{state | held: Map.delete(state.held, view), last: Map.put(state.last, view, now)}

      state.timer and not MapSet.member?(state.armed, view) ->
        Process.send_after(self(), {:flush, view}, @second - (now - last))
        %{state | armed: MapSet.put(state.armed, view)}

      true ->
        state
    end
  end
end
