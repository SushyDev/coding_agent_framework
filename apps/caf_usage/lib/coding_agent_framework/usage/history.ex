defmodule CodingAgentFramework.Usage.History do
  @moduledoc """
  `usage_history`: what each account's reading was, over time, in `Usage`'s file. A row is
  appended in the write that changes the reading, and none is ever pruned.

  A row is written for an account's first reading, a new reset, a new or other limit, a weekly
  share that moved by a point or more, or a five-hour share that moved by five, each against
  the account's last row. A change of source alone writes at most one row an hour, since two
  sources that both report would otherwise take turns at every reading.
  """

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Page

  @columns ~w(account seen_at used resets_at five_used five_resets_at limited_until
              limit_window source)a
  @week_step 1.0
  @five_step 5.0
  @source_every 3_600_000

  @schema """
  CREATE TABLE IF NOT EXISTS usage_history (
    id INTEGER PRIMARY KEY, at INTEGER NOT NULL, account TEXT NOT NULL, seen_at INTEGER,
    used REAL, resets_at INTEGER, five_used REAL, five_resets_at INTEGER,
    limited_until INTEGER, limit_window TEXT, source TEXT);
  CREATE INDEX IF NOT EXISTS usage_history_at ON usage_history (at);
  CREATE INDEX IF NOT EXISTS usage_history_account ON usage_history (account, at);
  """

  @doc "The table and its indexes, part of `Usage`'s schema."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc "Appends each put account's row where it matters, at `at` (ms), in the caller's transaction."
  @spec append(Store.db(), [{:put, String.t(), map} | {:delete, String.t()}], integer) :: :ok
  def append(db, changes, at) do
    for {:put, account, _} <- changes,
        [row] <- [Store.select(db, "usage_readings", @columns, "account = ?1", [account])],
        row.used || row.five_used || row.limited_until,
        matters?(last(db, account), row, at) do
      Store.insert(db, "usage_history", [at: at] ++ Enum.map(@columns, &{&1, row[&1]}))
    end

    :ok
  end

  @doc """
  The rows in the file at `path`, oldest first (`Store.Page.read/3`'s `from:`, `until:`,
  `limit:` and `next:`, and `account:`). Each has `at`, when it was written (ms), `seen_at`,
  when the reading was seen (ms), `account`, `used` and `five_used` (percent), `resets_at`,
  `five_resets_at` and `limited_until` (Unix seconds), `limit_window` and `source`.

      History.read(path, account: "a", from: since)
      #=> {:ok, %{rows: [%{account: "a", used: 41.0, ...}], next: nil}}
  """
  @spec read(String.t(), keyword | map) :: {:ok, map} | {:refused, term}
  def read(path, query) do
    with {:ok, page} <-
           Page.read(path, query,
             table: "usage_history",
             time: :at,
             columns: @columns,
             filters: [:account]
           ),
         do: {:ok, %{page | rows: Enum.map(page.rows, &Map.delete(&1, :id))}}
  end

  defp last(db, account) do
    db
    |> Store.select(
      "usage_history",
      [:at | @columns],
      "account = ?1 ORDER BY at DESC, id DESC LIMIT 1",
      [account]
    )
    |> List.first()
  end

  defp matters?(nil, _row, _at), do: true

  defp matters?(last, row, at) do
    Enum.any?(~w(resets_at five_resets_at limited_until limit_window)a, &(last[&1] != row[&1])) or
      moved?(last.used, row.used, @week_step) or
      moved?(last.five_used, row.five_used, @five_step) or
      (last.source != row.source and at - last.at >= @source_every)
  end

  defp moved?(a, b, step) when is_number(a) and is_number(b), do: abs(b - a) >= step
  defp moved?(a, b, _step), do: a != b
end
