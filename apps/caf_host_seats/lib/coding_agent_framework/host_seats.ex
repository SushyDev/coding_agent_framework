defmodule CodingAgentFramework.HostSeats do
  @moduledoc """
  The instance's record of each start on another host: `host_seats`, one row per start, over all
  hosts (F-891, unit 7; `model/tla/HostSeat.tla`). It says what a start waits for, whether it holds a
  seat on its host, and where an agent is. No process, and no host is asked. The names in brackets are
  the spec's steps.

  A row's `id` is its row in `CodingAgentFramework.HostGit.Starts`, which holds the branch.

  - `state`: `waiting`, with a `reason` and `since` when; `ordered`, once its order is stored; `over`.
  - `seat`: the start counts against its host's cap. It gets the seat in the transaction that stores
    its order, so no order goes out without one, and two starts never take the last one.
  - `fence`: the agent's, higher than any it had on any host. It goes with each order.
  - `ending`: how the end that was ordered goes, `after_messages` or `now`, or nil.

  An agent's name is unique among the starts of all hosts that are not over. `ask/3` checks the names
  and the parent's cap of this host too, through two functions of the caller, in the transaction that
  writes the row. `CodingAgentFramework.Delegates` has to count these rows (`holding/2`) in the
  transaction that writes its own. Then two starts that ask at once never both pass.

  The order's body has the agent's brief, so no function but `order/3` reads it, and no row that is
  answered has it. It names an account and never holds a login.

  `order/3` and `stop/3` answer orders, for the function of `CodingAgentFramework.Link.write/2` on the
  link of the row's host. They open no transaction, and throw a refusal, which that function answers:

      Link.write(link, &HostSeats.order(&1, id, %{cap: 4, node: "c2", commit: "c2"}))
      #=> {:ok, [12]} | {:refused, {:waits, {:cap, 4, ["app-fix", …]}}}
  """

  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.Sessions.{Hosts, Orders}
  alias CodingAgentFramework.Store

  @columns ~w(id host agent project branch parent state reason since seat fence ending at)a
  @schema """
  CREATE TABLE IF NOT EXISTS host_seats (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    agent TEXT NOT NULL, project TEXT NOT NULL, branch TEXT NOT NULL, parent TEXT NOT NULL,
    state TEXT NOT NULL, reason TEXT, since INTEGER, seat INTEGER NOT NULL DEFAULT 0,
    fence INTEGER NOT NULL, ending TEXT, body TEXT NOT NULL, at INTEGER NOT NULL);
  CREATE UNIQUE INDEX IF NOT EXISTS host_seats_name ON host_seats (agent) WHERE state <> 'over';
  CREATE INDEX IF NOT EXISTS host_seats_agent ON host_seats (agent, fence);
  CREATE INDEX IF NOT EXISTS host_seats_open ON host_seats (host, state);
  """

  @type db :: Store.db()
  @type row :: %{
          id: pos_integer,
          host: String.t(),
          agent: String.t(),
          project: String.t(),
          branch: String.t(),
          parent: String.t(),
          state: String.t(),
          reason: String.t() | nil,
          since: integer | nil,
          seat: boolean,
          fence: pos_integer,
          ending: String.t() | nil,
          at: integer
        }
  @type holder :: {String.t(), atom}

  @doc "Opens the instance's store with this table and the two that it is written with."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path) do
    with {:ok, _} <- Hosts.open(path), do: Store.open(path, Starts.schema() <> @schema)
  end

  @doc "Start `id`'s row, or nil."
  @spec get(db, pos_integer) :: row | nil
  def get(db, id), do: db |> select("id = ?1", [id]) |> List.first()

  @doc "The starts on `host` that are not over, the oldest first."
  @spec open_on(db, String.t()) :: [row]
  def open_on(db, host), do: select(db, "host = ?1 AND state <> 'over' ORDER BY id", [host])

  @doc "The agents of `parent` on all hosts that count against its cap, each with why."
  @spec holding(db, String.t()) :: [holder]
  def holding(db, parent) do
    for row <- select(db, "parent = ?1 AND state <> 'over' ORDER BY id", [parent]),
        do: {row.agent, if(row.state == "waiting", do: :waiting, else: :active)}
  end

  @doc """
  A start is wanted (`Ask`). It waits from now on, and holds its branch. `work` has the fields of the
  order (`Sessions.Orders.read/1`) that this row does not: the account, the model, the first message,
  the permission mode, the viewer's size and the launch variables.

  Options, all required: `cap:`, the parent's; `taken:`, a function of `db` and a name, whether an agent
  of this host has it; and `holding:`, one of `db` and the parent, its agents on this host as
  `holding/2` answers them. Both run in this transaction, so they read `db` alone.

  Refused: `{:taken, host}`, `:here` for this one; `{:cap, cap, holders}`; `{:bad, field}`; and
  `{:held, row}` while another start holds the branch.
  """
  @spec ask(db, map, keyword) :: {:ok, row} | {:refused, term}
  def ask(db, %{work: work} = ask, opts) do
    [cap, taken, holding] = for key <- [:cap, :taken, :holding], do: Keyword.fetch!(opts, key)
    own = %{"project" => ask.project, "branch" => ask.branch, "parent" => ask.parent}
    body = Map.merge(work, own)
    whole = Map.merge(body, %{"commit" => "-", "start_id" => 1})

    with {:ok, _} <- Orders.read(%{kind: "start", body: whole}) do
      Store.transaction(db, fn ->
        with :ok <- free(db, ask.agent, taken),
             :ok <- within(holding(db, ask.parent) ++ holding.(db, ask.parent), cap),
             {:ok, start} <- Starts.ask_within(db, Map.delete(ask, :work)) do
          now = now()
          row = Map.take(ask, [:host, :agent, :project, :branch, :parent])

          more = [
            state: "waiting",
            reason: "new",
            since: now,
            at: now,
            fence: fence(db, ask.agent)
          ]

          fields = [id: start.id, body: Store.text(body)] ++ more ++ Map.to_list(row)
          Store.insert(db, "host_seats", fields)
          {:ok, get(db, start.id)}
        end
      end)
    end
  end

  defp free(db, agent, taken) do
    case select(db, "agent = ?1 AND state <> 'over'", [agent]) do
      [row] -> {:refused, {:taken, row.host}}
      [] -> if taken.(db, agent), do: {:refused, {:taken, :here}}, else: :ok
    end
  end

  defp within(holders, cap) when length(holders) < cap, do: :ok

  defp within(holders, cap),
    do: {:refused, {:cap, cap, for({name, why} <- holders, do: %{name: name, why: why})}}

  # `host_agents` too: the fence may have moved on a host for a reason that is no start.
  defp fence(db, agent) do
    sql =
      "SELECT max(fence) FROM (SELECT fence FROM host_seats WHERE agent = ?1 " <>
        "UNION ALL SELECT fence FROM host_agents WHERE agent = ?1)"

    [[last]] = Store.query(db, sql, [agent])
    (last || 0) + 1
  end

  @doc """
  Says what a waiting start waits for: a commit that is not on the host yet, quiet hours, or what
  `order/3` was refused with. `since` stays while the reason does.
  """
  @spec waits(db, pos_integer, term) :: {:ok, row} | {:refused, term}
  def waits(db, id, reason) do
    text = Store.text(reason)

    Store.transaction(db, fn ->
      case get(db, id) do
        nil -> {:refused, {:no_start, id}}
        %{state: "waiting", reason: ^text} = row -> {:ok, row}
        %{state: "waiting"} -> {:ok, set(db, id, reason: text, since: now())}
        row -> {:refused, {:state, row.state}}
      end
    end)
  end

  @doc """
  A waiting start gets its seat, and its order goes out (`Grant`). `at` has the host's `cap:`, the
  commit its `node:` runs, nil when it is not heard, and the app's own `commit:`. One that has its
  seat already needs no free one. The caller chooses which start is next, and hands on the cue
  `host_agents:<host>` once this was stored.

  Throws `{:refused, {:waits, reason}}`, the reason for `waits/3`: `{:commit, node}` while the node
  runs another commit, or `{:cap, cap, agents}`. Else `{:refused, {:state, state}}`.
  """
  @spec order(db, pos_integer, %{cap: pos_integer, node: String.t() | nil, commit: String.t()}) ::
          [map]
  def order(db, id, %{cap: cap, node: node, commit: commit}) do
    row = waiting!(db, id)
    if node != commit, do: throw({:refused, {:waits, {:commit, node}}})
    seated = for other <- select(db, "host = ?1 AND seat = 1", [row.host]), do: other.agent

    if not row.seat and length(seated) >= cap,
      do: throw({:refused, {:waits, {:cap, cap, seated}}})

    [[body]] = Store.query(db, "SELECT body FROM host_seats WHERE id = ?1", [id])
    body = Map.merge(JSON.decode!(body), %{"commit" => commit, "start_id" => id})
    set(db, id, state: "ordered", seat: 1, reason: nil, since: nil)
    Hosts.orders(db, row.host, [%{agent: row.agent, kind: "start", fence: row.fence, body: body}])
  end

  @doc """
  The agent is not wanted any more (`Stop`), whether its host answers or not. A start that waits has no
  process, so it is over at once, and no order goes out. An agent that was ordered keeps its seat until
  its end is told. `how` is `:after_messages` or `:now`. The same end again orders nothing, and `:now`
  goes out behind an `after_messages`.
  """
  @spec stop(db, pos_integer, :after_messages | :now) :: [map]
  def stop(db, id, how) when how in [:after_messages, :now] do
    case get(db, id) || throw({:refused, {:no_start, id}}) do
      %{state: "waiting"} ->
        set(db, id, state: "over", seat: 0, reason: "stopped", since: nil)
        []

      %{state: "ordered", ending: last} = row
      when last == nil or (last != "now" and how == :now) ->
        set(db, id, ending: how)
        body = %{"how" => Atom.to_string(how)}

        Hosts.orders(db, row.host, [
          %{agent: row.agent, kind: "end", fence: row.fence, body: body}
        ])

      _row ->
        []
    end
  end

  @doc """
  Where an agent is, for its mail: one short read by its name, and no process is called. Host and fence
  are of one row, the agent's newest. One that ended for good is still answered with its last host, so
  its node says what became of a message. `:here` for a name that no host ever had.

  A start that waits is `{:unknown, :starting}`: its message goes nowhere yet.
  """
  @spec home(db, String.t()) ::
          :here | {:host, String.t(), pos_integer} | {:unknown, :starting}
  def home(db, name) do
    sql =
      "SELECT host, fence, state FROM host_seats WHERE agent = ?1 ORDER BY fence DESC LIMIT 1"

    case Store.query(db, sql, [name]) do
      [] -> :here
      [[_host, _fence, "waiting"]] -> {:unknown, :starting}
      [[host, fence, _state]] -> {:host, host, fence}
    end
  end

  defp waiting!(db, id) do
    case get(db, id) do
      nil -> throw({:refused, {:no_start, id}})
      %{state: "waiting"} = row -> row
      row -> throw({:refused, {:state, row.state}})
    end
  end

  defp set(db, id, fields) do
    Store.update(db, "host_seats", id, fields ++ [at: now()])
    get(db, id)
  end

  defp select(db, where, args),
    do:
      for(
        row <- Store.select(db, "host_seats", @columns, where, args),
        do: %{row | seat: row.seat == 1}
      )

  defp now, do: System.os_time(:millisecond)
end
