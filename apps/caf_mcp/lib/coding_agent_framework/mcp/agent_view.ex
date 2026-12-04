defmodule CodingAgentFramework.MCP.AgentView do
  @moduledoc """
  The tree as an agent reads it from the `agents` tool (F-436), apart from the panel's map
  (`CodingAgentFramework.Tracker.Tree`): pure, with the time it is read at given.

  An answer stays in the agent's context and is read again on every later turn, so this view
  keeps what an agent decides on and leaves out what only the panel draws. Each agent always
  has `name`, `kind`, `project`, `parent`, `account` and `state`: who it is, where it sits and
  what it does. The rest shows only when set:

  - `waits_on`, when it waits on something: what to answer, or tell a person to answer.
  - `dialog`, the startup dialog's prompt an agent in state `dialog` waits on (F-310).
  - `session_name`, the name Claude Code shows for the session (F-427b), when it is not `name`:
    a title, a name Claude Code chose when a live session held the launch's, or a `/rename`.
  - `tool`, the call it runs now, as its name and age (`"Bash 3s"`): whether it is stuck.
  - `last`, the age of the last thing it did (`"4m"`): whether it is quiet.
  - `bg`, its background commands while there is one (`count`, and `since` as an age, `groups`
    when read), or the reason no source can know, unless the state already says it.
  - `bg_open` and `subagents_open`, what it waits on between its messages (F-443): each
    background command and subagent its transcript shows open, oldest first, with its `id`,
    its `summary` or `description`, `since` as an age, and `until`, the end its call names, as
    a time left (`"in 4m"`) or past (`"over 2m"`), when it names one.
  - `partial: true` when its transcript's first read took only the file's end.
  - `subagents`, each with its set fields and its `tool` as `"Read 2s"`.

  The tree's `stale` names only the sources unread or read more than a minute ago, each with its
  age, and `problems` shows only when a row had the wrong shape.

  Left out, each one call away: the transcript's path is in `look` (`path`); the panel's map,
  with the call's id, epoch times, each source's age and the background's source, is
  `agents(full: true)`.

      iex> alias CodingAgentFramework.MCP.AgentView
      iex> fix = %{name: "app-fix", kind: "delegate", project: "app", parent: "main",
      ...>   account: "work", state: "working", waits_on: [], transcript: "/t/s1.jsonl",
      ...>   subagents: [], tool: %{name: "Bash", id: "tu-1", started_at: 7_000},
      ...>   last_event_at: 9_000, partial: false,
      ...>   background: %{count: 0, since: nil, source: "stream", groups: nil}}
      iex> AgentView.tree(%{agents: [fix], sources: %{"stream:h" => 5}, problems: []}, 10_000)
      %{agents: [%{name: "app-fix", kind: "delegate", project: "app", parent: "main",
        account: "work", state: "working", tool: "Bash 3s", last: "1s"}]}
  """

  @always [:name, :kind, :project, :parent, :account, :state]
  @subagent [:agent_id, :type, :description, :state, :status, :tokens, :not_read]
  # A source the `Tracker` read more than this ago is named: it refreshes them on every read,
  # so an older one did not answer.
  @stale 60_000

  @doc "The tree `Tracker.agents/2` answered, as an agent reads it at `now` (ms)."
  @spec tree(map, integer) :: map
  def tree(%{agents: agents} = tree, now) when is_integer(now) do
    %{agents: Enum.map(agents, &agent(&1, now))}
    |> set(:stale, stale(Map.get(tree, :sources, %{}), now))
    |> set(:problems, Map.get(tree, :problems, []))
  end

  defp agent(a, now) do
    Enum.reduce(
      [
        waits_on: a[:waits_on],
        dialog: a[:dialog],
        session_name: if(a[:session_name] != a[:name], do: a[:session_name]),
        tool: call(a[:tool], now),
        last: ago(a[:last_event_at], now),
        bg: background(a[:background], a[:state], now),
        bg_open: Enum.map(List.wrap(a[:background_open]), &open(&1, :summary, now)),
        subagents_open: Enum.map(List.wrap(a[:subagents_open]), &open(&1, :description, now)),
        partial: a[:partial] == true,
        subagents: Enum.map(List.wrap(a[:subagents]), &subagent(&1, now))
      ],
      Map.take(a, @always),
      fn {key, value}, shown -> set(shown, key, value) end
    )
  end

  defp subagent(s, now) do
    s
    |> Map.take(@subagent)
    |> Map.reject(fn {_, v} -> v in [nil, false] end)
    |> set(:tool, call(s[:tool], now))
    |> set(:partial, s[:partial] == true)
  end

  defp call(%{name: name} = call, now) do
    case ago(call[:started_at], now) do
      nil -> name
      age -> "#{name} #{age}"
    end
  end

  defp call(_none, _now), do: nil

  # A count of 0 with no groups read is nothing running; a reason the state gives is not
  # repeated.
  defp background(%{count: 0, groups: groups}, _state, _now) when groups in [nil, 0], do: nil

  defp background(%{count: count} = b, _state, now) do
    %{count: count} |> set(:since, ago(b[:since], now)) |> set(:groups, b[:groups])
  end

  defp background({:unknown, reason}, state, _now) when reason in [:starting, :dialog] do
    if Atom.to_string(reason) == state, do: nil, else: {:unknown, reason}
  end

  defp background(other, _state, _now), do: other

  # An open command or subagent as an agent reads it: its id and words, its age, and the end
  # its call names as a time left (`"in 4m"`) or past (`"over 2m"`).
  defp open(item, words, now) do
    left =
      case item[:until] do
        at when is_integer(at) and at > now -> "in " <> ago(now, at)
        at when is_integer(at) -> "over " <> ago(at, now)
        _ -> nil
      end

    %{}
    |> set(:id, item[:id])
    |> set(words, item[words])
    |> set(:since, ago(item[:started_at], now))
    |> set(:until, left)
  end

  defp stale(sources, now) do
    for {topic, age} <- sources,
        age == :unread or (is_integer(age) and age > @stale),
        into: %{},
        do: {topic, if(age == :unread, do: "unread", else: ago(now - age, now))}
  end

  @doc """
  The age of epoch ms `at` at `now`, in its largest whole unit: `"40s"`, `"3m"`, `"5h"`,
  `"2d"`; nil for no time.

      iex> CodingAgentFramework.MCP.AgentView.ago(1_000, 181_000)
      "3m"
  """
  @spec ago(integer | nil, integer) :: String.t() | nil
  def ago(at, now) when is_integer(at) do
    case div(max(now - at, 0), 1_000) do
      s when s < 60 -> "#{s}s"
      s when s < 3_600 -> "#{div(s, 60)}m"
      s when s < 172_800 -> "#{div(s, 3_600)}h"
      s -> "#{div(s, 86_400)}d"
    end
  end

  def ago(_at, _now), do: nil

  defp set(map, _key, value) when value in [nil, false, [], %{}], do: map
  defp set(map, key, value), do: Map.put(map, key, value)
end
