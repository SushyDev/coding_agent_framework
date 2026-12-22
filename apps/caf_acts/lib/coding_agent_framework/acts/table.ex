defmodule CodingAgentFramework.Acts.Table do
  @moduledoc """
  `acts`: one row per act, keyed by the state it acts on (`model/tla/Claim.tla`, `rows`). A
  unique index on `(target, state)` keeps one claim per state with no scan; a row with no state
  (a start, a raised error) claims no state, since SQLite takes no two NULLs as equal. `CodingAgentFramework.Acts` is the
  one writer; this module is its SQL and the table's metadata, from which the `Tracker` makes
  its source (`meta/0`, F-120's new-2).

  The columns: `actor` (who acts: an agent, the operator, `recoveries:<host>:<server>`),
  `target` (what it acts on: an agent's name; a socket's is its agent's), `state` (the target's
  state as the actor numbers it, as text), `act` (`reopen`, `end` (a healer's, or the end of
  a delegate or main session, F-519), `interrupt`, `answer`, `resume`, `start`, `error`, `fix`
  for a claim taken before acts were named),
  `start_id` (the framework start that wrote it), `status`, `outcome` and `reason` (once
  settled), `answer` and `detail` (what the act answered, and what that answer carries, such as
  a pane), and the times `claimed_at`, `acted_at`, `ended_at` and `cleared_at` (a person's
  clear). Every term is stored by `Store.text/1`. Nothing is pruned, so each hot read has an index:
  an actor's open rows (`acts_open`), its rows that wait for a person by reason
  (`acts_reason`), its rows of one target over time (`acts_target`), and the rows that answered a
  prompt or ended its grant, by the prompt's id in their `detail` (`acts_answer`, `acts_grant_end`,
  F-785): each holds only its own act's rows, so no other act pays for it.
  `acts_answer_open` holds only the `answer` rows still open, claimed or acted, so the inbox's
  reader finds the prompts being answered without reading every answer (F-785).

  Opening also takes the rows of the two tables `Acts` replaces (F-126): the `recoveries` table
  in the same file, and the `claims` table of an older claims file, each converted and then
  dropped, so a state claimed before stays claimed.
  """

  alias CodingAgentFramework.Store

  @columns ~w(id actor target state act start_id status outcome reason answer detail
              claimed_at acted_at ended_at cleared_at)a

  # The prompt a row's `detail` names. SQLite uses an index on an expression only for a query
  # that writes the same expression, so both come from here.
  @prompt "CASE WHEN json_valid(detail) THEN json_extract(detail, '$.prompt') END"

  @schema """
  CREATE TABLE IF NOT EXISTS acts (
    id INTEGER PRIMARY KEY, actor TEXT NOT NULL, target TEXT NOT NULL, state TEXT,
    act TEXT NOT NULL, start_id TEXT NOT NULL, status TEXT NOT NULL, outcome TEXT,
    reason TEXT, answer TEXT, detail TEXT, claimed_at INTEGER NOT NULL, acted_at INTEGER,
    ended_at INTEGER, cleared_at INTEGER);
  CREATE UNIQUE INDEX IF NOT EXISTS acts_state ON acts (target, state);
  CREATE INDEX IF NOT EXISTS acts_actor ON acts (actor, act);
  CREATE INDEX IF NOT EXISTS acts_open ON acts (actor, status);
  CREATE INDEX IF NOT EXISTS acts_reason ON acts (actor, reason);
  CREATE INDEX IF NOT EXISTS acts_target ON acts (actor, target, claimed_at);
  CREATE INDEX IF NOT EXISTS acts_answer ON acts (#{@prompt}) WHERE act = 'answer';
  CREATE INDEX IF NOT EXISTS acts_grant_end ON acts (#{@prompt}) WHERE act = 'grant_end';
  CREATE INDEX IF NOT EXISTS acts_answer_open ON acts (id)
    WHERE act = 'answer' AND status IN ('claimed', 'acted');
  """

  @type db :: Store.db()

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s source: no reads table, since the
  writer is read now; topic `acts:<host>:<instance>`, scope `{host, "acts:" <> instance}`, rows
  of kind `:acts`.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      table: "acts",
      reads: nil,
      columns: @columns,
      scope: [],
      topic: "acts",
      group: "acts:",
      kind: :acts,
      name: :instance
    }
  end

  @doc "The columns of a row, in order."
  @spec columns() :: [atom]
  def columns, do: @columns

  @doc "Opens (and creates) the file at `path` with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema)

  @doc "The rows where `where` holds, oldest first."
  @spec select(db, String.t(), [term]) :: [map]
  def select(db, where, args),
    do: Store.select(db, "acts", @columns, where <> " ORDER BY id", args)

  @doc """
  The rows of act `act` whose `detail` names one of the prompts `ids`, oldest first, read by the
  prompt's id and not by its agent's whole history (F-785).

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> alias CodingAgentFramework.Acts
      iex> path = Path.join(dir, "prompt_rows.db")
      iex> {:ok, acts} = Acts.start_link(db: path, start_id: "s1", host: "laptop", instance: "a")
      iex> {:ok, id} = Acts.claim(acts, "sam", "alpha", nil, :answer, detail: %{prompt: "ask:1"})
      iex> {:ok, db} = Acts.Table.open(path)
      iex> for row <- Acts.Table.prompt_rows(db, :answer, ["ask:1", "ask:2"]), do: row.id == id
      [true]
  """
  @spec prompt_rows(db, :answer | :grant_end, [String.t()]) :: [map]
  def prompt_rows(_db, _act, []), do: []

  def prompt_rows(db, act, ids) when act in [:answer, :grant_end],
    do: select(db, prompt_where(act, length(ids)), ids)

  @doc false
  # Public for the test that reads its query plan. The act is written into the text: SQLite
  # matches an index's `WHERE` with a literal, never with a bound value.
  def prompt_where(act, count), do: "act = '#{act}' AND #{@prompt} IN (#{Store.marks(count)})"

  # Migration (F-126).

  @doc """
  Takes the rows of the `recoveries` table in `db`'s file, if it has one, and drops it. Its key
  becomes the state behind the host and server (`<host>:<server>:<key>`), as `Recoveries` keys
  a state now. Answers how many rows it took.
  """
  @spec take_recoveries(db) :: non_neg_integer
  def take_recoveries(db) do
    if table?(db, "main", "recoveries") do
      Store.transaction(db, fn ->
        rows =
          Store.select(
            db,
            "recoveries",
            ~w(host server key kind socket status reason pane open claimed_at opened_at ended_at
               cleared_at)a,
            "1 = 1 ORDER BY id",
            []
          )

        Enum.each(rows, &insert_taken(db, recovery(&1)))
        Store.query(db, "DROP TABLE recoveries", [])
        length(rows)
      end)
    else
      0
    end
  end

  defp recovery(r) do
    reason = Store.from_inspect(r.reason)
    {status, outcome} = recovery_status(r.status, reason)

    %{
      actor: "recoveries:#{r.host}:#{r.server}",
      target: r.socket,
      state: "#{r.host}:#{r.server}:#{r.key}",
      act: if(r.kind == "end", do: "end", else: "reopen"),
      start_id: "",
      status: status,
      outcome: outcome,
      reason: if(status == "interrupted", do: nil, else: reason),
      answer: Store.from_inspect(r.open),
      detail: r.pane,
      claimed_at: r.claimed_at,
      acted_at: r.opened_at,
      ended_at: r.ended_at,
      cleared_at: r.cleared_at
    }
  end

  defp recovery_status("opened", _), do: {"acted", nil}
  defp recovery_status(s, _) when s in ["claimed", "skipped"], do: {s, nil}
  defp recovery_status("unknown", "interrupted"), do: {"interrupted", nil}
  defp recovery_status(outcome, _), do: {"settled", outcome}

  @doc """
  Takes the rows of the `claims` table in the file at `path`, if there is one, and drops it.
  Each claim's target and state, stored as terms, become `Store.text/1`'s text, so a fix's
  state read now matches the claim taken before. Answers how many rows it took.
  """
  @spec take_claims(db, String.t() | nil) :: non_neg_integer
  def take_claims(_db, nil), do: 0

  def take_claims(db, path) do
    if File.exists?(path) do
      Store.query(db, "ATTACH DATABASE ?1 AS old", [path])

      try do
        if table?(db, "old", "claims"), do: take_attached_claims(db), else: 0
      after
        Store.query(db, "DETACH DATABASE old", [])
      end
    else
      0
    end
  end

  # Each file's half is atomic on its own; a claim taken twice is the same state, which the
  # unique index keeps once.
  defp take_attached_claims(db) do
    Store.transaction(db, fn ->
      rows =
        Store.query(
          db,
          "SELECT caller, target, state, start_id, status, created_at, updated_at " <>
            "FROM old.claims ORDER BY id",
          []
        )

      for [caller, target, state, start_id, status, created, updated] <- rows do
        {status, outcome} =
          if status in ~w(verified not_verified), do: {"settled", status}, else: {status, nil}

        insert_taken(db, %{
          actor: caller,
          target: claim_target(:erlang.binary_to_term(target)),
          state: Store.text(:erlang.binary_to_term(state)),
          act: "fix",
          start_id: start_id,
          status: status,
          outcome: outcome,
          claimed_at: created,
          ended_at: if(status == "claimed", do: nil, else: updated)
        })
      end

      Store.query(db, "DROP TABLE old.claims", [])
      length(rows)
    end)
  end

  defp claim_target({:service, owner}), do: "service:" <> owner
  defp claim_target(name) when is_binary(name), do: name

  defp insert_taken(db, fields) do
    fields = for c <- tl(@columns), Map.has_key?(fields, c), do: {c, Map.fetch!(fields, c)}
    Store.insert(db, "acts", fields, "ON CONFLICT (target, state) DO NOTHING")
  end

  defp table?(db, schema, name) do
    Store.query(db, "SELECT 1 FROM #{schema}.sqlite_master WHERE type = 'table' AND name = ?1", [
      name
    ]) != []
  end
end
