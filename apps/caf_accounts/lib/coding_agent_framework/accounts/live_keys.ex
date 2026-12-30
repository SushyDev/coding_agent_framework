defmodule CodingAgentFramework.Accounts.LiveKeys do
  @moduledoc """
  The settings a running session takes up from its account's own `settings.json` (F-895,
  `model/tla/LiveSettings.tla`), and the rows that say which of them the framework wrote.

  Claude Code watches that file and never the file `--settings` names, and the launch file wins
  over it. So a live key reaches running sessions only from `settings.json`, and only once it is
  out of the launch files. A key joins `keys/0` by a recording of both pinned releases, never by
  a reading of the docs.

  **The table** `account_settings`, in the file the caller names, has one row per host, account
  and key:

    * `value`, what the framework wrote, and `before`, what the file held first, both JSON;
      `before` is NULL when the file had no such key;
    * `state`: `fresh` (stored, not yet seen in the file), `writing`, `written`, `contested`
      (something insists on another value, so the framework writes no more), `removing`, or
      `removed`: its `written_at` says since when the file has no value of ours (`removed/1`).
      A state of a newer build reads as `:unknown`, and `decide/4` leaves its row and the key in
      the file alone: a declared key then stays in the launch files;
    * `was`, our older value that `value` replaces, JSON: the file holds it until the change
      reaches the file, and so may still hold it after a crash. NULL once `value` was seen there;
    * `rev`, the declaration (`Accounts.Declared`) the row answers, and `written_at` (ms);
    * `set_backs`, the times (ms, a JSON list) the declared value was put back, those of one
      hour, and `theirs`, the other value found last, NULL when the key was gone.

  Every column is text or a number, so a home move rewrites an old path in one as it does in any
  text, and `HomeMove.Encoded` declares none.

  A row is stored before its file is written, so after a crash the framework knows the key is
  its own. `decide/4` is pure; `Accounts` calls it at a tree start and for an act, and
  `Mains.Import` reads the rows to tell the framework's file from a person's.

      iex> alias CodingAgentFramework.Accounts.LiveKeys
      iex> declared = %{rev: 1, keys: %{"idleCompaction" => false}}
      iex> {rows, settings} = LiveKeys.decide(%{}, %{"theme" => "dark"}, declared, 1)
      iex> {rows["idleCompaction"].state, settings}
      {:fresh, %{"idleCompaction" => false, "theme" => "dark"}}
      iex> LiveKeys.settled(rows, 2)["idleCompaction"].state
      :written
  """

  alias CodingAgentFramework.Store

  @keys ~w(awaySummaryEnabled idleCompaction workflowKeywordTriggerEnabled)
  @table "account_settings"
  @schema """
  CREATE TABLE IF NOT EXISTS account_settings (
    host TEXT NOT NULL,
    account TEXT NOT NULL,
    key TEXT NOT NULL,
    value TEXT NOT NULL,
    before TEXT,
    was TEXT,
    state TEXT NOT NULL,
    rev INTEGER NOT NULL,
    theirs TEXT,
    set_backs TEXT NOT NULL,
    written_at INTEGER,
    PRIMARY KEY (host, account, key)
  );
  """
  @columns [:key, :value, :before, :was, :state, :rev, :theirs, :set_backs, :written_at]
  @states ~w(fresh writing written contested removing removed)a

  # Something that puts its value back this often within the hour is not a person's one change.
  @max_set_backs 3
  @hour 3_600_000

  @typedoc "Where an account's rows are: the table's file, the host and the account."
  @type at :: %{db: String.t(), host: String.t(), account: String.t()}
  @typedoc "A key's value in a file, `:error` when the file has no such key."
  @type held :: {:ok, term} | :error
  @type row :: %{
          value: term,
          before: held,
          was: held,
          state: :fresh | :writing | :written | :contested | :removing | :removed | :unknown,
          rev: pos_integer,
          theirs: held,
          set_backs: [integer],
          written_at: integer | nil
        }
  @type rows :: %{String.t() => row}

  @doc """
  The keys a running session was recorded to take up from `settings.json`.

      iex> "idleCompaction" in CodingAgentFramework.Accounts.LiveKeys.keys()
      true
      iex> "autoCompactWindow" in CodingAgentFramework.Accounts.LiveKeys.keys()
      false
  """
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc """
  The Claude Code releases `keys/0` was recorded on.

      iex> "2.1.354" in CodingAgentFramework.Accounts.LiveKeys.releases()
      true
  """
  @spec releases() :: [String.t()]
  def releases, do: ["2.1.322", "2.1.354", "2.1.358"]

  @doc """
  The live keys the shared settings declare that go to `settings.json`. A key a kind's settings
  name stays in the launch files, since the account's file reaches every kind. So does one whose
  value is no boolean, as each live key's is: Claude Code might drop the person's whole file for
  it.

      iex> alias CodingAgentFramework.Accounts.LiveKeys
      iex> shared = %{"idleCompaction" => false, "awaySummaryEnabled" => false, "theme" => "dark"}
      iex> LiveKeys.declared(shared, %{main: %{}, delegate: %{"awaySummaryEnabled" => nil}})
      %{"idleCompaction" => false}
  """
  @spec declared(map, %{atom => map}) :: %{String.t() => boolean}
  def declared(shared, kinds) do
    for key <- @keys,
        is_boolean(shared[key]),
        not Enum.any?(kinds, fn {_kind, own} -> is_map_key(own, key) end),
        into: %{},
        do: {key, shared[key]}
  end

  @doc """
  Compares the file's `settings` with `rows` and the `declared` keys at `now` (ms), and answers
  the rows to store and the settings to write. The rows are stored first. `declared` is the
  declaration's `rev` and its live `keys` (`declared/2`).

  - A key with no row starts one, with what the file holds as its `before`.
  - A written key that holds another value is set back. After three set-backs within an hour it
    is `contested`: the file is left as it is until a declaration of another `rev`, of the same
    value too, which starts the set-backs anew.
  - A key no longer declared gets its `before` back when the file still holds our value, or the
    older one of a change that was cut short. When it holds another, that one is the person's and
    stays. Either way the row is `removing`, and `settled/2` ends it.
  """
  @spec decide(rows, map, %{rev: pos_integer, keys: %{String.t() => boolean}}, integer) ::
          {rows, map}
  def decide(rows, settings, %{rev: rev, keys: keys}, now) do
    (Map.keys(rows) ++ Map.keys(keys))
    |> Enum.uniq()
    |> Enum.reduce({rows, settings}, fn key, {rows, settings} ->
      held = Map.fetch(settings, key)

      case {rows, keys} do
        # A newer build's row: only that build knows whose value the file has.
        {%{^key => %{state: :unknown}}, _} ->
          {rows, settings}

        {_, %{^key => value}} ->
          row = wanted(rows[key], value, held, rev, now)

          settings =
            if row.state == :contested, do: settings, else: put(settings, key, {:ok, value})

          {Map.put(rows, key, row), settings}

        _ ->
          row = rows[key]
          settings = if ours?(row, held), do: put(settings, key, row.before), else: settings
          {Map.put(rows, key, %{row | state: :removing}), settings}
      end
    end)
  end

  # Whether what the file holds is ours: the row's value, or the one it was to replace.
  defp ours?(_row, :error), do: false
  defp ours?(row, held), do: held in [{:ok, row.value}, row.was]

  defp put(settings, key, {:ok, value}), do: Map.put(settings, key, value)
  defp put(settings, key, :error), do: Map.delete(settings, key)

  defp wanted(nil, value, held, rev, _now), do: fresh(value, held, rev)

  # A removal cut short, and the key declared again: `before` holds only if our value does.
  defp wanted(%{state: :removing} = row, value, held, rev, _now) do
    if ours?(row, held),
      do: anew(row, value, held, rev),
      else: fresh(value, held, rev)
  end

  defp wanted(%{value: value, rev: rev} = row, value, held, rev, now) do
    case row.state do
      :contested -> row
      _ when held == {:ok, value} -> row
      :fresh -> %{row | before: held}
      :writing -> row
      :written -> set_back(row, held, now)
    end
  end

  # A new declaration, and its set-backs start anew.
  defp wanted(%{state: :fresh} = row, value, held, rev, _now) when held != {:ok, row.value},
    do: fresh(value, held, rev)

  # The file already has it: nothing is written, so `written_at` stays the time of our write.
  defp wanted(%{state: :written, value: value} = row, value, {:ok, value}, rev, _now),
    do: %{row | rev: rev, theirs: :error, set_backs: []}

  defp wanted(row, value, held, rev, _now), do: anew(row, value, held, rev)

  defp set_back(row, held, now) do
    recent = Enum.filter(row.set_backs, &(&1 > now - @hour))

    if length(recent) >= @max_set_backs,
      do: %{row | state: :contested, theirs: held, set_backs: recent},
      else: %{row | state: :writing, theirs: held, set_backs: recent ++ [now]}
  end

  defp fresh(value, before, rev) do
    %{
      value: value,
      before: before,
      was: :error,
      state: :fresh,
      rev: rev,
      theirs: :error,
      set_backs: [],
      written_at: nil
    }
  end

  defp anew(row, value, held, rev) do
    was = if value != row.value and held == {:ok, row.value}, do: held, else: row.was
    row = %{row | value: value, was: was, state: :writing, rev: rev}
    %{row | theirs: :error, set_backs: []}
  end

  @doc """
  The keys of `old` whose value the file no longer holds, by the rows `new` of a compare for the
  same declaration: set back, or contested. What a session was told of them is no longer true.
  """
  @spec taken_back(rows, rows) :: [String.t()]
  def taken_back(old, new) do
    for {key, %{state: :written, rev: rev}} <- old,
        match?(%{rev: ^rev, state: state} when state in [:writing, :contested], new[key]),
        do: key
  end

  @doc "The rows once the file holds what `decide/4` answered, at `now` (ms)."
  @spec settled(rows, integer) :: rows
  def settled(rows, now) do
    Map.new(rows, fn {key, row} ->
      case row.state do
        :removing -> {key, %{row | state: :removed, written_at: now}}
        state when state in [:fresh, :writing] -> {key, seen(row, now)}
        _ -> {key, row}
      end
    end)
  end

  defp seen(row, now), do: %{row | state: :written, was: :error, written_at: now}

  @doc "An account's rows, by key, without the removed ones: the framework has nothing in force there."
  @spec read(at) :: {:ok, rows} | {:refused, {:sqlite, term}}
  def read(at) do
    with {:ok, rows} <- all(at),
         do: {:ok, for({key, row} <- rows, row.state != :removed, into: %{}, do: {key, row})}
  end

  @doc """
  The keys the framework took out of the account's file, each with when (ms): a session that
  began or posted after it no longer runs our value.
  """
  @spec removed(at) :: {:ok, %{String.t() => integer}} | {:refused, {:sqlite, term}}
  def removed(at) do
    with {:ok, rows} <- all(at),
         do: {:ok, for({key, %{state: :removed} = r} <- rows, into: %{}, do: {key, r.written_at})}
  end

  # A file not made yet, such as at a node's first start, has none.
  defp all(at) do
    if File.exists?(at.db),
      do: Store.read_only(at.db, @table, [], &select(&1, at)),
      else: {:ok, []}
  end

  @doc """
  Stores what changed from `old` to `new`, all or nothing. Only the changed columns of a row are
  written, so a `before` an import stores meanwhile stays. `wait:` is how long, in ms, it waits
  for a busy file: a tree's start needs this write and waits as an open does
  (`Store.start_bound/0`), and an act in a running tree does not (`Store.busy_bound/0`). `also:`
  is a function of the connection that runs in the same write.
  """
  @spec store(at, rows, rows, keyword) :: :ok | {:refused, {:sqlite, term}}
  def store(_at, same, same, _opts), do: :ok

  def store(at, old, new, opts) do
    set = fn db ->
      for {key, _} <- old, not is_map_key(new, key) do
        Store.query(db, "DELETE FROM #{@table} WHERE #{own(1)}", ids(at, key))
      end

      for {key, row} <- new, row != old[key], do: save(db, at, key, old[key], row)
      if also = opts[:also], do: also.(db)
    end

    write(at, set, Keyword.fetch!(opts, :wait))
  end

  @doc """
  Stores what a person's imported file held of keys the framework has in force, as their
  `before`: a removal then gives the person's value back.
  """
  @spec imported(at, %{String.t() => term}) :: :ok | {:refused, {:sqlite, term}}
  def imported(_at, theirs) when theirs == %{}, do: :ok

  def imported(at, theirs) do
    sql = "UPDATE #{@table} SET before = ?4 WHERE #{own(1)} AND state = 'written'"

    set = fn db ->
      for {key, value} <- theirs, do: Store.query(db, sql, ids(at, key) ++ [encode({:ok, value})])
    end

    write(at, set, Store.busy_bound())
  end

  defp write(at, fun, wait) do
    with {:ok, _} <- Store.write(at.db, @schema, fun, wait: wait), do: :ok
  end

  defp save(db, at, key, nil, row) do
    fields = [host: at.host, account: at.account, key: key] ++ dump(row)
    Store.upsert(db, @table, fields)
  end

  defp save(db, at, key, old, row) do
    fields = dump(row) -- dump(old)

    sets =
      fields |> Enum.with_index(4) |> Enum.map_join(", ", fn {{c, _}, i} -> "#{c} = ?#{i}" end)

    args = ids(at, key) ++ Keyword.values(fields)
    Store.query(db, "UPDATE #{@table} SET #{sets} WHERE #{own(1)}", args)
  end

  defp own(from), do: "host = ?#{from} AND account = ?#{from + 1} AND key = ?#{from + 2}"
  defp ids(at, key), do: [at.host, at.account, key]

  defp select(db, at) do
    for r <-
          Store.select(db, @table, @columns, "host = ?1 AND account = ?2", [at.host, at.account]) do
      {r.key,
       %{
         value: JSON.decode!(r.value),
         before: decode(r.before),
         was: decode(r.was),
         state: Enum.find(@states, :unknown, &(Atom.to_string(&1) == r.state)),
         rev: r.rev,
         theirs: decode(r.theirs),
         set_backs: JSON.decode!(r.set_backs),
         written_at: r.written_at
       }}
    end
  end

  defp dump(row) do
    [
      value: JSON.encode!(row.value),
      before: encode(row.before),
      was: encode(row.was),
      state: Atom.to_string(row.state),
      rev: row.rev,
      theirs: encode(row.theirs),
      set_backs: JSON.encode!(row.set_backs),
      written_at: row.written_at
    ]
  end

  # A JSON null is a value; a key the file does not have is NULL.
  defp encode({:ok, value}), do: JSON.encode!(value)
  defp encode(:error), do: nil
  defp decode(nil), do: :error
  defp decode(text), do: {:ok, JSON.decode!(text)}
end
