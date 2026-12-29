defmodule CodingAgentFramework.Sessions.Fit do
  @moduledoc """
  Which calls a permission menu that shows only a part of its text may be of (F-1014; `Menu.tla`'s
  Fit, Ruled and One). Pure: the caller reads the calls and the stored requests.

  A menu does not name its call, and calls of different text may show the same part. So every call
  posted and not ended may be the menu's, until its stored request or its end says otherwise. One
  request is the menu's only when nothing else is left.
  """

  alias CodingAgentFramework.Intake.MenuEnd
  alias CodingAgentFramework.Sessions.Shown

  @typedoc """
  A `PreToolUse` of the session: its row's id, the agent that posted it (nil for the main one), the
  `Intake.MenuEnd` kept with it, and whether the call is known to have ended.
  """
  @type call :: %{
          id: integer,
          agent: String.t() | nil,
          tool: String.t(),
          end: String.t() | nil,
          ended: boolean
        }

  @typedoc "A stored `PermissionRequest`: its row's id, its agent, its tool and its input."
  @type request :: %{id: integer, agent: String.t() | nil, tool: String.t(), input: map}

  @typedoc """
  What fits: `requests`, those whose text the menu shows, and `unsure`, the rows of the calls and
  requests that may be the menu's with a text that is not known, or not known to be shown.
  """
  @type t :: %{requests: [request], unsure: [integer]}

  @doc """
  What fits the menu that shows `shown`, of `calls` and `requests`. Both have the ended calls too:
  a request names no call, so it is a call's for certain only when no other call of its agent and
  tool, posted before it, has its input (`Break_Menu_PairLive`). One that is not certain stays until
  every call it could be of has ended (`Break_Menu_DropOne`).

      iex> alias CodingAgentFramework.Intake.MenuEnd
      iex> alias CodingAgentFramework.Sessions.Fit
      iex> bash = &%{"tool_name" => "Bash", "tool_input" => %{"command" => &1}}
      iex> call = fn id, text, ended ->
      ...>   %{id: id, agent: nil, tool: "Bash", end: MenuEnd.of(bash.(text)), ended: ended}
      ...> end
      iex> request = &%{id: &1, agent: nil, tool: "Bash", input: %{"command" => &2}}
      iex> long = String.duplicate("a", 90)
      iex> menu = %{rows: [" │ " <> long], question: "Do you want to proceed?"}
      iex> # One call that waits, and one whose request is not stored yet.
      iex> both = [call.(1, "echo " <> long, false), call.(2, "ls " <> long, false)]
      iex> fit = Fit.of(menu, both, [request.(3, "echo " <> long)])
      iex> {fit.unsure, Fit.one(fit)}
      {[2], :several}
      iex> # The other has ended, or has another end.
      iex> ended = [hd(both), call.(2, "ls " <> long, true)]
      iex> other = [hd(both), call.(2, "ls b", false)]
      iex> for calls <- [ended, other] do
      ...>   {:ok, %{id: id}} = Fit.one(Fit.of(menu, calls, [request.(3, "echo " <> long)]))
      ...>   id
      ...> end
      [3, 3]
      iex> Fit.one(Fit.of(menu, both, []))
      :none
  """
  @spec of(Shown.t(), [call], [request]) :: t
  def of(shown, calls, requests) do
    pairs = pairs(calls, requests)
    known = for {_request, id} <- pairs, id != nil, into: MapSet.new(), do: id
    may = for {r, _id} <- pairs, not over?(calls, r), do: {r, compare(shown, r)}
    fits = for {request, :fits} <- may, do: request

    unsure =
      for call <- calls,
          not call.ended and call.id not in known,
          not ruled?(shown, call, fits, calls, requests),
          do: call.id

    %{requests: fits, unsure: unsure ++ for({request, :unknown} <- may, do: request.id)}
  end

  @doc """
  The one request that is surely the menu's, `:none` when no stored request shows the text, or
  `:several` when another call may be the menu's.

      iex> one = &CodingAgentFramework.Sessions.Fit.one(%{requests: &1, unsure: &2})
      iex> {one.([%{id: 1}], []), one.([%{id: 1}], [2]), one.([%{id: 1}, %{id: 2}], []), one.([], [2])}
      {{:ok, %{id: 1}}, :several, :several, :none}
  """
  @spec one(t) :: {:ok, request} | :several | :none
  def one(%{requests: [request], unsure: []}), do: {:ok, request}
  def one(%{requests: []}), do: :none
  def one(_fit), do: :several

  defp compare(shown, request), do: Shown.compare(shown, request.tool, request.input)

  # Each request with the call it is surely of, or nil. One call has one request, so a call that has
  # its request is no later one's.
  defp pairs(calls, requests) do
    {pairs, _taken} =
      requests
      |> Enum.sort_by(& &1.id)
      |> Enum.map_reduce([], fn request, taken ->
        case for call <- likely(calls, request), call.id not in taken, do: call.id do
          [id] -> {{request, id}, [id | taken]}
          _ -> {{request, nil}, taken}
        end
      end)

    pairs
  end

  # The calls that the request may be of: posted before it, with its input.
  defp likely(calls, request) do
    made = MenuEnd.of(body(request))
    for call <- before(calls, request), MenuEnd.input?(call.end, made), do: call
  end

  defp before(calls, %{id: id, agent: agent, tool: tool}),
    do: Enum.filter(calls, &(&1.id < id and &1.agent == agent and &1.tool == tool))

  # Every call it may be of has ended. One whose input no call has is never dropped, since its call
  # is not known (`Break_Menu_DropUnmatched`).
  defp over?(calls, request) do
    may = likely(calls, request)
    may != [] and Enum.all?(may, & &1.ended)
  end

  defp body(request), do: %{"tool_name" => request.tool, "tool_input" => request.input}

  # `Menu.tla`'s Ruled: the call's end is not that of a request whose text the menu shows. A request
  # whose input no post of its agent has says that a hook unseen rewrote it, so that agent's ends may
  # be of old texts (`Break_Menu_OldEnd`). A post with no end that this build reads could be any
  # request's, and so hide that sign: then too the agent's ends rule nothing out.
  defp ruled?(shown, call, fits, calls, requests) do
    trusted? =
      Enum.all?(calls, &(&1.agent != call.agent or MenuEnd.known?(&1.end))) and
        not Enum.any?(requests, &(&1.agent == call.agent and likely(calls, &1) == []))

    trusted? and
      Enum.any?(fits, &MenuEnd.other?(MenuEnd.of(body(&1)), call.end, Shown.end?(shown)))
  end
end
