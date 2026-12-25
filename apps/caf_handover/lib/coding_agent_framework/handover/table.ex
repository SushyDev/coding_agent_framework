defmodule CodingAgentFramework.Handover.Table do
  @moduledoc """
  The handover queue's table (F-788, `model/tla/Handover.tla`'s `st`, `held` and `passed`):
  one row per agent the app's `handover` names, on this host. `CodingAgentFramework.Handover`
  is its one writer; this module is its SQL.

  The columns a person or a query reads are plain: `agent`, `state`, `attempt`, `act` and
  `since`. The rest of the row (`reason`, `target`, `facts`, `passed`, `settings`) holds atoms and tuples
  that must read back as they were, so it is one Erlang term in `data`, as `Mains`' starts are.
  A row's `target` is the target it was judged against, or, while it hands over, its act's.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "handover.db")
      iex> alias CodingAgentFramework.Handover.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{agent: "a-main", state: :waiting, reason: {:not_read, :model}, since: 5,
      ...>   attempt: 0, target: %{release: "r", model: "m", account: nil}, facts: nil,
      ...>   act: nil, passed: nil, settings: nil}
      iex> Table.save(db, "ws", [row], [])
      :ok
      iex> Table.rows(db, "ws") == [row]
      true
      iex> Table.save(db, "ws", [], ["a-main"])
      :ok
      iex> Table.rows(db, "ws")
      []
  """

  alias CodingAgentFramework.Store

  @type db :: Store.db()

  @schema """
  CREATE TABLE IF NOT EXISTS handover_rows (
    host TEXT NOT NULL, agent TEXT NOT NULL, state TEXT NOT NULL, attempt INTEGER NOT NULL,
    act INTEGER, since INTEGER NOT NULL, data BLOB NOT NULL, PRIMARY KEY (host, agent));
  """

  @states ~w(current waiting handing_over done failed)a

  @doc "Opens (and creates) the file at `path` with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema)

  @doc "Every row of `host`, by agent name."
  @spec rows(db, String.t()) :: [map]
  def rows(db, host) do
    db
    |> Store.query(
      "SELECT agent, state, attempt, act, since, data FROM handover_rows " <>
        "WHERE host = ?1 ORDER BY agent",
      [host]
    )
    |> Enum.map(&row/1)
  end

  @doc """
  Writes `rows` of `host`, each in place of its agent's row, and removes the rows of `gone`,
  agents the app's `handover` no longer names: one transaction, so a pass writes all or nothing.
  """
  @spec save(db, String.t(), [map], [String.t()]) :: :ok
  def save(db, host, rows, gone) do
    Store.transaction(db, fn ->
      for r <- rows do
        data = Map.take(r, [:reason, :target, :facts, :passed, :settings])

        Store.upsert(db, "handover_rows",
          host: host,
          agent: r.agent,
          state: Atom.to_string(r.state),
          attempt: r.attempt,
          act: r.act,
          since: r.since,
          data: {:blob, :erlang.term_to_binary(data)}
        )
      end

      for a <- gone,
          do:
            Store.query(db, "DELETE FROM handover_rows WHERE host = ?1 AND agent = ?2", [host, a])
    end)

    :ok
  end

  defp row([agent, state, attempt, act, since, data]) do
    state = Enum.find(@states, &(Atom.to_string(&1) == state))
    # Not `:safe`: the file is the queue's own, and a reason may hold an atom no module loaded
    # yet names (a part's refusal); `:safe` would raise on it, and the raise would end the
    # queue at each start until the tree's restart budget is spent.
    rest = :erlang.binary_to_term(data)
    row = %{agent: agent, state: state, attempt: attempt, act: act, since: since}
    # A row an earlier build wrote has no `settings`.
    row |> Map.put(:settings, nil) |> Map.merge(rest)
  end
end
