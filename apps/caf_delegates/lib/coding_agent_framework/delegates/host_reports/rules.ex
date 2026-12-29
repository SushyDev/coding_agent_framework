defmodule CodingAgentFramework.Delegates.HostReports.Rules do
  @moduledoc """
  What the parent of a delegate on another host is told (F-891, unit 7f), from the stored rows alone.
  `model/tla/HostReport.tla` has the rules, and the numbers here are its. Pure:
  `CodingAgentFramework.Delegates.HostReports` reads the rows and stores what these functions answer.

  A start keeps what `t:kept/0` says: the last of its turns that was read, the turn that is held as its report or
  was told as it, and whether a turn stopped before one. The first messages of a start are its brief and the word that its resume
  begins with (`word/1`).
  """

  alias CodingAgentFramework.Delegates.Turn
  alias CodingAgentFramework.HostSeats
  alias CodingAgentFramework.Sessions.Hosts

  @typedoc """
  `cursor` is the highest id in `host_turns` that was read for the start, `held` the id of the turn that is its
  report once nothing is due, `since` (ms) when its bound began, `report` the id of the turn that was told as it, `stopped` whether a turn stopped before that, and `told` how the parent was told that the start is over.
  """
  @type kept :: %{
          cursor: non_neg_integer,
          held: pos_integer | nil,
          since: integer | nil,
          report: pos_integer | nil,
          stopped: boolean,
          told: String.t() | nil
        }

  @type step :: {:reply, String.t(), map} | {:notice, String.t(), String.t()}

  # The characters that a notice keeps of a brief, or of what a turn said.
  @named 200

  @doc "What a start keeps before anything of it was read."
  @spec none() :: kept
  def none, do: %{cursor: 0, held: nil, since: nil, report: nil, stopped: false, told: nil}

  @doc """
  The message that the one resume of start `id` begins with: the framework's own word, the same each time it is
  asked for. It holds nothing that a log may not. For the `first:` of `CodingAgentFramework.HostSeats.Moves`.
  """
  @spec word(pos_integer) :: %{String.t() => String.t()}
  def word(id), do: %{"uuid" => Turn.word_uuid("host-resume:#{id}"), "text" => Turn.resumed()}

  @doc """
  What one turn of the start `row` tells its parent, and what is kept then. `firsts` are the uuids of the
  start's first messages, and `ends` those that carry the end of a piece of work.

  The first turn of a first message is held as the report (rule 2), and `held/6` says when it is told. While it is
  held, a turn of the resume's word that says something takes its place. The steps are:

    * `{:reply, key, turn}`: a reply to the message `key`. A turn of a first message that comes after the report was
      told goes under its own;
    * `{:notice, key, text}`: a turn that stopped is no report, and the parent is told why. The first turn after
      it that did not stop is the report, whichever message began it (rule 9).

  The turn of a later message is else its sender's alone (`CodingAgentFramework.Mailbox`).

      iex> alias CodingAgentFramework.Delegates.HostReports.Rules
      iex> row = %{id: 7, agent: "app-fix", host: "mac"}
      iex> turn = %{id: 3, turn_id: "t3", messages: ["b"], stopped: nil, report: "Done."}
      iex> {[], %{held: 3, cursor: 3} = kept} = Rules.turn(Rules.none(), row, ["b", "r"], [], turn)
      iex> told = %{kept | held: nil, report: 3}
      iex> later = %{turn | id: 4, messages: ["r"]}
      iex> {[{:reply, "r", ^later}], %{report: 3, cursor: 4}} = Rules.turn(told, row, ["b", "r"], [], later)
      iex> {[], %{held: nil}} = Rules.turn(Rules.none(), row, ["b", "r"], [], %{turn | messages: ["m"]})
      iex> :ok
      :ok
  """
  @spec turn(kept, map, [String.t()], [String.t()], map) :: {[step], kept}
  def turn(kept, row, firsts, ends, turn) do
    own = Enum.find(firsts, &(&1 in turn.messages))
    none? = kept.held == nil and kept.report == nil
    kept = %{kept | cursor: turn.id}

    cond do
      turn.stopped != nil and (own != nil or none? or Enum.any?(ends, &(&1 in turn.messages))) ->
        key = "host-stopped:#{row.id}:#{turn.turn_id}"
        {[{:notice, key, stopped(row, turn)}], %{kept | stopped: true, held: nil, since: nil}}

      turn.stopped != nil ->
        {[], kept}

      none? and (own != nil or kept.stopped) ->
        {[], %{kept | held: turn.id}}

      kept.held != nil and own != nil and String.trim(turn.report || "") != "" ->
        {[], %{kept | held: turn.id}}

      kept.held == nil and own != nil ->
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
  Whether the turn that is held can be told (`HostChain.tla`, rules 3 to 8). `turns` are all of the start's turns
  read so far, and `seen` is what is open:

    * `work`: the names of its open calls, runs, jobs and waits, and `running`, whether a run or a job is among them;
    * `ended`: when its last run ended, or nil;
    * `ends`: `Mailbox.notices/4`'s rows of the ends told to it;
    * `earlier`: the messages that went in before its resume was ordered.

  `at` has the time `now`, the `bound` in ms, and `all`: every stored turn was read. Answers `{step, kept}`, or
  `{:wait, kept}`. The reply is that of the last turn that took an end. What is still open is named in it.

  An end that went into the run before the resume is over once the turn of the resume's word is there: if that run
  died in the turn of that end, no other turn comes for it. An end that the resumed run took still holds.

  An end that was delivered while a turn of the start was passed over may have been in that turn, so it holds
  nothing up, and it is named.

      iex> alias CodingAgentFramework.Delegates.HostReports.Rules
      iex> turn = %{id: 3, turn_id: "t3", messages: ["b"], report: "It runs.", open: [], outside: nil, stopped: nil,
      ...>   mine: true, subtype: "success", is_error: false, error: nil, cut: false, size: nil}
      iex> row = %{state: "ordered", skipped: false}
      iex> kept = %{Rules.none() | cursor: 3, held: 3}
      iex> seen = %{work: ["run 7"], running: false, ended: nil, ends: [], earlier: []}
      iex> at = %{now: 50, bound: 100, all: true}
      iex> {:wait, %{since: 50} = kept} = Rules.held(kept, row, ["b", "r"], [turn], seen, at)
      iex> {{:reply, "b", %{open: ["run 7"]}}, %{report: 3, held: nil}} =
      ...>   Rules.held(kept, row, ["b", "r"], [turn], seen, %{at | now: 150})
      iex> {{:reply, "b", ^turn}, _} = Rules.held(kept, row, ["b", "r"], [turn], %{seen | work: []}, at)
      iex> :ok
      :ok
  """
  @spec held(kept, map, [String.t()], [map], map, map) :: {step | :wait, kept}
  def held(kept, row, [brief, word], turns, seen, at) do
    last? = at.all and row.state in ~w(over given_up)
    held = Enum.find(turns, &(&1.id == kept.held))
    # What an earlier turn of the chain took when it stopped was told with that stop.
    before = for t <- turns, t.stopped != nil, t.id < held.id, uuid <- t.messages, do: uuid

    ends =
      Enum.reject(seen.ends, fn m ->
        Enum.any?(m.marks, &(&1 in before)) or earlier?(m, held, turns, word, seen)
      end)

    # No mark comes after the last turn: the turns say which of the ends one took.
    ends = if last?, do: Enum.map(ends, &%{&1 | status: "delivered"}), else: ends

    %{"held" => %{result: own}} = Hosts.messages([%{held | mine: true, messages: ["held"]}])
    fold = %{messages: Hosts.messages(turns)}
    {state, untaken} = Turn.ends(%{brief_uuid: brief, resume_uuid: word}, fold, own, ends)
    {reply, open} = chain(state)
    turn = Enum.find(turns, held, &(&1.turn_id == reply.uuid))
    open = Enum.uniq(held.open ++ open)
    waits? = &(not (at.all and row.skipped) or &1.status != "delivered")
    due = seen.work ++ for(m <- untaken, waits?.(m), do: Turn.end_name(m.key))
    named = Enum.uniq(open ++ seen.work ++ Enum.map(untaken, &Turn.end_name(&1.key)))
    since = kept.since || at.now
    since = if seen.running, do: at.now, else: max(since, min(seen.ended || 0, at.now))

    if open != [] or due == [] or last? or (at.all and at.now - since >= at.bound) do
      turn = %{turn | open: named, outside: reply[:outside] || turn.outside}
      {{:reply, brief, turn}, %{kept | report: turn.id, held: nil, since: nil}}
    else
      {:wait, %{kept | since: since}}
    end
  end

  # A turn of the run before is older than that of the resume's word, and carries nothing on past it. While the
  # brief's turn is the one held, it still does.
  defp earlier?(m, held, turns, word, seen) do
    resumed = Enum.find(turns, &(word in &1.messages))
    took? = Enum.any?(turns, fn t -> Enum.any?(m.marks, &(&1 in t.messages)) end)

    resumed != nil and Enum.any?(m.marks, &(&1 in seen.earlier)) and
      (held.id >= resumed.id or not took?)
  end

  defp chain({:finished, reply}), do: {reply, []}
  defp chain({:open, chain}), do: {chain.reply, Map.values(chain.work)}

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
  Where an agent's commit on `host` is, for its parent, or nil when it never ran there. `where` is the answer of
  `CodingAgentFramework.HostSeats.Commits.newest/2`.

      iex> alias CodingAgentFramework.Delegates.HostReports.Rules
      iex> Rules.commit("box", {:here, %{commit: String.duplicate("a", 40), ref: "refs/caf/hosts/box/7/fix/1"}})
      "Its commit aaaaaaaaaaaa is on this host, at refs/caf/hosts/box/7/fix/1."
      iex> Rules.commit("box", {:there, nil})
      "Its commit is still on host box. `look` names it once it is fetched."
      iex> Rules.commit("box", {:there, ~s(["fetch","unknown","timeout"])})
      "Its commit is still on host box: the last try to get it failed (fetch, unknown). `look` names it once it is fetched."
      iex> Rules.commit("box", {:lost, %{before: nil, ref: "refs/caf/hosts/box/7/fix/1"}})
      "Host box does not have its commit."
      iex> Rules.commit("box", {:lost, %{before: String.duplicate("a", 40), ref: "refs/caf/hosts/box/7/fix/1"}})
      "Host box does not have its commit. An earlier one, aaaaaaaaaaaa, is on this host, at refs/caf/hosts/box/7/fix/1."
      iex> Rules.commit("box", nil)
      nil
  """
  @spec commit(String.t(), HostSeats.Commits.where() | nil) :: String.t() | nil
  def commit(_host, nil), do: nil

  def commit(_host, {:here, %{commit: commit, ref: ref}}),
    do: "Its commit #{at(commit)} is on this host, at #{ref}."

  def commit(host, {:there, stuck}),
    do: "Its commit is still on host #{host}#{failed(stuck)}. `look` names it once it is fetched."

  def commit(host, {:lost, %{before: nil}}), do: "Host #{host} does not have its commit."

  def commit(host, {:lost, %{before: before, ref: ref}}),
    do:
      "Host #{host} does not have its commit. An earlier one, #{at(before)}, is on this host, at #{ref}."

  defp at(commit), do: String.slice(commit, 0, 12)

  # The step and the kind alone: the rest is what a program printed.
  defp failed(stuck) do
    case JSON.decode(stuck || "") do
      {:ok, [step, kind | _]} when kind in ["refused", "unknown"] ->
        ": the last try to get it failed (#{step}, #{kind})"

      _ ->
        ""
    end
  end

  @doc """
  The notice that a finished agent does not end by itself, as `held` has held its end for `bound` ms
  (`HostSeats.Busy`). Its key names the command, so there is one for each. A lost login, and what the host does not
  say, are told once for each time that they begin.

      iex> alias CodingAgentFramework.Delegates.HostReports.Rules
      iex> row = %{id: 7, agent: "a", host: "mac"}
      iex> {:notice, "host-busy:7:t1", text} = Rules.stays(row, %{id: "t1", name: "mix test", since: 5}, 3_600_000)
      iex> text
      "Delegate a on host mac is finished and has not ended by itself for at least 60 minutes: its command `mix test` still runs there. `end` ends both."
      iex> {:notice, "host-busy:7:unsaid:5", text} = Rules.stays(row, %{id: :unsaid, name: nil, since: 5}, 3_600_000)
      iex> text
      "Delegate a on host mac is finished and has not ended by itself for at least 60 minutes, for a reason the host does not say. `end` ends it."
      iex> {:notice, "host-busy:7:login:5", text} = Rules.stays(row, %{id: :login, name: "login", since: 5}, 3_600_000)
      iex> text
      "Delegate a on host mac is finished and has not ended by itself for at least 60 minutes: its last turn found its account's login there lost. `end` ends it."
  """
  @spec stays(
          map,
          %{id: HostSeats.Busy.id(), name: String.t() | nil, since: integer},
          pos_integer
        ) ::
          {:notice, String.t(), String.t()}
  def stays(row, held, bound) do
    text =
      "Delegate #{row.agent} on host #{row.host} is finished and has not ended by itself for at least " <>
        "#{div(bound, 60_000)} minutes"

    case held do
      %{id: :login, since: since} ->
        why = ": its last turn found its account's login there lost. `end` ends it."
        {:notice, "host-busy:#{row.id}:login:#{since}", text <> why}

      %{id: :unsaid, since: since} ->
        why = ", for a reason the host does not say. `end` ends it."
        {:notice, "host-busy:#{row.id}:unsaid:#{since}", text <> why}

      %{id: id, name: name} ->
        why = ": its command `#{name || id}` still runs there. `end` ends both."
        {:notice, "host-busy:#{row.id}:#{id}", text <> why}
    end
  end

  @doc """
  The notice for a start that is over while the parent has no report (rules 4 to 8), or nil. `row` must be read
  before the turns were: a run's turns are stored before its end. `brief` is the text of the brief, which the
  notice names when no agent got it.

  Answers `{how, key, text}`. It is `certain` when the host told that the run is over, and `unsure` when a person
  said so or a turn was passed over. A turn may still come after either, and is given to the parent then.
  """
  @spec over(kept, map, String.t()) :: {String.t(), String.t(), String.t()} | nil
  def over(%{held: nil, report: nil, told: nil}, row, brief) do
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
