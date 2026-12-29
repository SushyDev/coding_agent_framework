defmodule CodingAgentFramework.Records.Requests do
  @moduledoc """
  Which of a main session's inputs are the operator's requests (F-430b; `docs/design.md`,
  "Records", "Which input is a request"). Reads only: `Intake`'s rows and `Mailbox`'s rows, by
  their files, as `CodingAgentFramework.Interventions` does.

  A request has one of two sources, each read once by its own key:

  - **A prompt a person typed** (`prompt:<host>:<intake id>`): a `UserPromptSubmit` of a main
    session's whose prompt carries no mark of the framework's, neither `[delivery <uuid>]` nor
    `[wake <uuid>]` naming a row `Mailbox` handed that agent (a wake's row with its `woke_at`),
    and holds text once every block Claude Code writes into a turn is removed
    (`CodingAgentFramework.Intake.Injected`: a task notification, a peer's message, a
    subagent's hand-back, a Stop hook's feedback). The request is that text.
  - **The operator's message** (`delivery:<uuid>`): a `Mailbox` row of kind `msg` from the
    operator to a main session, once `delivered`, whatever its transport: a row queued into a
    running turn opens no prompt, and a long one reaches the pane as a line naming its file.
    Its text is the row's own.

  A peer's message, a brief, a report, a notice or an answer is never a request.

      iex> alias CodingAgentFramework.Records.Requests
      iex> handed = fn _kind, uuid -> uuid == "u1" end
      iex> Requests.person?("Add dark mode.", handed)
      true
      iex> Requests.person?("Review it. [delivery u1]", handed)
      false
      iex> Requests.person?("[framework] a message is waiting for you. [wake u1]", handed)
      false
      iex> Requests.person?("A mark of no row of mine: [wake u2]", handed)
      true
      iex> Requests.person?("<task-notification>\\n<status>completed</status>\\n</task-notification>", handed)
      false
  """

  alias CodingAgentFramework.Mailbox.Transport.{Typed, Waiter}
  alias CodingAgentFramework.Intake.Injected
  alias CodingAgentFramework.Store

  # A prompt whose session no agent row names yet is waited for this long, then passed by, as
  # `Interventions` does.
  @settle 60_000
  # The most rows of each source one read takes: a read stays bounded however far behind it is,
  # and the next read goes on from its place.
  @batch 500
  @prompt_columns ~w(id account session_id data written_at)a
  @row_columns ~w(id from_agent to_agent text uuid status session_id kind woke_at delivered_at)a

  @typedoc """
  A request: its `source` key, the `agent` it was asked of, its account (a prompt's) and session, its `text` and `at`
  (wall-clock ms).
  """
  @type t :: %{
          source: String.t(),
          agent: String.t(),
          account: String.t() | nil,
          session_id: String.t() | nil,
          text: String.t(),
          at: integer
        }

  @doc "The most rows of each source one read takes."
  @spec batch() :: pos_integer
  def batch, do: @batch

  @doc """
  Whether a prompt was typed by a person: it carries no mark of the framework's, and some text
  is left once every block Claude Code writes into a turn is removed (`Intake.Injected`).
  `handed` is `fun(:delivery | :wake, uuid) -> boolean`: whether the mark names a row handed to
  the prompt's agent (for a wake, one whose wake line was typed).
  """
  @spec person?(term, (atom, String.t() -> boolean)) :: boolean
  def person?(prompt, handed) when is_binary(prompt) do
    Injected.typed(prompt) != "" and
      not Enum.any?(Waiter.marks(prompt), &handed.(:delivery, &1)) and
      not Enum.any?(Typed.wakes(prompt), &handed.(:wake, &1))
  end

  def person?(_prompt, _handed), do: false

  @doc """
  The requests in the next rows past `places` (`%{intake: id, mailbox: id}`), at most `batch/0`
  of each source, and the places to read from next: past every row read, but never past a
  prompt whose session is not named yet or a row of the operator's still on its way. `src`
  holds `intake` and `mailbox` (the files), `host`, `agent` (`fun(account, session_id) -> name
  | nil`) and `role` (`fun(name) -> "operator" | "main" | _`), and `now` the wall-clock ms. A
  request read again after a wait is the same source key.
  """
  @spec read(map, %{intake: integer, mailbox: integer}, integer) ::
          {[t], %{intake: integer, mailbox: integer}}
  def read(src, places, now) do
    {prompts, intake} = prompts(src, places.intake, now)
    {rows, mailbox} = rows(src, places.mailbox)
    {prompts ++ rows, %{intake: intake, mailbox: mailbox}}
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
  Whether the turn of request `r` has ended (`Records.tla`'s `rq = "ended"`): its session has,
  after it, a `Stop` that passed, a prompt of another turn, or its end. A `Stop` held, being
  decided, or answered with a block is not an end: the turn goes on. Nor is a prompt typed while
  the turn runs, which posts at once with that turn's `prompt_id`. The request's turn is that of
  its session's newest prompt by then. When either `prompt_id` is not known, the prompt ends
  nothing, and the session's next `Stop` or its end does. A turn cut while the framework was down
  posts no `Stop`, so the next turn's prompt or the end of its session is what shows it ended.
  """
  @spec ended?(map, map) :: boolean
  def ended?(src, %{session_id: sid, at: at} = r) when is_binary(sid) and is_integer(at) do
    {where, args} = session(src, r[:account], sid, [at])

    Store.query(src.intake, statement(:ended, where), args) != []
  end

  def ended?(_src, _r), do: false

  @doc """
  Whether a `Stop` of `account`'s session `sid` since `at` was blocked with `text` in its reason and the
  block went out: its row is being decided or answered with it. The `Stop` held now is neither.
  """
  @spec blocked?(map, String.t() | nil, String.t(), integer, String.t()) :: boolean
  def blocked?(src, account, sid, at, text) do
    {where, args} = session(src, account, sid, [at, text])

    Store.query(src.intake, statement(:blocked, where), args) != []
  end

  @doc "When the session's newest prompt was written: its turn's start, or nil."
  @spec turn_start(map, String.t() | nil, String.t()) :: integer | nil
  def turn_start(src, account, sid) do
    {where, args} = session(src, account, sid, [])

    [[at]] = Store.query(src.intake, statement(:turn_start, where), args)
    at
  end

  @doc """
  The statements `ended?/2`, `blocked?/5` and `turn_start/3` run on `intake_events`, by name and
  account (`nil`, or one named): what a test reads the plans of.
  """
  @spec statements() :: [{atom, String.t() | nil, String.t()}]
  def statements do
    for {name, more} <- [ended: [1], blocked: [1, "t"], turn_start: []],
        account <- [nil, "work"] do
      {where, _args} = session(%{host: "h"}, account, "s", more)
      {name, account, statement(name, where)}
    end
  end

  defp statement(:ended, where) do
    "SELECT 1 FROM intake_events WHERE #{where} AND written_at > ?3 " <>
      "AND (event = 'SessionEnd' OR (event = 'UserPromptSubmit' AND prompt_id <> " <>
      "(SELECT prompt_id FROM intake_events WHERE #{where} AND event = 'UserPromptSubmit' " <>
      "AND written_at <= ?3 ORDER BY written_at DESC, id DESC LIMIT 1)) OR (event = 'Stop' AND " <>
      "(hold IS NULL OR (hold IN ('answered', 'expired', 'passed', 'lost', 'unknown') AND " <>
      "instr(coalesce(decision, ''), '\"decision\":\"block\"') = 0)))) LIMIT 1"
  end

  defp statement(:blocked, where) do
    "SELECT 1 FROM intake_events WHERE #{where} AND event = 'Stop' " <>
      "AND coalesce(held_at, written_at) >= ?3 AND hold IN ('deciding', 'answered') " <>
      "AND instr(coalesce(decision, ''), ?4) > 0 LIMIT 1"
  end

  defp statement(:turn_start, where) do
    "SELECT MAX(written_at) FROM intake_events WHERE #{where} AND event = 'UserPromptSubmit'"
  end

  defp prompts(src, past, now) do
    where = "host = ?1 AND event = 'UserPromptSubmit' AND id > ?2 ORDER BY id LIMIT #{@batch}"
    rows = Store.select(src.intake, "intake_events", @prompt_columns, where, [src.host, past])

    {found, stop} =
      Enum.reduce(rows, {[], nil}, fn row, {found, stop} ->
        agent = src.agent.(row.account, row.session_id)
        text = prompt(row.data)

        cond do
          agent == nil and now - row.written_at < @settle ->
            {found, stop || row.id}

          agent != nil and src.role.(agent) == "main" and
              person?(text, &handed(src, agent, &1, &2)) ->
            # A request is filed from the person's text alone, not from a block mixed into it.
            r = %{
              source: "prompt:#{src.host}:#{row.id}",
              agent: agent,
              text: Injected.typed(text)
            }

            r = Map.merge(r, %{account: row.account, session_id: row.session_id})
            {[Map.put(r, :at, row.written_at) | found], stop}

          true ->
            {found, stop}
        end
      end)

    {Enum.reverse(found), place(rows, stop, past)}
  end

  defp rows(src, past) do
    where = "id > ?1 ORDER BY id LIMIT #{@batch}"
    rows = Store.select(src.mailbox, "messages", @row_columns, where, [past])

    {found, stop} =
      Enum.reduce(rows, {[], nil}, fn row, {found, stop} ->
        cond do
          row.kind != "msg" or src.role.(row.from_agent) != "operator" or
              src.role.(row.to_agent) != "main" ->
            {found, stop}

          row.status in ["queued", "sending"] ->
            {found, stop || row.id}

          row.status == "delivered" ->
            r = %{
              source: "delivery:#{row.uuid}",
              agent: row.to_agent,
              text: row.text,
              account: nil
            }

            {[Map.merge(r, %{session_id: row.session_id, at: row.delivered_at || 0}) | found],
             stop}

          true ->
            {found, stop}
        end
      end)

    {Enum.reverse(found), place(rows, stop, past)}
  end

  # Whether a mark in `agent`'s prompt names a row handed to it: for a wake, one whose wake
  # line was typed.
  defp handed(src, agent, kind, uuid) do
    case Store.select(src.mailbox, "messages", @row_columns, "uuid = ?1", [uuid]) do
      [%{to_agent: ^agent, woke_at: at}] when kind == :delivery or is_integer(at) -> true
      _ -> false
    end
  end

  # The session's rows: `?1` the host, `?2` the session, then `more`, and the account last when
  # it is known, so the read goes by the session's index.
  defp session(src, nil, sid, more), do: {"host = ?1 AND session_id = ?2", [src.host, sid | more]}

  defp session(src, account, sid, more) do
    n = length(more) + 3
    {"host = ?1 AND account = ?#{n} AND session_id = ?2", [src.host, sid | more] ++ [account]}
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
