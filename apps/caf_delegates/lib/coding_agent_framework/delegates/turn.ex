defmodule CodingAgentFramework.Delegates.Turn do
  @moduledoc """
  The pure part of `CodingAgentFramework.Delegates`: a start's checks, its session's name, and
  what a running delegate's `Stream` row says of its turn (`model/tla/Delegate.tla`'s
  `StopHandled` and `KillSeen`).

      iex> alias CodingAgentFramework.Delegates.Turn
      iex> Turn.name(%{name: "app"}, "unit/f-1.fix")
      "app-unit-f-1-fix"
      iex> row = %{brief_uuid: "b1", resume_uuid: nil}
      iex> Turn.next(row, %{gone: false, idle: true, messages: %{}, last_result: nil})
      :waiting
      iex> fold = %{gone: false, idle: true, last_result: nil,
      ...>   messages: %{"b1" => %{state: :delivered, result: %{text: "done"}}}}
      iex> Turn.next(row, fold)
      {:finished, %{text: "done", subtype: nil, is_error: nil, error: nil, began: nil}}
  """

  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Mailbox.Quoted
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Stream.Fold

  @keys [:branches, :cap]

  @doc """
  A resumed process's message when its brief went in before the kill: it takes no turn of its
  own (`docs/design.md`, "What `Delegates` holds").
  """
  @spec resumed() :: String.t()
  def resumed,
    do:
      "The framework resumed this session after its process was killed. Go on with your brief " <>
        "from where you stopped, and end with your report."

  @doc """
  Checks a start: the project is one `Delegates` was given, with its branch pattern (a
  `Regex`) and its cap (delegates of one parent at once); the branch matches the pattern.
  `Sessions` checks the rest of the project and that the branch is a plain ref name.
  """
  @spec check(map, String.t(), term) :: {:ok, map} | {:refused, term}
  def check(projects, project, branch) do
    with {:ok, p} <- Map.fetch(projects, project) |> or_refuse({:unknown_project, project}),
         true <- Enum.all?(@keys, &Map.has_key?(p, &1)) or {:refused, {:bad, :project}},
         true <- (is_integer(p.cap) and p.cap > 0) or {:refused, {:bad, :cap}},
         true <-
           (is_binary(branch) and Regex.match?(p.branches, branch)) or
             {:refused, {:bad, :branch}} do
      {:ok, p}
    end
  end

  defp or_refuse(:error, why), do: {:refused, why}
  defp or_refuse(ok, _why), do: ok

  @doc """
  A delegate's session name: its project and branch, each character other than a letter, a
  digit, `_` or `-` as `-`. A later start of the branch so finds its worktree.
  """
  @spec name(map, String.t()) :: String.t()
  def name(project, branch), do: project.name <> "-" <> String.replace(branch, ~r/[^\w-]/, "-")

  @doc """
  What a start of a branch does when its name has a row already (a start idempotent per branch,
  `Delegate.tla`'s `StartAgain`), from the name's latest row and its agent row:

  - `:new`: no delegate of it holds the name (no row, a refused start, or an agent that ended);
  - `:already`: its session is live, so the start answers that delegate and writes nothing;
  - `:again`: a row with no report whose process is gone does not count as running, so a new
    start goes on, and the old row is history, never resumed;
  - `{:refused, reason}` otherwise: `{:starting, name, deadline}` while a call of `Sessions` is
    under way, `deadline` the row's (wall-clock ms), by which it settles and the name is free
    to start again (F-593),
    `{:waiting, name}` while its start waits at a usage limit (F-196),
    `{:other_parent, name}` for another parent's delegate, and `{:delegate, %{name, status,
    session}}` for one neither live nor gone (a report on its way, a stop under way, a move).

      iex> alias CodingAgentFramework.Delegates.Turn
      iex> row = %{name: "app-unit-a", status: "running", report: "none"}
      iex> Turn.again(row, %{kind: "delegate", parent: "m", status: "running"}, "m")
      :already
      iex> Turn.again(row, %{kind: "delegate", parent: "m", status: "stopped"}, "m")
      :again
      iex> Turn.again(row, %{kind: "delegate", parent: "n", status: "running"}, "m")
      {:refused, {:other_parent, "app-unit-a"}}
  """
  @spec again(map | nil, map | nil, String.t()) ::
          :new | :already | :again | {:refused, term}
  def again(nil, _agent, _parent), do: :new
  def again(%{status: "refused"}, _agent, _parent), do: :new

  def again(row, agent, parent) do
    cond do
      row.status in Table.calling() ->
        {:refused, {:starting, row.name, row.deadline}}

      row.status == "waiting" ->
        {:refused, {:waiting, row.name}}

      agent == nil or Agents.ended?(agent) ->
        :new

      agent.parent != parent ->
        {:refused, {:other_parent, row.name}}

      Agents.running?(agent) and not Agents.moving?(agent) ->
        :already

      row.status == "running" and Agents.free?(agent) ->
        :again

      true ->
        {:refused, {:delegate, %{name: row.name, status: row.status, session: agent.status}}}
    end
  end

  @doc """
  The uuid of the message the current process's turn waits for: the brief's, or after a resume
  whose brief had gone in, the word to go on's (`resume_uuid`, whose text is `resumed/0`).

      iex> CodingAgentFramework.Delegates.Turn.uuid(%{brief_uuid: "b1", resume_uuid: nil})
      "b1"
  """
  @spec uuid(map) :: String.t()
  def uuid(%{resume_uuid: nil} = row), do: row.brief_uuid
  def uuid(row), do: row.resume_uuid

  @doc """
  What a running delegate's `Stream` row (`fold`) says, read by `Stream.Fold.outcome/2`:
  `{:finished, result}` once the turn's message is delivered and a `result` names it (an
  earlier turn's result, as a resume leaves it, names another uuid), with its `text`, `subtype`
  and `is_error`; `:exited` when its process is gone first; `:waiting` otherwise. The message
  itself is `Mailbox`'s row, which goes in, and again when found undelivered, by its own rule.

  `:limited` (F-186's new-1, `Limit.tla`'s `Report`): the result that names the message ended
  the turn at a usage limit (`api_error: "usage_limit_reached"`), so it is not the report and
  the turn is still open, whether the process lives or not (Claude Code exits at once, F-181);
  or the word to go on after it (`Delegates.go_on/5`'s) is not yet written to this process,
  while the stream's last result is that limit's. A delivered message with no result of its
  own is at the limit too when the stream's last result is a limit's that names no message:
  F-181 kept no record of whether that result names it. The limit's healer goes on at the
  reset.

  A result that came with a command of its turn still open is no report yet (F-943,
  `Delegate.tla`'s OpenNow): `{:open, chain}` (`Stream.Fold.chain/2`) until a turn closes the
  chain, then `{:finished, result}` with the chain's last reply and `outside`, the reply of the
  turn another message began that closed it, or nil. `{:cut, chain}` when its process is gone
  before that. A turn of the chain at a usage limit or with its login lost reads as the brief's.

  `{:logged_out, reason}` (F-570, `Login.tla`'s `Read` for a headless delegate): the result
  that names the message reads the account's login lost (`Stream.Fold.logged_out/1`: its
  turn's last assistant line carries `error: "authentication_failed"`, F-857; `reason`
  `:expired` or `:logged_out`). It is no report: the turn ends failed, and the account is
  marked.

      iex> alias CodingAgentFramework.Delegates.Turn
      iex> limit = %{text: "You've hit your limit", api_error: "usage_limit_reached"}
      iex> fold = %{gone: true, idle: true, last_result: limit,
      ...>   messages: %{"b1" => %{state: :delivered, result: limit}}}
      iex> Turn.next(%{brief_uuid: "b1", resume_uuid: nil}, fold)
      :limited
      iex> Turn.next(%{brief_uuid: "b1", resume_uuid: "w1"}, fold)
      :limited
      iex> lost = %{text: "Login expired · Please run /login", error: "authentication_failed"}
      iex> fold = %{fold | messages: %{"b1" => %{state: :delivered, result: lost}}}
      iex> Turn.next(%{brief_uuid: "b1", resume_uuid: nil}, fold)
      {:logged_out, :expired}
  """
  @spec next(map, map) ::
          {:finished, map}
          | {:open | :cut, map}
          | {:logged_out, :expired | :logged_out}
          | :limited
          | :exited
          | :waiting
  def next(row, fold) do
    uuid = uuid(row)

    case Fold.outcome(fold, uuid) do
      {:result, result} ->
        cond do
          Fold.limited?(fold.messages[uuid][:result]) -> :limited
          why = Fold.logged_out(result) -> {:logged_out, why}
          chain = Fold.chain(fold, uuid) -> chained(chain, fold)
          true -> {:finished, result}
        end

      outcome ->
        cond do
          at_limit?(outcome, fold.last_result) -> :limited
          fold.gone -> :exited
          true -> :waiting
        end
    end
  end

  @doc """
  A finished turn's result `r` read on with the ends of its runs, jobs and held waits (F-975,
  `Delegate.tla`'s RunJoins). `ends` are `Mailbox.notices/4`'s rows of them, oldest first. Answers
  `{state, untaken}`: `{:finished, result}` with the reply of the last turn that took an end, or
  `{:open, chain}` when such a turn left a command open; and the rows no ended turn has taken yet.

  All of it is read from the stored fold, so a restart loses no held result. An end that went into
  a running turn is taken only at that turn's end (StandsAfterTurns). An end that went into the
  turn of another's message gives that reply as `outside`, beside the last reply to the brief.

      iex> alias CodingAgentFramework.Delegates.Turn
      iex> done = %{state: :delivered, result: %{text: "Green.", user_message_uuids: ["e1"]}}
      iex> fold = %{messages: %{"e1" => done, "e2" => %{state: :delivered, result: nil}}}
      iex> row = %{brief_uuid: "b1", resume_uuid: nil}
      iex> [one, two] = for u <- ["e1", "e2"], do: %{status: "delivered", marks: [u], later: true}
      iex> {{:finished, %{text: "Green."}}, []} = Turn.ends(row, fold, %{text: "It runs."}, [one])
      iex> {{:finished, %{text: "Green."}}, [^two]} =
      ...>   Turn.ends(row, fold, %{text: "It runs."}, [one, two])
      iex> :ok
      :ok
  """
  @spec ends(map, map, map, [map]) :: {{:finished, map} | {:open, map}, [map]}
  def ends(row, fold, r, ends) do
    ours = [row.brief_uuid, row.resume_uuid | Enum.map(ends, &hd(&1.marks))]

    {state, untaken} =
      Enum.reduce(ends, {{:finished, r}, []}, fn row, {state, untaken} ->
        case took(fold, row) do
          :untaken -> {state, [row | untaken]}
          :before -> {state, untaken}
          {uuid, turn} -> {goes_on(state, turn, fold, uuid, ours), untaken}
        end
      end)

    {state, Enum.reverse(untaken)}
  end

  @doc """
  When the turn of a headless result ran, as `Transcripts.Fold.ran/2` says it of an interactive
  one: `began`, which tells the turn apart, and `over`, the ms after it. Both nil for a result
  that is an error, whose report never waits (F-1104), or whose start was not read.

      iex> alias CodingAgentFramework.Delegates.Turn
      iex> {Turn.ran(%{text: "Done.", began: 5}), Turn.ran(%{is_error: true, began: 5})}
      {%{began: 5, over: 6}, %{began: nil, over: nil}}
  """
  @spec ran(map) :: %{began: integer | nil, over: integer | nil}
  def ran(result) do
    failed? = result[:is_error] == true or result[:subtype] not in [nil, "success"]
    began = if not failed?, do: result[:began]
    %{began: began, over: began && began + 1}
  end

  # A row stored before the turn the report is read from is in no turn of its chain.
  defp took(_fold, %{status: status}) when status != "delivered", do: :untaken
  defp took(_fold, %{later: false}), do: :before

  defp took(fold, %{marks: marks}) do
    Enum.find_value(marks, :untaken, fn uuid ->
      with %{result: %{} = result} = m <- fold.messages[uuid],
           false <- Fold.limited?(result) or Fold.logged_out(result) != nil do
        case m[:chain] do
          nil -> {uuid, {:finished, result}}
          %{closed: false} = chain -> {uuid, {:open, chain}}
          chain -> {nil, chained(chain, fold)}
        end
      else
        _none -> nil
      end
    end)
  end

  defp goes_on({:open, _chain} = open, _turn, _fold, _uuid, _ours), do: open

  defp goes_on({:finished, before}, {:open, chain}, _fold, _uuid, _ours),
    do: {:open, if(chain.reply.text in [nil, ""], do: %{chain | reply: before}, else: chain)}

  defp goes_on({:finished, before}, {:finished, result}, fold, uuid, ours) do
    cond do
      result.text in [nil, ""] ->
        {:finished, before}

      Enum.any?(result[:user_message_uuids] || [], &(&1 not in ours)) ->
        outside = %{outside: result.text, outside_of: result.user_message_uuids}
        outside = Map.put(outside, :began, ran(result).began)
        {:finished, before |> Map.merge(outside) |> Map.put(:turn, nil)}

      true ->
        # The turn that closed a chain of its own is not looked for: its copy is known by its text.
        # The end itself may be a message that this turn answers, such as a held wait's (F-983).
        {:finished, Map.put(result, :turn, uuid && [uuid | Fold.same_turn(fold, uuid) || []])}
    end
  end

  # `outside_of`: the messages of the turn that `outside` answers, for `Mailbox.report/6` (F-1070).
  defp chained(%{closed: closed, outside: outside} = chain, _fold) when closed != false do
    of = %{outside: outside && outside.text, outside_of: outside && outside[:uuids]}
    began = ran(outside || chain.reply).began
    {:finished, chain.reply |> Map.merge(of) |> Map.put(:began, began)}
  end

  defp chained(chain, fold) do
    cond do
      Fold.limited?(fold.last_result) -> :limited
      why = Fold.logged_out(fold.last_result) -> {:logged_out, why}
      fold.gone -> {:cut, chain}
      true -> {:open, chain}
    end
  end

  defp at_limit?(:none, last), do: Fold.limited?(last)

  defp at_limit?(outcome, last) when outcome in [:delivered, :exited],
    do: Fold.limited?(last) and (last[:user_message_uuids] || []) == []

  defp at_limit?(_outcome, _last), do: false

  @doc """
  The uuid of the word to go on after a usage limit, from its key (`limit:<agent>:<until>`),
  so the word is stored once per limit (`Mailbox` takes one row per uuid): a version 5 shape
  of the key's SHA-1.

      iex> u = CodingAgentFramework.Delegates.Turn.word_uuid("limit:app-unit-a:1800000000")
      iex> {u == CodingAgentFramework.Delegates.Turn.word_uuid("limit:app-unit-a:1800000000"),
      ...>   String.length(u), String.at(u, 14)}
      {true, 36, "5"}
  """
  @spec word_uuid(String.t()) :: String.t()
  def word_uuid(key) do
    <<a::48, _::4, b::12, _::2, c::62, _::32>> = :crypto.hash(:sha, key)
    <<u::128>> = <<a::48, 5::4, b::12, 2::2, c::62>>
    hex = u |> Integer.to_string(16) |> String.pad_leading(32, "0") |> String.downcase()
    Enum.map_join([0..7, 8..11, 12..15, 16..19, 20..31], "-", &String.slice(hex, &1))
  end

  @doc """
  The text of a report. A turn that another message began may have closed the chain (F-943), and its reply may
  speak to that sender alone, so the chain's own last reply stands before it. Nil when there is no text.

      iex> alias CodingAgentFramework.Delegates.Turn
      iex> Turn.chain_reply(%{outside: nil, reply: "Green."})
      "Green."
      iex> Turn.chain_reply(%{outside: "Done.", reply: nil})
      "No reply to its brief.\\n\\nIts work then ended in a turn that another message began. That turn's reply:\\n\\nDone."
  """
  @spec chain_reply(%{outside: String.t() | nil, reply: String.t() | nil}) :: String.t() | nil
  def chain_reply(%{outside: nil, reply: reply}), do: reply

  def chain_reply(%{outside: outside, reply: reply}), do: Quoted.text(reply, outside)

  @doc """
  The open work `ids` of `Runs.Open`, as a parent reads them. A command is not here: it is named by what it
  runs, by the reads that know it.

      iex> CodingAgentFramework.Delegates.Turn.work_names(["run-7", "wait:12", "command:t1", "run-7"])
      ["run run-7", "wait 12"]
  """
  @spec work_names([String.t()]) :: [String.t()]
  def work_names(ids),
    do: for(id <- ids, not String.starts_with?(id, "command:"), uniq: true, do: work_name(id))

  @doc "The name of one piece of open work, by its id in `Runs.Open`."
  @spec work_name(String.t()) :: String.t()
  def work_name("command:" <> id), do: "command #{id}"
  def work_name("wait:" <> id), do: "wait #{id}"
  def work_name("call:" <> id), do: "call #{id}"
  def work_name("job:" <> id), do: "job #{id}"
  def work_name("run:" <> id), do: "run #{id}"
  def work_name(id), do: "run #{id}"

  @doc """
  The name of the work whose end a notice of this key tells, or nil. A rerun is no end.

      iex> alias CodingAgentFramework.Delegates.Turn
      iex> for key <- ["run:run-7:ended", "wait:box:12", "run:run-7:rerun", nil], do: Turn.end_name(key)
      ["run run-7", "wait 12", nil, nil]
  """
  @spec end_name(String.t() | nil) :: String.t() | nil
  def end_name(key) do
    case String.split(key || "", ":") do
      ["run", _ | _] = parts -> if List.last(parts) != "rerun", do: "run #{inner(parts)}"
      ["job", _ | _] = parts -> if List.last(parts) == "ended", do: "job #{inner(parts)}"
      ["wait", _host, id] -> "wait #{id}"
      # The outcome of a call that was told "later" (`MCP.Later.key/1`), or of one of an agent on a host.
      ["mcp-call", id] -> "call #{id}"
      _other -> nil
    end
  end

  defp inner(parts), do: parts |> Enum.slice(1..-2//1) |> Enum.join(":")
end
