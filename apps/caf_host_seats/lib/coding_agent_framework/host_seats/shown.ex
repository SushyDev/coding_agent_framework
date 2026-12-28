defmodule CodingAgentFramework.HostSeats.Shown do
  @moduledoc """
  The agents of a host as the tree shows them (F-891, unit 11): one row for each name, of its newest start on
  that host. `read/3` reads the rows, and `state/3` is the pure rule for their state.

  Each row has `id` (the agent's name, as the cue `host_agents:<host>` has it), `name`, `host`, `project`,
  `parent`, `account`, `session_id`, `fence`, `here`, `state`, `why` and `since`. The fence grows with each
  start of a name over all hosts, so of two hosts' rows the one with the higher fence is right. With `here`
  the name was started on this host since, and no host's row of it counts.

  | `state` | When | `why` |
  |---|---|---|
  | `starting` | The start waits, or its order or that of its resume went out and the node has not said that it runs | the seat's `reason`, or `ordered` |
  | `working` | A message went in, and neither its turn nor the run is over | |
  | `idle` | Its process runs, with no such message | |
  | `gone` | Its process is gone or going, and the start is not over: it has one resume | the seat's `reason`, or the node's |
  | `unread` | Nobody here can say how it is | `store_lost`, `given_up`, the seat's `doubt`, or why the start's own end is `unknown` |
  | `ended` | The start is over | the seat's `reason`: `ended`, `stopped`, `gone`, `removed`, `tree_gone`, `never_ran`, `given_up`, `word`, or why its order was refused |

  `why` is text as the seat has it: a word, or the JSON of a list. `since` is the time in ms, or nil.

  A row says what the host's node told last. Whether that host is heard now is not in it:
  `CodingAgentFramework.Link.Heard.known/2` says so.
  """

  alias CodingAgentFramework.{HostSeats, Sessions, Store}

  @type state :: {String.t(), String.t() | nil, integer | nil}

  @doc """
  The rows of `host`, all or those of the names `ids`. A name with no start there has none.

  It reads the tables one after the other. A commit in between is cued after it, so the next read has it whole.
  """
  @spec read(HostSeats.db(), String.t(), :all | [String.t()]) :: [map]
  def read(_db, _host, []), do: []

  def read(db, host, ids) do
    {only, args} =
      if ids == :all,
        do: {"", []},
        else: {" AND agent IN (SELECT value FROM json_each(?2))", [JSON.encode!(ids)]}

    # With one max(), SQLite takes the other columns from the row that has it.
    sql = "SELECT id, max(fence) FROM host_seats WHERE host = ?1#{only} GROUP BY agent"

    for [id, _fence] <- Store.query(db, sql, [host | args]) do
      seat = HostSeats.get(db, id)
      agent = Sessions.Hosts.agent(db, host, seat.agent)
      # While this start waits, the row, its session and its account are of an older one.
      agent = if agent != nil and agent.fence == seat.fence, do: agent
      turn? = fn -> Sessions.Hosts.turn_open?(db, host, seat.agent) end
      {state, why, since} = state(seat, agent, turn?)

      Map.merge(Map.take(seat, [:host, :project, :parent, :fence, :here]), %{
        id: seat.agent,
        name: seat.agent,
        account: agent[:account],
        session_id: agent[:session],
        state: state,
        why: why,
        since: since
      })
    end
  end

  @doc """
  The state of the agent of a start: `{state, why, since}`. `agent` is its row in
  `CodingAgentFramework.Sessions.Hosts` under the start's own fence, or nil. `turn?` says whether a turn is
  open, and is asked only while its process runs.

      iex> alias CodingAgentFramework.HostSeats.Shown
      iex> seat = %{state: "ordered", reason: nil, since: nil, at: 5, lost: false, doubt: nil, doubted: nil}
      iex> Shown.state(seat, nil, fn -> false end)
      {"starting", "ordered", 5}
      iex> Shown.state(seat, %{status: "running", gone: false}, fn -> true end)
      {"working", nil, nil}
      iex> Shown.state(%{seat | lost: true, doubted: 7}, %{status: "running", gone: false}, fn -> true end)
      {"unread", "store_lost", 7}
  """
  @spec state(map, map | nil, (-> boolean)) :: state
  def state(%{state: "over"} = seat, _agent, _turn?), do: {"ended", seat.reason, seat.at}
  def state(%{state: "given_up"} = seat, _agent, _turn?), do: {"unread", "given_up", seat.at}

  # It ran, and waits for its one resume.
  def state(%{state: "waiting", resumed: true} = seat, _agent, _turn?),
    do: {"gone", seat.reason, seat.since}

  def state(%{state: "waiting"} = seat, _agent, _turn?), do: {"starting", seat.reason, seat.since}

  # Before what the node said: that is of a store which is gone, or a person passed over a part of it.
  def state(%{lost: true} = seat, _agent, _turn?), do: {"unread", "store_lost", seat.doubted}

  def state(%{doubt: why} = seat, _agent, _turn?) when why != nil,
    do: {"unread", why, seat.doubted}

  def state(_seat, %{status: "running", gone: false}, turn?),
    do: {if(turn?.(), do: "working", else: "idle"), nil, nil}

  def state(seat, %{start_outcome: "unknown"} = agent, _turn?),
    do: {"unread", agent.start_reason || "unknown", seat.at}

  # A row whose run is gone is that of the run before: its seat is ordered again, for the resume.
  def state(seat, agent, _turn?)
      when agent == nil or agent.gone or agent.status in [nil, "starting"],
      do: {"starting", "ordered", seat.at}

  def state(_seat, agent, _turn?), do: {"gone", agent[:reason], agent[:ended_at]}
end
