defmodule CodingAgentFramework.Intake do
  @moduledoc """
  Where Claude Code's hook events reach the framework, on the node's own host: the one writer
  of `CodingAgentFramework.Intake.Table`, and the holder of each hook that waits.
  `model/tla/Intake.tla` models it, and comments name the spec's actions where the code does
  them.

  The library starts no process. The embedding app starts one `Intake` per instance and serves
  `CodingAgentFramework.Intake.Plug` on 127.0.0.1 with a server of its choice, such as Bandit:

      children = [
        {CodingAgentFramework.Intake, db: "/srv/caf/intake.db", host: "laptop", name: MyApp.Intake},
        {Bandit, ip: {127, 0, 0, 1}, port: 4790,
         plug: {CodingAgentFramework.Intake.Plug, intake: MyApp.Intake, secret: secret}}
      ]

  and `CodingAgentFramework.Accounts.prepare/3` with `intake: %{port: 4790, secret: secret}`
  writes the hooks that post there (`hooks/4`), with `tools: [:pre_tool_use]` for each tool
  callback the app gives, and with `:session_start` the start's command hook (`start_hook/4`). The secret is the home's, kept across starts (`secret/1`), so a
  session held across a restart still posts with the one the plug takes.

  - An event's row is written, then the plug answers 200 with an empty body. A second post of
    one key (`CodingAgentFramework.Intake.Event`) writes no second row.
  - A hook that waits is a hold (`model/tla/Hold.tla`), one structure for every kind: its row
    is written `held` and its request stays open. A decision moves the row `deciding`, goes out
    as the response, and the row is then `answered`. At the kind's deadline, or for a pass, the
    response is an empty body and the row `expired` or `passed`. Exactly one response goes out,
    and a decision after it is dropped. A request that closes first settles its row: `held`
    becomes `lost` and `deciding` becomes `unknown`, since its decision may have gone out; when
    this process starts, it settles the rows the last one left the same way. A stop drains
    first (`drain/2`, `CodingAgentFramework.Intake.Drain`): each held request gets a pass and
    its row says `passed`, so none is left `held` for the next start. The kinds differ
    only in their decider, deadline and response:
  - `PermissionRequest`: decided by `answer/4`, which names the row; deadline `deadline:`, 570 s
    by default, before the hook's 600 s timeout. The dialog stays on the screen for a person.
  - `PermissionDenied` (F-490d): the auto mode classifier's denial of a call, which Claude Code
    awaits inside the call before the model reads the denial. Decided by `answer/4`: `:retry`
    adds Claude Code's line that the call may be tried again, and `:no_retry` adds nothing;
    deadline `deadline:` as a `PermissionRequest`'s, under the same 600 s timeout, where the
    empty body lets the denial stand. Claude Code ignores `retry` for a denial with no verdict
    (the classifier could not run), which its post does not tell apart.
  - `PreToolUse`: decided by the app's `pre_tool_use:` callback, in a process of its own;
    deadline `tool_deadline:`, 5 s by default, under the hook's 10 s timeout. `:pass`, a crash,
    an exit or a value that is not a decision is a pass. A decision's row has the actor `app`,
    and a second post of the call's key answers the row's decision again, or an empty body.
    The callback corrects a call rather than refusing it where it can (F-169): `{:allow,
    updated_input: map, additional_context: text}` runs the call with the input it gives, and
    `{:deny, reason, additional_context: text}` refuses it; each key is optional. `{:pass,
    updated_input: map, additional_context: text}` corrects the call and leaves the decision to
    Claude Code's own permission rules, as a pass does (measured on 2.1.322, F-180). The context is
    added to what the agent reads next, at most 10,000 characters, and is best written as facts
    ("`land` runs the gates"), not orders. A correction is a decision as any other: its row has
    the response it sent, the input included. An answer out of shape (a longer context, an
    input that is not a map, a key it does not know, or a value that does not encode as JSON:
    an input holding a tuple or a pid, a text that is not UTF-8, F-201) is a pass, never a
    crash, and its row's `problem` names why: `["context_too_long", length]` or `["bad_answer",
    key]` (`"reason"` for a deny's reason).
  - `PostToolUse` (F-197): decided by the app's `post_tool_use:` callback, in a process of its
    own, with `tool_deadline:` as `PreToolUse`'s, under the same 10 s timeout. `{:replace,
    response}`, `response` a map of the tool's own response shape (the `tool_response` the
    event carries, such as `%{"stdout" => …, "stderr" => "", "interrupted" => false, "isImage"
    => false}` for `Bash`), answers `updatedToolOutput` with it, and the model reads it in place
    of the tool's output. `{:context, text}` (F-201) answers `additionalContext`, a note on the
    call it is about, at most 10,000 characters as `PreToolUse`'s: measured on 2.1.322 with
    `Bash`, from a command hook and from an `http` hook alike, the model reads it on that call
    as "PostToolUse:Bash hook additional context: <text>", and the tool's output is unchanged.
    `{:replace, response, context: text}` sends both. Anything else is a pass; a replacement
    that is not a map, or not JSON, is a pass whose row's `problem` is `["bad_answer",
    "replace"]`, and a context out of shape names it as `PreToolUse`'s does. Measured on 2.1.322
    with `Bash`: a command hook's object is read, as is an `http` hook's body; a string is
    ignored; an `http` hook past its `timeout` leaves the output unchanged and the turn goes on.
    `updatedMCPToolOutput` and an `Edit`'s output were not measured. A replacement's row has
    the actor `app`, the response it sent, and as `data` the tool's name and `tool_use_id`. With
    no callback and no `tool_context:` a `PostToolUse` is not held.

    With `tool_context:` (F-458, `Delivery.tla`'s tool context steps) every `PostToolUse` is
    held, and the `now` rows queued to the agent go in the answer's context, after the
    callback's own and within the same 10,000 characters: a pass becomes `{:context, text}`,
    the output unchanged,
    and a replacement keeps its output. The call has run, so rows sent during a long call go in
    as it ends, and no permission decision stands beside the context. A subagent's tool call
    (its body names an `agent_id`) carries none, nor does an answer out of shape. They are
    taken only while at least 500 ms of the hold's deadline is left. The take marks them
    sending; the plug's `written/3` settles them delivered. An end of the hold before its
    answer was handed to the plug (a release, its deadline, a drain, an answer that came late)
    puts them back, queued for the next turn. A plug that ends after it was handed the answer
    makes them unknown: the answer may have gone in, and the row's mark in the transcript
    settles it. A take that raised or did not answer `{:ok, _}` is the row's `problem`,
    `["tool_context", …]`, and the answer goes without rows.
  - A tool call's row keeps `data` empty until a decision is taken: `Transcripts` holds the
    tool's input and output.
  - `ConfigChange` (F-384) is recorded, never held: a session posts it with `source` and
    `file_path` once a settings file it watches has changed and been still for 1 s, and applies
    the file after the answer (Claude Code 2.1.322, F-382). It is the read-back of a rule the
    framework writes into an agent's `.claude/settings.local.json`;
    `CodingAgentFramework.Intake.Table.config_changes/6` reads a session's posts since a time.
  - `SessionStart` (F-236), with the app's `session_start:` callback: each start is held and the
    callback asked, in a process of its own, with `tool_deadline:` as a tool call's. `{:context,
    text}` answers `hookSpecificOutput.additionalContext`, at most 10,000 characters as
    `PreToolUse`'s, and the model reads it with the session's first prompt; `:pass`, anything
    else, a crash or the deadline is an empty body. A context out of shape is a pass whose row's
    `problem` names it, as `PreToolUse`'s does. Claude Code 2.1.322 runs no `http` hook on
    `SessionStart`, so the post comes from a `command` hook (`start_hook/4`) that prints the
    response, and without the callback there is none. Each start is a hold of its own (a session
    starts again at each resume, clear and compact). Measured on 2.1.322 with a command hook:
    the model reads the context headless and in an interactive start in a trusted folder, but
    not when the start waited on the trust dialog.
  - `Stop` (`model/tla/Intake.tla`'s HS), with the app's `stop:` callback: each turn's end is
    held and the callback decides it, `:pass` (the turn ends) or `{:block, reason}` (the agent
    goes on, told the reason; a reason that is not UTF-8 is a pass whose row's `problem` is
    `["bad_answer", "block"]`); deadline `stop_deadline:`, 570 s by default, under the hook's
    600 s timeout (`hooks/4` with `:stop`), and a pass at it. Claude Code honors 8 blocks in a
    row with no tool call between and overrides the 9th (measured on 2.1.322), so `Intake`
    keeps each session's count in its table, written before a block goes out and reset by a
    `PostToolUse` post and by a `Stop` it passes (its deadline's included): the turn ends, and
    Claude Code gives the next turn, a person's prompt's or a wake's, the full 8 again
    (measured on 2.1.322, F-171). At the cap's last honored block (`stop_cap:` 8, less one) a block
    is not sent: the row waits on a person as a `stop_cap` prompt (its `prompt` column), whom
    `answer/4` answers `:go_on` (that block) or `:end`; past it the hold passes at once, its
    actor `capped`. A pause (`pause/4`, per agent or per project) holds a `Stop` until it is
    lifted (`lift/3`), when the callback is asked, or answers it with the pause's own word.
  - The waiter (`model/tla/Intake.tla`'s HW): a main session's `asyncRewake` Stop hook
    (`waiter_hook/5`) posts to `/hooks/<account>/waiter` and waits. It has no row; its decider
    is `deliver/5`, and `Mailbox` keeps the delivery's row. Every `Stop` starts one, a blocked
    one too, so a session has several live: the newest is the session's, and each older one
    still held is answered empty at once (its program exits 0 and wakes nothing). A waiter
    whose text is in flight is not replaced: a newer one waits behind it and takes its place
    once its hold ends. The plug writes a heartbeat chunk every `beat:` ms, and a failed write
    ends the hold. At `waiter_deadline:`, under the hook's `timeout`, the response ends empty,
    as it does when its decider passes it (`pass_waiter/4`, F-241).

  After each write it calls `notify` with `%{topic: "intake:<host>:<account>", ids: ids}`, a
  cue and never the data. `CodingAgentFramework.Tracker.IntakeSource` reads the rows. A
  session's waiter coming, or going (its hold ended, whether or not another took its place), is
  cued on `intake:<host>:<account>:waiters` with `ids: [session_id]`: `Mailbox` tries a row due
  to that session on it.
  """

  use GenServer

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.{Busy, Hushed, Skip}

  require Logger

  @before_compile Hushed

  alias CodingAgentFramework.Intake.{
    Background,
    Event,
    MenuEnd,
    MenuHash,
    Once,
    OwedCalls,
    RefusedPosts
  }

  alias CodingAgentFramework.Intake.{SecretPosts, Secrets, Table}

  @deadline 570_000
  @tool_deadline 5_000
  # How long a call's duration row is kept (F-253): the tree reads durations of recent calls, and
  # an older call keeps its transcript's `ms` while its `duration_ms` is nil. The prune takes
  # them after it, by its rules (F-351).
  @tool_rows_keep 7 * 24 * 60 * 60 * 1000
  # The prune (F-341): a row is kept a week, as a post-tool row is, since the tree reads a
  # week of calls' times and a shell's oldest `Stop`; a batch of 200 each minute takes three
  # times the rows the busiest hour measured writes, and holds a post back about 0.1 s (F-341's
  # build note measures both).
  @prune_keep 7 * 24 * 60 * 60 * 1000
  @prune_every 60_000
  @prune_batch 200
  # F-811: the rows one prune reads, after the walk's place. A row that must stay costs 1.8 to
  # 4.4 us of the read (F-807's measure), so this read takes about 20 to 45 ms, and takes no
  # write lock; a walk of 500,000 rows takes 50 ticks.
  @prune_scan 10_000
  @stop_deadline 570_000
  # How long an allow once's grant waits to be spent once the agent read the message that names
  # the call (F-691; F-660 started it at the press). The agent repeats the call in its next
  # reply, so this leaves a slow reply room and keeps an unspent grant short. Not measured.
  @grant_deadline 120_000
  # The most lines that say which call came in place of the one allowed once, for each grant (F-1001).
  @near_misses 5
  # The `PreToolUse` answer of a call a grant names: Claude Code 2.1.322 shows a hook's ask as the
  # permission prompt in an interactive auto mode session, in place of the classifier (F-659),
  # and a person at the pane reads the reason.
  @once_reason "The operator allowed this call once."
  # The same on another host's node (F-891), whose agents are headless: such a session takes a
  # hook's ask as a deny.
  @once JSON.encode!(%{
          "hookSpecificOutput" => %{
            "hookEventName" => "PreToolUse",
            "permissionDecision" => "allow",
            "permissionDecisionReason" => @once_reason
          }
        })
  # The closed hook's refusals (F-891, `Intake.tla`'s closed tool hook): no word of the rules in
  # time, and no row of the session's agent in the node's store. The row may come with the agent's
  # start, so its text says to repeat once, and what to do when it never comes.
  @no_word_text "caf gave no answer in time. Repeat the call."
  @no_word JSON.encode!(%{
             "hookSpecificOutput" => %{
               "hookEventName" => "PreToolUse",
               "permissionDecision" => "deny",
               "permissionDecisionReason" => @no_word_text
             }
           })
  @no_row JSON.encode!(%{
            "hookSpecificOutput" => %{
              "hookEventName" => "PreToolUse",
              "permissionDecision" => "deny",
              "permissionDecisionReason" =>
                "caf has no row for this session's agent on this host, so it allows no call. " <>
                  "The row may still be on its way: repeat the call once. If it is refused " <>
                  "again, the row is missing: stop and report that."
            }
          })
  # The rules have no objection: Claude Code reads no decision, and its own rules decide.
  @no_objection "{}"
  # Claude Code 2.1.322 honors this many Stop blocks in a row and overrides the next (F-157).
  @stop_cap 8
  # The waiter hook's `timeout` (s), and Intake's deadline 2 minutes under it.
  @waiter_timeout 7_200
  @waiter_deadline 7_080_000
  @beat 5_000
  # How long past a kind's deadline the plug waits, if the `Intake` stops answering: a
  # PreToolUse's deadline is at most 8 s under the hook's 10 s timeout.
  @margins %{
    permission: 5_000,
    denied: 5_000,
    tool: 1_500,
    post_tool: 1_500,
    start: 1_500,
    waiter: 5_000,
    stop: 5_000
  }
  # A secret goes into a curl config file between double quotes, so it keeps to these.
  @secret_chars ~r/\A[A-Za-z0-9._~+\/=-]{1,256}\z/
  @timeout 5_000
  # How long a drain waits for the plug's writes of its passes: each is one local write.
  @drain_timeout 2_000
  # F-805: owed writes are tried again each second, about half the store's busy bound, and at
  # most this many are kept. Neither is measured.
  @repay 1_000
  @owed_cap 1_000

  # A place in the table past any row's (F-1031).
  @no_row_yet 9_223_372_036_854_775_807
  # The kinds of a tool call's hook, whose post waits for a busy store rather than pass: the
  # app's policy may deny the call there (F-805).
  @waits [:tool, :post_tool, :permission, :denied]
  # A hold's kind's hook event, for a log line.
  @events %{
    tool: "PreToolUse",
    post_tool: "PostToolUse",
    permission: "PermissionRequest",
    denied: "PermissionDenied",
    start: "SessionStart",
    stop: "Stop"
  }
  @tools %{pre_tool_use: "PreToolUse", post_tool_use: "PostToolUse", stop: "PostToolUse"}
  # Claude Code 2.1.322 reads a hook's `additionalContext` up to this many characters.
  @context_max 10_000
  # How much of a PostToolUse hold's deadline a `now` row's ask must leave: the answer still
  # goes back to this process and out to the plug (F-458). Not measured.
  @tool_context_margin 500

  @doc """
  The ms a tool hook's callback is waited for, when no `tool_deadline:` is given.

      iex> CodingAgentFramework.Intake.tool_deadline()
      5_000
  """
  @spec tool_deadline :: pos_integer
  def tool_deadline, do: @tool_deadline

  @typedoc """
  A tool call, as a callback gets it: the agent (`nil` when the `agent:` lookup knows none), its
  account and session, `cwd` (the directory the call runs in, as Claude Code posted it, or
  `nil` for a post without one; never guessed, F-201), the tool's name and input, and its
  `tool_use_id`. A PostToolUse also has `tool_response`.
  """
  @type tool_event :: %{
          required(:agent) => String.t() | nil,
          required(:account) => String.t(),
          required(:session_id) => String.t(),
          required(:cwd) => String.t() | nil,
          required(:tool_name) => term,
          required(:tool_input) => term,
          required(:tool_use_id) => String.t(),
          optional(:tool_response) => term
        }

  @typedoc """
  A turn's end, as the `stop:` callback gets it: the agent and its project (`nil` when the
  lookups know none), its account and session, `cwd` (the input's, or `nil`, as a tool event's),
  `blocks` (the session's blocks in a row so far, as `Intake` counts them) and `input`, the
  `Stop` hook's input as Claude Code posted it.
  """
  @type stop_event :: %{
          agent: String.t() | nil,
          project: String.t() | nil,
          account: String.t(),
          session_id: String.t(),
          cwd: String.t() | nil,
          blocks: non_neg_integer,
          input: map
        }

  @typedoc """
  A session's start, as the `session_start:` callback gets it: the agent (`nil` when the
  `agent:` lookup knows none), its account and session, `cwd` (the input's, or `nil`, as a tool
  event's) and `source`, why the session started: `"startup"`, `"resume"`, `"clear"` or
  `"compact"`, as Claude Code posted it.
  """
  @type start_event :: %{
          agent: String.t() | nil,
          account: String.t(),
          session_id: String.t(),
          cwd: String.t() | nil,
          source: String.t()
        }

  @typedoc "What a pause does to a held `Stop`: hold it until lifted, or answer it at once."
  @type pause_how :: :hold | :pass | {:block, String.t()}

  @doc """
  Starts an `Intake`. Options: `db:` (this instance's SQLite path), `host:` (the node's host
  name), and optionally `notify:` (a function of one cue), `deadline:` (ms a hold is kept),
  `pre_tool_use:` (`fun(tool_event) -> :allow | {:deny, reason} | :ask | :pass`, or a
  correction: `{:allow, updated_input: map, additional_context: text}`, `{:pass, updated_input:
  map, additional_context: text}`, `{:ask, updated_input: map, additional_context: text}` or
  `{:deny, reason, additional_context: text}`),
  `wraps:` (`fun(tool_event, updated_input) -> boolean`, whether that input is the framework's own
  wrap of the call, which an allow once covers, such as `CodingAgentFramework.Runs.wraps?/3`; never
  by default),
  `post_tool_use:` (`fun(tool_event) -> :pass | {:replace, response} | {:context, text} |
  {:replace, response, context: text}`, `response` a map of the tool's response shape),
  `session_start:` (`fun(start_event) -> :pass | {:context, text}`),
  `tool_context:` (`%{take: fun(%{agent, account, session_id, room, until, timeout}) ->
  {:ok, %{text: text, ids: ids} | :none} | other, settle: fun(ids, :delivered | :put_back |
  :unknown) -> any}`, F-458: `take` takes the `now` rows for a tool call, at most `room`
  characters, before `until` (ms, `System.os_time/1`), asked within `timeout` ms, such as
  `CodingAgentFramework.Mailbox.tool_context/6`; `settle` settles them, such as
  `CodingAgentFramework.Mailbox.settle_tool_context/4`, run in a
  process of its own; it makes each `PostToolUse` a hold, with or without `post_tool_use:`. With
  `waits?: fun() -> boolean` too, F-937, only while that answers true: it is called in this process
  at each call, so it reads no more than a number in memory),
  `tool_deadline:` (ms each of the three is waited for, under 8.5 s), `grant_deadline:` (ms an
  allow once's grant waits to be spent once armed, #{@grant_deadline} by default, `grant/4`),
  `waiter_deadline:` (ms a waiter is held, under the waiter hook's
  `timeout`; 7,080,000 by default, under `waiter_hook/5`'s 7,200 s), `beat:` (ms between a
  waiter's heartbeats, 5,000 by default), `agent:` (`fun(account, session_id) -> name | nil`,
  for the events' `agent`), `stop:` (`fun(stop_event) -> :pass | {:block, reason}`, which
  makes each `Stop` a hold), `stop_deadline:` (ms a `Stop` is held, under the `Stop` hook's
  600 s), `stop_cap:` (Claude Code's blocks in a row, 8), `project:` (`fun(agent) -> project |
  nil`, which a pause per project reads), `prune_keep:`, `prune_every:`, `prune_batch:` and
  `prune_scan:` (the prune's kept span, 7 days; its interval, 60,000 ms; the most rows one
  prune deletes, 200; and the rows one prune reads, 10,000), `tool_rows_keep:` (the kept
  span of a `PostToolUse` or `PostToolUseFailure` row, 7 days), `place_stale:` (ms a reader's
  place may go unwritten and still hold the prune; twice the longer kept span by default),
  `closed:` (true on another host's node, below), `repay:` (ms between tries of the writes a
  busy store left owed, 1,000), `owed_cap:` (the
  most owed writes kept, 1,000), `previous:` (`%{until: time, replaced: boolean | :unknown,
  live: fun() -> [{account, session_id}], refused: RefusedPosts}` while a previous secret is
  declared, F-878: it then keeps which secret each session posted, and at each prune forgets
  those not in `live`; `secret_posts/2`) and `name:` (for the embedding app's tree; the library
  looks up no name).

  A busy store (F-805, `model/tla/HoldBusy.tla`) never ends this process. A row's write that
  meets it is owed: kept in memory, in order, and tried again every `repay:` ms, while the
  response it goes with goes out at once. A write past `owed_cap:` is dropped with an error
  logged, and its row settles at the next start. A tool call's post whose row cannot be
  written waits for it, at most its deadline from when it came; then the call goes unjudged,
  with an empty response and a warning. Any other held post gets a pass at once.

  A decision waits for its row (F-808): the callback's allow, deny, ask or block goes out only
  once its row says `deciding`. Until then it is owed, and tried again with the writes. At the
  deadline an owed deny goes out anyway, and its row follows; anything else is dropped with a
  warning, and the request gets the empty response. A Stop's block writes its count in the same
  transaction as its row. The settle of the last start's holds runs after `init/1`, and a busy
  store owes it like any write; the new holds are never settled, since it covers only the rows
  there when the process started.

  A call whose row is owed, or was dropped, is in a file beside the store (F-1031,
  `Intake.OwedCalls`): its menu may stand while no row says that it exists. Its entry is on disk
  before its hook is answered, and goes once its row is written. The entry of a dropped row, or of
  one still owed when this process ended, says `lost`, and goes once the call has ended
  (`Intake.Table.entry_over?/4`), or its session has no live agent (`live:`,
  `fun(account, session_id) -> boolean`; without it, only the call's end counts). It goes at the
  start and at each prune. `live:` runs in this process, also at its start. So it reads a table, and
  calls no process that may call this one or that starts after it. An agent whose state is not known
  counts as live: the entry goes at `false` alone.

  With `closed: true` (F-891, `Intake.tla`'s closed tool hook) a `PreToolUse` runs only by the
  rules' word. No hook waits for a person there, since nobody on a node can ask one: a
  `PermissionRequest` and a `PermissionDenied` are stored and answered empty at once, never held
  (`hold` nil, actor `nobody`), and a `Stop` at the cap passes, with that actor. So a denial
  stands. Every other hook stays as it is. A pass of the callback is that word, stored as
  `{}`. Its deadline, a crash and an answer out of shape are a stored deny that says to repeat the
  call. A session for which `agent:` answers `nil` is denied and the callback is not asked; it is
  read again in the transaction that stores the decision, so it must be a plain read of a store,
  never a call to a process that writes. An answer goes out only once its row is written. With a
  busy store at the deadline, or at a drain, the plug answers 503, nothing is decided, and the
  hook asks again. A second post of a call's id gets the row's decision, or waits for the one
  being made: the callback is not asked twice. A post that breaks off leaves its rules running,
  and their word is stored.

  There a person's allow of one call is a row (`give_once/3`, `Intake.Once`). When the callback
  passes, allows or asks, the call takes it in the transaction that stores its allow (actor
  `once`). While another call holds it, this one waits up to its deadline. `Refusals.OnceEnds`
  reads how the call that took it ended.

  The prune (F-341, `model/tla/Prune.tla`) runs on a timer of this process, each
  `prune_every:` ms. It walks the table by id (F-811): a plain read of the next `prune_scan:`
  rows after its place finds those that may go (`Intake.Table.prune_candidates/4`), and only
  then one `Intake.Table.prune/4` deletes at most `prune_batch:` of them, checking every guard
  again. A prune that finds none writes nothing. The place starts over at the table's end, and
  at a restart. Then a cue of the pruned ids on each account's topic, so the `Tracker` reads
  them absent and drops them. The post-tool rows go by the same rules (F-351). A reader that
  keeps a place stores it with `place/5`, and no prune passes it while it is written within
  `place_stale:`; one older no longer holds the prune (its row stays), and `Intake` logs one
  warning naming the reader each time its place goes stale.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `intake:<host>:<account>` and `intake:<host>:<account>:waiters`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(intake:*:* intake:*:*:waiters)

  @doc """
  The settings' `hooks` for `account`: an `http` hook per event of `Event.names/0`, and one for
  each tool callback named in `tools` (`:pre_tool_use`, `:post_tool_use`; `:session_start`'s is
  `start_hook/4`'s command, not one of these), posting to this host's port with the secret in
  the `x-caf-secret` header. PermissionRequest and PermissionDenied wait 600 s and the rest
  10 s, which also raises SessionEnd's shared 1.5 s budget: `PreToolUse` and
  `PostToolUse` wait 10 s, over `tool_deadline:` and the plug's margin. With `:stop` (the
  app's `stop:` callback), `Stop` waits 600 s too, and `PostToolUse` posts, which resets the
  count of blocks; without `:post_tool_use` that post is answered at once. `onFailure` is left
  at its default, continue, so a framework that is down never refuses a tool call or keeps a
  turn from ending.

      iex> hooks = CodingAgentFramework.Intake.hooks(4790, "work", "s3")
      iex> [%{"hooks" => [hook]}] = hooks["PermissionRequest"]
      iex> {hook["url"], hook["timeout"], Map.has_key?(hooks, "PreToolUse")}
      {"http://127.0.0.1:4790/hooks/work", 600, false}
      iex> CodingAgentFramework.Intake.hooks(4790, "work", "s3", [:pre_tool_use])["PreToolUse"]
      ...> |> hd() |> Map.fetch!("hooks") |> hd() |> Map.fetch!("timeout")
      10
      iex> CodingAgentFramework.Intake.hooks(4790, "work", "s3", [:stop])["Stop"]
      ...> |> hd() |> Map.fetch!("hooks") |> hd() |> Map.fetch!("timeout")
      600
  """
  @spec hooks(:inet.port_number(), String.t(), String.t(), [
          :pre_tool_use | :post_tool_use | :stop | :session_start
        ]) :: map
  def hooks(port, account, secret, tools \\ []) do
    long = ["PermissionRequest", "PermissionDenied" | if(:stop in tools, do: ["Stop"], else: [])]
    http = Enum.map(tools -- [:session_start, :post_tool_use, :stop], &Map.fetch!(@tools, &1))

    Map.new(Event.names() ++ http, fn name ->
      hook = %{
        "type" => "http",
        "url" => "http://127.0.0.1:#{port}/hooks/#{account}",
        "headers" => %{"x-caf-secret" => secret},
        "timeout" => if(name in long, do: 600, else: 10)
      }

      {name, [%{"hooks" => [hook]}]}
    end)
  end

  @doc """
  The settings' `hooks` fragment that makes a main session's waiter: a `command` Stop hook with
  `asyncRewake: true` and a `timeout` of `timeout:` seconds (7,200 by default; `Intake`'s
  `waiter_deadline:` must be under it). `paths` has the absolute paths of `:sh` and `:curl`, as
  `CodingAgentFramework.Programs.take(programs, [:sh, :curl])` answers them. It goes into the
  main session's launch overlay, not the account's settings: a headless delegate does not take
  the wake.

  The command is `sh -c` around `curl`. It posts the Stop hook's input to
  `/hooks/<account>/waiter` and waits. `secret_file` is the absolute path of the secret's file
  (`secret/1`'s), and the command names only that path: Claude Code keeps a command hook's text
  in the session's transcript (F-863). The shell reads the file when the hook runs, and the
  secret reaches curl as a config on file descriptor 3, by a here-document (`-K /dev/fd/3`);
  that shell `exec`s, so the secret is in no process's arguments while it waits. A response
  that is not empty once whitespace is stripped goes to stderr with exit 2, which wakes the
  session; anything else exits 0: a failed post, and a file that cannot be read or holds no
  secret of `secret/1`'s characters, before any post.

      iex> paths = %{sh: "/bin/sh", curl: "/usr/bin/curl"}
      iex> {:ok, hooks} = CodingAgentFramework.Intake.waiter_hook(4790, "work", "/h/s", paths)
      iex> [%{"hooks" => [hook]}] = hooks["Stop"]
      iex> {hook["type"], hook["asyncRewake"], hook["timeout"], hook["command"] =~ "'/h/s'"}
      {"command", true, 7200, true}
      iex> CodingAgentFramework.Intake.waiter_hook(4790, "work", "s", paths)
      {:refused, {:bad_secret_file, "s"}}
  """
  @spec waiter_hook(:inet.port_number(), String.t(), Path.t(), map, keyword) ::
          {:ok, map} | {:refused, term}
  def waiter_hook(port, account, secret_file, paths, opts \\ []) do
    with {:file, "/" <> _} <- {:file, secret_file},
         %{sh: "/" <> _ = sh, curl: "/" <> _ = curl} <- paths do
      url = "http://127.0.0.1:#{port}/hooks/#{account}/waiter"

      # The outer shell reads the here-document onto fd 3 and execs the inner one, whose
      # arguments hold no secret. Whitespace (the heartbeats) is stripped before the check.
      script =
        ~S"""
        out=$("$1" -s -K /dev/fd/3 -H "content-type: application/json" --data-binary @- "$2") \
          || exit 0
        text=${out#"${out%%[![:space:]]*}"}
        [ -z "$text" ] && exit 0
        printf "%s\n" "$text" >&2
        exit 2
        """

      hook = %{
        "type" => "command",
        "command" => curl_command(sh, curl, url, secret_file, "caf-waiter", script),
        "asyncRewake" => true,
        "timeout" => Keyword.get(opts, :timeout, @waiter_timeout)
      }

      {:ok, %{"Stop" => [%{"hooks" => [hook]}]}}
    else
      {:file, _} -> {:refused, {:bad_secret_file, secret_file}}
      _ -> {:refused, {:bad_paths, paths}}
    end
  end

  @doc """
  Another part's hold on the host's `Intake`, from that part's `intake:` (the process) and
  `intake_db:` (its file) options, as `Delegates` and `Mains` take them: `{:ok, %{pid: pid, db:
  db}}`, `db` a reader of the part's own (`Intake.Table`); `{:ok, nil}` without `intake:`; or
  `{:refused, {:bad, :intake_db}}` when the file is not named.
  """
  @spec reader(keyword) :: {:ok, %{pid: GenServer.server(), db: term} | nil} | {:refused, term}
  def reader(opts) do
    case {opts[:intake], opts[:intake_db]} do
      {nil, _} ->
        {:ok, nil}

      {pid, path} when is_binary(path) ->
        with {:ok, db} <- Table.open(path), do: {:ok, %{pid: pid, db: db}}

      _ ->
        {:refused, {:bad, :intake_db}}
    end
  end

  @doc """
  The hooks' secret kept at `path`, a file under the framework home: read at every start, and
  made at the first, readable only by its user (mode 0600). A session held across a restart
  posts its `http` hooks with the secret its settings held when it started, until its process
  ends, so the secret outlives every start.

  Never replace it by removing the file: the next start makes a new secret and refuses every
  hook of every session that ran on. `CodingAgentFramework.replace_secret/1` is the way, and
  its doc gives the whole order (F-878).

  It is made whole, under a name of its own, and linked into place, so a start never reads half
  a secret and never replaces one. A file that is not a secret, or that others may read, is
  refused, not replaced.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.secret")
      iex> {:ok, secret} = CodingAgentFramework.Intake.secret(path)
      iex> CodingAgentFramework.Intake.secret(path) == {:ok, secret}
      true
      iex> File.stat!(path).mode |> Bitwise.band(0o777) |> Integer.to_string(8)
      "600"
  """
  @spec secret(Path.t()) :: {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def secret(path) do
    case File.read(path) do
      {:ok, text} -> kept_secret(path, text)
      {:error, :enoent} -> make_secret(path)
      {:error, reason} -> {:unknown, {:secret, path, reason}}
    end
  end

  @doc """
  The secrets a start serves with (`Intake.Secrets`): the current one, kept at `path` and read
  or made as `secret/1` does, and the one it replaced, which `previous` declares, or nil for
  none (F-878, `HookSecret.tla`'s `Start`).

  `previous` is `%{file: path, until: time}`. Before `until` its file is read first, by
  `secret/1`'s own rules, and never made. A file that is missing, that others may read, that
  cannot be read or that holds no secret is refused by its path: `{:refused, {:secret, path,
  :enoent}}`, `{:refused, {:secret_readable, path}}`, `{:refused, {:bad_secret, path}}`. From
  `until` on the file is not read, so it may be gone. `clock` answers the time.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> [now, old] = for name <- ["now", "old"], do: Path.join(dir, name <> ".secret")
      iex> {:ok, _} = CodingAgentFramework.Intake.secret(old)
      iex> previous = %{file: old, until: ~U[2027-01-02 00:00:00Z]}
      iex> before = fn -> ~U[2027-01-01 00:00:00Z] end
      iex> {:ok, secrets} = CodingAgentFramework.Intake.secrets(now, previous, before)
      iex> secrets.until
      ~U[2027-01-02 00:00:00Z]
      iex> File.rm!(old)
      iex> CodingAgentFramework.Intake.secrets(now, previous, before) ==
      ...>   {:refused, {:secret, old, :enoent}}
      true
      iex> {:ok, secrets} = CodingAgentFramework.Intake.secrets(now, previous, fn -> previous.until end)
      iex> secrets.until
      nil
  """
  @spec secrets(Path.t(), %{file: Path.t(), until: DateTime.t()} | nil, Secrets.clock()) ::
          {:ok, Secrets.t()} | {:refused, term} | {:unknown, term}
  def secrets(path, previous, clock \\ &DateTime.utc_now/0)

  def secrets(path, nil, _clock) do
    with {:ok, current} <- secret(path), do: {:ok, Secrets.new(current)}
  end

  def secrets(path, %{file: file, until: until}, clock) do
    if DateTime.compare(clock.(), until) == :lt do
      with {:ok, previous} <- read_secret(file),
           {:ok, current} <- secret(path),
           do: {:ok, Secrets.new(current, previous, until)}
    else
      secrets(path, nil, clock)
    end
  end

  # A start that cannot read the previous secret would refuse the sessions that hold it, so no
  # answer here is `:unknown`: each is a refusal the app names to a person.
  defp read_secret(file) do
    read =
      with {:ok, text} <- File.read(file),
           do: kept_secret(file, text)

    case read do
      {:error, reason} -> {:refused, {:secret, file, reason}}
      {:unknown, why} -> {:refused, why}
      answer -> answer
    end
  end

  defp kept_secret(path, text) do
    secret = String.trim(text)

    case File.stat(path) do
      {:ok, %{mode: mode}} when Bitwise.band(mode, 0o077) != 0 ->
        {:refused, {:secret_readable, path}}

      {:ok, _} ->
        if secret =~ @secret_chars, do: {:ok, secret}, else: {:refused, {:bad_secret, path}}

      {:error, reason} ->
        {:unknown, {:secret, path, reason}}
    end
  end

  # Made with no access for others before a byte is written, then linked: a link fails on a
  # name that is taken, so a secret another start made first is read, never replaced.
  defp make_secret(path) do
    {secret, tmp} = new_secret(path)

    result =
      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- write_secret(tmp, secret),
           do: File.ln(tmp, path)

    File.rm(tmp)

    case result do
      :ok -> {:ok, secret}
      {:error, :eexist} -> secret(path)
      {:error, reason} -> {:unknown, {:secret, path, reason}}
    end
  end

  # A new secret, and the name its file has until it is whole.
  defp new_secret(path) do
    secret = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    {secret, "#{path}.#{System.os_time(:nanosecond)}.#{System.unique_integer([:positive])}"}
  end

  # Synced before it gets the secret's own name, so a power cut leaves no empty secret there.
  defp write_secret(tmp, secret) do
    with {:ok, file} <- File.open(tmp, [:write, :exclusive, :binary]) do
      written =
        with :ok <- File.chmod(tmp, 0o600),
             :ok <- IO.binwrite(file, secret),
             do: :file.sync(file)

      closed = File.close(file)
      if written == :ok, do: closed, else: written
    end
  end

  @doc """
  Keeps the current secret, whose file is `secret_file`, under a second name too, `file`: the
  first step of a replacement (F-878, `HookSecret.tla`'s `Link`). The tree may run, and
  nothing changes for it. `CodingAgentFramework.replace_secret/1`'s doc gives all the steps.

  It makes a hard link, so the second name has the mode and the owner of the first, and it
  syncs the link's directory before it answers. Both names must be on one file system. Asked
  again, it answers `{:ok, :kept}` again: a stop at any point leaves the link or no link.

  It never writes a secret, and never replaces a file. Each refusal names a path and no
  secret:

  - `{:previous_exists, file}`: `file` holds another secret, such as the one of an earlier
    replacement. Remove it once its end has passed.
  - `{:same_file, file}`: the two paths name one place.
  - `{:not_a_file, path}`: a symbolic link, say, which would follow the replacement.
  - `{:secret, path, reason}`, `{:secret_readable, path}` and `{:bad_secret, path}`, as
    `secrets/3` refuses them.

  A directory that could not be synced is `{:unknown, {:secret, file, reason}}`: ask again.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> [now, old] = for name <- ["now", "old"], do: Path.join(dir, name <> ".secret")
      iex> {:ok, secret} = CodingAgentFramework.Intake.secret(now)
      iex> CodingAgentFramework.Intake.keep_previous(now, old)
      {:ok, :kept}
      iex> CodingAgentFramework.Intake.secret(old) == {:ok, secret}
      true

  Option `step:` is a function called with the name of each file step once it is done,
  `:linked` and `:synced`: a test stops there.
  """
  @spec keep_previous(Path.t(), Path.t(), keyword) ::
          {:ok, :kept} | {:refused, term} | {:unknown, term}
  def keep_previous(secret_file, file, opts \\ []) do
    step = Keyword.get(opts, :step, fn _ -> :ok end)

    with :ok <- two_places(secret_file, file),
         {:ok, secret} <- own_secret(secret_file),
         :ok <- link(secret_file, file),
         {:ok, kept} <- own_secret(file),
         :ok <- if(kept == secret, do: :ok, else: {:refused, {:previous_exists, file}}),
         _ = step.(:linked),
         :ok <- sync_dir(file) do
      step.(:synced)
      {:ok, :kept}
    end
  end

  @doc """
  Replaces the secret at `secret_file` with a new one, once the previous one is kept (F-878,
  `HookSecret.tla`'s `Swap`). `previous` is the config's `previous_secret`. Call
  `CodingAgentFramework.replace_secret/1`, not this: a tree that runs would refuse every hook
  that reads the file, and only that function holds the home while the file changes.

  The new secret is written whole and synced under a name of its own, with mode 0600. Then it
  is renamed over `secret_file`, and the directory is synced. So `secret_file` holds the one
  secret or the other at every point. A stop before the rename may leave the file with the
  name of its own, which nothing reads. A person may remove it.

  Answers `{:ok, :replaced}`. Each refusal leaves both files as they were:

  - `{:secrets_differ, file}`: the two files hold two secrets, so the replacement was done and
    is never done twice; or `file` is an earlier replacement's, and `keep_previous/3` was not
    asked.
  - `{:previous_ended, until}`: the end has passed, so the old secret would get no time.
  - `{:same_file, file}`, `{:not_a_file, path}`, `{:secret, path, reason}`,
    `{:secret_readable, path}` and `{:bad_secret, path}`, as `keep_previous/3` refuses them.

  A directory that could not be synced is `{:unknown, {:secret, secret_file, reason}}`: the
  file is replaced, and a power cut may still bring the old one back. Ask again: the answer
  `:secrets_differ` comes after a sync that worked.

  Options: `clock:`, which answers the time, and `step:`, as `keep_previous/3`'s, with the
  steps `:written`, `:renamed` and `:synced`.
  """
  @spec replace_secret(Path.t(), %{file: Path.t(), until: DateTime.t()}, keyword) ::
          {:ok, :replaced} | {:refused, term} | {:unknown, term}
  def replace_secret(secret_file, %{file: file, until: until}, opts \\ []) do
    clock = Keyword.get(opts, :clock, &DateTime.utc_now/0)
    step = Keyword.get(opts, :step, fn _ -> :ok end)

    with :ok <- two_places(secret_file, file),
         {:ok, current} <- own_secret(secret_file),
         {:ok, previous} <- own_secret(file),
         :ok <- not_replaced(secret_file, file, current == previous),
         :ok <- not_ended(until, clock.()),
         :ok <- swap(secret_file, step),
         :ok <- sync_dir(secret_file) do
      step.(:synced)
      {:ok, :replaced}
    end
  end

  defp not_replaced(_secret_file, _file, true), do: :ok

  # The replacement asked again after a stop: its rename may not be synced yet.
  defp not_replaced(secret_file, file, false),
    do: with(:ok <- sync_dir(secret_file), do: {:refused, {:secrets_differ, file}})

  defp not_ended(until, now),
    do:
      if(DateTime.compare(now, until) == :lt, do: :ok, else: {:refused, {:previous_ended, until}})

  defp swap(path, step) do
    {secret, tmp} = new_secret(path)

    renamed =
      with :ok <- write_secret(tmp, secret),
           _ = step.(:written),
           do: File.rename(tmp, path)

    case renamed do
      :ok ->
        step.(:renamed)
        :ok

      {:error, reason} ->
        File.rm(tmp)
        {:refused, {:secret, path, reason}}
    end
  end

  # One directory entry under two spellings would be replaced under both, and the old secret
  # lost. Two names of one file are what a kept secret is, so the directories are compared.
  defp two_places(a, b) do
    with {:ok, one} <- File.stat(Path.dirname(a)),
         {:ok, two} <- File.stat(Path.dirname(b)) do
      same_dir? = {one.major_device, one.inode} == {two.major_device, two.inode}

      if same_dir? and Path.basename(a) == Path.basename(b),
        do: {:refused, {:same_file, b}},
        else: :ok
    else
      {:error, reason} -> {:refused, {:secret, b, reason}}
    end
  end

  defp own_secret(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} -> read_secret(path)
      {:ok, _} -> {:refused, {:not_a_file, path}}
      {:error, reason} -> {:refused, {:secret, path, reason}}
    end
  end

  # A name that is taken is judged by what it holds.
  defp link(from, to) do
    case File.ln(from, to) do
      :ok -> :ok
      {:error, :eexist} -> :ok
      {:error, reason} -> {:refused, {:secret, to, reason}}
    end
  end

  # A name made or changed in a directory outlives a power cut once the directory is synced.
  defp sync_dir(path) do
    dir = path |> Path.dirname() |> String.to_charlist()

    synced =
      with {:ok, fd} <- :file.open(dir, [:read, :raw, :directory]) do
        synced = :file.sync(fd)
        :file.close(fd)
        synced
      end

    with {:error, reason} <- synced, do: {:unknown, {:secret, path, reason}}
  end

  @doc """
  The settings' `hooks` fragment that posts a session's start (F-236): a `command` SessionStart
  hook, since Claude Code 2.1.322 runs no `http` hook there, with a `timeout` of 10 s, over
  `tool_deadline:` and the plug's margin. It is written only when the app gives the
  `session_start:` callback. `paths` has the absolute paths of `:sh` and `:curl`, as
  `waiter_hook/5`'s does.

  The command is `sh -c` around `curl`, as the waiter's is: it names `secret_file`, reads the
  secret from it when it runs, and gives it to curl on file descriptor 3. It posts the hook's
  input to `/hooks/<account>` and prints the response, the hook's JSON, on stdout. A pass, the
  deadline, a refusal, a failed post, or a file that cannot be read or holds no secret prints
  nothing; it always exits 0, so a framework that is down never keeps a session from starting.

      iex> paths = %{sh: "/bin/sh", curl: "/usr/bin/curl"}
      iex> {:ok, hooks} = CodingAgentFramework.Intake.start_hook(4790, "work", "/h/s", paths)
      iex> [%{"hooks" => [hook]}] = hooks["SessionStart"]
      iex> {hook["type"], hook["timeout"], hook["command"] =~ "caf-start"}
      {"command", 10, true}
      iex> CodingAgentFramework.Intake.start_hook(4790, "work", "s", paths)
      {:refused, {:bad_secret_file, "s"}}
  """
  @spec start_hook(:inet.port_number(), String.t(), Path.t(), map) ::
          {:ok, map} | {:refused, term}
  def start_hook(port, account, secret_file, paths) do
    with {:file, "/" <> _} <- {:file, secret_file},
         %{sh: "/" <> _ = sh, curl: "/" <> _ = curl} <- paths do
      url = "http://127.0.0.1:#{port}/hooks/#{account}"

      # `-f`: a refusal's status is a failed post, which prints nothing.
      script =
        ~S"""
        out=$("$1" -sf -K /dev/fd/3 -H "content-type: application/json" --data-binary @- "$2") \
          || exit 0
        printf "%s" "$out"
        """

      hook = %{
        "type" => "command",
        "command" => curl_command(sh, curl, url, secret_file, "caf-start", script),
        "timeout" => 10
      }

      {:ok, %{"SessionStart" => [%{"hooks" => [hook]}]}}
    else
      {:file, _} -> {:refused, {:bad_secret_file, secret_file}}
      _ -> {:refused, {:bad_paths, paths}}
    end
  end

  @doc """
  The settings' `hooks` fragment that asks another host's node about each tool call (F-891,
  `Intake.tla`'s closed tool hook), for an `Intake` with `closed: true`: a `command` PreToolUse
  hook that lets a call run only by a word. `paths` has the absolute paths of `:sh`, `:curl`,
  `:cat`, `:ps` and `:sleep`.

  It posts the hook's input to `/hooks/<account>`, and again after a second, until the program is
  10 s old. Only a 200 whose body is a JSON object is a word, and is printed. An empty body,
  another status and a broken connection are none. With no word in time, and with a secret's file
  it cannot use, it writes what to do to stderr and exits 2, which refuses the call. `timeout` is
  15 s and `onFailure` is "block", so a program that is ended or cannot start refuses it too.

  As with `waiter_hook/5`, the command names only `secret_file`, and curl gets the secret on file
  descriptor 3.

      iex> paths = Map.new([:sh, :curl, :cat, :ps, :sleep], &{&1, "/bin/\#{&1}"})
      iex> {:ok, hooks} = CodingAgentFramework.Intake.closed_hook(4790, "work", "/h/s", paths)
      iex> [%{"hooks" => [hook]}] = hooks["PreToolUse"]
      iex> {hook["type"], hook["timeout"], hook["onFailure"]}
      {"command", 15, "block"}
      iex> CodingAgentFramework.Intake.closed_hook(4790, "work", "s", paths)
      {:refused, {:bad_secret_file, "s"}}
  """
  @spec closed_hook(:inet.port_number(), String.t(), Path.t(), map) ::
          {:ok, map} | {:refused, term}
  def closed_hook(port, account, secret_file, paths) do
    with {:file, "/" <> _} <- {:file, secret_file},
         %{sh: sh, curl: curl, cat: cat, ps: ps, sleep: sleep} <- paths,
         programs = [curl, cat, ps, sleep],
         true <- Enum.all?([sh | programs], &match?("/" <> _, &1)) do
      url = "http://127.0.0.1:#{port}/hooks/#{account}"
      args = [closed_script(), "caf-tool", secret_file, url, @no_word_text | programs]

      hook = %{
        "type" => "command",
        "command" => "exec #{sh_quote(sh)} -c " <> Enum.map_join(args, " ", &sh_quote/1),
        "timeout" => 15,
        "onFailure" => "block"
      }

      {:ok, %{"PreToolUse" => [%{"hooks" => [hook]}]}}
    else
      {:file, _} -> {:refused, {:bad_secret_file, secret_file}}
      _ -> {:refused, {:bad_paths, paths}}
    end
  end

  # The clock is the shell's own age by `ps`, `00:07`: no change of the host's clock moves it, and
  # an age that cannot be read refuses the call. Each curl gets the time that is left, so one that
  # hangs (28) was the last. The input goes to curl by the builtin `printf`, so no argument holds
  # it, and `x` keeps its last newlines. The person's `.curlrc` and proxy are not used: the secret
  # goes to this host alone.
  defp closed_script do
    ~S"""
    file=$1 url=$2 text=$3 curl=$4 cat=$5 ps=$6 sleep=$7
    LC_ALL=C
    refuse() { printf '%s\n' "$text" >&2; exit 2; }
    unset caf_secret input
    caf_secret=''
    { read -r caf_secret < "$file"; } 2>/dev/null
    case $caf_secret in ''|*[!A-Za-z0-9._~+/=-]*) refuse ;; esac
    [ ${#caf_secret} -le 256 ] || refuse
    input=$("$cat"; printf x)
    input=${input%x}
    while :; do
      age=$("$ps" -o etime= -p $$)
      age=${age##* }
      case $age in 00:0[0-9]) ;; *) refuse ;; esac
      out=$(printf '%s' "$input" | "$curl" -q -s --noproxy '*' -K /dev/fd/3 \
        -m $((10 - ${age#00:0})) -H "content-type: application/json" \
        -w '%{http_code}' --data-binary @- "$url" 3<<CAF_SECRET
    header = "x-caf-secret: $caf_secret"
    CAF_SECRET
      )
      code=$?
      [ $code -ne 28 ] || refuse
      if [ $code -eq 0 ]; then
        case $out in '{'*'}200') printf '%s' "${out%200}"; exit 0 ;; esac
      fi
      "$sleep" 1
    done
    """
  end

  # The outer shell reads the secret's first line with its builtin `read`, into a variable it
  # does not export, so no process starts and no argument holds it. The value is checked as
  # `@secret_chars` checks it, since an unusual file could otherwise add lines to curl's
  # config; a file it cannot read, or one that fails the check, exits 0 before any post, as a
  # failed post does. The unquoted here-document then puts it on fd 3, and the shell execs the
  # inner one. The command text names only the file (F-863).
  defp curl_command(sh, curl, url, secret_file, name, script) do
    read = ~S"""
    caf_secret=''
    { read -r caf_secret < FILE; } 2>/dev/null
    case $caf_secret in ''|*[!A-Za-z0-9._~+/=-]*) exit 0 ;; esac
    [ ${#caf_secret} -le 256 ] || exit 0
    """

    String.replace(read, "FILE", sh_quote(secret_file)) <>
      "exec #{sh_quote(sh)} -c #{sh_quote(script)} #{name} #{sh_quote(curl)} #{sh_quote(url)} " <>
      "3<<CAF_SECRET\nheader = \"x-caf-secret: $caf_secret\"\nCAF_SECRET\n"
  end

  defp sh_quote(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"

  @doc """
  Stores one post's body for `account`, as the plug does. Returns `{:ok, :stored}` or
  `{:ok, :seen}` (a row with its key was there), or `{:ok, {:held, id, ref, wait}}` for a
  hold of any kind: the caller holds the request and waits up to `wait` ms for
  `{ref, {:decision, body}}` or `{ref, :release}`, and after writing a decision calls
  `written/3`. A tool call whose row has a decision is `{:ok, {:decided, body}}`. A tool event
  with no callback is `{:ok, :not_read}`. Option `secret:` says which secret the post held,
  `:current` or `:previous`, as `Intake.Secrets.check/3` told it (`secret_posts/2`).
  """
  @spec post(GenServer.server(), String.t(), binary, keyword) ::
          {:ok,
           :stored
           | :seen
           | :not_read
           | {:held, integer, reference, pos_integer}
           | {:closed,
              {:held, integer, reference, pos_integer} | {:waiting, reference, pos_integer}}
           | {:decided, binary}}
          | {:refused, term}
          | {:unknown, term}
  def post(intake, account, body, opts \\ []),
    do: call(intake, {:post, account, body, opts[:secret]}, opts)

  @doc """
  Answers held row `id` with `decision`. A `PermissionRequest`'s: `:allow`, `{:allow,
  updated_permissions}` (for "don't ask again") or `{:deny, message}`; a person may have
  answered the dialog first, which a later read shows. A `PermissionDenied`'s: `:retry`,
  `:no_retry` or `{:retry_once, wait}` (F-660, `model/tla/BlockedCall.tla`'s `AllowOnce`;
  F-691, `model/tla/AllowOnce.tla`): a retry that stores a one-use grant for the call's
  session, subagent, tool and whole input, which this process keeps in memory. Until `grant/4`
  arms it, its deadline is `wait` plus `grant_deadline:` ms from now; armed, it is
  `grant_deadline:` from the arm. The call made again is answered as
  without it unless the app's callback passes, allows or asks: then its `PreToolUse` is
  answered `ask` (actor `once`), and its `PermissionRequest` `allow` (actor `once`), which
  spends the grant. A request that names its call spends only that call's grant. Claude Code
  posts it with no `tool_use_id` (F-994), and then it spends the grant of an asked call of the
  same session, subagent, tool and whole input. A second identical call finds none; of two up at
  once, one runs and the other asks the person. The `ask` carries the callback's
  `additional_context:`. It carries an `updated_input:` only when `wraps:` says that it is the
  framework's own wrap of the call (F-1001); the request is then found by that input. A call that
  the app corrects takes no grant, so the classifier judges it. No answer of the callback by its
  deadline, or a crash of it, is a pass and takes the grant. Refused `:pre_tool_use_not_held`
  without the `pre_tool_use:` callback, since no `PreToolUse` would come. A `Stop` waiting on a person at Claude
  Code's cap (`prompt` `stop_cap`): `:go_on`, the last block Claude Code honors, with the
  callback's reason, or `:end`, which lets the turn end. Returns `{:ok, :sent}` once the
  response is written. A row that is not `held` for that answer is refused with
  `{:refused, {:not_held, hold}}`. Option `by:`, who answered, is the row's `actor` (the inbox
  names the person, F-179); without it a permission's row has none and a cap's says `person`.
  Option `act:`, the id of the asker's act: an act voided by `void/4` is refused
  `{:refused, {:void, act}}`.
  """
  @spec answer(GenServer.server(), integer, term, keyword) ::
          {:ok, :sent} | {:refused, term} | {:unknown, term}
  def answer(intake, id, decision, opts \\ []),
    do: call(intake, {:answer, id, decision, Keyword.get(opts, :by), opts[:act]}, opts)

  @doc """
  What became of the answer of act `act` (`answer/4`'s `act:`) to held denial `hold`, for an asker
  that does not know whether it came (F-1020, `AllowOnce.tla`'s Look):

  - `{:ok, :given}`: the hold was answered with a retry, by this act or an older one;
  - `{:ok, :held}`: it is still held, with no answer;
  - `{:ok, :over}`: it ended with no retry.

  From then on the hold takes no answer of that act, or of an older one, and no
  `{:again, act, wait}` of it (`grant/4`): one that was still on its way is refused. So the two calls may arrive in any order.

      Intake.void(intake, 41, 12)
      #=> {:ok, :held}
      Intake.answer(intake, 41, {:retry_once, 600_000}, act: 12)
      #=> {:refused, {:void, 12}}
  """
  @spec void(GenServer.server(), integer, integer, keyword) ::
          {:ok, :given | :held | :over} | {:refused, term} | {:unknown, term}
  def void(intake, hold, act, opts \\ []), do: call(intake, {:void, hold, act}, opts)

  @doc """
  Whether this `Intake` holds each `PreToolUse`: `{:ok, true}` with the app's `pre_tool_use:`
  callback. Allow once (`answer/4`'s `:retry_once`) needs it.
  """
  @spec pre_tool_use?(GenServer.server(), keyword) ::
          {:ok, boolean} | {:refused, term} | {:unknown, term}
  def pre_tool_use?(intake, opts \\ []), do: call(intake, :pre_tool_use?, opts)

  @doc """
  The allow once's grant of held denial `hold` (F-691, `model/tla/AllowOnce.tla`), by `action`:

  - `:read`: `{:ok, %{spent: boolean, deadline: ms, until: ms}}`, wall-clock ms; `until` is its
    backstop, when this process forgets the grant and how it ended;
  - `:arm`: its window starts now, as `Refusals` saw the agent read the message that names the
    call: the deadline becomes now plus `grant_deadline:`. Answers as `:read`; a spent grant
    is left as it is;
  - `:end`: ends it and answers how it ended (F-1020): `{:ok, :ran}` once the plug said that it wrote
    the request's `allow`; `{:ok, :unknown}` when the last answer under it, the `ask` or the `allow`,
    may not have been read; else `{:ok, :expired_unused}`. Before its deadline a grant whose
    `allow` is still on its way is not ended: `{:refused, {:answering, deadline}}`, and an intake
    cue says when that `allow` ended. The same word is answered again until the grant's backstop;
  - `{:again, act, wait}` (F-1078, `AllowOnce.tla`'s IntakeGivesAgain): gives a new grant for the
    call, its time as `{:retry_once, wait}` counts it. Answers as `:read`. Refused `:grant_open`
    while the hold has a grant, `{:void, act}` once `void/4` named that act, `:no_call` for a hold
    that was not answered with a retry, and `:pre_tool_use_not_held`. The caller knows that the
    last grant ended unused.

  Refused `{:refused, :no_grant}` for a hold with no grant (none was given, it was ended, its
  backstop dropped it, or this process restarted).

      Intake.grant(intake, 41, :arm)
      #=> {:ok, %{spent: false, deadline: 1797078720000, until: 1797078840000}}
      Intake.grant(intake, 41, :end)
      #=> {:ok, :expired_unused}
  """
  @spec grant(
          GenServer.server(),
          integer,
          :read | :arm | :end | {:again, integer, pos_integer},
          keyword
        ) ::
          {:ok,
           %{spent: boolean, deadline: integer, until: integer}
           | :ran
           | :expired_unused
           | :unknown}
          | {:refused, term}
          | {:unknown, term}
  def grant(intake, hold, action, opts \\ [])
      when action in [:read, :arm, :end] or (is_tuple(action) and elem(action, 0) == :again),
      do: call(intake, {:grant, hold, action}, opts)

  @doc """
  Stores a person's allow of one call until `until` (wall-clock ms), for an `Intake` with
  `closed: true` (F-891): `call` is `t:CodingAgentFramework.Intake.Once.call/0`. Answers its id, or
  `{:refused, :not_closed}`. Any other `Intake` takes one through `answer/4`. Option `:timeout` (ms).

      call = %{account: "work", session: "s-1", subagent: nil, tool: "Bash",
        input: %{"command" => "make it"}}
      Intake.give_once(intake, call, System.os_time(:millisecond) + 120_000)
      #=> {:ok, 1}
  """
  @spec give_once(GenServer.server(), Once.call(), integer, keyword) ::
          {:ok, integer} | {:refused, term} | {:unknown, term}
  def give_once(intake, call, until, opts \\ []),
    do: call(intake, {:give_once, call, until}, opts)

  @doc """
  Says that a grant of `intake_once` was settled: each call that waits for one is decided again.
  Answers `:ok` at once.
  """
  @spec once_settled(GenServer.server()) :: :ok
  def once_settled(intake), do: GenServer.cast(intake, :once_settled)

  @doc """
  Pauses an agent's or a project's turn ends: `scope` is `{:agent, name}` or `{:project,
  name}`, and `how` is `:hold` (each `Stop` held until the pause is lifted, or until its
  deadline) or the pause's own word for each, `:pass` or `{:block, reason}`, counted as the
  callback's is. A pause per agent goes before one per project. `by` names who paused (the
  app, the operator). It is a row, so it outlives a restart. Returns `{:ok, :paused}`.
  """
  @spec pause(GenServer.server(), {:agent | :project, String.t()}, pause_how, String.t(), keyword) ::
          {:ok, :paused} | {:refused, term} | {:unknown, term}
  def pause(intake, scope, how, by, opts \\ []),
    do: call(intake, {:pause, scope, how, by}, opts)

  @doc """
  Lifts a pause: each `Stop` it held is decided now, by the callback or by a pause that still
  covers it. A pause whose scope a later build wrote covers the agent or project of its name, and
  either scope lifts it, once no pause of that scope itself is left (F-982). Returns
  `{:ok, :lifted}`, or `{:refused, :not_paused}`.
  """
  @spec lift(GenServer.server(), {:agent | :project, String.t()}, keyword) ::
          {:ok, :lifted} | {:refused, term} | {:unknown, term}
  def lift(intake, scope, opts \\ []), do: call(intake, {:lift, scope}, opts)

  @doc """
  Holds a waiter's post for `account`, as the plug does: `body` is the Stop hook's input, which
  names the session. Returns `{:ok, {:waiting, key, ref, wait, beat}}`: the caller writes a
  heartbeat chunk every `beat` ms and on `{ref, :beat}`, and waits up to `wait` ms for
  `{ref, {:decision, text}}` (it writes the text, then calls `written/3`, or `closed/3` when
  the write fails) or `{ref, :release}`. A failed heartbeat is `closed/3`. A body that names
  no session is `{:refused, {:bad, "session_id"}}`. Option `secret:` is `post/4`'s.
  """
  @spec wait(GenServer.server(), String.t(), binary, keyword) ::
          {:ok, {:waiting, term, reference, pos_integer, pos_integer}}
          | {:refused, term}
          | {:unknown, term}
  def wait(intake, account, body, opts \\ []),
    do: call(intake, {:wait, account, body, opts[:secret]}, opts)

  @doc """
  What it knows of the posts since a secret was replaced (F-878), while the `previous:` option
  is given; `{:refused, :no_previous_secret}` without it. Answers `{:ok, %{until: time,
  replaced: replaced, posts: posts, refused: refused}}`: `until` and `replaced` as the option
  gave them, `posts` each session's (`Intake.SecretPosts`), and `refused` each account's
  refused posts (`Intake.RefusedPosts.read/1`). `CodingAgentFramework.previous_secret/1` joins
  them with the agents.
  """
  @spec secret_posts(GenServer.server(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def secret_posts(intake, opts \\ []), do: call(intake, :secret_posts, opts)

  @doc """
  Hands `text` to the waiter of `account`'s session `session_id`: the waiter's response ends
  with it, and its program wakes the session. Returns `{:ok, :sent}` once the text is written,
  which says it went out, not that it was read: the transcript's line confirms it. With no
  waiter held, or the waiter's text already in flight, it is `{:refused, :no_waiter}`, and the
  text stays with the caller. A connection that closes before the write is confirmed is
  `{:unknown, {:request_closed, reason}}`: the text may have been read, so it is never handed
  again by `Intake`. Text that is empty once whitespace is stripped is
  `{:refused, :empty_text}`, since the program would read it as none.
  """
  @spec deliver(GenServer.server(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, :sent} | {:refused, term} | {:unknown, term}
  def deliver(intake, account, session_id, text, opts \\ []),
    do: call(intake, {:deliver, account, session_id, text}, opts)

  @doc """
  Ends the hold of `account`'s session `session_id`'s waiter with a pass, for a decider with no
  text for it (F-241, `Reload.tla`'s `Asks`, `Hold.tla`'s `Passed`): its response ends empty,
  its program exits 0 and wakes nothing, and the session has no waiter until a turn of it ends,
  unless a newer one waited behind it. Returns `{:ok, :passed}`; `{:refused, :no_waiter}` with
  none held; `{:refused, :in_flight}` while the waiter's text is in flight, which goes on.
  """
  @spec pass_waiter(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, :passed} | {:refused, term} | {:unknown, term}
  def pass_waiter(intake, account, session_id, opts \\ []),
    do: call(intake, {:pass_waiter, account, session_id}, opts)

  @doc "Whether `account`'s session `session_id` has a waiter held now: `{:ok, boolean}`."
  @spec waiter?(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, boolean} | {:refused, term} | {:unknown, term}
  def waiter?(intake, account, session_id, opts \\ []),
    do: call(intake, {:waiter?, account, session_id}, opts)

  @doc """
  Drains the holds before a stop (F-335, `Hold.tla`'s `Drains`): each held request is answered
  with a pass, the empty body a deadline gives, and its row says `passed` once the plug has
  written it (`drained/3`). A row whose request is already gone, or goes before its pass is
  written, settles `lost` at once, not at the next start. A waiter is passed as `pass_waiter/4`
  passes it. A hold whose decision is in flight is left to its own end. From then on, until
  `reopen/1`, every new hold is drained as it comes. It waits at most `timeout:` ms (2,000 by
  default) for the plug's writes: a row not written by then settles `lost`, though its pass
  may still go out. Returns `{:ok, %{passed: n, lost: n}}`, the rows it settled.

  The tree calls it from `CodingAgentFramework.Intake.Drain`, which stops before the hooks'
  listener, so the listener has no open request left when it stops.
  """
  @spec drain(GenServer.server(), keyword) ::
          {:ok, %{passed: non_neg_integer, lost: non_neg_integer}}
          | {:refused, term}
          | {:unknown, term}
  def drain(intake, opts \\ []) do
    bound = Keyword.get(opts, :timeout, @drain_timeout)
    call(intake, {:drain, bound}, timeout: bound + @timeout)
  end

  @doc """
  Ends a drain: holds are kept again. `CodingAgentFramework.Intake.Drain` calls it when it
  starts, so a drain that ran because the listener restarted, not because the tree stopped,
  does not outlive that restart. Returns `{:ok, :open}`.
  """
  @spec reopen(GenServer.server(), keyword) :: {:ok, :open} | {:refused, term} | {:unknown, term}
  def reopen(intake, opts \\ []), do: call(intake, :reopen, opts)

  @doc """
  Stores the place `reader` has read this host's rows of `event` up to (nil: every event), in
  `intake_places` (F-341): no prune passes it, and the reader starts from it after a restart
  (`Intake.Table.place/3`). A reader gives only a place whose rows' facts it has recorded
  (`model/tla/Prune.tla`'s `StoreBeforeRecord`). A place never moves back. Returns `{:ok,
  place}`, the place stored.

      Intake.place(intake, "interventions", "UserPromptSubmit", 1_204)
      #=> {:ok, 1204}
  """
  @spec place(GenServer.server(), String.t(), String.t() | nil, non_neg_integer, keyword) ::
          {:ok, non_neg_integer} | {:refused, term} | {:unknown, term}
  def place(intake, reader, event, place, opts \\ [])

  def place(intake, reader, event, place, opts)
      when is_binary(reader) and (is_binary(event) or is_nil(event)) and is_integer(place) and
             place >= 0,
      do: call(intake, {:place, reader, event, place}, opts)

  def place(_intake, reader, event, place, _opts),
    do: {:refused, {:bad_place, reader, event, place}}

  @doc """
  Marks the call `tool_use_id` of `account`'s session as refused by a press at its menu (F-1011): it
  never runs and posts nothing more, so an equal call posted later is told apart from it
  (`Intake.Table.not_ended/5`). Give it only once the press was read as sent, and only when its card
  could be of that one call (`model/tla/Menu.tla`'s MarkRefused): a wrong mark lets a press go to a
  menu nobody read. A lost one costs a press at most.

  Returns `{:ok, :marked}`, also when the call was marked before, `{:refused, :no_call}` when none
  is stored, or `{:unknown, :store_busy}`, which wrote nothing.

      Intake.refused_by_press(intake, "work", session_id, "toolu_01")
      #=> {:ok, :marked}
  """
  @spec refused_by_press(GenServer.server(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, :marked} | {:refused, term} | {:unknown, term}
  def refused_by_press(intake, account, session_id, tool_use_id, opts \\ [])
      when is_binary(account) and is_binary(session_id) and is_binary(tool_use_id),
      do: call(intake, {:refused_by_press, account, session_id, tool_use_id}, opts)

  @doc "Tells the `Intake` that the drain's pass for hold `id` went out as the response."
  @spec drained(GenServer.server(), term, reference) :: :ok
  def drained(intake, id, ref) do
    case GenServer.whereis(intake) do
      pid when is_pid(pid) -> send(pid, {:drained, id, ref})
      _ -> :ok
    end

    :ok
  end

  @doc "Tells the `Intake` that the decision for hold `id` went out as the response."
  @spec written(GenServer.server(), term, reference) :: :ok
  def written(intake, id, ref), do: GenServer.cast(intake, {:written, id, ref})

  @doc """
  Tells the `Intake` that the plug ended hold `id`'s request without the `Intake`'s decision: at the
  plug's own bound, or with a deny it kept. An allow once's grant that was asked for there is free
  again (`AllowOnce.tla`'s `ClosedFirst`).
  """
  @spec unsent(GenServer.server(), term, reference) :: :ok
  def unsent(intake, id, ref), do: GenServer.cast(intake, {:unsent, id, ref})

  @doc "Tells the `Intake` that a write to waiter `key`'s connection failed: the hold ends."
  @spec closed(GenServer.server(), term, reference) :: :ok
  def closed(intake, key, ref), do: GenServer.cast(intake, {:closed, key, ref})

  defp call(intake, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)

    try do
      GenServer.call(intake, request, timeout)
    catch
      :exit, {:noproc, _} -> {:refused, :no_intake}
      :exit, {:timeout, _} -> {:unknown, {:timeout, timeout}}
      :exit, {reason, _} -> {:unknown, {:exit, reason}}
    end
  end

  # A crash shows no call: neither its message, nor the holds that keep each call's input.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:message, message} ->
        {:message, Hushed.tag(message)}

      {:state, %{holds: holds, posts: posts}} ->
        {:state, %{holds: map_size(holds), posts: map_size(posts)}}

      {:log, _} ->
        {:log, []}

      other ->
        other
    end)
  end

  @impl true
  def init(opts) do
    host = Keyword.fetch!(opts, :host)
    closed = Keyword.get(opts, :closed, false)

    case Table.open(Keyword.fetch!(opts, :db)) do
      {:ok, db} ->
        state = %{
          host: host,
          db: db,
          notify: Keyword.get(opts, :notify, fn _ -> :ok end),
          deadlines: %{
            permission: Keyword.get(opts, :deadline, @deadline),
            denied: Keyword.get(opts, :deadline, @deadline),
            tool: Keyword.get(opts, :tool_deadline, @tool_deadline),
            post_tool: Keyword.get(opts, :tool_deadline, @tool_deadline),
            start: Keyword.get(opts, :tool_deadline, @tool_deadline),
            waiter: Keyword.get(opts, :waiter_deadline, @waiter_deadline),
            stop: Keyword.get(opts, :stop_deadline, @stop_deadline)
          },
          beat: Keyword.get(opts, :beat, @beat),
          # F-660, F-691: the denial's hold id -> an allow once's grant, %{key, call, spent,
          # deadline, ref, timer, refusal, near}: `key` {account, session, subagent, tool, input}, `call` the
          # `tool_use_id` its `ask` went to, nil while it is free. Once asked, `input` is the one
          # that `ask` gave, a wrapped call's included. Kept in memory: a restart drops it, and
          # the call meets the classifier again.
          grants: %{},
          # F-1020: how each grant that `Refusals` ended did, by its id, until its backstop timer.
          ended_grants: %{},
          # F-1078: an answered denial's hold -> the newest act that may give it no grant.
          voids: %{},
          # F-878: the previous secret declared, or nil, and which secret each session posted.
          previous: Keyword.get(opts, :previous),
          secret_posts: SecretPosts.new(),
          grant_deadline: Keyword.get(opts, :grant_deadline, @grant_deadline),
          # {account, session_id} -> the key of the session's waiter
          waiters: %{},
          # F-891: a `PreToolUse` fails closed. With no callback the rules have no objection, but a
          # session with no agent's row is still denied.
          closed: closed,
          # The sessions with no row, each logged once.
          no_row: MapSet.new(),
          pre_tool_use: Keyword.get(opts, :pre_tool_use) || if(closed, do: fn _ -> :pass end),
          wraps: Keyword.get(opts, :wraps, fn _event, _input -> false end),
          tool_context: Keyword.get(opts, :tool_context),
          post_tool_use: Keyword.get(opts, :post_tool_use),
          session_start: Keyword.get(opts, :session_start),
          stop: Keyword.get(opts, :stop),
          stop_cap: Keyword.get(opts, :stop_cap, @stop_cap),
          prune: prune_opts(opts),
          # The readers whose place is stale, each warned of once.
          stale: MapSet.new(),
          agent: Keyword.get(opts, :agent, fn _, _ -> nil end),
          project: Keyword.get(opts, :project, fn _ -> nil end),
          # {scope, name} -> :hold | :pass | {:block, reason}, as the table keeps them; the scope
          # is :agent, :project or, from a later build, {:unknown, text}
          pauses: stored_pauses(db, host),
          holds: %{},
          # F-335: a stop's drain has begun; each new hold is drained as it comes.
          draining: false,
          # id -> a hold whose pass the plug has been told to write, its row still held
          drains: %{},
          # the drain call waiting on `drains`: %{from, timer, passed, lost}, or nil
          drain: nil,
          # F-805: the writes a busy store left, as `{:owed_write, write}`, and the tool calls'
          # posts that wait for their row, as `{:owed_post, ref}`, oldest first (`Skip.owe/4`).
          owed: [],
          repaying: nil,
          repay: Keyword.get(opts, :repay, @repay),
          repay_timer: nil,
          # until when the store is taken as busy, in monotonic ms: see `busy?/1`
          busy_until: nil,
          owed_cap: Keyword.get(opts, :owed_cap, @owed_cap),
          # writes dropped past the cap, and whether the last one to owe was: one error a streak
          dropped: 0,
          dropping: false,
          # F-1031: {account, key} -> a call whose row is not in the table, as the file has them,
          # and whether the file's last write failed: one error a streak
          noted: %{},
          noted_path: OwedCalls.path(Keyword.fetch!(opts, :db), host),
          unwritten: false,
          live: Keyword.get(opts, :live),
          # ref -> a tool call's post waiting for its row: %{account, row, stored, kind, pid, at,
          # timer}
          posts: %{}
        }

        Process.send_after(self(), :prune, state.prune.every)
        # The settle of the last start's holds, bounded to the rows there now (a read).
        {:ok, noted_before(state), {:continue, {:start, Table.last_id(db)}}}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  # F-808: the start's settle runs once `init/1` has returned, so the tree goes on. A busy store
  # owes it, as any write (rule E); its bound keeps it off the holds made meanwhile.
  @impl true
  def handle_continue({:start, upto}, state) do
    state = write(state, {:start, upto})
    {:noreply, Skip.tick(__MODULE__, state, &noted_ended/1)}
  end

  # HookSecret.tla's PostHttp: noted before the row, so a busy store never loses it.
  @impl true
  def handle_call({:post, account, body, which}, from, state) do
    row = Event.parse(body)
    state = secret_post(state, {account, row.session_id}, row.event, which)
    Skip.call(state, fn -> handle_request({:post, account, row}, from, state) end)
  end

  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request(:secret_posts, _from, %{previous: nil} = state),
    do: {:reply, {:refused, :no_previous_secret}, state}

  defp handle_request(:secret_posts, _from, %{previous: previous} = state) do
    kept = Map.take(previous, [:until, :replaced])
    refused = RefusedPosts.read(previous.refused)
    {:reply, {:ok, Map.merge(kept, %{posts: state.secret_posts, refused: refused})}, state}
  end

  defp handle_request({:post, account, row}, from, state) do
    case row do
      %{event: "PreToolUse"} when state.pre_tool_use == nil ->
        {:reply, {:ok, :not_read}, state}

      %{event: "PostToolUse"} = row ->
        # Spec action ToolRuns: a tool call ran, so the session's blocks are no longer in a row.
        state =
          if state.stop,
            do: write(state, {:reset_blocks, account, row.session_id}),
            else: state

        # With no callback and no `tool_context:` the row is kept, not held: it carries the call's
        # `duration_ms`.
        store(%{row | hold: state.post_tool_use != nil or waits?(state)}, account, from, state)

      # A session starts again at each resume, clear and compact, with the same session and
      # often the same source: each start is a hold of its own, as a Stop is.
      %{event: "SessionStart", problem: nil} = row when state.session_start != nil ->
        store(%{row | hold: true, key: own_key(row)}, account, from, state)

      %{event: "Stop", problem: nil} = row when state.stop != nil ->
        # Claude Code never posts one Stop twice, and two Stops may carry the same body: each
        # is a hold of its own, under a key no other post repeats.
        store(%{row | hold: true, key: own_key(row)}, account, from, state)

      # Intake.tla's Changes (F-385): each post is a change of the file, and two changes in one
      # turn post the same body, so the key holds the time it was received and is never deduped.
      %{event: "ConfigChange", problem: nil} = row ->
        store(%{row | key: own_key(row)}, account, from, state)

      # AllowOnce.tla's Request with no id (F-994).
      %{problem: {:bad, "tool_use_id"}} = row ->
        store(once_request(state, row), account, from, state)

      # F-891: only a person answers these, and nobody on a node can ask one.
      %{event: event, problem: nil} = row
      when state.closed and event in ["PermissionRequest", "PermissionDenied"] ->
        store(Map.merge(row, %{hold: false, actor: "nobody"}), account, from, state)

      row ->
        store(row, account, from, state)
    end
  end

  defp handle_request(:pre_tool_use?, _from, state),
    do: {:reply, {:ok, state.pre_tool_use != nil}, state}

  # AllowOnce.tla's IntakeGivesAgain: the denied call is read from its row, so an Intake that
  # started since gives the grant too. The word of the last grant goes.
  defp handle_request({:grant, hold, {:again, act, wait}}, _from, state) do
    {:ok, retry} = denied_response(:retry)

    with true <- state.pre_tool_use != nil or {:refused, :pre_tool_use_not_held},
         true <- act > Map.get(state.voids, hold, 0) or {:refused, {:void, act}},
         false <- is_map_key(state.grants, hold) && {:refused, :grant_open},
         [%{decision: ^retry} = row] <- Table.rows_by_id(state.db, [hold]),
         of = %{account: row.account, session: row.session_id},
         {:ok, key, refusal} <- denied_call(state, hold, of) do
      state = put_grant(state, hold, key, refusal, wait)
      state = %{state | ended_grants: Map.delete(state.ended_grants, hold)}
      {:reply, {:ok, times(state, state.grants[hold])}, state}
    else
      {:refused, _} = refused -> {:reply, refused, state}
      _ -> {:reply, {:refused, :no_call}, state}
    end
  end

  # AllowOnce.tla's Arm and Close: `Refusals` arms the grant at the message's delivery and ends
  # it, and the end is what the closed prompt shows.
  defp handle_request({:grant, hold, action}, _from, state) do
    case {state.grants[hold], action} do
      {nil, :end} when is_map_key(state.ended_grants, hold) ->
        {:reply, {:ok, state.ended_grants[hold].word}, state}

      {nil, _} ->
        {:reply, {:refused, :no_grant}, state}

      {grant, :end} ->
        if grant.spent and grant.answer == :sent and now() < grant.deadline do
          {:reply, {:refused, {:answering, grant.deadline}}, state}
        else
          word = grant_word(grant)
          state = put_in(state.ended_grants[hold], %{word: word, ref: grant.ref})
          {:reply, {:ok, word}, %{state | grants: Map.delete(state.grants, hold)}}
        end

      {%{spent: false} = grant, :arm} ->
        state = arm_grant(state, hold, grant, now() + state.grant_deadline)
        {:reply, {:ok, times(state, state.grants[hold])}, state}

      {grant, _read_or_spent} ->
        {:reply, {:ok, times(state, grant)}, state}
    end
  end

  # The row says that a retry was given, also after a restart: it is written before the answer goes.
  defp handle_request({:void, id, act}, _from, state) do
    {:ok, retry} = denied_response(:retry)

    case {state.holds[id], Table.rows_by_id(state.db, [id])} do
      {_, [%{decision: ^retry}]} ->
        {:reply, {:ok, :given}, put_in(state.voids[id], act)}

      {%{kind: :denied} = hold, _} when not is_map_key(hold, :deciding) ->
        {:reply, {:ok, :held}, put_in(state.holds[id][:void], act)}

      # A decision that is owed here is a callback's, never a press's.
      _ ->
        {:reply, {:ok, :over}, state}
    end
  end

  defp handle_request({:give_once, _call, _until}, _from, %{closed: false} = state),
    do: {:reply, {:refused, :not_closed}, state}

  defp handle_request({:give_once, call, until}, _from, state) do
    case try_now(state, [], fn -> Once.give(state.db, call, until, now()) end) do
      {:ok, id} -> {:reply, {:ok, id}, state}
      {:busy, state} -> {:reply, {:unknown, :store_busy}, state}
    end
  end

  defp handle_request({:answer, id, decision, by, act}, from, state) do
    case state.holds[id] do
      %{void: void} when is_integer(act) and act <= void ->
        {:reply, {:refused, {:void, act}}, state}

      # A decision owed for the hold waits for the busy store, and its row still says held:
      # the answer is unknown, as any answer that meets the busy store, not refused (F-808).
      %{deciding: :owed} ->
        {:reply, {:unknown, :store_busy}, state}

      # BlockedCall.tla's AllowOnce: the grant is stored in the same step as the retry's answer,
      # so the call made again finds it.
      %{kind: :denied} = hold
      when is_tuple(decision) and elem(decision, 0) == :retry_once and
             is_integer(elem(decision, 1)) and elem(decision, 1) > 0 ->
        with true <- state.pre_tool_use != nil or {:refused, :pre_tool_use_not_held},
             {:ok, key, refusal} <- denied_call(state, id, hold),
             {:ok, body} <- denied_response(:retry),
             {:ok, state} <- decide(state, id, body, by) do
          state = put_grant(state, id, key, refusal, elem(decision, 1))
          {:noreply, put_in(state.holds[id][:from], from)}
        else
          {:refused, _} = refused -> {:reply, refused, state}
          {:busy, state} -> {:reply, {:unknown, :store_busy}, state}
          _ -> {:reply, {:refused, {:not_held, hold_of(state, id)}}, state}
        end

      %{kind: :stop, cap: true} = hold
      when decision in [:go_on, :end] and not is_map_key(hold, :deciding) ->
        cap_answer(state, id, hold, {decision, by || "person"}, from)

      %{kind: kind} when kind in [:permission, :denied] ->
        respond = if kind == :denied, do: &denied_response/1, else: &permission_response/1

        with {:ok, body} <- respond.(decision),
             {:ok, state} <- decide(state, id, body, by) do
          {:noreply, put_in(state.holds[id][:from], from)}
        else
          {:refused, _} = refused -> {:reply, refused, state}
          {:busy, state} -> {:reply, {:unknown, :store_busy}, state}
          _ -> {:reply, {:refused, {:not_held, hold_of(state, id)}}, state}
        end

      _ ->
        {:reply, {:refused, {:not_held, hold_of(state, id)}}, state}
    end
  end

  defp handle_request({:pause, {scope, name} = key, how, by}, _from, state)
       when scope in [:agent, :project] and is_binary(name) and is_binary(by) do
    case pause_row(how) do
      {:ok, row} ->
        Table.put_pause(
          state.db,
          state.host,
          Map.merge(row, %{scope: scope, name: name, set_by: by}),
          now()
        )

        {:reply, {:ok, :paused}, unpaused(put_in(state.pauses[key], how))}

      refused ->
        {:reply, refused, state}
    end
  end

  defp handle_request({:pause, scope, _how, _by}, _from, state),
    do: {:reply, {:refused, {:bad_scope, scope}}, state}

  defp handle_request({:lift, {scope, name} = key}, _from, state)
       when scope in [:agent, :project] do
    unknown = for {{{:unknown, _}, ^name} = key, _how} <- state.pauses, do: key

    case Enum.find([key | unknown], &Table.delete_pause(state.db, state.host, elem(&1, 0), name)) do
      nil -> {:reply, {:refused, :not_paused}, state}
      key -> {:reply, {:ok, :lifted}, unpaused(%{state | pauses: Map.delete(state.pauses, key)})}
    end
  end

  defp handle_request({:lift, scope}, _from, state),
    do: {:reply, {:refused, {:bad_scope, scope}}, state}

  defp handle_request({:wait, account, body, which}, {pid, _}, state) do
    case JSON.decode(body) do
      {:ok, %{"session_id" => session}} when is_binary(session) and session != "" ->
        state = secret_post(state, {account, session}, :waiter, which)
        # Spec action WaiterHeld (Hold's Held): no row; the session's waiter if it has none.
        key = {:waiter, System.unique_integer([:positive, :monotonic])}
        hold = %{kind: :waiter, account: account, session: session, pid: pid, ref: make_ref()}
        hold = Map.put(hold, :mon, Process.monitor(pid))
        timer = Process.send_after(self(), {:expire, key}, state.deadlines.waiter)
        state = put_in(state.holds[key], Map.put(hold, :timer, timer))

        # Every Stop starts a waiter, a blocked one too (F-157), so the newest is the
        # session's, unless the session's waiter has text in flight: then it waits behind.
        state =
          case state.holds[state.waiters[{account, session}]] do
            %{deciding: true} ->
              state

            _ ->
              waiters_cue(state, account, session)
              put_in(state.waiters[{account, session}], key)
          end

        # Spec action Superseded: each older one still held is answered empty, and its program
        # exits 0 and wakes nothing.
        older =
          for {k, %{kind: :waiter, account: ^account, session: ^session} = h} <- state.holds,
              k != key and not Map.has_key?(h, :deciding),
              do: {k, h}

        state = Enum.reduce(older, state, fn {k, h}, state -> release(state, k, h, "passed") end)

        # F-335: during a stop's drain a new waiter is passed at once, as the drain passed the
        # others; its program exits 0 and wakes nothing.
        state =
          if state.draining, do: release(state, key, state.holds[key], "passed"), else: state

        wait = state.deadlines.waiter + @margins.waiter
        {:reply, {:ok, {:waiting, key, hold.ref, wait, state.beat}}, state}

      _ ->
        {:reply, {:refused, {:bad, "session_id"}}, state}
    end
  end

  defp handle_request({:deliver, account, session, text}, from, state) do
    key = state.waiters[{account, session}]

    cond do
      not is_binary(text) or String.trim(text) == "" ->
        {:reply, {:refused, :empty_text}, state}

      # Spec action TextAsked (Hold's Asked): only the session's waiter, while it is held.
      match?(%{deciding: true}, state.holds[key]) or key == nil ->
        {:reply, {:refused, :no_waiter}, state}

      true ->
        {:ok, state} = decide(state, key, text, nil)
        {:noreply, put_in(state.holds[key][:from], from)}
    end
  end

  defp handle_request({:pass_waiter, account, session}, _from, state) do
    key = state.waiters[{account, session}]

    case key && state.holds[key] do
      nil -> {:reply, {:refused, :no_waiter}, state}
      %{deciding: _} -> {:reply, {:refused, :in_flight}, state}
      hold -> {:reply, {:ok, :passed}, release(state, key, hold, "passed")}
    end
  end

  defp handle_request({:waiter?, account, session}, _from, state) do
    {:reply, {:ok, Map.has_key?(state.waiters, {account, session})}, state}
  end

  defp handle_request({:drain, _bound}, _from, %{drain: %{}} = state),
    do: {:reply, {:refused, :draining}, state}

  # Spec actions DrainStarts and Drains (F-335): each held request gets a pass; one whose
  # decision is in flight is left to its own end. The reply waits on the plug's writes.
  defp handle_request({:drain, bound}, from, state) do
    state = %{state | draining: true, drain: %{from: from, timer: nil, passed: 0, lost: 0}}

    state =
      for {id, hold} <- state.holds, not Map.has_key?(hold, :deciding), reduce: state do
        state -> drain_hold(state, id, hold)
      end

    state = put_in(state.drain.timer, Process.send_after(self(), {:drain_bound, from}, bound))
    {:noreply, drain_done(state)}
  end

  defp handle_request(:reopen, _from, state),
    do: {:reply, {:ok, :open}, %{state | draining: false}}

  defp handle_request({:place, reader, event, place}, _from, state) do
    Table.put_place(state.db, state.host, reader, event, place, now())
    {:reply, {:ok, Table.place(state.db, state.host, reader)}, state}
  end

  defp handle_request({:refused_by_press, account, session_id, tool_use_id}, _from, state) do
    if Table.refused(state.db, state.host, account, session_id, tool_use_id),
      do: {:reply, {:ok, :marked}, state},
      else: {:reply, {:refused, :no_call}, state}
  end

  # Built in the callback's own process, unlinked, so neither a slow `agent` lookup nor a crash
  # reaches this process. The answer comes back as a message, and a crash or exit as `:DOWN`.
  defp tool_event(row, account, agent) do
    data = JSON.decode!(row.data)

    event = %{
      agent: agent.(account, row.session_id),
      account: account,
      session_id: row.session_id,
      cwd: cwd(data),
      tool_name: data["tool_name"],
      tool_input: data["tool_input"],
      tool_use_id: data["tool_use_id"]
    }

    if row.event == "PostToolUse",
      do: Map.put(event, :tool_response, data["tool_response"]),
      else: event
  end

  # Built in the callback's own process, as a tool event is.
  defp start_event(row, account, agent) do
    data = JSON.decode!(row.data)

    %{
      agent: agent.(account, row.session_id),
      account: account,
      session_id: row.session_id,
      cwd: cwd(data),
      source: data["source"]
    }
  end

  # Where the call runs, as the hook posted it (F-201): a post without one, or with one that is
  # not text, carries nil, so an app never rewrites a command for a directory it guessed.
  defp cwd(%{"cwd" => cwd}) when is_binary(cwd), do: cwd
  defp cwd(_data), do: nil

  defp store(row, account, {pid, _}, state) do
    # A tool call's row keeps `data` empty until a decision: `Transcripts` has the input and
    # the output.
    tool? = row.event in ["PreToolUse", "PostToolUse", "PostToolUseFailure"]
    stored = if tool?, do: %{row | data: tool_data(row)}, else: row

    kinds = %{
      "PreToolUse" => :tool,
      "PostToolUse" => :post_tool,
      "PermissionDenied" => :denied,
      "SessionStart" => :start,
      "Stop" => :stop
    }

    kind = Map.get(kinds, row.event, :permission)
    at = now()
    # A hold's row keeps when it ends with no decision, for the inbox (F-179).
    stored =
      if row.hold, do: Map.put(stored, :deadline, at + state.deadlines[kind]), else: stored

    post = %{account: account, row: row, stored: stored, kind: kind, pid: pid, at: at}

    case insert(state, post) do
      {:ok, inserted} ->
        case inserted(unnote(state, post), post, inserted, make_ref()) do
          {:held, id, ref, wait, state} ->
            {:reply, {:ok, as_closed(state, kind, {:held, id, ref, wait})}, state}

          {answer, state} ->
            {:reply, {:ok, answer}, state}
        end

      {:busy, state} ->
        state |> note(post) |> busy_post(post)
    end
  end

  # Tells the plug that an end with no decision is no word: 503, not an empty response.
  defp as_closed(%{closed: true}, :tool, held), do: {:closed, held}
  defp as_closed(_state, _kind, held), do: held

  # The post's row, unless the store is taken as busy or a write of the same key is owed. A closed
  # hook's may take its row again, which the start's settle must not end after.
  defp insert(state, %{account: account, stored: stored} = post) do
    keys = [{:key, account, stored.key} | if(state.closed, do: [:start], else: [])]
    try_now(state, keys, fn -> put_row(state, post) end)
  end

  # `{:again, id}`: a closed hook asks again, and its call's row has no decision and nobody makes
  # one, as a restart leaves it. It is held again and decided anew.
  defp put_row(state, %{account: account, stored: stored, at: at, kind: kind}) do
    with {:seen, id, hold, nil} = seen <-
           Table.insert(state.db, state.host, account, stored, at) do
      if state.closed and kind == :tool and stored.hold and not is_map_key(state.holds, id) and
           Table.move(state.db, id, hold, "held", nil, at),
         do: {:again, id},
         else: seen
    end
  end

  # F-805, `HoldBusy.tla`'s Held on a busy store. A tool call's post waits for its row, at most
  # its deadline from when it came: its hook is where the app's policy may deny the call. Any
  # other held post gets a pass at once, and an event not held is answered as stored; the row
  # of either is owed.
  defp busy_post(state, %{row: %{hold: true}, kind: kind} = post) when kind in @waits do
    ref = make_ref()
    # The try that met the busy store took part of the deadline already.
    left = max(post.at + state.deadlines[kind] - now(), 0)
    timer = Process.send_after(self(), {:post_bound, ref}, left)
    state = put_in(state.posts[ref], Map.put(post, :timer, timer))
    state = owe(state, {:owed_post, ref})
    {:reply, {:ok, as_closed(state, kind, {:waiting, ref, left + @margins[kind]})}, state}
  end

  defp busy_post(state, %{row: %{hold: true}} = post),
    do: {:reply, {:ok, :passed}, owe_write(state, {:insert, post, "passed"})}

  defp busy_post(state, post), do: {:reply, {:ok, :owed}, owe_write(state, {:insert, post, nil})}

  # What a post whose row is written answers: `{:held, id, ref, wait, state}` for a new hold, or
  # `{answer, state}`. `ref` is the hold's, which the plug reads its response by.
  defp inserted(state, post, inserted, ref) do
    %{account: account, row: row, stored: stored, kind: kind, pid: pid, at: at} = post
    tool? = row.event in ["PreToolUse", "PostToolUse", "PostToolUseFailure"]

    case inserted do
      # A second post of a tool call answers the row's decision, or none.
      {:seen, _id, _hold, decision} when tool? and decision != nil ->
        {{:decided, decision}, state}

      # An end still owed to the row is the end of the ask before.
      {:again, id} ->
        state = Skip.forget(state, &match?({:owed_write, {:move, ^id, _, _, _}}, &1))
        inserted(state, post, {:new, id}, ref)

      {:seen, id, _hold, _none}
      when is_map_key(state.holds, id) and state.closed and kind == :tool ->
        joined(state, id, pid, ref)

      {:seen, _id, _hold, _decision} ->
        {:seen, state}

      {:new, id} when row.hold ->
        # Spec actions HoldStored and ToolHeld (Hold's Held): the row says held while the plug
        # keeps the request open, and the deadline starts, counted from when the post came.
        hold = %{
          kind: kind,
          account: account,
          session: row.session_id,
          pid: pid,
          ref: ref,
          mon: Process.monitor(pid),
          data: hold_data(kind, row),
          closed: state.closed and kind == :tool,
          ends: at + state.deadlines[kind]
        }

        left = max(at + state.deadlines[kind] - now(), 0)
        hold = Map.put(hold, :timer, Process.send_after(self(), {:expire, id}, left))

        hold =
          case kind do
            # F-335: during a stop's drain no decider is asked; the hold is passed below.
            _ when state.draining ->
              hold

            :tool ->
              until = at + state.deadlines[kind]
              ask(state, id, hold, state.pre_tool_use, &tool_event(row, &1, &2), until)

            :post_tool ->
              ask(state, id, hold, post_decider(state, row, stored), &tool_event(row, &1, &2))

            :start ->
              ask(state, id, hold, state.session_start, &start_event(row, &1, &2))

            :stop ->
              who(state, id, hold, row)

            :permission ->
              hold

            :denied ->
              hold
          end

        cue(state, account, [id])
        wait = left + @margins[kind]
        state = put_in(state.holds[id], hold)
        # The plug reads its response by `ref`, after the answer that names the hold, whatever
        # the order they come in. Neither the drain's nor the grant's step raises on a busy store.
        state =
          cond do
            state.draining -> drain_hold(state, id, hold)
            kind == :permission -> spend_grant(state, id, row)
            true -> state
          end

        {:held, id, ref, wait, state}

      {:new, id} ->
        # Spec action Stored: the row is written before the plug's 200 (Acked).
        cue(state, account, [id])
        {:stored, state}
    end
  end

  # `Intake.tla`'s CallAsked of a call still being decided: this post waits for that decision, to
  # the same deadline. The one before most likely broke off, but it is told too, in case it lives.
  defp joined(state, id, pid, ref) do
    hold = state.holds[id]
    Process.demonitor(hold.mon, [:flush])
    older = [{hold.pid, hold.ref} | Map.get(hold, :older, [])]
    now = %{pid: pid, ref: ref, mon: Process.monitor(pid), older: older}
    wait = (Process.read_timer(hold.timer) || 0) + @margins.tool
    hold = hold |> Map.delete(:gone) |> Map.merge(now)
    {:held, id, ref, wait, put_in(state.holds[id], hold)}
  end

  defp tell(hold, message) do
    for {pid, ref} <- [{hold.pid, hold.ref} | Map.get(hold, :older, [])],
        do: send(pid, {ref, message})
  end

  # What a tool call's row keeps as `data` before a decision: nothing for a `PreToolUse`, and for
  # the post events the tool, the id, the call's own `duration_ms` (F-253), the subagent it ran
  # in, and the background command it started (F-888, `Background.kept/1`).
  defp tool_data(%{event: "PreToolUse"}), do: nil

  defp tool_data(row) do
    case JSON.decode(row.data) do
      {:ok, %{} = data} ->
        data
        |> Map.take(["tool_name", "tool_use_id", "duration_ms", "agent_id"])
        |> Map.merge(Background.kept(data))
        |> JSON.encode!()

      _ ->
        nil
    end
  end

  # What a decided tool call's row keeps as `data`: a PreToolUse's whole input, and a
  # PostToolUse's `tool_data/1`, not the output it replaced, which `Transcripts` has.
  defp hold_data(:tool, row), do: row.data

  defp hold_data(:post_tool, row), do: tool_data(row)

  defp hold_data(_kind, _row), do: nil

  # Spec action ToolHeld: the app's callback is asked in a process of its own, with the event
  # `event` builds there from the account and the `agent` lookup. `until` is a PreToolUse's
  # deadline, wall-clock ms, for `keep_deny/3`; `nil` for the other kinds.
  defp ask(state, id, hold, callback, event, until \\ nil) do
    {me, %{agent: agent, wraps: wraps}} = {self(), state}

    ask = fn ->
      {answer, wrapped?} =
        if hold.closed do
          {closed_ask(hold, callback, fn -> event.(hold.account, agent) end), false}
        else
          event = event.(hold.account, agent)
          answer = callback.(event)
          {answer, hold.kind == :tool and wrapped?(wraps, event, answer)}
        end

      keep_deny(hold, answer, until)
      send(me, {if(wrapped?, do: :wrapped_answer, else: :tool_answer), id, answer})
    end

    {_, wmon} = spawn_monitor(ask)
    Map.put(hold, :wmon, wmon)
  end

  # Whether the answer's input is the framework's own wrap of the call (`wraps:`, F-1001).
  defp wrapped?(wraps, event, {word, [{_, _} | _] = opts}) when word in [:pass, :allow, :ask] do
    case List.keyfind(opts, :updated_input, 0) do
      {_, input} -> wraps.(event, input)
      nil -> false
    end
  end

  defp wrapped?(_wraps, _event, _answer), do: false

  # The rules are not asked for a session with no agent's row. A crash is caught, since its own
  # report would show the call; the log names what was raised alone.
  defp closed_ask(hold, callback, event) do
    case event.() do
      %{agent: nil} -> :no_row
      event -> callback.(event)
    end
  catch
    _kind, raised ->
      name = Hushed.tag(raised)

      Logger.error(
        "Intake: the rules failed on a PreToolUse of session #{hold.session}: #{inspect(name)}"
      )

      {:crashed, name}
  end

  # F-851, `HoldBusy.tla`'s Answers: a PreToolUse deny given before the deadline goes to the
  # plug too, from the callback's own process, so a step that holds this process past the plug's
  # bound never turns it into an empty response. The plug sends it at its bound or at this
  # process's end; this process still reads the answer and writes the row as before. Its body
  # is the one `tool_answered/4` sends. An allow, an ask, a correction and a late deny are not
  # kept: only a deny may go out before its row says deciding. A closed hook keeps none: there a
  # decision is a row before it is an answer, and with no answer the call does not run.
  defp keep_deny(%{kind: :tool, closed: false, pid: pid, ref: ref}, answer, until)
       when is_integer(until) do
    with {:decision, body} <- tool_answer(:tool, answer),
         true <- deny?(body),
         true <- now() < until do
      send(pid, {ref, {:kept, body}})
    end
  end

  defp keep_deny(_hold, _answer, _until), do: :ok

  # A PostToolUse's decider: the app's callback (a pass without one), then, with
  # `tool_context:`, the `now` rows for the session, added to the answer's context (F-458,
  # `Delivery.tla`'s ToolContextTake). PostToolUse, not PreToolUse: it comes once the call ran,
  # so rows sent during a long call go in at its end, and no permission decision stands beside
  # the context. Both run in the callback's own process, which answers `{:carried, answer, ids,
  # problem}`: the rows it took go with the answer, so this process settles or puts them back.
  # `until` comes from the hold's stored deadline, less `@tool_context_margin`: the answer that
  # carries the rows still reaches the plug before the deadline drops it.
  defp post_decider(state, row, stored) do
    callback = state.post_tool_use || fn _event -> :pass end

    if waits?(state) do
      until = stored.deadline - @tool_context_margin
      fn event -> carried(state.tool_context.take, callback.(event), event, until, row) end
    else
      callback
    end
  end

  # Whether a tool call may find a `now` row (F-937). With no `waits?:` each one asks.
  defp waits?(%{tool_context: nil}), do: false
  defp waits?(%{tool_context: %{waits?: waits?}}), do: waits?.()
  defp waits?(_state), do: true

  defp carried(take, answer, event, until, row) do
    left = until - now()

    with true <- left > 0 and is_binary(event.agent) and not subagent?(row),
         {:ok, room} <- context_room(answer) do
      ask = %{agent: event.agent, account: event.account, session_id: event.session_id}

      ask =
        Map.merge(ask, %{room: room, until: until, timeout: left + div(@tool_context_margin, 2)})

      case take_rows(take, ask) do
        {:ok, %{text: text, ids: [_ | _] = ids}} when is_binary(text) and text != "" ->
          {:carried, with_rows(answer, text), ids, nil}

        {:ok, _none} ->
          {:carried, answer, [], nil}

        other ->
          {:carried, answer, [], ["tool_context", other]}
      end
    else
      _ -> {:carried, answer, [], nil}
    end
  end

  # Only the take is guarded: once it answered rows, they go with the answer, whatever comes.
  defp take_rows(take, ask) do
    take.(ask)
  rescue
    e -> {:raised, e.__struct__}
  catch
    kind, _ -> {kind, :tool_context}
  end

  # A subagent's tool call names its `agent_id`: its context goes to the subagent, not to the
  # agent the rows are for.
  defp subagent?(row), do: match?({:ok, %{"agent_id" => _}}, JSON.decode(row.data))

  # The characters left for the `now` rows beside the answer's own context, with a blank line
  # between. An answer out of shape is a pass whose row names why, and carries none.
  defp context_room(answer) do
    case post_response(answer) do
      :pass ->
        {:ok, @context_max}

      {:decision, body} ->
        case JSON.decode!(body)["hookSpecificOutput"]["additionalContext"] do
          nil -> {:ok, @context_max}
          text -> {:ok, room(text)}
        end

      _refused ->
        :no_room
    end
  end

  defp room(context), do: max(@context_max - String.length(context) - 2, 0)

  # The answer with the `now` rows' text added to its context, after the callback's own. A
  # replacement keeps its output; a pass becomes a context alone, the output unchanged.
  defp with_rows({:context, context}, text), do: {:context, context <> "\n\n" <> text}
  defp with_rows({:replace, response}, text), do: {:replace, response, context: text}

  defp with_rows({:replace, response, opts}, text) do
    case Keyword.get(opts, :context) do
      nil -> {:replace, response, opts ++ [context: text]}
      context -> {:replace, response, Keyword.put(opts, :context, context <> "\n\n" <> text)}
    end
  end

  defp with_rows(_pass, text), do: {:context, text}

  # F-458: the `now` rows a hold carried, settled by the app's `settle` in a process of its
  # own, so this process never waits on it.
  defp settle_tool_context(_state, [], _outcome), do: :ok

  defp settle_tool_context(%{tool_context: %{settle: settle}}, ids, outcome) do
    spawn(fn -> settle.(ids, outcome) end)
    :ok
  end

  defp settle_tool_context(_state, _ids, _outcome), do: :ok

  # Hold's Asked: the row says deciding, with the response it carries, before the response is
  # handed to the plug (Decides). Only a held row moves, so a late decision is dropped, and so
  # is one for a hold another decision has taken. A Stop's block writes its session's count
  # `blocks` in the same transaction. On a busy store nothing goes out, and `{:busy, state}`
  # answers: a callback's decision is then owed (`owe_decision/3`), and a call's answers
  # `{:unknown, :store_busy}` (F-808, `HoldBusy.tla`'s rule D).
  defp decide(state, id, body, actor, problem \\ nil, blocks \\ nil) do
    case state.holds[id] do
      nil ->
        :not_held

      %{deciding: _} ->
        :not_held

      %{kind: :waiter} = hold ->
        {:ok, decided_now(state, id, hold, body)}

      hold ->
        opts = [actor: actor, data: hold[:data], problem: problem] ++ redrawn(hold, body)
        keys = [{:row, id} | if(blocks, do: [{:blocks, hold.account, hold.session}], else: [])]

        case try_now(state, keys, fn -> asked(state, id, hold, body, opts, blocks) end) do
          {:ok, true} -> {:ok, decided_now(state, id, hold, body)}
          {:ok, {:instead, body}} -> {:ok, decided_now(state, id, hold, body)}
          {:ok, :waits} -> {:ok, wait_once(state, id, hold, step(body, actor, problem))}
          {:ok, false} -> :not_held
          {:busy, state} -> {:busy, state}
        end
    end
  end

  # The menu hash and end of a call whose decision gives it another input (F-1011, F-1014). Claude Code
  # asks its rules after the hook's answer, so a menu draws that input, not the posted one.
  defp redrawn(%{kind: :tool, data: data}, body) when is_binary(data) and is_binary(body) do
    with true <- String.contains?(body, ~s("updatedInput")),
         {:ok, %{"hookSpecificOutput" => %{"updatedInput" => input}}} <- JSON.decode(body),
         {:ok, %{} = call} <- JSON.decode(data) do
      call = Map.put(call, "tool_input", input)
      [menu_hash: MenuHash.of(call), menu_end: MenuEnd.of(call)]
    else
      _ -> []
    end
  end

  defp redrawn(_hold, _body), do: []

  # The row's move to deciding. A Stop's block writes its count with it, in one transaction, so
  # both or neither are written; the count only when the row moved. A closed hook's allow is
  # written only beside the agent's row, read in the same transaction (`Intake.tla`'s OnlyKnown);
  # else the row gets the deny that `{:instead, body}` names.
  defp asked(state, id, %{closed: true} = hold, body, opts, _blocks) do
    Store.transaction(state.db, fn ->
      instead = if deny?(body), do: body, else: allowed(state, hold, body)
      opts = if instead == body, do: opts, else: Keyword.put(opts, :actor, "caf")

      case take_once(state, id, hold, instead) do
        :held ->
          :waits

        {:ok, _grant} ->
          opts = Keyword.put(opts, :actor, "once")
          Table.move(state.db, id, "held", "deciding", @once, now(), opts) and {:instead, @once}

        :none ->
          Table.move(state.db, id, "held", "deciding", instead, now(), opts) and
            {:instead, instead}
      end
    end)
  end

  defp asked(state, id, _hold, body, opts, nil),
    do: Table.move(state.db, id, "held", "deciding", body, now(), opts)

  defp asked(state, id, hold, body, opts, blocks) do
    Store.transaction(state.db, fn ->
      moved = Table.move(state.db, id, "held", "deciding", body, now(), opts)
      at = now()
      if moved, do: Table.put_blocks(state.db, state.host, hold.account, hold.session, blocks, at)
      moved
    end)
  end

  # What an allow takes (`Intake.tla`'s rule 4). Only a plain answer of the rules takes a grant: a
  # deny or a correction is their own. The row is read first, so a row that will not move takes none.
  defp take_once(state, id, hold, body) do
    with true <- plain?(body),
         [%{hold: "held", held_at: at}] <- Table.rows_by_id(state.db, [id]),
         {:ok, %{"tool_use_id" => call, "tool_name" => tool, "tool_input" => %{} = input} = event}
         when is_binary(call) and is_binary(tool) <- JSON.decode(hold[:data] || "") do
      named = %{account: hold.account, session: hold.session, subagent: event["agent_id"]}
      named = Map.merge(named, %{tool: tool, input: input})
      Once.take(state.db, named, call, at || now(), now())
    else
      _ -> :none
    end
  end

  defp plain?(@no_objection), do: true
  defp plain?(body), do: {:decision, body} in [tool_response(:allow), tool_response(:ask)]

  # Rule 8: another call holds the grant, and nobody knows yet whether it ran. This one keeps its
  # row held until that is settled (`once_settled/1`), or its deadline refuses it.
  defp wait_once(state, id, hold, step) do
    hold = hold |> Map.drop([:deciding, :owed]) |> Map.put(:waits, step)
    put_in(state.holds[id], unwatch(hold))
  end

  defp allowed(state, hold, body) do
    if state.agent.(hold.account, hold.session), do: body, else: @no_row
  rescue
    busy in Busy -> reraise busy, __STACKTRACE__
    _ -> @no_word
  end

  # Hold's Decides: the row says deciding, so the decision goes out. A closed hook that broke off
  # reads nothing: its row keeps the decision for the next ask.
  defp decided_now(state, id, hold, body) do
    # Read before the decision is sent: a request that has ended by then never writes it.
    hold = if Process.alive?(hold.pid), do: hold, else: Map.put(hold, :unread, true)
    tell(hold, {:decision, body})
    cue(state, hold, [id])
    state = if body == @no_row, do: warn_no_row(state, hold), else: state
    hold = hold |> Map.delete(:owed) |> Map.put(:deciding, true) |> unwatch()

    if hold[:gone],
      do: state |> put_move(id, hold, "deciding", "unknown") |> drop(id, hold),
      else: put_in(state.holds[id], hold)
  end

  defp warn_no_row(state, %{account: account, session: session}) do
    unless {account, session} in state.no_row,
      do:
        Logger.warning(
          "Intake: session #{session} of #{account} has no agent's row on #{state.host}: " <>
            "each of its tool calls is denied until it has one"
        )

    update_in(state.no_row, &MapSet.put(&1, {account, session}))
  end

  # A closed hook's refusal, stored as any decision is.
  defp refuse(state, id, hold, problem) do
    case decide(state, id, @no_word, "caf", problem) do
      {:ok, state} -> state
      :not_held -> no_word(state, id, hold)
      {:busy, state} -> no_word(state, id, hold)
    end
  end

  # Nothing could be stored, so nothing is decided: the hook asks again, and the call then takes
  # its row again (`put_row/2`).
  defp no_word(state, id, hold) do
    tell(hold, :release)
    state |> put_move(id, hold, "held", "lost") |> drop(id, hold)
  end

  # F-808, rule D: a callback's decision whose row meets the busy store is owed whole, as
  # `{:owed_decision, id}`, and nothing goes out. The hold is taken (`deciding: :owed`), so no
  # other decider or drain reaches it; its deadline still does (`owed_end/3`). `step` is
  # `%{body, actor, problem, blocks, ids}` for a decision, or `%{cap: reason}` for a Stop's cap
  # prompt. The callback's process has answered and ends, so it is no longer watched.
  defp owe_decision(state, id, step) do
    hold = state.holds[id] |> unwatch() |> Map.merge(%{deciding: :owed, owed: step})
    owe(put_in(state.holds[id], hold), {:owed_decision, id})
  end

  # An owed decision tried again: the row's move, and the decision out once it says deciding.
  # Its store calls come before any act, so a busy store leaves the state as it was
  # (`Skip.owe/4`). A hold its deadline or its plug ended first is gone, and so is the message.
  defp decided_late(state, id) do
    case state.holds[id] do
      %{deciding: :owed, owed: %{cap: reason}} = hold ->
        if Table.move(state.db, id, "held", "held", nil, now(), prompt: "stop_cap") do
          cue(state, hold, [id])
          hold = hold |> Map.drop([:deciding, :owed]) |> Map.merge(%{cap: true, reason: reason})
          %{put_in(state.holds[id], hold) | busy_until: nil}
        else
          not_held(state, id, hold)
        end

      %{deciding: :owed, owed: %{ids: ids} = step} = hold ->
        if past?(hold, ids),
          do: owed_end(state, id, hold),
          else: decided_late(state, id, hold, step)

      _ ->
        state
    end
  end

  # Whether the text of `now` rows would leave past the hold's deadline. Whoever gave them counts on
  # it that none does, and calls them unknown some time after (`Sessions.Node`).
  defp past?(hold, ids), do: ids != [] and now() >= hold.ends

  defp decided_late(state, id, hold, step) do
    opts = [actor: step.actor, data: hold[:data], problem: step.problem]
    opts = opts ++ redrawn(hold, step.body)

    case asked(state, id, hold, step.body, opts, step.blocks) do
      false ->
        not_held(state, id, hold)

      :waits ->
        %{wait_once(state, id, hold, step) | busy_until: nil}

      moved ->
        body = with true <- moved, do: step.body, else: ({:instead, body} -> body)
        state = decided_now(state, id, hold, body)

        state =
          if step.ids == [], do: state, else: put_in(state.holds[id][:tool_context], step.ids)

        %{state | busy_until: nil}
    end
  end

  # `HoldBusy.tla`'s Expires of an owed decision: a deny goes out as the deny, though its row
  # does not say deciding yet, since the call it stops never runs, and the row's end, answered,
  # is owed with it. The hold stays deciding until the plug's mark, which settles the `now` rows
  # the deny carried; the mark's own move then finds the row answered and writes nothing.
  # Anything else is dropped, and the request gets the empty response, as at any deadline.
  defp owed_end(state, id, %{owed: step} = hold) do
    state = Skip.forget(state, &(&1 == {:owed_decision, id}))

    if is_map_key(step, :body) and deny?(step.body) do
      send(hold.pid, {hold.ref, {:decision, step.body}})
      opts = [actor: step.actor, data: hold[:data], problem: step.problem, decision: step.body]
      state = write(state, {:move, id, "held", "answered", opts})
      hold = hold |> Map.delete(:owed) |> Map.put(:deciding, true)

      put_in(
        state.holds[id],
        if(step.ids == [], do: hold, else: Map.put(hold, :tool_context, step.ids))
      )
    else
      if is_map_key(step, :body), do: dropped(id, hold)
      release(state, id, hold, "expired")
    end
  end

  # An owed decision whose row is no longer held, as a settle at another start leaves it: no
  # decision goes out, and the request gets the empty response.
  defp not_held(state, id, hold) do
    tell(hold, :release)
    drop(state, id, hold)
  end

  defp deny?(body) do
    case JSON.decode(body) do
      {:ok, %{"hookSpecificOutput" => %{"permissionDecision" => "deny"}}} -> true
      {:ok, %{"hookSpecificOutput" => %{"decision" => %{"behavior" => "deny"}}}} -> true
      _ -> false
    end
  end

  # An empty response to a held request, and its row's end: Hold's Empty. The response goes
  # out first, so a try that meets the busy store never delays it; the row's writes are made
  # or owed (F-805, rule E).
  # `opts`: `actor:` (who passed it) and `problem:` (why an answer was no decision).
  defp release(state, id, hold, row_end, opts \\ []) do
    send(hold.pid, {hold.ref, :release})
    state = put_move(state, id, hold, "held", row_end, opts)

    # Spec actions StopTaken, CapAnswered and StopDeadline: a Stop passed ends the turn, and
    # Claude Code starts the next one with its count at 0 (measured on 2.1.322, F-171).
    state =
      if hold.kind == :stop and row_end in ["passed", "expired"],
        do: write(state, {:reset_blocks, hold.account, hold.session}),
        else: state

    drop(state, id, hold)
  end

  # Spec action StopHeld: the agent and its project are looked up in a process of its own, as a
  # tool call's are, and come back as `{:stop_who, …}`; a crash there is a pass.
  defp who(state, id, hold, row) do
    {me, %{agent: agent, project: project}} = {self(), state}
    input = JSON.decode!(row.data)

    lookup = fn ->
      name = agent.(hold.account, hold.session)
      send(me, {:stop_who, id, name, if(name, do: project.(name))})
    end

    {_, wmon} = spawn_monitor(lookup)
    hold |> Map.put(:input, input) |> Map.put(:wmon, wmon)
  end

  # The pause that covers a held Stop: its agent's, else its project's, else one of an unknown
  # scope that has the name of either (F-982), else none.
  defp pause_of(state, hold) do
    (hold[:agent] && state.pauses[{:agent, hold.agent}]) ||
      (hold[:project] && state.pauses[{:project, hold.project}]) ||
      Enum.find_value(state.pauses, fn {{scope, name}, how} ->
        match?({:unknown, _}, scope) && name in [hold[:agent], hold[:project]] && how
      end)
  end

  # What a held Stop waits for next. A pause that holds keeps it (with the callback's answer,
  # if one came, for the lift); a pause's word is its answer; else the callback's answer is
  # taken, or the callback is asked in a process of its own.
  defp stop_next(state, id, hold) do
    case {pause_of(state, hold), hold[:answer]} do
      {:hold, _} ->
        put_in(state.holds[id], Map.put(hold, :paused, true))

      {nil, nil} ->
        put_in(state.holds[id], hold |> Map.delete(:paused) |> ask_stop(state, id))

      {nil, answer} ->
        take(state, id, Map.delete(hold, :paused), answer, "app")

      {word, _} ->
        take(state, id, Map.delete(hold, :paused), word, "pause")
    end
  end

  defp ask_stop(hold, state, id) do
    {me, callback} = {self(), state.stop}
    blocks = blocks(state, hold.account, hold.session)

    event = %{
      agent: hold.agent,
      project: hold.project,
      account: hold.account,
      session_id: hold.session,
      cwd: cwd(hold.input),
      blocks: blocks,
      input: hold.input
    }

    {_, wmon} = spawn_monitor(fn -> send(me, {:stop_answer, id, callback.(event)}) end)
    Map.put(hold, :wmon, wmon)
  end

  # Spec action StopTaken: an answer of the callback or of a pause, against the session's count
  # of blocks in a row. A pass, or any answer at the cap or past it, is an empty body; past it
  # the row's actor is `capped`. A block below the cap's last is written in the count before
  # it goes out, in the same transaction as its row's move; the cap's last is held for a
  # person, as a `stop_cap` prompt.
  #
  # On a busy store a block, or the cap's prompt, is owed whole (F-808, rule D): nothing goes
  # out until its row is written, or until the deadline passes it.
  defp take(state, id, hold, answer, actor) do
    cap = state.stop_cap
    blocks = blocks(state, hold.account, hold.session)
    hold = unwatch(hold)
    # A reason that is not UTF-8 does not encode as JSON: out of shape, a pass (F-201).
    text? = match?({:block, r} when is_binary(r), answer) and String.valid?(elem(answer, 1))

    case answer do
      {:block, reason} when is_binary(reason) and not text? ->
        release(state, id, hold, "passed", problem: {:bad_answer, :block})

      {:block, reason} when is_binary(reason) and blocks < cap - 1 ->
        state = put_in(state.holds[id], hold)
        body = stop_block(reason)

        case decide(state, id, body, actor, nil, blocks + 1) do
          {:busy, state} -> owe_decision(state, id, step(body, actor, nil, blocks: blocks + 1))
          decided -> decided(state, decided)
        end

      # On a node no person can be asked, so the turn ends as it would at the deadline.
      {:block, reason} when is_binary(reason) and blocks == cap - 1 and state.closed ->
        release(state, id, hold, "passed", actor: "nobody")

      {:block, reason} when is_binary(reason) and blocks == cap - 1 ->
        case move_now(state, id, "held", "held", nil, prompt: "stop_cap") do
          {:busy, state} ->
            owe_decision(put_in(state.holds[id], hold), id, %{cap: reason})

          {:ok, _moved} ->
            cue(state, hold, [id])
            put_in(state.holds[id], hold |> Map.put(:cap, true) |> Map.put(:reason, reason))
        end

      {:block, reason} when is_binary(reason) ->
        release(state, id, hold, "passed", actor: "capped")

      _ ->
        release(state, id, hold, "passed", actor: if(answer == :pass, do: actor))
    end
  end

  # Spec action CapAnswered: a person's "go on" is the cap's last honored block; "end" lets
  # the turn end.
  # The count and the row's move are one transaction, so a busy store writes neither, and
  # answers `{:unknown, :store_busy}`: the person may answer again (F-808).
  defp cap_answer(state, id, hold, {:go_on, by}, from) do
    blocks = blocks(state, hold.account, hold.session)

    case decide(state, id, stop_block(hold.reason), by, nil, blocks + 1) do
      {:ok, state} ->
        {:noreply, put_in(state.holds[id][:from], from)}

      :not_held ->
        {:reply, {:refused, {:not_held, hold_of(state, id)}}, state}

      {:busy, state} ->
        {:reply, {:unknown, :store_busy}, state}
    end
  end

  defp cap_answer(state, id, hold, {:end, by}, _from),
    do: {:reply, {:ok, :sent}, release(state, id, hold, "passed", actor: by)}

  # The Stop output Claude Code 2.1.322 reads: a block sends the agent back with the reason.
  defp stop_block(reason), do: JSON.encode!(%{"decision" => "block", "reason" => reason})

  # After a pause changes, each Stop it held is looked at again.
  defp unpaused(state) do
    for {id, %{kind: :stop, paused: true}} <- state.holds, reduce: state do
      state -> stop_next(state, id, state.holds[id])
    end
  end

  defp pause_row(:hold), do: {:ok, %{how: "hold"}}
  defp pause_row(:pass), do: {:ok, %{how: "pass"}}

  defp pause_row({:block, reason} = how) when is_binary(reason) and reason != "" do
    if String.valid?(reason),
      do: {:ok, %{how: "block", reason: reason}},
      else: {:refused, {:bad_pause, how}}
  end

  defp pause_row(how), do: {:refused, {:bad_pause, how}}

  # The pauses as the start finds them. A word that `pause_how/1` does not know, which a later
  # build wrote, holds (F-982): the turn's end waits for a person instead of passing. Each row
  # with an unknown name is logged here, once a start.
  defp stored_pauses(db, host) do
    for row <- Table.pauses(db, host), into: %{} do
      how = pause_how(row)

      if match?({:unknown, _}, row.scope) or how == :unknown do
        Logger.warning(
          "Intake: the pause of #{inspect(row.name)} has a name this build does not know, scope " <>
            "#{inspect(row.scope)}, word #{inspect(row.how)}; it is kept until it is lifted"
        )
      end

      {{row.scope, row.name}, if(how == :unknown, do: :hold, else: how)}
    end
  end

  defp pause_how(%{how: "hold"}), do: :hold
  defp pause_how(%{how: "pass"}), do: :pass
  defp pause_how(%{how: "block", reason: reason}) when is_binary(reason), do: {:block, reason}
  defp pause_how(_row), do: :unknown

  @impl true
  def handle_cast({:written, id, ref}, state) do
    case state.holds[id] do
      %{ref: ^ref, deciding: true} = hold ->
        # Spec actions AnswerMarked, ToolMarked and TextMarked (Hold's Marked): the plug wrote
        # the decision.
        state = put_move(state, id, hold, "deciding", "answered")
        # Delivery.tla's ToolContextSettle: the answer that carried the `now` rows is written.
        settle_tool_context(state, Map.get(hold, :tool_context, []), :delivered)
        if hold[:from], do: GenServer.reply(hold.from, {:ok, :sent})
        {:noreply, drop(state, id, Map.put(hold, :written, true))}

      _ ->
        {:noreply, state}
    end
  end

  # The hold and its row end as before: by the plug's mark, or once its process ends.
  def handle_cast({:unsent, id, ref}, state) do
    case state.holds[id] do
      %{ref: ^ref} = hold ->
        hold = Map.put(hold, :unread, true)
        if hold[:spends], do: cue(state, hold, [id])
        {:noreply, answer_ended(put_in(state.holds[id], hold), hold)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast(:once_settled, state) do
    waiting = for {id, %{waits: step}} <- Enum.sort(state.holds), do: {id, step}

    {:noreply,
     Enum.reduce(waiting, state, fn {id, step}, state ->
       state = update_in(state.holds[id], &Map.delete(&1, :waits))

       case decide(state, id, step.body, step.actor, step.problem) do
         {:ok, state} -> state
         :not_held -> state
         {:busy, state} -> owe_decision(state, id, step)
       end
     end)}
  end

  def handle_cast({:closed, key, ref}, state) do
    case state.holds[key] do
      # Spec action HeartbeatFails (Hold's Cut, then Settles): a write to the connection failed.
      %{ref: ^ref} = hold -> {:noreply, settle(state, key, hold, :closed)}
      _ -> {:noreply, state}
    end
  end

  # Nothing is kept while no previous secret is declared.
  defp secret_post(%{previous: nil} = state, _key, _event, _which), do: state

  defp secret_post(state, key, event, which),
    do: update_in(state.secret_posts, &SecretPosts.add(&1, key, event, which, now()))

  defp forget_ended(%{secret_posts: posts} = state) when posts == %{}, do: state

  defp forget_ended(state),
    do: %{state | secret_posts: SecretPosts.keep(state.secret_posts, state.previous.live.())}

  defp prune(state) do
    state = forget_ended(state)
    at = now()
    %{keep: keep, tool_keep: tool_keep, stale: bound, batch: batch} = state.prune
    before = %{rows: at - keep, tool_rows: at - tool_keep, places: at - bound}
    state = warn_stale(state, at - bound)
    walk = %{after: state.prune.after, scan: state.prune.scan, batch: batch}
    %{ids: ids, next: next} = Table.prune_candidates(state.db, state.host, before, walk)
    # The read takes no write lock; only a prune with candidates writes (F-811).
    pruned = Table.prune(state.db, state.host, before, ids)
    state = put_in(state.prune.after, next)

    for {account, ids} <- Enum.group_by(pruned, &elem(&1, 1), &elem(&1, 0)),
        do: cue(state, account, ids)

    state
  end

  @impl true
  # One bounded batch per tick, in this process, which owns the table: a batch is one bounded
  # read and, with candidates, one statement, so a post waits at most that long (F-341, F-811).
  def handle_info(:prune, state) do
    state = Skip.tick(__MODULE__, state, &(&1 |> prune() |> noted_ended()))
    Process.send_after(self(), :prune, state.prune.every)
    {:noreply, state}
  end

  # F-805: what a busy store left owed is tried again `repay:` ms after the last try ended, one
  # at a time, oldest first; one that meets the busy store again stays first (`Skip.owe/4`),
  # and one that runs sends the next. The next `:repay` is armed when the try ends
  # (`repaying/3`), so Intake is free between tries.
  def handle_info(:repay, state),
    do: {:noreply, Skip.repay(%{state | repay_timer: nil})}

  def handle_info({:owed_write, write} = message, state),
    do: {:noreply, repaying(state, message, &repaid(&1, write))}

  def handle_info({:owed_post, ref} = message, state),
    do: {:noreply, repaying(state, message, &posted(&1, ref))}

  def handle_info({:owed_decision, id} = message, state),
    do: {:noreply, repaying(state, message, &decided_late(&1, id))}

  # `HoldBusy.tla`'s Expires of a tool call's post that waited its whole deadline for its row:
  # the empty response, so the call goes unjudged, and its row's end, expired, is written or
  # owed.
  def handle_info({:post_bound, ref}, state) do
    case Map.pop(state.posts, ref) do
      {nil, _posts} ->
        {:noreply, state}

      {post, posts} ->
        Logger.warning(
          "Intake: a #{post.row.event} call of session #{post.row.session_id} went unjudged: " <>
            "its row waited #{state.deadlines[post.kind]} ms for a busy store"
        )

        send(post.pid, {ref, :release})
        state = Skip.forget(%{state | posts: posts}, &(&1 == {:owed_post, ref}))

        # A closed hook got no word, and asks again: a row would say that its ask had ended.
        if state.closed and post.kind == :tool,
          do: {:noreply, unnote(state, post)},
          else: {:noreply, write(state, {:insert, post, "expired"})}
    end
  end

  def handle_info({:expire, id}, state) do
    say_late(state, id)

    case state.holds[id] do
      # Spec actions HoldExpires, ToolDeadline and WaiterExpires: no decision. A deciding hold
      # is past it.
      %{deciding: true} -> {:noreply, state}
      %{deciding: :owed, closed: true} = hold -> {:noreply, no_word(state, id, hold)}
      %{closed: true} = hold -> {:noreply, refuse(state, id, hold, nil)}
      %{deciding: :owed} = hold -> {:noreply, owed_end(state, id, hold)}
      %{} = hold -> {:noreply, unanswered(state, id, hold, "expired")}
      nil -> {:noreply, state}
    end
  end

  # With `tool_context:`, a PostToolUse's answer carries the `now` rows its decider took
  # (F-458): every end before a decision is handed to the plug puts them back, since nothing of
  # them was written.
  def handle_info({word, id, answer}, state) when word in [:tool_answer, :wrapped_answer] do
    hold = state.holds[id]
    state = near_miss(state, hold)

    case ask_once(state, id, hold, answer, word == :wrapped_answer) do
      {:ok, state} ->
        {:noreply, state}

      # On a busy store the `ask` is owed, and the grant is bound to the call at once, so no
      # other call takes it meanwhile.
      {:busy, state, {grant_id, call, input}, body} ->
        state = bind_grant(state, id, grant_id, call, input)
        {:noreply, owe_decision(state, id, step(body, "once", nil))}

      :none ->
        tool_answered(state, id, hold, answer)
    end
  end

  # A grant is dropped one window past its deadline, which no call reaches (BlockedCall.tla's
  # GrantExpire), and so is the word of one that ended: `Refusals` had that long to read its end.
  def handle_info({:grant_expire, hold, ref}, state) do
    drop = fn grants ->
      if match?(%{ref: ^ref}, grants[hold]), do: Map.delete(grants, hold), else: grants
    end

    {:noreply, %{state | grants: drop.(state.grants), ended_grants: drop.(state.ended_grants)}}
  end

  def handle_info({:stop_who, id, agent, project}, state) do
    case state.holds[id] do
      %{kind: :stop, wmon: _} = hold when not is_map_key(hold, :deciding) ->
        hold = hold |> unwatch() |> Map.merge(%{agent: agent, project: project})
        {:noreply, stop_next(state, id, hold)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:stop_answer, id, answer}, state) do
    case state.holds[id] do
      # An answer after the deadline, for a request gone, or for a row a person now answers:
      # dropped (LateDropped).
      %{kind: :stop, wmon: _} = hold when not is_map_key(hold, :deciding) ->
        {:noreply, stop_next(state, id, hold |> unwatch() |> Map.put(:answer, answer))}

      _ ->
        {:noreply, state}
    end
  end

  # F-335: the plug wrote a drained hold's pass.
  def handle_info({:drained, id, ref}, state) do
    case state.drains[id] do
      %{ref: ^ref} -> {:noreply, state |> drain_end(id, "passed") |> drain_done()}
      _ -> {:noreply, state}
    end
  end

  # F-335: the drain's bound came with passes not yet written: their rows settle lost, though a
  # pass may still go out.
  def handle_info({:drain_bound, from}, %{drain: %{from: from}} = state) do
    state = %{state | drain: %{state.drain | timer: nil}}
    state = Enum.reduce(Map.keys(state.drains), state, &drain_end(&2, &1, "lost"))
    {:noreply, drain_done(state)}
  end

  def handle_info({:drain_bound, _from}, state), do: {:noreply, state}

  def handle_info({:DOWN, mon, :process, _, reason}, state) do
    case Enum.find(state.holds, fn {_, h} -> mon in [h.mon, h[:wmon]] end) do
      {id, %{wmon: ^mon, closed: true} = hold} ->
        {:noreply, refuse(state, id, hold, {:rules, :ended})}

      # A closed hook's connection broke: its rules go on, and the hook asks again for their word.
      # One whose answer went out is settled below: it may have been read.
      {id, %{closed: true} = hold} when not is_map_key(hold, :deciding) ->
        {:noreply, put_in(state.holds[id][:gone], true)}

      {id, %{closed: true, deciding: :owed}} ->
        {:noreply, put_in(state.holds[id][:gone], true)}

      # The callback crashed or exited before it answered: no decision.
      {id, %{wmon: ^mon} = hold} ->
        {:noreply, unanswered(state, id, hold, "passed")}

      # Spec actions HoldSettled and ToolSettled (Hold's Cut, then Settles): the request
      # closed before its response was written.
      {id, hold} ->
        {:noreply, settle(state, id, hold, reason)}

      nil ->
        {:noreply, drain_down(state, mon)}
    end
  end

  defp settle(state, id, %{deciding: true} = hold, reason) do
    state = put_move(state, id, hold, "deciding", "unknown")

    # Delivery.tla's ToolContextPlugGone: the plug ended before it said the answer was written,
    # which it may have been.
    settle_tool_context(state, Map.get(hold, :tool_context, []), :unknown)
    if hold[:from], do: GenServer.reply(hold.from, {:unknown, {:request_closed, reason}})
    drop(state, id, hold)
  end

  defp settle(state, id, hold, _reason) do
    state = put_move(state, id, hold, "held", "lost")
    drop(state, id, hold)
  end

  # F-335, Hold's Drains: a waiter has no row, and is passed as `pass_waiter/4` passes it. A
  # held request whose plug is alive is told to write its pass, and leaves the holds, so no
  # deadline, decider or answer reaches it after; its row stays held until the plug says the
  # pass is written. One whose plug is gone settles lost at once (Hold's Settles).
  defp drain_hold(state, key, %{kind: :waiter} = hold), do: release(state, key, hold, "passed")

  # `NodeSwitch.tla`'s rule 3: a node that stops gives a closed hook no word, and it asks the next.
  defp drain_hold(state, id, %{closed: true} = hold), do: count(no_word(state, id, hold), "lost")

  defp drain_hold(state, id, hold) do
    if Process.alive?(hold.pid) do
      hold = unwatch(hold)
      Process.cancel_timer(hold.timer)
      send(hold.pid, {hold.ref, :drain})
      %{state | holds: Map.delete(state.holds, id), drains: Map.put(state.drains, id, hold)}
    else
      count(settle(state, id, hold, :gone), "lost")
    end
  end

  # A drained hold's end: `passed` once its pass is written, `lost` when its plug went first or
  # the drain's bound came. A Stop passed ends the turn, as `release/5`'s does.
  defp drain_end(state, id, row_end) do
    {hold, drains} = Map.pop(state.drains, id)
    Process.demonitor(hold.mon, [:flush])
    state = put_move(state, id, hold, "held", row_end)

    state =
      if hold.kind == :stop and row_end == "passed",
        do: write(state, {:reset_blocks, hold.account, hold.session}),
        else: state

    cue(state, hold, [id])
    count(%{state | drains: drains}, row_end)
  end

  defp count(%{drain: %{} = drain} = state, "passed"),
    do: %{state | drain: %{drain | passed: drain.passed + 1}}

  defp count(%{drain: %{} = drain} = state, "lost"),
    do: %{state | drain: %{drain | lost: drain.lost + 1}}

  defp count(state, _row_end), do: state

  # The drain call is answered once no drained hold waits on its plug.
  defp drain_done(%{drain: %{} = drain, drains: drains} = state) when map_size(drains) == 0 do
    if drain.timer, do: Process.cancel_timer(drain.timer)
    GenServer.reply(drain.from, {:ok, Map.take(drain, [:passed, :lost])})
    %{state | drain: nil}
  end

  defp drain_done(state), do: state

  # F-335, Hold's Settles during the drain: a drained hold's plug ended before it wrote the pass.
  defp drain_down(state, mon) do
    case Enum.find(state.drains, fn {_, h} -> h.mon == mon end) do
      {id, _} -> state |> drain_end(id, "lost") |> drain_done()
      nil -> state
    end
  end

  defp decided(_state, {:ok, state}), do: state
  defp decided(state, :not_held), do: state

  # A closed hook's answer: the rules' word, or a refusal that says why there is none.
  defp tool_answered(state, id, %{closed: true}, answer) do
    {body, actor, problem} =
      case answer do
        :pass -> {@no_objection, "app", nil}
        :no_row -> {@no_row, "caf", nil}
        {:crashed, name} -> {@no_word, "caf", {:rules, name}}
        answer -> closed_answer(tool_answer(:tool, answer))
      end

    case decide(state, id, body, actor, problem) do
      {:ok, state} -> {:noreply, state}
      :not_held -> {:noreply, state}
      {:busy, state} -> {:noreply, owe_decision(state, id, step(body, actor, problem))}
    end
  end

  # The app's callback's answer to a tool hold, with the `now` rows it carried (F-458).
  defp tool_answered(state, id, hold, answer) do
    {answer, ids, problem} =
      case answer do
        {:carried, answer, ids, problem} -> {answer, ids, problem}
        answer -> {answer, [], nil}
      end

    late? = hold != nil and past?(hold, ids)

    case {hold, hold && tool_answer(hold.kind, answer)} do
      # A decision after the deadline, or for a request gone: dropped, never sent (LateDropped).
      {nil, _} ->
        settle_tool_context(state, ids, :put_back)
        {:noreply, state}

      {%{deciding: _}, _} ->
        settle_tool_context(state, ids, :put_back)
        {:noreply, state}

      # `HostNow.tla`, rule 4: this process came to the answer late, before the deadline's own message.
      {hold, _} when late? ->
        settle_tool_context(state, ids, :put_back)
        {:noreply, release(state, id, hold, "expired")}

      {hold, :pass} ->
        settle_tool_context(state, ids, :put_back)
        {:noreply, release(state, id, hold, "passed", problem: problem)}

      # An answer out of shape is no decision, and its row says why.
      {hold, {:refused, why}} ->
        settle_tool_context(state, ids, :put_back)
        {:noreply, release(state, id, hold, "passed", problem: why)}

      {_hold, {:decision, body}} ->
        case decide(state, id, body, "app", problem) do
          {:ok, state} when ids != [] ->
            {:noreply, put_in(state.holds[id][:tool_context], ids)}

          {:ok, state} ->
            {:noreply, state}

          :not_held ->
            {:noreply, tap(state, &settle_tool_context(&1, ids, :put_back))}

          # Rule D: owed, with the rows it carried, which go back if it is dropped.
          {:busy, state} ->
            {:noreply, owe_decision(state, id, step(body, "app", problem, ids: ids))}
        end
    end
  end

  defp closed_answer({:decision, body}), do: {body, "app", nil}
  defp closed_answer({:refused, why}), do: {@no_word, "caf", why}
  defp closed_answer(:pass), do: {@no_word, "caf", {:bad_answer, :shape}}

  # An owed decision's data: what `decide/6` takes.
  defp step(body, actor, problem, more \\ []) do
    %{body: body, actor: actor, problem: problem, blocks: more[:blocks], ids: more[:ids] || []}
  end

  # An owed decision dropped at its deadline: said once per decision, since a busy window may
  # skip the store's own log. Never the decision's text or the call's input.
  defp dropped(id, hold) do
    Logger.warning(
      "Intake: a decision for #{@events[hold.kind]} of session #{hold.session} (row #{id}) " <>
        "was dropped at its deadline: its row waited for a busy store"
    )
  end

  # An allow once's grant (F-660, `BlockedCall.tla`). Its key names the call as the denial's
  # post did: the session, a subagent's id, the tool and its whole input. It leaves the account
  # out: a session that moves keeps its id, and so its grant (F-1078, AllowOnce.tla's Moves).
  defp grant_key(session, event),
    do: {session, event["agent_id"], event["tool_name"], event["tool_input"]}

  # The call of a held denial, read from its row: the hold keeps no data of its own. With it the
  # refusal's id, in the form `Refusals` gives it, for the log.
  defp denied_call(state, id, hold) do
    with [%{data: data}] when is_binary(data) <- Table.rows_by_id(state.db, [id]),
         {:ok, %{"tool_name" => tool} = event} when is_binary(tool) <- JSON.decode(data) do
      refusal = "refusal:#{hold.account}:#{hold.session}:#{event["tool_use_id"]}"
      {:ok, grant_key(hold.session, event), refusal}
    else
      _ -> {:refused, :no_call}
    end
  end

  # AllowOnce.tla's Init: until the message that names the call is read, the deadline is a
  # backstop, `wait` (the bound `Refusals` gives the message) plus one window.
  defp put_grant(state, hold, key, refusal, wait) do
    grant = %{key: key, denied: key, call: nil, spent: false, deadline: nil, ref: nil, timer: nil}
    grant = Map.merge(grant, %{refusal: refusal, near: 0, answer: nil})
    arm_grant(state, hold, grant, now() + wait + state.grant_deadline)
  end

  # The deadline, and the timer that drops the grant one window past it.
  defp arm_grant(state, hold, grant, deadline) do
    if grant.timer, do: Process.cancel_timer(grant.timer)
    ref = make_ref()
    after_ms = until(state, deadline) - now()
    timer = Process.send_after(self(), {:grant_expire, hold, ref}, after_ms)
    put_in(state.grants[hold], %{grant | deadline: deadline, ref: ref, timer: timer})
  end

  defp until(state, deadline), do: deadline + state.grant_deadline

  defp times(state, %{spent: spent, deadline: deadline}),
    do: %{spent: spent, deadline: deadline, until: until(state, deadline)}

  # AllowOnce.tla's End (F-1020): only an answer that the plug marked as written is a sure one.
  defp grant_word(%{answer: :written} = grant),
    do: if(grant.spent, do: :ran, else: :expired_unused)

  defp grant_word(grant), do: if(free?(grant), do: :expired_unused, else: :unknown)

  defp free?(grant), do: grant.call == nil and not grant.spent

  # F-1001: a call of the same session, subagent and tool as a free grant's, with another input, is
  # logged: it may be the repeat, changed. The line names what differs, never any text of the input.
  # An agent may make other calls before it repeats one, so a grant has a few lines, not one.
  defp near_miss(%{grants: grants} = state, %{kind: :tool, data: data} = hold)
       when grants != %{} and is_binary(data) do
    with {:ok, %{} = event} <- JSON.decode(data),
         {_, _, tool, input} = key = grant_key(hold.session, event),
         false <- Enum.any?(grants, fn {_, g} -> g.key == key end) do
      at = now()
      near = fn g -> free?(g) and at < g.deadline and g.near < @near_misses end

      for {id, g} <- grants, near.(g), put_elem(g.key, 3, input) == key, reduce: state do
        state ->
          Logger.info(
            "Intake: a #{tool} call is not the one allowed once by #{g.refusal}: it differs in " <>
              differs(elem(g.key, 3), input)
          )

          update_in(state.grants[id].near, &(&1 + 1))
      end
    else
      _ -> state
    end
  end

  defp near_miss(state, _hold), do: state

  defp differs(%{} = allowed, %{} = came) do
    for(
      key <- Enum.sort(Map.keys(Map.merge(allowed, came))),
      Map.fetch(allowed, key) != Map.fetch(came, key),
      do: key <> sizes(key, allowed[key], came[key])
    )
    |> Enum.join(", ")
  end

  defp differs(_allowed, _came), do: "the whole input"

  defp sizes("command", allowed, came) when is_binary(allowed) and is_binary(came) do
    from = :binary.longest_common_prefix([allowed, came])
    " (#{byte_size(allowed)} bytes allowed, #{byte_size(came)} came, the same up to byte #{from})"
  end

  defp sizes(_key, _allowed, _came), do: ""

  # BlockedCall.tla's GrantAsk, AllowOnce.tla's Takes: an answer that leaves the call's input, or
  # puts it in the framework's own wrapper, becomes `ask` for a call a free grant names. That
  # sends the call to the permission prompt in place of the classifier. A deny or the app's own
  # correction is the callback's, and the grant stays free: `:none`.
  defp ask_once(state, id, hold, answer, wrapped?) do
    with {:ok, body, input} <- once_ask(answer, wrapped?),
         {:ok, grant_id, call} <- grant_for(state, hold) do
      case decide(state, id, body, "once") do
        {:ok, state} -> {:ok, bind_grant(state, id, grant_id, call, input)}
        :not_held -> {:ok, state}
        {:busy, state} -> {:busy, state, {grant_id, call, input}, body}
      end
    end
  end

  # AllowOnce.tla's answer "none" (F-1001): the callback gave no word, by its deadline or since it
  # crashed. That is a pass, so a free grant for the call still answers `ask`. On a busy store
  # nothing goes out, and the grant stays free for the next repeat: no deadline is left to owe it to.
  defp unanswered(state, id, hold, row_end) do
    state = near_miss(state, hold)

    case ask_once(state, id, hold, :pass, false) do
      {:ok, state} -> state
      {:busy, state, _grant, _body} -> release(state, id, hold, row_end)
      :none -> release(state, id, hold, row_end)
    end
  end

  # A PreToolUse whose callback is still at work at the deadline: the app's rules had no word on the
  # call, which nothing else tells (F-1001).
  defp say_late(state, id) do
    with %{kind: :tool, wmon: _, data: data} = hold when not is_map_key(hold, :deciding) <-
           state.holds[id] do
      ms = now() - hold.ends + state.deadlines.tool
      tool = with {:ok, %{"tool_name" => tool}} <- JSON.decode(data || ""), do: tool

      Logger.info(
        "Intake: the rules gave no answer on hold #{id}, a #{inspect(tool)} call, in #{ms} ms"
      )
    end
  end

  # The `ask` that a callback's answer becomes under a grant (F-1001), with the wrapped input when it
  # has one: it carries the answer's note and the framework's wrap. `:none` for a deny, for an
  # input of the app's own, and for an answer out of shape, which passes and whose row says why.
  defp once_ask(plain, _wrapped?) when plain in [:pass, :allow, :ask],
    do: once_ask({plain, []}, false)

  defp once_ask({word, opts}, wrapped?) when word in [:pass, :allow, :ask] and is_list(opts) do
    with {:ok, fields} <- corrections(opts, [:updated_input, :additional_context]),
         true <- wrapped? or not is_map_key(fields, "updatedInput") do
      fields = Map.put(fields, "permissionDecisionReason", @once_reason)
      {:decision, body} = tool_response("ask", fields)
      {:ok, body, fields["updatedInput"]}
    else
      _ -> :none
    end
  end

  defp once_ask(_answer, _wrapped?), do: :none

  # The asked call's request carries the input its `ask` gave, so from here on the grant is looked
  # for by that one. The hold names its grant until it ends (`drop/3`).
  defp bind_grant(state, id, grant_id, call, input) do
    state = put_in(state.holds[id][:once], {grant_id, call})

    update_in(state.grants[grant_id], fn %{key: key} = grant ->
      %{grant | call: call, answer: :sent, key: if(input, do: put_elem(key, 3, input), else: key)}
    end)
  end

  # How the `ask` or the `allow` of a grant ended, as its hold ends or the plug says that it wrote
  # none. Once the grant is spent, `answer` is of the `allow` alone: the mark of the `ask` may come
  # after it.
  defp answer_ended(state, hold) do
    out? = hold[:deciding] == true and not is_map_key(hold, :unread)
    answer = if hold[:written] && out?, do: :written, else: :unsure

    case hold do
      %{spends: grant_id} -> put_answer(state, grant_id, true, answer)
      %{once: {grant_id, _call}} when out? -> put_answer(state, grant_id, false, answer)
      _ -> free_grant(state, hold)
    end
  end

  defp put_answer(state, grant_id, spent, answer) do
    case state.grants[grant_id] do
      %{spent: ^spent} -> put_in(state.grants[grant_id].answer, answer)
      _ -> state
    end
  end

  # AllowOnce.tla's Free (F-1006): nobody read the `ask`, so the next repeat may take the grant, by
  # the input the person allowed and within the deadline it has. One that another call's request
  # spent meanwhile, that `Refusals` ended, or that a repeat has taken since, stays as it is.
  defp free_grant(state, %{once: {grant_id, call}}) do
    case state.grants[grant_id] do
      %{call: ^call, spent: false} = grant ->
        Logger.info(
          "Intake: the ask for the call allowed once by #{grant.refusal} was not sent: its grant " <>
            "is free again"
        )

        put_in(state.grants[grant_id], %{grant | call: nil, answer: nil, key: grant.denied})

      _ ->
        state
    end
  end

  defp free_grant(state, _hold), do: state

  # The free grant that a tool hold's call takes, with the call it binds to: the oldest free one of
  # the same call, before its deadline. The deadline is read too, since the timer's message may
  # still wait behind this one. A hold that this process reaches past the plug's own bound takes
  # none: its request is answered, so the `ask` would go to nobody.
  defp grant_for(state, %{kind: :tool, data: data} = hold) when not is_map_key(hold, :deciding) do
    with {:ok, %{"tool_use_id" => call} = event} <- JSON.decode(data || ""),
         key = grant_key(hold.session, event),
         at = now(),
         true <- at < hold.ends + @margins.tool,
         [{id, _} | _] <-
           state.grants
           |> Enum.filter(fn {_, g} -> g.key == key and free?(g) and at < g.deadline end)
           |> Enum.sort() do
      {:ok, id, call}
    else
      _ -> :none
    end
  end

  defp grant_for(_state, _hold), do: :none

  # A request with no `tool_use_id` (F-994): held, and allowed in `spend_grant/3`, when it is the
  # call that a grant was asked for, by its session, subagent, tool and whole input. Any other
  # stays a problem row that nobody holds: Bandit does not tell a held request that its menu was
  # answered in the terminal (F-121), so its card would stay open until the hold's deadline.
  defp once_request(state, row) do
    with {:ok, event, request} <- Event.unnamed(row.data) do
      key = grant_key(request.session_id, event)

      case asked_grant(state, key, fn _call -> true end) do
        {:ok, grant_id} -> Map.merge(request, %{key: own_key(request), grant: grant_id})
        :none -> %{row | key: own_key(row)}
      end
    else
      :error -> row
    end
  end

  # A row for each post, also of equal bodies: two equal calls of one turn post equal requests, and
  # each one's menu has its own (F-1014). Claude Code posts a request once (F-24).
  defp own_key(row), do: "#{row.key}:#{now()}:#{unique()}"

  # The oldest grant of `key` that was asked for a call `call?` takes, not spent, in its window.
  defp asked_grant(state, key, call?) do
    state.grants
    |> Enum.filter(fn {_, g} ->
      g.key == key and g.call != nil and call?.(g.call) and not g.spent and now() < g.deadline
    end)
    |> Enum.sort()
    |> case do
      [{id, _} | _] -> {:ok, id}
      [] -> :none
    end
  end

  # `once_request/3` found the grant of a request with no id; one with an id names its call.
  defp request_grant(_state, _hold, %{grant: grant_id}), do: {:ok, grant_id}

  defp request_grant(state, hold, row) do
    with {:ok, %{"tool_use_id" => call} = event} <- JSON.decode(row.data || ""),
         do: asked_grant(state, grant_key(hold.session, event), &(&1 == call))
  end

  # BlockedCall.tla's GrantSpend: the asked call's PermissionRequest is allowed and its grant
  # marked spent in the same step, so no second call is allowed by it. The grant stays, spent,
  # until `Refusals` ends it (AllowOnce.tla's Close) or its timer drops it. The request's hold names
  # the grant, for how its `allow` ends.
  defp spend_grant(state, id, row) do
    with {:ok, grant_id} <- request_grant(state, state.holds[id], row),
         {:ok, body} <- permission_response(:allow),
         {:ok, state} <- spend(state, id, body) do
      state = put_in(state.holds[id][:spends], grant_id)
      update_in(state.grants[grant_id], &%{&1 | spent: true, answer: :sent})
    else
      _ -> state
    end
  end

  # A grant's allow on a busy store is owed (rule D), and the grant spent at once, so no second
  # call is allowed by it.
  defp spend(state, id, body) do
    case decide(state, id, body, "once") do
      {:busy, state} -> {:ok, owe_decision(state, id, step(body, "once", nil))}
      decided -> decided
    end
  end

  defp unwatch(%{wmon: wmon} = hold) do
    Process.demonitor(wmon, [:flush])
    Map.delete(hold, :wmon)
  end

  defp unwatch(hold), do: hold

  # One drop for every kind: whatever comes for this hold after it is dropped. A decision still
  # owed goes with it, and the `now` rows it carried go back (F-808). An `ask` that never went out
  # frees its grant. One that did, or may have, keeps it: its menu may be up (F-1006).
  defp drop(state, id, hold) do
    hold = unwatch(hold)
    Process.demonitor(hold.mon, [:flush])
    Process.cancel_timer(hold.timer)
    cue(state, hold, [id])

    state = answer_ended(state, hold)

    state =
      case hold do
        %{owed: step} ->
          settle_tool_context(state, Map.get(step, :ids, []), :put_back)
          Skip.forget(state, &(&1 == {:owed_decision, id}))

        _ ->
          state
      end

    replace(%{state | holds: Map.delete(state.holds, id)}, id, hold)
  end

  # Spec action WaiterReplaced: the session's waiter's hold ended, so the newest held behind it
  # takes its place, or the session has none.
  defp replace(state, key, %{kind: :waiter, account: account, session: session}) do
    session_key = {account, session}

    if state.waiters[session_key] == key do
      behind =
        for {{:waiter, n} = k, %{account: ^account, session: ^session}} <- state.holds,
            do: {n, k}

      # The session's waiter went, and another took its place or none did: either way a row
      # due to it may go now, or must wait for the next.
      waiters_cue(state, account, session)

      case Enum.max(behind, fn -> nil end) do
        {_, next} -> put_in(state.waiters[session_key], next)
        nil -> %{state | waiters: Map.delete(state.waiters, session_key)}
      end
    else
      state
    end
  end

  defp replace(state, _id, _hold), do: state

  # A hold's row moves, for the kinds that have one; a waiter's hold has none, and its
  # delivery's row is `Mailbox`'s. `put_move/6` is rule E's: the move is made or owed. A
  # decision's move (`move_now/8`) is made now or not at all: `{:ok, moved?}` or `{:busy, state}`.
  defp put_move(state, id, hold, from, to, opts \\ [])
  defp put_move(state, _id, %{kind: :waiter}, _from, _to, _opts), do: state
  defp put_move(state, id, _hold, from, to, opts), do: write(state, {:move, id, from, to, opts})

  defp move_now(state, id, from, to, decision, opts) do
    try_now(state, {:row, id}, fn -> Table.move(state.db, id, from, to, decision, now(), opts) end)
  end

  # One write tried now: `{:ok, result}`, or `{:busy, state}` when the store is taken as busy,
  # a write of the same `key` is owed before it, or it meets the busy store.
  defp try_now(state, key, write) do
    if busy?(state) or owes?(state, key) do
      {:busy, state}
    else
      case Skip.write(__MODULE__, state, write) do
        {:ok, result} -> {:ok, result}
        {:busy, state} -> {:busy, met_busy(state)}
      end
    end
  end

  # F-805, rule E (`HoldBusy.tla`): a row's write is made at once only when the store is not
  # taken as busy and nothing is owed for its row before it; otherwise, or when it meets the
  # busy store, it is owed, and the callback goes on.
  defp write(state, write) do
    case try_now(state, key(write), fn -> run(state, write) end) do
      {:ok, :ok} -> written(state, write)
      {:busy, state} -> owe_write(state, write)
    end
  end

  # The store is taken as busy for one repay interval after a try met it, or until a repay runs:
  # meanwhile writes are owed and decisions refused without a try. So only the repay waits out
  # the busy bound, and a post waits behind one such try at most, well inside its call's
  # timeout.
  defp busy?(%{busy_until: until}),
    do: until != nil and System.monotonic_time(:millisecond) < until

  # The window and the next repay start together, when the try that met the store ended.
  defp met_busy(state) do
    state = %{state | busy_until: System.monotonic_time(:millisecond) + state.repay}
    if Skip.owed(state) == [], do: state, else: rearm(state)
  end

  defp rearm(state) do
    if state.repay_timer, do: Process.cancel_timer(state.repay_timer)
    repay_later(%{state | repay_timer: nil})
  end

  # An owed write, kept up to the cap. Past it the write is dropped, with one error a streak:
  # its row stays as last written, and the next start settles it (held lost, deciding unknown).
  defp owe_write(state, write) do
    if Enum.count(Skip.owed(state), &match?({:owed_write, _}, &1)) < state.owed_cap do
      owe(state, {:owed_write, write})
    else
      unless state.dropping,
        do:
          Logger.error(
            "Intake dropped a write past #{state.owed_cap} owed: #{inspect(key(write))}"
          )

      state = %{state | dropped: state.dropped + 1, dropping: true}
      with {:insert, post, _end} <- write, do: lose(state, post), else: (_ -> state)
    end
  end

  # F-1031 (`Menu.tla`'s `Owes`): the call's entry is in the file before its hook is answered. A
  # post of the same call again keeps its first entry's time.
  defp note(state, %{account: account, stored: stored, at: at}) do
    case OwedCalls.entry(account, stored, at, last_row(state)) do
      nil ->
        state

      entry ->
        before = Map.get(state.noted, {account, stored.key}, entry)
        put_noted(state, {account, stored.key}, %{before | "state" => "owed"})
    end
  end

  # With no answer the place is after every row: then nothing says that the call has ended.
  defp last_row(state) do
    case Skip.write(__MODULE__, state, fn -> Table.last_id(state.db) end) do
      {:ok, id} -> id
      {:busy, _state} -> @no_row_yet
    end
  end

  # The row never will be written: the entry stays until the call has ended.
  defp lose(state, %{account: account, stored: %{key: key}}) do
    case state.noted do
      %{{^account, ^key} => entry} ->
        put_noted(state, {account, key}, %{entry | "state" => "lost"})

      _none ->
        state
    end
  end

  # The row is written, or the call does not run.
  defp unnote(state, %{account: account, stored: %{key: key}}),
    do: keep_noted(state, Map.delete(state.noted, {account, key}))

  defp written(state, {:insert, post, _end}), do: unnote(state, post)
  defp written(state, _write), do: state

  defp put_noted(state, key, entry), do: keep_noted(state, Map.put(state.noted, key, entry))

  # An answer never waits for the file: one that can't be written is an error in the log, and the
  # next change or prune writes the whole again.
  defp keep_noted(%{noted: noted, unwritten: false} = state, noted), do: state

  defp keep_noted(state, noted) do
    case OwedCalls.write(state.noted_path, Map.values(noted)) do
      :ok ->
        %{state | noted: noted, unwritten: false}

      {:unknown, reason} ->
        unless state.unwritten,
          do: Logger.error("Intake can't write the calls whose rows it owes: #{inspect(reason)}")

        %{state | noted: noted, unwritten: true}
    end
  end

  # What the last process here owed is lost, but for a row it wrote before it could take the entry
  # out. A file that can't be read is put aside: else its session's cards would stay dead.
  defp noted_before(state) do
    case OwedCalls.read(state.noted_path) do
      {:ok, []} ->
        state

      {:ok, entries} ->
        lost =
          for %{"account" => account, "key" => key} = entry <- entries,
              not Table.stored?(state.db, state.host, account, key),
              into: %{},
              do: {{account, key}, %{entry | "state" => "lost"}}

        # The file has them as owed, so it is written also when no entry went.
        keep_noted(%{state | noted: nil}, lost)

      {:unknown, reason} ->
        aside = OwedCalls.set_aside(state.noted_path)

        Logger.error(
          "Intake can't read the calls whose rows were owed (#{inspect(reason)}) and goes on " <>
            "with none; the file was put aside: #{inspect(aside)}"
        )

        state
    end
  end

  # A file whose last write failed is written again, also when no entry is left: it may still have one.
  defp noted_ended(%{noted: noted} = state) when noted == %{}, do: keep_noted(state, noted)

  defp noted_ended(state) do
    upto = Table.last_id(state.db)

    keep_noted(
      state,
      Map.reject(state.noted, fn {_key, entry} ->
        entry["state"] == "lost" and
          (Table.entry_over?(state.db, state.host, entry, upto) or
             (state.live != nil and state.live.(entry["account"], entry["session"]) == false))
      end)
    )
  end

  defp owe(state, message) do
    state |> Map.put(:owed, Skip.owed(state) ++ [message]) |> repay_later()
  end

  defp repay_later(%{repay_timer: nil} = state),
    do: %{state | repay_timer: Process.send_after(self(), :repay, state.repay)}

  defp repay_later(state), do: state

  # What an owed write is about: its row, an event's key, or a session's count of blocks.
  defp key({:move, id, _from, _to, _opts}), do: {:row, id}
  defp key({:insert, %{account: account, stored: stored}, _end}), do: {:key, account, stored.key}
  defp key({:reset_blocks, account, session}), do: {:blocks, account, session}
  defp key({:start, _upto}), do: :start

  # Whether a write about `keys` (one key or several) is owed before this one: an owed write,
  # or an owed decision for the row, or for the session's count a Stop's block writes with it.
  defp owes?(state, keys) when is_list(keys), do: Enum.any?(keys, &owes?(state, &1))

  defp owes?(state, key) do
    Enum.any?(Skip.owed(state), fn
      {:owed_write, write} -> key(write) == key
      {:owed_decision, id} -> key in decision_keys(state.holds[id], id)
      _post -> false
    end)
  end

  defp decision_keys(%{account: a, session: s, owed: %{blocks: n}}, id) when is_integer(n),
    do: [{:row, id}, {:blocks, a, s}]

  defp decision_keys(_hold, id), do: [{:row, id}]

  # A write's statements. An insert owed with its end (a post passed or unjudged on a busy
  # store) writes both in one transaction, its problem says why, and its cue comes once both
  # are written; a move's caller cues its row. A move's `decision:` is the response its row
  # keeps: a deny that went out at its deadline (`owed_end/3`).
  defp run(state, {:move, id, from, to, opts}) do
    {decision, opts} = Keyword.pop(opts, :decision)
    Table.move(state.db, id, from, to, decision, now(), opts)
    :ok
  end

  defp run(state, {:insert, post, row_end}) do
    %{account: account, stored: stored, at: at} = post

    inserted =
      Store.transaction(state.db, fn ->
        case Table.insert(state.db, state.host, account, stored, at) do
          {:new, id} when row_end != nil ->
            Table.move(state.db, id, "held", row_end, nil, now(), problem: :store_busy)
            {:new, id}

          inserted ->
            inserted
        end
      end)

    with {:new, id} <- inserted, do: cue(state, account, [id])
    :ok
  end

  defp run(state, {:reset_blocks, account, session}) do
    Table.reset_blocks(state.db, state.host, account, session, now())
    :ok
  end

  # The start's settle (Hold's Settles after a restart), and the cue of what it settled.
  defp run(state, {:start, upto}) do
    settled = Table.start(state.db, state.host, now(), upto)

    for {account, ids} <- Enum.group_by(settled, &elem(&1, 1), &elem(&1, 0)),
        do: cue(state, account, ids)

    :ok
  end

  defp cue_row(state, id) do
    case Table.rows_by_id(state.db, [id]) do
      [%{account: account}] -> cue(state, account, [id])
      _ -> :ok
    end
  end

  # A repay that met the busy store again starts a new busy window (`busy?/1`) and arms the
  # next repay. One that ran sends the next owed message itself (`Skip.owe/4`); a repay is
  # armed only when none went.
  defp repaying(state, message, work) do
    skipped = Skip.count(state).skipped
    state = Skip.owe(__MODULE__, state, message, work)

    cond do
      Skip.count(state).skipped > skipped -> met_busy(state)
      Skip.owed(state) != [] and state.repaying == nil -> repay_later(state)
      true -> state
    end
  end

  # An owed write made: the store is free again, so the next drop logs anew.
  defp repaid(state, write) do
    :ok = run(state, write)
    with {:move, id, _from, _to, _opts} <- write, do: cue_row(state, id)
    written(%{state | busy_until: nil, dropping: false}, write)
  end

  # A tool call's post whose row is now written, as `store/4` would have it: the plug, waiting
  # on `ref`, is told the hold's id, or the answer of a row a post before wrote.
  defp posted(state, ref) do
    case state.posts[ref] do
      # Its deadline came first.
      nil ->
        state

      post ->
        inserted = Table.insert(state.db, state.host, post.account, post.stored, post.at)
        Process.cancel_timer(post.timer)
        state = %{unnote(state, post) | posts: Map.delete(state.posts, ref), busy_until: nil}

        case inserted(state, post, inserted, ref) do
          {:held, id, ^ref, wait, state} ->
            send(post.pid, {ref, {:held, id, wait}})
            state

          {{:decided, body}, state} ->
            send(post.pid, {ref, {:decided, body}})
            state

          {_seen, state} ->
            send(post.pid, {ref, :release})
            state
        end
    end
  end

  # A session's count of blocks in a row: its last owed write or owed block, else the table's.
  defp blocks(state, account, session) do
    owed =
      state
      |> Skip.owed()
      |> Enum.reverse()
      |> Enum.find_value(fn
        {:owed_write, {:reset_blocks, ^account, ^session}} -> 0
        {:owed_decision, id} -> owed_blocks(state.holds[id], account, session)
        _ -> nil
      end)

    owed || Table.blocks(state.db, state.host, account, session)
  end

  defp owed_blocks(%{account: a, session: s, owed: %{blocks: n}}, a, s) when is_integer(n), do: n
  defp owed_blocks(_hold, _account, _session), do: nil

  defp hold_of(state, id) do
    case is_integer(id) && Table.rows_by_id(state.db, [id]) do
      [%{host: host, hold: hold}] when host == state.host -> hold
      _ -> :no_row
    end
  end

  # The PreToolUse output in the shape Claude Code 2.1.322 reads. It keeps a reason only beside
  # deny or ask, so an allow carries none; `updatedInput` beside allow, beside ask (its prompt
  # shows the corrected call, measured on 2.1.322, F-182), or with no decision.
  defp tool_response(:allow), do: tool_response("allow", %{})
  defp tool_response(:ask), do: tool_response("ask", %{})

  defp tool_response({:deny, reason}) when is_binary(reason) do
    with {:ok, reason} <- reason(reason),
         do: tool_response("deny", %{"permissionDecisionReason" => reason})
  end

  # A correction (F-169): the call runs with the input the app gives, and Claude Code adds the
  # context to what the agent reads next. A key out of shape refuses the whole answer.
  defp tool_response({:allow, opts}) when is_list(opts) and opts != [] do
    with {:ok, fields} <- corrections(opts, [:updated_input, :additional_context]),
         do: tool_response("allow", fields)
  end

  # An ask with a correction (F-180's new-4, F-182): the person's prompt shows the input given,
  # and the call runs with it once approved.
  defp tool_response({:ask, opts}) when is_list(opts) and opts != [] do
    with {:ok, fields} <- corrections(opts, [:updated_input, :additional_context]),
         do: tool_response("ask", fields)
  end

  # A correction with no decision (F-180): Claude Code 2.1.322 runs the call with the input
  # given and still asks its own permission rules, as for an empty body.
  defp tool_response({:pass, opts}) when is_list(opts) and opts != [] do
    with {:ok, fields} <- corrections(opts, [:updated_input, :additional_context]) do
      output = Map.put(fields, "hookEventName", "PreToolUse")
      {:decision, JSON.encode!(%{"hookSpecificOutput" => output})}
    end
  end

  defp tool_response({:deny, reason, opts}) when is_binary(reason) and is_list(opts) do
    with {:ok, reason} <- reason(reason),
         {:ok, fields} <- corrections(opts, [:additional_context]),
         do: tool_response("deny", Map.put(fields, "permissionDecisionReason", reason))
  end

  defp tool_response(_), do: :pass

  # An answer that raises while it is made is no decision (F-201): each key is checked first, so
  # this is only the last guard that the `Intake`, which every hold shares, never crashes on one.
  defp tool_answer(kind, answer) do
    case kind do
      :tool -> tool_response(answer)
      :post_tool -> post_response(answer)
      :start -> start_response(answer)
    end
  rescue
    _ -> {:refused, {:bad_answer, :not_json}}
  end

  # The PostToolUse output Claude Code 2.1.322 reads from an `http` hook (measured, F-197): an
  # `updatedToolOutput` of the tool's own response shape replaces what the model reads. A string
  # there is ignored, so it is refused here, as is a map that is not JSON. `additionalContext`
  # (F-201) is read on that call, the output unchanged.
  defp post_response({:replace, response}), do: post_response({:replace, response, []})
  defp post_response({:context, text}), do: post_output(%{}, context: text)

  defp post_response({:replace, response, opts}) when is_list(opts) do
    if is_map(response) and json?(response),
      do: post_output(%{"updatedToolOutput" => response}, opts),
      else: {:refused, {:bad_answer, :replace}}
  end

  defp post_response(_answer), do: :pass

  defp post_output(fields, opts) do
    with {:ok, more} <- corrections(opts, [:context]) do
      output = fields |> Map.merge(more) |> Map.put("hookEventName", "PostToolUse")
      {:decision, JSON.encode!(%{"hookSpecificOutput" => output})}
    end
  end

  # The SessionStart output Claude Code 2.1.322 reads from a command hook's stdout (measured,
  # F-236): `additionalContext`, which the model reads with the session's first prompt.
  defp start_response({:context, text}) do
    with {:ok, fields} <- corrections([context: text], [:context]) do
      output = Map.put(fields, "hookEventName", "SessionStart")
      {:decision, JSON.encode!(%{"hookSpecificOutput" => output})}
    end
  end

  defp start_response(_answer), do: :pass

  # A deny's reason is text Claude Code shows: valid UTF-8, or the answer is out of shape.
  defp reason(text),
    do: if(String.valid?(text), do: {:ok, text}, else: {:refused, {:bad_answer, :reason}})

  defp json?(value) do
    _ = JSON.encode!(value)
    true
  rescue
    _ -> false
  end

  defp tool_response(decision, reason) do
    output =
      Map.merge(%{"hookEventName" => "PreToolUse", "permissionDecision" => decision}, reason)

    {:decision, JSON.encode!(%{"hookSpecificOutput" => output})}
  end

  defp corrections(opts, allowed) do
    Enum.reduce_while(opts, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case correction(key, value, key in allowed) do
        {:ok, field} -> {:cont, {:ok, Map.merge(acc, field)}}
        refused -> {:halt, refused}
      end
    end)
  rescue
    # A list that is not a keyword list.
    _ in [FunctionClauseError, CaseClauseError, MatchError] -> {:refused, {:bad_answer, :opts}}
  end

  defp correction(key, _value, false), do: {:refused, {:bad_answer, key}}

  # Each value must encode as JSON, so an answer that holds a tuple, a pid or bytes that are not
  # UTF-8 is a pass whose row names its key, never a crash (F-197's new-2, F-201).
  defp correction(:updated_input, input, true) when is_map(input) do
    if json?(input),
      do: {:ok, %{"updatedInput" => input}},
      else: {:refused, {:bad_answer, :updated_input}}
  end

  # A PreToolUse's `additional_context:`, a PostToolUse's `context:` (F-201): one bound.
  defp correction(key, text, true)
       when key in [:additional_context, :context] and is_binary(text) do
    cond do
      not String.valid?(text) -> {:refused, {:bad_answer, key}}
      String.length(text) > @context_max -> {:refused, {:context_too_long, String.length(text)}}
      true -> {:ok, %{"additionalContext" => text}}
    end
  end

  defp correction(key, _value, true), do: {:refused, {:bad_answer, key}}

  # The PermissionRequest output in the shape Claude Code 2.1.322 reads (F-24).
  defp permission_response(decision) do
    with {:ok, d} <- decision(decision) do
      output = %{"hookEventName" => "PermissionRequest", "decision" => d}
      {:ok, JSON.encode!(%{"hookSpecificOutput" => output})}
    end
  rescue
    e -> {:refused, {:bad_decision, Exception.message(e)}}
  end

  # The PermissionDenied output Claude Code 2.1.322 reads: `retry` alone (F-490).
  defp denied_response(decision) when decision in [:retry, :no_retry] do
    output = %{"hookEventName" => "PermissionDenied", "retry" => decision == :retry}
    {:ok, JSON.encode!(%{"hookSpecificOutput" => output})}
  end

  defp denied_response(other), do: {:refused, {:bad_decision, other}}

  defp decision(:allow), do: {:ok, %{"behavior" => "allow"}}

  defp decision({:allow, perms}) when is_list(perms),
    do: {:ok, %{"behavior" => "allow", "updatedPermissions" => perms}}

  defp decision({:deny, message}) when is_binary(message),
    do: {:ok, %{"behavior" => "deny", "message" => message}}

  defp decision(other), do: {:refused, {:bad_decision, other}}

  # A waiter's hold has no row, so it has no cue.
  defp cue(_state, %{kind: :waiter}, _ids), do: :ok
  defp cue(state, %{account: account}, ids), do: cue(state, account, ids)

  defp cue(state, account, ids),
    do: state.notify.(%{topic: "intake:#{state.host}:#{account}", ids: ids})

  # F-123's new-3: a session's waiter coming or going, on a topic of its own, naming the session
  # ids; `Mailbox` tries a row due to the session on it, and a view reloads.
  defp waiters_cue(state, account, session),
    do: state.notify.(%{topic: "intake:#{state.host}:#{account}:waiters", ids: [session]})

  # The stale bound is twice the longer kept span by default (F-351), so a place goes stale only
  # after a reader has written nothing for longer than any row it could miss has been kept.
  defp prune_opts(opts) do
    keep = Keyword.get(opts, :prune_keep, @prune_keep)
    tool_keep = Keyword.get(opts, :tool_rows_keep, @tool_rows_keep)

    %{
      keep: keep,
      tool_keep: tool_keep,
      stale: Keyword.get(opts, :place_stale, 2 * max(keep, tool_keep)),
      every: Keyword.get(opts, :prune_every, @prune_every),
      batch: Keyword.get(opts, :prune_batch, @prune_batch),
      scan: Keyword.get(opts, :prune_scan, @prune_scan),
      # The walk's place: the last id read. Kept in this process only: a restart starts over.
      after: 0
    }
  end

  # One warning per reader each time its place goes stale; a place written again is forgotten
  # here, so it is warned of again if it goes stale again.
  defp warn_stale(state, since) do
    stale = MapSet.new(Table.stale(state.db, state.host, since))

    for reader <- MapSet.difference(stale, state.stale) do
      Logger.warning(
        "caf: intake place of reader #{inspect(reader)} on #{state.host} is stale; " <>
          "the prune no longer keeps its rows"
      )
    end

    %{state | stale: stale}
  end

  defp now, do: System.os_time(:millisecond)
  defp unique, do: System.unique_integer([:positive, :monotonic])
end
