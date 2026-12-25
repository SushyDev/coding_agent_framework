defmodule CodingAgentFramework.Logins.Table do
  @moduledoc """
  `logins`: one row per account whose login was checked. `CodingAgentFramework.Logins` is its
  one writer; this module is its SQL, and the read `Prompts` makes of the `login` prompts
  (`refused/1`).

  Its columns: `account`, `state` (`logged_in`, `logged_out`, `expired`, `lost` when a session's
  screen showed the login lost, or `unknown` when the check could not tell), `method` (Claude
  Code's `authMethod`), `expires_at` (ms, or nil), `problem` (why a check could not tell, as
  text, or a `lost` row's reason: `expired`, `logged_out`), `checked_at` (ms) and `refused_at` (ms, when
  the login was first found refused since it was last logged in; nil while logged in). F-857
  adds `login_at` (ms: when the login was last found again after a refusal, by a check, a
  panel login or a session's Stop; a failure written at or before it is stale) and `failed`
  (JSON: each session that failed while the mark stands, by session id, with its `Intake` row
  id when an event said so, and its time).

  `login_windows`: one row per window of a login from the panel that tmux has not answered
  gone (F-482): its `session` and its `pane` id, nil until tmux answered the start.

  These are the logins of the host this runs on. Those of the other hosts are `host_logins`, a
  table with its own one writer (`CodingAgentFramework.Logins.Hosts`).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "logins.db")
      iex> {:ok, db} = CodingAgentFramework.Logins.Table.open(path)
      iex> CodingAgentFramework.Logins.Table.refused(db)
      []
  """

  alias CodingAgentFramework.Logins.Hosts
  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS logins (
    id INTEGER PRIMARY KEY, account TEXT NOT NULL UNIQUE, state TEXT NOT NULL, method TEXT,
    expires_at INTEGER, problem TEXT, checked_at INTEGER NOT NULL, refused_at INTEGER);
  CREATE TABLE IF NOT EXISTS login_windows (session TEXT PRIMARY KEY, pane TEXT);
  CREATE TABLE IF NOT EXISTS lent_logins (host TEXT NOT NULL, account TEXT NOT NULL,
    n INTEGER NOT NULL DEFAULT 0, hash TEXT, ends_at INTEGER, problem TEXT,
    PRIMARY KEY (host, account));
  """
  @added [
    logins: ["login_at INTEGER", "failed TEXT"],
    lent_logins: ["waits INTEGER NOT NULL DEFAULT 0"]
  ]
  @columns ~w(id account state method expires_at problem checked_at refused_at login_at failed)a

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path` with its tables, `host_logins` among them."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema <> Hosts.schema(), added: @added)

  @doc "Every row, by account."
  @spec rows(db) :: %{String.t() => map}
  def rows(db), do: Map.new(Store.select(db, "logins", @columns, "1 = 1", []), &{&1.account, &1})

  @doc """
  The rows of a login refused (`logged_out`, `expired` or `lost`), oldest refusal first. A lent
  login that waits for its next copy (`waiting`) is none: no person can log in there.
  """
  @spec refused(db) :: [map]
  def refused(db),
    do: Store.select(db, "logins", @columns, "refused_at IS NOT NULL ORDER BY refused_at, id", [])

  @doc "Writes `account`'s row; answers its id."
  @spec put(db, String.t(), map) :: integer
  def put(db, account, fields) do
    fields = Keyword.new(Map.take(fields, @columns -- [:id, :account]))
    sets = Enum.map_join(fields, ",", fn {k, _} -> "#{k} = excluded.#{k}" end)

    [[id]] =
      Store.insert(
        db,
        "logins",
        [{:account, account} | fields],
        "ON CONFLICT (account) DO UPDATE SET #{sets} RETURNING id"
      )

    id
  end

  @doc """
  What is kept of the login of `loan.account` lent to `loan.host` (`Logins.Lender`): `n` 0 and the
  rest nil when none was sent. `waits` counts the times that host told that it waits for a copy.
  """
  @spec loan(db, %{host: String.t(), account: String.t()}) :: map
  def loan(db, %{host: host, account: account}) do
    columns = ~w(n hash ends_at problem waits)a

    case Store.select(db, "lent_logins", columns, "host = ?1 AND account = ?2", [host, account]) do
      [row] -> row
      [] -> %{n: 0, hash: nil, ends_at: nil, problem: nil, waits: 0}
    end
  end

  @doc """
  Writes that the host of a loan has `copy`, whose send began when the row's `waits` was `waits`. When
  the host told since then that it waits, the answer is older than that and says nothing of the copy
  (`LentLogin.tla`, rule 9). So the hash stays empty, and the copy is sent again.
  """
  @spec sent(db, %{host: String.t(), account: String.t()}, non_neg_integer, map) :: :ok
  def sent(db, %{host: host, account: account}, waits, copy) do
    Store.query(
      db,
      "UPDATE lent_logins SET problem = NULL, hash = CASE WHEN waits = ?3 THEN ?4 END, " <>
        "ends_at = CASE WHEN waits = ?3 THEN ?5 END WHERE host = ?1 AND account = ?2",
      [host, account, waits, copy.hash, copy.ends_at]
    )

    :ok
  end

  @doc """
  `host` told that its login of `account` waits for a copy (`LentLogin.tla`, rule 8): it has none that
  works, whatever was known here. The next tick of `Logins.Lender` sends it one. No loan, no change.
  """
  @spec waits(db, String.t(), String.t()) :: :ok
  def waits(db, host, account) do
    Store.query(
      db,
      "UPDATE lent_logins SET hash = NULL, ends_at = NULL, waits = waits + 1 " <>
        "WHERE host = ?1 AND account = ?2",
      [host, account]
    )

    :ok
  end

  @doc "Writes `fields` of a loan's row, and never a token: its columns hold none."
  @spec put_loan(db, %{host: String.t(), account: String.t()}, keyword) :: :ok
  def put_loan(db, %{host: host, account: account}, fields) do
    sets = Enum.map_join(Keyword.keys(fields), ",", &"#{&1} = excluded.#{&1}")
    row = [host: host, account: account] ++ fields
    Store.insert(db, "lent_logins", row, "ON CONFLICT (host, account) DO UPDATE SET #{sets}")
    :ok
  end

  @doc "Every stored login window, by session: its pane id, or nil when tmux never gave one."
  @spec windows(db) :: %{String.t() => String.t() | nil}
  def windows(db),
    do: Map.new(Store.query(db, "SELECT session, pane FROM login_windows", []), &List.to_tuple/1)

  @doc "Stores the window of `session`, with its pane id once tmux gave it."
  @spec put_window(db, String.t(), String.t() | nil) :: :ok
  def put_window(db, session, pane) do
    Store.query(
      db,
      "INSERT INTO login_windows (session, pane) VALUES (?1, ?2) " <>
        "ON CONFLICT (session) DO UPDATE SET pane = excluded.pane",
      [session, pane]
    )

    :ok
  end

  @doc "Forgets the window of `session`, once tmux answered it gone."
  @spec forget_window(db, String.t()) :: :ok
  def forget_window(db, session) do
    Store.query(db, "DELETE FROM login_windows WHERE session = ?1", [session])
    :ok
  end
end
