defmodule CodingAgentFramework.Scheduler.Landers do
  @moduledoc """
  `landers` (F-668, `model/tla/Lander.tla`): one durable row per lander id, which the
  `Scheduler` alone writes, in its file beside `leases`. A pure module: the SQL, a row's
  shape, and how a holder's process is named so that it is read again after a restart.

  The columns: `id` (the lander's, 1 to 64 bytes), `ins` (its insert order), `state`
  (`queued`, `granted` or `ended`), `asked_at` (ms: its first ask's, or its parent's for a
  bisect child), `front` (1 once it went back to place 1, until its next grant), `lease` (its
  lease's id while granted), `grants` (how many leases it was granted), `granted_at` (ms, its
  first grant's: the hold counts from it), `hold_ms`, `members` (JSON), `outcome` (how it
  ended), `from_id` (a bisect child's parent), `holder` and `vm` (the holder's process, below)
  and `request` (JSON: the fields its grant needs, so a row is granted after a restart with no
  ask again).

  **The holder** is the process that asked or last attached. It is named by its pid's text and
  by its VM's own OS process (`vm/0`): the OS pid, and where `/proc` has them the boot time and
  the start in clock ticks. A pid read back in another VM is never taken for the holder, so a
  row's holder lives only while the same VM runs that process. A caller on another node is
  held in memory only.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "landers.db")
      iex> alias CodingAgentFramework.Scheduler.{Landers, Table}
      iex> {:ok, db} = Table.open(path)
      iex> Landers.get(db, "b1")
      nil
      iex> Landers.next_ins(db)
      1
  """

  alias CodingAgentFramework.Store

  @columns ~w(id ins state asked_at front lease grants granted_at hold_ms members outcome
              from_id holder vm request)a

  @doc "The table, created with `Scheduler.Table`'s schema."
  @spec schema() :: String.t()
  def schema do
    """
    CREATE TABLE IF NOT EXISTS landers (
      id TEXT PRIMARY KEY, ins INTEGER NOT NULL, state TEXT NOT NULL, asked_at INTEGER NOT NULL,
      front INTEGER NOT NULL, lease INTEGER, grants INTEGER NOT NULL, granted_at INTEGER,
      hold_ms INTEGER NOT NULL, members TEXT NOT NULL, outcome TEXT, from_id TEXT, holder TEXT,
      vm TEXT, request TEXT NOT NULL);
    """
  end

  @doc "Row `id`, live or ended, or nil."
  @spec get(Store.db(), String.t()) :: map | nil
  def get(db, id), do: List.first(select(db, "id = ?1", [id]))

  @doc "The live rows, queued and granted, in insert order."
  @spec live(Store.db()) :: [map]
  def live(db), do: select(db, "state IN ('queued', 'granted') ORDER BY ins", [])

  @doc "The live row granted lease `lease`, or nil."
  @spec leased(Store.db(), integer) :: map | nil
  def leased(db, lease), do: List.first(select(db, "state = 'granted' AND lease = ?1", [lease]))

  @doc "The insert order the next new row takes."
  @spec next_ins(Store.db()) :: pos_integer
  def next_ins(db) do
    [[n]] = Store.query(db, "SELECT COALESCE(MAX(ins), 0) + 1 FROM landers", [])
    n
  end

  @doc "Writes `row` in place of any row with its id (a new ask, or an ended id asked again)."
  @spec put(Store.db(), map) :: :ok
  def put(db, row),
    do: Store.upsert(db, "landers", Enum.map(@columns, &{&1, dump(&1, Map.get(row, &1))}))

  @doc "Sets `fields` on row `id`."
  @spec set(Store.db(), String.t(), keyword) :: :ok
  def set(db, id, fields),
    do: Store.update(db, "landers", id, for({k, v} <- fields, do: {k, dump(k, v)}))

  @doc """
  Marks row `id` granted lease `lease` at `now`, from place 1 back in line, its hold counted
  from its first grant: called inside the lease's own transaction (`Table.grant/6`).
  """
  @spec grant(Store.db(), String.t(), integer, integer) :: :ok
  def grant(db, id, lease, now) do
    sql =
      "UPDATE landers SET state = 'granted', lease = ?2, front = 0, grants = grants + 1, " <>
        "granted_at = COALESCE(granted_at, ?3) WHERE id = ?1"

    Store.query(db, sql, [id, lease, now])
    :ok
  end

  @doc "The request id a row's next lease is written under: one per grant, so one per batch."
  @spec request_id(map) :: String.t()
  def request_id(row), do: "lander:#{row.id}:#{row.ins}:#{row.grants + 1}"

  @doc """
  This VM's own OS process, as a row names it: `"<os pid> <boot time> <start ticks>"`, the
  last two empty where `/proc` does not have them.
  """
  @spec vm() :: String.t()
  def vm do
    pid = System.pid()

    with {:ok, stat} <- File.read("/proc/stat"),
         [_, boot] <- Regex.run(~r/^btime (\d+)$/m, stat),
         {:ok, line} <- File.read("/proc/#{pid}/stat"),
         [_, rest] <- Regex.run(~r/\)([^)]*)\z/s, String.trim_trailing(line)),
         ticks when is_binary(ticks) <- Enum.at(String.split(rest), 19) do
      "#{pid} #{boot} #{ticks}"
    else
      _ -> "#{pid}  "
    end
  end

  @doc """
  The holder's pid the row names, when it is a process of VM `vm`, else nil.

      iex> alias CodingAgentFramework.Scheduler.Landers
      iex> Landers.holder(%{holder: "<0.1.0>", vm: "1 2 3"}, "4 5 6")
      nil
  """
  @spec holder(map, String.t()) :: pid | nil
  def holder(%{holder: "<" <> _ = text, vm: vm}, vm), do: :erlang.list_to_pid(~c"#{text}")
  def holder(_row, _vm), do: nil

  @doc "A pid's text for the row, or nil for a process on another node."
  @spec pid_text(pid) :: String.t() | nil
  def pid_text(pid) when node(pid) == node(), do: to_string(:erlang.pid_to_list(pid))
  def pid_text(_pid), do: nil

  defp select(db, where, args),
    do: db |> Store.select("landers", @columns, where, args) |> Enum.map(&load/1)

  defp dump(:front, front), do: if(front, do: 1, else: 0)
  defp dump(:members, members), do: Store.text(members)

  defp dump(:request, req),
    do: Store.text(Map.take(req, [:module, :account, :units, :holder, :host, :key, :bound]))

  defp dump(_k, v), do: Store.text(v)

  defp load(row) do
    {:ok, members} = JSON.decode(row.members)
    {:ok, req} = JSON.decode(row.request)
    [kind, key] = req["holder"]

    request =
      %{
        class: :landing,
        module: req["module"],
        account: req["account"],
        units: req["units"],
        holder: {kind, key},
        host: req["host"],
        key: req["key"],
        bound: req["bound"],
        wait: nil
      }

    %{row | front: row.front == 1, members: members, request: request}
  end
end
