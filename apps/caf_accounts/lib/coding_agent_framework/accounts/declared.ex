defmodule CodingAgentFramework.Accounts.Declared do
  @moduledoc """
  The settings declared for a host's sessions (F-895, `model/tla/LiveSettings.tla`): what the
  accounts' files are written from and what each session is judged by.

  Two things declare. A tree start declares the app's config (`start/4`), and an act declares in
  a running tree (`act/4`). Each new declaration has a new `rev`, and the newest one counts:

    * a tree start whose config says the same keeps the `rev`;
    * one whose config differs replaces the declaration. When that was an act no tree start ever
      found in the config, its row says `not_stored` and the log names it: no act is lost in
      silence. An app keeps an act by storing it in its config first;
    * while the tree runs, the stored declaration counts, never the config the tree began with.

  `permissions`, `hooks`, `env` and `autoMode` are the config's alone (`config_only/0`). An act
  that names one is refused, and none is stored here, since they may hold secrets. `settings/2`
  puts the config's own back.

  **The table** `settings_declared`, in the file the caller names, has one row per host and
  `rev`: `settings` and `by_kind`, both JSON; `by`, who declared, `config` for a tree start;
  `declared_at` (ms); `in_config`, 1 once a tree start found it in the config; and `replaced`,
  NULL for the newest, else `replaced` or `not_stored`. Every column is text or a number, so a
  home move rewrites an old path in one as in any text, and `HomeMove.Encoded` declares none.

      iex> alias CodingAgentFramework.Accounts.Declared
      iex> at = %{db: Path.join(CodingAgentFramework.TestHost.test_dir(), "declared.db"), host: "ws"}
      iex> {:ok, %{rev: 1}} = Declared.start(at, %{"idleCompaction" => true}, %{}, 1)
      iex> Declared.act(at, %{"idleCompaction" => false}, "operator", 2)
      {:ok, 2}
      iex> {:ok, newest} = Declared.newest(at)
      iex> {newest.rev, newest.settings, newest.by}
      {2, %{"idleCompaction" => false}, "operator"}
  """

  alias CodingAgentFramework.Accounts.KeepChats
  alias CodingAgentFramework.Store

  require Logger

  @config_only ~w(autoMode env hooks permissions)
  @table "settings_declared"
  @schema """
  CREATE TABLE IF NOT EXISTS settings_declared (
    host TEXT NOT NULL,
    rev INTEGER NOT NULL,
    settings TEXT NOT NULL,
    by_kind TEXT NOT NULL,
    by TEXT NOT NULL,
    declared_at INTEGER NOT NULL,
    in_config INTEGER NOT NULL,
    replaced TEXT,
    PRIMARY KEY (host, rev)
  );
  """
  @columns [:rev, :settings, :by_kind, :by, :declared_at, :in_config, :replaced]

  @typedoc "Where a host's declarations are: the table's file and the host."
  @type at :: %{:db => String.t(), :host => String.t(), optional(atom) => term}
  @typedoc "One declaration. `by_kind` has the kinds' names as strings."
  @type t :: %{
          rev: pos_integer,
          settings: map,
          by_kind: map,
          by: String.t(),
          declared_at: integer,
          in_config: boolean,
          replaced: nil | :replaced | :not_stored
        }

  @doc """
  The keys only the config declares.

      iex> CodingAgentFramework.Accounts.Declared.config_only()
      ["autoMode", "env", "hooks", "permissions"]
  """
  @spec config_only() :: [String.t()]
  def config_only, do: @config_only

  @doc """
  Declares the config's `settings` and `by_kind` at a tree start, at `now` (ms), and answers the
  declaration in force. It waits for a busy file as an open does, since the start needs it.
  `{:refused, {:not_json, :settings}}` for a value JSON has no form for.
  """
  @spec start(at, map, map, integer) :: {:ok, t} | {:refused, term}
  def start(at, settings, by_kind, now) do
    kinds = Map.new(by_kind, fn {kind, own} -> {kind, Map.drop(own, @config_only)} end)

    with {:ok, settings} <- json(Map.drop(settings, @config_only)),
         {:ok, kinds} <- json(kinds),
         declare = &start_in(&1, at.host, settings, kinds, now),
         {:ok, {declared, lost}} <-
           Store.write(at.db, @schema, declare, wait: Store.start_bound()) do
      if lost, do: Logger.warning(lost_text(lost, declared))
      {:ok, declared}
    end
  end

  defp start_in(db, host, settings, kinds, now) do
    case last(db, host) do
      %{settings: ^settings, by_kind: ^kinds} = same ->
        sql = "UPDATE #{@table} SET in_config = 1 WHERE host = ?1 AND rev = ?2"
        Store.query(db, sql, [host, same.rev])
        {%{same | in_config: true}, nil}

      old ->
        why = if old && not old.in_config, do: :not_stored, else: :replaced
        new = put(db, host, old, why, {settings, kinds, "config", now, true})
        {new, if(why == :not_stored, do: old)}
    end
  end

  # The keys alone: a value may be private.
  defp lost_text(lost, new) do
    differ =
      for key <- Enum.uniq(Map.keys(lost.settings) ++ Map.keys(new.settings)),
          Map.fetch(lost.settings, key) != Map.fetch(new.settings, key),
          do: key

    "caf accounts: the settings #{lost.by} declared (rev #{lost.rev}) were not in the config, " <>
      "which replaces them (rev #{new.rev}): #{Enum.join(Enum.sort(differ), ", ")}"
  end

  @doc """
  Declares `settings` in a running tree, whole, in the place of the shared settings declared so
  far; the kinds' own stay. Answers the new `rev`, also for the same settings: a contested key
  is then tried again. `by` says who acts and `now` is in ms.

  `cleanupPeriodDays` (`KeepChats`, F-1055) is the config's alone too: the new declaration keeps
  the old one's.

  Refused, and nothing stored: `{:refused, {:config_only, keys}}` for that key and those of
  `config_only/0`, whatever their values; `{:refused, {:bad, :settings}}` for no map with string keys;
  `{:refused, {:not_json, :settings}}`; and `{:refused, :not_declared}` before the first start.

      iex> CodingAgentFramework.Accounts.Declared.act(%{db: "/none", host: "ws"}, %{"env" => %{}}, "op", 1)
      {:refused, {:config_only, ["env"]}}
  """
  @spec act(at, map, String.t(), integer) :: {:ok, pos_integer} | {:refused, term}
  def act(at, settings, by, now) when is_binary(by) and by != "" do
    with :ok <- may_act(settings),
         {:ok, settings} <- json(settings),
         {:ok, answer} <-
           Store.write(at.db, @schema, &act_in(&1, at.host, settings, by, now),
             wait: Store.busy_bound()
           ),
         do: answer
  end

  defp act_in(db, host, settings, by, now) do
    case last(db, host) do
      nil ->
        {:refused, :not_declared}

      old ->
        settings = Map.merge(settings, Map.take(old.settings, [KeepChats.key()]))
        {:ok, put(db, host, old, :replaced, {settings, old.by_kind, by, now, false}).rev}
    end
  end

  @doc """
  Whether an act may declare `settings`: `:ok`, or `act/4`'s refusal by the keys alone.

      iex> CodingAgentFramework.Accounts.Declared.may_act(%{"hooks" => %{}})
      {:refused, {:config_only, ["hooks"]}}
  """
  @spec may_act(term) :: :ok | {:refused, term}
  def may_act(settings) when is_map(settings) do
    own = Enum.filter([KeepChats.key() | @config_only], &is_map_key(settings, &1))

    cond do
      not Enum.all?(Map.keys(settings), &is_binary/1) -> {:refused, {:bad, :settings}}
      own != [] -> {:refused, {:config_only, own}}
      true -> :ok
    end
  end

  def may_act(_settings), do: {:refused, {:bad, :settings}}

  @doc "The declaration in force, `{:ok, nil}` before the host's first tree start."
  @spec newest(at) :: {:ok, t | nil} | {:refused, {:sqlite, term}}
  def newest(at), do: Store.read_only(at.db, @table, nil, &last(&1, at.host))

  @doc "The newest `rev` of `host` on the connection `db`, nil for none. The table must exist."
  @spec rev(Store.db(), String.t()) :: pos_integer | nil
  def rev(db, host) do
    [[rev]] = Store.query(db, "SELECT max(rev) FROM #{@table} WHERE host = ?1", [host])
    rev
  end

  @doc """
  The declaration of `rev`, `{:ok, nil}` for none. Its `replaced` says what became of an act:
  nil while it is in force, `:replaced` by a newer declaration, or `:not_stored`.
  """
  @spec get(at, pos_integer) :: {:ok, t | nil} | {:refused, {:sqlite, term}}
  def get(at, rev) do
    Store.read_only(at.db, @table, nil, fn db ->
      one(db, "host = ?1 AND rev = ?2", [at.host, rev])
    end)
  end

  @doc """
  Every declaration of the host, newest first; `{:ok, []}` before its first tree start. Nothing
  removes one, and each comes from a changed config or an act.
  """
  @spec history(at) :: {:ok, [t]} | {:refused, {:sqlite, term}}
  def history(at) do
    Store.read_only(at.db, @table, [], fn db ->
      db
      |> Store.select(@table, @columns, "host = ?1 ORDER BY rev DESC", [at.host])
      |> Enum.map(&decoded/1)
    end)
  end

  @doc """
  The settings `declared` gives a session of `kind` (`"main"` or `"delegate"`), as `Accounts`
  puts them into its launch file: the kind's own over the shared ones, a nil dropping a key.

      iex> declared = %{settings: %{"a" => 1, "b" => 2}, by_kind: %{"main" => %{"a" => nil}}}
      iex> CodingAgentFramework.Accounts.Declared.of_kind(declared, "main")
      %{"b" => 2}
  """
  @spec of_kind(%{:settings => map, :by_kind => map, optional(atom) => term}, String.t()) :: map
  def of_kind(declared, kind) do
    declared.settings
    |> Map.merge(declared.by_kind[kind] || %{}, fn
      "skillOverrides", %{} = shared, %{} = own -> Map.merge(shared, own)
      _key, _shared, own -> own
    end)
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  @doc """
  The whole shared settings of `declared`: its own, with the config-only keys of the config's.

      iex> CodingAgentFramework.Accounts.Declared.settings(
      ...>   %{settings: %{"idleCompaction" => false}},
      ...>   %{"idleCompaction" => true, "permissions" => %{"deny" => ["WebFetch"]}})
      %{"idleCompaction" => false, "permissions" => %{"deny" => ["WebFetch"]}}
  """
  @spec settings(%{:settings => map, optional(atom) => term}, map) :: map
  def settings(declared, config),
    do: Map.merge(declared.settings, Map.take(config, @config_only))

  # One write: what becomes of the old declaration is stored with the new one.
  defp put(db, host, old, why, {settings, kinds, by, now, in_config}) do
    if old do
      sql = "UPDATE #{@table} SET replaced = ?3 WHERE host = ?1 AND rev = ?2"
      Store.query(db, sql, [host, old.rev, Atom.to_string(why)])
    end

    new = %{
      rev: if(old, do: old.rev, else: 0) + 1,
      settings: settings,
      by_kind: kinds,
      by: by,
      declared_at: now,
      in_config: in_config,
      replaced: nil
    }

    Store.insert(db, @table,
      host: host,
      rev: new.rev,
      settings: JSON.encode!(settings),
      by_kind: JSON.encode!(kinds),
      by: by,
      declared_at: now,
      in_config: if(in_config, do: 1, else: 0)
    )

    new
  end

  defp last(db, host), do: one(db, "host = ?1 ORDER BY rev DESC LIMIT 1", [host])

  defp one(db, where, args) do
    case Store.select(db, @table, @columns, where, args) do
      [] -> nil
      [r] -> decoded(r)
    end
  end

  defp decoded(r) do
    %{
      r
      | settings: JSON.decode!(r.settings),
        by_kind: JSON.decode!(r.by_kind),
        in_config: r.in_config == 1,
        replaced: replaced(r.replaced)
    }
  end

  defp replaced(nil), do: nil
  defp replaced("replaced"), do: :replaced
  defp replaced("not_stored"), do: :not_stored

  # As the table gives it back, so an atom key or value of a config compares equal.
  defp json(term) do
    {:ok, term |> JSON.encode!() |> JSON.decode!()}
  rescue
    _ in [Protocol.UndefinedError, ArgumentError, ErlangError] ->
      {:refused, {:not_json, :settings}}
  end
end
