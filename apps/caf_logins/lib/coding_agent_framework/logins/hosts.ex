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
  Writes the row a node's `login` fact changes, on the link's connection and in its transaction.
  `own` is the instance's own host: its logins are `Logins`' rows, so a fact that names it is
  refused, and one login never has two rows. Answers as the link's `apply:` does, with a cue
  `logins:<host>` when the row changed; `{:refused, {:own_host, host}}`; or `{:refused,
  :bad_login}` for a fact out of shape.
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

      {:ok, [], if(written == [], do: [], else: [%{topic: "logins:#{host}"}])}
    else
      {:refused, :bad_login}
    end
  end

  def apply_fact(_db, _own, _host, _fact), do: {:refused, :bad_login}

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
