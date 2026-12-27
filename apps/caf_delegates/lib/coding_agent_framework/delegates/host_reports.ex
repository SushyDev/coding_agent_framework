defmodule CodingAgentFramework.Delegates.HostReports do
  @moduledoc """
  Tells the parent of each delegate on another host its report, or that none came (F-891, unit 7f;
  `model/tla/HostReport.tla`). One process per instance. It reads what the link stored, `host_turns` and
  `host_seats`, and stores what `HostReports.Rules` answers in `CodingAgentFramework.Mailbox`.

  A pass takes each start that has a turn it did not read, or that is not reported yet. It reads the start first
  and its turns after, since a run's turns are stored before its end. Each step goes to `Mailbox` first, and then
  the start's own row says so: two commits, and a restart between them stores the same key again, which changes
  nothing.

  **`host_reports`**, one row per start, by its id in `host_seats`: what `t:HostReports.Rules.kept/0` says.

  A pass runs every `every:` ms, and at each `look/1`: the embedding app calls it at a cue `host_agents:<host>`.
  It is a task of its own with its own connection, so this process never waits. A step that the store or
  `Mailbox` could not take is logged and tried again in the next pass. So is a
  start whose rows raise, by its id and the place alone. A start behind either still gets its turn.

  Options: `path:`, the instance's store file; `mailbox:`; `every:`; and `timeout:`, the bound of each call to
  `Mailbox`, both in ms.
  """
  use GenServer

  require Logger

  alias CodingAgentFramework.{HostSeats, Mailbox, Store}
  alias CodingAgentFramework.Delegates.HostReports.Rules
  alias CodingAgentFramework.Mailbox.Transport
  alias CodingAgentFramework.Sessions.Hosts

  @schema """
  CREATE TABLE IF NOT EXISTS host_reports (id INTEGER PRIMARY KEY, cursor INTEGER NOT NULL,
    report INTEGER, stopped INTEGER NOT NULL, told TEXT, at INTEGER NOT NULL);
  """
  @columns ~w(cursor report stopped told)a
  # The turns read at once.
  @turns 50

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "A turn or an end was stored. A pass begins, or one more after the one that runs."
  @spec look(GenServer.server()) :: :ok
  def look(server), do: GenServer.cast(server, :look)

  @doc "Opens the instance's store with this table and those it reads."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, term}
  def open(path), do: with({:ok, _} <- HostSeats.open(path), do: Store.open(path, @schema))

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
    given =
      for key <- [:path, :mailbox, :timeout], into: %{}, do: {key, Keyword.fetch!(opts, key)}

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
  One pass, in the caller: `given` has `path:`, `mailbox:` and `timeout:` as `start_link/1` takes them. This process
  runs it in its task.
  """
  @spec pass(map) :: :passed
  def pass(%{path: _, mailbox: _, timeout: _} = given) do
    not_now("the starts", fn ->
      case open(given.path) do
        {:ok, db} ->
          for id <- owed(db), do: apart(Map.put(given, :db, db), id)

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

  # One start, whatever is in its rows: a raise ends none of the starts behind it. The message of an exception
  # and the arguments of a call may hold what the agent wrote, so neither is logged.
  defp apart(s, id) do
    not_now("start #{id}", fn -> start(s, id) end)
  catch
    kind, why ->
      what = if is_exception(why), do: inspect(why.__struct__), else: to_string(kind)

      Logger.error(
        "host reports: start #{id} raised #{what}, and is tried again: #{at(__STACKTRACE__)}"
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

  # The starts with nothing told yet, and those with a turn that was not read, also of one that is over.
  defp owed(db) do
    sql =
      "SELECT s.id FROM host_seats s LEFT JOIN host_reports r ON r.id = s.id WHERE " <>
        "(r.report IS NULL AND r.told IS NULL) OR EXISTS (SELECT 1 FROM host_turns t WHERE " <>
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
         {how, key, text} <- Rules.over(kept, row, first["text"]),
         :ok <- tell(s, row, {:notice, key, text}) do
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

  defp one(s, row, firsts, kept, turn) do
    {steps, kept} = Rules.turn(kept, row, firsts, turn)

    if Enum.all?(steps, &(tell(s, row, &1) == :ok)) do
      keep(s.db, row.id, kept)
      {:ok, kept}
    else
      :later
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
        timeout: s.timeout
      )
    )
  end

  defp tell(s, row, {:notice, key, text}) do
    opts = [key: key, kind: :notice, timeout: s.timeout]
    stored(row, Mailbox.notify(s.mailbox, row.parent, text, opts))
  end

  defp stored(_row, {:ok, _}), do: :ok
  defp stored(row, {_, why}), do: later("the report of #{row.agent} on #{row.host}", why)

  defp keep(db, id, kept) do
    fields = [cursor: kept.cursor, report: kept.report, told: kept.told]

    fields =
      [stopped: if(kept.stopped, do: 1, else: 0), at: System.os_time(:millisecond)] ++ fields

    Store.upsert(db, "host_reports", [id: id] ++ fields)
    :ok
  end
end
