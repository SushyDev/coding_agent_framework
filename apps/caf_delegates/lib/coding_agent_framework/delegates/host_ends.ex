defmodule CodingAgentFramework.Delegates.HostEnds do
  @moduledoc """
  What a parent and the operator see of a delegate on another host, and how they end it (F-891, unit 7f). No
  process: each function runs in its caller's, on this store alone, so all of it works while that host is off.

  `by/4` is the `end` of such an agent for `CodingAgentFramework.Acts.fix/6`: its state, the check and the act. The
  rules are those of an agent here (`Delegates.fix_check/2`): an end is the parent's word that no report is owed,
  so an agent at rest ends with or without one. One in a turn, with a message on its way or with a report that is
  held is not ended, but by the operator's `force`. The order goes out as `now`, since only that ends an agent
  whose own command hangs. A message that is stored between the check and the node's end is not taken, and its
  sender is told so.

  An order waits in the link while the host is off. The agent keeps its seat until its node tells the end.
  """

  alias CodingAgentFramework.HostSeats
  alias CodingAgentFramework.HostSeats.{Acts, Commits}
  alias CodingAgentFramework.Delegates.{HostIdle, HostReports}
  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.Sessions.Hosts

  @next %{
    "turn" => "Wait for the end of its turn, or interrupt it.",
    "message" => "Wait until it has answered the message that is on its way.",
    "held" => "Its report comes once the work that it left open is over.",
    "none" => "It gave no report. End it without `unreported: false` when none is owed."
  }

  @typedoc """
  The newest start of the agent. `open` is what keeps it from its end: `"turn"`, `"message"`, `"held"` or nil.
  `ending` and `doubted` change with each end, so a claim of one is no claim of the next.
  """
  @type state :: %{
          start: pos_integer,
          host: String.t(),
          state: String.t(),
          lost: boolean,
          ending: String.t() | nil,
          doubted: integer | nil,
          report: String.t(),
          open: String.t() | nil
        }

  @doc "The finished agents, as `HostIdle.finished/1`."
  @spec finished(HostSeats.db()) :: [HostIdle.finished()]
  defdelegate finished(db), to: HostIdle

  @doc """
  What `agent`'s newest start on `host` was told first: `brief`, and `word`, the one its resume begins with, or
  nil while it was not resumed; `commit`, where its commit is (`Rules.commit/2`), once it ran; and `waits`, only while the start waits, why (`HostSeats.waits/3`). Nil for an agent
  with no start there.
  """
  @spec told(HostSeats.db(), String.t(), String.t()) ::
          %{
            required(:brief) => String.t(),
            required(:word) => String.t() | nil,
            optional(:commit) => String.t(),
            optional(:waits) => list
          }
          | nil
  def told(db, host, agent) do
    with %{id: id} = row <- HostSeats.newest(db, host, agent) do
      word = if row.resumed, do: HostReports.Rules.word(id)["text"]
      said = %{brief: HostSeats.first(db, id)["text"], word: word}
      commit = HostReports.Rules.commit(host, Commits.newest(db, id))
      said = if commit, do: Map.put(said, :commit, commit), else: said

      # A plain word, as `new`, says only that no pass looked yet.
      case row.state == "waiting" and JSON.decode(row.reason || "") do
        {:ok, [_ | _] = why} -> Map.put(said, :waits, why)
        _ -> said
      end
    end
  end

  @doc """
  The three functions of `CodingAgentFramework.Acts.fix/6` for an end of `agent`. `link` is a function of a host
  that answers its `CodingAgentFramework.Link` or nil, and `notify` takes the cue `host_agents:<host>`.
  """
  @spec by(HostSeats.db(), (String.t() -> pid | nil), String.t(), Acts.notify()) :: map
  def by(db, link, agent, notify) do
    %{
      state: fn -> state(db, agent) end,
      check: &check/2,
      fix: fn _fix, state -> order(link.(state.host), state, notify) end
    }
  end

  @doc "What an end of `agent` is judged by and claims."
  @spec state(HostSeats.db(), String.t()) :: {:ok, state} | {:refused, term}
  def state(db, agent) do
    with host when host != nil <- HostSeats.last_host(db, agent),
         %{} = row <- HostSeats.newest(db, host, agent) do
      kept = HostReports.kept(db, row.id)
      report = if kept.report, do: "taken", else: "none"
      # An end that came to nothing is on its way no more.
      ending = if not HostSeats.back?(row), do: row.ending
      of = Map.take(row, [:host, :state, :lost, :doubted]) |> Map.put(:ending, ending)
      {:ok, Map.merge(of, %{start: row.id, report: report, open: open(db, row, kept)})}
    else
      nil -> {:refused, {:unknown_agent, agent}}
    end
  end

  # Only a process that runs can do any of it.
  defp open(db, %{host: host, agent: agent, fence: fence, state: "ordered"}, kept) do
    with %{fence: ^fence, status: "running", gone: false} <- Hosts.agent(db, host, agent) do
      cond do
        Hosts.turn_open?(db, host, agent) -> "turn"
        Table.open_to?(db, agent) or Hosts.unread?(db, host, agent) -> "message"
        kept.report == nil and kept.held != nil -> "held"
        true -> nil
      end
    else
      _ -> nil
    end
  end

  defp open(_db, _row, _kept), do: nil

  @doc """
  `:ok` when the end `fix` may go out, or the answer in its place. `fix` is `:end` with a report alone,
  `{:end, :unreported}` also with none, and `{:end, :force}` in any state.

      iex> alias CodingAgentFramework.Delegates.HostEnds
      iex> idle = %{start: 1, host: "mac", state: "ordered", lost: false, ending: nil, doubted: nil, report: "none", open: nil}
      iex> HostEnds.check({:end, :unreported}, idle)
      :ok
      iex> {:refused, {:report, "none", %{why: "none"}}} = HostEnds.check(:end, idle)
      iex> {:refused, {:report, "none", %{why: "turn"}}} = HostEnds.check({:end, :unreported}, %{idle | open: "turn"})
      iex> HostEnds.check({:end, :force}, %{idle | open: "turn"})
      :ok
      iex> HostEnds.check({:end, :force}, %{idle | ending: "now"})
      {:ok, {:on_its_way, "mac"}}
      iex> HostEnds.check({:end, :force}, %{idle | lost: true})
      {:refused, {:store_lost, "mac"}}
      iex> HostEnds.check({:end, :force}, %{idle | state: "given_up"})
      {:refused, {:given_up, "mac"}}
      iex> HostEnds.check(:end, %{idle | state: "over"})
      {:ok, :already_stopped}
  """
  @spec check(:end | {:end, :unreported | :force}, state) :: :ok | {:ok, term} | {:refused, term}
  def check(_fix, %{state: "over"}), do: {:ok, :already_stopped}
  # Its process may still run, and no order reaches it under that fence.
  def check(_fix, %{state: "given_up", host: host}), do: {:refused, {:given_up, host}}
  # Only a person's word ends it here (`HostSeats.word/2`).
  def check(_fix, %{lost: true, host: host}), do: {:refused, {:store_lost, host}}
  def check(_fix, %{ending: "now", host: host}), do: {:ok, {:on_its_way, host}}
  def check({:end, :force}, _state), do: :ok
  def check(_fix, %{state: "waiting"}), do: :ok
  def check(_fix, %{open: why} = state) when why != nil, do: early(state, why)
  def check(:end, %{report: "none"} = state), do: early(state, "none")
  def check(_fix, _state), do: :ok

  defp early(state, why),
    do: {:refused, {:report, state.report, %{why: why, next: @next[why]}}}

  defp order(nil, %{host: host}, _notify), do: {:refused, {:no_link, host}}

  defp order(link, %{host: host, start: start}, notify) do
    case Acts.stop(link, start, :now, notify) do
      {:ok, %{end: :lost}} -> {:refused, {:store_lost, host}}
      {:ok, stopped} -> {:ok, Map.put(stopped, :host, host)}
      other -> other
    end
  end
end
