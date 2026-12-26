defmodule CodingAgentFramework.Intake.Once do
  @moduledoc """
  `intake_once`: a person's allows of one call each on another host's node (F-891,
  `model/tla/Intake.tla`'s closed tool hook, rules 4 to 8). A row outlives a restart, where the
  workstation's grants are in `Intake`'s memory.

  A grant names a call by its account, session, subagent, tool and whole input, and holds until
  `until` (wall-clock ms). Its `state`:

  - `free`: the next such call takes it;
  - `held`: call `call` took it, in the transaction that stored the call's allow. Nobody knows yet
    whether the call ran, so no other call may have it;
  - `used`: the call ran;
  - `unknown`: nothing will ever say whether it ran. The grant stays gone.

  A call that never ran makes its grant `free` again, with the window it had.

      iex> alias CodingAgentFramework.Intake.Once
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(
      ...>   Path.join(CodingAgentFramework.TestHost.test_dir(), "node.db"))
      iex> call = %{account: "work", session: "s1", subagent: nil, tool: "Bash",
      ...>   input: %{"command" => "rm x"}}
      iex> id = Once.give(db, call, 2_000, 1_000)
      iex> {:ok, ^id} = Once.take(db, call, "toolu_1", 1_100, 1_200)
      iex> Once.take(db, call, "toolu_2", 1_300, 1_400)
      :held
      iex> [%{id: ^id, call: "toolu_1", asked_at: 1_100} = held] = Once.held(db)
      iex> Once.settle(db, held, :free, 1_500)
      true
      iex> Once.settle(db, held, :used, 1_500)
      false
      iex> Once.take(db, call, "toolu_2", 1_300, 2_000)
      :none
  """

  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS intake_once (
    id INTEGER PRIMARY KEY, account TEXT NOT NULL, session_id TEXT NOT NULL, agent_id TEXT,
    tool_name TEXT NOT NULL, tool_input TEXT NOT NULL, until INTEGER NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('free', 'held', 'used', 'unknown')),
    call TEXT, asked_at INTEGER, written_at INTEGER NOT NULL);
  CREATE INDEX IF NOT EXISTS intake_once_state ON intake_once (state, account, session_id);
  """
  # A grant that is over is kept a week, for a person who asks what became of it.
  @keep 7 * 24 * 60 * 60 * 1000
  @columns [:id, :account, :session_id, :agent_id, :tool_name, :call, :asked_at]

  @type call :: %{
          account: String.t(),
          session: String.t(),
          subagent: String.t() | nil,
          tool: String.t(),
          input: map
        }

  @doc "The table's schema, which `Intake.Table` opens with its own."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc "Stores a grant for one such call until `until`, and answers its id."
  @spec give(Store.db(), call, integer, integer) :: integer
  def give(db, call, until, now) do
    over = "DELETE FROM intake_once WHERE state != 'held' AND max(until, written_at) < ?1"
    Store.query(db, over, [now - @keep])

    fields = [
      account: call.account,
      session_id: call.session,
      agent_id: call.subagent,
      tool_name: call.tool,
      tool_input: JSON.encode!(call.input),
      until: until,
      state: "free",
      written_at: now
    ]

    [[id]] = Store.insert(db, "intake_once", fields, "RETURNING id")
    id
  end

  @doc """
  Binds the oldest free grant for `call` to the call's id. `:held` when there is none, and another
  call holds one whose end is not known yet. `asked_at` is when the call was posted. Run it in the
  transaction that stores the call's allow.
  """
  @spec take(Store.db(), call, String.t(), integer, integer) :: {:ok, integer} | :held | :none
  def take(db, call, id, asked_at, now) do
    where =
      "state IN ('free', 'held') AND account = ?1 AND session_id = ?2 AND agent_id IS ?3 " <>
        "AND tool_name = ?4 AND until > ?5 ORDER BY id"

    args = [call.account, call.session, call.subagent, call.tool, now]
    rows = Store.select(db, "intake_once", [:id, :state, :tool_input], where, args)
    # Compared as data: the order of an input's keys says nothing.
    same = Enum.filter(rows, &(JSON.decode!(&1.tool_input) == call.input))

    case Enum.find(same, &(&1.state == "free")) do
      nil ->
        if same == [], do: :none, else: :held

      free ->
        set = "state = 'held', call = ?2, asked_at = ?3, written_at = ?4"

        Store.query(db, "UPDATE intake_once SET #{set} WHERE id = ?1", [
          free.id,
          id,
          asked_at,
          now
        ])

        {:ok, free.id}
    end
  end

  @doc "The grants a call holds, oldest first. The input is left out."
  @spec held(Store.db()) :: [map]
  def held(db), do: Store.select(db, "intake_once", @columns, "state = ?1 ORDER BY id", ["held"])

  @doc """
  Writes how the call that holds a grant ended: `:free` when it never ran, `:used`, or `:unknown`.
  Answers whether it was still held by that call.
  """
  @spec settle(Store.db(), map, :free | :used | :unknown, integer) :: boolean
  def settle(db, %{id: id, call: call}, outcome, now) when outcome in [:free, :used, :unknown] do
    sql =
      "UPDATE intake_once SET state = ?3, written_at = ?4, " <>
        "call = CASE ?3 WHEN 'free' THEN NULL ELSE call END " <>
        "WHERE id = ?1 AND call = ?2 AND state = 'held' RETURNING id"

    Store.query(db, sql, [id, call, Atom.to_string(outcome), now]) != []
  end
end
