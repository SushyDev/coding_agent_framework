defmodule CodingAgentFramework.Delegates.HostIdle do
  @moduledoc """
  When a finished delegate on another host has been idle for long enough to end by itself (F-891, unit 7f;
  `model/tla/HostIdle.tla`), as one here does (F-437). No process: `HostReports` calls it in its pass, with that
  pass's `db`, once the open work of the agent was read.

  The agent is *at rest* when its report was told, every turn was read, no message to it is open or without a turn,
  and no end is ordered. **`host_idle`** has one row for each start that is: `since` when, in ms, and `key`, what
  the agent was at then. A message, a turn, or a change of its seat gives another key, and the bound begins again.
  So it begins again in full after an end that came back `stale`. The node answers so while a command of the agent
  runs, and `HostSeats.Busy` keeps how long that goes on. A link that flaps gets one order for each
  bound at most. The row is in the store, so a restart does not begin the bound again.
  """

  alias CodingAgentFramework.{HostSeats, Store}
  alias CodingAgentFramework.Delegates.HostReports
  alias CodingAgentFramework.HostSeats.Busy
  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.Sessions.Hosts

  @doc false
  def schema do
    "CREATE TABLE IF NOT EXISTS host_idle (id INTEGER PRIMARY KEY, key TEXT NOT NULL, since INTEGER NOT NULL);"
  end

  @doc "The starts that may be at rest, or were when they were looked at last."
  @spec looked(Store.db()) :: [pos_integer]
  def looked(db) do
    sql =
      "SELECT s.id FROM host_seats s JOIN host_reports r ON r.id = s.id WHERE s.state = 'ordered' " <>
        "AND s.ending IS NULL AND r.report IS NOT NULL UNION SELECT id FROM host_idle ORDER BY 1"

    for [id] <- Store.query(db, sql, []), do: id
  end

  @doc """
  Looks at start `id`: `{:due, key}` once it was at rest for `bound` ms, else `:wait`. `busy?`: work of the agent is
  open that only the instance knows, a run, a wait or a call.
  """
  @spec look(Store.db(), pos_integer, boolean, pos_integer, integer) :: {:due, String.t()} | :wait
  def look(db, id, busy?, bound, now) do
    key = if not busy?, do: key(db, id)
    Busy.at(db, id, key)

    case {key, Store.select(db, "host_idle", [:key, :since], "id = ?1", [id])} do
      {nil, []} ->
        :wait

      {nil, _} ->
        forget(db, id)
        :wait

      {key, [%{key: key, since: since}]} when now - since >= bound ->
        {:due, key}

      # The clock was set back: it says nothing of how long.
      {key, [%{key: key, since: since}]} when since <= now ->
        :wait

      _ ->
        Store.upsert(db, "host_idle", id: id, key: key, since: now)
        :wait
    end
  end

  @doc """
  The order of the own end of start `id`, in the transaction that writes it (rule 3). It looks at all of it once
  more, and throws `{:refused, :changed}` when the agent is at something else than `key` says.
  """
  @spec order(Store.db(), pos_integer, String.t(), String.t()) :: [map]
  def order(db, id, key, connection) do
    if key(db, id) != key, do: throw({:refused, :changed})
    forget(db, id)
    HostSeats.own_end(db, id, key, connection)
  end

  @typedoc "A finished agent on a host. `since`: the ms of its last turn. `ending`: its end that is on its way."
  @type finished :: %{
          start_id: pos_integer,
          agent: String.t(),
          host: String.t(),
          parent: String.t() | nil,
          since: integer,
          ending: String.t() | nil
        }

  @doc """
  The agents on hosts that are finished: their report was told, and nothing is on its way to them. A run that
  one started may still be open. No report is held once one was told. Each holds its
  seat until its node tells its end, also while that end is on its way, or came to nothing.
  """
  @spec finished(Store.db()) :: [finished]
  def finished(db) do
    sql =
      "SELECT s.id FROM host_seats s JOIN host_reports r ON r.id = s.id WHERE s.state = 'ordered' " <>
        "AND r.report IS NOT NULL ORDER BY s.id"

    for [id] <- Store.query(db, sql, []), {row, _} <- [rest(db, id)] do
      turns = "SELECT max(at) FROM host_turns WHERE host = ?1 AND agent = ?2"
      [[since]] = Store.query(db, turns, [row.host, row.agent])
      of = Map.take(row, [:agent, :host, :parent, :ending])
      Map.merge(of, %{start_id: id, since: since})
    end
  end

  @doc "The start is looked at no more."
  @spec forget(Store.db(), pos_integer) :: :ok
  def forget(db, id) do
    Store.query(db, "DELETE FROM host_idle WHERE id = ?1", [id])
    :ok
  end

  defp key(db, id) do
    case rest(db, id) do
      {%{ending: nil, doubt: nil}, at} -> at
      _ -> nil
    end
  end

  defp rest(db, id) do
    with %{state: "ordered", lost: false} = row <- HostSeats.get(db, id),
         %{report: report, cursor: cursor} when report != nil <-
           HostReports.kept(db, id),
         {^cursor, word} <- Hosts.newest(db, row.host, row.agent),
         false <- Table.open_to?(db, row.agent),
         false <- Hosts.unread?(db, row.host, row.agent) do
      {row, "#{cursor}:#{word}"}
    else
      _ -> nil
    end
  end
end
