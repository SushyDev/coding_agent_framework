defmodule CodingAgentFramework.Intake.Event do
  @moduledoc """
  A hook post's body as a row: pure and total. Any body is a row; one that is not a known event
  of a known shape names its problem, and is never held.

  The row's `key` is what a second post of the same event repeats: `session_id` with the
  event's own id where it has one (`tool_use_id`, `prompt_id` for a prompt, the start's
  `source`, `agent_id` for a subagent), and otherwise a hash of the body. `Intake` adds the time
  it received the post to the key of a `Stop` it holds and of every `ConfigChange` (F-385): each
  is posted once, and two of them may carry the same body.

      iex> body = ~s({"hook_event_name": "UserPromptSubmit", "session_id": "s", "prompt_id": "p"})
      iex> CodingAgentFramework.Intake.Event.parse(body)
      %{event: "UserPromptSubmit", session_id: "s", key: "UserPromptSubmit:s:p",
        data: body, problem: nil, hold: false, prompt_id: "p"}
      iex> CodingAgentFramework.Intake.Event.parse("{").problem
      :not_json

  Claude Code 2.1.322 and 2.1.354 post a `PermissionRequest` with no `tool_use_id` (F-994). Its
  row names that as its problem, and `unnamed/1` reads it for `Intake`, which holds it only when
  an allow once's grant answers it.

  A `PreToolUse`'s row also has `menu_hash`, by `CodingAgentFramework.Intake.MenuHash` (F-1011).
  Any row has its post's `prompt_id`, `agent_id` and `tool_name`, when the post carries them.
  """

  alias CodingAgentFramework.Intake.{MenuEnd, MenuHash}

  # `ConfigChange` (F-384) is the read-back of a rule written into a watched settings file: a
  # session posts it once it sees the file changed, before it applies the file (F-382).
  @names ~w(SessionEnd Stop StopFailure SubagentStart SubagentStop Notification
            UserPromptSubmit PermissionRequest PermissionDenied PostToolUse PostToolUseFailure
            ConfigChange)
  # Posted only when the app gives `Intake` a callback for them. Claude Code 2.1.322 runs no
  # `http` hook on SessionStart (F-236), so its post comes from `Intake.start_hook/4`'s command.
  @tools ~w(PreToolUse SessionStart)
  # The events whose request `Intake` holds open: each is a kind of its one hold. A
  # `PermissionDenied` is held for the operator's answer (F-490d).
  @held ~w(PermissionRequest PermissionDenied PreToolUse)
  @ids %{
    "PreToolUse" => "tool_use_id",
    "PostToolUse" => "tool_use_id",
    "PostToolUseFailure" => "tool_use_id",
    "PermissionRequest" => "tool_use_id",
    "PermissionDenied" => "tool_use_id",
    "UserPromptSubmit" => "prompt_id",
    "SessionStart" => "source",
    "SubagentStart" => "agent_id",
    "SubagentStop" => "agent_id"
  }

  @doc "The events every account's settings post, as the design's Intake section lists them."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc """
  The events posted only when the app gives `Intake` a callback for them: `PreToolUse` and a
  session's start (F-236). Each one's row is its hold's. `PostToolUse` and `PostToolUseFailure`
  are always posted (F-253): `Intake` holds a `PostToolUse` only when it has the
  `post_tool_use:` callback, and otherwise keeps its row for the call's duration.
  """
  @spec tool_names() :: [String.t()]
  def tool_names, do: @tools

  @doc "The row for one body: its event, session, key, the body as data when it is JSON, and its problem."
  @spec parse(binary) :: map
  def parse(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, %{} = map} -> event(map, body)
      {:ok, _} -> problem(body, :not_an_object, body)
      {:error, _} -> problem(body, :not_json, nil)
    end
  end

  @doc """
  A `PermissionRequest` that has no `tool_use_id` field, as `{:ok, event, row}`: its body decoded
  and a held row, whose key `Intake` makes unique, since two such posts may carry one body.
  `:error` for any other body, such as one whose `tool_use_id` is there but `null`.

      iex> body = ~s({"hook_event_name": "PermissionRequest", "session_id": "s", "tool_name": "Bash"})
      iex> {:ok, %{"tool_name" => "Bash"}, row} = CodingAgentFramework.Intake.Event.unnamed(body)
      iex> {row.event, row.session_id, row.problem, row.hold}
      {"PermissionRequest", "s", nil, true}
      iex> CodingAgentFramework.Intake.Event.unnamed(~s({"hook_event_name": "Stop", "session_id": "s"}))
      :error
  """
  @spec unnamed(binary) :: {:ok, map, map} | :error
  def unnamed(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, %{"hook_event_name" => "PermissionRequest" = name, "session_id" => session} = map}
      when is_binary(session) and session != "" and not is_map_key(map, "tool_use_id") ->
        {:ok, map, row(name, session, "#{name}:#{session}:#{hash(body)}", body, nil)}

      _ ->
        :error
    end
  end

  defp event(map, body) do
    {name, session} = {map["hook_event_name"], map["session_id"]}
    field = @ids[name]
    id = if field, do: map[field]

    cond do
      name not in @names and name not in @tools ->
        problem(body, {:unknown_event, text(name)}, body)

      not (is_binary(session) and session != "") ->
        problem(body, {:bad, "session_id"}, body)

      field && not (is_binary(id) and id != "") ->
        problem(body, {:bad, field}, body)

      true ->
        name
        |> row(session, "#{name}:#{session}:#{id || hash(body)}", body, nil)
        |> menu(map)
        |> whose(map)
    end
  end

  defp menu(%{event: "PreToolUse"} = row, map),
    do: Map.merge(row, %{menu_hash: MenuHash.of(map), menu_end: MenuEnd.of(map)})

  defp menu(row, _map), do: row

  # Which turn and which agent the post is of, and which tool: a tool call's row keeps no body, and
  # `Intake.Table`'s rule for a call that ended compares them (F-1011).
  defp whose(row, map) do
    for {key, field} <- [prompt_id: "prompt_id", agent_id: "agent_id", tool_name: "tool_name"],
        is_binary(map[field]) and map[field] != "",
        into: row,
        do: {key, map[field]}
  end

  defp problem(body, problem, data), do: row(nil, nil, "body:" <> hash(body), data, problem)

  defp row(name, session, key, data, problem) do
    %{
      event: name,
      session_id: session,
      key: key,
      data: data,
      problem: problem,
      hold: name in @held and is_nil(problem)
    }
  end

  # A name that is not text is kept as what it was, short, so a problem stays readable.
  defp text(name) when is_binary(name), do: String.slice(name, 0, 64)
  defp text(name), do: inspect(name, limit: 5, printable_limit: 64)

  defp hash(body), do: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
end
