defmodule CodingAgentFramework.Records.Order do
  @moduledoc """
  The order of a container's members (F-883; `RecordPlans.tla`): each `contains` link has a
  `place`, an integer that grows along the list. `CodingAgentFramework.Records` calls it in its
  own transactions. A place is only compared, so an unlink leaves a gap and closes none.

  **The order never contradicts `blocks`** (`OrderKeepsBlocks`): of two live members, the one that
  blocks stands before the one it blocks. `position/4` checks a member's own pairs where it is
  put, `against/3` a new `blocks` link in every live container that holds both ends. A deleted
  member keeps its place and blocks nothing.

  **Links with no place**, made before the column or by an older version, get one in `seal/1`,
  which each open of the file runs.

      iex> alias CodingAgentFramework.Records.Order
      iex> members = [{1, true}, {2, true}, {3, true}]
      iex> Order.position(members, 9, [{9, 2}], :any)
      {:ok, 2}
      iex> Order.position(members, 9, [{9, 2}], :last)
      {:wrong, [{9, 2}]}
      iex> Order.position(members, 9, [{1, 9}], :last)
      {:ok, nil}
  """

  alias CodingAgentFramework.Store

  @typedoc "Where a member goes: the last position that fits, the end, or before a member."
  @type want :: :any | :last | {:before, integer}
  @typedoc "A `blocks` link: who blocks, and who waits."
  @type pair :: {integer, integer}

  @contains "from_id = ?1 AND type = 'contains'"

  @doc "The members of `container` in order, each with whether it is live."
  @spec members(Store.db(), integer) :: [{integer, boolean}]
  def members(db, container) do
    sql =
      "SELECT l.to_id, r.deleted_at IS NULL FROM record_links l JOIN records r ON r.id = l.to_id " <>
        "WHERE l.from_id = ?1 AND l.type = 'contains' ORDER BY l.place, l.id"

    for [id, live] <- Store.query(db, sql, [container]), do: {id, live == 1}
  end

  @doc "The `blocks` links that name `id`."
  @spec pairs(Store.db(), integer) :: [pair]
  def pairs(db, id) do
    sql =
      "SELECT from_id, to_id FROM record_links WHERE type = 'blocks' AND " <>
        "(from_id = ?1 OR to_id = ?1) ORDER BY id"

    for [from, to] <- Store.query(db, sql, [id]), do: {from, to}
  end

  @doc """
  Where `id` goes among `members` (without it) when its `blocks` links are `pairs`: `{:ok,
  before}`, the member it stands before or nil for the end, or `{:wrong, pairs}`, the links that
  position contradicts. For `:any` it is the last position that contradicts none, and `{:wrong,
  pairs}` only when there is none.
  """
  @spec position([{integer, boolean}], integer, [pair], want) ::
          {:ok, integer | nil} | {:wrong, [pair, ...]}
  def position(members, id, pairs, want) do
    at = for {{m, true}, i} <- Enum.with_index(members), into: %{}, do: {m, i}
    pairs = for {a, b} = p <- pairs, other = if(a == id, do: b, else: a), at[other], do: p
    # The first member it blocks: any later position is past that one.
    first =
      pairs |> Enum.filter(&(elem(&1, 0) == id)) |> Enum.min_by(&at[elem(&1, 1)], fn -> nil end)

    i =
      case want do
        {:before, m} -> Map.fetch!(at, m)
        :any when first != nil -> at[elem(first, 1)]
        _ -> length(members)
      end

    wrong = Enum.filter(pairs, fn {a, b} -> if(a == id, do: at[b] < i, else: at[a] >= i) end)

    case {wrong, want} do
      {[], _} -> {:ok, with({m, _} <- Enum.at(members, i), do: m)}
      # Both sides of what leaves no position: the one it blocks, and those that block it.
      {_, :any} -> {:wrong, [first | wrong]}
      _ -> {:wrong, wrong}
    end
  end

  @doc "Puts member `id` of `container` before the member `before`, or at the end for nil."
  @spec put(Store.db(), integer, integer, integer | nil) :: :ok
  def put(db, container, id, nil) do
    Store.query(
      db,
      "UPDATE record_links SET place = (SELECT COALESCE(MAX(place), 0) + 1 FROM record_links " <>
        "WHERE #{@contains}) WHERE #{@contains} AND to_id = ?2",
      [container, id]
    )

    :ok
  end

  def put(db, container, id, before) do
    [[place]] =
      Store.query(db, "SELECT place FROM record_links WHERE #{@contains} AND to_id = ?2", [
        container,
        before
      ])

    Store.query(
      db,
      "UPDATE record_links SET place = CASE WHEN to_id = ?2 THEN ?3 ELSE place + 1 END " <>
        "WHERE #{@contains} AND (place >= ?3 OR to_id = ?2)",
      [container, id, place]
    )

    :ok
  end

  @doc "The first live container in which `blocked` stands before `blocker`, or nil."
  @spec against(Store.db(), integer, integer) :: integer | nil
  def against(db, blocker, blocked) do
    sql =
      "SELECT a.from_id FROM record_links a JOIN record_links b ON b.from_id = a.from_id " <>
        "JOIN records c ON c.id = a.from_id WHERE a.to_id = ?1 AND b.to_id = ?2 AND " <>
        "a.type = 'contains' AND b.type = 'contains' AND c.deleted_at IS NULL AND " <>
        "a.place > b.place ORDER BY a.from_id LIMIT 1"

    case Store.query(db, sql, [blocker, blocked]) do
      [[container]] -> container
      [] -> nil
    end
  end

  @doc """
  Gives a place to every member that has none, in one transaction: those with a place first, then
  the others by priority, kind and number, as `list` showed them before there was an order; but a
  member that blocks another comes before it. With every place there it writes nothing.
  """
  @spec seal(Store.db()) :: :ok
  def seal(db) do
    case Store.query(db, "SELECT 1 FROM record_links WHERE #{no_place()} LIMIT 1", []) do
      [] -> :ok
      _ -> Store.transaction(db, fn -> number(db) end)
    end
  end

  defp no_place, do: "type = 'contains' AND place IS NULL"

  defp number(db) do
    sql =
      "SELECT l.from_id, l.id, l.to_id, r.deleted_at IS NULL FROM record_links l " <>
        "JOIN records r ON r.id = l.to_id WHERE l.type = 'contains' AND l.from_id IN " <>
        "(SELECT from_id FROM record_links WHERE #{no_place()}) ORDER BY l.from_id, " <>
        "l.place IS NULL, l.place, r.priority IS NULL, r.priority, r.kind, r.number"

    blocks =
      db
      |> Store.query("SELECT from_id, to_id FROM record_links WHERE type = 'blocks'", [])
      |> Enum.group_by(&hd/1, &List.last/1)

    for {_container, rows} <- Enum.group_by(Store.query(db, sql, []), &hd/1) do
      link = Map.new(rows, fn [_, link, id, _] -> {id, link} end)
      members = for [_, _, id, live] <- rows, do: {id, live == 1}

      for {id, place} <- members |> sort(blocks) |> Enum.with_index(1),
          do: Store.update(db, "record_links", link[id], place: place)
    end

    :ok
  end

  @doc """
  `members` as they stand, but each after the live ones that block it; `blocks` maps an id to
  those it blocks. Of the members free to come next, the first as listed does.

      iex> CodingAgentFramework.Records.Order.sort([{1, true}, {2, true}, {3, true}], %{3 => [1]})
      [2, 3, 1]
  """
  @spec sort([{integer, boolean}], %{integer => [integer]}) :: [integer]
  def sort(members, blocks) do
    at = for {{id, _}, i} <- Enum.with_index(members), into: %{}, do: {id, i}
    live = for {id, true} <- members, into: MapSet.new(), do: id

    next = fn id ->
      if id in live, do: Enum.filter(Map.get(blocks, id, []), &(&1 in live)), else: []
    end

    waits = members |> Enum.flat_map(fn {id, _} -> next.(id) end) |> Enum.frequencies()
    free = for {id, _} <- members, not is_map_key(waits, id), do: {at[id], id}
    sorted = take(:gb_sets.from_list(free), waits, next, at, [])
    # `blocks` has no cycle; were there one in the file, its members keep the order listed.
    sorted ++ (Enum.map(members, &elem(&1, 0)) -- sorted)
  end

  defp take(free, waits, next, at, sorted) do
    if :gb_sets.is_empty(free) do
      Enum.reverse(sorted)
    else
      {{_, id}, free} = :gb_sets.take_smallest(free)

      {free, waits} =
        Enum.reduce(next.(id), {free, waits}, fn b, {free, waits} ->
          left = waits[b] - 1
          {if(left == 0, do: :gb_sets.add({at[b], b}, free), else: free), %{waits | b => left}}
        end)

      take(free, waits, next, at, [id | sorted])
    end
  end
end
