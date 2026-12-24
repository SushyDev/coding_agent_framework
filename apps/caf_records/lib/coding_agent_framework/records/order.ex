defmodule CodingAgentFramework.Records.Order do
  @moduledoc """
  The order of a container's members (F-883; `RecordPlans.tla`): each `contains` link has a
  `place`, an integer that grows along the list. `CodingAgentFramework.Records` calls it in its
  own transactions. A place is only compared, so an unlink leaves a gap and closes none.

  **The order never contradicts `blocks`** (`OrderKeepsBlocks`): of two live members, the one that
  blocks stands before the one it blocks. `position/4` checks a member's own pairs where it is
  put, `against/3` a new `blocks` link in every live container that holds both ends. A deleted
  member keeps its place and blocks nothing.

  **A place the operator set holds** (`OperatorOrder`): the link has a `placed_by`, a *pin*. No
  other caller moves or unlinks that member, nor moves another member across it (`crossed/4`). A
  member another caller unlinks beside a pin leaves its place in `record_slots` (`leave/3`): linked
  there again it comes back from that place, so an unlink and a link cross no pin either. The
  slots go with the container's last pin (`tidy/2`). A deleted member pins nothing.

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

  @doc "Those of `ids` that are members of `container`, in order, each with whether it is live."
  @spec members(Store.db(), integer, [integer]) :: [{integer, boolean}]
  def members(db, container, ids) do
    marks = Enum.map_join(1..length(ids)//1, ",", &"?#{&1 + 1}")

    sql =
      "SELECT l.to_id, r.deleted_at IS NULL FROM record_links l JOIN records r ON r.id = l.to_id " <>
        "WHERE l.from_id = ?1 AND l.type = 'contains' AND l.to_id IN (#{marks}) ORDER BY l.place, l.id"

    for [id, live] <- Store.query(db, sql, [container | ids]), do: {id, live == 1}
  end

  @doc "The member that stands right after member `id`, a deleted one too, or nil."
  @spec next(Store.db(), integer, integer) :: integer | nil
  def next(db, container, id) do
    sql =
      "SELECT to_id FROM record_links WHERE #{@contains} AND (place, id) > (SELECT place, id FROM " <>
        "record_links WHERE #{@contains} AND to_id = ?2) ORDER BY place, id LIMIT 1"

    case Store.query(db, sql, [container, id]) do
      [[next]] -> next
      [] -> nil
    end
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
  pairs}` only when there is none. `members` may leave out any that neither `pairs` nor `want`
  names: the answer is the same.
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

  @doc """
  Puts member `id` of `container` before the member `before`, or at the end for nil. The slots
  move with the members they stand between, and the member's own is used up.
  """
  @spec put(Store.db(), integer, integer, integer | nil) :: :ok
  def put(db, container, id, before) do
    Store.query(db, "DELETE FROM record_slots WHERE container = ?1 AND member = ?2", [
      container,
      id
    ])

    put_at(db, container, id, before)
    :ok
  end

  defp put_at(db, container, id, nil) do
    last =
      "SELECT MAX(place) AS place FROM record_links WHERE #{@contains} " <>
        "UNION ALL SELECT MAX(place) FROM record_slots WHERE container = ?1"

    Store.query(
      db,
      "UPDATE record_links SET place = (SELECT COALESCE(MAX(place), 0) + 1 FROM (#{last})) " <>
        "WHERE #{@contains} AND to_id = ?2",
      [container, id]
    )
  end

  defp put_at(db, container, id, before) do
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

    Store.query(
      db,
      "UPDATE record_slots SET place = place + 1 WHERE container = ?1 AND place >= ?2",
      [container, place]
    )
  end

  @doc "The members of `container` whose place the operator set, deleted ones too."
  @spec pins(Store.db(), integer) :: MapSet.t(integer)
  def pins(db, container) do
    sql = "SELECT to_id FROM record_links WHERE #{@contains} AND placed_by IS NOT NULL"
    for [id] <- Store.query(db, sql, [container]), into: MapSet.new(), do: id
  end

  @doc "Marks member `id`'s place as set by `placed_by`, or by nobody for nil."
  @spec pin(Store.db(), integer, integer, String.t() | nil) :: :ok
  def pin(db, container, id, placed_by) do
    sql = "UPDATE record_links SET placed_by = ?3 WHERE #{@contains} AND to_id = ?2"
    Store.query(db, sql, [container, id, placed_by])
    :ok
  end

  @doc """
  The live pinned members `id` would cross on its way before `before` (nil: the end), in their
  order: from its place, or from the slot it left. None for a record that has neither.
  """
  @spec crossed(Store.db(), integer, integer, integer | nil) :: [integer]
  def crossed(db, container, id, before) do
    sql =
      "WITH was AS (SELECT place FROM record_links WHERE #{@contains} AND to_id = ?2 " <>
        "UNION ALL SELECT place FROM record_slots WHERE container = ?1 AND member = ?2 LIMIT 1), " <>
        "goes AS (SELECT place FROM record_links WHERE #{@contains} AND to_id = ?3) " <>
        "SELECT l.to_id FROM was, record_links l JOIN records r ON r.id = l.to_id " <>
        "WHERE l.from_id = ?1 AND l.type = 'contains' AND l.placed_by IS NOT NULL AND " <>
        "r.deleted_at IS NULL AND l.to_id <> ?2 AND " <>
        "(l.place < was.place) <> (?3 IS NULL OR l.place < (SELECT place FROM goes)) " <>
        "ORDER BY l.place"

    for [pin] <- Store.query(db, sql, [container, id, before]), do: pin
  end

  @doc "Keeps the place of member `id`, about to be unlinked, when a live member is pinned there."
  @spec leave(Store.db(), integer, integer) :: :ok
  def leave(db, container, id) do
    if pinned?(db, container) do
      Store.query(
        db,
        "INSERT OR REPLACE INTO record_slots (container, member, place) " <>
          "SELECT from_id, to_id, place FROM record_links WHERE #{@contains} AND to_id = ?2",
        [container, id]
      )
    end

    :ok
  end

  @doc "Removes the slots of `container` once no live member is pinned there."
  @spec tidy(Store.db(), integer) :: :ok
  def tidy(db, container) do
    if not pinned?(db, container),
      do: Store.query(db, "DELETE FROM record_slots WHERE container = ?1", [container])

    :ok
  end

  @doc "The containers in which `id`'s place is pinned."
  @spec pinned_in(Store.db(), integer) :: [integer]
  def pinned_in(db, id) do
    sql =
      "SELECT from_id FROM record_links WHERE to_id = ?1 AND type = 'contains' AND " <>
        "placed_by IS NOT NULL"

    for [container] <- Store.query(db, sql, [id]), do: container
  end

  defp pinned?(db, container) do
    sql =
      "SELECT 1 FROM record_links l JOIN records r ON r.id = l.to_id WHERE l.from_id = ?1 AND " <>
        "l.type = 'contains' AND l.placed_by IS NOT NULL AND r.deleted_at IS NULL LIMIT 1"

    Store.query(db, sql, [container]) != []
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
  member that blocks another comes before it. The slots are numbered with them, and one whose
  member is linked again goes. With every place there it writes nothing.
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
    # An older version links a record again and knows no slot.
    Store.query(
      db,
      "DELETE FROM record_slots WHERE EXISTS (SELECT 1 FROM record_links l WHERE " <>
        "l.from_id = container AND l.to_id = member AND l.type = 'contains')",
      []
    )

    # A slot stands among the members as one that blocks nothing.
    sql =
      "SELECT l.box, l.link, r.id, l.link IS NOT NULL AND r.deleted_at IS NULL FROM " <>
        "(SELECT from_id AS box, id AS link, to_id AS member, place FROM record_links " <>
        "WHERE type = 'contains' UNION ALL " <>
        "SELECT container, NULL, member, place FROM record_slots) l " <>
        "JOIN records r ON r.id = l.member WHERE l.box IN " <>
        "(SELECT from_id FROM record_links WHERE #{no_place()}) ORDER BY l.box, " <>
        "l.place IS NULL, l.place, r.priority IS NULL, r.priority, r.kind, r.number"

    blocks =
      db
      |> Store.query("SELECT from_id, to_id FROM record_links WHERE type = 'blocks'", [])
      |> Enum.group_by(&hd/1, &List.last/1)

    for {container, rows} <- Enum.group_by(Store.query(db, sql, []), &hd/1) do
      link = Map.new(rows, fn [_, link, id, _] -> {id, link} end)
      members = for [_, _, id, live] <- rows, do: {id, live == 1}

      for {id, place} <- members |> sort(blocks) |> Enum.with_index(1) do
        if link[id],
          do: Store.update(db, "record_links", link[id], place: place),
          else:
            Store.query(
              db,
              "UPDATE record_slots SET place = ?3 WHERE container = ?1 AND member = ?2",
              [container, id, place]
            )
      end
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
