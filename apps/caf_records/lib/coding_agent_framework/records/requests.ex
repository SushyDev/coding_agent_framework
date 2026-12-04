defmodule CodingAgentFramework.Records.Requests do
  @moduledoc """
  Which of a main session's inputs are the operator's requests (F-430b; `docs/design.md`,
  "Records", "Which prompt is a request"). Reads only: `Intake`'s `UserPromptSubmit` rows and
  `Mailbox`'s rows, by their files, as `CodingAgentFramework.Interventions` does.

  A request has one of two sources, each read once by its own key:

  - **A prompt a person typed** (`prompt:<host>:<intake id>`): a `UserPromptSubmit` of a main
    session's whose prompt carries no mark of the framework's, neither `[delivery <uuid>]` (a row
    `Mailbox` handed) nor `[wake <uuid>]` (its wake line), and does not begin with
    `<task-notification>` (Claude Code's own turn, F-257).
  - **The operator's message** (`delivery:<uuid>`): a `Mailbox` row of kind `msg` from the
    operator to a main session, once `delivered`, whatever its transport: a row queued into a
    running turn opens no prompt, and a long one reaches the pane as a line naming its file.
    Its text is the row's own.

  A peer's message, a brief, a report, a notice or an answer is never a request.

      iex> alias CodingAgentFramework.Records.Requests
      iex> Requests.person?("Add dark mode.")
      true
      iex> Requests.person?("Review it. [delivery u1]")
      false
      iex> Requests.person?("[framework] a message is waiting for you. [wake u1]")
      false
      iex> Requests.person?("<task-notification>\\n<status>completed</status>")
      false
  """

  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Mailbox.Transport.{Typed, Waiter}
  alias CodingAgentFramework.Store

  # A prompt whose session no agent row names yet is waited for this long, then passed by, as
  # `Interventions` does.
  @settle 60_000
  @columns ~w(id from_agent to_agent text uuid status session_id kind delivered_at)a

  @typedoc """
  A request: its `source` key, the `agent` it was asked of, its session, its `text` and `at`
  (wall-clock ms).
  """
  @type t :: %{
          source: String.t(),
          agent: String.t(),
          session_id: String.t() | nil,
          text: String.t(),
          at: integer
        }

  @doc "Whether a prompt was typed by a person: it carries no mark of the framework's."
  @spec person?(term) :: boolean
  def person?(prompt) when is_binary(prompt) do
    not String.starts_with?(prompt, "<task-notification>") and Waiter.marks(prompt) == [] and
      Typed.wakes(prompt) == []
  end

  def person?(_prompt), do: false

  @doc """
  The requests past `places` (`%{intake: id, mailbox: id}`) that `open?` (a function of a source
  key) says are not filed yet, oldest first, and the places to read from next: past every row
  read, but never past an open request, a prompt whose session is not named yet, or a row of
  the operator's still on its way. `src` holds `intake` and `mailbox` (the files), `host`,
  `agent` (`fun(account, session_id) -> name | nil`) and `role` (`fun(name) -> "operator" |
  "main" | _`), and `now` the wall-clock ms.
  """
  @spec read(map, %{intake: integer, mailbox: integer}, (String.t() -> boolean), integer) ::
          {[t], %{intake: integer, mailbox: integer}}
  def read(src, places, open?, now) do
    {prompts, intake} = prompts(src, places.intake, open?, now)
    {rows, mailbox} = rows(src, places.mailbox, open?)
    {Enum.sort_by(prompts ++ rows, & &1.at), %{intake: intake, mailbox: mailbox}}
  end

  @doc "The newest row id of each source: where a reader with no place starts."
  @spec ends(map) :: %{intake: integer, mailbox: integer}
  def ends(src) do
    [[i]] =
      Store.query(src.intake, "SELECT MAX(id) FROM intake_events WHERE host = ?1", [src.host])

    [[m]] = Store.query(src.mailbox, "SELECT MAX(id) FROM messages", [])
    %{intake: i || 0, mailbox: m || 0}
  end

  @doc """
  Whether the turn of request `r` has ended: its session has a later `Stop` that is not held
  now, a later prompt, or its end. A turn cut while the framework was down posts no `Stop`, so
  the next prompt or end of its session is what shows it ended.
  """
  @spec ended?(map, t) :: boolean
  def ended?(src, %{session_id: sid, at: at}) when is_binary(sid) do
    sql =
      "SELECT 1 FROM intake_events WHERE host = ?1 AND session_id = ?2 AND written_at > ?3 " <>
        "AND event IN ('Stop', 'UserPromptSubmit', 'SessionEnd') " <>
        "AND (hold IS NULL OR hold NOT IN ('held', 'deciding')) LIMIT 1"

    Store.query(src.intake, sql, [src.host, sid, at]) != []
  end

  def ended?(_src, _r), do: false

  defp prompts(src, past, open?, now) do
    rows = IntakeTable.events(src.intake, src.host, "UserPromptSubmit", past)

    {found, stop} =
      Enum.reduce(rows, {[], nil}, fn row, {found, stop} ->
        agent = src.agent.(row.account, row.session_id)
        text = prompt(row.data)
        source = "prompt:#{src.host}:#{row.id}"

        cond do
          agent == nil and now - row.written_at < @settle ->
            {found, stop || row.id}

          agent != nil and src.role.(agent) == "main" and person?(text) and open?.(source) ->
            r = %{source: source, agent: agent, session_id: row.session_id, text: text}
            {[Map.put(r, :at, row.written_at) | found], stop || row.id}

          true ->
            {found, stop}
        end
      end)

    {Enum.reverse(found), place(rows, stop, past)}
  end

  defp rows(src, past, open?) do
    rows = Store.select(src.mailbox, "messages", @columns, "id > ?1 ORDER BY id", [past])

    {found, stop} =
      Enum.reduce(rows, {[], nil}, fn row, {found, stop} ->
        source = "delivery:#{row.uuid}"

        cond do
          row.kind != "msg" or src.role.(row.from_agent) != "operator" or
              src.role.(row.to_agent) != "main" ->
            {found, stop}

          row.status in ["queued", "sending"] ->
            {found, stop || row.id}

          row.status == "delivered" and open?.(source) ->
            r = %{source: source, agent: row.to_agent, session_id: row.session_id}
            r = Map.merge(r, %{text: row.text, at: row.delivered_at || 0})
            {[r | found], stop || row.id}

          true ->
            {found, stop}
        end
      end)

    {Enum.reverse(found), place(rows, stop, past)}
  end

  defp place(_rows, stop, _past) when is_integer(stop), do: stop - 1
  defp place([], nil, past), do: past
  defp place(rows, nil, _past), do: List.last(rows).id

  defp prompt(data) when is_binary(data) do
    case JSON.decode(data) do
      {:ok, %{"prompt" => p}} when is_binary(p) -> p
      _ -> nil
    end
  end

  defp prompt(_data), do: nil
end
