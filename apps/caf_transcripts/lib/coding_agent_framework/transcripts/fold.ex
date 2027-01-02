defmodule CodingAgentFramework.Transcripts.Fold do
  @moduledoc """
  The pure fold of one session's transcript, `<config>/projects/<project>/<session>.jsonl`, a
  line of JSON per entry (Claude Code 2.1.322; sources in `docs/build-notes/F-28.md`).

  It answers the session's last assistant reply, its user prompts with their ids, its
  subagents with their token counts, its own token usage, and the last usage limit a turn of it
  hit (`limit`, below). It is total: a line that is not
  JSON, not an object, of an unknown type or of an odd shape is kept as a problem, and the fold
  goes on.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> line = ~s({"type":"user","uuid":"u1","promptId":"p1","message":{"content":"hi"}})
      iex> {:ok, fold} = Fold.take(Fold.new(), line <> "\\n" <> ~s({"type":"user"))
      iex> {fold.offset, Enum.map(fold.prompts, & &1.prompt_id)}
      {71, ["p1"]}

  **A usage limit** (`docs/design.md`, "Usage limits"; measured on 2.1.322 in F-178 and
  F-181): a turn that hits one writes one assistant line with `isApiErrorMessage: true`,
  `apiError: "usage_limit_reached"` and the account's record in `quotaLimits` (or
  `apiErrorParams.rate_limit_info`). `limit` is the last such line: `record` (that map, as
  `CodingAgentFramework.Usage.Limit.parse/1` reads it), `uuid`, `at` (its `timestamp`),
  `offset`, and `followed`, true once a later line shows a turn ran after it (a prompt, or a
  reply that is not an API error). The line's text is never a reply.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> hit = ~s({"type":"assistant","uuid":"a1","timestamp":"2026-11-21T06:48:44.124Z",) <>
      ...>   ~s("isApiErrorMessage":true,"apiError":"usage_limit_reached",) <>
      ...>   ~s("quotaLimits":{"status":"rejected","resetsAt":1795254036},) <>
      ...>   ~s("message":{"id":"m1","stop_reason":"stop_sequence","content":[]}}\\n)
      iex> {:ok, fold} = Fold.take(Fold.new(), hit)
      iex> {fold.limit.record["resetsAt"], fold.limit.followed}
      {1795254036, false}
      iex> again = ~s({"type":"user","message":{"content":"again"}}\\n)
      iex> {:ok, fold} = Fold.take(Fold.new(), hit <> again)
      iex> fold.limit.followed
      true

  **An interrupt** (F-194): a turn a key ended (Esc, whoever pressed it, or the framework's own
  interrupt) writes a user line whose text is `[Request interrupted by user]`, or `[Request
  interrupted by user for tool use]` when a tool call was under way (both checked by name in
  the 2.1.322 binary). `interrupts` keeps each, oldest first: `uuid`, `at` (ms), `offset`,
  `tool_use`, and `turn_at`, the time of the prompt that opened the turn it ended (nil when
  the fold read none), so a reader can tell whether the framework interrupted that turn.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> go = ~s({"type":"user","timestamp":"2026-11-21T09:00:00.000Z","message":{"content":"go"}}\\n)
      iex> esc = ~s({"type":"user","uuid":"i1","timestamp":"2026-11-21T09:00:05.000Z",) <>
      ...>   ~s("message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}\\n)
      iex> {:ok, fold} = Fold.take(Fold.new(), go <> esc)
      iex> [%{uuid: "i1", tool_use: false, at: at, turn_at: turn_at}] = fold.interrupts
      iex> at - turn_at
      5000

  **Tool calls** (F-235): each `tool_use` block of an assistant entry starts a call and the
  user entry whose `tool_result` names its id ends it. `tools` keeps the session's own calls,
  newest first, each `%{id, name, started_at, ended_at, ms}` (ms of the entries' timestamps;
  `ended_at` and `ms` nil while it runs), at most 200 of them. A sidechain entry's calls are
  its subagent's, kept in `agent_tools` under its `agentId`, never the session's: at most
  200 per subagent and 50 subagents. `last_event_at` is the time of the session's last
  entry. On 2.1.322 the `tool_use` line is in the file when the tool starts, its timestamp a
  second or two before (F-235's measurement).

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> use = ~s({"type":"assistant","timestamp":"2026-11-21T09:00:00.000Z","message":) <>
      ...>   ~s({"id":"m1","content":[{"type":"tool_use","id":"tu-1","name":"Bash"}]}}\\n)
      iex> done = ~s({"type":"user","timestamp":"2026-11-21T09:00:02.500Z","message":) <>
      ...>   ~s({"content":[{"type":"tool_result","tool_use_id":"tu-1"}]}}\\n)
      iex> {:ok, fold} = Fold.take(Fold.new(), use)
      iex> hd(fold.tools).ended_at
      nil
      iex> {:ok, fold} = Fold.take(Fold.new(), use <> done)
      iex> {hd(fold.tools).name, hd(fold.tools).ms}
      {"Bash", 2500}

  **A subagent's own file** (F-237): 2.1.322 writes a subagent's entries to
  `<session id>/subagents/agent-<agent id>.jsonl`, not the main file. `take_file/3` folds it
  into the same fold, with its own offset and seam in `files` (by agent id, with its
  `tool_use_id` and `problem`), and `file_meta/3` reads its `agent-<agent id>.meta.json`, whose
  `toolUseId` gives the parent's call its `agent_id` while the subagent runs.

  **Open background commands** (F-443): `shells` keeps, by `tool_use_id`, each of the
  session's own `Bash` calls with `run_in_background: true` that has not ended: `id` (the task
  id its result names in `toolUseResult.backgroundTaskId`, nil until that result is read),
  `summary` (the call's `description`, else the command's first 80 characters), `command` (the
  whole command, nil past 4 KiB), `started_at` (ms) and `until`, the call's own `timeout` (ms)
  from `started_at`, else nil. A command's flags are not read here: which programs' flags count
  seconds is the embedding app's to say (`Tracker`'s `open_work:`). A foreground `Bash` call
  whose result names a task was moved to the background, at its timeout or by a person: it
  opens then, from its call, with no `until`, since its `timeout` bounded only the foreground
  wait. A command closes on the `<task-notification>` naming its task id (`<task-id>`) or its
  call (`<tool-use-id>`), on a `TaskStop` of that id whose result is not an error, or when its
  call's result names no task. A `TaskStop` of a subagent's `agent_id`, or of the `name` its
  `Agent` call gave, ends that subagent with status `stopped`; a later notification of it keeps
  that end. At most 50 are kept, and 50 `TaskStop` calls waiting for their result (`stops`).

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> use = ~s({"type":"assistant","timestamp":"2026-11-21T09:00:00.000Z","message":{"id":"m1",) <>
      ...>   ~s("content":[{"type":"tool_use","id":"tu-1","name":"Bash","input":) <>
      ...>   ~s({"command":"mix test","timeout":600000,"run_in_background":true}}]}}\\n)
      iex> res = ~s({"type":"user","toolUseResult":{"backgroundTaskId":"b1"},"message":) <>
      ...>   ~s({"content":[{"type":"tool_result","tool_use_id":"tu-1"}]}}\\n)
      iex> {:ok, fold} = Fold.take(Fold.new(), use <> res)
      iex> %{"tu-1" => %{id: "b1", started_at: at, until: until}} = fold.shells
      iex> until - at
      600000
      iex> done = ~s({"type":"user","message":{"content":) <>
      ...>   ~s("<task-notification><task-id>b1</task-id><status>completed</status>"}}\\n)
      iex> {:ok, fold} = Fold.take(Fold.new(), use <> res <> done)
      iex> fold.shells
      %{}

  **A refused call** (F-381): when Claude Code's permission check refuses a call, 2.1.322
  writes one user line whose only block is the call's `tool_result` with `is_error: true`, its
  `content` the text the agent reads, and the line's `toolDenialKind`: `permission-rule` (a
  `deny` rule, a mode that refuses such as don't ask, or a hook's deny) or `automode-blocked`,
  `automode-unavailable` or `automode-parsing-error` (the auto mode's classifier). `refusals`
  keeps each, newest first, at most 50: `id` (the call's `tool_use_id`), `agent` (a subagent's
  id, nil for the session's own), `tool_name`, `tool_input` (the call's input as JSON, cut at
  64 KiB on a character's boundary; nil when the fold did not read the call), `tool_input_cut`,
  `reason` (the content's text, at most 4,000 characters), `kind`, `at` (ms) and `uuid`. A
  person's "No" (`user-rejected`), an interrupt and a cancel are not refusals. The input of
  each call whose result is not yet read is kept in `inputs`, at most 50 calls.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> use = ~s({"type":"assistant","message":{"id":"m1","content":) <>
      ...>   ~s([{"type":"tool_use","id":"tu-1","name":"Bash","input":{"command":"rm x"}}]}}\\n)
      iex> no = ~s({"type":"user","toolDenialKind":"permission-rule","message":{"content":) <>
      ...>   ~s([{"type":"tool_result","tool_use_id":"tu-1","is_error":true,) <>
      ...>   ~s("content":"Denied."}]}}\\n)
      iex> {:ok, fold} = Fold.take(Fold.new(), use <> no)
      iex> [%{id: "tu-1", tool_input: input, reason: "Denied."}] = fold.refusals
      iex> {input, fold.inputs}
      {~s({"command":"rm x"}), %{}}

  **A bounded first read** (F-244): `take_from/2` folds a main file read from inside it, as
  `Transcripts` reads a long one the first time: from its first whole line, with `partial:
  true`. Such a fold does not know what was before that line: the session's first entries and
  prompts, its usage before it, and the calls and subagents started before it. A subagent whose
  meta names a call the fold does not hold still gets its row, from the meta (`file_meta/3`).
  A partial fold's `usage` counts from the cut and is never the session's total.

  **Turn costs** (F-487): `costs` folds each line of the session's own file and of each
  subagent's into the rows of `CodingAgentFramework.TurnCosts`
  (`CodingAgentFramework.TurnCosts.Fold`): one per API message, its usage the last line's, its
  chain and cause, and its tools' result sizes. `Transcripts` takes the rows read since its
  last save and writes them in the save's transaction; a fold as stored holds none.

  A fold an earlier build stored has other keys, so it is read again from the file's start
  (`Transcripts.Table.load_fold/1`), and its interrupts with it.

  The offset counts only whole lines: a partial last line waits for the next read. The fold
  keeps the last bytes before its offset (`seam`); a read resumes `byte_size(seam)` bytes before
  the offset, and when those bytes differ (the file shrank or was replaced), `take/2` answers
  `:rewritten` and the caller reads the file again from its start.
  """

  alias CodingAgentFramework.Intake.Injected
  alias CodingAgentFramework.TurnCosts.Fold, as: TurnFold
  alias CodingAgentFramework.Widget

  @seam 64
  @kept_problems 20
  @preview 500
  @kept_tools 200
  @kept_agents 50
  # A refused call (F-381): the kinds Claude Code's check gives one, and what the fold keeps.
  @refused ~w(permission-rule automode-blocked automode-unavailable automode-parsing-error)
  @kept_refusals 50

  @doc """
  The `toolDenialKind`s of a call that Claude Code's permission check refused, so it never ran. A
  line of any other kind does not say that: a person's reject is also written for a tool that ran.

      iex> "user-rejected" in CodingAgentFramework.Transcripts.Fold.refused_kinds()
      false
  """
  @spec refused_kinds() :: [String.t()]
  def refused_kinds, do: @refused

  @kept_inputs 50
  @input_bound 65_536
  @reason_bound 4_000
  # Open background commands and pending stops (F-443): at most this many of each are kept.
  @kept_shells 50
  @command_bound 4_096
  # A stored place (F-834): the subagents not yet ended it keeps, and the longest name of one.
  @kept_open_agents 50
  @kept_name 256
  # The marks of closed turns a place keeps, so a later quote of one names no delivery (F-865).
  @kept_seen 100
  # What a stored place holds, by number: raised with any change of its keys or of the folds in
  # it, nested ones too, or of which lines carry a mark, so a place an earlier build stored is
  # read again from its mark. 2 (F-858): marks in a hook's text and queued texts count, so a
  # place folded past one without them would leave its message unread. 3 (F-865): a place
  # keeps the closed turns' marks (`seen`), so a later turn that quotes one gets none. 4
  # (F-914): a compact summary begins no turn, so a place folded past one counted a turn too
  # many, and may have closed the turn it was in with no reply. So it is raised with any change
  # of which lines begin a turn as well. Not raised for
  # F-943, which moved where a chain may close: an old place names the turn that build took as the
  # report, and read again it would name an earlier one, and the report be told as a later turn.
  @place_version 5

  # Entry types Claude Code 2.1.322 writes (its table of types and how a resume treats each).
  # The fold reads the first five; the rest are known and skipped by name.
  @read ~w(user assistant attachment system summary)
  @skipped ~w(progress queue-operation api-request api-request-shape api-request-blob frame-link
              observer-ref continued-in resume-head-vouch file-history-snapshot file-history-delta
              attribution-snapshot custom-title ai-title tag relocated agent-name agent-color
              agent-setting mode permission-mode session-owner isolation-latch dev-mods atis-latch
              worktree-state bridge-session tools-used pr-link history-suppression ended-by-model
              cost-state last-prompt content-replacement memory-mode artifact-comment-monitor
              artifact-autoreact-ledger fork-context-ref repl-mode)
  @usage ~w(input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens)
  @tool_use "[Request interrupted by user for tool use]"
  @interrupts ["[Request interrupted by user]", @tool_use]

  @type t :: %{
          offset: non_neg_integer,
          seam: binary,
          entries: non_neg_integer,
          prompts: [map],
          last_reply: map | nil,
          ends_with_reply: boolean,
          message: map | nil,
          subagents: %{String.t() => map},
          usage: %{String.t() => non_neg_integer},
          limit: map | nil,
          interrupts: [map],
          tools: [map],
          agent_tools: %{String.t() => [map]},
          inputs: %{String.t() => map},
          refusals: [map],
          last_event_at: integer | nil,
          files: %{String.t() => map},
          partial: boolean,
          problems: [map],
          shells: %{String.t() => map},
          stops: %{String.t() => {String.t(), integer}},
          problem_count: non_neg_integer,
          costs: TurnFold.t()
        }

  @doc "A fold that has read nothing."
  @spec new() :: t
  def new do
    %{
      offset: 0,
      seam: "",
      entries: 0,
      prompts: [],
      last_reply: nil,
      ends_with_reply: false,
      message: nil,
      subagents: %{},
      usage: zero(),
      limit: nil,
      interrupts: [],
      tools: [],
      agent_tools: %{},
      inputs: %{},
      refusals: [],
      last_event_at: nil,
      files: %{},
      partial: false,
      problems: [],
      shells: %{},
      stops: %{},
      problem_count: 0,
      costs: TurnFold.new()
    }
  end

  @doc ~S"""
  The fold a home move leaves after it rewrote the fold's files (F-815, `HomeMove.tla`'s
  `NoTrustedShift`): every offset it keeps, the main file's and each subagent file's, is taken
  as rewritten by the next read, whatever the lengths of the old and new paths, and whether or
  not the bytes before it held a path. Its seam becomes one NUL byte, which no transcript holds
  (a transcript is JSON lines in UTF-8), so `take/2` answers `:rewritten` and the reader folds
  the file again. A place that read nothing keeps no offset and is left as it is. Running it
  twice gives the same fold.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> moved = Fold.moved(%{Fold.new() | offset: 3, seam: "{}\n"})
      iex> {moved.offset, Fold.take(moved, "{}\n{}\n"), Fold.moved(moved) == moved}
      {3, :rewritten, true}
  """
  @spec moved(t) :: t
  def moved(fold) do
    files = Map.new(fold.files, fn {agent, file} -> {agent, unseamed(file)} end)
    %{unseamed(fold) | files: files}
  end

  defp unseamed(%{offset: offset} = place) when is_integer(offset) and offset > 0,
    do: %{place | seam: <<0>>}

  defp unseamed(place), do: place

  @doc "The byte a read starts at: the seam's first byte, before the offset."
  @spec read_from(t) :: non_neg_integer
  def read_from(fold), do: fold.offset - byte_size(fold.seam)

  @doc """
  Folds `bytes`, the file read from `read_from/1`. Answers `{:ok, fold}`, or `:rewritten`
  when the bytes do not start with the seam: the file shrank or was replaced.
  """
  @spec take(t, binary) :: {:ok, t} | :rewritten
  def take(fold, bytes) do
    size = byte_size(fold.seam)

    case bytes do
      <<seam::binary-size(^size), rest::binary>> when seam == fold.seam ->
        {:ok, lines(fold, rest)}

      _ ->
        :rewritten
    end
  end

  @doc """
  Folds the first read of a main file when it starts at byte `at`, not at the file's start: a
  read bounded to the file's last bytes (`Transcripts`' `first_read:`). The first line, cut by
  the bound, is skipped, so the fold starts at a whole line and says `partial: true`; its seam
  is the cut line's last bytes, so the next read checks them as `take/2` does. At 0 it is
  `take/2` on a new fold, not partial. Bytes with no whole line leave it a fold that has read
  nothing.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> use = ~s({"type":"assistant","message":) <>
      ...>   ~s({"id":"m1","content":[{"type":"tool_use","id":"tu-2","name":"Read"}]}}\\n)
      iex> {:ok, fold} = Fold.take_from(900, ~s(ut-line"}\\n) <> use)
      iex> {fold.partial, fold.offset - 910 == byte_size(use), hd(fold.tools).id}
      {true, true, "tu-2"}
      iex> {:ok, fold} = Fold.take_from(0, use)
      iex> fold.partial
      false
  """
  @spec take_from(non_neg_integer, binary) :: {:ok, t}
  def take_from(0, bytes), do: take(new(), bytes)

  def take_from(at, bytes) do
    case :binary.split(bytes, "\n") do
      [_no_whole_line] ->
        {:ok, new()}

      [cut, rest] ->
        read = cut <> "\n"
        seam = binary_part(read, byte_size(read), -min(byte_size(read), @seam))
        # The turns this read finds are partial: what came before the cut is not counted.
        fold = %{new() | offset: at + byte_size(read), seam: seam, partial: true}
        fold = lines(%{fold | costs: TurnFold.cut(fold.costs, nil)}, rest)
        {:ok, %{fold | costs: TurnFold.uncut(fold.costs, nil)}}
    end
  end

  @doc """
  Whether a prompt in `bytes` (whole lines of a transcript) holds both `mark` and `text`: a
  user entry's text, or a queued prompt's. A partial last line is not read.

      iex> line = ~s({"type":"user","message":{"content":"[r-7] done"}}\\n)
      iex> CodingAgentFramework.Transcripts.Fold.contains?(line, "[r-7]", "done")
      true
  """
  @spec contains?(binary, String.t(), String.t()) :: boolean
  def contains?(bytes, mark, text) do
    bytes
    |> String.split("\n")
    |> Enum.drop(-1)
    |> Enum.any?(fn line ->
      case JSON.decode(line) do
        {:ok, e} when is_map(e) -> Enum.any?(texts(e), &(&1 =~ mark and &1 =~ text))
        _ -> false
      end
    end)
  end

  @doc """
  The reply to the first prompt holding `mark`, in `bytes` (whole lines of a transcript): an
  interactive delegate's report, the reply to its brief (F-137). Answers `:absent` while no
  prompt holds `mark`, else
  `{:ok, %{reply, closed, ended, open, at, progress, outside, outside_of}}`.

  The report is the reply of the first turn of its chain that ended with no background work
  open (F-543). The chain is the turn `mark` began, then each turn a `<task-notification>`
  began: a turn that ended while a background command or subagent of it still ran is not the
  agent's answer, since that work's end wakes it. Another turn (a person's prompt, a waiter's
  message) is not in the chain, and the chain goes on after it. A turn the waiter's text began
  is that row's, though its first line holds a `<task-notification>`: that line also holds a
  `[delivery <uuid>]` mark (F-627). A row queued into a turn of the chain leaves the turn in it,
  so its reply can still be the report. Work is open at a turn's end when the fold holds it in
  `shells`, or a subagent in state `:background`.

  - `reply`: the last reply that ended a message of the chain's current turn (`stop_reason`
    `end_turn`), or nil;
  - `closed`: whether a later user entry began another turn after it: a prompt, or a
    notification that starts a turn;
  - `ended`: whether Claude Code's turn-end line (`turn_duration`) follows that reply (F-269);
  - `open`: the work still open at that turn's end (each a summary), `[]` when none. A turn
    that ended with work open is never the report;
  - `at`: the index of the report's turn among the turns from `mark` (`turns/2`'s), or nil
    while the chain is open;
  - `progress`: the chain's turns that ended with work open, oldest first, each `%{uuid,
    text}` of its last reply: progress, never a report;
  - `outside`: the last reply of a turn outside the chain that closes it, or nil. The work the
    chain left open ended in that turn, by its notification queued into it (F-622), so no turn
    of the chain wakes for it, and that turn's end is the chain's (F-943). `reply` is then the
    chain's own last reply. A turn with no text that closes the chain has its last one too;
  - `outside_of`: the delivery marks in that turn's lines, so `Mailbox` knows which messages'
    replies `outside` is (F-1070), or nil with no `outside`;
  - `due`: of `ends`, those whose mark no line had (F-960), `[]` with none;
  - `uuid`: the last reply's line uuid in the turn read last, which is the report's turn once
    `at` is set.

  `ends` are the notices of runs, jobs and waits that ended, each the list of uuids whose mark a
  line may carry it by. The chain stays open until each is in a turn. A turn that such a notice
  begins is the chain's. One that goes into another message's turn is absorbed there, as a
  background command's end is.

  A text queued into the running turn (a waiter's `queued_command` attachment) joins it, as
  Claude Code takes it there. So does a compaction's summary (`isCompactSummary`), a user line
  Claude Code writes in the middle of a turn, which goes on after it (F-914).

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> brief = ~s({"type":"user","message":{"content":"Review it. [delivery b-1]"}}\\n)
      iex> reply = ~s({"type":"assistant","message":{"id":"m1","stop_reason":"end_turn",) <>
      ...>   ~s("content":[{"type":"text","text":"Done."}]}}\\n)
      iex> {:ok, turn} = Fold.reply_to(brief <> reply, "[delivery b-1]")
      iex> Map.take(turn, [:reply, :closed, :ended, :open])
      %{reply: "Done.", closed: false, ended: false, open: []}
      iex> done = ~s({"type":"system","subtype":"turn_duration","durationMs":900}\\n)
      iex> {:ok, turn} = Fold.reply_to(brief <> reply <> done, "[delivery b-1]")
      iex> {turn.ended, turn.at}
      {true, 0}
      iex> later = ~s({"type":"user","message":{"content":"And now?"}}\\n)
      iex> {:ok, turn} = Fold.reply_to(brief <> reply <> later, "[delivery b-1]")
      iex> {turn.reply, turn.closed, turn.at}
      {"Done.", true, 0}
      iex> Fold.reply_to(reply, "[delivery b-1]")
      :absent
  """
  @spec reply_to(binary, String.t(), [[String.t()]]) ::
          :absent
          | {:ok,
             %{
               reply: String.t() | nil,
               closed: boolean,
               ended: boolean,
               open: [String.t()],
               at: non_neg_integer | nil,
               progress: [%{uuid: String.t() | nil, text: String.t()}],
               outside: String.t() | nil,
               outside_of: [String.t()] | nil,
               due: [[String.t()]],
               uuid: String.t() | nil
             }}
  def reply_to(bytes, mark, ends \\ []) do
    lines = bytes |> String.split("\n") |> Enum.drop(-1)

    case Enum.split_while(lines, &(not marked?(&1, mark))) do
      {_, []} ->
        :absent

      {_, [first | rest]} ->
        chain = %{
          fold: line(new(), first),
          i: 0,
          in: true,
          ended: false,
          last: nil,
          done: nil,
          progress: [],
          due: ends -- taken(ends, first)
        }

        chain =
          Enum.reduce_while(rest, chain, fn l, c ->
            if opens?(l) do
              c = turn_over(c, true)

              if c.done,
                do: {:halt, c},
                else: {:cont, Map.put(next_turn(c, l), :of, line_marks(l))}
            else
              due = c.due -- taken(c.due, l)
              c = %{c | fold: line(c.fold, l), ended: turn_end(l, c.ended), due: due}
              {:cont, Map.update(c, :of, line_marks(l), &(&1 ++ line_marks(l)))}
            end
          end)

        chain = if chain.done, do: chain, else: turn_over(chain, false)
        reply = chain.fold.last_reply
        {:ok, Map.merge(chain_answer(chain), %{due: chain.due, uuid: reply && reply.uuid})}
    end
  end

  # The chain's current turn ended: by a later turn (`closed`), or read at the end of the bytes.
  # A turn of the chain with no work open is the report's; one with work open is progress. A turn
  # outside it goes by only while work is open at its end: with none, that work ended in it, for
  # a turn of the chain would have closed it (F-943, `Delegate.tla`'s AbsorbedReports).
  defp turn_over(%{in: false} = c, closed) do
    open = open_work(c.fold)
    text = c.fold.last_reply && c.fold.last_reply.text

    turn = %{
      reply: said(c, nil),
      outside: text,
      outside_of: text && Map.get(c, :of),
      closed: closed,
      ended: c.ended,
      open: [],
      at: nil
    }

    cond do
      # A stored place keeps no `last`: it answers only where the chain ended.
      open != [] or due?(c) -> %{c | last: c.last && %{c.last | open: open}}
      closed or c.ended -> %{c | done: %{turn | at: c.i}}
      true -> %{c | last: turn}
    end
  end

  defp turn_over(c, closed) do
    reply = c.fold.last_reply
    text = reply && reply.text
    open = open_work(c.fold)
    said = said(c, text)
    ended = c.ended and said != nil
    turn = %{reply: said, outside: nil, outside_of: nil, closed: closed, ended: ended}
    turn = Map.merge(turn, %{open: open, at: nil})

    cond do
      not (closed or ended) ->
        %{c | last: %{turn | reply: text}}

      open == [] and not due?(c) ->
        %{c | done: %{turn | at: c.i}}

      true ->
        progress = if text, do: c.progress ++ [%{uuid: reply.uuid, text: text}], else: c.progress
        %{c | progress: progress, last: turn}
    end
  end

  # The turn's text, or with none the chain's last before it.
  defp said(c, nil), do: with(%{text: text} <- List.last(c.progress), do: text)
  defp said(_c, text), do: text

  # A later turn: in the chain when a background task's notification began it. The fold goes on,
  # so the work it holds stays open across turns; each turn has a reply of its own.
  #
  # F-627 (`Delegate.tla`'s MessageReplyNotReport): the waiter's text begins with a notification
  # too, and holds a row's mark in the same line; that turn answers the row and is never the
  # report. A row queued into a turn the agent's own work began is not its first line, so that
  # turn stays the chain's (OwnTurnReports): a delegate's report turn often takes a message.
  defp next_turn(c, l) do
    fold = line(%{c.fold | last_reply: nil}, l)
    texts = line_texts(l)
    own = Enum.any?(texts, &notification/1) and not Enum.any?(texts, &delivery?/1)
    # Only a reading for the report has `due`: a stored place (`place/1`) keeps none.
    due = Map.get(c, :due, [])
    ends = taken(due, l)
    c = if due == [], do: c, else: %{c | due: due -- ends}
    %{c | fold: fold, i: c.i + 1, in: own or only_ends?(texts, ends), ended: false}
  end

  defp due?(c), do: Map.get(c, :due, []) != []

  # The ends whose notice this line carries.
  defp taken([], _line), do: []
  defp taken(ends, line), do: carried(ends, line_marks(line))

  defp carried(ends, marks), do: Enum.filter(ends, &Enum.any?(&1, fn uuid -> uuid in marks end))

  # A turn that holds another message too is that message's.
  defp only_ends?(_texts, []), do: false

  defp only_ends?(texts, ends),
    do: Enum.all?(Enum.flat_map(texts, &marks/1), &(&1 in List.flatten(ends)))

  # A framework row's mark, read as `Transport.Waiter.marks/1` reads it for `turns/2`.
  defp delivery?(text) when is_binary(text), do: marks(text) != []
  defp delivery?(_), do: false

  defp line_marks(line), do: line |> line_texts() |> Enum.flat_map(&marks/1)

  # Its last turn is over already: closing it here too would name its progress twice.
  defp chain_answer(c), do: Map.put(c.done || c.last, :progress, c.progress)

  # The background work a fold holds open: its commands and its subagents in the background. A
  # closed turn of a reading (`reading/2`) holds the names alone.
  defp open_work(%{open: open}), do: open

  defp open_work(fold) do
    shells = for {_, sh} <- fold.shells, do: sh.summary || "a background command"

    agents =
      for {_, a} <- fold.subagents,
          a.state == :background,
          do: a.description || a.type || "a background subagent"

    shells ++ agents
  end

  # Claude Code ends a turn's lines with its own `system` line `turn_duration`, after the reply
  # and the Stop hooks' `stop_hook_summary` (2.1.322, F-269). A later assistant line of the same
  # turn means it went on, so only a turn-end line after the last one counts.
  defp turn_end(line, ended), do: ended?(JSON.decode(line), ended)

  defp ended?(entry, ended) do
    case entry do
      {:ok, %{"isSidechain" => true}} -> ended
      {:ok, %{"type" => "system", "subtype" => "turn_duration"}} -> true
      {:ok, %{"type" => "assistant"}} -> false
      _ -> ended
    end
  end

  @doc """
  The turns of an interactive delegate from the turn that `bytes` (whole lines of a transcript,
  from that turn's first line) begins, that one first (F-155, F-257). Each is `%{marks, own,
  uuid, text, closed}`:

  - `marks`: the delivery uuids `marks` finds in the turn's user lines and its queued texts (a
    waiter's `queued_command` attachment), oldest first: the framework's rows that went into
    the turn, which its reply answers. A mark is the first line's that carries it, a rider's
    too: a later line that carries it again quotes it, and gives it to no turn (F-865);
  - `own`: a turn a background command of its own began, its first entry a
    `<task-notification>`, with no mark in it, a quoted one included. A person's prompt begins a turn that is not its
    own, and a turn a row went into is that row's;
  - `uuid` and `text`: its last reply's line uuid (an own turn's key) and text, or nil for none;
  - `closed`: whether a later turn began; a turn not closed may still be running;
  - `began` and `over`: when it began and when the next one did, by the timestamps of their first
    lines, in wall-clock ms. Nil for a line with none, and `over` for the last turn (F-1104).
    `turns/1` and `fold_place/4` answer `began` nil too for a turn with an API error in it, whose
    reply is never one that may wait.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> brief = ~s({"type":"user","message":{"content":"Look. [delivery b-1]"}}\\n)
      iex> wake = ~s({"type":"user","message":{"content":"<task-notification>done"}}\\n)
      iex> queued = ~s({"type":"attachment","attachment":{"type":"queued_command",) <>
      ...>   ~s("prompt":"Green? [delivery m-1]"}}\\n)
      iex> reply = ~s({"type":"assistant","uuid":"r-1","message":{"id":"m1",) <>
      ...>   ~s("stop_reason":"end_turn","content":[{"type":"text","text":"It passed."}]}}\\n)
      iex> marks = &Regex.scan(~r/\\[delivery ([^\\]]+)\\]/, &1, capture: :all_but_first)
      iex> marks = &List.flatten(marks.(&1))
      iex> [_report, own] = Fold.turns(brief <> reply <> wake <> reply, marks)
      iex> own
      %{marks: [], own: true, uuid: "r-1", text: "It passed.", closed: false, began: nil, over: nil}
      iex> [_report, answer] = Fold.turns(brief <> reply <> wake <> queued <> reply, marks)
      iex> {answer.marks, answer.own}
      {["m-1"], false}
  """
  @spec turns(binary, (String.t() -> [String.t()])) :: [
          %{
            marks: [String.t()],
            own: boolean,
            uuid: String.t() | nil,
            text: String.t() | nil,
            closed: boolean,
            began: integer | nil,
            over: integer | nil
          }
        ]
  def turns(bytes, marks) do
    turns =
      bytes
      |> String.split("\n")
      |> Enum.drop(-1)
      |> Enum.reduce([], fn l, turns ->
        cond do
          opens?(l) or turns == [] -> [[l] | turns]
          true -> [[l | hd(turns)] | tl(turns)]
        end
      end)
      |> Enum.map(&Enum.reverse/1)
      |> Enum.reverse()

    count = length(turns)
    began = Enum.map(turns, &began(hd(&1)))

    # A mark is the first line's that carries it (F-865): a later line carrying it again quotes
    # it, and gives it to no other turn. A turn whose lines carry a mark is never its own.
    {turns, _seen} =
      turns
      |> Enum.with_index()
      |> Enum.map_reduce(MapSet.new(), fn {[first | _] = turn, i}, seen ->
        carried = turn |> Enum.flat_map(&line_texts/1) |> Enum.flat_map(marks) |> Enum.uniq()
        reply = Enum.reduce(turn, new(), &line(&2, &1)).last_reply

        {%{
           marks: Enum.reject(carried, &MapSet.member?(seen, &1)),
           own: carried == [] and Enum.any?(line_texts(first), &notification/1),
           uuid: reply && reply.uuid,
           text: reply && reply.text,
           closed: i < count - 1,
           began: Enum.at(began, i),
           over: Enum.at(began, i + 1)
         }, Enum.into(carried, seen)}
      end)

    turns
  end

  @doc """
  A reading of the turns from the line `mark` is in, for a transcript that grows (F-1096): it
  starts at byte `from`, and `read_on/2` folds only the whole lines written since. `reply/2` and
  `turns/1` answer from it what `reply_to/3` and `turns/2` answer over the whole text.

    * `to` and `seam`: the byte the reading came to, and the last bytes before it, at most
      #{@seam}. Bytes with another seam before them are of another file, and go in no reading;
    * `at`: the byte of the mark's line, nil until it is found;
    * the turn open there, and of each closed turn what the answers need: its marks, the work
      open at its end, and its last reply.

  It holds the last reply's text of every turn, as `turns/2`'s answer does, the calls that wait
  for their results and the commands open in the background, at most #{@kept_inputs} and
  #{@kept_shells}, and a small entry for each subagent. It refers to none of the bytes it read.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> brief = ~s({"type":"user","message":{"content":"Look. [delivery b-1]"}}\\n)
      iex> reply = ~s({"type":"assistant","uuid":"r-1","message":{"id":"m1",) <>
      ...>   ~s("stop_reason":"end_turn","content":[{"type":"text","text":"Done."}]}}\\n)
      iex> reading = Fold.read_on(Fold.reading("[delivery b-1]"), brief)
      iex> {:ok, %{reply: nil}} = Fold.reply(reading)
      iex> reading = Fold.read_on(reading, reply)
      iex> {:ok, %{reply: "Done.", closed: false}} = Fold.reply(reading)
      iex> [%{marks: ["b-1"], uuid: "r-1", closed: false}] = Fold.turns(reading)
      iex> reading.to == byte_size(brief <> reply)
      true
  """
  @spec reading(String.t(), non_neg_integer) :: map
  def reading(mark, from \\ 0),
    do: %{mark: mark, to: from, seam: "", at: nil, fold: light(new()), turn: nil, closed: []}

  @doc """
  Folds `bytes`, the transcript from the reading's `to`, into it, in one pass that reads each line
  once. A last line with no newline yet is not taken: the next read starts at it.
  """
  @spec read_on(map, binary) :: map
  def read_on(reading, bytes) do
    next = read_lines(reading, bytes)
    taken = next.to - reading.to
    last = reading.seam <> binary_part(bytes, taken, -min(taken, @seam))
    seam = binary_part(last, byte_size(last), -min(byte_size(last), @seam))
    turn = next.turn && %{next.turn | fold: light(next.turn.fold)}
    Map.merge(next, own_bytes(%{seam: seam, fold: light(next.fold), turn: turn}))
  end

  defp read_lines(r, bytes) do
    case :binary.split(bytes, "\n") do
      [_partial] ->
        r

      [line, rest] ->
        next = read_line(r, JSON.decode(line))
        read_lines(%{next | to: r.to + byte_size(line) + 1}, rest)
    end
  end

  defp read_line(%{turn: nil} = r, e),
    do: if(carries?(e, r.mark), do: begin(%{r | at: r.to}, e), else: r)

  defp read_line(r, e),
    do:
      if(begins?(e),
        do: begin(%{r | closed: [closed(r, at(e)) | r.closed]}, e),
        else: in_turn(r, e)
      )

  # Each turn has a reply of its own. `fold` goes on over all turns, as `reply_to/3`'s does, for the
  # work they leave open; the turn's own begins anew, as `turns/2`'s does.
  defp begin(r, e) do
    texts = entry_texts(e)
    first = Enum.flat_map(texts, &marks/1)
    notice = Enum.any?(texts, &notification/1)
    turn = %{first: first, notice: notice, marks: [], ended: false, fold: light(new())}
    turn = Map.put(turn, :began, at(e))
    in_turn(Map.merge(r, %{turn: turn, fold: %{r.fold | last_reply: nil}}), e)
  end

  defp in_turn(%{turn: t} = r, e) do
    marks = e |> entry_texts() |> Enum.flat_map(&marks/1)
    t = %{t | marks: t.marks ++ marks, ended: ended?(e, t.ended), fold: spoken(t.fold, e, r.to)}
    t = if api_error?(e), do: %{t | began: nil}, else: t
    %{r | turn: t, fold: entry(r.fold, e, r.to, nil)}
  end

  defp api_error?(e), do: match?({:ok, %{"isApiErrorMessage" => true}}, e)

  # Of a turn's own fold only its last reply is asked, which an assistant line's texts give.
  defp spoken(fold, {:ok, %{"type" => "assistant", "message" => %{"content" => c}} = e}, at)
       when is_list(c) do
    texts = Enum.filter(c, &match?(%{"type" => "text"}, &1))
    entry(fold, {:ok, put_in(e["message"]["content"], texts)}, at, nil)
  end

  defp spoken(fold, _e, _at), do: fold

  defp closed(%{turn: t, fold: fold}, over) do
    turn = t |> Map.take([:first, :notice, :marks, :ended, :began]) |> Map.put(:over, over)
    own_bytes(Map.merge(turn, %{open: open_work(fold), last: said(fold), own: said(t.fold)}))
  end

  defp said(%{last_reply: reply}), do: reply && Map.take(reply, [:uuid, :text])

  # What the lines to come and the answers need of a fold. With no `costs` it counts none.
  defp light(fold) do
    kept = Map.take(fold, [:message, :last_reply, :shells, :stops, :inputs, :subagents])
    Map.merge(%{new() | costs: nil}, kept)
  end

  # A text decoded from a line is a part of the bytes read, and would keep all of them in memory.
  defp own_bytes(term), do: term |> :erlang.term_to_binary() |> :erlang.binary_to_term()

  # Its turns, oldest first, the open one last.
  defp all_turns(%{turn: nil}), do: []
  defp all_turns(r), do: Enum.reverse(r.closed, [closed(r, nil)])

  @doc "What `reply_to/3` answers over the whole text, of a reading (`reading/2`)."
  @spec reply(map, [[String.t()]]) :: :absent | {:ok, map}
  def reply(reading, ends \\ []) do
    case all_turns(reading) do
      [] ->
        :absent

      [first | later] ->
        chain = %{i: 0, in: true, last: nil, done: nil, progress: [], due: ends}
        chain = Enum.reduce_while(later, chain_turn(chain, first), &chain_on/2)
        chain = if chain.done, do: chain, else: turn_over(chain, false)
        uuid = chain.fold.last_reply && chain.fold.last_reply.uuid
        {:ok, Map.merge(chain_answer(chain), %{due: chain.due, uuid: uuid})}
    end
  end

  defp chain_on(t, c) do
    c = turn_over(c, true)

    if c.done do
      {:halt, c}
    else
      ends = carried(c.due, t.first)
      ends? = ends != [] and Enum.all?(t.first, &(&1 in List.flatten(ends)))
      {:cont, chain_turn(%{c | i: c.i + 1, in: (t.notice and t.first == []) or ends?}, t)}
    end
  end

  # The chain at the end of a turn of it, or of one that goes by.
  defp chain_turn(c, t) do
    fold = %{last_reply: t.last, open: t.open}
    due = c.due -- carried(c.due, t.marks)
    Map.merge(c, %{fold: fold, ended: t.ended, of: t.marks, due: due})
  end

  @doc "What `turns/2` answers over the text from the mark's line, of a reading (`reading/2`)."
  @spec turns(map) :: [map]
  def turns(reading) do
    turns = all_turns(reading)
    count = length(turns)

    {turns, _seen} =
      turns
      |> Enum.with_index(1)
      |> Enum.map_reduce(MapSet.new(), fn {t, i}, seen ->
        {%{
           marks: t.marks |> Enum.uniq() |> Enum.reject(&MapSet.member?(seen, &1)),
           own: t.marks == [] and t.notice,
           uuid: t.own && t.own.uuid,
           text: t.own && t.own.text,
           closed: i < count,
           began: t.began,
           over: t.over
         }, Enum.into(t.marks, seen)}
      end)

    turns
  end

  @doc """
  When the turn at index `at` of a reading ran, or with nil its last one: `began` and `over`, as
  `turns/1` has them (F-1104). `reply/2`'s `at` is the report's turn.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> line = ~s({"type":"user","timestamp":"1970-01-01T00:00:05Z",) <>
      ...>   ~s("message":{"content":"Look. [delivery b-1]"}}\\n)
      iex> reading = Fold.read_on(Fold.reading("[delivery b-1]"), line)
      iex> {Fold.ran(reading, 0), Fold.ran(Fold.reading("x"), nil)}
      {%{began: 5000, over: nil}, %{began: nil, over: nil}}
  """
  @spec ran(map, non_neg_integer | nil) :: %{began: integer | nil, over: integer | nil}
  def ran(reading, at) do
    case Enum.at(all_turns(reading), at || -1) do
      nil -> %{began: nil, over: nil}
      turn -> Map.take(turn, [:began, :over])
    end
  end

  @doc """
  The place a reading of a delegate's turns has come to, for a transcript read in chunks from
  the line `mark` is in (F-834, `model/tla/TurnPlace.tla`). `fold_place/4` folds each chunk's
  whole lines into it, and it answers what `turns/2` and `reply_to/2` answer over the whole
  text from the mark, with no text kept:

    * `at`: the report's turn, `reply_to/2`'s `at`, once a later turn closed the chain. A turn
      of its own that is told is one after it; every own turn before it is the chain's.
    * the turn open at the place: its marks, whether it is its own so far, and where its last
      reply is (the bytes from its API message's first line to its `end_turn` line), read
      again by `reply_text/2` when it is told.
    * while the chain is open, the background work it keeps open across turns, by id alone.

  What it keeps is bounded: the open turn's marks (one per message delivered into that turn),
  the newest #{@kept_seen} marks of closed turns (a mark is the first turn's that carries it, so
  a later turn that quotes one gets none; past the bound a quoted one counts again), and of the
  chain's work at most #{@kept_shells} commands, #{@kept_shells} stops and
  #{@kept_inputs} calls waiting for their results, as the fold keeps them, and the newest
  #{@kept_open_agents} subagents not yet ended, each by its ids and a name of at most
  #{@kept_name} bytes. Past those, the oldest is dropped, so a chain with more work open at
  once may end at an earlier turn than the whole text's; a longer name is not kept, so a
  `TaskStop` by that name does not end its subagent here.

  It answers as the whole text does because an id is one thing's alone, as Claude Code writes
  them: a call has an id of its own, and a task or a subagent one call that started it. The place
  drops a subagent that ended, so a notice of its call with another's task would end the other
  here, and nothing in the whole text.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> brief = ~s({"type":"user","message":{"content":"Look. [delivery b-1]"}}\\n)
      iex> reply = ~s({"type":"assistant","uuid":"r-1","message":{"id":"m1",) <>
      ...>   ~s("stop_reason":"end_turn","content":[{"type":"text","text":"Done."}]}}\\n)
      iex> wake = ~s({"type":"user","message":{"content":"<task-notification>x"}}\\n)
      iex> marks = &List.flatten(Regex.scan(~r/\\[delivery ([^\\]]+)\\]/, &1, capture: :all_but_first))
      iex> {place, []} = Fold.fold_place(Fold.place("[delivery b-1]"), brief <> reply, 0, marks)
      iex> {place, [report]} = Fold.fold_place(place, wake, byte_size(brief <> reply), marks)
      iex> {place.at, report.marks, report.reply}
      {0, ["b-1"], %{uuid: "r-1", from: byte_size(brief), to: byte_size(brief <> reply)}}
  """
  @spec place(String.t()) :: map
  def place(mark), do: %{mark: mark, found: false, at: nil, chain: nil, turn: nil, seen: []}

  @doc """
  Folds `bytes`, whole lines of the transcript from byte `from`, into `place` (`place/1`).
  Answers the place and the turns these lines closed, oldest first, each `%{i, marks, own,
  uuid, reply, began, over}`: its index among the turns from the mark, its marks (`marks` reads
  them as for `turns/2`), whether it is its own, its last reply's uuid, that reply's bytes
  `%{uuid, from, to}`, or nil for none, and when it ran (`turns/2`). A turn's class is final once it closes: no later line
  changes it.
  """
  @spec fold_place(map, binary, non_neg_integer, (String.t() -> [String.t()])) :: {map, [map]}
  def fold_place(place, bytes, from, marks) do
    {place, closed, _at} =
      bytes
      |> String.split("\n")
      |> Enum.drop(-1)
      |> Enum.reduce({place, [], from}, fn l, {p, closed, at} ->
        {p, c} = place_line(p, l, at, marks)
        {p, c ++ closed, at + byte_size(l) + 1}
      end)

    {compact_place(place), Enum.reverse(closed)}
  end

  @doc """
  The turn open at the place, as `fold_place/4` answers a closed one, or nil before the mark.
  """
  @spec open_turn(map) :: map | nil
  def open_turn(%{turn: nil}), do: nil
  def open_turn(%{turn: turn}), do: closed_turn(turn, nil)

  @doc """
  The text of the reply in `bytes`, the whole lines a turn's `reply` names: `{:ok, text}` when
  its last reply there has that `uuid`, else `:not_read`, as a file rewritten since shows.
  """
  @spec reply_text(binary, String.t() | nil) :: {:ok, String.t()} | :not_read
  def reply_text(bytes, uuid) do
    case lines(new(), bytes).last_reply do
      %{uuid: ^uuid, text: text} -> {:ok, text}
      _ -> :not_read
    end
  end

  @doc """
  The place as bytes to store, with the version of what a place holds (`place_version/0`).
  A stored place outlives the build that wrote it, and its folds' fields change with the fold.
  """
  @spec place_binary(map) :: binary
  def place_binary(place), do: :erlang.term_to_binary({@place_version, place})

  @doc """
  The place `place_binary/1` stored: `{:ok, place}`, `{:refused, :other_version}` for one
  another version of this module stored, or `{:refused, :bad_place}` for bytes that are no
  place. Either refusal means the place is folded again from its mark. Only terms the place
  holds are read back, never new atoms.
  """
  @spec place_from_binary(binary) :: {:ok, map} | {:refused, :bad_place | :other_version}
  def place_from_binary(bytes) do
    case :erlang.binary_to_term(bytes, [:safe]) do
      {@place_version, %{mark: _, found: _, at: _, chain: _, turn: _, seen: _} = place} ->
        {:ok, place}

      {version, %{}} when is_integer(version) and version != @place_version ->
        {:refused, :other_version}

      _ ->
        {:refused, :bad_place}
    end
  rescue
    ArgumentError -> {:refused, :bad_place}
  end

  @doc """
  A stored place's term (`place_binary/1`'s) as a home move leaves it once it rewrote the
  transcripts (F-815): a place that read some bytes gets the seam `<<0>>`, as `moved/1` gives a
  fold, so its next chunk reads as rewritten and is folded again from its mark. The offset is
  kept. Any other term is left as it is.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> place = Map.put(Fold.place("m"), :read, %{offset: 9, seam: "x"})
      iex> {_, moved} = Fold.moved_place({Fold.place_version(), place})
      iex> {moved.read, Fold.moved_place(:other)}
      {%{offset: 9, seam: <<0>>}, :other}
  """
  @spec moved_place(term) :: term
  def moved_place({version, %{read: %{offset: offset} = read} = place})
      when is_integer(offset) and offset > 0,
      do: {version, %{place | read: %{read | seam: <<0>>}}}

  def moved_place(other), do: other

  @doc "The version of what a stored place holds: raised with any change of it."
  @spec place_version() :: pos_integer
  def place_version, do: @place_version

  defp place_line(%{found: false} = p, l, at, marks) do
    if marked?(l, p.mark) do
      chain = %{fold: line(new(), l), i: 0, in: true, ended: false, last: nil, done: nil}

      turn = turn_at(0, l, at, marks, [])
      {%{p | found: true, chain: Map.put(chain, :progress, []), turn: turn, seen: []}, []}
    else
      {p, []}
    end
  end

  # The same steps as `turns/2` for the turn, and `reply_to/2` for the chain, one line at a time.
  # A closed turn's marks join `seen`, the newest `@kept_seen` kept, so a later turn that
  # quotes one gets none of them, as in `turns/2`.
  defp place_line(p, l, at, marks) do
    {p, closed} =
      if opens?(l) do
        seen = Enum.take(Enum.uniq(p.turn.marks ++ p.seen), @kept_seen)

        {%{p | turn: turn_at(p.turn.i + 1, l, at, marks, seen), seen: seen},
         [closed_turn(p.turn, began(l))]}
      else
        {%{p | turn: turn_line(p.turn, l, at, marks, p.seen)}, []}
      end

    {chain_line(p, l), closed}
  end

  defp chain_line(%{chain: nil} = p, _l), do: p

  defp chain_line(%{chain: c} = p, l) do
    if opens?(l) do
      c = turn_over(c, true)
      if c.done, do: %{p | at: c.done.at, chain: nil}, else: %{p | chain: next_turn(c, l)}
    else
      %{p | chain: %{c | fold: line(c.fold, l), ended: turn_end(l, c.ended)}}
    end
  end

  defp turn_at(i, l, at, marks, seen) do
    notice = Enum.any?(line_texts(l), &notification/1)

    turn_line(
      %{i: i, notice: notice, marks: [], carried: false, fold: new(), from: nil, reply: nil}
      |> Map.put(:began, began(l)),
      l,
      at,
      marks,
      seen
    )
  end

  defp began(l), do: at(JSON.decode(l))

  # Wall-clock ms, or nil for a line with no timestamp.
  defp at({:ok, %{"timestamp" => at}}), do: ms(at)
  defp at(_line), do: nil

  # A reply's text joins its API message's lines (`read/4`), so its bytes start at the line
  # that began that message.
  defp turn_line(t, l, at, marks, seen) do
    fold = line(t.fold, l)
    carried = l |> line_texts() |> Enum.flat_map(marks)
    found = Enum.reject(carried, &(&1 in seen))
    from = if message_id(fold) != message_id(t.fold), do: at, else: t.from

    reply =
      if fold.last_reply != t.fold.last_reply,
        do: %{uuid: fold.last_reply.uuid, from: from, to: at + byte_size(l) + 1},
        else: t.reply

    failed? = String.contains?(l, "isApiErrorMessage") and api_error?(JSON.decode(l))
    t = if failed?, do: %{t | began: nil}, else: t
    marks = Enum.uniq(t.marks ++ found)
    %{t | fold: fold, marks: marks, carried: t.carried or carried != [], from: from, reply: reply}
  end

  defp message_id(%{message: %{id: id}}), do: id
  defp message_id(_fold), do: nil

  defp closed_turn(t, over) do
    %{
      i: t.i,
      marks: t.marks,
      own: not t.carried and t.notice,
      uuid: t.reply && t.reply.uuid,
      reply: t.reply,
      began: t.began,
      over: over
    }
  end

  # What a stored place keeps of its folds: what decides a reply and the chain's open work.
  defp compact_place(%{turn: nil} = p), do: p

  defp compact_place(p) do
    turn = %{p.turn | fold: replies(p.turn.fold)}
    chain = p.chain && %{p.chain | fold: work(p.chain.fold), last: nil, progress: []}
    %{p | turn: turn, chain: chain}
  end

  # The reply under way: its API message by id, and whether it has a text yet; the last reply
  # by what tells it apart. Its text is read again where it is (`reply_text/2`).
  defp replies(fold) do
    message =
      fold.message &&
        %{
          fold.message
          | texts: if(fold.message.texts == [], do: [], else: [""]),
            usage: zero()
        }

    reply = fold.last_reply && %{fold.last_reply | text: ""}
    %{new() | message: message, last_reply: reply}
  end

  # The open work by its ids, each entry as the fold bounds it, with no text of the transcript.
  defp work(fold) do
    shells = Map.new(fold.shells, fn {id, sh} -> {id, %{sh | summary: nil, command: nil}} end)

    inputs =
      Map.new(fold.inputs, fn {id, call} ->
        {id, %{call | input: background_input(call), cut: nil}}
      end)

    agents =
      fold.subagents
      |> Enum.reject(fn {_, a} -> a.state == :ended end)
      |> Enum.sort_by(fn {_, a} -> a.started_at || "" end, :desc)
      |> Enum.take(@kept_open_agents)
      |> Map.new(fn {id, a} ->
        name = if is_binary(a.name) and byte_size(a.name) <= @kept_name, do: a.name
        {id, %{a | type: nil, description: nil, name: name}}
      end)

    %{replies(fold) | shells: shells, stops: fold.stops, inputs: inputs, subagents: agents}
  end

  # A moved command opens from its call's input only by whether it asked for the background.
  defp background_input(%{name: "Bash", input: json}) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, %{"run_in_background" => true}} -> ~s({"run_in_background":true})
      {:ok, %{}} -> "{}"
      _ -> nil
    end
  end

  defp background_input(_call), do: nil

  # A user line's texts, or a queued text's; none for any other line.
  defp line_texts(line), do: entry_texts(JSON.decode(line))

  defp entry_texts({:ok, %{} = e}), do: texts(e)
  defp entry_texts(_), do: []

  defp line(fold, l), do: lines(fold, l <> "\n")

  # A user entry that is not a tool's result nor meta begins a turn: a person's prompt, or a
  # notification that starts one (a waiter's text, a background task's end).
  #
  # F-914 (`Reply.tla`'s ReportArrives): a compact summary is such a line too, and begins none.
  # Claude Code compacts in the middle of a turn and then goes on with it, so a turn begun there
  # would close the brief's turn with no reply, and its report would never be found.
  defp opens?(line), do: begins?(JSON.decode(line))

  defp begins?(entry) do
    case entry do
      {:ok, %{"isCompactSummary" => true}} ->
        false

      {:ok, %{"type" => "user", "message" => %{"content" => c}} = e} ->
        e["isMeta"] != true and e["isSidechain"] != true and
          not (is_list(c) and Enum.any?(c, &match?(%{"type" => "tool_result"}, &1)))

      _ ->
        false
    end
  end

  @doc """
  The tool calls whole lines of `bytes` show, oldest first: each `tool_use` block of an
  assistant entry, with its id, its tool's name and its entry's time in ms (nil when it has
  none). A cut first line, as a read from inside the file leaves it, is skipped. `HooksSilent`
  reads it (F-184).

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> call = ~s({"type":"assistant","timestamp":"2026-11-21T09:00:00.000Z",) <>
      ...>   ~s("message":{"content":[{"type":"tool_use","id":"tu-1","name":"Bash"}]}}\\n)
      iex> Fold.tool_calls(~s(cut"}\\n) <> call)
      [%{id: "tu-1", name: "Bash", at: 1795251600000}]
  """
  @spec tool_calls(binary) :: [%{id: String.t(), name: String.t(), at: integer | nil}]
  def tool_calls(bytes) do
    for line <- bytes |> String.split("\n") |> Enum.drop(-1),
        {:ok, %{"type" => "assistant", "message" => %{"content" => c}} = e} <- [JSON.decode(line)],
        is_list(c),
        %{"type" => "tool_use", "id" => id, "name" => name} <- c,
        is_binary(id),
        do: %{id: id, name: name, at: ms(e["timestamp"])}
  end

  @doc """
  The conversation that whole lines of `bytes` hold, in file order (F-260): what an app shows
  of a session. `bytes` start at a line's start; a partial last line is not read. Read by the
  same rules as the fold: a user line is a tool's result, a task's notification, a meta line or
  a prompt, as `take/2` reads it. Answers `%{entries: entries, used: bytes, open: open}`:
  `used` the bytes of the lines read, so the next read starts there, and `open` the calls
  started and not yet ended, by id, for the next read.

  Each entry is `%{kind, at, uuid, offset, agent, …}`: `at` its line's time in ms (nil without
  one), `offset` the byte its line starts at (`at:` below plus its place), and `agent` the
  subagent whose file it is (nil for the session's own). By `kind`:

  - `"prompt"`: `text`, `images`, `messages`, the uuids of the `[delivery <uuid>]` marks it
    carries in order (`marks/1`), and `message`, the last of them, the row its transport handed
    on (nil without one). Also `typed` and `injected`, the text a person
    typed and a widget per block Claude Code wrote (`Intake.Injected.split/1`, F-449). A
    compact summary (its line's `isCompactSummary`) also has `widget`, a `compact.summary`
    (`compact/2`), and nothing typed. A delivered message gets its `widget` from `join/2`.
    Every line the framework handed in with a mark is a prompt (F-858): a user line, a task
    notification (the waiter's text into an ended turn), a `queued_command` (into a running
    turn) and a hook's text (a tool call's context). The waiter's text shows as the message
    alone, without its notification, its Stop hook's words and its marks. Such a text joins
    the turn it went into: a line begins a turn only as `turns/2` reads it. A notification or
    a hook's text with no mark stays as before. A mark an earlier entry of the same read holds
    is left out of a later one, so a message shows once. A subagent's file names no message;
  - `"assistant"`: `text`, one text block of a reply;
  - `"tool_call"`: `id`, `name`, `input`, `result` (its text, at most 20,000 characters),
    `is_error`, `duration_ms`, `done`, and once done `ended_at`, its result's time (F-478). A
    call whose result is in a later read has `done: false` and `result` nil; that read gives
    the call again under the same `id`, done, its `input` nil, its `name` and `duration_ms`
    from `open:`;
  - `"notice"`: `text`, a task's `<task-notification>`, with its `task_id` and `status`, and
    `typed` and `injected` as a prompt's;
  - `"interrupt"`: `tool_use`, true when the key ended a tool call;
  - `"system"`: `subtype` and `text`: a `system` line, or an API error's reply line
    (`subtype` `"api_error"`). A `turn_duration` line also has `duration_ms`, the turn's time.
    A `stop_hook_summary` line also has `hook_count`, the Stop hooks that ran; `hooks`, each
    as `%{name, duration_ms}`, `name` the program its command runs (`"stop.sh"` for
    `"$CLAUDE_PROJECT_DIR"/hooks/stop.sh --quiet`), never the command; `hook_errors`, how
    many blocking errors they gave; and `prevented`, true when one stopped the turn going on.
    A number the line lacks is nil.

  `queue` is Claude Code's own queue after these lines (F-267): each text a `queue-operation`
  `enqueue` added that no `dequeue` or `remove` has taken yet, oldest first, as
  `%{source: :claude_code, text, at, offset, message}` (`message` as a prompt's). A take with a
  text takes the oldest entry of that text, and one without a text the oldest entry. At most
  100 entries are kept, the newest.

  Thinking, meta lines, a subagent's lines in the main file (written there only before
  2.1.322) and lines the fold skips have no entry.

  Options: `limit:` (entries at most; a line's entries are never split, so a first line with
  more than `limit` is answered whole), `open:` and `queue:` (from the last read), `at:` (the
  byte `bytes` starts at) and `agent:`.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> go = ~s({"type":"user","uuid":"u1","message":{"content":"Go.\\\\n\\\\n[delivery d-1]"}}\\n)
      iex> use = ~s({"type":"assistant","uuid":"a1","message":{"id":"m1","content":) <>
      ...>   ~s([{"type":"tool_use","id":"tu-1","name":"Bash","input":{"command":"ls"}}]}}\\n)
      iex> %{entries: [prompt, call], open: open} = Fold.entries(go <> use, limit: 10)
      iex> {prompt.message, call.name, call.done, Map.keys(open)}
      {"d-1", "Bash", false, ["tu-1"]}
      iex> done = ~s({"type":"user","uuid":"u2","message":{"content":) <>
      ...>   ~s([{"type":"tool_result","tool_use_id":"tu-1","content":"a.txt"}]}}\\n)
      iex> %{entries: [call]} = Fold.entries(done, limit: 10, open: open)
      iex> {call.name, call.result, call.done}
      {"Bash", "a.txt", true}
  """
  @spec entries(binary, keyword) ::
          %{entries: [map], used: non_neg_integer, open: map, queue: [map]}
  def entries(bytes, opts) do
    acc = %{
      entries: [],
      count: 0,
      used: 0,
      open: Keyword.get(opts, :open, %{}),
      queue: Keyword.get(opts, :queue, []),
      limit: Keyword.fetch!(opts, :limit),
      at: Keyword.get(opts, :at, 0),
      agent: Keyword.get(opts, :agent),
      boundary: nil,
      undone: %{},
      done: %{},
      seen: MapSet.new()
    }

    acc = entry_lines(acc, bytes)
    # Each call a later line ended becomes what that line made of it, in one pass (F-772).
    entries = acc.entries |> Enum.reverse() |> Enum.with_index(&Map.get(acc.done, &2, &1))
    %{entries: entries, used: acc.used, open: acc.open, queue: acc.queue}
  end

  @doc """
  The operation and text of a decoded `queue-operation` line, `{op, text}` (`text` nil when the
  line has none), or nil for any other line: the one reading of Claude Code's queue lines, which
  `entries/2` and the `waiter` transport's settle both use.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> Fold.queue_operation(%{"type" => "queue-operation", "operation" => "enqueue", "content" => "hi"})
      {"enqueue", "hi"}
      iex> Fold.queue_operation(%{"type" => "user"})
      nil
  """
  @spec queue_operation(map) :: {String.t(), String.t() | nil} | nil
  def queue_operation(%{"type" => "queue-operation", "operation" => op} = e) when is_binary(op),
    do: {op, if(is_binary(e["content"]), do: e["content"])}

  def queue_operation(_line), do: nil

  @result_max 20_000
  @kept_open 100

  defp entry_lines(acc, bytes) do
    case :binary.split(bytes, "\n") do
      [_partial] ->
        acc

      [line, rest] ->
        base = %{at: nil, uuid: nil, offset: acc.at + acc.used, agent: acc.agent}
        find = &with({call, _places} <- Map.get(acc.undone, &1), do: call)
        ctx = %{open: acc.open, queue: acc.queue, agent: acc.agent, boundary: acc.boundary}
        %{new: new, open: open, ended: ended, queue: queue} = line_entries(line, base, ctx, find)

        if acc.count > 0 and acc.count + length(new) > acc.limit do
          acc
        else
          acc = acc |> mark_ended(ended) |> add_entries(new)
          acc = %{acc | used: acc.used + byte_size(line) + 1, open: open, queue: queue}
          if acc.count >= acc.limit, do: acc, else: entry_lines(acc, rest)
        end
    end
  end

  # A line's ends mark every open call of their ids before it, as the newest of them became.
  # `undone` keeps each open call's id with its newest entry and the places of all of them, so a
  # line costs its own ends, not the entries before it.
  defp mark_ended(acc, ended) do
    Enum.reduce(ended, acc, fn {id, call}, acc ->
      {{_newest, places}, undone} = Map.pop!(acc.undone, id)
      %{acc | undone: undone, done: Enum.reduce(places, acc.done, &Map.put(&2, &1, call))}
    end)
  end

  defp add_entries(acc, new) do
    Enum.reduce(new, acc, fn entry, acc ->
      {entry, seen} = once(entry, acc.seen)
      acc = %{acc | seen: seen}
      at = acc.count
      acc = %{acc | entries: [entry | acc.entries], count: at + 1}
      acc = if entry[:subtype] == "compact_boundary", do: %{acc | boundary: entry}, else: acc

      case call_id(entry) do
        nil ->
          acc

        id ->
          %{acc | undone: Map.update(acc.undone, id, {entry, [at]}, &{entry, [at | elem(&1, 1)]})}
      end
    end)
  end

  @doc false
  # The id of a call entry not yet ended, or nil: the entries an end can mark.
  def call_id(%{kind: "tool_call", id: id, done: false}), do: id
  def call_id(_entry), do: nil

  @doc false
  # One line's entries, the open calls and queue after it, and the calls it ended, by id.
  # `ctx` holds the open calls, the queue, the agent and the newest compact boundary before the
  # line; `find` answers the newest open call of an id among the entries before it. Public only
  # so the test's reference fold, the one before F-772, reads lines by the same rules.
  def line_entries(line, base, ctx, find) do
    acc = Map.put(ctx, :find, find)
    none = %{new: [], open: acc.open, ended: %{}, queue: acc.queue}

    case JSON.decode(line) do
      {:ok, %{"isSidechain" => true}} when acc.agent == nil ->
        none

      {:ok, %{"type" => "queue-operation"} = e} ->
        %{none | queue: queued(acc.queue, queue_operation(e), e, base)}

      # A subagent's prompt is its parent's text, which may quote a mark: caf hands nothing to
      # a subagent, so its file names no delivery (F-858).
      {:ok, %{"type" => type} = e} when type in ["user", "assistant", "attachment", "system"] ->
        got = of_line(type, e, %{base | at: ms(e["timestamp"]), uuid: e["uuid"]}, none, acc)
        if acc.agent, do: %{got | new: Enum.map(got.new, &undelivered/1)}, else: got

      _ ->
        none
    end
  end

  defp of_line("user", %{"message" => %{"content" => content}} = e, base, none, acc) do
    # A compact summary is no person's prompt: its widget is the summary (F-449).
    summary? = e["isCompactSummary"] == true

    case user_kind(e, content) do
      {:results, results} ->
        Enum.reduce(results, none, &ended_call(&1, &2, base, acc))

      # The waiter's text into an ended turn is a notification that carries its mark (F-858).
      :notice ->
        text = if is_binary(content), do: content, else: Enum.join(block_texts(content), "\n")
        %{none | new: [delivered(text, base) || notice(content, base)]}

      :meta ->
        none

      :prompt when summary? ->
        entry = prompt_entry(content, base)
        widget = %{compact(entry.text, acc.boundary && acc.boundary.compact) | at: base.at}
        # The summary quotes earlier prompts, marks and all, so it names no delivery.
        joined = %{message: nil, messages: [], typed: "", injected: [], widget: widget}
        %{none | new: [Map.merge(entry, joined)]}

      :prompt ->
        case Enum.find(prompt_texts(content), &(&1 in @interrupts)) do
          nil ->
            %{none | new: [prompt_entry(content, base)]}

          text ->
            %{none | new: [Map.merge(base, %{kind: "interrupt", tool_use: text == @tool_use})]}
        end
    end
  end

  defp of_line("attachment", %{"attachment" => %{"prompt" => p}}, base, none, _acc)
       when is_binary(p) do
    if notification(p),
      do: %{none | new: [delivered(p, base) || notice(p, base)]},
      else: %{none | new: [prompt_entry(p, base)]}
  end

  # A hook's text into the running turn: a `now` row in a tool call's context (F-458), by its
  # mark (F-858). Other hooks write the same kinds, so a text with no mark has no entry.
  defp of_line("attachment", %{"attachment" => %{"type" => "hook_" <> _} = a}, base, none, _acc) do
    case hook_text(a["content"]) do
      nil -> none
      text -> if entry = delivered(text, base), do: %{none | new: [entry]}, else: none
    end
  end

  defp of_line("assistant", %{"isApiErrorMessage" => true, "message" => m} = e, base, none, _acc)
       when is_map(m) do
    text = Enum.join(block_texts(m["content"]), "\n")
    entry = Map.merge(base, %{kind: "system", subtype: "api_error", text: text})
    %{none | new: [Map.put(entry, :error, e["apiError"])]}
  end

  defp of_line("assistant", %{"message" => %{"content" => content}}, base, none, _acc)
       when is_list(content) do
    Enum.reduce(content, none, fn
      %{"type" => "text", "text" => t}, got when is_binary(t) ->
        if String.trim(t) == "",
          do: got,
          else: %{got | new: got.new ++ [Map.merge(base, %{kind: "assistant", text: t})]}

      %{"type" => "tool_use", "id" => id, "name" => name} = b, got when is_binary(id) ->
        call =
          Map.merge(base, %{
            kind: "tool_call",
            id: id,
            name: name,
            input: b["input"],
            result: nil,
            is_error: nil,
            duration_ms: nil,
            done: false
          })

        open = Map.put(got.open, id, %{name: name, started_at: base.at})
        open = if map_size(open) > @kept_open, do: Map.delete(open, oldest(open)), else: open
        %{got | new: got.new ++ [call], open: open}

      _block, got ->
        got
    end)
  end

  defp of_line("system", e, base, none, _acc) do
    text = if is_binary(e["content"]), do: e["content"], else: ""
    entry = Map.merge(base, %{kind: "system", subtype: e["subtype"], text: text})

    # A compaction's boundary keeps its trigger, sizes and length for the summary after it (F-449).
    entry =
      case e do
        %{"subtype" => "compact_boundary", "compactMetadata" => %{} = m} ->
          Map.put(entry, :compact, %{
            trigger: m["trigger"],
            pre_tokens: m["preTokens"],
            post_tokens: int(m["postTokens"]),
            duration_ms: int(m["durationMs"])
          })

        %{"subtype" => "compact_boundary"} ->
          Map.put(entry, :compact, nil)

        %{"subtype" => "turn_duration"} ->
          Map.put(entry, :duration_ms, int(e["durationMs"]))

        %{"subtype" => "stop_hook_summary"} ->
          Map.merge(entry, hook_summary(e))

        _ ->
          entry
      end

    %{none | new: [entry]}
  end

  defp of_line(_type, _e, _base, none, _acc), do: none

  # A Stop hooks' summary as a panel shows it. A hook's command can carry arguments or a
  # secret, so only its program's name is kept; the errors are counted, not quoted.
  defp hook_summary(e) do
    infos = if is_list(e["hookInfos"]), do: e["hookInfos"], else: []

    %{
      hook_count: int(e["hookCount"]),
      hooks:
        for(
          %{} = i <- infos,
          do: %{name: hook_name(i["command"]), duration_ms: int(i["durationMs"])}
        ),
      hook_errors: if(is_list(e["hookErrors"]), do: length(e["hookErrors"]), else: 0),
      prevented: e["preventedContinuation"] == true
    }
  end

  defp int(n) when is_integer(n), do: n
  defp int(_n), do: nil

  # The program a command runs: its first word that sets no variable, without its path. The
  # split keeps a quoted value whole, so no part of a value is ever taken for the name. A
  # command it can't split, or whose value a substitution gives, has no name.
  defp hook_name(command) when is_binary(command) do
    word =
      command
      |> OptionParser.split()
      |> Enum.drop_while(&Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*=/, &1))
      |> List.first("")
      |> Path.basename()

    if word =~ ~r/\A[A-Za-z0-9_.+-]+\z/ and not String.contains?(command, ["$(", "`"]),
      do: word
  rescue
    RuntimeError -> nil
  end

  defp hook_name(_command), do: nil

  defp queued(queue, {"enqueue", text}, e, base) when is_binary(text) do
    entry = %{
      source: :claude_code,
      text: text,
      at: ms(e["timestamp"]),
      offset: base.offset,
      message: nil,
      messages: []
    }

    # The waiter's text is a notification, its marks the transport's; any other is typed (F-864).
    marks = if notification(text), do: marks(text), else: typed_marks(text)
    entry = %{entry | message: List.last(marks), messages: marks}
    Enum.take(queue ++ [entry], -@kept_open)
  end

  defp queued(queue, {op, text}, _e, _base) when op in ["dequeue", "remove"] do
    case Enum.find_index(queue, &(text == nil or &1.text == text)) do
      nil -> queue
      at -> List.delete_at(queue, at)
    end
  end

  defp queued(queue, _op, _e, _base), do: queue

  defp oldest(open),
    do: open |> Enum.min_by(fn {_, c} -> c.started_at || 0 end) |> elem(0)

  # A result ends its call: the entry this read gave, changed in its place, or, for a call an
  # earlier read gave, the call again under its id, its name and start from `open`.
  defp ended_call(%{"tool_use_id" => id} = r, got, base, acc) when is_binary(id) do
    text = String.slice(result_text(r["content"]), 0, @result_max)
    is_error = r["is_error"] == true
    open = Map.delete(got.open, id)

    case acc.find.(id) do
      %{at: started} = call ->
        ended = finish(call, started, text, is_error, base.at)
        %{got | open: open, ended: Map.put(got.ended, id, ended)}

      nil ->
        started = Map.get(got.open, id, %{name: nil, started_at: nil})
        call = Map.merge(base, %{kind: "tool_call", id: id, name: started.name, input: nil})

        %{
          got
          | new: got.new ++ [finish(call, started.started_at, text, is_error, base.at)],
            open: open
        }
    end
  end

  defp ended_call(_result, got, _base, _acc), do: got

  defp finish(call, started, text, is_error, ended_at) do
    duration = if is_integer(started) and is_integer(ended_at), do: max(ended_at - started, 0)
    ended = %{result: text, is_error: is_error, duration_ms: duration, done: true}
    Map.merge(call, Map.put(ended, :ended_at, ended_at))
  end

  # A prompt's marks (F-864): a line typed into the session, by a person or by the framework's
  # paste, counts them only when it ends with one (`typed_marks/1`); a text the framework
  # wrapped (`:wrapped`, a notification's or a hook's) counts each, as `marks/1` does.
  defp prompt_entry(content, base, rule \\ :typed) do
    texts = if is_binary(content), do: [content], else: block_texts(content)
    text = Enum.join(texts, "\n")

    images =
      if is_list(content), do: Enum.count(content, &match?(%{"type" => "image"}, &1)), else: 0

    marks = if rule == :wrapped, do: marks(text), else: typed_marks(text)
    entry = %{kind: "prompt", text: text, images: images, message: List.last(marks)}
    entry = Map.put(entry, :messages, marks)
    base |> Map.merge(entry) |> Map.merge(split(text, base.at))
  end

  # The typed text and a widget per injected block, each widget at its line's time.
  defp split(text, at) do
    split = Injected.split(text)
    %{split | injected: Enum.map(split.injected, &%{&1 | at: at})}
  end

  @doc """
  Gives each prompt entry whose `message` is a key of `widgets` that widget (F-449): the join
  of a delivered message's prompt and its `messages` row (`Mailbox.widgets/4`). The transcript
  is Claude Code's own file, so the join is made at read time and nothing is written into it.
  An entry that has a widget already (a compact summary's) keeps it.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> entries = [%{kind: "prompt", message: "d-1"}, %{kind: "prompt", message: nil}]
      iex> Fold.join(entries, %{"d-1" => %{kind: "delivery.msg"}})
      [%{kind: "prompt", message: "d-1", widget: %{kind: "delivery.msg"}},
       %{kind: "prompt", message: nil}]
  """
  @spec join([map], %{String.t() => Widget.t()}) :: [map]
  def join(entries, widgets) do
    Enum.map(entries, fn
      %{kind: "prompt", message: uuid} = e
      when is_map_key(widgets, uuid) and not is_map_key(e, :widget) ->
        Map.put(e, :widget, widgets[uuid])

      e ->
        e
    end)
  end

  # What the release writes after the summary, each ending its last section.
  @trailers ~r/\n\nIf you need specific details from before compaction \(like exact code snippets, error messages, or content you generated\), read the full transcript at: |\n\nNote: part of the earlier conversation was too large to include and is NOT covered by this summary|\n\nNote: (?:\d+ tool results? \(|The text of \d+ refused or stopped call)|\nContinue the conversation from where it left off without asking the user any further questions\.|\n\nThe messages after this summary are the most recent messages from before compaction, kept verbatim\./

  @doc """
  The `compact.summary` widget of a compact summary's `text`, with `compact`, the `trigger`,
  `pre_tokens`, `post_tokens` and `duration_ms` of the compaction's boundary line before it (nil
  when this read did not hold it). The last two are nil too when the line has no such integer.
  `sections` is `[%{title, text}]` when the summary, after the release's `Summary:` line, has
  numbered headings (`<n>. <title>:` at a line's start) numbered 1 to n in order, whatever their
  titles; else nil, and a panel shows `text` whole. Titles are not checked: the model writes
  them, and a release's compaction prompt may word them otherwise.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> w = Fold.compact("Summary:\\n1. Intent:\\n  Ship it.\\n2. Next:\\n  Test.", nil)
      iex> {w.kind, w.data.trigger, w.data.sections}
      {"compact.summary", nil, [%{title: "Intent", text: "Ship it."}, %{title: "Next", text: "Test."}]}
  """
  @spec compact(String.t(), map | nil) :: Widget.t()
  def compact(text, compact) do
    data = %{
      text: text,
      trigger: compact[:trigger],
      pre_tokens: compact[:pre_tokens],
      post_tokens: compact[:post_tokens],
      duration_ms: compact[:duration_ms],
      sections: sections(text)
    }

    Widget.new("compact.summary", nil, nil, data)
  end

  defp sections(text) do
    with [_, body] <- String.split(text, "Summary:\n", parts: 2),
         body = body |> String.split(@trailers, parts: 2) |> hd(),
         [_ | _] = heads <- Regex.scan(~r/^(\d+)\. ([^\n:]+):/m, body, return: :index),
         true <- Enum.with_index(heads, 1) |> Enum.all?(&numbered?(body, &1)) do
      starts = Enum.map(heads, fn [{at, _} | _] -> at end) ++ [byte_size(body)]

      heads
      |> Enum.zip(tl(starts))
      |> Enum.map(fn {[{at, len}, _, {tat, tlen}], next} ->
        said = binary_part(body, at + len, next - at - len)
        %{title: binary_part(body, tat, tlen), text: String.trim(said)}
      end)
    else
      _ -> nil
    end
  end

  defp numbered?(body, {[_, {at, len}, _], n}), do: binary_part(body, at, len) == "#{n}"

  # A row's mark, as each transport writes it (`Mailbox.Transport`).
  @mark ~r/\[delivery ([^\]\s]+)\]/

  @doc """
  The uuids of the `[delivery <uuid>]` marks in `text`, in order (F-858). `Mailbox` quotes each
  mark a row's own text holds (`Transport.Waiter.quoted/1`), so the marks of a line it handed
  in are its transport's: the row it hands on, and the rows riding it. A line written before
  that change may still hold a quoted mark unquoted.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> Fold.marks("One.\\n\\n[delivery u2]\\n\\nTwo. [delivery u1]")
      ["u2", "u1"]
      iex> Fold.marks("It said [quoted delivery u3].")
      []
  """
  @spec marks(String.t()) :: [String.t()]
  def marks(text) when is_binary(text), do: for([_, uuid] <- Regex.scan(@mark, text), do: uuid)

  # A mark at the end, once trimmed, or just inside the closing tag of a long paste (2.1.354,
  # F-749).
  @last_mark ~r/\[delivery [^\]\s]+\]\s*(?:<\/pasted_content id="[^"]*">\s*)?\z/

  @doc """
  The marks of a typed line, a user line or queued text the framework did not wrap (F-864):
  `marks/1`'s when the text ends with a mark, else none. The typed transport puts the row's own
  mark last, its riders' before it, and quotes each mark in the row's text, so a line it pasted
  always ends with one. A person who quotes a mark mid-text names no delivery.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> Fold.typed_marks("Go. [delivery r1] [delivery u1]")
      ["r1", "u1"]
      iex> Fold.typed_marks("quoting [delivery u2] mid-text")
      []
      iex> Fold.typed_marks(~s(<pasted_content id="p">Go. [delivery u1]</pasted_content id="p">))
      ["u1"]
  """
  @spec typed_marks(String.t()) :: [String.t()]
  def typed_marks(text) when is_binary(text),
    do: if(text =~ @last_mark, do: marks(text), else: [])

  # A line the framework handed in (F-858): one with a mark is a prompt with its text and its
  # marks, nil without one. The waiter's known shape, a Stop hook's block inside a task
  # notification (2.1.322, `Transport.Waiter`), shows the message alone: the wrapper and the
  # marks come off. Any other shape shows as it is, so no message is lost to an unknown one.
  defp delivered(text, base) do
    with [_ | _] = marks <- marks(text) do
      case Injected.split(text) do
        %{
          typed: "",
          injected: [
            %{kind: "injected.task_notification", data: %{summary: "Stop hook feedback"}},
            %{kind: "injected.hook_feedback", data: %{hook: "Stop", text: inner}}
          ]
        } ->
          shown = unmarked(inner)
          entry = %{kind: "prompt", text: shown, images: 0, typed: shown, injected: []}
          Map.merge(base, Map.merge(entry, %{message: List.last(marks), messages: marks}))

        _ ->
          prompt_entry(text, base, :wrapped)
      end
    else
      [] -> nil
    end
  end

  defp undelivered(%{kind: "prompt"} = e), do: %{e | message: nil, messages: []}
  defp undelivered(e), do: e

  # A message two lines of one read carry shows once (F-858): the later line keeps its entry,
  # without the marks an earlier entry holds, and names no message whose mark that one holds.
  defp once(%{kind: "prompt", messages: [_ | _] = marks} = e, seen) do
    fresh = Enum.reject(marks, &MapSet.member?(seen, &1))
    message = if e.message in fresh, do: e.message
    {%{e | messages: fresh, message: message}, Enum.into(marks, seen)}
  end

  defp once(e, seen), do: {e, seen}

  # The text without its marks, each with the blank line or the space a transport put before it.
  defp unmarked(text),
    do: ~r/(?:\n\n| )?\[delivery [^\]\s]+\]/ |> Regex.replace(text, "") |> String.trim()

  defp notice(content, base) do
    text = if is_binary(content), do: content, else: Enum.join(block_texts(content), "\n")
    status = %{task_id: tag(text, "task-id"), status: tag(text, "status")}

    base
    |> Map.merge(status)
    |> Map.merge(%{kind: "notice", text: text})
    |> Map.merge(split(text, base.at))
  end

  defp block_texts(blocks) when is_list(blocks),
    do: for(%{"type" => "text", "text" => t} <- blocks, is_binary(t), do: t)

  defp block_texts(_), do: []

  # A tool's result is a string, or blocks of text and images.
  defp result_text(text) when is_binary(text), do: text

  defp result_text(blocks) when is_list(blocks) do
    images = Enum.count(blocks, &match?(%{"type" => "image"}, &1))
    text = Enum.join(block_texts(blocks), "\n")
    if images > 0, do: text <> "\n[#{images} image(s)]", else: text
  end

  defp result_text(_), do: ""

  defp ms(stamp) when is_binary(stamp) do
    case DateTime.from_iso8601(stamp) do
      {:ok, at, _} -> DateTime.to_unix(at, :millisecond)
      _ -> nil
    end
  end

  defp ms(_), do: nil

  @doc """
  The byte offset in `bytes` of the first user line that carries `mark`, or nil: where a reader
  that found it reads from next time (F-137's new-4). Only whole lines count.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> other = ~s({"type":"user","message":{"content":"Hi."}}\\n)
      iex> brief = ~s({"type":"user","message":{"content":"Review it. [delivery b-1]"}}\\n)
      iex> Fold.marked_at(other <> brief, "[delivery b-1]") == byte_size(other)
      true
      iex> Fold.marked_at(other, "[delivery b-1]")
      nil
  """
  @spec marked_at(binary, String.t()) :: non_neg_integer | nil
  def marked_at(bytes, mark) do
    bytes
    |> String.split("\n")
    |> Enum.drop(-1)
    |> Enum.reduce_while(0, fn line, at ->
      if marked?(line, mark), do: {:halt, {:at, at}}, else: {:cont, at + byte_size(line) + 1}
    end)
    |> case do
      {:at, at} -> at
      _ -> nil
    end
  end

  # A user line, or a text queued or handed into the running turn (F-858): a row the waiter or
  # a tool call's context took in carries its mark there.
  defp marked?(line, mark), do: carries?(JSON.decode(line), mark)

  defp carries?(entry, mark), do: Enum.any?(entry_texts(entry), &String.contains?(&1, mark))

  # A compact summary quotes earlier prompts, marks and all: it carries no delivery (F-858).
  defp texts(%{"isCompactSummary" => true}), do: []

  defp texts(%{"type" => "user", "message" => %{"content" => c}}) when is_binary(c), do: [c]

  defp texts(%{"type" => "user", "message" => %{"content" => c}}) when is_list(c),
    do: for(%{"type" => "text", "text" => t} <- c, is_binary(t), do: t)

  defp texts(%{"type" => "attachment", "attachment" => %{"prompt" => p}}) when is_binary(p),
    do: [p]

  defp texts(%{"type" => "attachment", "attachment" => %{"type" => "hook_" <> _} = a}),
    do: List.wrap(hook_text(a["content"]))

  defp texts(_), do: []

  # A hook attachment's `content`: a string, or a list of strings (F-858).
  defp hook_text(c) when is_binary(c), do: c

  defp hook_text([_ | _] = c),
    do: if(Enum.all?(c, &is_binary/1), do: Enum.join(c, "\n"), else: nil)

  defp hook_text(_), do: nil

  # `agent` is nil for the main file, or the subagent whose own file the bytes are.
  defp lines(fold, rest, agent \\ nil) do
    case :binary.split(rest, "\n") do
      [_partial] ->
        fold

      [line, rest] ->
        end_at = fold.offset + byte_size(line) + 1
        read = fold.seam <> line <> "\n"
        seam = binary_part(read, byte_size(read), -min(byte_size(read), @seam))
        fold = %{fold | offset: end_at, seam: seam, entries: fold.entries + 1}
        fold = if line == "", do: fold, else: entry(fold, JSON.decode(line), end_at, agent)
        lines(fold, rest, agent)
    end
  end

  defp entry(fold, decoded, at, agent) do
    case decoded do
      {:ok, %{"type" => type} = e} when type in @read ->
        fold = fold |> costed(type, e, agent) |> stamp(agent, e)
        e = if agent, do: Map.merge(e, %{"isSidechain" => true, "agentId" => agent}), else: e
        fold |> seen(e) |> read(type, e, at)

      {:ok, %{"type" => type}} when type in @skipped ->
        fold

      {:ok, %{"type" => type}} ->
        problem(fold, at, {:unknown_type, inspect(type)})

      {:ok, %{}} ->
        problem(fold, at, :no_type)

      {:ok, _} ->
        problem(fold, at, :not_an_object)

      {:error, _} ->
        problem(fold, at, :not_json)
    end
  end

  # A line's part in the turns' costs (F-487), by the file it is of: `agent` for a subagent's own
  # file, nil for the session's. A sidechain entry in the session's own file, an older release's
  # way to write a subagent, gives none: 2.1.322 writes each subagent to its own file.
  defp costed(%{costs: nil} = fold, _type, _e, _agent), do: fold
  defp costed(fold, _type, %{"isSidechain" => true}, nil), do: fold

  defp costed(fold, "assistant", %{"message" => %{"id" => id} = m} = e, agent)
       when is_binary(id) do
    if e["isApiErrorMessage"] == true or e["apiError"] != nil do
      fold
    else
      content = if is_list(m["content"]), do: m["content"], else: []

      line = %{
        id: id,
        at: ms(e["timestamp"]),
        model: text(m["model"]),
        usage: if(is_map(m["usage"]), do: usage(m["usage"])),
        calls:
          for(
            %{"type" => "tool_use", "id" => call, "name" => name} <- content,
            is_binary(call) and is_binary(name),
            do: {call, name}
          ),
        cause: agent && file(fold, agent).tool_use_id
      }

      %{fold | costs: TurnFold.message(fold.costs, agent, line)}
    end
  end

  defp costed(fold, "user", %{"message" => %{"content" => content}} = e, agent) do
    case user_kind(e, content) do
      {:results, results} ->
        sizes =
          for %{"tool_use_id" => call} = r <- results,
              is_binary(call),
              do:
                {call,
                 if(r["content"] == nil, do: 0, else: byte_size(JSON.encode!(r["content"])))}

        %{fold | costs: TurnFold.results(fold.costs, sizes)}

      :prompt ->
        texts = prompt_texts(content)

        compact = [compact: e["isCompactSummary"] == true]
        text = Enum.join(texts, "\n")

        if Enum.any?(texts, &(&1 in @interrupts)),
          do: fold,
          else: %{fold | costs: TurnFold.prompt(fold.costs, agent, e["uuid"], text, compact)}

      # A notification as a user line is one Claude Code took into an ended turn: it begins a
      # turn, as a Stop hook's block does (F-736). One taken into a running turn is an attachment.
      :notice ->
        text = Enum.join(prompt_texts(content), "\n")
        %{fold | costs: TurnFold.prompt(fold.costs, agent, e["uuid"], text)}

      :meta ->
        fold
    end
  end

  defp costed(fold, _type, _e, _agent), do: fold

  defp usage(u) do
    %{
      input: count(u["input_tokens"]),
      output: count(u["output_tokens"]),
      cache_read: count(u["cache_read_input_tokens"]),
      cache_write: count(u["cache_creation_input_tokens"])
    }
  end

  # A sidechain entry is a subagent's, not the session's: only its tool calls are kept, under its
  # agent id. On 2.1.322 these come from the subagent's own file (`take_file/3`); older releases
  # wrote them into the main file.
  defp read(fold, _type, %{"isSidechain" => true} = e, _at), do: side(fold, e)

  # The usage limit's line: the account's record, and no reply (F-181).
  defp read(fold, "assistant", %{"apiError" => "usage_limit_reached"} = e, at) do
    record =
      Enum.find([e["quotaLimits"], get_in(e, ["apiErrorParams", "rate_limit_info"])], &is_map/1)

    if record do
      limit = %{record: record, uuid: e["uuid"], at: e["timestamp"], offset: at, followed: false}
      %{fold | limit: limit, ends_with_reply: false}
    else
      problem(fold, at, {:shape, "usage limit"})
    end
  end

  defp read(fold, "assistant", %{"message" => %{"id" => id} = m} = e, at) when is_binary(id) do
    fold = if e["isApiErrorMessage"] == true, do: fold, else: followed(fold)
    content = if is_list(m["content"]), do: m["content"], else: []

    texts =
      for %{"type" => "text", "text" => t} <- content, is_binary(t), String.trim(t) != "", do: t

    # One API message is written as one line per content block, each with the message's
    # usage so far; a message counts once, by its latest line.
    prev =
      case fold.message do
        %{id: ^id} = prev -> prev
        _ -> %{id: id, texts: [], usage: zero()}
      end

    counts =
      if is_map(m["usage"]), do: Map.new(@usage, &{&1, count(m["usage"][&1])}), else: prev.usage

    usage = Map.new(@usage, &{&1, fold.usage[&1] - prev.usage[&1] + counts[&1]})
    msg = %{id: id, texts: prev.texts ++ texts, usage: counts}
    fold = started(%{fold | message: msg, usage: usage, ends_with_reply: false}, content, e)
    fold = %{fold | tools: calls(fold.tools, content, e)} |> asked(content, e, nil)
    fold = shells(fold, content, e)

    if m["stop_reason"] == "end_turn" and msg.texts != [] do
      reply = %{message_id: id, uuid: e["uuid"], at: e["timestamp"], offset: at}

      %{
        fold
        | last_reply: Map.put(reply, :text, Enum.join(msg.texts, "\n\n")),
          ends_with_reply: true
      }
    else
      fold
    end
  end

  defp read(fold, "assistant", _e, at), do: problem(fold, at, {:shape, "assistant"})

  defp read(fold, "user", %{"message" => %{"content" => content}} = e, at) do
    case user_kind(e, content) do
      {:results, results} ->
        # A moved command opens from its kept input, read before `refused/4` drops it.
        fold = fold |> ends(results, e) |> shell_results(results, e) |> refused(results, e, nil)
        Enum.reduce(results, fold, &result(&2, &1, e))

      :notice ->
        ended(fold, content, e)

      :meta ->
        fold

      :prompt ->
        fold |> interrupt(content, e, at) |> prompt(content, e, at)
    end
  end

  defp read(fold, "user", _e, at), do: problem(fold, at, {:shape, "user"})

  defp read(fold, "attachment", %{"attachment" => %{"prompt" => p}} = e, _at) when is_binary(p),
    do: if(notification(p), do: ended(fold, p, e), else: fold)

  defp read(fold, _type, _e, _at), do: fold

  # What a user line is, one reading for the fold and for `entries/2`: the results of tool
  # calls, a task's notification, a meta line Claude Code adds, or a prompt (an interrupt's line
  # among them).
  defp user_kind(e, content) do
    blocks = if is_list(content), do: content, else: []
    results = for %{"type" => "tool_result"} = b <- blocks, do: b

    cond do
      results != [] -> {:results, results}
      notification(content) -> :notice
      e["isMeta"] == true -> :meta
      true -> :prompt
    end
  end

  # Claude Code's line for a turn a key ended (F-194; the two texts checked by name in the
  # 2.1.322 binary): kept with the time of the prompt that opened the turn it ended. It stays a
  # prompt too, as every user line that is not a tool's result or meta is.
  defp interrupt(fold, content, e, at) do
    case Enum.find(prompt_texts(content), &(&1 in @interrupts)) do
      nil ->
        fold

      text ->
        opened = Enum.find(Enum.reverse(fold.prompts), &(not interrupt?(&1.text)))

        entry = %{
          uuid: e["uuid"],
          at: ms(e["timestamp"]),
          offset: at,
          tool_use: text == @tool_use,
          turn_at: opened && ms(opened.at)
        }

        %{fold | interrupts: fold.interrupts ++ [entry]}
    end
  end

  defp prompt_texts(text) when is_binary(text), do: [String.trim(text)]

  defp prompt_texts(blocks) when is_list(blocks),
    do: for(%{"type" => "text", "text" => t} <- blocks, is_binary(t), do: String.trim(t))

  defp prompt_texts(_), do: []

  @doc """
  Whether `text` is Claude Code's line for a turn a key ended: `[Request interrupted by user]`,
  or `[Request interrupted by user for tool use]` when it ended in a tool call.

      iex> CodingAgentFramework.Transcripts.Fold.interrupt?("[Request interrupted by user]")
      true
  """
  @spec interrupt?(term) :: boolean
  def interrupt?(text) when is_binary(text), do: String.trim(text) in @interrupts
  def interrupt?(_), do: false

  # A prompt is a string, or a list of blocks when it holds an image.
  defp prompt(fold, content, e, at) do
    {text, images} =
      case content do
        text when is_binary(text) ->
          {text, 0}

        blocks when is_list(blocks) ->
          {Enum.join(for(%{"type" => "text", "text" => t} <- blocks, is_binary(t), do: t), "\n"),
           Enum.count(blocks, &match?(%{"type" => "image"}, &1))}

        _ ->
          {"", 0}
      end

    prompt = %{
      prompt_id: e["promptId"],
      uuid: e["uuid"],
      at: e["timestamp"],
      offset: at,
      text: String.slice(text, 0, @preview),
      chars: String.length(text),
      images: images
    }

    %{followed(fold) | prompts: fold.prompts ++ [prompt], ends_with_reply: false}
  end

  # A turn ran after the last limit's line.
  defp followed(%{limit: %{followed: false} = limit} = fold),
    do: %{fold | limit: %{limit | followed: true}}

  defp followed(fold), do: fold

  defp started(fold, content, e) do
    agents =
      for %{"type" => "tool_use", "name" => name, "id" => id} = b <- content,
          name in ["Agent", "Task"],
          is_binary(id),
          into: fold.subagents do
        input = if is_map(b["input"]), do: b["input"], else: %{}

        {id,
         %{
           tool_use_id: id,
           agent_id: file_agent(fold, id),
           type: input["subagent_type"],
           description: input["description"],
           name: text(input["name"]),
           state: :open,
           status: nil,
           tokens: nil,
           started_at: e["timestamp"],
           ended_at: nil
         }}
      end

    %{fold | subagents: agents}
  end

  # The Agent tool's result: `completed` with its tokens, or `async_launched` for one that runs
  # on in the background and ends with a task notification.
  defp result(fold, %{"tool_use_id" => id} = block, e) do
    case {fold.subagents[id], e["toolUseResult"]} do
      {nil, _} ->
        fold

      # Its meta's `finished` ended it first (F-594): the result only fills what is missing.
      {%{state: :ended} = agent, %{"status" => status} = r} ->
        status = if status == "async_launched", do: nil, else: status
        put_agent(fold, id, fill(agent, status, r["totalTokens"], r["agentId"]))

      {%{state: :ended}, _} ->
        fold

      {agent, %{"status" => "async_launched"} = r} ->
        put_agent(fold, id, %{agent | agent_id: r["agentId"], state: :background})

      {agent, %{"status" => status} = r} ->
        put_agent(fold, id, close(agent, status, r["totalTokens"], e, r["agentId"]))

      {agent, _} ->
        status = if block["is_error"] == true, do: "error", else: "unknown"
        put_agent(fold, id, close(agent, status, nil, e, nil))
    end
  end

  defp result(fold, _block, _e), do: fold

  defp notification(text) when is_binary(text),
    do: String.starts_with?(text, "<task-notification>")

  defp notification(_), do: false

  defp ended(fold, text, e) do
    {task, tool_use} = {tag(text, "task-id"), tag(text, "tool-use-id")}
    found = Enum.find(fold.subagents, fn {id, a} -> id == tool_use or a.agent_id == task end)
    fold = close_shell(fold, task, tool_use)

    case {task, found} do
      {nil, _} ->
        fold

      {_, nil} ->
        # A notification of a task that is not a subagent of this transcript: a shell's end.
        fold

      {task, {id, agent}} ->
        tokens =
          case Regex.run(~r/subagent_tokens(?:>|: )(\d+)/, text) do
            [_, n] -> String.to_integer(n)
            nil -> nil
          end

        case agent do
          # A later notification, such as `killed` after a `TaskStop`, or one after the meta's
          # `finished` (F-594), keeps the first end and only fills what that end lacks.
          %{state: :ended} -> put_agent(fold, id, fill(agent, tag(text, "status"), tokens, task))
          _ -> put_agent(fold, id, close(agent, tag(text, "status"), tokens, e, task))
        end
    end
  end

  # A `Bash` call with `run_in_background: true` opens a command (F-443); a `TaskStop` call
  # waits for its result to stop the task its input names (`task_id`, or the older `shell_id`).
  defp shells(fold, content, e) do
    at = ms(e["timestamp"])

    for %{"type" => "tool_use", "id" => id, "name" => name} = b <- content,
        is_binary(id),
        input = if(is_map(b["input"]), do: b["input"], else: %{}),
        reduce: fold do
      fold ->
        case {name, input} do
          {"Bash", %{"run_in_background" => true}} ->
            open_shell(fold, id, input, at, until(input, at))

          {"TaskStop", input} ->
            case input["task_id"] || input["shell_id"] do
              task when is_binary(task) ->
                stops = bounded(Map.put(fold.stops, id, {task, at || 0}), &elem(&1, 1))
                %{fold | stops: stops}

              _ ->
                fold
            end

          _ ->
            fold
        end
    end
  end

  defp open_shell(fold, id, input, at, until) do
    shell = %{id: nil, summary: summary(input), command: command(input), started_at: at}
    shell = Map.put(shell, :until, until)
    %{fold | shells: bounded(Map.put(fold.shells, id, shell), & &1.started_at)}
  end

  defp bounded(map, at) when map_size(map) > @kept_shells,
    do: Map.delete(map, map |> Enum.min_by(fn {_, v} -> at.(v) || 0 end) |> elem(0))

  defp bounded(map, _at), do: map

  defp summary(%{"description" => d}) when is_binary(d) and d != "", do: d
  defp summary(%{"command" => c}) when is_binary(c), do: String.slice(c, 0, 80)
  defp summary(_input), do: nil

  # The command, for a reader that knows which programs' flags name an end
  # (`Tracker.Tree`); one past the bound is not kept, as a cut one could misread a flag.
  defp command(%{"command" => c}) when is_binary(c) and byte_size(c) <= @command_bound, do: c
  defp command(_input), do: nil

  # The hint of when a command ends from the call alone: its own `timeout` (ms).
  defp until(%{"timeout" => ms}, at) when is_integer(at) and is_integer(ms) and ms > 0,
    do: at + ms

  defp until(_input, _at), do: nil

  # A call moved to the background (at its timeout, or by a person) opens from its kept input.
  # Its `timeout` bounded only its wait in the foreground, which has passed, so it has no
  # `until` of its own. A call that asked for the background is never opened here: its item
  # was opened at its call, and may already be closed by a notification naming the call.
  defp moved(fold, id, task) do
    with %{name: "Bash", agent: nil, input: json, at: at} <- fold.inputs[id],
         {:ok, %{} = input} <- if(is_binary(json), do: JSON.decode(json), else: :none),
         false <- input["run_in_background"] == true do
      fold = open_shell(fold, id, input, if(at > 0, do: at), nil)
      put_in(fold.shells[id].id, task)
    else
      _ -> fold
    end
  end

  # A background call's result names its task (`toolUseResult.backgroundTaskId`, 2.1.322); one
  # without it did not start one. A foreground `Bash` call whose result names one was moved to
  # the background (at its timeout, or by a person): it opens from its call, read from the
  # input kept for it. A `TaskStop` that did not fail stops its task.
  defp shell_results(fold, results, e) do
    task = if is_map(e["toolUseResult"]), do: e["toolUseResult"]["backgroundTaskId"]

    for %{"tool_use_id" => id} = r <- results, is_binary(id), reduce: fold do
      fold ->
        fold =
          case {fold.shells[id], task} do
            {nil, task} when is_binary(task) -> moved(fold, id, task)
            {nil, _} -> fold
            {shell, task} when is_binary(task) -> put_in(fold.shells[id], %{shell | id: task})
            _ -> %{fold | shells: Map.delete(fold.shells, id)}
          end

        case {fold.stops[id], r["is_error"]} do
          {nil, _} -> fold
          {_stop, true} -> %{fold | stops: Map.delete(fold.stops, id)}
          {{task, _}, _} -> stop(%{fold | stops: Map.delete(fold.stops, id)}, task, e)
        end
    end
  end

  defp stop(fold, task, e) do
    fold = close_shell(fold, task, nil)

    # `TaskStop` takes a named background agent by its name too (2.1.322's input schema).
    stopped? = fn {_, a} -> task in [a.agent_id, a[:name]] and a.state != :ended end

    case Enum.find(fold.subagents, stopped?) do
      {id, agent} -> put_agent(fold, id, close(agent, "stopped", nil, e, task))
      nil -> fold
    end
  end

  # A command closes by its task id, or by its call's id, which a notification also names.
  defp close_shell(fold, task, tool_use) do
    shells =
      fold.shells
      |> Map.delete(tool_use)
      |> Map.reject(fn {_, s} -> task != nil and s.id == task end)

    %{fold | shells: shells}
  end

  defp tag(text, name) do
    case Regex.run(~r/<#{name}>([^<]*)<\/#{name}>/, text) do
      [_, value] -> value
      nil -> nil
    end
  end

  defp close(agent, status, tokens, e, agent_id) do
    %{
      agent
      | state: :ended,
        status: status,
        tokens: if(is_integer(tokens), do: tokens, else: agent.tokens),
        agent_id: agent_id || agent.agent_id,
        ended_at: e["timestamp"]
    }
  end

  # A source read after the subagent ended: its end and its `ended_at` stay the first source's.
  defp fill(agent, status, tokens, agent_id) do
    %{
      agent
      | status: agent.status || status,
        tokens: agent.tokens || if(is_integer(tokens), do: tokens),
        agent_id: agent.agent_id || agent_id
    }
  end

  defp put_agent(fold, id, agent), do: %{fold | subagents: Map.put(fold.subagents, id, agent)}

  # A subagent's file keeps its last entry's time: the end its meta's `finished` gives has no
  # time of its own (F-594).
  defp stamp(fold, agent, %{"timestamp" => at}) when is_binary(agent) and is_binary(at),
    do: %{fold | files: Map.put(fold.files, agent, %{file(fold, agent) | last_at: at})}

  defp stamp(fold, _agent, _e), do: fold

  # The session's own entries alone say when it last did anything.
  defp seen(fold, %{"isSidechain" => true}), do: fold

  defp seen(fold, e) do
    case ms(e["timestamp"]) do
      nil -> fold
      at -> %{fold | last_event_at: at}
    end
  end

  defp side(fold, %{"agentId" => agent, "message" => %{"content" => c}} = e)
       when is_binary(agent) and is_list(c) do
    old = Map.get(fold.agent_tools, agent, [])
    results = Enum.filter(c, &match?(%{"type" => "tool_result"}, &1))
    new = end_calls(results, old, e)
    new = if e["type"] == "assistant", do: calls(new, c, e), else: new

    fold =
      if e["type"] == "assistant",
        do: asked(fold, c, e, agent),
        else: refused(fold, results, e, agent)

    agents = Map.put(fold.agent_tools, agent, new)

    agents =
      if map_size(agents) > @kept_agents,
        do: Map.delete(agents, stalest(Map.delete(agents, agent))),
        else: agents

    %{fold | agent_tools: agents}
  end

  defp side(fold, _e), do: fold

  defp stalest(agents),
    do: agents |> Enum.min_by(fn {_, calls} -> newest_at(calls) end) |> elem(0)

  defp newest_at([%{started_at: at} | _]) when is_integer(at), do: at
  defp newest_at(_), do: 0

  # Each `tool_use` block starts a call; a block seen before (a line written twice) does not.
  defp calls(calls, content, e) do
    for %{"type" => "tool_use", "id" => id, "name" => name} <- content,
        is_binary(id),
        not Enum.any?(calls, &(&1.id == id)),
        reduce: calls do
      acc ->
        call = %{id: id, name: name, started_at: ms(e["timestamp"]), ended_at: nil, ms: nil}
        Enum.take([call | acc], @kept_tools)
    end
  end

  defp ends(fold, results, e), do: %{fold | tools: end_calls(results, fold.tools, e)}

  # Each call's input, kept until its result is read (F-381): a refusal names what was refused.
  # A call whose result never comes is dropped, the oldest first, past the bound.
  defp asked(fold, content, e, agent) do
    for %{"type" => "tool_use", "id" => id, "name" => name} = b <- content,
        is_binary(id),
        reduce: fold do
      fold ->
        {input, cut} = input_json(b["input"])
        call = %{name: name, input: input, cut: cut, agent: agent, at: ms(e["timestamp"]) || 0}
        inputs = Map.put(fold.inputs, id, call)

        inputs =
          if map_size(inputs) > @kept_inputs,
            do: Map.delete(inputs, inputs |> Enum.min_by(fn {_, c} -> c.at end) |> elem(0)),
            else: inputs

        %{fold | inputs: inputs}
    end
  end

  # A refusal is a line whose one block is a call's error result and whose `toolDenialKind`
  # says the permission check refused it; every result ends its call's kept input.
  defp refused(fold, results, e, agent) do
    ids = for %{"tool_use_id" => id} <- results, is_binary(id), do: id
    kind = e["toolDenialKind"]

    fold =
      case results do
        [%{"tool_use_id" => id, "is_error" => true} = r]
        when is_binary(id) and kind in @refused ->
          if Enum.any?(fold.refusals, &(&1.id == id)),
            do: fold,
            else: refusal(fold, id, r, e, kind, agent)

        _ ->
          fold
      end

    %{fold | inputs: Map.drop(fold.inputs, ids)}
  end

  defp refusal(fold, id, result, e, kind, agent) do
    call = Map.get(fold.inputs, id, %{name: nil, input: nil, cut: nil})

    refusal = %{
      id: id,
      agent: agent,
      tool_name: call.name,
      tool_input: call.input,
      tool_input_cut: call.cut,
      reason: reason(result["content"]),
      kind: kind,
      at: ms(e["timestamp"]),
      uuid: e["uuid"]
    }

    %{fold | refusals: Enum.take([refusal | fold.refusals], @kept_refusals)}
  end

  defp input_json(nil), do: {nil, nil}

  defp input_json(input) do
    json = JSON.encode!(input)
    if byte_size(json) <= @input_bound, do: {json, false}, else: {cut(json, @input_bound), true}
  end

  @doc """
  The longest prefix of `text` of at most `bound` bytes that is valid UTF-8, so a cut inside a
  character drops that character's bytes.

      iex> CodingAgentFramework.Transcripts.Fold.cut("añb", 2)
      "a"
  """
  @spec cut(binary, non_neg_integer) :: binary
  def cut(text, bound) when byte_size(text) <= bound, do: text
  def cut(text, bound), do: whole(binary_part(text, 0, bound))

  defp whole(bin) do
    if String.valid?(bin), do: bin, else: whole(binary_part(bin, 0, byte_size(bin) - 1))
  end

  # What the agent read: the result's text, without the error tags some refusals carry.
  defp reason(content) do
    text =
      case content do
        t when is_binary(t) -> t
        blocks when is_list(blocks) -> Enum.map_join(blocks, "\n", &(text(&1["text"]) || ""))
        _ -> ""
      end

    text = text |> String.replace(~r{^<tool_use_error>|</tool_use_error>$}, "")
    String.slice(text, 0, @reason_bound)
  end

  # A result ends its call; one whose call the bound dropped, or never started here, ends none.
  defp end_calls(results, calls, e) do
    at = ms(e["timestamp"])

    Enum.reduce(results, calls, fn
      %{"tool_use_id" => id}, calls when is_binary(id) ->
        Enum.map(calls, fn
          %{id: ^id, ended_at: nil, started_at: s} = c ->
            %{c | ended_at: at, ms: if(is_integer(at) and is_integer(s), do: max(at - s, 0))}

          c ->
            c
        end)

      _block, calls ->
        calls
    end)
  end

  @doc """
  The byte a read of subagent `agent`'s own file starts at, as `read_from/1` is the main
  file's: 0 for a file the fold has not read.
  """
  @spec file_read_from(t, String.t()) :: non_neg_integer
  def file_read_from(fold, agent) do
    file = file(fold, agent)
    file.offset - byte_size(file.seam)
  end

  @doc """
  The whole lines read so far of subagent `agent`'s own file, `agent-<agent>.jsonl` (F-237):
  its offset, 0 for a file the fold has not read.
  """
  @spec file_offset(t, String.t()) :: non_neg_integer
  def file_offset(fold, agent), do: file(fold, agent).offset

  @doc """
  Folds `bytes` of subagent `agent`'s own file, read from `file_read_from/2`, into the same
  fold, as `take/2` does the main file's: with that file's own offset and seam in `files`.
  Every entry of the file is the subagent's, so only its tool calls are kept, under `agent`,
  whatever its own `isSidechain` and `agentId` say. A line it cannot read is a problem with
  `file:` the file's name. `:rewritten` when the bytes do not start with the file's seam.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> use = ~s({"type":"assistant","isSidechain":true,"agentId":"a1","message":) <>
      ...>   ~s({"id":"m1","content":[{"type":"tool_use","id":"tu-1","name":"Grep"}]}}\\n)
      iex> {:ok, fold} = Fold.take_file(Fold.new(), "a1", use <> "nope\\n")
      iex> {hd(fold.agent_tools["a1"]).name, fold.tools, hd(fold.problems).file}
      {"Grep", [], "agent-a1.jsonl"}
  """
  @spec take_file(t, String.t(), binary) :: {:ok, t} | :rewritten
  def take_file(fold, agent, bytes) do
    file = file(fold, agent)
    size = byte_size(file.seam)

    case bytes do
      <<seam::binary-size(^size), rest::binary>> when seam == file.seam ->
        inner = %{fold | offset: file.offset, seam: file.seam, problems: [], problem_count: 0}
        inner = lines(inner, rest, agent)
        name = "agent-#{agent}.jsonl"
        problems = Enum.map(inner.problems, &Map.put(&1, :file, name))
        file = %{file(inner, agent) | offset: inner.offset, seam: inner.seam, problem: nil}

        {:ok,
         %{
           inner
           | offset: fold.offset,
             seam: fold.seam,
             entries: fold.entries,
             problems: Enum.take(fold.problems ++ problems, -@kept_problems),
             problem_count: fold.problem_count + inner.problem_count,
             files: Map.put(fold.files, agent, file)
         }}

      _ ->
        :rewritten
    end
  end

  @doc """
  Folds the first read of subagent `agent`'s file when it starts at byte `at`, not at the
  file's start: a read bounded to the file's last bytes (`Transcripts`' `first_read:`). The
  first line, cut by the bound, is skipped, so the fold starts at a whole line, and the file's
  entry says `partial: true`; calls before it are not known. At 0 it is `take_file/3` on a file
  read from its start. Bytes with no whole line leave the file unread.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> use = ~s({"type":"assistant","message":) <>
      ...>   ~s({"id":"m1","content":[{"type":"tool_use","id":"tu-2","name":"Read"}]}}\\n)
      iex> {:ok, fold} = Fold.take_file_from(Fold.new(), "a1", 900, ~s(ut-line"}\\n) <> use)
      iex> {fold.files["a1"].partial, fold.files["a1"].offset - 910 == byte_size(use)}
      {true, true}
      iex> hd(fold.agent_tools["a1"]).id
      "tu-2"
  """
  @spec take_file_from(t, String.t(), non_neg_integer, binary) :: {:ok, t}
  def take_file_from(fold, agent, at, bytes) do
    old = file(fold, agent)
    # The meta's size stays: a meta read just before this file is not read again (F-743).
    keep = %{
      new_file()
      | tool_use_id: old.tool_use_id,
        finished: old.finished,
        meta_size: old.meta_size
    }

    fold = %{
      fold
      | agent_tools: Map.delete(fold.agent_tools, agent),
        costs: TurnFold.forget(fold.costs, agent)
    }

    case {at, :binary.split(bytes, "\n")} do
      {0, _} ->
        take_file(%{fold | files: Map.put(fold.files, agent, keep)}, agent, bytes)

      {_, [_no_whole_line]} ->
        {:ok, fold}

      {_, [cut, rest]} ->
        # The turns this read finds are partial, as a main file's first bounded read's are.
        file = %{keep | offset: at + byte_size(cut) + 1, partial: true}
        fold = %{fold | files: Map.put(fold.files, agent, file)}
        {:ok, fold} = take_file(%{fold | costs: TurnFold.cut(fold.costs, agent)}, agent, rest)
        {:ok, %{fold | costs: TurnFold.uncut(fold.costs, agent)}}
    end
  end

  @doc """
  Marks subagent `agent`'s file not read (`not_read: :finished`): a file the fold never read
  whose meta says the subagent finished. Its calls are absent; its `agent_id` is the meta's.
  `size` is the file's size then, so a file that grows after is looked at again.
  """
  @spec skip_file(t, String.t(), non_neg_integer) :: t
  def skip_file(fold, agent, size) do
    file = %{file(fold, agent) | not_read: :finished, size: size}
    %{fold | files: Map.put(fold.files, agent, file)}
  end

  @doc """
  Forgets what the fold read of subagent `agent`'s file, its calls with it, so the file is read
  again from its start; the call that started it stays known.
  """
  @spec restart_file(t, String.t()) :: t
  def restart_file(fold, agent) do
    old = file(fold, agent)
    file = %{new_file() | tool_use_id: old.tool_use_id, finished: old.finished}

    %{
      fold
      | files: Map.put(fold.files, agent, file),
        agent_tools: Map.delete(fold.agent_tools, agent),
        costs: TurnFold.forget(fold.costs, agent)
    }
  end

  @doc """
  Names a problem of subagent `agent`'s file in its `files` entry (`"no_file"` once it is gone,
  `"rewritten"`), or nil once it reads cleanly again, keeping what was read of it.
  """
  @spec file_problem(t, String.t(), String.t() | nil) :: t
  def file_problem(fold, agent, problem),
    do: %{fold | files: Map.put(fold.files, agent, %{file(fold, agent) | problem: problem})}

  @doc """
  Reads subagent `agent`'s `agent-<agent>.meta.json`, which Claude Code 2.1.322 writes when the
  subagent starts (F-237's measurement): its `toolUseId` is the parent's `Agent` call that
  started it, so that call's row in `subagents` has the subagent's `agent_id` while it runs,
  before its result names it. Its `finished` (true once the subagent ended) and its size
  (`meta_size`) are kept in the file's entry. A call the fold does not hold, one a bounded first
  read began after (F-244), gets a row from the meta alone: its ids, `type` and `description`
  from its `agentType` and `description`, `state` `:ended` if the meta says `finished` and
  `:open` if not, and `started_at` nil. `:unreadable` for bytes without one, such as a file not
  yet whole.

  **The first end wins** (F-594): a subagent ends at the first of these the fold reads: its
  `Agent` call's result, its end notice in the parent's file, a `TaskStop` of it, or its meta's
  `finished`. Claude Code writes the flag when the subagent ends, and a background subagent's
  notice can reach the parent's file seconds later. An end from the flag has `ended_at` the
  time of the last entry of the subagent's own file (`last_at` in its entry), nil when none
  was read, and `status` and `tokens` nil. A source read after the end fills only a nil
  `status`, `tokens` or `agent_id`: it never moves `ended_at` or ends the row again.

      iex> alias CodingAgentFramework.Transcripts.Fold
      iex> call = ~s({"type":"assistant","message":{"id":"m1","content":) <>
      ...>   ~s([{"type":"tool_use","id":"tu-1","name":"Agent","input":{"description":"look"}}]}}\\n)
      iex> {:ok, fold} = Fold.take(Fold.new(), call)
      iex> {:ok, fold} = Fold.file_meta(fold, "a1", ~s({"toolUseId":"tu-1"}))
      iex> fold.subagents["tu-1"].agent_id
      "a1"
      iex> last = ~s({"type":"assistant","timestamp":"2026-11-21T09:00:07.000Z",) <>
      ...>   ~s("message":{"id":"m2","content":[{"type":"text","text":"done"}]}}\\n)
      iex> {:ok, fold} = Fold.take_file(fold, "a1", last)
      iex> {:ok, fold} = Fold.file_meta(fold, "a1", ~s({"toolUseId":"tu-1","finished":true}))
      iex> Map.take(fold.subagents["tu-1"], [:state, :ended_at])
      %{state: :ended, ended_at: "2026-11-21T09:00:07.000Z"}
  """
  @spec file_meta(t, String.t(), binary) :: {:ok, t} | :unreadable
  def file_meta(fold, agent, bytes) do
    case JSON.decode(bytes) do
      {:ok, %{"toolUseId" => id} = meta} when is_binary(id) ->
        file = %{
          file(fold, agent)
          | tool_use_id: id,
            finished: meta["finished"] == true,
            meta_size: byte_size(bytes)
        }

        fold = %{fold | files: Map.put(fold.files, agent, file)}

        case fold.subagents[id] do
          nil -> {:ok, put_agent(fold, id, unseen(id, agent, meta, file))}
          a -> {:ok, put_agent(fold, id, meta_end(%{a | agent_id: a.agent_id || agent}, file))}
        end

      _ ->
        :unreadable
    end
  end

  # Claude Code writes `finished` when the subagent ends, which can be seconds before its end
  # notice reaches the parent's file (F-594): the flag ends a row no source ended yet.
  defp meta_end(%{state: state} = agent, %{finished: true, last_at: at})
       when state in [:open, :background],
       do: %{agent | state: :ended, ended_at: at}

  defp meta_end(agent, _file), do: agent

  # The row of a subagent whose `Agent` call the fold does not hold, a bounded first read
  # having started after it (F-244): only what its meta says is known, not when it started.
  defp unseen(id, agent, meta, file) do
    %{
      tool_use_id: id,
      agent_id: agent,
      type: text(meta["agentType"]),
      description: text(meta["description"]),
      name: nil,
      state: if(meta["finished"] == true, do: :ended, else: :open),
      status: nil,
      tokens: nil,
      started_at: nil,
      ended_at: if(file.finished, do: file.last_at)
    }
  end

  defp text(t) when is_binary(t), do: t
  defp text(_), do: nil

  # An entry an earlier build stored lacks the newer keys: the new entry's defaults fill them.
  defp file(fold, agent), do: Map.merge(new_file(), Map.get(fold.files, agent, %{}))

  defp new_file,
    do: %{
      offset: 0,
      seam: "",
      tool_use_id: nil,
      problem: nil,
      finished: false,
      not_read: nil,
      partial: false,
      size: nil,
      meta_size: nil,
      last_at: nil
    }

  # The subagent whose meta names the call `id`, for a call folded after its file was read.
  defp file_agent(fold, id) do
    Enum.find_value(fold.files, fn {agent, f} -> if f.tool_use_id == id, do: agent end)
  end

  defp zero, do: Map.new(@usage, &{&1, 0})

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_), do: 0

  defp problem(fold, at, reason) do
    problems = Enum.take(fold.problems ++ [%{offset: at, reason: reason}], -@kept_problems)
    %{fold | problems: problems, problem_count: fold.problem_count + 1}
  end
end
