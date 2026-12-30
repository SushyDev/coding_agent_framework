defmodule CodingAgentFramework.Refusals do
  @moduledoc """
  Each tool call Claude Code's permission check refused, as one row the operator sees
  (`docs/design.md`, "Prompts", F-381): a `deny` rule's, a mode's that refuses (don't ask), and
  the auto mode classifier's. It is the first half of the operator's allow from the panel, and
  the writer of the rules that allow writes (below).

  **Where a refusal shows** (Claude Code 2.1.322; the bundle's lines are in
  `docs/build-notes/F-381.md`). No hook fires for a call a rule or a mode refused: the
  `PermissionDenied` hook fires only for the classifier's, and `PostToolUse` and
  `PostToolUseFailure` not at all, since the call never runs. Every refusal is in the
  session's transcript: a user line with the call's error result and its `toolDenialKind`.
  So the source is the transcript's fold (`CodingAgentFramework.Transcripts.Fold`'s
  `refusals`), read on each `transcripts` cue, for every agent whatever its kind, and its
  subagents.

  **The framework's own deny is not one.** A hook's deny reads `permission-rule` in the
  transcript too. A call whose `PreToolUse` hold the app's callback answered `deny`, or whose
  `PermissionRequest` hold an answer denied, is the framework's, told by `Intake`'s row of that
  session and call (`Intake.Table.denied/5`). That row has its decision from `deciding` on,
  before the response goes (`Hold.tla`), so before Claude Code writes the result the fold
  reads. Such a call is written `own` and never read.

  **A row** is `%{refusal_id, agent, subagent, account, session_id, tool_use_id, tool_name,
  tool_input, tool_input_cut, reason, kind, at, rule, allow_reaches}`: `refusal_id` is
  `"refusal:<account>:<session>:<tool_use_id>"`, stable across a restart and a fold read
  again; `agent` the agent whose session it is (nil for a session no agent row names);
  `subagent` Claude Code's subagent's id when one made the call; `tool_input` the call's input
  as JSON, cut at `tool_input_bound:` bytes on a character's boundary (16 KiB by default, as a
  permission prompt's, F-345), `tool_input_cut` true when it was cut, both nil when the fold
  did not read the call (a bounded first read began after it); `reason` the text the agent
  read; `kind` Claude Code's own `toolDenialKind` (`permission-rule`, `automode-blocked`,
  `automode-unavailable`, `automode-parsing-error`); `at` ms; `rule` the operator's allow's
  verdict before the press (F-514), read with the row, not kept: `{:ok, text}`, the rule an
  allow would write, or the refusal it would answer from the row alone, `{:refused,
  :denied_by_rule}` or `Rule.verdict/1`'s. An allow may still be refused for the agent's state
  (`allow_action/5`); `allow_reaches` who an allow reaches (F-995): `"agent"`, the main agent
  that made the call, or `"through_main"` for a subagent's: its call is over and no message
  reaches it, so the main agent is asked to pass the word on (`Refusals.Words`).

      {:ok, [%{kind: "permission-rule", tool_name: "Bash", tool_input: ~s({"command":"rm x"}),
               reason: "Permission to use Bash with command rm x has been denied.",
               rule: {:refused, :denied_by_rule}}]} =
        Refusals.read(refusals, agent: "app-unit")

  Each row it adds is cued once, `%{topic: "refusals:<host>", ids: refusal_ids}`.

  **Only new refusals take the write lock** (F-826). A fold holds every refusal of its
  session, and each `transcripts` cue names the folds that changed. So a plain read first finds
  which of their refusals are written, and only the others are built and written: `write_batch:`
  rows a transaction, each batch cued after its commit. A cue whose refusals are all written
  begins no transaction. A busy store at a later batch keeps the batches before it: the cue is
  owed (`CodingAgentFramework.Store.Skip.owe/4`) and runs again after the next cue that met no
  busy store, and that run reads the earlier batches as written and writes the rest.

  **The operator's allow** (F-385, `model/tla/Allow.tla`). It is also the one writer of the
  rules the operator allows: `allow_action/5`, `remove_allowed/4` and `allowed/3`, called by
  `CodingAgentFramework.MCP`'s tools of the same names, which only the operator may call. An
  allow refuses, writing nothing, a refusal it cannot make exactly allowable; otherwise it
  claims its act in `Acts` (one per refusal), writes the rule's row, puts the file's path in
  the checkout's `info/exclude` and the rule into the agent's
  `<cwd>/.claude/settings.local.json` (`Refusals.Settings`), and waits, by its deadline and
  without blocking this process, for its session's `ConfigChange` with that path since the
  write (the `intake` cues). Only then is the agent told to retry, once, through
  `Mailbox.notify/4` under the key `allow:<rule_id>`. A removal takes the rule out the same
  way and waits the same way while the session runs, with no notice. When an agent's row
  settles ended (the `sessions` cues, and every ended agent at its start) its rules are
  removed, each as an act whose actor is `framework`. A restart keeps each act's row and
  writes nothing again: an act still waiting is read back or expires by its row's deadline.

  **A held denial** (F-490d, `model/tla/BlockedCall.tla`). `decide_held/6` decides a
  classifier's denial while `Intake` still holds its `PermissionDenied`: its approval writes the
  same exact rule, and its read-back answers the hold `retry`, then stores the notice; its deny
  answers no retry and tells the agent why; its allow once (F-660) answers `retry` with a
  one-use grant in `Intake` and writes no rule. Each claims the state an allow of the call's refusal
  row claims, so the row the transcript later shows cannot be allowed a second time.

  **A denial only a deny can answer** (F-665, `model/tla/DenyOnly.tla`). On each `intake` cue,
  and at its start, it denies every held denial that `deny_only/3` finds deny-only, through the
  same deny, as the actor `refusals`, with `{:deny_only, why}` in the act's detail. A
  delegate's parent then gets one message naming the agent, the tool, the command and why.
  """

  use GenServer
  require Logger

  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.{Acts, Grants, Intake, PhysicalPath, Transcripts}
  alias CodingAgentFramework.Refusals.{Rule, Settings, Table, Words}
  alias CodingAgentFramework.Sessions.Agents

  @timeout 5_000
  # How long an allow or a removal waits for its read-back by default: Claude Code 2.1.322 sees
  # a change once the file is still for 1 s, polling every 0.5 s, or every 2 s where native
  # watching delivers nothing (F-382), so this leaves a loaded host room.
  @read_back 30_000
  @framework "framework"
  # The actor of a deny-only hold's deny (F-665): this process decided it, no person.
  @self "refusals"
  # How long allow once's message may take to reach the agent (F-1060): one tool call may run for
  # long, and the message goes in after it. As long as Mailbox's own bound for a row of an agent
  # with no process. Decided, not measured.
  @grant_wait 3_600_000
  # How far back a start looks for an allow once with no end (F-1020). A grant lives about an hour, and a
  # notice of a call allowed days ago helps nobody.
  @unended 86_400_000
  @tool_input_bound 16_384
  # F-826: the most refusals one transaction writes, and the folds one message of the start's
  # read takes.
  @write_batch 50
  @start_folds 20
  @page 200
  @default_page 50

  @type row :: %{
          refusal_id: String.t(),
          agent: String.t() | nil,
          subagent: String.t() | nil,
          account: String.t(),
          session_id: String.t(),
          tool_use_id: String.t(),
          tool_name: String.t() | nil,
          tool_input: String.t() | nil,
          tool_input_cut: boolean | nil,
          reason: String.t() | nil,
          kind: String.t(),
          at: integer,
          rule: Rule.verdict() | {:refused, :denied_by_rule},
          allow_reaches: String.t()
        }

  @doc """
  Starts the refusals of one host. Options: `host:`, `db:` (its own file), `transcripts_db:`,
  `intake_db:` and `sessions_db:` (the files it reads), and optionally `notify:` (a function of
  one cue), `tool_input_bound:` (bytes, #{@tool_input_bound} by default), `write_batch:` (rows
  a transaction, #{@write_batch} by default) and `name:` (for the embedding app's tree; the
  library looks up no name). After its start it reads every fold of the host, #{@start_folds}
  folds a message so calls are answered between them, and a refusal made while it was down is
  a row then. The allow needs `acts:` (the
  instance's `CodingAgentFramework.Acts`) and `mailbox:` (`{CodingAgentFramework.Mailbox, pid}`,
  or a stand-in with its `notify/4`); without them `allow_action/5` and `remove_allowed/4` are
  refused `:no_acts` or `:no_mailbox`. `decide_held/6` also needs `intake:`, the host's
  `CodingAgentFramework.Intake`. Allow once's message may take `grant_wait:` ms to be delivered
  (#{@grant_wait} by default, F-1060); the mailbox stand-in then needs `status/3` and
  `take_back/4` too.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "The topics of the cues it writes (`CodingAgentFramework.Cues`): `refusals:<host>`."
  @spec writes() :: [String.t()]
  def writes, do: ~w(refusals:*)

  @doc """
  What it reads, for `Cues`: the transcripts' cues, each a read of the rows they name; the
  intake's, each a look for the read-back of an act that waits on one, and for an allow once's
  grant that was spent; the agent rows', each a look for an agent that ended; and the
  mailbox's, each a look for an allow once's message that was delivered (F-691).
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(transcripts intake sessions mailbox), cue: &cue/2}

  @doc """
  Allows exactly the call of refusal `refusal_id`, agent `agent`'s, as `by` (the operator; its
  caller, `MCP`, checks that): `Allow.tla`'s `Allow`, `AllowRead` and `Notice`. Refused, with
  nothing written, `:not_found` (no such refusal of that agent, or the framework's own),
  `:ended` (the agent's row ended or runs another session), `:denied_by_rule` (a `deny` rule
  refused it, and deny rules win), `:classifier_only` (`Rule.classifier_only?/1`),
  `:input_cut` (the row's input was cut, so no rule names the call) or `{:no_narrow_rule,
  reason}` (`Rule.text/1` names the reason), `:no_worktree` (the row has no working directory), `:shared_directory`
  (another live agent works there, so the rule would reach it too), `{:not_git, cwd, why}`
  (`git rev-parse` failed in the agent's folder `cwd`, with git's message `why`:
  `Settings.git/1`), `:tracked` (git tracks the file), `:bad_settings` (the file is not one a write could keep as it was),
  `{:allowed, rule_id}` (a rule not removed, `rule_id`, already puts the same text in the same
  file and its session has not read it back: writing it again would change nothing to read
  back), `{:removing, rule_id}` (rule `rule_id`'s removal of the same text from the same file
  still waits on its read-back, and one change could read back both writes; once it settles,
  read back or unknown, the text may be written), `:classifier_holds` (F-588: rule `rule_id`
  puts the same text in the same file, its session read it back, and the call was refused
  after that, so the rule was in force and auto mode's classifier refused the call all the
  same; no rule lets it through, and nothing is written), or `Acts`' `{:already_claimed, by}`
  for a refusal allowed before.
  Otherwise answers `{:ok, %{rule_id: id, rule: text}}` once the session read the rule back
  and the retry notice is stored, or `{:unknown, :no_read_back}` with no notice by `wait:` ms
  (#{@read_back} by default): the rule stays written and listed. The act in `Acts` is settled
  by that answer.

  A refusal of a call whose rule is in force, read back after the refusal, is decided with
  nothing written (F-588): the act is claimed, the retry notice stored under its key, and it
  answers `{:ok, %{rule_id: id, rule: text, already: true}}`, `id` the rule's row, or
  `{:unknown, {:notice, reason}}` when the notice was not stored. The same command refused
  twice before the read-back is one such case.

      Refusals.allow_action(refusals, "operator", "app-unit", "refusal:work:s1:toolu_1")
      #=> {:ok, %{rule_id: 3, rule: "Bash(mix test --only unit)"}}

  With `once: true` it writes no rule: it allows the call once again, after an allow once whose
  grant ended `"expired_unused"` (F-1078, `AllowOnce.tla`'s Again). This is a new grant: its act's
  state is `allow:<refusal_id>:2`, its end's `grant:<refusal_id>:2` and its message's key
  `once:<refusal_id>:2`, then `:3` and so on. The last one's end stays, also on the closed prompt.
  Answers as `decide_held/6`'s `:allow_once`. Refused `:not_allowed_once` for a call never allowed
  once, `{:already_claimed, by}` for one decided otherwise, `:grant_open` while its last grant has
  no end, `{:grant_ended, end}` when that one ended `"ran"` or `"unknown"` (the call may have
  run), and `:ended` once the agent's session ended or was replaced.

      Refusals.allow_action(refusals, "operator", "app-unit", "refusal:work:s1:t1", once: true)
      #=> {:ok, :allowed_once}
  """
  @spec allow_action(GenServer.server(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, map | :allowed_once} | {:refused, term} | {:unknown, term}
  def allow_action(refusals, by, agent, refusal_id, opts \\ []) do
    with {:ok, wait} <- wait(opts),
         true <- (is_binary(agent) and is_binary(refusal_id)) or {:refused, {:bad, :args}} do
      again = {:again, by, agent, refusal_id}
      ask = if opts[:once], do: again, else: {:allow, by, agent, refusal_id, wait}
      call(refusals, ask, timeout: wait + @timeout)
    end
  end

  @doc """
  Decides the held classifier's denial `hold`, the id of `Intake`'s row of a held
  `PermissionDenied` of agent `agent`'s session, as `by`, the operator (F-490d,
  `model/tla/BlockedCall.tla`). `Prompts` calls it for a `denied` prompt's answer. Each choice
  claims, in `Acts`, the state `allow_action/5` claims for the call's refusal row,
  `allow:refusal:<account>:<session>:<tool_use_id>`, so a call is decided once, held or later.

  - `:allow`: the call's exact rule is written and read back as `allow_action/5` writes it,
    with each of its refusals, and then the hold answers `retry` (`Intake.answer/4`). Once that
    was sent, the agent also gets the notice of `allow_action/5`: the hook's own line names no
    person (F-1073). Answers `{:ok, %{rule_id: id, rule: text}}` once the notice is stored,
    `{:unknown, {:notice, reason}}` when it was not, `{:unknown, {:retry, reason}}`, with no
    notice, when the rule was read back but the hold could not be
    answered (its deadline passed), or `{:unknown, :no_read_back}` when the session did not
    read the rule back by `wait:`. Then the hold answers no retry at once (F-500,
    `BlockedCall.tla`'s `GiveUp`): the denial stands, the rule stays written and listed, and the
    call is decided, so neither a second decision nor an allow of its refusal row is taken.
    A call whose rule is in force and was read back is decided as `allow_action/5` decides
    it, with nothing written: denied before the read-back, the hold answers `retry` at once,
    the notice follows, and the answer is `{:ok, %{rule_id: id, rule: text, already: true}}`; denied after it,
    `{:refused, :classifier_holds}`, the hold left for a deny.
  - `:allow_once` (F-660, `BlockedCall.tla`'s `AllowOnce`): no rule is written. The hold answers
    `retry` through `Intake.answer/4`'s `:retry_once`, which stores a one-use grant for the
    call's session, tool and whole input: the call made again is answered `ask`, then its
    permission request `allow`, once, past the classifier. The `retry` is only a hint the agent
    may ignore, so the agent also gets a message through `Mailbox.notify/4`, key
    `once:<refusal_id>`, that begins "allowed once: repeat the exact call now" and names the
    call (F-691, `model/tla/AllowOnce.tla`). A subagent's call (F-995): the `retry` reaches the
    subagent, and only its own repeat spends the grant; the message reaches the main agent,
    which is told whose call it was and what to pass on. The grant's window starts when that message is
    delivered (`Intake.grant/4`'s `:arm`); a message not delivered by `grant_wait:` ms, or given
    up, ends it. The message goes in at the agent's next tool call (`mode: :now`), and is taken back
    before the grant ends (`Mailbox.take_back/4`, F-1060). One that a transport has just then keeps
    the grant until it went in or is due again. Its end is a fact in `Acts`, act `grant_end`, keyed `grant:<refusal_id>`, its
    detail's `end` `"ran"`, `"expired_unused"` or `"unknown"`, with `why` beside an
    `"expired_unused"`: `"session_ended"` once the agent's session ended or was replaced,
    `"mailbox_silent"` when `Mailbox` gave no answer up to the grant's deadline (F-1078),
    `"not_delivered"` when the message never went in; and a line in the log, with the ms since the delivery (F-1001). `"unknown"`, when nobody can tell whether the call ran, also
    asks the main session above the agent to push that to the person, once, key
    `once_unknown:<refusal_id>` (F-1020). Answers `{:ok, :allowed_once}`,
    or `{:unknown, {:notice, reason}}` when the message was not stored.
    Refused, before the claim, as `Rule.once/1` refuses (`:classifier_only`, `:input_cut`) and
    `:headless` for a delegate's session, which reads a hook's ask as a deny (F-659). Refused
    `:pre_tool_use_not_held` when `Intake` has no `pre_tool_use:` callback, its claim freed.
    `{:unknown, {:retry, reason}}` when the hold's answer is unknown: `Intake.void/4` then says
    whether the grant was given, and if not, the call may be allowed again (F-1020).
  - `{:deny, message}`: the hold answers no retry, and the agent reads `message` through
    `Mailbox.notify/4`, under the key `deny:<refusal_id>`, after who denied it: option
    `denier:`, "The operator" unless given (a parent's deny through `MCP`, F-567, names its
    parent). Answers `{:ok, :denied}`, or
    `{:unknown, {:notice, reason}}` when the notice was not stored. A hold that ended before its
    answer (`{:refused, {:not_held, hold}}`) leaves the call undecided: its claim is freed.

  Refused `:no_intake` without `intake:`, `:not_held` for a row that is no held denial, and as
  `allow_action/5` is. Refused `:press_again` while it is not known yet what became of the call's
  last allow once (F-1020): nobody decided it, so the person may press again in a moment.

      Refusals.decide_held(refusals, "operator", "app-unit", 41, :allow)
      #=> {:ok, %{rule_id: 4, rule: "Bash(mix test --only unit)"}}
  """
  @spec decide_held(GenServer.server(), String.t(), String.t(), integer, term, keyword) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def decide_held(refusals, by, agent, hold, decision, opts \\ []) do
    with {:ok, wait} <- wait(opts),
         true <- (is_binary(agent) and is_integer(hold)) or {:refused, {:bad, :args}},
         true <- held_choice?(decision) or {:refused, {:bad, :decision}},
         denier = Keyword.get(opts, :denier, "The operator"),
         do:
           call(refusals, {:held, by, agent, hold, decision, wait, denier},
             timeout: wait + 2 * @timeout
           )
  end

  defp held_choice?(choice) when choice in [:allow, :allow_once], do: true
  defp held_choice?({:deny, message}), do: is_binary(message) and message != ""
  defp held_choice?(_decision), do: false

  @doc """
  Whether the held classifier's denial `call` can only be denied (F-665,
  `model/tla/DenyOnly.tla`): every choice of its prompt but a deny is refused by that
  choice's own check, from the call and from facts fixed before the hold. Such a hold never
  opens a prompt. This process settles it as soon as an `intake` cue names its account,
  through `decide_held/6`'s deny, as the actor `refusals`. `Prompts` leaves it out of every
  read by the same verdict.

  The other choices are `"allow"` and `"allow_once"` (F-660). The allow's check is
  `Rule.verdict/1`, then whether the call's rule was in force when the call was denied (F-588's
  `:classifier_holds`). Allow once's check is `Rule.once/1`, then whether the session is
  headless (a delegate's, which reads a hook's `ask` as a deny). So in an interactive session
  a call that only lacks a narrow rule, or that the classifier held under its rule, stays a
  prompt: allow once can answer it. The allow's checks of the agent's state
  (`:shared_directory`, `:tracked`, a rule still waiting on its read-back, …) can change while
  the hold waits, so they leave the prompt open. Allow once's `:pre_tool_use_not_held` is a
  fact of `Intake`, not of the call, so it is not read here either.

  `call` is `%{refusal_id, tool_name, tool_input, tool_input_cut, at}` (`at` the hold's time),
  `agent` the agent row of the call's session (nil when none), and `allowed` the rows of
  `allowed/3`'s table (`Table.allowed_rows/4`). Answers `{:deny_only, why}`, or `:open` when
  an allow or allow once could still answer it, or the hold has no live agent. `why` is the
  allow's refusal:

  - `:classifier_only` or `:input_cut`: `Rule.verdict/1`'s refusal, which `Rule.once/1` gives
    too. Nothing but a deny answers the call in any session.
  - `{:no_narrow_rule, reason}`: no rule an allow may write names the call. Deny-only only in
    a headless session.
  - `{:classifier_holds, rule_id}`: rule `rule_id`, the call's exact rule in the agent's
    file, was read back before the call was denied and was not removed by then. The
    classifier held the call under its rule, so an allow writes nothing and is refused.
    Deny-only only in a headless session.

      Refusals.deny_only(%{tool_name: "Bash", tool_input: ~s({"command":"node"}), at: 5},
        agent, [])
      #=> {:deny_only, :classifier_only}
  """
  @spec deny_only(map, map | nil, [map]) :: {:deny_only, term} | :open
  def deny_only(call, agent, allowed) do
    if agent == nil or Agents.ended?(agent) do
      :open
    else
      allow =
        case Rule.verdict(call) do
          {:refused, why} -> {:deny_only, why}
          {:ok, rule} -> holds(call, rule, agent, allowed)
        end

      # F-660: allow once is the third choice, so the hold is deny-only only when it is refused
      # too, from the call (`Rule.once/1`) or the session (a headless one reads `ask` as deny).
      if allow != :open and (Rule.once(call) != :ok or Agents.headless?(agent)),
        do: allow,
        else: :open
    end
  end

  defp holds(call, rule, agent, allowed) do
    with {:ok, cwd} <- cwd(agent),
         path = Settings.path(cwd),
         %{id: id} <-
           Enum.find(allowed, fn row ->
             row.file_path == path and row.rule == rule and row.refusal_id != call.refusal_id and
               is_integer(row.read_at) and is_integer(call.at) and row.read_at < call.at and
               (is_nil(row.removed_at) or row.removed_at > call.at)
           end) do
      {:deny_only, {:classifier_holds, id}}
    else
      _ -> :open
    end
  end

  @doc """
  Takes allowed rule `rule_id` out of its file as `by`, the same way (`Allow.tla`'s `Remove`):
  `{:ok, %{rule_id: id, removed_at: ms}}` once its session read the file back, or at once when
  its session no longer runs; `{:unknown, :no_read_back}` with none by `wait:`, the rule then
  out of the file and listed removed. A rule another live row of the same file names stays in
  the file. Refused `:not_found`, `:removed` (removed before) and `:waiting` (its allow still
  waits on its read-back).

      Refusals.remove_allowed(refusals, "operator", 3)
      #=> {:ok, %{rule_id: 3, removed_at: 1_796_029_200_000}}
  """
  @spec remove_allowed(GenServer.server(), String.t(), integer, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def remove_allowed(refusals, by, rule_id, opts \\ []) do
    with {:ok, wait} <- wait(opts),
         true <- is_integer(rule_id) or {:refused, {:bad, :rule_id}},
         do: call(refusals, {:remove, by, rule_id, wait}, timeout: wait + @timeout)
  end

  defp wait(opts) do
    case Keyword.get(opts, :wait, @read_back) do
      wait when is_integer(wait) and wait > 0 and wait <= 600_000 -> {:ok, wait}
      _ -> {:refused, {:bad, :wait}}
    end
  end

  @doc """
  The rules the operator's allows wrote, newest first, within `filter`: `limit:` (1 to
  #{@page}, #{@default_page} by default) and `agent:`. Each is `%{rule_id, agent, account,
  session_id, cwd, file_path, rule, refusal_id, tool_name, tool_input, by, at, state,
  removed}`: `state` the allow's (`waiting`, `ok`, `unknown`), `removed` nil or `%{by, at,
  state}` (`by` `framework` when its agent ended).
  """
  @spec allowed(GenServer.server(), keyword, keyword) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def allowed(refusals, filter \\ [], opts \\ []) do
    with {:ok, limit, agent} <- check(filter), do: call(refusals, {:allowed, limit, agent}, opts)
  end

  @doc "Hands it a transcripts', intake's or agent rows' cue. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(refusals, cue), do: GenServer.cast(refusals, {:cue, cue})

  @doc """
  The refusals, newest first, within `filter`: `limit:` (1 to #{@page}, #{@default_page} by
  default) and `agent:` (that agent's). Answers `{:ok, rows}`, `{:refused, {:bad, key}}`, or
  `{:unknown, reason}`.
  """
  @spec read(GenServer.server(), keyword, keyword) ::
          {:ok, [row]} | {:refused, term} | {:unknown, term}
  def read(refusals, filter \\ [], opts \\ []) do
    with {:ok, limit, agent} <- check(filter), do: call(refusals, {:read, limit, agent}, opts)
  end

  defp check(filter) do
    case Keyword.keyword?(filter) && Keyword.split(filter, [:limit, :agent]) do
      {kept, []} ->
        limit = Keyword.get(kept, :limit, @default_page)
        agent = Keyword.get(kept, :agent)

        cond do
          not (is_integer(limit) and limit in 1..@page) -> {:refused, {:bad, :limit}}
          not (is_nil(agent) or is_binary(agent)) -> {:refused, {:bad, :agent}}
          true -> {:ok, limit, agent}
        end

      {_, [{key, _} | _]} ->
        {:refused, {:bad, key}}

      false ->
        {:refused, {:bad, :filter}}
    end
  end

  defp call(refusals, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    GenServer.call(refusals, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_refusals}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @timeout)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    host = Keyword.fetch!(opts, :host)

    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, tdb} <- Transcripts.Table.open(Keyword.fetch!(opts, :transcripts_db)),
         {:ok, idb} <- Intake.Table.open(Keyword.fetch!(opts, :intake_db)),
         {:ok, agents} <- Agents.open(Keyword.fetch!(opts, :sessions_db), host) do
      s = %{
        host: host,
        db: db,
        tdb: tdb,
        idb: idb,
        agents: agents,
        notify: Keyword.get(opts, :notify, fn _ -> :ok end),
        bound: Keyword.get(opts, :tool_input_bound, @tool_input_bound),
        batch: Keyword.get(opts, :write_batch, @write_batch),
        acts: Keyword.get(opts, :acts),
        intake: Keyword.get(opts, :intake),
        mailbox: Keyword.get(opts, :mailbox),
        # {:allow | :remove, rule id} -> the caller waiting on it (nil after a restart) and its
        # deadline's timer.
        waits: %{},
        grant_wait: Keyword.get(opts, :grant_wait, @grant_wait),
        # F-691: a held denial's id -> its allow once's grant this process watches, %{agent,
        # refusal_id, name (of this grant, `nth/2`), tool, row (the message's Mailbox id, nil when it is not known), armed, ref}.
        grants: %{}
      }

      {:ok, s, {:continue, :all}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:all, s) do
    # Every fold of the host, a few at a time (F-826): a call that comes meanwhile is answered
    # between two of them, not after them all.
    case Enum.chunk_every(Transcripts.Table.ids(s.tdb, s.host), @start_folds) do
      [] -> :ok
      folds -> send(self(), {:take_start, folds})
    end

    # Each act a restart cut goes on by its row's own deadline, its caller gone.
    s =
      Enum.reduce(Table.allowed_rows(s.db, s.host, nil, nil), s, fn row, s ->
        cond do
          row.state == "waiting" ->
            arm(s, {:allow, row.id}, nil, row.deadline - now())

          row.remove_state == "waiting" ->
            arm(s, {:remove, row.id}, nil, row.remove_deadline - now())

          true ->
            s
        end
      end)

    unended(s)

    # A deny-only hold held while this process was down is settled now (F-665).
    {:noreply, s |> ended(:all) |> settle(:all)}
  end

  @impl true
  def handle_cast({:cue, %{topic: topic} = cue}, s) do
    ids = Map.get(cue, :ids)
    ids = if is_list(ids), do: ids, else: :all

    case String.split(topic, ":") do
      ["transcripts", host, _account] when host == s.host ->
        {:noreply, s |> taking({:take, ids}) |> repaid()}

      ["intake", host, account] when host == s.host ->
        step = &(&1 |> look(account) |> settle(account) |> grants(:spent))
        {:noreply, Skip.tick(__MODULE__, s, step) |> repaid()}

      ["mailbox"] when s.grants != %{} ->
        {:noreply, Skip.tick(__MODULE__, s, &grants(&1, {:delivered, ids})) |> repaid()}

      ["sessions", host] when host == s.host ->
        step = &(&1 |> ended(ids) |> sessions_over())
        {:noreply, Skip.tick(__MODULE__, s, step) |> repaid()}

      _ ->
        {:noreply, s}
    end
  end

  def handle_cast({:cue, _cue}, s), do: {:noreply, s}

  @impl true
  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request({:read, limit, nil}, _from, s),
    do: {:reply, {:ok, verdicts(Table.newest(s.db, s.host, limit, nil))}, s}

  defp handle_request({:read, limit, name}, _from, s) do
    agent =
      case Agents.get(s.agents, name) do
        %{} = row -> {name, row.account, row.session_id}
        nil -> {name, nil, nil}
      end

    {:reply, {:ok, verdicts(Table.newest(s.db, s.host, limit, agent))}, s}
  end

  defp handle_request({:allowed, limit, agent}, _from, s),
    do: {:reply, {:ok, Enum.map(Table.allowed_rows(s.db, s.host, limit, agent), &listed/1)}, s}

  # Allow.tla's Allow: every refusal first, with nothing written; then the act's row, the
  # rule's row and the write, in this one step of the rules' one writer.
  defp handle_request({:allow, by, agent, refusal_id, wait}, from, s) do
    with :ok <- parts(s),
         {:ok, refusal} <- refusal(s, agent, refusal_id),
         {:ok, row} <- live(s, agent, refusal),
         :ok <- not_denied(refusal) do
      write(s, by, agent, refusal, row, nil, wait, from)
    else
      other -> {:reply, other, s}
    end
  end

  # AllowOnce.tla's Again: every refusal first, with nothing written; then as the first press.
  defp handle_request({:again, by, agent, refusal_id}, _from, s) do
    with :ok <- parts(s),
         true <- s.intake != nil or {:refused, :no_intake},
         {:ok, name, hold} <- unused(s, agent, refusal_id, 1, nil),
         [row] <- Intake.Table.rows_by_id(s.idb, [hold]),
         {:ok, call} <- call_of(s, row),
         %{} = agent_row <- Agents.get(s.agents, agent),
         false <- session_over?(agent_row, call.session_id) && {:refused, :ended} do
      once(s, by, agent, call, agent_row, hold, name)
    else
      {word, _} = other when word in [:refused, :unknown] -> {:reply, other, s}
      _ -> {:reply, {:refused, :not_found}, s}
    end
  end

  # BlockedCall.tla's Decide for a denial: the hold is read first, and only a held one of the
  # agent's running session is decided.
  defp handle_request({:held, by, agent, hold, decision, wait, denier}, from, s) do
    with :ok <- parts(s),
         true <- s.intake != nil or {:refused, :no_intake},
         # The last press is cut: its act is freed or watched in a moment (`cut_press/2`).
         false <- match?(%{^hold => %{cut: _}}, s.grants) && {:refused, :press_again},
         {:ok, call} <- held(s, hold),
         {:ok, row} <- live(s, agent, call) do
      case decision do
        :allow -> write(s, by, agent, call, row, hold, wait, from)
        :allow_once -> once(s, by, agent, call, row, hold, call.refusal_id)
        {:deny, message} -> {:reply, deny_held(s, by, agent, call, hold, {denier, message}), s}
      end
    else
      other -> {:reply, other, s}
    end
  end

  defp handle_request({:remove, by, id, wait}, from, s) do
    with :ok <- parts(s),
         %{} = row <- Table.allowed(s.db, s.host, id) || {:refused, :not_found},
         true <- is_nil(row.removed_at) or {:refused, :removed},
         true <- row.state != "waiting" or {:refused, :waiting} do
      case remove(s, row, by, wait, from) do
        {:noreply, s} -> {:noreply, s}
        {answer, s} -> {:reply, answer, s}
      end
    else
      other -> {:reply, other, s}
    end
  end

  # The rule of call `refusal` (a refusal row, or a held denial's call with its `hold`): each
  # refusal first, with nothing written; then the act's row, the rule's row and the write.
  defp write(s, by, agent, refusal, row, hold, wait, from) do
    with {:ok, rule} <- Rule.verdict(refusal),
         {:ok, cwd} <- cwd(row),
         :ok <- alone(s, agent, cwd),
         {:ok, git} <- Settings.git(cwd),
         path = Settings.path(cwd),
         {:ok, _} <- Settings.read(path),
         :ok <- not_allowed(s, path, rule, refusal),
         refusal_id = refusal.refusal_id,
         detail = %{refusal_id: refusal_id, rule: rule, hold: hold},
         act_name = if(hold, do: "allow_held", else: "allow_action"),
         {:ok, act} <-
           Acts.claim(s.acts, by, agent, "allow:" <> refusal_id, act_name, detail: detail) do
      at = now()

      fields = %{
        host: s.host,
        agent: agent,
        account: refusal.account,
        session_id: refusal.session_id,
        cwd: cwd,
        file_path: path,
        rule: rule,
        refusal_id: refusal_id,
        tool_name: refusal.tool_name,
        tool_input: refusal.tool_input,
        by: by,
        at: at,
        deadline: at + wait,
        state: "waiting",
        act: act,
        hold: hold
      }

      id = Table.add_allowed(s.db, fields)

      with :ok <- Settings.exclude(git), :ok <- Settings.add(path, rule) do
        {:noreply, arm(s, {:allow, id}, from, wait)}
      else
        failed ->
          failed = unknown(failed)
          Table.update_allowed(s.db, id, state: "unknown")
          Acts.answered(s.acts, act, failed)
          {:reply, failed, s}
      end
    else
      {:in_force, allowed} -> {:reply, already(s, by, agent, refusal, hold, allowed), s}
      {:refused, _} = refused -> {:reply, refused, s}
      {:unknown, _} = unknown -> {:reply, unknown, s}
    end
  end

  # Allow.tla's PressAgain and BlockedCall.tla's PressAgain answering `already`: the call was
  # refused before its rule, in force, was read back, so its retry runs. The act is claimed and
  # nothing is written; the agent is told to retry by the notice, after the hold's `retry` when
  # the call is held. A hold that ended before its answer leaves the call undecided, as
  # `deny_held/6`'s does.
  defp already(s, by, agent, refusal, hold, allowed) do
    ok = {:ok, %{rule_id: allowed.id, rule: allowed.rule, already: true}}

    detail = %{
      refusal_id: refusal.refusal_id,
      rule: allowed.rule,
      hold: hold,
      rule_id: allowed.id
    }

    act_name = if(hold, do: "allow_held", else: "allow_action")
    key = "allow:" <> refusal.refusal_id

    with {:ok, act} <- Acts.claim(s.acts, by, agent, key, act_name, detail: detail) do
      sent =
        if hold,
          do: Intake.answer(s.intake, hold, :retry, by: by, timeout: @timeout),
          else: {:ok, :sent}

      answer =
        case sent do
          {:ok, :sent} ->
            case notify(s, agent, Words.allowed(refusal, allowed.rule), key, :now) do
              {:ok, _} -> ok
              {_, reason} -> {:unknown, {:notice, reason}}
            end

          {:refused, _} = refused ->
            {:free, refused}

          {_, reason} ->
            {:unknown, {:retry, reason}}
        end

      case answer do
        {:free, refused} ->
          Acts.settle(s.acts, act, :not_verified, answer: refused, free: true)
          refused

        answer ->
          Acts.answered(s.acts, act, answer)
          answer
      end
    end
  end

  # BlockedCall.tla's Decide, a deny: the claim, then the hold's answer, then the agent's notice.
  # `Intake.answer/4` is called from this process, bounded at 5 s (`@timeout`): `Intake` never
  # calls `Refusals` (it only casts cues), so the call cannot wait on itself. A hold that ended
  # between its read and its answer leaves the call undecided, so the claim is freed
  # (`Acts.settle/5`, F-231) and the call's refusal row may still be allowed (`LaterAllow`).
  # F-665: the framework's own deny of a deny-only hold also names its reason in the act's
  # detail, and tells the agent's parent once the hold answered (`DenyOnly.tla`'s
  # `ToldAfterDeny`).
  defp deny_held(s, by, agent, call, hold, {denier, message}, own \\ nil) do
    detail = %{refusal_id: call.refusal_id, hold: hold}
    detail = if own, do: Map.put(detail, :reason, elem(own, 0)), else: detail
    state = "allow:" <> call.refusal_id

    with {:ok, act} <- Acts.claim(s.acts, by, agent, state, "deny_held", detail: detail) do
      text = Words.denied(call, denier, message)

      case Intake.answer(s.intake, hold, :no_retry, by: by, timeout: @timeout) do
        {:ok, :sent} ->
          answer =
            with {:ok, _} <- notify(s, agent, text, "deny:" <> call.refusal_id, :now),
                 {:ok, _} <- tell_parent(s, agent, call, own) do
              {:ok, :denied}
            else
              {:parent, reason} -> {:unknown, {:parent_notice, reason}}
              {_, reason} -> {:unknown, {:notice, reason}}
            end

          Acts.answered(s.acts, act, answer)
          answer

        {:refused, _} = refused ->
          Acts.settle(s.acts, act, :not_verified, answer: refused, free: true)
          refused

        unknown ->
          Acts.answered(s.acts, act, unknown)
          unknown
      end
    end
  end

  # DenyOnly.tla's SettleClaim and SettleAnswer (F-665): each held denial of `account` (of
  # every account at the start) that can only be denied is denied now, as the operator's deny
  # is, with `refusals` its actor. A hold another decision claimed answers `already_claimed`
  # and is left to it. Each hold is a step (F-469).
  defp settle(%{acts: nil} = s, _account), do: s
  defp settle(%{mailbox: nil} = s, _account), do: s
  defp settle(%{intake: nil} = s, _account), do: s

  defp settle(s, account) do
    holds =
      for %{event: "PermissionDenied", hold: "held"} = row <-
            Intake.Table.waiting(s.idb, s.host),
          account == :all or row.account == account,
          do: row.id

    if holds == [] do
      s
    else
      # F-860d: `same_session?/2` takes only an agent that has not ended.
      agents = Agents.live(s.agents)
      allowed = Table.allowed_rows(s.db, s.host, nil, nil)

      Skip.steps(__MODULE__, s, holds, fn hold, s ->
        settle_one(s, hold, agents, allowed)
        s
      end)
      |> elem(1)
    end
  end

  defp settle_one(s, hold, agents, allowed) do
    with {:ok, call} <- held(s, hold),
         agent = Enum.find(agents, &same_session?(&1, call)),
         {:deny_only, why} <- deny_only(call, agent, allowed) do
      parent = if agent.kind == "delegate" and is_binary(agent.parent), do: agent.parent
      own = {{:deny_only, why}, parent}
      deny_held(s, @self, agent.name, call, hold, {"The framework", why_text(why)}, own)
    end
  end

  defp same_session?(row, call),
    do:
      row.account == call.account and row.session_id == call.session_id and
        not Agents.ended?(row)

  defp why_text(why), do: "only a deny can answer it: " <> because(why)

  defp because(:classifier_only),
    do: "auto mode's classifier reviews this tool or command whatever the rules allow"

  defp because(:input_cut), do: "its input is too long to show whole, so no rule names it"

  defp because({:no_narrow_rule, reason}),
    do: "no exact rule names it (#{reason}), and a wider one is not written"

  defp because({:classifier_holds, rule_id}),
    do: "the classifier denied it although its allow rule (rule #{rule_id}) was in force"

  # The agent's parent reads, once, what was denied and why, so it can start the delegate
  # afresh or change its brief. A main session has none: the agent's own notice is all.
  defp tell_parent(_s, _agent, _call, nil), do: {:ok, :none}
  defp tell_parent(_s, _agent, _call, {_reason, nil}), do: {:ok, :none}

  defp tell_parent(s, agent, call, {{:deny_only, why}, parent}) do
    text =
      "Your delegate #{agent}'s #{call.tool_name} call was denied at once, with no prompt: " <>
        "#{why_text(why)}. The call: #{Words.shown(call)}. It cannot " <>
        "run this way; start the delegate afresh or change its brief."

    {mod, server} = s.mailbox

    case mod.notify(server, parent, text,
           key: "deny_only:" <> call.refusal_id,
           from: agent,
           mode: :now,
           # F-1069: news. The parent can do nothing about this call.
           wake: :news,
           timeout: @timeout
         ) do
      {:ok, _} = ok -> ok
      {_, reason} -> {:parent, reason}
    end
  end

  # BlockedCall.tla's AllowOnce: the verdict from the call alone, then the claim, then the hold's
  # `retry` with the grant `Intake` stores beside it. Nothing is written to a settings file. A
  # headless session reads a hook's ask as a deny (F-659), so it is refused before the claim.
  #
  # F-691 (`AllowOnce.tla`): the `retry` alone is one line the agent may ignore, and agents are
  # told not to retry a denial. So the agent also gets a message that names the call and says to
  # repeat it now. The grant's window starts when that message is delivered (`Arm`), since the
  # agent may read it mid-turn, and its end is written for the closed prompt (`Close`).
  # `name` is the refusal's id, or `nth/2`'s for a grant given again: `Intake` then gives it with
  # no held call to answer.
  defp once(s, by, agent, call, row, hold, name) do
    detail = %{refusal_id: call.refusal_id, hold: hold, tool: call.tool_name}

    with :ok <- Rule.once(call),
         false <- Agents.headless?(row) && {:refused, :headless},
         {:ok, act} <-
           Acts.claim(s.acts, by, agent, "allow:" <> name, "allow_once", detail: detail) do
      grant = %{agent: agent, refusal_id: call.refusal_id, name: name, tool: call.tool_name}

      given =
        if first?(grant) do
          decision = {:retry_once, s.grant_wait}
          Intake.answer(s.intake, hold, decision, by: by, act: act, timeout: @timeout)
        else
          Intake.grant(s.intake, hold, {:again, act, s.grant_wait}, timeout: @timeout)
        end

      case given do
        {:ok, _} ->
          # `now` (F-1060): a `next_turn` message waits for the turn's end, past the grant's.
          {answer, msg} =
            case notify(s, agent, Words.once(call), "once:" <> name, :now) do
              {:ok, {:queued, id}} -> {{:ok, :allowed_once}, id}
              {_, reason} -> {{:unknown, {:notice, reason}}, nil}
            end

          Acts.answered(s.acts, act, answer)
          grant = grant |> Map.merge(%{row: msg, armed: false}) |> Map.merge(times(s, hold))
          {:reply, answer, watch_grant(s, hold, grant, s.grant_wait)}

        {:refused, _} = refused ->
          Acts.settle(s.acts, act, :not_verified, answer: refused, free: true)
          {:reply, refused, s}

        {:unknown, reason} ->
          # The act stays claimed until Intake says what became of the answer (`cut_press/2`).
          cut = Map.merge(grant, %{row: nil, armed: true, cut: act})
          {:reply, {:unknown, {:retry, reason}}, watch_grant(s, hold, cut, 0)}
      end
    else
      other -> {:reply, other, s}
    end
  end

  # The name of the call's `n`th grant, in the keys of its act, its end and its messages.
  defp nth(refusal_id, 1), do: refusal_id
  defp nth(refusal_id, n), do: "#{refusal_id}:#{n}"

  defp first?(grant), do: grant.name == grant.refusal_id

  # The name of the call's next grant and its hold, once each grant before it ended unused.
  defp unused(s, agent, refusal_id, n, hold) do
    name = nth(refusal_id, n)
    filter = [target: agent, state: ["allow:" <> name, "grant:" <> name]]

    with {:ok, rows} <- Acts.rows(s.acts, filter, timeout: @timeout) do
      act = Enum.find(rows, &(&1.state == "allow:" <> name))
      ended = Enum.find(rows, &(&1.state == "grant:" <> name))

      case {act, ended && JSON.decode!(ended.detail)["end"]} do
        {nil, _} when n == 1 -> {:refused, :not_allowed_once}
        {nil, _} -> {:ok, name, hold}
        {%{act: "allow_once"}, nil} -> {:refused, :grant_open}
        {%{act: "allow_once"}, "expired_unused"} -> unused(s, agent, refusal_id, n + 1, hold(act))
        {%{act: "allow_once"}, word} -> {:refused, {:grant_ended, word}}
        {%{actor: by}, _} -> {:refused, {:already_claimed, by}}
      end
    end
  end

  defp hold(act), do: JSON.decode!(act.detail)["hold"]

  # AllowOnce.tla's SessionEnds: no call of another session can use the grant. A row that names no
  # session yet ends nothing, and the account may change (`Moves`).
  defp session_over?(row, session) do
    row == nil or Agents.ended?(row) or
      (is_binary(row.session_id) and row.session_id != session)
  end

  defp sessions_over(s), do: Enum.reduce(Map.keys(s.grants), s, &session_over(&2, &1))

  # A grant that is `over` waits for its message alone already, and a cut press is watched first.
  defp session_over(s, hold) do
    with %{} = grant when not is_map_key(grant, :over) and not is_map_key(grant, :cut) <-
           s.grants[hold],
         [%{session_id: session}] <- Intake.Table.rows_by_id(s.idb, [hold]),
         true <- session_over?(Agents.get(s.agents, grant.agent), session) do
      grant = Map.merge(grant, %{over: true, why: "session_ended"})
      end_grant(put_in(s.grants[hold], grant), hold)
    else
      _ -> s
    end
  end

  # AllowOnce.tla's RefusalsRestarts (F-1020): the watch is in memory, so a start takes each allow
  # once whose end is not written. Each is a message of its own, so a call is answered between two.
  defp unended(s) when s.acts == nil or s.intake == nil or s.mailbox == nil, do: :ok

  defp unended(s) do
    case Acts.unended(s.acts, now() - @unended, timeout: @timeout) do
      {:ok, rows} ->
        Enum.each(rows, &send(self(), {:unended, &1}))

      {_, reason} ->
        Logger.error("Refusals: the open `allow_once` acts are not read: #{inspect(reason)}")
    end
  end

  defp watch_again(s, %{target: agent, detail: detail} = row) do
    case JSON.decode(detail || "") do
      {:ok, %{"hold" => hold, "refusal_id" => refusal} = kept}
      when is_integer(hold) and is_binary(refusal) ->
        "allow:" <> name = row.state
        grant = %{agent: agent, refusal_id: refusal, name: name, tool: kept["tool"]}
        grant = Map.merge(grant, %{row: nil, armed: true})

        # A row with no outcome is a press that was cut.
        if row.outcome,
          do: watch_given(s, hold, grant),
          else: cut_press(put_in(s.grants[hold], Map.put(grant, :cut, row.id)), hold)

      _ ->
        Logger.error("Refusals: allow once act #{row.id} names no hold, so its end is not known")
        s
    end
  end

  # Its message's row is not known, so it is not armed: it is watched to the deadline Intake has.
  # An Intake that gives no answer yet is asked again after the longest a message may take.
  defp watch_given(s, hold, grant) do
    case Intake.grant(s.intake, hold, :read, timeout: @timeout) do
      {:ok, %{deadline: deadline, until: until}} ->
        grant = Map.merge(grant, %{deadline: deadline, until: until})
        s |> watch_grant(hold, grant, deadline - now()) |> spent(hold) |> session_over(hold)

      {:refused, :no_grant} ->
        end_grant(put_in(s.grants[hold], grant), hold)

      _no_answer ->
        watch_grant(s, hold, grant, s.grant_wait)
    end
  end

  # AllowOnce.tla's Look (F-1020): the press was cut, or its answer not heard. Intake says what
  # became of it, and takes that answer no more, so the key may be freed. With no word of Intake it
  # stays claimed, and an intake cue or the timer asks again. The hold of a second grant was
  # answered by the first press, so only a grant that is there says that this act gave it.
  defp cut_press(s, hold) do
    %{cut: act} = grant = s.grants[hold]

    case Intake.void(s.intake, hold, act, timeout: @timeout) do
      {:ok, :given} ->
        sure = first?(grant) or times(s, hold) != %{}
        answer = if sure, do: {:ok, :allowed_once}, else: {:unknown, {:cut, :no_grant}}
        Acts.answered(s.acts, act, answer)
        watch_given(s, hold, Map.delete(grant, :cut))

      {:ok, none} ->
        Acts.settle(s.acts, act, :not_verified, reason: {:cut, none}, free: true)
        %{s | grants: Map.delete(s.grants, hold)}

      _no_answer ->
        watch_grant(s, hold, grant, s.grant_wait)
    end
  end

  # The grant's deadline and backstop, or neither when Intake did not say.
  defp times(s, hold) do
    case Intake.grant(s.intake, hold, :read, timeout: @timeout) do
      {:ok, times} -> Map.take(times, [:deadline, :until])
      _no_answer -> %{}
    end
  end

  # The grant's timer: at `after_ms` it is armed or ended (`grant_due/2`).
  defp watch_grant(s, hold, grant, after_ms) do
    ref = make_ref()
    Process.send_after(self(), {:grant, hold, ref}, max(after_ms, 0))
    put_in(s.grants[hold], Map.put(grant, :ref, ref))
  end

  # AllowOnce.tla's Arm and Close on a cue: `{:delivered, ids}` from Mailbox arms each grant whose
  # message is delivered and ends one whose message was given up; `:spent` from Intake ends each
  # grant that ran, and asks again what became of a cut press.
  defp grants(s, what) do
    Enum.reduce(s.grants, s, fn {hold, grant}, s ->
      case what do
        {:delivered, _} when is_map_key(grant, :over) -> end_grant(s, hold)
        {:delivered, :all} -> grant_due(s, hold, false)
        {:delivered, ids} -> if grant.row in ids, do: grant_due(s, hold, false), else: s
        :spent -> if grant[:cut], do: cut_press(s, hold), else: spent(s, hold)
      end
    end)
  end

  defp spent(s, hold) do
    case Intake.grant(s.intake, hold, :read, timeout: @timeout) do
      {:ok, %{spent: true}} -> end_grant(s, hold)
      {:refused, :no_grant} -> end_grant(s, hold)
      _ -> s
    end
  end

  # The message's state decides: delivered, or perhaps so, arms the grant once; one on its way
  # waits until `timer` (the delivery bound); a message given up, or none, ends the grant. An
  # armed grant ends at its timer, the deadline. The timer of a cut press asks what became of it.
  defp grant_due(s, hold, timer) do
    grant = s.grants[hold]

    case {grant.armed, message(s, grant.row)} do
      _ when is_map_key(grant, :over) -> end_grant(s, hold, is_map_key(grant, :last))
      {true, _} when is_map_key(grant, :cut) -> if timer, do: cut_press(s, hold), else: s
      {true, _} -> if timer, do: end_grant(s, hold, is_map_key(grant, :last)), else: s
      {false, :delivered} -> arm_delivered(s, hold, grant)
      {false, :on_its_way} -> if timer, do: end_grant(s, hold), else: s
      {false, :may_be_in} -> arm_grant(s, hold, grant)
      {false, :given_up} -> end_grant(s, hold)
    end
  end

  defp message(_s, nil), do: :given_up

  defp message(s, id) do
    {mod, server} = s.mailbox

    case mod.status(server, id, timeout: @timeout) do
      {:ok, %{status: "delivered"}} -> :delivered
      {:ok, %{status: status}} when status in ["queued", "sending"] -> :on_its_way
      {:ok, %{status: "unknown"}} -> :may_be_in
      {:ok, _} -> :given_up
      # Mailbox did not answer: the timer reads it again, and the end then is the bound's.
      _ -> :on_its_way
    end
  end

  # When the message was first read as delivered, for the log of the grant's end.
  defp arm_delivered(s, hold, grant) do
    grant = Map.put_new(grant, :delivered, System.monotonic_time(:millisecond))
    arm_grant(put_in(s.grants[hold], grant), hold, grant)
  end

  defp arm_grant(s, hold, grant) do
    case Intake.grant(s.intake, hold, :arm, timeout: @timeout) do
      {:ok, %{spent: true}} ->
        end_grant(s, hold)

      {:ok, %{deadline: deadline, until: until}} ->
        grant = Map.merge(grant, %{armed: true, deadline: deadline, until: until})
        watch_grant(s, hold, grant, deadline - now())

      {:refused, :no_grant} ->
        end_grant(s, hold)

      _unknown ->
        s
    end
  end

  # AllowOnce.tla's TakeBack, before Close (F-1060): the message says "repeat it now", so it is
  # taken back before the grant ends, and a stop between the two leaves no message without a
  # grant. One that went in meanwhile arms its grant. One that a transport has
  # moves an unspent grant's deadline on, and is looked at again before it comes. A
  # grant that is spent or lost is `over`: it only waits for that message, which may be due again,
  # to its deadline at most. Each mailbox cue looks again. So does one whose session ended. A Mailbox
  # that says nothing moves no deadline on: the grant ends at the one it has (F-1078, `Mute`).
  defp end_grant(s, hold, last \\ false) do
    grant = s.grants[hold]
    over = is_map_key(grant, :over)

    case take_back(s, grant) do
      :taken_back ->
        close_grant(put_in(s.grants[hold], Map.put_new(grant, :why, "not_delivered")), hold, last)

      :may_be_in when grant.armed or over ->
        close_grant(s, hold, last)

      how ->
        moves = how != :silent and not over
        answer = Intake.grant(s.intake, hold, if(moves, do: :arm, else: :read), timeout: @timeout)
        times = with {:ok, times} <- answer, do: Map.take(times, [:deadline, :until])
        grant = if is_map(times), do: Map.merge(grant, times), else: grant
        left = Map.get(grant, :deadline, 0) - now()

        case answer do
          {:ok, %{spent: false, deadline: deadline, until: until}} when moves ->
            still = if how == :may_be_in, do: 0, else: div(until - deadline, 2)
            grant = if how == :may_be_in, do: %{grant | armed: true}, else: grant
            watch_grant(s, hold, grant, left - still)

          {:ok, %{spent: false}} when not over and left > 0 ->
            watch_grant(s, hold, grant, left)

          _spent_or_over when how != :may_be_in and left > 0 and not last ->
            watch_grant(s, hold, Map.put(grant, :over, true), left)

          _ ->
            silent = how == :silent and not grant.armed
            grant = if silent, do: Map.put_new(grant, :why, "mailbox_silent"), else: grant
            close_grant(put_in(s.grants[hold], grant), hold, last)
        end
    end
  end

  # By its key, which a restart of this process knows too.
  defp take_back(s, grant) do
    {mod, server} = s.mailbox

    case mod.take_back(server, "once:" <> grant.name, "its allow once ended", timeout: @timeout) do
      {:ok, :taken_back} -> :taken_back
      {:refused, :no_message} -> :taken_back
      {:refused, why} when why in [:delivered, :unknown] -> :may_be_in
      {:refused, :on_its_way} -> :on_its_way
      _no_answer -> :silent
    end
  end

  # AllowOnce.tla's Close: the grant is ended in Intake. One whose `allow` is on its way is not yet
  # (F-1020): Intake's cue of that answer's end, or the grant's deadline, comes back here. A grant
  # Intake no longer has (a restart of Intake) ends `unknown`, never a guess. So does one whose end
  # Intake did not answer, but only with the `last` ask.
  defp close_grant(s, hold, last) do
    grant = s.grants[hold]

    case Intake.grant(s.intake, hold, :end, timeout: @timeout) do
      {:refused, {:answering, deadline}} ->
        watch_grant(s, hold, %{grant | armed: true}, deadline - now())

      {:unknown, _} when not last and is_map_key(grant, :until) ->
        ask_again(s, hold, %{grant | armed: true})

      {:ok, ended} when ended != :unknown ->
        write_end(s, hold, :verified, Atom.to_string(ended))

      _unknown ->
        tell_unknown(s, grant)
        write_end(s, hold, :unknown, "unknown")
    end
  end

  # AllowOnce.tla's Unheard (F-1020): Intake keeps the grant's word until its backstop. So the end is
  # asked again on an intake cue, at the deadline, and last while an answer can still come before
  # the backstop.
  defp ask_again(s, hold, grant) do
    now = now()

    if now < grant.deadline,
      do: watch_grant(s, hold, grant, grant.deadline - now),
      else: watch_grant(s, hold, Map.put(grant, :last, true), grant.until - @timeout - now)
  end

  # AllowOnce.tla's Write. The end is a fact in Acts, keyed by the grant's name so it is written
  # once. Only the first names the prompt it closes, which goes on saying how that one ended.
  defp write_end(s, hold, outcome, word) do
    grant = s.grants[hold]
    detail = %{refusal_id: grant.refusal_id, hold: hold, end: word}
    detail = if first?(grant), do: Map.put(detail, :prompt, "denied:#{hold}"), else: detail

    # Beside the word, so a reader that knows only the words still reads one (F-1060).
    detail =
      if word == "expired_unused" and grant[:why],
        do: Map.put(detail, :why, grant.why),
        else: detail

    Acts.record(s.acts, @self, grant.agent, :grant_end, outcome, [detail: detail],
      state: "grant:" <> grant.name
    )

    Logger.info("Refusals: the allow once of #{grant.name} ended #{word}, #{since(grant)}")
    %{s | grants: Map.delete(s.grants, hold)}
  end

  # The person's notice of an unknown end, before the end is written: a restart between the two
  # sends it again under its key, which Mailbox stores once. Mailbox takes nothing for the operator,
  # so the main session above the agent is asked to push it. A main that takes none leaves the
  # card's `unknown` alone.
  defp tell_unknown(s, grant) do
    grants = Grants.new(fn -> Agents.read_edges(s.agents) end)

    told =
      with {:ok, %{main: main}} <- Grants.main_of(grants, grant.agent) do
        {mod, server} = s.mailbox

        mod.notify(server, main, Words.may_not_have_run(grant.agent, grant.tool),
          key: "once_unknown:" <> grant.name,
          kind: :notify,
          mode: :now,
          timeout: @timeout
        )
      end

    with {word, reason} when word != :ok <- told do
      Logger.warning(
        "Refusals: no main session was told that the allow once of #{grant.refusal_id} ended " <>
          "unknown: #{inspect(reason)}"
      )
    end
  end

  defp since(%{delivered: at}),
    do: "#{System.monotonic_time(:millisecond) - at} ms after its message was delivered"

  defp since(_grant), do: "its message not seen delivered"

  # A held `PermissionDenied` row of this host, as the call it holds.
  defp held(s, id) do
    case Intake.Table.rows_by_id(s.idb, [id]) do
      [%{hold: "held"} = row] -> call_of(s, row)
      _ -> {:refused, :not_held}
    end
  end

  # The call of a `PermissionDenied` row of this host, held or over.
  defp call_of(s, row) do
    with %{event: "PermissionDenied"} <- row,
         true <- row.host == s.host,
         {:ok, %{"tool_use_id" => tool_use_id} = event} when is_binary(tool_use_id) <-
           JSON.decode(row.data || "") do
      {input, cut} = bounded(event["tool_input"], s.bound)

      {:ok,
       %{
         refusal_id: "refusal:#{row.account}:#{row.session_id}:#{tool_use_id}",
         account: row.account,
         session_id: row.session_id,
         subagent: if(is_binary(event["agent_id"]), do: event["agent_id"]),
         at: row.held_at || row.written_at,
         tool_name: event["tool_name"],
         tool_input: input,
         tool_input_cut: cut
       }}
    else
      _ -> {:refused, :not_held}
    end
  end

  defp bounded(nil, _bound), do: {nil, false}

  defp bounded(input, bound) do
    case JSON.encode!(input) do
      json when byte_size(json) <= bound -> {json, false}
      json -> {Transcripts.Fold.cut(json, bound), true}
    end
  end

  defp notify(s, agent, text, key, mode) do
    {mod, server} = s.mailbox
    mod.notify(server, agent, text, key: key, mode: mode, timeout: @timeout)
  end

  @impl true
  def handle_info({:grant, hold, ref}, s) do
    case s.grants[hold] do
      %{ref: ^ref} -> {:noreply, grant_due(s, hold, true)}
      _ -> {:noreply, s}
    end
  end

  def handle_info({:unended, row}, s), do: {:noreply, watch_again(s, row)}

  def handle_info({:deadline, key}, s) do
    case s.waits[key] do
      %{} -> {:noreply, s |> look_one(key) |> expire(key)}
      nil -> {:noreply, s}
    end
  end

  # An owed take, sent again by `Skip.repay/1`, and the start's read of every fold.
  def handle_info({:take, _} = take, s), do: {:noreply, taking(s, take)}
  def handle_info({:take_start, _} = take, s), do: {:noreply, taking(s, take)}

  # A take that meets a busy store is owed whole: its next run reads what it wrote as written.
  # The start's next folds are sent only after this message's take, so they are sent once.
  defp taking(s, {:take, ids} = message), do: Skip.owe(__MODULE__, s, message, &take(&1, ids))

  defp taking(s, {:take_start, [folds | rest]} = message) do
    Skip.owe(__MODULE__, s, message, fn s ->
      s = take(s, folds)
      if rest != [], do: send(self(), {:take_start, rest})
      s
    end)
  end

  # The owed takes go again after a cue that met no busy store, so a held store is not met twice
  # per cue.
  defp repaid(s), do: if(Skip.count(s).streak == 0, do: Skip.repay(s), else: s)

  defp parts(%{acts: nil}), do: {:refused, :no_acts}
  defp parts(%{mailbox: nil}), do: {:refused, :no_mailbox}
  defp parts(_s), do: :ok

  # The refusal, of this agent: its row names it, or names none and is its current session's.
  defp refusal(s, agent, refusal_id) do
    with %{own: false} = r <- Table.get(s.db, s.host, refusal_id),
         row = Agents.get(s.agents, agent),
         true <-
           r.agent == agent or
             (is_nil(r.agent) and row != nil and row.account == r.account and
                row.session_id == r.session_id) do
      {:ok, r}
    else
      _ -> {:refused, :not_found}
    end
  end

  # Allow.tla's Allow takes a running session: the agent's row, not ended, on the same session.
  defp live(s, agent, refusal) do
    case Agents.get(s.agents, agent) do
      nil ->
        {:refused, :not_found}

      row ->
        if Agents.ended?(row) or row.account != refusal.account or
             row.session_id != refusal.session_id,
           do: {:refused, :ended},
           else: {:ok, row}
    end
  end

  # A deny rule's text (`pXt`, F-382's new-5): deny rules are checked first, so no allow rule
  # lets the call through. A mode's refusal says more after "denied".
  defp not_denied(%{kind: "permission-rule", reason: reason}) when is_binary(reason) do
    if reason =~ ~r/\APermission to use .+ has been denied\.\z/s,
      do: {:refused, :denied_by_rule},
      else: :ok
  end

  defp not_denied(_refusal), do: :ok

  # Each row with the verdict an allow of it answers before it reads any state, in the order
  # the allow checks it: a deny rule's refusal first, then the rule.
  defp verdicts(rows) do
    for row <- rows do
      verdict = with :ok <- not_denied(row), do: Rule.verdict(row)
      # The transcript shows a refusal once its call is over, so no subagent waits in it.
      Map.merge(row, %{rule: verdict, allow_reaches: Words.reaches(row.subagent, false)})
    end
  end

  defp cwd(%{cwd: "/" <> _ = cwd}), do: {:ok, cwd}
  defp cwd(_row), do: {:refused, :no_worktree}

  # F-382's new-2: a rule in a directory reaches every session there. A session with no
  # directory is refused `:no_worktree` by `cwd/1` before this, as before F-860d, so `cwd` is
  # a path, and two sessions with no directory never share one.
  defp alone(s, agent, cwd) when is_binary(cwd) do
    shared =
      Enum.any?(Agents.at_cwd(s.agents, cwd), &(&1.name != agent and Agents.active?(&1)))

    if shared, do: {:refused, :shared_directory}, else: :ok
  end

  defp unknown({:unknown, _} = unknown), do: unknown
  defp unknown(other), do: {:unknown, other}

  # Allow.tla's Remove: the act's row, the removal's fields, then the write. While the session
  # runs the removal waits for its read-back; once it no longer does, nothing reads the file.
  defp remove(s, row, by, wait, from) do
    detail = %{rule_id: row.id, rule: row.rule}

    with {:ok, act} <-
           Acts.claim(s.acts, by, row.agent, "remove:#{row.id}", "remove_allowed", detail: detail) do
      at = now()
      reads = running?(s, row)
      state = if reads, do: "waiting", else: "ok"

      Table.update_allowed(s.db, row.id,
        removed_at: at,
        removed_by: by,
        remove_act: act,
        remove_state: state,
        remove_deadline: at + wait
      )

      case drop(s, row) do
        :ok when reads ->
          {:noreply, arm(s, {:remove, row.id}, from, wait)}

        :ok ->
          answer = {:ok, %{rule_id: row.id, removed_at: at}}
          Acts.answered(s.acts, act, answer)
          {answer, s}

        failed ->
          failed = unknown(failed)
          Table.update_allowed(s.db, row.id, remove_state: "unknown")
          Acts.answered(s.acts, act, failed)
          {failed, s}
      end
    else
      other -> {other, s}
    end
  end

  # F-385's new-5: the file holds a text once, so writing it again changes nothing, Claude Code
  # posts no `ConfigChange`, and the act could only expire. The live row that wrote it answers.
  # F-588: once that row was read back, the press is decided by when the call was refused. A
  # refusal after the read-back's post came while the session applied the rule (it applies a
  # change before it posts), so the classifier holds the call. One before it may be the same
  # call refused before the rule applied: `in_force`, and its retry runs. The call the row
  # allowed is `in_force` too, and its claim answers that it was decided. Both times are the
  # host's wall-clock ms: the transcript's, or the hold's, and the post's receipt.
  # F-389's new-2: while a removal of the text still waits on its read-back, Claude Code may
  # fold that write and this one into one change, and one post would read back both; the
  # removal answers until it settles.
  defp not_allowed(s, path, rule, refusal) do
    rows =
      s.db
      |> Table.allowed_rows(s.host, nil, nil)
      |> Enum.filter(&(&1.file_path == path and &1.rule == rule))

    live = Enum.filter(rows, &is_nil(&1.removed_at))
    removing = Enum.filter(rows, &(&1.removed_at != nil and &1.remove_state == "waiting"))

    case {List.last(live), List.last(removing)} do
      {%{read_at: read} = row, _} when is_integer(read) ->
        if refusal.refusal_id != row.refusal_id and is_integer(refusal.at) and refusal.at > read,
          do: {:refused, :classifier_holds},
          else: {:in_force, row}

      {%{id: id}, _} ->
        {:refused, {:allowed, id}}

      {nil, %{id: id}} ->
        {:refused, {:removing, id}}

      {nil, nil} ->
        :ok
    end
  end

  # The rule's text leaves the file unless another live row of that file names it.
  defp drop(s, row) do
    kept =
      Enum.any?(Table.allowed_rows(s.db, s.host, nil, nil), fn r ->
        r.id != row.id and is_nil(r.removed_at) and r.file_path == row.file_path and
          r.rule == row.rule
      end)

    if kept, do: :ok, else: Settings.drop(row.file_path, row.rule)
  end

  defp running?(s, row) do
    case Agents.get(s.agents, row.agent) do
      nil -> false
      a -> not Agents.ended?(a) and a.account == row.account and a.session_id == row.session_id
    end
  end

  defp arm(s, key, from, wait) do
    timer = Process.send_after(self(), {:deadline, key}, max(wait, 0))
    s = %{s | waits: Map.put(s.waits, key, %{from: from, timer: timer})}
    look_one(s, key)
  end

  # On an intake cue of `account`: each act waiting on a session of it looks for its read-back.
  # Each key is a step (F-469): its write comes before its answer, so a busy store stops the
  # look there and keeps the acts answered before it.
  defp look(s, account) do
    Skip.steps(__MODULE__, s, Map.keys(s.waits), fn {_, id} = key, s ->
      case Table.allowed(s.db, s.host, id) do
        %{account: ^account} -> look_one(s, key)
        _ -> s
      end
    end)
    |> elem(1)
  end

  # Allow.tla's ReadsBack: a ConfigChange of the session, naming the file, after the act wrote.
  defp look_one(s, {kind, id} = key) do
    with %{} <- s.waits[key],
         row = Table.allowed(s.db, s.host, id),
         since = if(kind == :allow, do: row.at, else: row.removed_at),
         {:ok, posts} <-
           Intake.Table.config_changes(s.idb, s.host, row.account, row.session_id, since, 200),
         physical = is_binary(row.file_path) and PhysicalPath.resolve(row.file_path),
         resolved = resolve_posted(posts, physical),
         %{at: read} <-
           Enum.find(posts, &same_file?(&1.file_path, row.file_path, physical, resolved)) do
      read_back(s, key, row, read)
    else
      _ -> s
    end
  end

  # Allow.tla's AllowRead then Notice: the notice is stored once, under the rule's key, and only
  # then does the act answer ok. BlockedCall.tla's Retry: a held denial's hold is answered `retry`
  # first. Claude Code's line for it names no person, and an agent told to stop at a denial stops
  # there, so the notice follows (F-1073), and only an answer that was sent has one.
  # `Intake.answer/4` is called from this process, bounded at 5 s (`@timeout`), as
  # `deny_held/6`'s is.
  defp read_back(s, {:allow, id} = key, row, read) do
    text = Words.allowed(Map.put(row, :subagent, subagent(s, row)), row.rule)

    answer =
      with {:ok, _} <- retry(s, row),
           {:ok, _} <- notify(s, row.agent, text, "allow:#{id}", :now) do
        {:ok, %{rule_id: id, rule: row.rule}}
      else
        {:retry, reason} -> {:unknown, {:retry, reason}}
        {_, reason} -> {:unknown, {:notice, reason}}
      end

    state = if row.hold || match?({:ok, _}, answer), do: "ok", else: "unknown"
    Table.update_allowed(s.db, id, state: state, read_at: read)
    Acts.answered(s.acts, row.act, answer)
    done(s, key, answer)
  end

  defp read_back(s, {:remove, id} = key, row, _read) do
    answer = {:ok, %{rule_id: id, removed_at: row.removed_at}}
    Table.update_allowed(s.db, id, remove_state: "ok")
    Acts.answered(s.acts, row.remove_act, answer)
    done(s, key, answer)
  end

  defp retry(_s, %{hold: nil}), do: {:ok, :not_held}

  defp retry(s, %{hold: hold, by: by}) do
    case Intake.answer(s.intake, hold, :retry, by: by, timeout: @timeout) do
      {:ok, :sent} = sent -> sent
      {_, reason} -> {:retry, reason}
    end
  end

  # The allow's row does not keep whose call it was. The hold does while it waits, and the
  # refusal's row after it, which a held call has not yet.
  defp subagent(s, %{hold: nil} = row) do
    refusal = Table.get(s.db, s.host, row.refusal_id)
    refusal && refusal.subagent
  end

  defp subagent(s, %{hold: hold}) do
    with {:ok, call} <- held(s, hold), do: call.subagent, else: (_ -> nil)
  end

  # A session names its local settings by its own working directory, which is physical, and the
  # row by the one its agent records, which may go through a symlink (F-457). A post matches
  # when it names the recorded path as written, or the same physical path. The recorded path and
  # each distinct posted path are resolved once per look, as a look reads up to 200 posts (F-460).
  defp same_file?(path, path, _physical, _resolved), do: true

  defp same_file?(posted, _recorded, {:ok, physical}, resolved),
    do: Map.get(resolved, posted) == {:ok, physical}

  defp same_file?(_posted, _recorded, _physical, _resolved), do: false

  defp resolve_posted(posts, {:ok, _physical}) do
    posts
    |> Enum.map(& &1.file_path)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Map.new(&{&1, PhysicalPath.resolve(&1)})
  end

  defp resolve_posted(_posts, _physical), do: %{}

  # Allow.tla's AllowExpire and RemoveExpire: no read-back by the deadline, and no notice.
  defp expire(s, {kind, id} = key) do
    case s.waits[key] do
      nil ->
        s

      _ ->
        row = Table.allowed(s.db, s.host, id)
        answer = {:unknown, :no_read_back}

        if kind == :allow do
          give_up(s, row)
          Table.update_allowed(s.db, id, state: "unknown")
          Acts.answered(s.acts, row.act, answer)
        else
          Table.update_allowed(s.db, id, remove_state: "unknown")
          Acts.answered(s.acts, row.remove_act, answer)
        end

        done(s, key, answer)
    end
  end

  # BlockedCall.tla's GiveUp (F-500): a held denial's approval with no read-back answers its
  # hold no retry now, so the call is not kept waiting, and its prompt open but decided, until
  # the hold's deadline. A session started before its hooks named `ConfigChange` never reads a
  # rule back. A hold that ended already (its deadline, a restart, the session's end) refuses
  # the answer, which changes nothing: the act is unknown either way.
  defp give_up(%{intake: intake}, %{hold: hold, by: by}) when is_integer(hold),
    do: Intake.answer(intake, hold, :no_retry, by: by, timeout: @timeout)

  defp give_up(_s, _row), do: :ok

  defp done(s, key, answer) do
    %{from: from, timer: timer} = s.waits[key]
    Process.cancel_timer(timer)
    if from, do: GenServer.reply(from, answer)
    %{s | waits: Map.delete(s.waits, key)}
  end

  # F-382's new-3: an agent that ended has its rules removed, each as an act of the framework's.
  # An allow still waiting expires first, since its session will read nothing more.
  defp ended(%{acts: nil} = s, _ids), do: s

  defp ended(s, ids) do
    names = MapSet.new(Agents.ended_names(s.agents, ids))

    if MapSet.size(names) == 0 do
      s
    else
      # Each expiry and each removal is a step (F-469): a busy store stops there and keeps the
      # acts answered and the waits armed before it.
      acts =
        for row <- Table.allowed_rows(s.db, s.host, nil, nil),
            MapSet.member?(names, row.agent),
            act <-
              [{:allow, row.id}, {:remove, row.id}] ++ if(row.removed_at, do: [], else: [row]),
            do: act

      Skip.steps(__MODULE__, s, acts, fn
        {_kind, _id} = key, s -> expire(s, key)
        row, s -> elem(remove(s, Table.allowed(s.db, s.host, row.id), @framework, 0, nil), 1)
      end)
      |> elem(1)
    end
  end

  defp listed(row) do
    removed =
      if row.removed_at,
        do: %{by: row.removed_by, at: row.removed_at, state: row.remove_state}

    row
    |> Map.take(~w(agent account session_id cwd file_path rule refusal_id tool_name tool_input
                   by at state)a)
    |> Map.merge(%{rule_id: row.id, removed: removed})
  end

  defp now, do: System.os_time(:millisecond)

  # Every refusal of the rows the cue names becomes a row once; the framework's own are kept,
  # `own`, so no later read takes one for a refusal. A plain read finds the ones written, and
  # only the rest are built and written, a batch a transaction, each cued after its commit
  # (F-826). A row once written is never built again, so its `own` is the one its first write
  # read, as before.
  defp take(s, ids) do
    folds = Transcripts.Table.refusals(s.tdb, s.host, ids)

    written =
      Table.written(
        s.db,
        s.host,
        for(f <- folds, r <- f.refusals, do: refusal_id(f.account, f.session_id, r.id))
      )

    missing =
      for %{account: account, session_id: sid, refusals: refusals} <- folds,
          new = Enum.reject(refusals, &(refusal_id(account, sid, &1.id) in written)),
          new != [],
          do: {account, sid, new}

    if missing != [], do: write(s, missing)
    s
  end

  defp write(s, missing) do
    sids = for {_account, sid, _refusals} <- missing, do: sid
    owners = Agents.in_sessions(s.agents, sids)
    names = Map.new(owners, &{{&1.account, &1.session_id}, &1.name})

    rows =
      for {account, sid, refusals} <- missing,
          own = Intake.Table.denied(s.idb, s.host, account, sid, Enum.map(refusals, & &1.id)),
          r <- refusals,
          do: row(s, account, sid, names[{account, sid}], r, MapSet.member?(own, r.id))

    for batch <- Enum.chunk_every(rows, s.batch) do
      case Table.add(s.db, s.host, batch, System.os_time(:millisecond)) do
        [] -> :ok
        added -> s.notify.(%{topic: "refusals:#{s.host}", ids: added})
      end
    end
  end

  defp refusal_id(account, sid, tool_use_id), do: "refusal:#{account}:#{sid}:#{tool_use_id}"

  defp row(s, account, sid, agent, r, own) do
    {input, cut} =
      case r.tool_input do
        nil -> {nil, nil}
        json when byte_size(json) <= s.bound -> {json, r.tool_input_cut}
        json -> {Transcripts.Fold.cut(json, s.bound), true}
      end

    %{
      refusal_id: refusal_id(account, sid, r.id),
      account: account,
      session_id: sid,
      tool_use_id: r.id,
      agent: agent,
      subagent: r.agent,
      tool_name: r.tool_name,
      tool_input: input,
      tool_input_cut: cut,
      reason: r.reason,
      kind: r.kind,
      at: r.at,
      own: own
    }
  end
end
