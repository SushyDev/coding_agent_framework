defmodule CodingAgentFramework.Logins.Hosts do
  @moduledoc """
  `host_logins`: the logins of the other hosts, one row per host and account, as each host's node
  told them (F-891, unit 3). The instance's own logins stay in `logins`, which
  `CodingAgentFramework.Logins` alone writes. This table's one writer is the link's transaction:
  `apply_fact/4` is a function for the `apply:` of `CodingAgentFramework.Link`, and `lost/2` one
  for its `lost:`. Two hosts that lose the login of one account are two rows, and two prompts.

  Its columns: `host`, `account`, `state`, `method`, `expires_at`, `problem` and `refused_at` as
  `CodingAgentFramework.Logins.Table` says, but for `problem`, which only a `lost` row has; and
  `n`, the number of the fact it was written from.

  A fact with a number at or below its row's changes nothing. That is the link's order, so no
  clock of another host is read. A node with a new store numbers from 1 again, so `lost/2` sets
  the host's rows back to 0 and keeps what they say until the node tells them anew.

  A row goes when its node no longer has the account, which an `accounts` fact says, or when the
  config no longer names a node on the host (`keep/2`). `lent_logins` keeps its rows, since the
  number of a send must never go back.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "host_logins.db")
      iex> alias CodingAgentFramework.Logins.{Hosts, Table}
      iex> {:ok, db} = Table.open(path)
      iex> fact = %{kind: "login", n: 1, body: %{"account" => "work", "state" => "logged_out",
      ...>   "refused_at" => 1_000}}
      iex> Hosts.apply_fact(db, "ws", "mac", fact)
      {:ok, [], [%{topic: "logins:mac"}]}
      iex> [%{host: "mac", account: "work", state: "logged_out"}] = Hosts.refused(db)
      iex> Hosts.apply_fact(db, "ws", "mac", fact)
      {:ok, [], []}
      iex> Hosts.apply_fact(db, "ws", "ws", fact)
      {:refused, {:own_host, "ws"}}
  """

  alias CodingAgentFramework.Logins.Table
  alias CodingAgentFramework.Store

  @columns ~w(host account state method expires_at problem refused_at n)a
  @states ~w(logged_in logged_out expired lost waiting unknown)

  @doc "The table, which `Logins.Table.open/1` makes beside its own."
  @spec schema() :: String.t()
  def schema do
    """
    CREATE TABLE IF NOT EXISTS host_logins (host TEXT NOT NULL, account TEXT NOT NULL,
      state TEXT NOT NULL, method TEXT, expires_at INTEGER, problem TEXT, refused_at INTEGER,
      n INTEGER NOT NULL, PRIMARY KEY (host, account));
    """
  end

  @doc """
  Writes what a node's `login` or `accounts` fact changes, on the link's connection and in its
  transaction. A `login` fact changes its one row, and one whose state is `waiting` also makes the
  copy lent to that host go again (`Table.waits/3`). An `accounts` fact has the names of all the
  node's accounts, and removes the host's other rows.
  `own` is the instance's own host: its logins are `Logins`' rows, so a fact that names it is
  refused, and one login never has two rows. Answers as the link's `apply:` does, with a cue
  `logins:<host>` when a row changed; `{:refused, {:own_host, host}}`; or `{:refused, :bad_login}`
  for a fact out of shape.
  """
  @spec apply_fact(Store.db(), String.t(), String.t(), map) ::
          {:ok, [], [map]} | {:refused, term}
  def apply_fact(_db, own, own, _fact), do: {:refused, {:own_host, own}}

  def apply_fact(db, _own, host, %{kind: "login", n: n, body: %{"account" => a} = body})
      when is_binary(a) and is_integer(n) do
    if login?(body) do
      told = for c <- @columns -- [:host, :account, :n], do: {c, body[Atom.to_string(c)]}
      sets = Enum.map_join(Keyword.keys(told) ++ [:n], ",", &"#{&1} = excluded.#{&1}")

      written =
        Store.insert(
          db,
          "host_logins",
          [host: host, account: a, n: n] ++ told,
          "ON CONFLICT (host, account) DO UPDATE SET #{sets} " <>
            "WHERE excluded.n > host_logins.n RETURNING n"
        )

      if written != [] and body["state"] == "waiting", do: Table.waits(db, host, a)
      {:ok, [], cues(host, written)}
    else
      {:refused, :bad_login}
    end
  end

  def apply_fact(db, _own, host, %{kind: "accounts", body: %{"accounts" => names}})
      when is_list(names) do
    if Enum.all?(names, &is_binary/1) do
      gone = "host = ?1 AND account NOT IN (SELECT value FROM json_each(?2)) RETURNING n"
      args = [host, Store.text(names)]
      {:ok, [], cues(host, Store.query(db, "DELETE FROM host_logins WHERE #{gone}", args))}
    else
      {:refused, :bad_login}
    end
  end

  def apply_fact(_db, _own, _host, _fact), do: {:refused, :bad_login}

  defp cues(_host, []), do: []
  defp cues(host, _changed), do: [%{topic: "logins:#{host}"}]

  # A refused login has its time, or no prompt would ever show it.
  defp login?(%{"state" => state} = body) do
    refused? = state in ~w(logged_out expired lost)

    state in @states and optional?(body["method"], &is_binary/1) and
      optional?(body["problem"], &is_binary/1) and optional?(body["expires_at"], &is_integer/1) and
      optional?(body["refused_at"], &is_integer/1) and
      (not refused? or is_integer(body["refused_at"]))
  end

  defp login?(_body), do: false

  defp optional?(value, is?), do: value == nil or is?.(value)

  @doc """
  `host`'s node came back with a new store, whose facts number from 1 again: each of the host's
  rows takes the next one, whatever its number. Answers as the link's `lost:` does, which runs
  it.
  """
  @spec lost(Store.db(), String.t()) :: {:ok, [], []}
  def lost(db, host) do
    Store.query(db, "UPDATE host_logins SET n = 0 WHERE host = ?1", [host])
    {:ok, [], []}
  end

  @doc """
  A person passed over a `login` or `accounts` fact of `host` that `apply_fact/4` refused. Answers as
  the link's `passed:` does, which runs it. The last value is the state of each login of the host
  from then on.

  The state of the login that a `login` fact names is `unknown`, or that of each login of the host
  when it names none. It is so until the node tells that login again, which it does once the login
  changed there. A refusal that was known keeps its time, and so its prompt: a person who logs in on
  that host makes such a change. An `accounts` fact said nothing of a login's state, so no row
  changes: that of an account which went stays until the names change once more.
  """
  @spec passed(Store.db(), String.t(), map) :: {:ok, [], [map], map}
  def passed(db, host, %{kind: "login", body: body}) do
    account = if is_binary(body["account"]), do: body["account"]
    where = "host = ?1 AND (?2 IS NULL OR account = ?2) RETURNING n"
    sql = "UPDATE host_logins SET state = 'unknown', problem = NULL WHERE #{where}"
    changed = Store.query(db, sql, [host, account])
    {:ok, [], cues(host, changed), %{logins: states(db, host)}}
  end

  def passed(db, host, _fact), do: {:ok, [], [], %{logins: states(db, host)}}

  defp states(db, host),
    do: for({{^host, account}, row} <- rows(db), into: %{}, do: {account, row.state})

  @doc """
  Removes the rows of each host that is not in `hosts`, the ones whose node the config names. An
  instance calls it at its start, before any part reads the rows: no node will tell those again.
  """
  @spec keep(Store.db(), [String.t()]) :: :ok
  def keep(db, hosts) do
    others = "host NOT IN (SELECT value FROM json_each(?1))"
    Store.query(db, "DELETE FROM host_logins WHERE #{others}", [Store.text(hosts)])
    :ok
  end

  @doc "Every row, by host and account."
  @spec rows(Store.db()) :: %{{String.t(), String.t()} => map}
  def rows(db) do
    rows = Store.select(db, "host_logins", @columns, "1 = 1", [])
    Map.new(rows, &{{&1.host, &1.account}, &1})
  end

  @doc "The rows of a login refused, oldest refusal first."
  @spec refused(Store.db()) :: [map]
  def refused(db) do
    order = "refused_at IS NOT NULL ORDER BY refused_at, host, account"
    Store.select(db, "host_logins", @columns, order, [])
  end
end
