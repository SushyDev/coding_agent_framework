defmodule CodingAgentFramework.Delegates.HostReports do
  @moduledoc """
  Tells the parent of each delegate on another host its report, or that none came (F-891, unit 7f;
  `model/tla/HostReport.tla`). One process per instance. It reads what the link stored, `host_turns` and
  `host_seats`, and stores what `HostReports.Rules` answers in `CodingAgentFramework.Mailbox`.

  A pass takes each start that has a turn it did not read, or that is not reported yet, or whose report is held. It reads the start first
  and its turns after, since a run's turns are stored before its end. Each step goes to `Mailbox` first, and then
  the start's own row says so: two commits, and a restart between them stores the same key again, which changes
  nothing.

  **A report is held** while work of the agent is open that only the instance knows: a run, a job, a held wait or a
  tool call, or the end of one that is in no turn yet (`model/tla/HostChain.tla`; the node holds a turn for the
  commands of the agent). It is told once nothing is due, with the reply of the last turn that took an end. It is
  told with the names of what is open when no turn can come any more, or `open_bound:` ms after it was held. The
  time of an open run is not counted, as for an agent here (F-918).

  **`host_reports`**, one row per start, by its id in `host_seats`: what `t:HostReports.Rules.kept/0` says.

  A pass runs every `every:` ms, and at each `look/1`: the embedding app calls it at a cue `host_agents:<host>`.
  It is a task of its own with its own connection, so this process never waits. A step that the store or
  `Mailbox` could not take is logged and tried again in the next pass. So is a
  start whose rows raise, by its id and the place alone. A start behind either still gets its turn.

  Options: `path:`, the instance's store file; `mailbox:`; `every:`; and `timeout:`, the bound of each call to
  `Mailbox` and of each read of the runs, both in ms; `open_bound:`, in ms; and what tells the open work:

    * `runs:` and `run_ends:`, functions of an agent's name and a time in ms, as `Runs.Open.agent/3` and
      `Runs.Open.ends/3` answer;
    * `calls:`, a function of this store, a host, an agent and its fence, as `MCP.HostCalls.open/4`.

  **A finished agent ends by itself** (`HostIdle`), `end_bound:` ms after it came to rest. Its order goes out by
  `link:`, a function of a host that answers its `CodingAgentFramework.Link` or nil, and only while that has a
  connection to a node that knows own ends.

  A command that the agent left running keeps it, and so does a lost login: the node refuses the end. Once one has
  done so for `stay_bound:` ms, the parent is told, once for each (`HostSeats.Busy`). It is looked at with each
  refusal, so nothing wakes for it.

  **An interrupt that nobody waits for any more** gets its outcome here too (`HostSeats.Interrupts.due/3`): its call
  answered `late`, or was cut. `acts:` is the `CodingAgentFramework.Acts` that has the calls' rows.
  """
  use GenServer

  require Logger

  alias CodingAgentFramework.{Acts, HostSeats, Link, Mailbox, Store}
  alias CodingAgentFramework.Delegates.HostIdle
  alias CodingAgentFramework.Delegates.HostReports.Rules
  alias CodingAgentFramework.Delegates.Turn
  alias CodingAgentFramework.HostSeats.{Busy, Commits, Interrupts}
  alias CodingAgentFramework.Mailbox.Transport
  alias CodingAgentFramework.Sessions.Hosts

  @schema """
  CREATE TABLE IF NOT EXISTS host_reports (id INTEGER PRIMARY KEY, cursor INTEGER NOT NULL, held INTEGER,
    since INTEGER, report INTEGER, stopped INTEGER NOT NULL, told TEXT, at INTEGER NOT NULL);
  """
  @columns ~w(cursor held since report stopped told)a
  @given ~w(path mailbox acts timeout runs run_ends calls open_bound end_bound stay_bound link)a
  # The turns read at once.
  @turns 50

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "A turn or an end was stored. A pass begins, or one more after the one that runs."
  @spec look(GenServer.server()) :: :ok
  def look(server), do: GenServer.cast(server, :look)

  @doc "What it reads, for `Cues`: the cues of agents on hosts."
  @spec reads() :: %{topics: [String.t()], cue: fun}
  def reads, do: %{topics: ~w(host_agents:*), cue: fn server, _cue -> look(server) end}

  @doc "Opens the instance's store with this table and those it reads."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, term}
  def open(path),
    do: with({:ok, _} <- HostSeats.open(path), do: Store.open(path, @schema <> HostIdle.schema()))

  @doc "What was told of start `id` (`t:HostReports.Rules.kept/0`)."
  @spec kept(Store.db(), pos_integer) :: Rules.kept()
  def kept(db, id) do
    case Store.select(db, "host_reports", @columns, "id = ?1", [id]) do
      [row] -> %{row | stopped: row.stopped == 1}
      [] -> Rules.none()
    end
  end

  @impl true
  def init(opts) do
    given = Map.new(@given, &{&1, Keyword.fetch!(opts, &1)})

    {:ok, tasks} = Task.Supervisor.start_link()

    s = %{
      given: given,
      tasks: tasks,
      every: Keyword.fetch!(opts, :every),
      pass: nil,
      again: false
    }

    {:ok, s, {:continue, :tick}}
  end

  @impl true
  def handle_continue(:tick, s), do: handle_info(:tick, s)

  @impl true
  def handle_cast(:look, s), do: {:noreply, begin(s)}

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.every)
    {:noreply, begin(s)}
  end

  def handle_info({ref, :passed}, %{pass: ref} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(s)}
  end

  # The reason is in the task's own crash report.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{pass: ref} = s) do
    Logger.error("host reports: a pass ended early")
    {:noreply, ended(s)}
  end

  defp begin(%{pass: nil, given: given} = s) do
    task = Task.Supervisor.async_nolink(s.tasks, fn -> pass(given) end)
    %{s | pass: task.ref, again: false}
  end

  # Something changed while the pass ran, perhaps behind the rows it had read.
  defp begin(s), do: %{s | again: true}

  defp ended(%{again: true} = s), do: begin(%{s | pass: nil})
  defp ended(s), do: %{s | pass: nil}

  @doc """
  One pass, in the caller: `given` has the options of `start_link/1` but `every:`. This process runs it in its task.
  """
  @spec pass(map) :: :passed
  def pass(given) do
    not_now("the starts", fn ->
      case open(given.path) do
        {:ok, db} ->
          s = Map.put(given, :db, db)
          for id <- owed(db), do: apart("start #{id}", fn -> start(s, id) end)
          for id <- HostIdle.looked(db), do: apart("start #{id}", fn -> rests(s, id) end)
          for act <- asked(s), do: apart("interrupt #{act.id}", fn -> told(s, act) end)

        {_, why} ->
          later("the store", why)
      end
    end)

    :passed
  end

  defp not_now(what, fun) do
    fun.()
  rescue
    busy in Store.Busy -> later(what, Exception.message(busy))
  end

  # One start or act, whatever is in its rows: a raise ends none of those behind it. The message of an exception
  # and the arguments of a call may hold what the agent wrote, so neither is logged.
  defp apart(which, fun) do
    not_now(which, fun)
  catch
    kind, why ->
      what = if is_exception(why), do: inspect(why.__struct__), else: to_string(kind)

      Logger.error(
        "host reports: #{which} raised #{what}, and is tried again: #{at(__STACKTRACE__)}"
      )

      :later
  end

  defp at(stack) do
    Enum.map_join(Enum.take(stack, 8), " < ", fn {module, fun, args, where} ->
      arity = if is_list(args), do: length(args), else: args
      "#{inspect(module)}.#{fun}/#{arity}:#{where[:line]}"
    end)
  end

  defp later(what, why) do
    Logger.warning("host reports: #{what}: not now, and tried again: #{inspect(why)}")
    :later
  end

  # The open interrupts of agents on other hosts. One of an agent here has no host in its detail. A row that is
  # still `claimed` is its call's until the bound is over.
  defp asked(s) do
    open = [act: "interrupt", status: ["claimed", "acted"]]
    now = System.os_time(:millisecond)

    case Acts.rows(s.acts, open, timeout: s.timeout) do
      {:ok, rows} ->
        for %{detail: text} = row when is_binary(text) <- rows,
            {:ok, %{"host" => _, "until" => until} = asked} <- [JSON.decode(text)],
            row.status == "acted" or now > until,
            do: %{id: row.id, agent: row.target, asked: asked}

      {_, why} ->
        later("the interrupts", why)
        []
    end
  end

  defp told(s, act) do
    with answer when answer != nil <- Interrupts.due(s.db, act.agent, act.asked) do
      case Acts.answered(s.acts, act.id, answer, timeout: s.timeout) do
        {:ok, _} -> :ok
        # Its call was still there.
        {:refused, {:not_open, _}} -> :ok
        {_, why} -> later("interrupt #{act.id}", why)
      end
    end
  end

  # The starts with nothing told yet, and those with a turn that was not read, also of one that is over.
  defp owed(db) do
    sql =
      "SELECT s.id FROM host_seats s LEFT JOIN host_reports r ON r.id = s.id WHERE " <>
        "(r.report IS NULL AND r.told IS NULL) OR r.held IS NOT NULL OR EXISTS (SELECT 1 FROM host_turns t WHERE " <>
        "t.host = s.host AND t.agent = s.agent AND t.fence = s.fence AND t.id > COALESCE(r.cursor, 0)) " <>
        "ORDER BY s.id"

    for [id] <- Store.query(db, sql, []), do: id
  end

  # The start's row is read before its turns (`HostReport.tla`'s TurnsFirst).
  defp start(s, id) do
    row = HostSeats.get(s.db, id)
    first = HostSeats.first(s.db, id)
    firsts = [first["uuid"], Rules.word(id)["uuid"]]

    with {:ok, kept} <- turns(s, row, firsts, kept(s.db, id)),
         {:ok, kept} <- settle(s, row, firsts, kept, true),
         {how, key, text} <- Rules.over(kept, row, first["text"]),
         said = Enum.join([text | List.wrap(commit(s.db, row))], "\n\n"),
         :ok <- tell(s, row, {:notice, key, said}) do
      keep(s.db, id, %{kept | told: how})
    end
  end

  defp turns(s, row, firsts, kept) do
    case Hosts.turns(s.db, row.host, row.agent, kept.cursor, @turns) do
      [] ->
        {:ok, kept}

      turns ->
        told =
          Enum.reduce_while(turns, {:ok, kept}, fn turn, {:ok, kept} ->
            case one(s, row, firsts, kept, turn) do
              {:ok, kept} -> {:cont, {:ok, kept}}
              :later -> {:halt, :later}
            end
          end)

        with {:ok, kept} <- told, do: turns(s, row, firsts, kept)
    end
  end

  # The turn of an earlier or a later start of the name.
  defp one(_s, %{fence: fence}, _firsts, kept, %{fence: other, id: id}) when other != fence,
    do: {:ok, %{kept | cursor: id}}

  # A turn that may change what is held finds it told first, when nothing was due before that turn.
  defp one(s, row, firsts, kept, turn) do
    turns? = turn.stopped != nil or Enum.any?(firsts, &(&1 in turn.messages))

    with {:ok, kept} <- if(turns?, do: settle(s, row, firsts, kept, false), else: {:ok, kept}),
         {:ok, marks} <- marks(s, row, kept, turn) do
      {steps, kept} = Rules.turn(kept, row, firsts, marks, turn)
      if Enum.all?(steps, &(tell(s, row, &1) == :ok)), do: keep(s.db, row.id, kept), else: :later
    end
  end

  # The messages that carry an end, for a turn that may have stopped the chain.
  defp marks(s, row, %{held: held}, %{stopped: why}) when held != nil and why != nil do
    case ends(s, row) do
      {:ok, rows} -> {:ok, Enum.flat_map(rows, & &1.marks)}
      {_, why} -> later("the ends told to #{row.agent} on #{row.host}", why)
    end
  end

  defp marks(_s, _row, _kept, _turn), do: {:ok, []}

  # The reads of one look, in the order of the model (`HostChain.tla`'s EndsFirst): the work before the ends,
  # since an end is stored before its work is forgotten. The calls come before the runs, as a call can begin one.
  defp seen(s, row) do
    with {:ok, work} <- work(s, row),
         {:ok, ends} <- ends(s, row) do
      word = Rules.word(row.id)["uuid"]
      earlier = Hosts.went_in_before(s.db, row.host, row.agent, word)
      {:ok, Map.merge(work, %{ends: ends, earlier: earlier})}
    else
      {_, why} -> later("the open work of #{row.agent} on #{row.host}", why)
    end
  end

  defp work(s, row) do
    calls = s.calls.(s.db, row.host, row.agent, row.fence)

    with {:ok, %{open: open, ended: ended}} <- s.runs.(row.agent, s.timeout),
         {:ok, told} <- s.run_ends.(row.agent, s.timeout) do
      {waits, runs} = Enum.split_with(open ++ told, &String.starts_with?(&1, ["wait:", "call:"]))
      runs = Turn.work_names(runs)
      work = runs ++ Turn.work_names(waits ++ Enum.map(calls, &"call:#{&1}"))
      {:ok, %{work: work, running: runs != [], ended: ended}}
    end
  end

  # `HostIdle.tla`: the work first, and the messages last, in the transaction that writes the end. The link has the
  # name of its connection, and a node of an older release says no `own_end`.
  defp rests(s, id) do
    case HostSeats.get(s.db, id) do
      nil -> HostIdle.forget(s.db, id)
      row -> rests(s, id, row)
    end
  end

  defp rests(s, id, row) do
    with {:ok, %{work: work}} <- work(s, row),
         now = System.os_time(:millisecond),
         looked = HostIdle.look(s.db, id, work != [], s.end_bound, now),
         :ok <- stays(s, HostSeats.get(s.db, id)),
         {:due, key} <- looked,
         link when link != nil <- s.link.(row.host),
         {:ok, %{name: name, knows: knows}} <- Link.connection(link),
         true <- "own_end" in knows,
         {:ok, _} <- Link.write(link, &rest_ends(s, &1, row, key, name)) do
      :ok
    else
      # Something came meanwhile, so the bound begins again.
      {:refused, :changed} -> :ok
      {how, why} when how in [:refused, :unknown] -> later("the end of start #{id}", why)
      _ -> :ok
    end
  end

  # `HostIdle.tla`, rule 10. The notice is stored first, and its key makes a second try the same one.
  defp stays(s, row) do
    due = Busy.due(row.busy, s.stay_bound)

    if Enum.all?(due, &(tell(s, row, Rules.stays(row, &1, s.stay_bound)) == :ok)),
      do: Busy.told(s.db, row.id, Enum.map(due, & &1.id)),
      else: :later
  end

  # The calls are in this store, so they are read once more here. The runs and waits are another process's.
  defp rest_ends(s, db, row, key, name) do
    if s.calls.(db, row.host, row.agent, row.fence) != [], do: throw({:refused, :changed})
    HostIdle.order(db, row.id, key, name)
  end

  defp ends(s, row) do
    opts = [since: row.began, timeout: s.timeout]

    with {:ok, rows} <- Mailbox.notices(s.mailbox, row.agent, nil, opts) do
      {:ok,
       for(m <- rows, m.status not in ~w(undelivered superseded), Turn.end_name(m.key), do: m)}
    end
  end

  # Tells the turn that is held, once nothing of its chain is due. `all?`: every stored turn was read, so what is
  # not there now does not come by reading on.
  defp settle(_s, _row, _firsts, %{held: nil} = kept, _all?), do: {:ok, kept}

  defp settle(s, row, firsts, kept, all?) do
    with {:ok, seen} <- seen(s, row) do
      turns = for t <- all(s, row, 0), t.fence == row.fence, t.id <= kept.cursor, do: t
      at = %{now: System.os_time(:millisecond), bound: s.open_bound, all: all?}

      case Rules.held(kept, row, firsts, turns, seen, at) do
        {:wait, ^kept} -> {:ok, kept}
        {:wait, kept} -> keep(s.db, row.id, kept)
        {step, kept} -> with :ok <- tell(s, row, step), do: keep(s.db, row.id, kept)
      end
    end
  end

  defp all(s, row, id) do
    case Hosts.turns(s.db, row.host, row.agent, id, @turns) do
      [] -> []
      turns -> turns ++ all(s, row, List.last(turns).id)
    end
  end

  defp tell(s, row, {:reply, key, turn}) do
    result = Transport.Host.reply(turn, row.state == "given_up" or row.reason == "given_up")

    answer =
      {:reply, Rules.text(result.text, turn),
       Map.merge(result, %{turn: turn.messages, host_turn: turn.id})}

    stored(
      row,
      Mailbox.report(s.mailbox, row.agent, row.parent, key, answer,
        since: row.began,
        tail: commit(s.db, row),
        timeout: s.timeout
      )
    )
  end

  defp tell(s, row, {:notice, key, text}) do
    opts = [key: key, kind: :notice, mode: :next_turn, timeout: s.timeout]
    stored(row, Mailbox.notify(s.mailbox, row.parent, text, opts))
  end

  defp commit(db, row), do: Rules.commit(row.host, Commits.newest(db, row.id))

  defp stored(_row, {:ok, _}), do: :ok
  defp stored(row, {_, why}), do: later("the report of #{row.agent} on #{row.host}", why)

  defp keep(db, id, kept) do
    stopped = if kept.stopped, do: 1, else: 0
    row = Map.merge(kept, %{id: id, stopped: stopped, at: System.os_time(:millisecond)})
    Store.upsert(db, "host_reports", Map.to_list(row))
    {:ok, kept}
  end
end
