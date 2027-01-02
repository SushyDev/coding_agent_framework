defmodule CodingAgentFramework.Tracker do
  @moduledoc """
  The state views read: the fold (`CodingAgentFramework.Tracker.Fold`) of every reader's rows.

  The caller's supervision tree starts one `Tracker` per instance, with no name, and gives it
  its sources as `{module, opts}` (`CodingAgentFramework.Tracker.Source`), such as
  `{Tracker.TableSource, table: Registry.Table, db: path, host: "laptop", account: "work"}`.
  After its start it has every source read in full, so a restarted `Tracker` comes back from the
  tables alone. In full is what the views take: a table whose rows outgrow them answers those
  alone (`Intake`'s, `Intake.Table.shown/3`, F-318), and its later rows come by id.

  The start does not wait on those reads (F-866, `TrackerCue.tla`). Each source starts
  `:loading`, and one linked process (`CodingAgentFramework.Tracker.Loader`) reads them, the
  agents' first. A cue for a loading source is owed, and read once its rows are folded. A call
  that asks for a loading source answers `{:unknown, {:loading, topics}}`. A read that fails,
  runs past `load_timeout:` or loses its loader leaves its source failed: a call that asks for
  it answers `{:unknown, {:unread, topics}}`. Its next cue, or any call, starts a new loader and
  does not wait for it. A source with no table yet, or one that cannot open, is neither: a view
  shows it `:unread`.

  Once every source of a kind is loaded for the first time since the start, `notify` gets
  `%{topic: "tracker:loaded", part: kind}`, such as `part: :agents`. A view made on that cue is
  not answered `:loading` for the kind. An app asks again on it, and needs no timer.

  A reader's cue (`cue/2`, which `Cues` hands it for every topic) names a topic and
  row ids, integers or texts as its table has them; the `Tracker` re-reads those rows from the
  table by id, and `[]` names none. A cue is never the data, so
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
      iex> receive do: (%{topic: "tracker:loaded", part: part} -> part)
      :sessions
      iex> {:ok, view} = CodingAgentFramework.Tracker.view(tracker)
      iex> view[{"laptop", "work"}].age
      :unread
      iex> CodingAgentFramework.Tracker.behind(tracker, 60_000)
      {:ok, [{"registry:laptop:work", :unread}]}
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Tracker.{Fold, Loader, Tree}

  @second 1_000
  @timeout 5_000
  # A first read slower than this is worth a line: a call for its rows is refused until it ends.
  @slow_read 1_000
  # Past this, a source's first read is given up: a read that never returns would load for ever.
  @load_timeout 60_000
  # The order of the first reads: what an app lists its agents from, then the rest of the tree.
  @first Enum.uniq([:agents, :delegates] ++ Tree.kinds())
  @loaded "tracker:loaded"

  @doc """
  Starts a `Tracker`. Options: `sources:` (a list of `{module, opts}`), and optionally
  `notify:` (a function of one cue), `clock:` (a function answering ms of wall time, default
  `System.os_time(:millisecond)`; ages and the once-a-second limit are measured by it) and
  `timer: false` (no timer sends a held cue; the caller calls `flush/2`, as tests do),
  `open_work: [until_flags: [{program, flag}]]` (F-443; default `[]`): the programs, by their
  file's base name, whose `flag` takes whole seconds, so a background command of one names
  its end (`Tree.agents/2`; a call's own `timeout` always does),
  `heard:`, a function of a host's name that says whether the host is heard (`Tree.agents/2`), and
  `name:`, a `GenServer` name the caller gives so an app finds it (a `:via` of the instance's
  own registry; never a global one), and `slow_read:` (ms, default #{@slow_read}): a source
  whose first read at the start takes longer is logged, with its topic, the ms its read and its
  fold took, and its rows (F-856). `load_timeout:` (ms, default #{@load_timeout}) bounds each
  source's first read: past it the loader is killed, and that source is read last in the next.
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

  @doc "The topics the `Tracker` cues that an app may subscribe to, for `Cues`."
  @spec writes() :: [String.t()]
  def writes, do: [@loaded]

  @doc """
  The state per `{host, account}` (`Fold.view/3`), with each source's newest read re-read.
  Option `parts:`, a list of row kinds (`[:agents]`), builds and copies only those kinds' rows,
  each as the whole view has it (F-299): a large source a caller does not read, such as
  `Intake`'s events, is neither built nor copied to it. While a source of the asked kinds loads,
  it answers `{:unknown, {:loading, topics}}`, and once its load failed `{:unknown, {:unread,
  topics}}`: never a view without its rows (F-866). `agents/2` and `tool_calls/3` answer the same
  for the kinds of `Tree.kinds/0`.

  A `Stop` row of `:events` has its `data` cut to `{"background_tasks": [{"id", "type"}]}`, its
  shell tasks alone, and their ids under `shells` (F-935). `Intake`'s table keeps the whole
  input: read it there by the row's id (`Intake.Table.rows_by_id/2`). A post-tool row keeps its
  `data`, and gains `duration`, its call's `{tool_use_id, duration_ms}` or nil.

      Tracker.view(tracker, parts: [:agents])
      #=> {:ok, %{{"laptop", "agents"} => %{agents: [...], sources: %{...}, age: 120}, ...}}

  Option `rows:`, a list of `{topic, id}` as a cue names them, builds and copies only the agents
  those rows belong to, each with all its rows of the asked kinds (`Fold.view_of/4`; `Tracker.Join`
  says what belongs to whom). It answers `{:ok, %{view: view, missing: rows, past_bound: rows,
  joined: joined}}`:

  - `missing`: ids with no row now, deleted or never seen, which the `Tracker` cannot tell apart.
    For `Intake`'s events it means only that the `Tracker` holds no such row: its whole read
    takes the rows its views show (F-318), so an event it never showed is missing after a
    restart while it is still in its table.
  - `past_bound`: ids with no row in the `Tracker` of a source whose whole read is bounded by
    a count (F-917b: `Scheduler`'s leases and `Jobs`' jobs, kinds no view of `Tree.kinds/0`
    reads). Such a row may exist or not: the `Tracker` holds the rows the bound keeps and those
    its cues brought since. Read it by id from the source's own table (`Scheduler.lease/3`,
    `Jobs.Table.get/2`). An id of any other source is in `missing` when it has no row. A run
    that waits between two jobs keeps its last job here only while that job is among the 200
    newest ended jobs.
  - `joined`: each other named row, with the agent rows it belongs to now: `[]` for a row of no
    agent, such as an earlier session's or a lease.

  For a row of a `registry:` topic, name beside it the agent rows your last answer joined it to.
  A session file can pass from one agent to another, or to none, with no cue for the first, whose
  state then changes too. The `Tracker` does not know what each caller saw last.

  `sources` and `age` are every source's still, and `rows: []` answers them with no row. While
  the agents' source, or a named topic's, loads or has failed, it answers so even when `parts:`
  leaves that kind out. A topic no source has is `{:refused, {:unknown_topics, topics}}`.

      Tracker.view(tracker, rows: [{"transcripts:laptop:work", 7}], parts: Tracker.Tree.kinds())
      #=> {:ok, %{view: %{{"laptop", "agents"} => %{agents: [one], ...}, ...}, missing: [],
      #=>   joined: %{{"transcripts:laptop:work", 7} => [{"sessions:laptop", 3}]}}}
  """
  @spec view(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def view(tracker, opts \\ []) do
    kinds = Keyword.get(opts, :parts, :all)

    case Keyword.fetch(opts, :rows) do
      :error -> call(tracker, {:view, kinds}, opts)
      {:ok, rows} -> if rows?(rows), do: call(tracker, {:view_of, kinds, rows}, opts), else: bad()
    end
  end

  defp rows?(rows), do: is_list(rows) and Enum.all?(rows, &match?({t, _id} when is_binary(t), &1))
  defp bad, do: {:refused, {:bad, :rows}}

  @doc """
  The tree, read from the view as `view/2` gives it (`CodingAgentFramework.Tracker.Tree`).
  Options: `:timeout`, `all: true` to keep the delegates that ended, `hosts: false` to leave out the agents on
  other hosts, and `groups:`, a map of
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
         do: call(tracker, {:tree, [groups: groups] ++ Keyword.take(opts, [:all, :hosts])}, opts)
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
    # The loader is linked, so it ends with the `Tracker`; its own death is handled below.
    Process.flag(:trap_exit, true)

    state = %{
      order: [],
      load: nil,
      load_timeout: Keyword.get(opts, :load_timeout, @load_timeout),
      late: [],
      told: MapSet.new(),
      sources: %{},
      fold: Fold.new(),
      notify: Keyword.get(opts, :notify, fn _ -> :ok end),
      clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
      timer: Keyword.get(opts, :timer, true),
      open_work: Keyword.get(opts, :open_work, []),
      heard: opts[:heard],
      last: %{},
      held: %{},
      armed: MapSet.new(),
      slow_read: Keyword.get(opts, :slow_read, @slow_read)
    }

    state = Enum.reduce(Keyword.get(opts, :sources, []), state, &add_source/2)
    {:ok, state |> load(Enum.reverse(state.order)) |> tell()}
  end

  # With its exits trapped, a normal stop would leave the loader reading for nobody.
  @impl true
  def terminate(_reason, %{load: nil}), do: :ok
  def terminate(_reason, %{load: load}), do: Process.exit(load.pid, :kill)

  # A source that cannot open is still shown, with its problem, rather than stopping the boot.
  defp add_source({module, opts}, state) do
    describe = module.describe(opts)
    bounded = Map.get(describe, :bounded, false)
    fold = Fold.source(state.fold, describe.topic, describe.scope, describe.kind, bounded)

    case safe(fn -> module.open(opts) end) do
      {:ok, source} ->
        sources = Map.put(state.sources, describe.topic, {module, source, opts})
        %{state | fold: fold, sources: sources, order: [describe.topic | state.order]}

      other ->
        {fold, _} = Fold.read(fold, describe.topic, [], {:unknown, other})
        %{state | fold: fold}
    end
  end

  @impl true
  def handle_cast({:cue, %{topic: topic, ids: ids}}, state) when is_list(ids) do
    # A table's ids are integers or, as `Jobs`' are, texts (F-905).
    if Enum.all?(ids, &(is_integer(&1) or is_binary(&1))),
      do: {:noreply, cued(state, topic, ids)},
      else: {:noreply, cued(state, topic, :all)}
  end

  def handle_cast({:cue, %{topic: topic}}, state), do: {:noreply, cued(state, topic, :all)}
  def handle_cast({:cue, _}, state), do: {:noreply, state}

  def handle_cast({:read_mark, %{topic: topic, read_at: at}}, state),
    do: {:noreply, %{state | fold: Fold.mark(state.fold, topic, at)}}

  def handle_cast({:read_mark, _}, state), do: {:noreply, state}

  @impl true
  def handle_call({:view, kinds}, _from, state),
    do: answer(state, kinds, &{:ok, Fold.view(&1.fold, &1.clock.(), kinds)})

  def handle_call({:view_of, kinds, rows}, _from, state) do
    case Fold.needs(state.fold, kinds, rows) do
      {:ok, needs} ->
        answer(state, needs, &{:ok, Fold.view_of(&1.fold, &1.clock.(), kinds, rows)})

      refused ->
        {:reply, refused, state}
    end
  end

  # The tree and the tool calls are folded here from the kinds they read, so only their answer
  # is copied out. A fold that raises answers unknown and leaves the `Tracker` as it was.
  def handle_call({:tree, opts}, _from, state) do
    now = state.clock.()
    opts = opts ++ [open_work: state.open_work, heard: state.heard, now: now]

    answer(state, Tree.kinds(), fn state ->
      view = Fold.view(state.fold, now, Tree.kinds())
      safe(fn -> {:ok, Tree.agents(view, opts)} end)
    end)
  end

  def handle_call({:tool_calls, agent, opts}, _from, state) do
    answer(state, Tree.kinds(), fn state ->
      view = Fold.view(state.fold, state.clock.(), Tree.kinds())
      safe(fn -> Tree.tool_calls(view, agent, opts) end)
    end)
  end

  def handle_call({:behind, bound}, _from, state),
    do: answer(state, [], &{:ok, Fold.behind(&1.fold, &1.clock.(), bound)})

  def handle_call(:flush, _from, state),
    do: {:reply, :ok, Enum.reduce(Map.keys(state.held), state, &send_due(&2, &1))}

  @impl true
  def handle_info({:flush, topic}, state),
    do: {:noreply, send_due(%{state | armed: MapSet.delete(state.armed, topic)}, topic)}

  # The loader's rows, and in the same step the ids cued during its read, which the rows may
  # predate. A source with no table is asked once more, as its first rows may have come since.
  def handle_info({:loaded, pid, topic, outcome, us}, %{load: %{pid: pid} = load} = state) do
    owed = Fold.owed(state.fold, topic)
    began = now_us()
    state = fold(%{state | load: arm(%{load | rest: tl(load.rest)}, state)}, topic, :all, outcome)
    slow(state, topic, outcome, us, now_us() - began)

    state =
      case Fold.status(state.fold, topic) do
        :read when owed == [] -> state
        :failed -> state
        _ -> changed(state, topic, owed)
      end

    {:noreply, tell(%{state | late: state.late -- [topic]})}
  end

  # The source being read took too long. The loader's exit, below, fails what it did not read.
  def handle_info({:load_timeout, token}, %{load: %{token: token} = load} = state) do
    Process.exit(load.pid, :kill)
    {:noreply, %{state | load: %{load | timed_out: List.first(load.rest)}}}
  end

  def handle_info({:load_timeout, _token}, state), do: {:noreply, state}

  # The loader ended. What it sent came first, so a source it left has no rows coming. The one it
  # was reading goes last in the next load, or it would keep the others from loading every time.
  def handle_info({:EXIT, pid, reason}, %{load: %{pid: pid} = load} = state) do
    Process.cancel_timer(load.timer)
    state = %{state | load: nil}

    state =
      case load.rest do
        [] ->
          state

        [reading | others] ->
          why =
            if load.timed_out == reading,
              do: {:load_timeout, state.load_timeout},
              else: {:exit, reason}

          state = %{state | late: (state.late -- [reading]) ++ [reading]}
          state = fold(state, reading, :all, {:unknown, why})
          Enum.reduce(others, state, &fold(&2, &1, :all, {:unknown, {:not_loaded, reading, why}}))
      end

    {:noreply, tell(state)}
  end

  # Another linked process: it ends the `Tracker` as it would with no exit trapped.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  # Starts a loader of `topics`, unless one runs: there is one at most. It opens connections of
  # its own, so this returns at once.
  defp load(%{load: nil} = state, [_ | _] = topics) do
    topics = Enum.sort_by(topics, &rank(state, &1))

    pid =
      Loader.start_link(
        for topic <- topics,
            {module, _source, opts} = state.sources[topic],
            do: {topic, module, opts}
      )

    load = %{pid: pid, rest: topics, timer: nil, token: nil, timed_out: nil}

    %{
      state
      | fold: Enum.reduce(topics, state.fold, &Fold.loading(&2, &1)),
        load: arm(load, state)
    }
  end

  defp load(state, _topics), do: state

  # A cue or a call loads the failed sources again; nothing else does, so a loader that dies each
  # time is started no more often than somebody asks.
  defp load_failed(%{load: nil} = state),
    do:
      load(
        state,
        Enum.filter(Enum.reverse(state.order), &(Fold.status(state.fold, &1) == :failed))
      )

  defp load_failed(state), do: state

  # Sources of one rank keep the order they were given in, as `sort_by` is stable.
  defp rank(state, topic) do
    kind = state.fold.sources[topic].kind

    {Enum.find_index(state.late, &(&1 == topic)) || -1,
     Enum.find_index(@first, &(&1 == kind)) || length(@first)}
  end

  # The bound of the read the loader is at now, from the moment its last outcome was taken.
  defp arm(load, state) do
    if load.timer, do: Process.cancel_timer(load.timer)
    token = make_ref()
    timer = Process.send_after(self(), {:load_timeout, token}, state.load_timeout)
    %{load | timer: timer, token: token}
  end

  # One cue per kind, the first time none of its sources is loading or failed.
  defp tell(state) do
    kinds = state.fold.sources |> Map.values() |> Enum.map(& &1.kind) |> Enum.uniq()

    new =
      Enum.filter(kinds, &(&1 not in state.told and Fold.unready(state.fold, [&1]) == nil))

    Enum.each(new, &state.notify.(%{topic: @loaded, part: &1}))
    %{state | told: Enum.into(new, state.told)}
  end

  # Answers a call for `kinds`: why they cannot be read yet, or what `fun` makes of the state.
  defp answer(state, kinds, fun) do
    case Fold.unready(state.fold, kinds) do
      nil ->
        state = refresh(state)
        {:reply, fun.(state), load_failed(state)}

      why ->
        {:reply, {:unknown, why}, load_failed(state)}
    end
  end

  # Each source's newest read that wrote, which a read that changed no row does not cue; a quiet
  # reader's idle reads come as read marks instead (`read_mark/2`).
  defp refresh(state) do
    for topic <- Map.keys(state.sources),
        Fold.status(state.fold, topic) in [:read, :unread],
        reduce: state,
        do: (state -> changed(state, topic, []))
  end

  # A cue's read takes the ids a failed read left too (F-766, `TrackerCue.tla`): a cue is the
  # only word that a row changed, and that row may not be written again for a long time. A view
  # call's own read does not: while the store is busy each owed read could wait out the busy
  # bound, and the view shows the source's problem meanwhile.
  # A source still loading owes them until its rows are folded: read now, those older rows would
  # replace them.
  defp cued(state, topic, ids) do
    case Fold.status(state.fold, topic) do
      :loading -> %{state | fold: Fold.owe(state.fold, topic, ids)}
      :failed -> load_failed(state)
      _ -> changed(state, topic, owing(ids, Fold.owed(state.fold, topic)))
    end
  end

  defp owing(:all, _owed), do: :all
  defp owing(_ids, :all), do: :all
  defp owing(ids, owed), do: Enum.uniq(ids ++ owed)

  defp changed(state, topic, ids) do
    ids = if Fold.status(state.fold, topic) == :unread, do: :all, else: ids
    reload(state, topic, ids)
  end

  defp reload(state, topic, ids) do
    case state.sources do
      %{^topic => {module, source, _opts}} ->
        fold(state, topic, ids, safe(fn -> module.read(source, ids) end))

      _ ->
        state
    end
  end

  defp fold(state, topic, ids, outcome) do
    failed(topic, ids, outcome)
    {fold, changed} = Fold.read(state.fold, topic, ids, outcome)
    hold(%{state | fold: fold}, topic, changed)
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

  # One line for a first read past `slow_read`: the read is the loader's open, query and decode of
  # its rows, the fold is the view built from them here.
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
