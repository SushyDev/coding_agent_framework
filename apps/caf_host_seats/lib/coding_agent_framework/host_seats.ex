defmodule CodingAgentFramework.HostSeats do
  @moduledoc """
  The instance's record of each start on another host: `host_seats`, one row per start, over all
  hosts (F-891, unit 7; `model/tla/HostSeat.tla`). It says what a start waits for, whether it holds a
  seat on its host, and where an agent is. No process, and no host is asked. The names in brackets are
  the spec's steps.

  A row's `id` is its row in `CodingAgentFramework.HostGit.Starts`, which holds the branch.

  - `state`: `waiting`, with a `reason` and `since` when; `ordered`, once its order is stored;
    `given_up`, when the agent goes on elsewhere and this host still owes its end; `over`.
  - `seat`: the start counts against its host's cap. It gets the seat in the transaction that stores
    its order, so no order goes out without one, and two starts never take the last one. It is free
    once the host told that nothing of the agent runs there, or a person said so.
  - `fence`: the agent's, higher than any it had on any host. It goes with each order.
  - `ending`: how the end that was ordered goes, `after_messages` or `now`, or nil.
  - `prepared`: something of the start may be on its host, a pushed branch or a worktree. A start that
    is stopped without it frees its branch in the same step. Any other keeps the branch until the
    reader of `owed/1` released it.
  - `resumed`: the start had its one resume.
  - `lost`: the node lost its store while the agent was ordered there. What that node says of it counts
    no more, and only a person's word frees the seat (`word/2`).
  - `doubt`: why this instance can't say that the process still runs, or that it is gone; or nil. It is
    of this start alone, by its fence: `host_agents` has one row for a name, whose newest start
    overwrites what an older one left. It is `["end", reason]` after an end that was `unknown`,
    `["left", tries, reason]` once the node gave up on ending the process, and `["passed", what]` after
    a person passed over a fact.
  - `doubted`: when the newest of `lost`, `doubt` and `headless` was written.
  - `held`: what the node said while the `head` of the last run is late: `held`, the processes left, or `reason`,
    and `since`. Or nil.

  - `run_n`: the number of the order that began the start's last run, or may have. A `head` names its run by it,
    so one of an earlier run counts for nothing, and one of a start that was given up still finds its row. With
    nil no agent ever ran for the start.
  - `here`: the name was started on this host since (`here/2`).
  - `began`: when the start was asked for.
  - `skipped`: a person passed over a turn of the start. Its `doubt` goes with the agent's next word.
  - `headless`: no `head` of the start's last run comes by itself any more, since a person passed over it,
    the host lost its store, or its node said that no commit will come. So its end is a person's word (`word/2`).
  - `asked`: what the last fetch that the host answered was for (`due/2`).
  - `stuck`: what the start's end waits for, and `stuck_since` when; or nil. `["lost", why]`: the host does not have
    the commit or the branch. `["moved", told, fetched]`: the branch is not at the commit that its end told.
    `["kept", why]`: the host refused to remove the worktree. None of these is asked again by itself. Any other is a
    step that failed, as in `reason`, and is tried again. A person asks again, or chooses the end
    (`CodingAgentFramework.HostSeats.Acts`).
  - `seen`: a person read that the worktree was gone.
  - `noted`: it had a seat when a person removed its host (`HostSeats.Removals`), so it may still run there.
    `cleared` is when it no longer could. Once the host is back, `clears` is the number of the end that proves
    it, and `tried` why that end did not: `unknown`, or a list as in `doubt`: `left`, `passed` or
    `refused`, each with its reason.

  An agent's name is unique among the starts of all hosts that wait or are ordered. `ask/3` checks the
  names and the parent's cap of this host too, through two functions of the caller, in the transaction
  that writes the row. `CodingAgentFramework.Delegates` has to count these rows (`holding/2`) in the
  transaction that writes its own. Then two starts that ask at once never both pass.

  The order's body has the agent's brief, so no function but `order/3` reads it, and no row that is
  answered has it. It names an account and never holds a login.

  What a node tells moves the rows in the link's own transaction: `apply_fact/4`, `lost/3` and
  `passed/3` are for the `apply:`, `lost:` and `passed:` of `CodingAgentFramework.Link`. They call the
  functions of the same names in `CodingAgentFramework.Sessions.Hosts` too, so a link takes them in
  place of those.

  `order/3`, `stop/3` and `give_up/2` answer orders, for the function of
  `CodingAgentFramework.Link.write/2` on the link of the row's host. They open no transaction, and throw
  a refusal, which that function answers:

      Link.write(link, &HostSeats.order(&1, id, %{cap: 4, node: "c2", commit: "c2"}))
      #=> {:ok, [12]} | {:refused, {:waits, {:cap, 4, ["app-fix", …]}}}
  """

  require Logger

  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.HostSeats.{Busy, Removals}
  alias CodingAgentFramework.Sessions.{Agents, Hosts, Orders, Table}
  alias CodingAgentFramework.Store

  @flags ~w(seat prepared resumed lost headless seen noted here skipped)a
  @columns ~w(id host agent project branch parent state reason since fence ending doubt run_n
              doubted held asked stuck stuck_since at clears tried cleared began busy)a ++
             @flags
  @schema """
  CREATE TABLE IF NOT EXISTS host_seats (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    agent TEXT NOT NULL, project TEXT NOT NULL, branch TEXT NOT NULL, parent TEXT NOT NULL,
    state TEXT NOT NULL, reason TEXT, since INTEGER, seat INTEGER NOT NULL DEFAULT 0,
    fence INTEGER NOT NULL, ending TEXT, doubt TEXT, prepared INTEGER NOT NULL DEFAULT 0,
    resumed INTEGER NOT NULL DEFAULT 0, lost INTEGER NOT NULL DEFAULT 0,
    headless INTEGER NOT NULL DEFAULT 0, run_n INTEGER,
    asked TEXT NOT NULL DEFAULT '0:-:0', stuck TEXT, stuck_since INTEGER,
    doubted INTEGER, held TEXT, seen INTEGER NOT NULL DEFAULT 0,
    noted INTEGER NOT NULL DEFAULT 0, clears INTEGER, tried TEXT, cleared INTEGER,
    here INTEGER NOT NULL DEFAULT 0, skipped INTEGER NOT NULL DEFAULT 0,
    began INTEGER,
    busy TEXT,
    body TEXT NOT NULL, at INTEGER NOT NULL);
  CREATE UNIQUE INDEX IF NOT EXISTS host_seats_name ON host_seats (agent)
    WHERE state IN ('waiting', 'ordered');
  CREATE INDEX IF NOT EXISTS host_seats_agent ON host_seats (agent, fence);
  CREATE INDEX IF NOT EXISTS host_seats_open ON host_seats (host, state);
  """
  # Its parent still has the agent.
  @wanted "state IN ('waiting', 'ordered')"
  # Its host may run the agent.
  @there "state IN ('ordered', 'given_up')"
  # In `asked`: a person wants a fetch, whatever the host answered before.
  @again "again"
  # The doubt after the outcome of a start was passed over: it may have run, or not.
  @no_outcome ~s(["passed","start"])
  @removed "host IN (SELECT host FROM host_removals WHERE returned IS NULL)"
  # It may still run on a host that was removed, also once that host is back.
  @uncleared "noted = 1 AND cleared IS NULL"
  # No end is told, and no word of a person stands for it.
  @endless "id IN (SELECT id FROM host_starts WHERE ended IS NULL AND awaits = 0)"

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
          doubt: String.t() | nil,
          prepared: boolean,
          resumed: boolean,
          lost: boolean,
          headless: boolean,
          run_n: pos_integer | nil,
          asked: String.t(),
          stuck: String.t() | nil,
          stuck_since: integer | nil,
          doubted: integer | nil,
          held: String.t() | nil,
          seen: boolean,
          noted: boolean,
          clears: pos_integer | nil,
          tried: String.t() | nil,
          cleared: integer | nil,
          here: boolean,
          skipped: boolean,
          began: integer | nil,
          busy: String.t() | nil,
          at: integer
        }
  @typedoc """
  A step of git that a start is due, with its row in `Starts` as it was read. A fetch has what it is for too.
  """
  @type due :: {:fetch, Starts.row(), String.t()} | {:release | :remove, Starts.row()}
  @type holder :: {String.t(), atom}

  @doc "Opens the instance's store with this table and the two that it is written with."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path) do
    with {:ok, _} <- Hosts.open(path),
         do:
           Store.open(path, Starts.schema() <> @schema <> Removals.schema(),
             added: [host_seats: ["busy TEXT"]]
           )
  end

  @doc "Start `id`'s row, or nil."
  @spec get(db, pos_integer) :: row | nil
  def get(db, id), do: db |> select("id = ?1", [id]) |> List.first()

  @doc "The first message of start `id`, its brief: `%{\"uuid\" => _, \"text\" => _}`."
  @spec first(db, pos_integer) :: %{String.t() => String.t()}
  def first(db, id) do
    [[body]] = Store.query(db, "SELECT body FROM host_seats WHERE id = ?1", [id])
    JSON.decode!(body)["first"]
  end

  @doc "The row of `agent`'s newest start on `host`, or nil."
  @spec newest(db, String.t(), String.t()) :: row | nil
  def newest(db, host, agent) do
    where = "host = ?1 AND agent = ?2 ORDER BY fence DESC, id DESC LIMIT 1"
    db |> select(where, [host, agent]) |> List.first()
  end

  @doc "Whether `agent` has a start on any host that is not over."
  @spec open?(db, String.t()) :: boolean
  def open?(db, agent), do: select(db, "agent = ?1 AND state <> 'over' LIMIT 1", [agent]) != []

  @doc "The starts on `host` that are not over, the oldest first."
  @spec open_on(db, String.t()) :: [row]
  def open_on(db, host), do: select(db, "host = ?1 AND state <> 'over' ORDER BY id", [host])

  @doc """
  The starts that are over and still hold their branch, the oldest first. Something of each may be on
  its host. `HostSeats.Moves` fetches it and releases the branch: until then, the next start on that branch
  is refused.
  """
  @spec owed(db) :: [row]
  def owed(db) do
    holds = "id IN (SELECT id FROM host_starts WHERE holds = 1)"
    select(db, "state = 'over' AND #{holds} ORDER BY id", [])
  end

  @doc "The starts on every host that are due a step of git (`due/2`), the oldest first."
  @spec due(db) :: [row]
  def due(db) do
    there = "id IN (SELECT id FROM host_starts WHERE holds = 1 OR removal IS NOT 'gone')"
    rows = select(db, "prepared = 1 AND #{there} ORDER BY id", [])
    Enum.filter(rows, &(step(db, &1) != nil))
  end

  @doc """
  The next step of git that start `id` is due, or nil:

  - `:fetch`, when something is new since the host last answered one: a turn ended, an end was told, a person gave
    their word or asked again, or a call wants a commit (`HostSeats.Commits`). Each is asked
    until the host answers, and then not again by itself, also when the answer is that the commit is lost. An end that is here needs none, but a word always does: the end is what that fetch finds;
  - `:release`, once the start is over and the commit of its end is here;
  - `:remove` after it, also for a start that was given up. One that the host refused is not asked again.

  A host that was removed is not called, so the release alone is due there. Once it is back, a tree is not removed
  while the agent may still run in it.
  """
  @spec due(db, pos_integer) :: due | nil
  def due(db, id), do: with(%{prepared: true} = row <- get(db, id), do: step(db, row)) || nil

  defp step(db, row) do
    start = Starts.get(db, row.id)
    asked = asked(db, row, start)

    cond do
      Removals.at(db, row.host) != nil -> released(row, start)
      row.asked == @again -> {:fetch, start, asked}
      Starts.here(start) == :ok and row.noted and row.cleared == nil -> released(row, start)
      Starts.here(start) == :ok -> if row.state == "over", do: last(start)
      asked != row.asked -> {:fetch, start, asked}
      true -> nil
    end
  end

  defp released(row, start) do
    if row.state == "over" and Starts.here(start) == :ok,
      do: with({:remove, _start} <- last(start), do: nil)
  end

  defp last(%{again: again}) when again != nil, do: nil
  defp last(%{holds: true, landing: false} = start), do: {:release, start}
  defp last(%{removal: removal} = start) when removal in [nil, "asked"], do: {:remove, start}
  defp last(_start), do: nil

  # The newest turn, the end and the count of words. A row of which nothing is known has the column's default.
  defp asked(db, %{host: host, agent: agent, fence: fence}, start) do
    sql = "SELECT max(id) FROM host_turns WHERE host = ?1 AND agent = ?2 AND fence = ?3"
    [[turn]] = Store.query(db, sql, [host, agent, fence])
    "#{turn || 0}:#{start.ended || "-"}:#{start.words}"
  end

  @doc """
  Whether the newest work of the start in `row` was fetched: the end that was told is here, or the host answered a
  fetch that was for the newest turn, end and word. Read `row` before `start`, as a pass writes them the
  other way round.
  """
  @spec fetched?(db, row, Starts.row()) :: boolean
  def fetched?(db, row, start),
    do: Starts.here(start) == :ok or asked(db, row, start) == row.asked

  @doc "The value of `asked` that makes a fetch due once more (`HostSeats.Acts.ask_again/3`)."
  @spec asked_again() :: String.t()
  def asked_again, do: @again

  @doc """
  The host answered the fetch that was for `asked`: with a commit, or with why there is none. The caller wrote
  that to `Starts.fetched/4` before. `stuck` is as in the row, or nil.
  """
  @spec fetched(db, pos_integer, String.t(), term) :: {:ok, row} | {:refused, term}
  def fetched(db, id, asked, stuck), do: stuck(db, id, stuck, asked: asked)

  @doc """
  Says what the end of a start waits for, or with nil that it goes on. `stuck_since` is kept as `waits/3`
  keeps `since`.
  """
  @spec stuck(db, pos_integer, term) :: {:ok, row} | {:refused, term}
  def stuck(db, id, why, more \\ []) do
    text = if why != nil, do: Store.text(why)

    Store.transaction(db, fn ->
      case get(db, id) do
        nil ->
          {:refused, {:no_start, id}}

        row ->
          same? = row.stuck != nil and same_wait?(row.stuck, text)
          since = if same?, do: row.stuck_since, else: text && now()
          {:ok, set(db, id, [stuck: text, stuck_since: since] ++ more)}
      end
    end)
  end

  @doc "The agents of `parent` on all hosts that count against its cap, each with why."
  @spec holding(db, String.t()) :: [holder]
  def holding(db, parent) do
    for row <- select(db, "parent = ?1 AND #{@wanted} ORDER BY id", [parent]),
        do: {row.agent, if(row.state == "waiting", do: :waiting, else: :active)}
  end

  @doc """
  A start is wanted (`Ask`). It waits from now on, and holds its branch. `work` has the fields of the
  order (`Sessions.Orders.read/1`) that this row does not: the account, the model, the first message,
  the permission mode, the viewer's size and the launch variables.

  Options, all required: `cap:`, the parent's; `taken:`, a function of `db` and a name, whether an agent
  of this host has it; and `holding:`, one of `db` and the parent, its agents on this host as
  `holding/2` answers them. Both run in this transaction, so they read `db` alone.

  Refused: `{:taken, host}`, `:here` for this one; `{:still_there, host}` while a start of that name was
  given up on the same host and its end is not told, since the node would refuse the new one; `{:removed, host}`;
  `{:returning, host, agents}` while one of these may still run there from before the host was removed;
  `{:cap, cap, holders}`; `{:bad, field}`; and `{:held, row}` while another start holds the branch.
  """
  @spec ask(db, map, keyword) :: {:ok, row} | {:refused, term}
  def ask(db, %{work: work} = ask, opts) do
    own = %{"project" => ask.project, "branch" => ask.branch, "parent" => ask.parent}
    body = Map.merge(work, own)
    whole = Map.merge(body, %{"commit" => "-", "start_id" => 1})

    with {:ok, _} <- Orders.read(%{kind: "start", body: whole}) do
      Store.transaction(db, fn ->
        with :ok <- may(db, ask, opts),
             {:ok, start} <- Starts.ask_within(db, Map.delete(ask, :work)) do
          now = now()
          row = Map.take(ask, [:host, :agent, :project, :branch, :parent])

          more = [
            state: "waiting",
            reason: "new",
            since: now,
            began: now,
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

  @doc """
  Whether `ask/3` would take the start now, the hold of its branch apart: `:ok` or that refusal. It writes
  nothing, so a caller can ask before it does something that only a start that is taken needs.
  """
  @spec may(db, map, keyword) :: :ok | {:refused, term}
  def may(db, ask, opts) do
    [cap, taken, holding] = for key <- [:cap, :taken, :holding], do: Keyword.fetch!(opts, key)

    with nil <- Removals.at(db, ask.host) && {:refused, {:removed, ask.host}},
         :ok <- returned(db, ask.host),
         :ok <- free(db, ask.agent, taken),
         :ok <- left_there(db, ask.host, ask.agent),
         do: within(holding(db, ask.parent) ++ holding.(db, ask.parent), cap)
  end

  defp free(db, agent, taken) do
    case taken_by(db, agent) do
      nil -> if taken.(db, agent), do: {:refused, {:taken, :here}}, else: :ok
      host -> {:refused, {:taken, host}}
    end
  end

  @doc "The host that has `agent` now, its start waiting or ordered there, or nil."
  @spec taken_by(db, String.t()) :: String.t() | nil
  def taken_by(db, agent) do
    with [row] <- select(db, "agent = ?1 AND #{@wanted}", [agent]),
         do: row.host,
         else: ([] -> nil)
  end

  defp left_there(db, host, agent) do
    case select(db, "host = ?1 AND agent = ?2 AND state = 'given_up'", [host, agent]) do
      [] -> :ok
      _ -> {:refused, {:still_there, host}}
    end
  end

  defp returned(db, host) do
    case select(db, "host = ?1 AND #{@uncleared} ORDER BY id", [host]) do
      [] -> :ok
      rows -> {:refused, {:returning, host, Enum.map(rows, & &1.agent)}}
    end
  end

  defp within(holders, cap) when length(holders) < cap, do: :ok

  defp within(holders, cap),
    do: {:refused, {:cap, cap, for({name, why} <- holders, do: %{name: name, why: why})}}

  # `host_agents` too: a give-up moves the fence there alone.
  defp fence(db, agent) do
    sql =
      "SELECT max(fence) FROM (SELECT fence FROM host_seats WHERE agent = ?1 " <>
        "UNION ALL SELECT fence FROM host_agents WHERE agent = ?1)"

    [[last]] = Store.query(db, sql, [agent])
    (last || 0) + 1
  end

  @doc """
  Says what a waiting start waits for: a commit that is not on the host yet, `{:held, why}` or
  `{:quiet, until}` of the host, or what `order/3` was refused with. `since` stays while the reason does (`same_wait?/2`).
  """
  @spec waits(db, pos_integer, term) :: {:ok, row} | {:refused, term}
  def waits(db, id, reason) do
    text = Store.text(reason)

    while_waiting(db, id, fn row ->
      since = if same_wait?(row.reason, text), do: row.since, else: now()
      if row.reason == text, do: row, else: set(db, id, reason: text, since: since)
    end)
  end

  @doc """
  Whether two reasons of a row are the same one. A step that failed is `[step, "refused" | "unknown", words]`,
  and its words may differ at each try, by a pid or a time. So the step and the kind count alone.

      iex> CodingAgentFramework.HostSeats.same_wait?(~s(["make","unknown","pid 1"]), ~s(["make","unknown","pid 2"]))
      true
      iex> CodingAgentFramework.HostSeats.same_wait?(~s(["cap",1,["a"]]), ~s(["cap",1,["b"]]))
      false
  """
  @spec same_wait?(String.t() | nil, String.t() | nil) :: boolean
  def same_wait?(one, other),
    do: one == other or (failed(one) != nil and failed(one) == failed(other))

  defp failed(reason) do
    case JSON.decode(reason || "") do
      {:ok, [step, kind | _]} when kind in ["refused", "unknown"] -> {step, kind}
      _ -> nil
    end
  end

  @doc """
  Something of a waiting start is about to go to its host. The caller says so before its first call
  there, since a call that is cut may have made it.
  """
  @spec prepare(db, pos_integer) :: {:ok, row} | {:refused, term}
  def prepare(db, id), do: while_waiting(db, id, fn _row -> set(db, id, prepared: 1) end)

  @doc """
  The host answered that the worktree of a resume that waits is gone. So there is nothing to go on in, and the
  start is over.
  """
  @spec tree_gone(db, pos_integer) :: {:ok, row} | {:refused, term}
  def tree_gone(db, id), do: while_waiting(db, id, fn _row -> over(db, id, "tree_gone") end)

  defp while_waiting(db, id, fun) do
    Store.transaction(
      db,
      fn ->
        case get(db, id) do
          nil -> {:refused, {:no_start, id}}
          %{state: "waiting"} = row -> {:ok, fun.(row)}
          row -> {:refused, {:state, row.state}}
        end
      end,
      named_by: fun
    )
  end

  @doc "The starts that wait for their order, on every host, the oldest first."
  @spec waiting(db) :: [row]
  def waiting(db), do: select(db, "state = 'waiting' ORDER BY id", [])

  @doc """
  Whether `order/3` would take the start now, with the same `at`: `:ok`, or its refusal. So a caller sends
  nothing to the host for a start that could not go on.
  """
  @spec ready(db, pos_integer, map) :: :ok | {:refused, term}
  def ready(db, id, %{cap: cap} = at) do
    with %{state: "waiting"} = row <- get(db, id),
         {:ok, _word} <- word(at) do
      if row.seat, do: :ok, else: seat_free(db, row.host, cap)
    else
      nil -> {:refused, {:no_start, id}}
      %{state: state} -> {:refused, {:state, state}}
      {:refused, _} = no -> no
    end
  end

  # What the order names, which the node compares again: it may have been switched meanwhile.
  defp word(%{runs_with: {same, same}}), do: {:ok, same}
  defp word(%{runs_with: {node, own}}), do: {:refused, {:waits, {:runs_with, node, own}}}
  defp word(%{node: same, commit: same}), do: {:ok, same}
  defp word(%{node: node}), do: {:refused, {:waits, {:commit, node}}}

  defp seat_free(db, host, cap) do
    seated = for other <- select(db, "host = ?1 AND seat = 1", [host]), do: other.agent
    if length(seated) < cap, do: :ok, else: {:refused, {:waits, {:cap, cap, seated}}}
  end

  @doc """
  A waiting start gets its seat, and its order goes out (`Grant`). `at` has the host's `cap:`, the
  commit its `node:` runs, nil when it is not heard, and the app's own `commit:`. When the
  node's hello told a `runs_with`, `at` has that and the app's own too, as `runs_with: {node, own}`. Those two are
  compared then, and else the commits. The order names what was compared, in its field `commit`: a node of any
  release answers another one there with a refusal after which the start waits again. One that has its
  seat already needs no free one. The caller chooses which start is next, and hands on the cue
  `host_agents:<host>` once this was stored.

  A resume needs `first:` too, the message it begins with, as `%{"uuid" => …, "text" => …}`. It goes on
  in the session that its node told. When the process died before it told one, the first order goes out
  again. Either needs the mark of the worktree's new use first (`Starts.again/2`).

  Throws `{:refused, {:waits, reason}}`, the reason for `waits/3`: `{:commit, node}` while the node
  runs another commit, `{:runs_with, node, own}` while those two differ, or
  `{:cap, cap, agents}`. Else `{:refused, {:state, state}}`, `:no_first`, or `:not_marked` for a resume whose
  host has not answered.
  """
  @spec order(db, pos_integer, %{
          required(:cap) => pos_integer,
          required(:node) => String.t() | nil,
          required(:commit) => String.t(),
          optional(:runs_with) => {String.t(), String.t()},
          optional(:first) => map
        }) :: [map]
  def order(db, id, at) do
    row = there!(db, id)
    with {:refused, _} = no <- ready(db, id, at), do: throw(no)
    {:ok, word} = word(at)
    [[body]] = Store.query(db, "SELECT body FROM host_seats WHERE id = ?1", [id])
    own = Map.merge(%{"commit" => word, "start_id" => id}, resume(db, row, at[:first]))
    if row.resumed, do: with({:refused, _} = no <- Starts.goes_on(db, id), do: throw(no))
    set(db, id, state: "ordered", seat: 1, prepared: 1, reason: nil, since: nil)
    [send(db, row, "start", Map.merge(JSON.decode!(body), own))]
  end

  defp resume(_db, %{resumed: false}, _first), do: %{}

  defp resume(db, row, first) do
    case Hosts.agent(db, row.host, row.agent) do
      %{session: nil} -> %{}
      _agent when first == nil -> throw({:refused, :no_first})
      %{session: session} -> %{"resume" => session, "first" => first}
    end
  end

  defp send(db, row, kind, body) do
    order = %{agent: row.agent, kind: kind, fence: row.fence, body: body}
    [^order] = Hosts.orders(db, row.host, [order])
    order
  end

  @doc """
  The agent is not wanted any more (`Stop`), whether its host answers or not. A start that waits has no
  process, so it is over at once, and no order goes out. When nothing of it went to the host, its
  branch is free in the same step; else `owed/1` names it. For a resume that waits, the end that the run
  before told stays the start's end.

  An agent that was ordered keeps its seat until its end is told. `how` is `:after_messages` or `:now`.
  The same end again orders nothing, and `:now` goes out behind an `after_messages`. After an end that came to
  nothing (`back?/1`) one more goes out. `Acts.stop/4` says which it was.
  """
  @spec stop(db, pos_integer, :after_messages | :now) :: [map]
  def stop(db, id, how) when how in [:after_messages, :now] do
    case there!(db, id) do
      %{state: "waiting", prepared: prepared?} = row ->
        {:ok, _} = if prepared?, do: Starts.stays(db, id), else: Starts.give_up_within(db, id)
        ended(db, row, "stopped")
        []

      %{state: "ordered"} = row ->
        ending(db, row, how)

      _row ->
        []
    end
  end

  @doc """
  A finished agent ends by itself (`model/tla/HostIdle.tla`): the order of its own end, for the connection that has
  the name `connection`. The name is read before this transaction, so it may be an old one by now. That is safe
  only because the node compares it, and refuses the end as `stale` in any other connection. Then no end is
  ordered any more, and nothing shows it.

  `key` says what the agent is at (`HostSeats.Busy`).

  It throws `{:refused, :not_open}` when the agent does not run there for all this store knows, or another end is
  ordered. Whether the agent is finished is the caller's to look at, in the same transaction.
  """
  @spec own_end(db, pos_integer, String.t(), String.t()) :: [map]
  def own_end(db, id, key, connection) do
    case there!(db, id) do
      %{state: "ordered", ending: nil, lost: false, doubt: nil} = row ->
        set(db, id, ending: "own", busy: Busy.asked(row.busy, key))
        [send(db, row, "end", %{"how" => "own", "connection" => connection})]

      _row ->
        throw({:refused, :not_open})
    end
  end

  @doc "The agents there that something has kept from ending by themselves for long (`HostSeats.Busy`)."
  @spec busy(db) :: [row]
  def busy(db) do
    rows = select(db, "state = 'ordered' AND busy IS NOT NULL ORDER BY id", [])
    Enum.filter(rows, &(Busy.shown(&1.busy) != nil))
  end

  @doc """
  Whether the end that was ordered for this row came to nothing: the node refused it, gave up on it (`left`), or
  a person passed over its outcome. Then one more may go out (`HostSeat.tla`, rule 7). After an `unknown` the
  node goes on ending that process, so that end is still on its way.
  """
  @spec back?(row) :: boolean
  def back?(%{ending: ending, doubt: doubt}) when ending != nil and doubt != nil do
    case JSON.decode!(doubt) do
      ["passed", what] -> what in ["end", "gone"]
      [what | _] -> what in ["refused", "left"]
    end
  end

  def back?(_row), do: false

  # The node of a lost row knows nothing of the agent, and the link ordered an end there already.
  defp ending(_db, %{lost: true}, _how), do: []

  # An own end may come back `stale`, so it stands in the way of none that was asked for. After one that came to
  # nothing the new end has an outcome of its own, so the doubt goes.
  defp ending(db, %{ending: last} = row, how) do
    back? = back?(row)

    if back? or last in [nil, "own"] or (last == "after_messages" and how == :now) do
      set(db, row.id, if(back?, do: [ending: how, doubt: nil], else: [ending: how]))
      [send(db, row, "end", %{"how" => Atom.to_string(how)})]
    else
      []
    end
  end

  @doc """
  A person gives the start up on its host, answering or not, so that the agent can go on elsewhere by a
  new `ask/3`. Its branch is free at once, unless its end was told: then `owed/1` names it. A start that
  waits is over. For another, an end `now` goes out, and the seat stays until that is told. One that is over
  with no end frees its branch, and no order goes out. One that is over, and whose told commit is not here yet,
  throws `{:refused, :told}`: only of a removed host is that given up (`Removals.give_up/2`).

  The agent's fence moves on the host that it leaves too, in the same transaction. So a message on its
  way there is settled, and holds up none behind it. The caller hands on the cue `host_agents:<host>` of
  that host.
  """
  @spec give_up(db, pos_integer) :: [map]
  def give_up(db, id) do
    case there!(db, id) do
      %{state: state} = row when state in ["waiting", "ordered"] ->
        # Refused `:told`: the commit is known then, and is fetched before the branch is free.
        Starts.give_up_within(db, id)
        orders = if state == "ordered", do: ending(db, row, :now), else: []

        if state == "ordered" do
          set(db, id, state: "given_up")
        else
          {:ok, _} = Starts.stays(db, id)
          over(db, id, "given_up")
        end

        leaves(db, row)
        orders

      %{state: "over"} = row ->
        case Starts.get(db, id) do
          %{ended: nil, given: false} ->
            {:ok, _} = Starts.give_up_within(db, id)
            leaves(db, row)

          %{ended: told, holds: true} = start when told != nil ->
            if Starts.here(start) != :ok, do: throw({:refused, :told})

          _start ->
            :ok
        end

        []

      _row ->
        []
    end
  end

  # A later start of the name on that host has a higher fence already.
  defp leaves(db, %{host: host, agent: agent, fence: fence}) do
    with %{fence: ^fence} <- Hosts.agent(db, host, agent),
         do: :ok = Hosts.fence(db, host, agent, fence + 1)
  end

  @doc """
  `Sessions.Hosts.apply_fact/4`, and what the fact means for the start (`Apply`):

  - its end is done, or the node never had the agent: over, and the seat is free. The second is what an
    end reads behind a start that was refused as `given_up`;
  - the run is gone: over when an end was ordered, or after the resume. Else the start waits for its one
    resume and keeps its seat;
  - the node refused the start as it runs another commit, or has another `runs_with`: it waits again and
    keeps its seat, so no other passes it. Refused for another reason, it is over. With an end behind it, that
    end decides;
  - an outcome that is `unknown` frees nothing: the process may run. That of an end is the row's `doubt`,
    and so is `left`.

  A fact of a start that is `lost` changes nothing here.
  """
  @spec apply_fact(db, String.t(), String.t(), map) :: {:ok, [], [map]} | {:refused, term}
  def apply_fact(db, own, host, fact) do
    with {:ok, _, _} = answer <- Hosts.apply_fact(db, own, host, fact) do
      for %{lost: false} = row <- there(db, host, fact) do
        {:ok, _} = hears(db, row, fact)
        told(db, get(db, row.id), fact)
      end

      for row <- of_run(db, host, fact), do: head(db, row, fact.body)
      for row <- uncleared(db, host, fact), do: clears(db, row, fact)
      answer
    end
  end

  defp uncleared(db, host, %{agent: agent}),
    do: select(db, "host = ?1 AND agent = ?2 AND lost = 0 AND #{@uncleared}", [host, agent])

  # `LinkReturn.tla`, rule 4: only the word on the new end proves something, by its number alone. After an
  # `unknown` the node goes on ending that process, and tells `gone` or `left`.
  defp clears(db, %{clears: n} = row, %{order: %{n: n}} = fact) when n != nil do
    case fact do
      %{kind: "done"} ->
        cleared(db, row, [])

      # Nothing of it runs there, and what did run told its head before. If none did, none comes.
      %{kind: "refused", body: %{"reason" => "no_session"}} ->
        cleared(db, row, headless(db, row))

      # Nothing more comes, and nobody ends that process. So a person has to look.
      %{kind: "refused", body: body} ->
        set(db, row.id, tried: ["refused", body["reason"]], doubted: now())

      %{kind: "unknown"} ->
        set(db, row.id, tried: "unknown", doubted: now())
    end
  end

  # Only the setup of its start ran, so no head comes.
  defp clears(db, %{tried: tried} = row, %{kind: "gone", body: %{"ran" => false}})
       when tried != nil,
       do: cleared(db, row, headless(db, row))

  defp clears(db, %{tried: tried} = row, %{kind: "gone"}) when tried != nil,
    do: cleared(db, row, [])

  defp clears(db, %{tried: tried} = row, %{kind: "left", body: body}) when tried != nil,
    do: set(db, row.id, tried: ["left", body["tries"], body["reason"]], doubted: now())

  defp clears(_db, _row, _fact), do: :ok

  defp cleared(db, row, more), do: set(db, row.id, [cleared: now()] ++ more)

  defp headless(db, row),
    do: if(Starts.get(db, row.id).ended == nil, do: [headless: 1], else: [])

  # The start whose last run a `head` names, over or not. A store that was lost numbers from 1 again.
  defp of_run(db, host, %{kind: "head", agent: agent, fence: fence, body: %{"run" => run}}) do
    where = "host = ?1 AND agent = ?2 AND fence = ?3 AND run_n = ?4 AND lost = 0"
    select(db, where, [host, agent, fence, Orders.number(run)])
  end

  defp of_run(_db, _host, _fact), do: []

  defp head(db, row, %{"commit" => commit}) do
    # An end that is known is never changed in silence: its commit may be landing.
    with {:refused, why} <- Starts.told(db, row.id, commit) do
      Logger.warning(
        "host seats: #{row.host} told #{inspect(commit)} as the end of start #{row.id}, " <>
          "#{row.agent}; refused: #{inspect(why)}"
      )
    end
  end

  # The branch or its worktree is not there.
  defp head(db, row, %{"final" => true}), do: set(db, row.id, headless: 1)
  # Processes are left, or the host does not say. The commit still comes.
  defp head(db, row, late), do: set(db, row.id, held: Map.take(late, ~w(held reason since)))

  # A resume that was refused with no process run leaves the end of the run before.
  defp hears(db, row, %{kind: kind, order: %{kind: "start"}} = fact) do
    case {kind, JSON.decode(fact.body["reason"] || "")} do
      {"refused", {:ok, ["ran" | _]}} -> ran(db, row, fact.order)
      {"refused", _} -> Starts.stays(db, row.id)
      _done_or_unknown -> ran(db, row, fact.order)
    end
  end

  defp hears(_db, row, _fact), do: {:ok, row}

  # The new run tells a head of its own.
  defp ran(db, row, %{n: n}) do
    # Its end is fetched also when it is the one that was fetched for the run before.
    set(db, row.id, headless: 0, run_n: n, held: nil, asked: "0:-:0")
    Starts.ran(db, row.id)
  end

  defp there(db, host, %{agent: agent, fence: fence}),
    do: select(db, "host = ?1 AND agent = ?2 AND fence = ?3 AND #{@there}", [host, agent, fence])

  defp told(db, row, %{kind: "done", order: %{kind: "end"}}), do: ended(db, row, "ended")

  defp told(db, row, %{kind: "refused", order: %{kind: "end"}, body: %{"reason" => "no_session"}}),
       do: ended(db, row, "ended")

  # No fault. The agent runs on, and one that was asked for meanwhile is still on its way.
  defp told(db, row, %{
         kind: "refused",
         order: %{kind: "end"},
         body: %{"reason" => "stale"} = body
       }) do
    if row.ending == "own",
      do: set(db, row.id, ending: nil, busy: Busy.refused(row.busy, body, now()))
  end

  defp told(db, %{ending: nil} = row, %{kind: "refused", order: %{kind: "start"}, body: body}) do
    case JSON.decode(body["reason"] || "") do
      {:ok, ["commit", _]} -> again(db, row, body["reason"], [])
      _ -> ended(db, row, body["reason"])
    end
  end

  # What hung was the setup of the start. No agent ever ran, so nothing resumes it and no head comes. A node
  # of an older release does not say `ran`.
  defp told(db, row, %{kind: "gone", body: %{"ran" => false}}) do
    {:ok, _} = Starts.never_ran(db, row.id)
    over(db, row.id, "never_ran")
  end

  defp told(db, %{ending: nil, resumed: false} = row, %{kind: "gone"}),
    do: again(db, row, "gone", resumed: 1)

  defp told(db, row, %{kind: "gone"}), do: over(db, row.id, "gone")

  # The first doubt stays: it may be one that a person has to know of.
  defp told(db, %{doubt: nil} = row, %{kind: "unknown", order: %{kind: "end"}, body: body}),
    do: set(db, row.id, doubt: ["end", body["reason"]])

  # Nothing more comes, and nobody ends that process. An end that was unknown before shows nothing yet.
  defp told(db, %{doubt: doubt} = row, %{kind: "refused", order: %{kind: "end"}, body: body}) do
    if doubt == nil or match?(~s(["end",) <> _, doubt),
      do: set(db, row.id, doubt: ["refused", body["reason"]])
  end

  defp told(db, row, %{kind: "left", body: body}),
    do: set(db, row.id, doubt: ["left", body["tries"], body["reason"]])

  # The node says how the agent is, so what was passed over is made up for. An end and a `gone` are told
  # once, so nothing makes up for those.
  defp told(db, %{doubt: "[\"passed\"," <> _ = doubt} = row, %{kind: "agent"}) do
    if JSON.decode!(doubt) not in [["passed", "end"], ["passed", "gone"]],
      do: set(db, row.id, doubt: nil)
  end

  defp told(_db, _row, _fact), do: :ok

  # The base is the end only when no agent ever ran in the tree. After one did, the head of its run is.
  defp ended(db, row, reason) do
    # One that was told gone did run, whatever became of its order.
    if row.run_n == nil and not row.resumed, do: {:ok, _} = Starts.never_ran(db, row.id)
    over(db, row.id, reason)
  end

  defp again(db, row, reason, more),
    do: set(db, row.id, [state: "waiting", reason: reason, since: now(), doubt: nil] ++ more)

  @doc """
  `Sessions.Hosts.lost/3`, and each agent that was ordered on `host` reads as `lost` (`Lose`). It keeps
  its seat: neither an end nor a `gone` of the new store says anything of a process of the old one.
  """
  @spec lost(db, String.t(), [map]) :: {:ok, [map], [map]}
  def lost(db, host, orders) do
    now = now()

    # The new store knows nothing of an agent that is noted either, so its end would prove nothing.
    lost =
      "UPDATE host_seats SET lost = 1, doubted = ?2, clears = NULL, tried = NULL " <>
        "WHERE host = ?1 AND lost = 0 AND (#{@there} OR (#{@uncleared}))"

    Store.query(db, lost, [host, now])
    # A run that is over, and whose head was not told. The new store knows nothing of it.
    ran = "((state = 'over' AND prepared = 1) OR (state = 'waiting' AND resumed = 1))"
    headless = "headless = 0 AND #{ran} AND #{@endless}"
    sql = "UPDATE host_seats SET headless = 1, doubted = ?2 WHERE host = ?1 AND #{headless}"
    Store.query(db, sql, [host, now])
    Hosts.lost(db, host, orders)
  end

  @doc """
  `Sessions.Hosts.removed/3`, and each start on `host` is over (`Remove`), with the reason `removed`. One that had a
  seat is `noted`. `orders` are the ones that were open: a start among them may have run. For `Removals.remove/3`,
  in its transaction. Answers the cues.

  A start that is `lost` stays so. The fence of each agent moves there, so no message waits for the run.
  """
  @spec removed(db, String.t(), [map]) :: [map]
  def removed(db, host, orders) do
    for %{kind: "start"} = order <- orders,
        %{lost: false} = row <- there(db, host, order),
        do: {:ok, _} = ran(db, row, order)

    :ok = Hosts.removed(db, host, orders)
    rows = open_on(db, host)

    for row <- rows do
      if row.seat, do: set(db, row.id, noted: 1)
      closes(db, row)
      leaves(db, row)
    end

    agents = for %{agent: agent} <- rows ++ orders, uniq: true, do: agent
    [%{topic: "host_agents:#{host}", ids: agents}]
  end

  @doc """
  The orders for a host that a person takes back (`Return`), the first of them under the number `first`: one end
  for each agent that may still run there. It goes under the fence as the removal moved it, since the node judges
  an end by the agent's name. For `Removals.take_back/2`, in its transaction. Answers the cues too.

  One whose host had lost its store gets no end, since the answer would prove nothing: it waits for `word/2`.
  """
  @spec take_back(db, String.t(), pos_integer) :: {[map], [map]}
  def take_back(db, host, first) do
    rows = select(db, "host = ?1 AND #{@uncleared} ORDER BY id", [host])

    ends =
      for {row, n} <- rows |> Enum.reject(& &1.lost) |> Enum.with_index(first) do
        set(db, row.id, clears: n, tried: nil)
        fence = Hosts.agent(db, host, row.agent).fence
        %{agent: row.agent, kind: "end", fence: fence, body: %{"how" => "now"}}
      end

    cue = %{topic: "host_agents:#{host}", ids: Enum.map(rows, & &1.agent)}
    {Hosts.orders(db, host, ends), if(rows == [], do: [], else: [cue])}
  end

  # Nothing of it went to the host.
  defp closes(db, %{state: "waiting", prepared: false} = row) do
    {:ok, _} = Starts.give_up_within(db, row.id)
    over(db, row.id, "removed")
  end

  # The store that was lost had the word on its start.
  defp closes(db, %{lost: true} = row), do: over(db, row.id, "removed")

  defp closes(db, row) do
    if row.state == "waiting", do: {:ok, _} = Starts.stays(db, row.id)
    ended(db, row, "removed")
  end

  @doc "The starts of `host` that had a seat when it was removed, the oldest first."
  @spec noted(db, String.t()) :: [row]
  def noted(db, host), do: select(db, "host = ?1 AND noted = 1 ORDER BY id", [host])

  # The starts of removed hosts that still hold a branch. What they wait for is read from here and not stored, so a
  # step of git that began before the removal can't hide it.
  defp left_behind(db) do
    holds = "id IN (SELECT id FROM host_starts WHERE holds = 1)"

    for row <- select(db, "state = 'over' AND #{@removed} AND #{holds} ORDER BY id", []) do
      at = Removals.at(db, row.host)
      row = %{row | doubted: at, stuck: ~s(["lost","removed"]), stuck_since: at}
      {row, Starts.here(Starts.get(db, row.id))}
    end
  end

  @doc """
  `Sessions.Hosts.passed/3`, and the `doubt` of the start that the fact was of, also one that was given
  up. What passed over a message's outcome, or a `late` message, says nothing of the process.

  The outcome of an order to go on is not awaited any more: the run may have begun, so an earlier end does
  not count. A `head` that was passed over leaves the start `headless`, also one that is over.
  """
  @spec passed(db, String.t(), map) :: {:ok, [], [map], map}
  def passed(db, host, fact) do
    if what = what(fact) do
      for row <- there(db, host, fact[:order] || fact) do
        if what == "start", do: {:ok, _} = ran(db, row, fact.order)
        set(db, row.id, doubt: ["passed", what])
        if what == "turn", do: set(db, row.id, skipped: 1)
      end
    end

    for %{clears: n, tried: tried} = row <- uncleared(db, host, fact),
        (n != nil and match?(%{order: %{n: ^n}}, fact)) or
          (tried != nil and fact.kind in ~w(gone left)),
        do: set(db, row.id, tried: ["passed", "end"], doubted: now())

    # The head of an earlier run says nothing: that of the last one is still to come.
    for row <- of_run(db, host, fact), do: set(db, row.id, headless: 1)
    Hosts.passed(db, host, fact)
  end

  defp what(%{order: %{kind: "message"}}), do: nil
  defp what(%{order: %{kind: kind}}), do: kind
  defp what(%{kind: kind}) when kind in ~w(late head done refused unknown), do: nil
  defp what(%{kind: kind}), do: kind

  @doc """
  The starts that wait for a person, each with why its host can't say whether the process still runs:

  - `store_lost`: the node lost its store;
  - else its `doubt`, but for an end that is `unknown`: the node goes on ending that process, and tells
    `gone` or `left`.

  So does an agent from before its host was removed, once that host is back: `store_lost`, `left`,
  `passed` or `refused`.

  And each start that is over while nothing will tell its end: `no_head`. Of a removed host that is each one whose
  end was not told, while it holds its branch.
  """
  @spec unsure(db) :: [{row, String.t()}]
  def unsure(db) do
    over = "state = 'over' AND (headless = 1 OR doubt = '#{@no_outcome}') AND #{@endless}"

    noted = "#{@uncleared} AND (lost = 1 OR tried != 'unknown')"
    unsure = "#{@there} OR (#{over}) OR (#{noted})"

    heard =
      for row <- select(db, "NOT #{@removed} AND (#{unsure}) ORDER BY id", []),
          why = why(row),
          do: {row, why}

    heard ++ for {row, {:refused, :not_told}} <- left_behind(db), do: {row, "no_head"}
  end

  @doc "The starts whose last commit is late, each with what holds it in `held`. A person need do nothing yet."
  @spec held(db) :: [row]
  def held(db) do
    late = "held IS NOT NULL AND headless = 0 AND lost = 0 AND #{@endless}"
    select(db, "#{late} AND NOT #{@removed} ORDER BY id", [])
  end

  @doc """
  The starts that are over and wait for a person by their `stuck`: `lost`, `moved` or `kept`. One whose end is not
  told yet is not here: its fetch is still to come. Of a removed host it is each one whose last commit is not here,
  while it holds its branch, with `["lost", "removed"]`.
  """
  @spec stuck(db) :: [row]
  def stuck(db) do
    ended = "state = 'over' AND stuck IS NOT NULL AND NOT #{@endless}"
    rows = select(db, "#{ended} AND NOT #{@removed} ORDER BY id", [])
    behind = for {row, {:refused, why}} when why != :not_told <- left_behind(db), do: row
    Enum.filter(rows, &(hd(JSON.decode!(&1.stuck)) in ~w(lost moved kept))) ++ behind
  end

  @doc """
  The starts whose worktree was gone when they were to go on, until a person read it or a later one has the name or
  the branch.
  """
  @spec trees_gone(db) :: [row]
  def trees_gone(db) do
    later =
      "SELECT 1 FROM host_seats l WHERE l.id > host_seats.id AND (l.agent = host_seats.agent " <>
        "OR (l.project = host_seats.project AND l.branch = host_seats.branch))"

    select(
      db,
      "state = 'over' AND reason = 'tree_gone' AND seen = 0 AND NOT EXISTS (#{later}) ORDER BY id",
      []
    )
  end

  defp why(%{noted: true, cleared: nil, lost: true}), do: "store_lost"

  defp why(%{noted: true, cleared: nil, tried: tried}) when tried not in [nil, "unknown"],
    do: tried

  # The answer to its new end is still to come.
  defp why(%{noted: true, cleared: nil}), do: nil
  defp why(%{state: "over"}), do: "no_head"
  defp why(%{lost: true}), do: "store_lost"
  defp why(%{doubt: "[\"end\"," <> _}), do: nil
  defp why(%{doubt: doubt}), do: doubt

  @doc """
  A person looked on the host: nothing of this agent runs there now (`Word`). The start is over, and its
  seat is free. Refused `:not_unsure` while its node still answers for it, so that no seat is given away
  under a live process: the word counts for a start that is `lost` or has a `doubt`.

  A start with no end gets it from the next fetch that begins now (`Starts.by_word/2`). So the word is taken
  for a start that is over too, when `unsure/1` names it. While its `head` can still come by itself it is
  refused `:not_unsure`. For a start of a removed host it is `{:removed, host}`: no fetch would come. Once that
  host is back, the word clears an agent that was noted there, if `unsure/1` names it.
  """
  @spec word(db, pos_integer) :: {:ok, row} | {:refused, term}
  def word(db, id) do
    Store.transaction(db, fn ->
      row = get(db, id)

      if row != nil and Removals.at(db, row.host) != nil,
        do: throw({:refused, {:removed, row.host}})

      case row do
        nil ->
          {:refused, {:no_start, id}}

        %{state: state} when state in ["ordered", "given_up"] ->
          if row.lost or row.doubt != nil do
            {:ok, _} = Starts.by_word(db, id)
            {:ok, over(db, id, "word")}
          else
            {:refused, :not_unsure}
          end

        %{noted: true, cleared: nil} ->
          if row.lost or row.tried not in [nil, "unknown"] do
            cleared(db, row, [])
            start = Starts.get(db, id)
            if start.ended == nil and start.holds, do: says(db, row)
            {:ok, get(db, id)}
          else
            {:refused, :not_unsure}
          end

        %{state: "over"} ->
          start = Starts.get(db, id)

          cond do
            start.ended != nil -> {:refused, {:state, "over"}}
            row.headless or row.doubt == @no_outcome -> says(db, row)
            # The host had lost the branch when an earlier word was fetched. A new one asks it once more.
            start.awaits and start.lost -> says(db, row)
            true -> {:refused, :not_unsure}
          end

        _waiting ->
          {:refused, {:state, row.state}}
      end
    end)
  catch
    refused -> refused
  end

  defp says(db, row) do
    {:ok, _} = Starts.by_word(db, row.id)
    {:ok, row}
  end

  @doc """
  Where an agent is, for its mail: one short read by its name, and no process is called. Host and fence
  are of one row, the agent's newest. One that ended for good is still answered with its last host, so
  its node says what became of a message. `:here` for a name that no host ever had, and for one that was
  started on this host since (`here/2`).

  A start that waits is `{:unknown, :starting}`: its message goes nowhere yet. One that was given up,
  and was not asked for elsewhere, is `{:unknown, :given_up}`. One whose host was removed is
  `{:unknown, {:removed, host}}`, also once that host is back: a message can't reach that run any more.
  """
  @spec home(db, String.t()) ::
          :here
          | {:host, String.t(), pos_integer}
          | {:unknown, :starting | :given_up | {:removed, String.t()}}
  def home(db, name) do
    sql =
      "SELECT host, fence, state, reason IS 'removed' OR #{@removed}, here FROM host_seats " <>
        "WHERE agent = ?1 ORDER BY fence DESC LIMIT 1"

    case Store.query(db, sql, [name]) do
      [] -> :here
      [[_host, _fence, _state, _removed, 1]] -> :here
      [[host, _fence, _state, 1, 0]] -> {:unknown, {:removed, host}}
      [[_host, _fence, "waiting", 0, 0]] -> {:unknown, :starting}
      [[_host, _fence, "given_up", 0, 0]] -> {:unknown, :given_up}
      [[host, fence, _state, 0, 0]] -> {:host, host, fence}
    end
  end

  @doc "The hosts that any start was asked for on, by name, also one that is not in the config any more."
  @spec hosts(db) :: [String.t()]
  def hosts(db),
    do: List.flatten(Store.query(db, "SELECT DISTINCT host FROM host_seats ORDER BY host", []))

  @doc "The host of `agent`'s newest start on any host, also one that is over, or nil."
  @spec last_host(db, String.t()) :: String.t() | nil
  def last_host(db, agent) do
    sql = "SELECT host FROM host_seats WHERE agent = ?1 ORDER BY fence DESC LIMIT 1"
    with [[host]] <- Store.query(db, sql, [agent]), do: host, else: ([] -> nil)
  end

  @doc """
  A start of `agent` on this host, for the transaction that writes its own row. From then on `home/2` answers
  `:here`, until the name is asked for on another host again. `{:refused, {:taken, host}}` while a host has
  the agent, and nothing is written then. A run that was given up may still end on its host: its row stays
  as it is.
  """
  @spec here(db, String.t()) :: :ok | {:refused, {:taken, String.t()}}
  def here(db, agent) do
    case select(db, "agent = ?1 ORDER BY fence DESC LIMIT 1", [agent]) do
      [] ->
        :ok

      [%{state: state, host: host}] when state in ["waiting", "ordered"] ->
        {:refused, {:taken, host}}

      [%{id: id}] ->
        Store.update(db, "host_seats", id, here: 1)
        :ok
    end
  end

  @doc """
  The whole tree as `Grants` asks for it, the agents of `workstation` and those of the hosts: each one's `name`,
  `project` and `parent`, in no order, and `on_host:` for one of a host. Each name is there once, by
  `Sessions.Agents.with_hosts/2`.

  A host's agent is the newest start of its name. The ask wrote it, so it is there before the agent runs. One
  that is over stays, as an ended agent of this host does. A name that started here since is not
  the host's any more (`here/2`).

  Both tables are read in one statement, so an agent that goes from one to the other is never missing.
  `agents` must be there (`Sessions.Table.open/1`).
  """
  @spec edges(db, String.t()) :: [
          %{
            required(:name) => String.t(),
            required(:project) => String.t() | nil,
            required(:parent) => String.t() | nil,
            optional(atom) => term
          }
        ]
  def edges(db, workstation) do
    # This runs at each call of a tool. So a row of `agents` brings its kind and status only when a host had
    # its name too: the others need no rule. With one max(), SQLite takes the other columns from the row that
    # has it.
    sql =
      "SELECT agent, project, parent, host, NULL FROM (SELECT agent, project, parent, host, here, " <>
        "max(fence) FROM host_seats GROUP BY agent) WHERE here = 0 UNION ALL " <>
        "SELECT name, project, parent, NULL, CASE WHEN name IN (SELECT agent FROM host_seats) " <>
        "THEN kind || ' ' || status END #{Table.from_tree()}"

    split = fn
      [name, project, parent, nil, nil], {here, both, there} ->
        {[%{name: name, project: project, parent: parent} | here], both, there}

      [name, project, parent, nil, state], {here, both, there} ->
        [kind, status] = String.split(state, " ")
        row = %{name: name, project: project, parent: parent, kind: kind, status: status}
        {here, [row | both], there}

      [name, project, parent, host, nil], {here, both, there} ->
        {here, both, [%{name: name, project: project, parent: parent, on_host: host} | there]}
    end

    {here, both, there} =
      db |> Store.query(sql, [workstation]) |> Enum.reduce({[], [], []}, split)

    Agents.with_hosts(both, there) ++ here
  end

  @doc """
  The names whose agent has ended, wherever it ran: among all (`:all`), the rows of `workstation` with these ids,
  `{:names, names}`, or the agents that ever had a start on a host, `{:host, host}`. An agent of this host that has
  not ended counts first, then the newest start on a host, unless the name started here since (`here/2`), as in
  `edges/2`. A start that a person gave up has ended.

  Both tables are read in one statement, so an agent that goes from one to the other never reads as ended.
  `agents` must be there (`Sessions.Table.open/1`). A read that fails raises: it says nothing of any agent.
  """
  @spec ended_names(
          db,
          String.t(),
          :all | [integer] | {:names, [String.t()]} | {:host, String.t()}
        ) :: [String.t()]
  def ended_names(db, workstation, of) do
    # One with max(): SQLite takes the other columns from the row that has it.
    {some, args} = among(of)

    sql =
      "WITH far AS (SELECT agent, state FROM (SELECT agent, state, here, max(fence) FROM host_seats " <>
        "WHERE agent #{some} GROUP BY agent) WHERE here = 0) " <>
        "SELECT name FROM agents WHERE host = ?1 AND name #{some} AND #{Table.ended()} " <>
        "AND name NOT IN (SELECT agent FROM far) UNION " <>
        "SELECT agent FROM far WHERE state IN ('over', 'given_up') AND agent NOT IN " <>
        "(SELECT name FROM agents WHERE host = ?1 AND NOT (#{Table.ended()})) ORDER BY 1"

    List.flatten(Store.query(db, sql, [workstation | args]))
  end

  defp among(:all), do: {"IS NOT NULL", []}
  defp among({:names, names}), do: {"IN (SELECT value FROM json_each(?2))", [JSON.encode!(names)]}
  defp among({:host, host}), do: {"IN (SELECT agent FROM host_seats WHERE host = ?2)", [host]}

  defp among(ids) do
    rows = "SELECT name FROM agents WHERE host = ?1 AND id IN (SELECT value FROM json_each(?2))"
    {"IN (#{rows})", [JSON.encode!(ids)]}
  end

  @doc """
  The branches in the checkouts of the hosts that no start holds, for a person: work that an agent put on a
  branch of its own is only there. One entry for each host and project, from the newest `head` that its node
  told: `branches` as `{name, commit}`, `more` for those that the node left out, and `at`, when it was told.
  A node tells them only at the end of a run, so the list is as old as that. A removed host is left out.
  """
  @spec unheld(db) :: [
          %{
            host: String.t(),
            project: String.t(),
            branches: [{String.t(), String.t()}],
            more: non_neg_integer,
            at: integer
          }
        ]
  def unheld(db) do
    heads =
      "SELECT host, agent, run, body, at FROM host_heads WHERE NOT #{@removed} " <>
        "ORDER BY at DESC, rowid DESC"

    told =
      for [host, agent, run, body, at] <- Store.query(db, heads, []),
          # A late head has no list. An empty one counts: it is newer than the lists before it.
          %{"branches" => all} = body when is_list(all) <- [JSON.decode!(body)],
          project = project(db, host, agent, Orders.number(run)),
          do: %{host: host, project: project, branches: all, more: body["more"] || 0, at: at}

    for %{host: host, project: project} = one <- Enum.uniq_by(told, &{&1.host, &1.project}),
        held = held_there(db, host, project),
        rest = for([name, commit] <- one.branches, name not in held, do: {name, commit}),
        rest != [] or one.more > 0,
        do: %{one | branches: rest}
  end

  defp project(db, host, agent, n) do
    where = "host = ?1 AND agent = ?2 AND run_n = ?3 ORDER BY id DESC LIMIT 1"

    with [%{project: project}] <- select(db, where, [host, agent, n]),
         do: project,
         else: ([] -> nil)
  end

  defp held_there(db, host, project) do
    sql = "SELECT branch FROM host_starts WHERE host = ?1 AND project = ?2 AND holds = 1"
    List.flatten(Store.query(db, sql, [host, project]))
  end

  defp there!(db, id), do: get(db, id) || throw({:refused, {:no_start, id}})

  defp over(db, id, reason), do: set(db, id, state: "over", seat: 0, reason: reason, since: nil)

  defp set(db, id, fields) do
    now = now()
    doubted = if fields[:doubt] || fields[:headless] == 1, do: [doubted: now], else: []
    Store.update(db, "host_seats", id, fields ++ doubted ++ [at: now])
    get(db, id)
  end

  defp select(db, where, args) do
    for row <- Store.select(db, "host_seats", @columns, where, args),
        do: Enum.reduce(@flags, row, fn flag, row -> Map.update!(row, flag, &(&1 == 1)) end)
  end

  defp now, do: System.os_time(:millisecond)
end
