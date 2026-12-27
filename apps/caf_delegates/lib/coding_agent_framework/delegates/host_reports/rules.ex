defmodule CodingAgentFramework.Delegates.HostReports.Rules do
  @moduledoc """
  What the parent of a delegate on another host is told (F-891, unit 7f), from the stored rows alone.
  `model/tla/HostReport.tla` has the rules, and the numbers here are its. Pure:
  `CodingAgentFramework.Delegates.HostReports` reads the rows and stores what these functions answer.

  A start keeps three things, `t:kept/0`: the last of its turns that was read, the turn that is its report, and
  whether a turn stopped before one. The first messages of a start are its brief and the word that its resume
  begins with (`word/1`).
  """

  alias CodingAgentFramework.Delegates.Turn

  @typedoc """
  `cursor` is the highest id in `host_turns` that was read for the start, `report` the id of the turn that is its
  report, `stopped` whether a turn stopped before that, and `told` how the parent was told that the start is over.
  """
  @type kept :: %{
          cursor: non_neg_integer,
          report: pos_integer | nil,
          stopped: boolean,
          told: String.t() | nil
        }

  @type step :: {:reply, String.t(), map} | {:notice, String.t(), String.t()}

  # The characters that a notice keeps of a brief, or of what a turn said.
  @named 200

  @doc "What a start keeps before anything of it was read."
  @spec none() :: kept
  def none, do: %{cursor: 0, report: nil, stopped: false, told: nil}

  @doc """
  The message that the one resume of start `id` begins with: the framework's own word, the same each time it is
  asked for. It holds nothing that a log may not. For the `first:` of `CodingAgentFramework.HostSeats.Moves`.
  """
  @spec word(pos_integer) :: %{String.t() => String.t()}
  def word(id), do: %{"uuid" => Turn.word_uuid("host-resume:#{id}"), "text" => Turn.resumed()}

  @doc """
  What one turn of the start `row` tells its parent, and what is kept then. `firsts` are the uuids of the
  start's first messages. The steps are:

    * `{:reply, key, turn}`: a reply to the message `key`. The first turn of a first message is the report, under
      the brief's key (rule 2). A later one goes under its own;
    * `{:notice, key, text}`: a turn that stopped is no report, and the parent is told why. The first turn after
      it that did not stop is the report, whichever message began it (rule 9).

  The turn of a later message is else its sender's alone (`CodingAgentFramework.Mailbox`).

      iex> alias CodingAgentFramework.Delegates.HostReports.Rules
      iex> row = %{id: 7, agent: "app-fix", host: "mac"}
      iex> turn = %{id: 3, turn_id: "t3", messages: ["b"], stopped: nil}
      iex> {[{:reply, "b", ^turn}], %{report: 3, cursor: 3} = kept} = Rules.turn(Rules.none(), row, ["b", "r"], turn)
      iex> later = %{turn | id: 4, messages: ["r"]}
      iex> {[{:reply, "r", ^later}], %{report: 3, cursor: 4}} = Rules.turn(kept, row, ["b", "r"], later)
      iex> {[], %{report: nil}} = Rules.turn(Rules.none(), row, ["b", "r"], %{turn | messages: ["m"]})
      iex> :ok
      :ok
  """
  @spec turn(kept, map, [String.t()], map) :: {[step], kept}
  def turn(kept, row, [brief | _] = firsts, turn) do
    own = Enum.find(firsts, &(&1 in turn.messages))
    first? = own != nil
    kept = %{kept | cursor: turn.id}

    cond do
      turn.stopped != nil and (first? or kept.report == nil) ->
        key = "host-stopped:#{row.id}:#{turn.turn_id}"
        {[{:notice, key, stopped(row, turn)}], %{kept | stopped: true}}

      turn.stopped != nil ->
        {[], kept}

      kept.report == nil and (first? or kept.stopped) ->
        {[{:reply, brief, turn}], %{kept | report: turn.id}}

      first? ->
        {[{:reply, own, turn}], kept}

      true ->
        {[], kept}
    end
  end

  # What the node read of the limit is in the turn's own text, with the time when there is one.
  defp stopped(row, %{stopped: why} = turn) do
    said = if turn.is_error, do: turn.error || turn.report
    said = if said, do: " It said: #{named(said)}", else: ""
    {what, over} = stop(why)

    "Delegate #{row.agent} on host #{row.host} has not reported: its turn stopped #{what}.#{said} " <>
      "Send it a message to go on, once #{over}. The next turn that it ends is its report."
  end

  defp stop("limit"), do: {"at a usage limit", "the limit is over"}
  defp stop("logged_out"), do: {"as its account is not logged in there", "it is logged in again"}
  defp stop(why), do: {"(#{why})", "that is over"}

  @doc """
  The text of a reply: the turn's own `reply`, with that of another message's turn that closed its chain, and the
  commands that were still open when it was told. A turn with no text is said to have none, since `Mailbox` takes no
  empty text.

      iex> alias CodingAgentFramework.Delegates.HostReports.Rules
      iex> Rules.text("It runs.", %{outside: nil, open: ["mix test"]})
      "It runs.\\n\\nStill open when this was told: mix test."
      iex> Rules.text(" ", %{outside: nil, open: []})
      "It ended its turn with no text."
  """
  @spec text(String.t(), map) :: String.t()
  def text(reply, %{outside: outside, open: open}) do
    reply = if String.trim(reply) != "", do: reply

    text =
      Turn.chain_reply(%{outside: outside, reply: reply}) || "It ended its turn with no text."

    if open == [],
      do: text,
      else: text <> "\n\nStill open when this was told: #{Enum.join(open, ", ")}."
  end

  @doc """
  The notice for a start that is over while the parent has no report (rules 4 to 8), or nil. `row` must be read
  before the turns were: a run's turns are stored before its end. `brief` is the text of the brief, which the
  notice names when no agent got it.

  Answers `{how, key, text}`. It is `certain` when the host told that the run is over, and `unsure` when a person
  said so or a turn was passed over. A turn may still come after either, and is given to the parent then.
  """
  @spec over(kept, map, String.t()) :: {String.t(), String.t(), String.t()} | nil
  def over(%{report: nil, told: nil}, row, brief) do
    if how = how(row) do
      text = "Delegate #{row.agent} on host #{row.host} has not reported: #{why(row)}. "
      {how, "host-over:#{row.id}", text <> brief(how, row, brief)}
    end
  end

  def over(_kept, _row, _brief), do: nil

  # A turn that was passed over may have been the report, also of a run that ended since.
  defp how(%{skipped: true}), do: "unsure"
  defp how(%{state: "given_up"}), do: "unsure"
  defp how(%{state: "over", lost: true}), do: "unsure"
  defp how(%{state: "over", reason: why}) when why in ~w(given_up removed word), do: "unsure"
  defp how(%{state: "over"}), do: "certain"
  defp how(_row), do: nil

  defp why(%{skipped: true}),
    do: "a person passed over a turn of it that could not be read, which may have been its report"

  defp why(%{state: "given_up"} = row), do: why(%{row | state: "over", reason: "given_up"})
  defp why(%{reason: "given_up"}), do: "a person gave it up there"
  defp why(%{reason: "removed"}), do: "a person removed that host"
  defp why(%{reason: "word"}), do: "a person said that it no longer runs there"
  defp why(%{reason: "tree_gone"}), do: "it can't go on, as its worktree there is gone"
  defp why(%{reason: "stopped"}), do: "it was stopped before that host was asked to run it"
  defp why(%{reason: "never_ran"}), do: "the setup of its worktree did not end, and no agent ran"
  defp why(%{reason: "gone"}), do: "its run ended and no report was told"

  defp why(%{reason: "ended"} = row),
    do:
      if(ran?(row),
        do: "its run was ended and no report was told",
        else: "it was ended before it ran"
      )

  defp why(%{reason: why} = row),
    do: "that host refused its #{if row.resumed, do: "resume", else: "start"}: #{why}"

  defp ran?(row), do: row.run_n != nil or row.resumed

  defp brief(how, row, brief) do
    cond do
      ran?(row) or row.skipped ->
        "A report that still comes is given to you."

      unread?(how, row) ->
        "No agent got its brief, which begins: " <> named(brief)

      true ->
        "It is not known whether an agent got its brief. A report that still comes is given to you."
    end
  end

  # A start that waited had no order out, so nothing of it was on its host.
  defp unread?("certain", _row), do: true
  defp unread?(_how, %{state: "over", reason: "given_up"}), do: true
  defp unread?(_how, row), do: row.reason == "removed" and not row.noted

  defp named(brief) do
    line = brief |> String.split() |> Enum.join(" ")
    if String.length(line) > @named, do: String.slice(line, 0, @named) <> "…", else: line
  end
end
