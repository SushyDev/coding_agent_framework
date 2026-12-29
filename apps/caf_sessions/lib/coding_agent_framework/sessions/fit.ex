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
  requests that may be the menu's with a text that is not known, or not known to be shown. A
  request that is surely one call's has that call's row as `call`, and is named by it in `unsure`, so
  a request stored later is no other candidate than its call was. `call` is else its own row. `unsure` has
  `:not_read` when not all of them were read.
  """
  @type t :: %{requests: [%{optional(:call) => integer} | request], unsure: [integer | :not_read]}

  @doc """
  What fits the menu that shows `shown`, of `calls` and `requests`. Both have the ended calls too:
  a request names no call, so it is a call's for certain only when no other call of its agent and
  tool, posted before it, has its input (`Break_Menu_PairLive`). One that is not certain stays until
  every call it could be of has ended (`Break_Menu_DropOne`).

  With `all?` false there are more of them than were read (`Intake.Table.menu_calls/5`). One of those
  may be the menu's, so no request is surely it, and no end rules a call out.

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
  @spec of(Shown.t(), [call], [request], boolean) :: t
  def of(shown, calls, requests, all? \\ true) do
    # Each request with its end and the calls it may be of, made once: a text is long to hash.
    requests =
      for request <- Enum.sort_by(requests, & &1.id) do
        made = MenuEnd.of(%{"tool_name" => request.tool, "tool_input" => request.input})
        %{request: request, end: made, calls: likely(calls, request, made)}
      end

    sure = known(requests)
    known = Map.values(sure)

    may =
      for one <- requests, not over?(one.calls) do
        {one, Shown.compare(shown, one.request.tool, one.request.input)}
      end

    fits = for {one, :fits} <- may, do: one

    unsure =
      for call <- calls,
          not call.ended and call.id not in known,
          not (all? and ruled?(shown, call, fits, calls, requests)),
          do: call.id

    unread = if all?, do: [], else: [:not_read]
    of = &(sure[&1.request.id] || &1.request.id)
    unknown = for {one, :unknown} <- may, do: of.(one)

    %{
      requests: Enum.map(fits, &Map.put(&1.request, :call, of.(&1))),
      unsure: unsure ++ unknown ++ unread
    }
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

  # Each request's id with that of the call it is surely of. One call has one request, so a call that
  # has its request is no later one's.
  defp known(requests) do
    Enum.reduce(requests, %{}, fn one, sure ->
      taken = Map.values(sure)

      case Enum.reject(one.calls, &(&1.id in taken)) do
        [call] -> Map.put(sure, one.request.id, call.id)
        _ -> sure
      end
    end)
  end

  # The calls that the request may be of: posted before it, with its input.
  defp likely(calls, %{id: id, agent: agent, tool: tool}, made) do
    for call <- calls,
        call.id < id and call.agent == agent and call.tool == tool,
        MenuEnd.input?(call.end, made),
        do: call
  end

  # Every call it may be of has ended. One whose input no call has is never dropped, since its call
  # is not known (`Break_Menu_DropUnmatched`).
  defp over?(calls), do: calls != [] and Enum.all?(calls, & &1.ended)

  # `Menu.tla`'s Ruled: the call's end is not that of a request whose text the menu shows. A request
  # whose input no post of its agent has says that a hook unseen rewrote it, so that agent's ends may
  # be of old texts (`Break_Menu_OldEnd`). A post with no end that this build reads could be any
  # request's, and so hide that sign: then too the agent's ends rule nothing out.
  defp ruled?(shown, call, fits, calls, requests) do
    trusted? =
      Enum.all?(calls, &(&1.agent != call.agent or MenuEnd.known?(&1.end))) and
        not Enum.any?(requests, &(&1.request.agent == call.agent and &1.calls == []))

    trusted? and
      Enum.any?(fits, &MenuEnd.other?(&1.end, call.end, Shown.end?(shown)))
  end
end
