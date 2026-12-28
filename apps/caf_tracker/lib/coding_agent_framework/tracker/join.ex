defmodule CodingAgentFramework.Tracker.Join do
  @moduledoc """
  Which rows belong to which agent, as one pure rule: a row belongs to an agent when the two
  share a key. `Tracker.Tree` finds an agent's evidence by these keys, and `Tracker.Fold` keeps
  its rows by them, so a view of some rows (`Tracker.view/2`'s `rows:`) holds what the tree reads.

  | Kind | Key |
  |---|---|
  | `:transcripts`, `:events` | `session/2`: the account and the session id |
  | `:stream`, `:turn_costs` | `stream/1`: the session id |
  | `:sessions` (session files) | `process/2`: the source's scope, the pid and its start time |
  | `:delegates` | the host and the agent's name |
  | `:host_agents` | the agent's name alone: it is an agent of another host, and no evidence here is its own |
  | `:agents` | all five, from its own columns |

  A row of any other kind, such as a lease, has no key and belongs to no agent. An agent row names
  one session, its newest, and one account, so the rows of an earlier session, or of the account
  it moved from, are no longer its own. Its turn costs are the exception: a turn stays under the
  account it ran on, so they are found by the session alone (F-892). Total: a row of any
  shape has a list of keys.

      iex> alias CodingAgentFramework.Tracker.Join
      iex> agent = %{host: "h", name: "fix", account: "work", session_id: "s1"}
      iex> [key] = Join.keys(:transcripts, {"h", "work"}, %{account: "work", session_id: "s1"})
      iex> key in Join.keys(:agents, {"h", "agents"}, agent)
      true
      iex> Join.keys(:leases, {"h", "leases"}, %{id: 1})
      []
  """

  alias CodingAgentFramework.Sessions.Turn

  @type key :: tuple
  @type scope :: {String.t(), String.t()}

  @doc "The keys of a `row` of `kind`, from a source of `scope`."
  @spec keys(atom, scope, term) :: [key]
  def keys(_kind, _scope, %_{}), do: []
  def keys(kind, scope, %{} = row), do: Enum.reject(own(kind, scope, row), &is_nil/1)
  def keys(_kind, _scope, _row), do: []

  defp own(:agents, _scope, row) do
    {host, account, session} = {row[:host], row[:account], row[:session_id]}

    [name(row), session(account, session), stream(session), process({host, account}, row)] ++
      own(:host_agents, nil, row)
  end

  defp own(kind, _scope, row) when kind in [:transcripts, :events],
    do: [session(row[:account], row[:session_id])]

  defp own(:turn_costs, _scope, row), do: [stream(row[:session_id])]

  defp own(:stream, _scope, row), do: [stream(row[:session])]
  defp own(:sessions, scope, row), do: [process(scope, row)]
  defp own(:delegates, _scope, row), do: [name(row)]
  defp own(:host_agents, _scope, row), do: [if(is_binary(row[:name]), do: {:agent, row.name})]
  defp own(_kind, _scope, _row), do: []

  defp name(%{host: host, name: name}) when is_binary(name), do: {:name, host, name}
  defp name(_row), do: nil

  @doc "The key of a session's transcript and events, or nil with no session id."
  @spec session(term, term) :: key | nil
  def session(account, id) when is_binary(id), do: {:session, account, id}
  def session(_account, _id), do: nil

  @doc "The key of a headless session's stream and of a session's turn costs, or nil with no session id."
  @spec stream(term) :: key | nil
  def stream(id) when is_binary(id), do: {:stream, id}
  def stream(_id), do: nil

  @doc "The key of a process's session file in `scope` (`Sessions.Turn.process/1`), or nil."
  @spec process(scope, map) :: key | nil
  def process({host, account}, row) do
    with {pid, start} <- Turn.process(row), do: {:process, host, account, pid, start}
  end
end
