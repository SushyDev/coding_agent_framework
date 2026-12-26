defmodule CodingAgentFramework.Waits do
  @moduledoc """
  Holds what agents wait for (F-888, `model/tla/HeldWait.tla`), one process per host. An agent
  that waits in a shell of its own session keeps that session from a move. A held wait is a row,
  so the agent ends its turn, and is woken once by one message when the wait ends.

  **What can be waited on** is the start option `kinds:`, a map of a kind's name to:

    * `take:`, a function of the ask's `on`. It makes the key to wait by, and reads once:
      `{:ok, key}` when the thing runs, `{:ended, text}`, `{:refused, reason}` or
      `{:unknown, reason}`. A key is a text that names one thing for good, such as a pid with its
      start time.
    * `read:`, a function of all open keys of the kind, `%{key => mark}`. It answers
      `%{key => says}`, where `says` is `:open`, `{:open, mark}`, `{:open, mark, said}`,
      `{:ended, text}`, `:gone` (its record is no longer there) or `{:unknown, reason}`. A `mark`
      is a text kept for the next read of that key, nil before the first. `said` is a text that
      `list/3` shows as what the read said, and that an end by `until` repeats.
    * `needs:`, the names an `on` of this kind must also carry (none by default).
    * `cues:`, the topics after whose cues the kind is read at once (none by default).

  `CodingAgentFramework.Waits.Kinds` makes the framework's own: `run`, `job`, `pid`,
  `line` and `service`.
  `CodingAgentFramework.Waits.Kind` is what an embedding app's module implements for one more.

  **Reads.** Each kind has one read at a time, in a process of its own with a bound of
  `timeout:`. A kind that hangs or raises has no answer for its own keys, and delays no other
  kind. A kind is read at the start, after its cues and at every `interval:`. A cue only makes a
  read come sooner: no end depends on one.

  **An end** is one write, on a row that is still open:

  | `state` | When |
  |---|---|
  | `ended` | A read said so |
  | `expired` | It was open at a read that began after `until`. Nothing is stopped |
  | `unknown` | Its record is gone, or a read that began after `until` had no answer |
  | `canceled` | `cancel/4`, or its agent ended for good |

  So a wait ends up to one `interval:` and one `timeout:` after its `until`.

  **The wake** is told through `tell:` under the key `wait:<host>:<id>`. The key names the host,
  since each host has its own rows and a session may move between hosts. Only `{:ok, _}` marks
  the row told. After any other answer, a raise or no answer in time, it is told again at the
  next `interval:`, under the same key, so `Mailbox` stores it once.
  """
  use GenServer

  require Logger

  alias CodingAgentFramework.Store.{Queued, Skip}
  alias CodingAgentFramework.Waits.Table

  @interval 30_000
  @timeout 5_000
  @cap 20
  @longest 24 * 60 * 60_000
  @keep 7 * 24 * 60 * 60_000
  @note 500
  @call 30_000

  @doc """
  Starts the part. Options: `db:` (the file of its table), `host:`, `kinds:` (see the module
  doc), `tell:`, a function of an agent's name, a text and a key that answers as
  `Mailbox.notify/4`, and `ended:`, a function of agents' names that answers `{:ok, names}`,
  those that ended for good. Their open waits are canceled, and no wake is told to them.

  Optionally, in ms: `interval:` (#{@interval}: between two reads of an open wait), `timeout:`
  (#{@timeout}: for one call of any function above), `longest:` (a day: the longest wait) and
  `keep:` (7 days: how long an ended wait's row is kept). `cap:` (#{@cap}) is how many open waits
  an agent may have. `notify:` is a function of one cue, `clock:` gives wall-clock ms, and
  `name:` is the process's, a `:via` name of the instance.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  Holds a wait for `agent`. `ask` has `on:` (a map with the kind's name, such as
  `%{"run" => "run-7"}`), `timeout:` in ms, and optionally `note:`, the agent's own words of at
  most #{@note} characters, which its wake repeats. A part of the framework that asks for the agent,
  as a move does, names itself in `holder:`.

  | Answer | When |
  |---|---|
  | `{:ok, {:held, %{id: id, on: on, until: until}}}` | The wait is stored. A wake follows |
  | `{:ok, {:ended, %{on: on, text: text}}}` | It has ended already. No wake follows |
  | `{:refused, {:no_kind, kinds}}` | `on` names none of `kinds`, or more than one |
  | `{:refused, {:needs, names}}` | `on` lacks these |
  | `{:refused, {:bad, field}}` | `:on`, `:timeout`, `:note` or `:holder` is out of shape |
  | `{:refused, {:too_many, cap}}` | The agent has `cap` open waits |
  | `{:refused, reason}` | The kind's own, such as no such run |
  | `{:unknown, reason}` | No answer. Ask again: it makes no second wait for the same key |

  An agent has one open wait for a thing. Asked again, it answers the first one's `id` and
  `until`, and takes no new `timeout:` or `note:`. Where a `holder:` had asked, the agent's own ask
  makes that wait its own, with its `timeout:` and `note:`.

      Waits.ask(waits, "app-main", %{on: %{"run" => "run-7"}, timeout: 3_600_000})
      #=> {:ok, {:held, %{id: 7, on: %{"run" => "run-7"}, until: 1_795_255_200_000}}}
  """
  @spec ask(GenServer.server(), String.t(), map, keyword) ::
          {:ok, {:held | :ended, map}} | {:refused, term} | {:unknown, term}
  def ask(waits, agent, ask, opts \\ []), do: call(waits, {:ask, agent, ask}, opts)

  @doc """
  The open waits, oldest first: `agent`'s, or every agent's. `holder` is the part that asked for the
  agent, or nil. `last_read` is what the last read
  said and when, nil when none landed since this part's start.

      Waits.list(waits, "app-main")
      #=> {:ok, [%{id: 7, agent: "app-main", on: %{"run" => "run-7"}, note: nil, holder: nil,
      #     asked_at: 1_795_251_600_000, until: 1_795_255_200_000,
      #     last_read: %{at: 1_795_251_630_000, said: "open"}}]}
  """
  @spec list(GenServer.server(), String.t() | nil, keyword) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def list(waits, agent \\ nil, opts \\ []), do: call(waits, {:list, agent}, opts)

  @doc """
  The ids of the waits whose end `agent` is still to be told, oldest first (F-938): the open ones,
  and each that ended with its wake not known to be stored.

      Waits.due(waits, "app-fix")
      #=> {:ok, [7]}
  """
  @spec due(GenServer.server(), String.t(), keyword) ::
          {:ok, [integer]} | {:refused, term} | {:unknown, term}
  def due(waits, agent, opts \\ []), do: call(waits, {:due, agent}, opts)

  @doc """
  Cancels wait `id`, and stops nothing it waited on. `by` is `{:agent, name}`, the wait's own
  agent, and then no wake follows. Nor does one for `{:holder, name}`, the part that asked for the
  agent; a wait the agent made its own is `:not_yours` to it. Or it is `{:operator, name}`: that
  wakes the agent, which may have ended its turn on this wait. Answers `{:ok, {:canceled, id}}`, or `{:refused, reason}` with
  `:no_wait`, `:not_yours` or `:ended`.

      Waits.cancel(waits, 7, {:agent, "app-main"})
      #=> {:ok, {:canceled, 7}}
  """
  @spec cancel(GenServer.server(), integer, {:agent | :holder | :operator, String.t()}, keyword) ::
          {:ok, {:canceled, integer}} | {:refused, term} | {:unknown, term}
  def cancel(waits, id, {who, _} = by, opts \\ []) when who in [:agent, :holder, :operator],
    do: call(waits, {:cancel, id, by}, opts)

  defp call(waits, request, opts) do
    GenServer.call(waits, request, Keyword.get(opts, :timeout, @call))
  catch
    :exit, {:noproc, _} -> {:refused, :no_waits}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @call)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc "Asks for a read of the kinds that name the cue's topic, without waiting for it."
  @spec cue(pid, map) :: :ok
  def cue(waits, %{topic: topic}) do
    send(waits, {:cue, topic})
    :ok
  end

  @doc """
  What it reads, for `Cues`: the topics its `kinds` name.

      iex> none = fn _ -> %{} end
      iex> kinds = %{"run" => %{take: none, read: none, cues: ["runs"]}, "pid" => %{take: none, read: none}}
      iex> CodingAgentFramework.Waits.reads(kinds).topics
      ["runs"]
  """
  @spec reads(map) :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads(kinds) do
    topics = for {_, kind} <- kinds, topic <- Map.get(kind, :cues, []), uniq: true, do: topic
    %{topics: topics, cue: &cue/2}
  end

  @doc "The topics of the cues it writes: `waits`, with the ids of the rows that changed."
  @spec writes() :: [String.t()]
  def writes, do: ~w(waits)

  # Each function it is given runs in a linked process, so none outlives this part.
  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    kinds = Keyword.fetch!(opts, :kinds)

    with true <- Enum.all?(kinds, &kind?/1) || {:refused, {:bad, :kinds}},
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)) do
      s = %{
        db: db,
        host: Keyword.fetch!(opts, :host),
        kinds: kinds,
        tell: Keyword.fetch!(opts, :tell),
        ended: Keyword.fetch!(opts, :ended),
        interval: Keyword.get(opts, :interval, @interval),
        timeout: Keyword.get(opts, :timeout, @timeout),
        longest: Keyword.get(opts, :longest, @longest),
        keep: Keyword.get(opts, :keep, @keep),
        cap: Keyword.get(opts, :cap, @cap),
        notify: Keyword.get(opts, :notify) || fn _cue -> :ok end,
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        # Each call under way, by its task's ref: `{:take | :read | :tell | :ended, name, data}`.
        tasks: %{},
        # The kinds asked for again while their read was under way.
        again: MapSet.new(),
        # What the last read of each open wait said, by its id.
        last: %{},
        # The waits whose failed wake is in the log already.
        warned: MapSet.new()
      }

      {:ok, s, {:continue, :look}}
    else
      {_, reason} -> {:stop, reason}
    end
  end

  defp kind?({name, %{take: take, read: read}}),
    do: is_binary(name) and is_function(take, 1) and is_function(read, 1)

  defp kind?(_), do: false

  @impl true
  def handle_continue(:look, s), do: {:noreply, look(s)}

  @impl true
  def handle_call({:ask, agent, ask}, from, s) do
    case checked(s, ask) do
      {:ok, ask} ->
        for = {:take, from, Map.put(ask, :agent, agent)}
        {:noreply, start(s, for, s.kinds[ask.kind].take, [ask.on])}

      refused ->
        {:reply, refused, s}
    end
  end

  def handle_call({:list, agent}, _from, s) do
    Skip.call(s, fn ->
      rows = Table.open_rows(s.db, s.host)
      {:reply, {:ok, for(row <- rows, agent in [nil, row.agent], do: shown(s, row))}, s}
    end)
  end

  def handle_call({:due, agent}, _from, s) do
    Skip.call(s, fn ->
      rows = Table.open_rows(s.db, s.host) ++ Table.owed(s.db, s.host)
      {:reply, {:ok, Enum.sort(for(%{agent: ^agent, id: id} <- rows, do: id))}, s}
    end)
  end

  def handle_call({:cancel, id, by}, _from, s) do
    Skip.call(s, fn ->
      case {is_integer(id) && Table.row(s.db, s.host, id), by} do
        {none, _} when none in [nil, false] ->
          {:reply, {:refused, :no_wait}, s}

        {%{agent: agent}, {:agent, name}} when agent != name ->
          {:reply, {:refused, :not_yours}, s}

        {%{holder: holder}, {:holder, name}} when holder != name ->
          {:reply, {:refused, :not_yours}, s}

        {%{state: "waiting"} = row, {who, name}} ->
          text = "was canceled by #{name}. What it waited on was not stopped."
          quiet = if who != :operator, do: "quiet"
          {:reply, {:ok, {:canceled, id}}, finish(s, row, "canceled", text, quiet)}

        _ended ->
          {:reply, {:refused, :ended}, s}
      end
    end)
  end

  @impl true
  def handle_info(:look, s), do: {:noreply, look(s)}

  def handle_info({:cue, topic}, s) do
    Queued.take({:cue, topic})
    names = for {name, kind} <- s.kinds, topic in Map.get(kind, :cues, []), do: name
    {:noreply, read_kinds(s, names)}
  end

  def handle_info({:again, name}, s), do: {:noreply, read_kinds(s, [name])}

  def handle_info({ref, answer}, s) when is_map_key(s.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, land(s, ref, answer)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, s) when is_map_key(s.tasks, ref),
    do: {:noreply, land(s, ref, {:unknown, {:exit, reason}})}

  # An answer that came with the bound counts. Else its process is killed, and has none.
  def handle_info({:late, ref}, s) when is_map_key(s.tasks, ref) do
    case Task.shutdown(s.tasks[ref].task, :brutal_kill) do
      {:ok, answer} -> {:noreply, land(s, ref, answer)}
      _none -> {:noreply, land(s, ref, {:unknown, {:timeout, s.timeout}})}
    end
  end

  # The bound of a call that landed, and the exit of its process.
  def handle_info({:late, _ref}, s), do: {:noreply, s}
  def handle_info({:EXIT, _pid, _reason}, s), do: {:noreply, s}

  # An ask's shape, before its kind is called.
  defp checked(s, %{on: %{} = on, timeout: timeout} = ask) do
    {note, holder} = {Map.get(ask, :note), Map.get(ask, :holder)}
    names = for {name, _} <- s.kinds, is_map_key(on, name), do: name
    needs = for [name] <- [names], do: Map.get(s.kinds[name], :needs, []) -- Map.keys(on)

    cond do
      length(names) != 1 ->
        {:refused, {:no_kind, s.kinds |> Map.keys() |> Enum.sort()}}

      needs != [[]] ->
        {:refused, {:needs, hd(needs)}}

      not (is_integer(timeout) and timeout in 1..s.longest) ->
        {:refused, {:bad, :timeout}}

      not (note == nil or (is_binary(note) and String.length(note) <= @note)) ->
        {:refused, {:bad, :note}}

      not (holder == nil or is_binary(holder)) ->
        {:refused, {:bad, :holder}}

      true ->
        {:ok, %{on: on, kind: hd(names), timeout: timeout, note: note, holder: holder}}
    end
  end

  defp checked(_s, ask),
    do: {:refused, {:bad, if(is_map_key(ask, :timeout), do: :on, else: :timeout)}}

  # The interval's work. The rows are read before anything starts, so a busy store skips it whole.
  defp look(s) do
    Process.send_after(self(), :look, s.interval)

    Skip.tick(__MODULE__, s, fn s ->
      Table.prune(s.db, s.host, s.clock.() - s.keep)
      {open, owed} = {Table.open_rows(s.db, s.host), Table.owed(s.db, s.host)}
      agents = for row <- open ++ owed, uniq: true, do: row.agent
      s = %{s | last: Map.take(s.last, Enum.map(open, & &1.id))}
      s = Enum.reduce(owed, s, &tell(&2, &1))

      s =
        open
        |> Enum.group_by(& &1.kind)
        |> Enum.reduce(s, fn {k, rows}, s -> read(s, k, rows) end)

      if agents == [] or under_way?(s, :ended, :agents),
        do: s,
        else: start(s, {:ended, :agents, agents}, s.ended, [agents])
    end)
  end

  defp read_kinds(s, names) do
    Skip.tick(__MODULE__, s, fn s ->
      rows = s.db |> Table.open_rows(s.host) |> Enum.group_by(& &1.kind)
      Enum.reduce(names, s, &read(&2, &1, Map.get(rows, &1, [])))
    end)
  end

  # Spec action ReadBegins. Whether each bound has passed is noted before the read looks at
  # anything. A mark holds for its key, whoever waits: the oldest wait's was read furthest.
  defp read(s, _name, []), do: s

  defp read(s, name, rows) do
    if under_way?(s, :read, name) do
      %{s | again: MapSet.put(s.again, name)}
    else
      now = s.clock.()
      rows = for row <- rows, do: Map.put(row, :late, now >= row.until)
      marks = for row <- Enum.reverse(rows), into: %{}, do: {row.key, row.mark}
      # A restart may have dropped a kind that still has open waits.
      kind = Map.get(s.kinds, name, %{read: fn _marks -> {:unknown, :no_kind} end})
      start(s, {:read, name, rows}, kind.read, [marks])
    end
  end

  # Spec action Tell. Its answer is noted apart, in `land/3`.
  defp tell(s, row) do
    if under_way?(s, :tell, row.id) do
      s
    else
      note = if row.note, do: "\nYour note: #{row.note}", else: ""
      text = "Wait #{row.id} on #{row.awaited} #{row.text}#{note}"
      start(s, {:tell, row.id, row}, s.tell, [row.agent, text, "wait:#{s.host}:#{row.id}"])
    end
  end

  defp under_way?(s, what, name),
    do: Enum.any?(s.tasks, &match?({_, %{for: {^what, ^name, _}}}, &1))

  # The function and its arguments are handed over apart, so no process copies the whole state.
  defp start(s, for, fun, args) do
    task = Task.async(fn -> safely(fun, args) end)
    timer = Process.send_after(self(), {:late, task.ref}, s.timeout)
    put_in(s.tasks[task.ref], %{for: for, task: task, timer: timer})
  end

  defp safely(fun, args) do
    apply(fun, args)
  catch
    kind, reason -> {:unknown, {:raised, Exception.format_banner(kind, reason, __STACKTRACE__)}}
  end

  defp land(s, ref, answer) do
    {%{for: for, timer: timer}, s} = pop_in(s.tasks[ref])
    Process.cancel_timer(timer)
    landed(s, for, answer)
  end

  defp landed(s, {:take, from, ask}, answer) do
    {reply, s} =
      case answer do
        {:ok, key} when is_binary(key) -> hold(s, ask, key)
        {:ended, text} when is_binary(text) -> {{:ok, {:ended, %{on: ask.on, text: text}}}, s}
        {says, _} when says in [:refused, :unknown] -> {answer, s}
        _ -> {{:unknown, :bad_answer}, s}
      end

    GenServer.reply(from, reply)
    s
  end

  defp landed(s, {:read, name, rows}, answer) do
    s =
      Skip.tick(__MODULE__, s, fn s ->
        {_, s} = Skip.steps(__MODULE__, s, rows, &take_read(&2, &1, says(answer, &1.key)))
        s
      end)

    if name in s.again, do: send(self(), {:again, name})
    %{s | again: MapSet.delete(s.again, name)}
  end

  defp landed(s, {:tell, id, row}, {:ok, _stored}) do
    Skip.tick(__MODULE__, s, fn s ->
      Table.told(s.db, id, "told")
      changed(%{s | warned: MapSet.delete(s.warned, row.id)}, [id])
    end)
  end

  defp landed(s, {:tell, id, row}, answer) do
    if id not in s.warned do
      Logger.warning("the wake of wait #{id} of #{row.agent} is told again: #{inspect(answer)}")
    end

    %{s | warned: MapSet.put(s.warned, id)}
  end

  defp landed(s, {:ended, :agents, asked}, {:ok, ended}) when is_list(ended) do
    Skip.tick(__MODULE__, s, fn s ->
      lose = fn agent, s -> changed(s, Table.lose(s.db, s.host, agent, s.clock.())) end
      {_, s} = Skip.steps(__MODULE__, s, Enum.filter(asked, &(&1 in ended)), lose)
      s
    end)
  end

  # Not known, so nobody is taken as ended. It is asked again at the next look.
  defp landed(s, {:ended, :agents, _asked}, _unknown), do: s

  # Spec action Ask. The row is stored before the answer.
  defp hold(s, ask, key) do
    stored =
      Skip.write(__MODULE__, s, fn ->
        mine = for row <- Table.open_rows(s.db, s.host), row.agent == ask.agent, do: row

        case Enum.find(mine, &(&1.kind == ask.kind and &1.key == key)) do
          nil when length(mine) >= s.cap -> {:refused, {:too_many, s.cap}}
          nil -> add(s, ask, key)
          %{holder: by} = row when by != nil and ask.holder == nil -> taken(s, row, ask)
          row -> {:first, row}
        end
      end)

    case stored do
      {:ok, {:new, row}} -> {held(row), s |> looked(row, "open") |> changed([row.id])}
      {:ok, {:taken, row}} -> {held(row), changed(s, [row.id])}
      {:ok, {:first, row}} -> {held(row), s}
      {:ok, refused} -> {refused, s}
      {:busy, s} -> {{:unknown, :store_busy}, s}
    end
  end

  # Spec action AskAgain: what was held for the agent is its own from here on.
  defp taken(s, row, ask) do
    until = s.clock.() + ask.timeout
    Table.take(s.db, row.id, ask.note, until)
    {:taken, %{row | holder: nil, note: ask.note, until: until}}
  end

  defp add(s, ask, key) do
    now = s.clock.()

    row = %{
      host: s.host,
      agent: ask.agent,
      kind: ask.kind,
      key: key,
      awaited: JSON.encode!(ask.on),
      note: ask.note,
      holder: ask.holder,
      asked_at: now,
      until: now + ask.timeout
    }

    {:new, Map.put(row, :id, Table.add(s.db, row))}
  end

  defp held(row),
    do: {:ok, {:held, %{id: row.id, on: JSON.decode!(row.awaited), until: row.until}}}

  defp says(%{} = answers, key), do: Map.get(answers, key, {:unknown, :not_answered})
  defp says({:unknown, _} = unknown, _key), do: unknown
  defp says(_, _key), do: {:unknown, :bad_answer}

  # Spec action ReadLands. Only a read that began after the bound (`late`) may end a wait by it.
  defp take_read(s, row, says) do
    case says do
      {:ended, text} when is_binary(text) ->
        finish(s, row, "ended", "ended. #{text}")

      :gone ->
        finish(s, row, "unknown", "has no known end: its record is gone.")

      open when open == :open or (is_tuple(open) and elem(open, 0) == :open) ->
        {mark, said} =
          case open do
            {:open, mark, said} when is_binary(said) -> {mark, said}
            {:open, mark} -> {mark, "open"}
            _ -> {nil, "open"}
          end

        if row.late do
          text = "is still open, and its time has passed. Nothing was stopped."
          more = if said == "open", do: "", else: " Its last read said: #{said}."
          finish(s, row, "expired", text <> more)
        else
          if is_binary(mark) and mark != row.mark, do: Table.mark(s.db, row.id, mark)
          looked(s, row, said)
        end

      other ->
        reason = with({:unknown, reason} <- other, do: reason, else: (_ -> :bad_answer))
        said = "no answer: #{if is_binary(reason), do: reason, else: inspect(reason)}"

        if row.late,
          do: finish(s, row, "unknown", "has no known end: its time has passed, with #{said}."),
          else: looked(s, row, said)
    end
  end

  defp looked(s, row, said), do: put_in(s.last[row.id], %{at: s.clock.(), said: said})

  # The row ends first, then its wake is told. One that a cancel or a read ended before stays.
  defp finish(s, row, state, text, told \\ nil) do
    fields = [state: state, text: text, ended_at: s.clock.(), told: told]

    cond do
      not Table.finish(s.db, row.id, fields) -> s
      told -> changed(s, [row.id])
      true -> s |> changed([row.id]) |> tell(Map.merge(row, Map.new(fields)))
    end
  end

  defp changed(s, []), do: s

  defp changed(s, ids) do
    s.notify.(%{topic: "waits", ids: ids})
    s
  end

  defp shown(s, row) do
    row
    |> Map.take(~w(id agent note holder asked_at until)a)
    |> Map.merge(%{on: JSON.decode!(row.awaited), last_read: s.last[row.id]})
  end
end
