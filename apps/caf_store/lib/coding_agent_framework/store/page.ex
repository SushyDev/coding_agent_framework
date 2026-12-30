defmodule CodingAgentFramework.Store.Page do
  @moduledoc """
  A page of a table's rows by their time, read from the file with no process in between, as
  an app reads a history. Rows come oldest first, and a cursor takes the next page.
  """

  alias CodingAgentFramework.Store

  @limit 500
  @max_limit 5_000

  @doc """
  Reads `table` (with `columns`) in the file at `path`, ordered by its `time` column (ms).

  `query`, a keyword list or a map, takes `from:` (inclusive) and `until:` (exclusive) in ms,
  `limit:` (#{@limit}, at most #{@max_limit}), `next:` (the cursor of the page before) and each
  name in `filters`, a column that must equal its text. `spec` may give `where:`, a condition
  of its own. A file that has no such table yet has no rows.

      Page.read(path, [from: 0, limit: 2], table: "usage_history", time: :at,
        columns: [:account, :used], filters: [:account])
      #=> {:ok, %{rows: [%{account: "a", used: 4.0, at: 1, id: 1}], next: nil}}
  """
  @spec read(String.t(), keyword | map, keyword) ::
          {:ok, %{rows: [map], next: String.t() | nil}} | {:refused, term}
  def read(path, query, spec) do
    filters = Keyword.get(spec, :filters, [])

    with {:ok, q} <- query(query, [:from, :until, :limit, :next | filters]),
         {:ok, after_row} <- cursor(q[:next]) do
      Store.snapshot(path, fn db, tables ->
        if spec[:table] in tables,
          do: page(db, spec, q, after_row, filters),
          else: %{rows: [], next: nil}
      end)
    end
  end

  defp query(query, keys) do
    if is_map(query) or Keyword.keyword?(query) do
      q = Map.new(query)

      case Enum.find(q, fn {key, value} -> key not in keys or not valid?(key, value) end) do
        nil -> {:ok, q}
        {key, _} -> {:refused, {:bad, key}}
      end
    else
      {:refused, {:bad, :query}}
    end
  end

  defp valid?(_key, nil), do: true
  defp valid?(key, value) when key in [:from, :until], do: is_integer(value)
  defp valid?(:limit, value), do: is_integer(value) and value in 1..@max_limit
  defp valid?(_key, value), do: is_binary(value)

  defp cursor(nil), do: {:ok, nil}

  defp cursor(text) do
    with [at, id] <- String.split(text, "."),
         {at, ""} <- Integer.parse(at),
         {id, ""} <- Integer.parse(id) do
      {:ok, {at, id}}
    else
      _ -> {:refused, {:bad, :next}}
    end
  end

  defp page(db, spec, q, after_row, filters) do
    time = spec[:time]
    limit = q[:limit] || @limit

    conditions =
      [{"#{time} >= ?", [q[:from]]}, {"#{time} < ?", [q[:until]]}] ++
        Enum.map(filters, &{"#{&1} = ?", [q[&1]]}) ++
        [{"(#{time}, id) > (?, ?)", Tuple.to_list(after_row || {nil, nil})}]

    conditions = Enum.reject(conditions, fn {_, args} -> nil in args end)
    where = Enum.map(conditions, &elem(&1, 0))
    where = if spec[:where], do: [spec[:where] | where], else: where
    columns = [:id, time | spec[:columns]]

    found =
      Store.select(
        db,
        spec[:table],
        columns,
        Enum.join(["1 = 1" | where], " AND ") <> " ORDER BY #{time}, id LIMIT #{limit + 1}",
        Enum.flat_map(conditions, &elem(&1, 1))
      )

    {rows, more} = Enum.split(found, limit)
    next = with [_ | _] <- more, %{id: id} = last <- List.last(rows), do: "#{last[time]}.#{id}"
    %{rows: rows, next: if(is_binary(next), do: next)}
  end
end
