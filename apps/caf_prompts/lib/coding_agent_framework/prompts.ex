defmodule CodingAgentFramework.Prompts do
  @moduledoc """
  One inbox of prompts (`docs/design.md`, "Prompts", B6; `model/tla/Prompt.tla`): every request
  that waits on a person, whatever asked it and however deep in the tree, read in one place and
  answered in one place.

  **No row of its own.** A prompt is its owner's row, read by one function (`list/2`), so the
  inbox never lags or disagrees with the mechanism that applies the answer:

  | kind | the owner's row | open while |
  | --- | --- | --- |
  | `permission` | `Intake`'s hold of a `PermissionRequest` (a subagent's included; `subagent` names it) | the hold is `held` |
  | `permission` | a headless delegate's `can_use_tool` request, held in its `Stream` fold (F-189's new-2) | the request is `held` |
  | `denied` | `Intake`'s hold of a `PermissionDenied`, the auto mode classifier's denial (F-490d) | the hold is `held` |
  | `permission` | the request of an agent on another host, as its node told it (F-891, `Prompts.Hosts`) | the node told no end of it, and its agent was not given up |
  | `permission` | the same row, once its answer was `stale` (the request was over) or `unknown` | never: a person hides it |
  | `denied` | a call on another host that a person allowed once, and of which nobody knows whether it ran (F-891, `Prompts.Hosts`), shown `unknown` | never: a person hides it |
  | `stop_cap` | `Intake`'s hold of a `Stop` at Claude Code's cap of blocks in a row | the hold is `held` |
  | `dialog` | `Sessions`' agent row on a startup dialog (`trust`, `imports`, a start's menu `start_menu`, F-203; a new account's onboarding screens `theme` and `security_notes`, F-499, which the operator's rule presses) | the row shows it, no press marked |
  | `dialog` | `Sessions`' running row whose screen shows a numbered menu no rule names (F-198, `Sessions.Menu`) | the row's last read of its pane found it, and no press of it was sent |
  | `ask` | `Mailbox`'s ask, from an agent to the operator | no answer row and no withdrawal |
  | `remedy` | `Watch`'s symptom state the healer left to a person (F-182) | the row is `asked` |
  | `remedy` | the same row answered `act` (F-196), shown `answering` | no row in `Acts` of that act has ended, and its state did not pass before its act (F-203) |
  | `login` | `Logins`' row of an account whose login a check refused (F-181) | no check found it logged in since |
  | `login` | another host's login, as its node told it (F-891, `Logins.Hosts`) | the node told no login there since |
  | `limit` | `Sessions`' agent row at a usage limit the healer left to a person (F-186) | its step is `prompt` |
  | `unreadable` | `Sessions`' running row whose screen still read unrecognized after a typed write's one redraw (F-503c, `Sessions.unreadable/3`), or at two looks in a row while its session waits at a dialog with no card (F-1095) | the row's `unreadable` field is this start's |
  | `limit` | the `Sessions` rows of an account's mains whose move to another account is asked, one prompt per account and limit (F-416c) | a row of its `pool` is at step `prompt` |
  | `limit` | the `Sessions` row of a main whose account reached its weekly share, asked whether it may move (F-1089, `Sessions.Share`) | the main runs on that account with no usage limit and no move under way, and its entry's step is `ask` |
  | `usage_credits` | `Sessions`' agent row on the usage limit menu, the account able to spend | its step is `credits` |
  | `limit` | `Delegates`' or `Mains`' start row refused at a usage limit (F-196) | the row is `waiting`, not answered for this reset |
  | `limit` | `Mains`' row of a resume whose own account is refused, asked whether it may run on another (F-1093, `Mains.Question`) | the row is `waiting` with that question, not answered, and no `limit` prompt of the main's own asked about a move for the same limit |
  | `restarts` | `Watch`'s `host_down` symptom: a host's processes ended for good (F-958, `HostDown.tla`) | the row is `open`: nobody started the host since |

  A later kind is one more clause of `list/2` and of `answer/5`, and the same data.

  Each prompt is `%{id, kind, status, agent, parent, project, subagent, text, options,
  tool_name, tool_input, tool_input_cut, host, rule, once, symptom, opened_at, deadline, hidden}`: `id` names its owner's key, so one state is one prompt
  (`"permission:<intake id>"`, `"permission:stream:<session>:<request id>"`, `"denied:<intake id>"`,
  `"permission:host:<row>"` and `"denied:host:<row>"` (another host's, whose name is then its
  `host`; nil for one of here),
  `"stop_cap:<intake id>"`, `"dialog:<agent>:<start>:<dialog>"`,
  `"dialog:<agent>:<at>:start_menu"`, `"dialog:<agent>:<at>:add_dir"` and
  `"dialog:<agent>:<at>:menu"` (`at` the wall-clock ms of the read that found it, on a start or
  on a running screen, so each menu of one start is its own prompt, F-206, and each directory,
  F-1097),
  `"ask:<mailbox id>"`, `"remedy:<symptom id>"`, `"login:<account>:<refused_at>"` (`refused_at`
  the wall-clock ms of the check that refused it, so an account refused again after a login
  is a new prompt, F-205), `"login:<host>:<account>:<refused_at>"` (another host's, F-891: the
  workstation's own keeps the form without a host), `"limit:<agent>:<until>"`, `"limit:account:<account>:<until>"`,
  `"limit:share:<agent>:<account>:<until>"`, `"usage_credits:<agent>:<until>"`, `"limit:start:delegate:<row>"`, `"limit:start:main:<row>"`,
  `"limit:start:main:<row>:<account>:<asked_at>"` (a resume's question, F-1093: the account it asks for),
  `"unreadable:<agent>:<at>"`, `at` the wall-clock ms it opened, and `"restarts:<host>:<at>"`, `at`
  the one end it is for, so each end is a new prompt);
  `status` is `open`, `answering` (an answer is on its way to the owner; for a remedy answered
  `act`, its act not yet ended),
  or for a dialog `cut` or `unknown` (a restart cut its press: a person clears it,
  `Sessions.clear_dialog/4`), and for another host's `stale` or `unknown`; `agent` is the agent whose session asks (nil for a session no
  agent row names; a remedy's is its symptom's target when an agent row has that name; a
  login's is nil, since an account waits, not an agent),
  `parent` and `project` its row's; `options` the labels a choice is one of,
  or for an ask its questions, each with its options; `opened_at` and `deadline` wall-clock ms,
  `deadline` nil for a kind that waits for ever (a stream's request among them: Claude Code
  waits on the stream for its answer); `hidden` nil, or `%{by, at}` for a prompt a person set
  aside (`hide/3`). An account's `limit` prompt also has `ticked`, the mains it lists, each
  ticked to move, and `agent` nil. A `usage_credits` prompt has the deadline the
  healer set, whose default is the stop, the healer's (`CodingAgentFramework.Limits`). An
  agent's `limit` prompt has the healer's too (F-441): the reset plus the margin, at which it
  goes on by itself where its screen reads as an ended turn or its process is gone (a screen
  the healer could not place stays a person's, F-441c), or none where only a person may end
  it (the menu after a press whose outcome is unknown, Claude Code's own wait, the go-ons'
  bound). An account's has the earliest of its mains': past it each main left on it goes on
  where it is, and none moves. A share prompt (`limit:share:`, options `move` and `stay`) has
  none: unanswered, the main stays (F-1089). Nor has a resume's question (`limit:start:main:`
  with an account, options `resume` and `wait`): unanswered, the main waits (F-1093). A `limit` prompt closes as `{:framework, :default}` only where the
  healer acted at its deadline. A
  start's has its row's: the reset plus the margin, at which its owner takes the default, the
  wait, and picks its account again.

  **A permission's tool** (F-345). A permission prompt's `text` is for a person to read: the tool, and
  every key of its input, as `CodingAgentFramework.Sessions.Menu.input/1` writes them (F-1049). An allow
  rests on that text. One that has not all of the input says so: an input over 65,536 bytes, one cut on
  its host, one that is not known. Its prompt takes a deny alone, as does such a `denied` prompt, and
  `refuses` has each allow with why. A host draws the text whole and as plain text, or offers no allow.

  Its `tool_name` is the held request's own and `tool_input` the request's
  input as JSON (`nil` for none), cut at `tool_input_bound:` bytes (16 KiB by default, on a
  character's boundary), `tool_input_cut` `true` when it was cut. So an app reads the tool and
  its input as fields, not out of the text. Every other kind has the three `nil`, and so
  does a closed prompt whose `opened` fact was written before F-345.

      %{kind: "permission", text: "Bash. Its whole input, hidden characters written as their codes:…",
        tool_name: "Bash", tool_input: ~s({"command":"ls -la"}), tool_input_cut: false}

  **A remedy's symptom** (F-590). A `remedy` prompt's `text` is for a person, in plain
  sentences (`CodingAgentFramework.Watch.Words`): what the symptom is, and why the healer left it
  to a person, a time as a UTC clock time. Its `symptom` is the `Watch` row's raw `kind`,
  `target`, `reason` (as `Store.text/1` stored it) and `remedy`, so a tool matches on those and
  never on the text. Every other kind's `symptom` is `nil`, and so is a closed prompt's whose
  `opened` fact was written before F-590.

      %{kind: "remedy", text: "main-a is not running. Resuming it was refused: …",
        symptom: %{kind: "absent_main", target: "main-a", remedy: "resume",
          reason: ~s(["refused",["lease",["deadline",1797078600000]]])}}

  **A denial's rule** (F-514). A `denied` prompt's `"allow"` writes the call's exact rule, so
  its `rule` is that allow's verdict before the press, `Refusals.Rule.verdict/1` of its three
  tool fields: `{:ok, text}`, the rule, or the refusal the allow would answer, such as
  `{:refused, {:no_narrow_rule, :star}}`. An app grays the allow and names the reason. Every
  other kind's `rule` is `nil`.

  **A denial only a deny can answer** (F-665, `model/tla/DenyOnly.tla`). With `refusals_db:`, a
  held denial that `Refusals.deny_only/3` finds deny-only is no prompt: no read lists it and no
  parent is told of it, since `Refusals` denies it itself. Without `refusals_db:` it is listed,
  with its refused `rule`, until `Refusals` denies it.

      %{kind: "denied", tool_name: "Bash", tool_input: ~s({"command":"rm *.log"}),
        rule: {:refused, {:no_narrow_rule, :star}}, once: :ok}

  Its `"allow_once"` (F-660) writes no rule, so its verdict is apart, as `once`:
  `Refusals.Rule.once/1`'s `:ok`, `{:refused, :classifier_only}` or `{:refused, :input_cut}`,
  then `{:refused, :pre_tool_use_not_held}` when `Intake` holds no `PreToolUse` (its
  `pre_tool_use?/2`, asked once a read while a denial is open), or `{:unknown, reason}` when it
  did not answer. Every other kind's `once` is `nil`.

  **Who an allow reaches** (F-995). A held denial's `allow_reaches` is `"agent"` for the main
  agent's call and `"subagent"` for a subagent's: it waits in its call, and the hook's answer
  tells it that it may try again. It is computed from the hold in the read that offers the
  choices, and is `nil` once the hold is decided and for every other kind. After the hold the
  call is a row of `Refusals.read/2`, whose `allow_reaches` is `"through_main"` for a
  subagent's: the main agent is asked to pass the word on.

  **A remedy answered `act`** (F-196, from F-193's new-2): the person's act is the healer's to
  take at its next check, under a claim in `Acts` whose actor is the person and whose detail's
  `symptom` is the state. With `acts_db:` the prompt stays, `answering`, until that row has
  ended (settled or interrupted), and then leaves the inbox: its outcome is the act's row, a
  fault in the fault ledger when it failed. A state the healer no longer reads before it takes
  the act (the viewer came back, the main resumed by itself) is `passed` by `Watch.pass/4` with
  no row in `Acts`, and the prompt leaves then, its outcome "passed before its act" (F-203).

  **One answer.** `answer/5` checks the prompt read now (still open, the choice one it offers)
  and hands the choice to its owner, whose own guard is the claim that lets one answer in
  (`Prompt.tla`'s `Answer` and `AnswerNow`): a hold moves only from `held` (an `Intake` row's,
  or a `Stream` request's, marked `answering` before its line is written), an ask's answer row
  and its withdrawal share one unique key, a dialog's press is marked before it goes. A late or
  second answer is refused `{:refused, :settled}`, whichever of the two checks finds it. Each
  answer the checks let through is one row in `Acts` (`answering/4`), claimed before the owner
  takes it and settled by the owner's answer, so who answered, and when, is read from the
  ledger (F-194).

  **Each open a fact** (F-202). The first read that lists a prompt records its open in `Acts`
  (`Acts.record/7`, actor `prompts:<host>`, act `opened`, keyed `opened:<host>:<prompt id>`),
  its `detail` the prompt's id, kind, agent, `opened_at`, and (F-254) its parent, project,
  subagent, text and options. A dialog, login or limit prompt never answered still counts, with
  its open time. The read before an answer records it too, so every prompt answered here has one.

  **Closed prompts** (F-254, `answered/3`). A prompt that left the inbox has no owner's row that
  still shows it, so it is read from the ledger alone: its `opened` fact (what was asked), its
  `answer` row (who chose what, and when) and its `closed` fact (who closed it, F-270). No copy
  is kept; open prompts keep no row of their own.

  **Each close a fact** (F-270, from F-254's new-1). The read that finds a prompt it listed
  before no longer open records its close in `Acts` (`Acts.record/7`, actor `prompts:<host>`,
  act `closed`, keyed `closed:<host>:<prompt id>`, target as its `opened` fact), its `detail`
  the prompt's id, kind and `by`, who closed it, read from its owner's row in that read.
  `answered/3` reads it as the closed prompt's `by` and `at`. A close no read saw (the inbox
  was down) is recorded by the first `answered/3` page that holds it, `late`, with no time.

  **An answer settles before its close** (F-295, `model/tla/Inbox.tla`). An owner may take an
  answer and cue before `answer/5` settles the answer's row in `Acts` (the `Mailbox` since
  F-289). A prompt the last read listed that has left its owner while its answer's row is open
  (claimed or acted) is still listed, `answering`, so a read on the owner's cue never finds it
  only gone; and a close whose answer row is open writes no `closed` fact, so no closer is
  guessed. Once the row settles, `answer/5` has the inbox read again, naming the prompt, which
  lets it go and writes its fact with the answer's actor, and cues `prompts` with its id itself.

  **A dead caller, and a restart** (F-297). If `answer/5`'s caller ends between the hand and the
  settle, its row stays claimed, and the prompt `answering`, until the next start closes the
  row interrupted. A prompt gone from its owner whose last answer row is interrupted is closed
  by that row's actor with its outcome unknown: `answered/3` shows it `unknown`, `reason`
  `"interrupted"`, and its `closed` fact names the actor with `outcome: "unknown"`, never a
  guess. The inbox's first read after its start knows again, by one query on `Acts`, each
  prompt of its host whose answer row is open, or taken or interrupted with no `closed` fact:
  one whose row is open is listed `answering` again, and the others' facts are written then,
  `late`. So every prompt closed through an answer gets its fact from the inbox's own reads.

  Every place a prompt closes, and its `by`, never nil:

  | kind | it closes when | `by` |
  | --- | --- | --- |
  | any | an answer through `answer/5` is taken, or handed on with its outcome unknown, or its caller ended before the settle (F-297) | the answer's `who` (the answer row's actor) |
  | `permission`, `denied`, `stop_cap` | `Intake` decides the hold otherwise: the app's callback, a pause, the cap | the hold's `actor` (`app`, `pause`, `capped`, a name) |
  | `permission`, `denied`, `stop_cap` | the hold's deadline passes | `{:framework, :expired}` |
  | `permission`, `denied`, `stop_cap` | the hold passes with no actor, or its decision's write is unknown | `{:framework, :passed}`, `{:framework, :unknown}` |
  | `permission` (a hook's or a stream's) | Claude Code stops waiting on it (its hook's connection closed, or its request left the fold): answered on its screen, or its session ended | `{:framework, :withdrawn}`, `{:framework, :ended}` once its agent row ended or stopped |
  | `dialog` | a startup dialog the app's callback or the config pressed | that press's act's actor in `Acts` |
  | `dialog` | the screen no longer shows it with no press of ours (answered on the pane), or its start stopped | `{:framework, :withdrawn}`, `{:framework, :ended}` |
  | `ask` | only by `answer/5` (an answer or a withdrawal) | the answer's `who`; one answered before F-194 has no answer row, and reads `{:framework, :passed}` |
  | `remedy` | the `Watch`'s row answered elsewhere (a healer copying a person's answer, F-183), or its state passed | the row's `answered_by`; `{:framework, :passed}` |
  | `login` | a check before a start or a resume finds the account logged in | `{:framework, :logged_in}` |
  | `unreadable` | `Sessions`' look reads the screen recognized, or finds that the session of one a look opened no longer waits (F-1095) | `{:framework, :passed}` |
  | `restarts` | the host runs again, however it was started, is at another end, or has no node any more | `{:framework, :passed}` |
  | start's `limit` | its deadline passes: its owner takes the wait | `{:framework, :default}`, else `{:framework, :passed}` |
  | `usage_credits` | its deadline passes: the healer takes the stop | `{:framework, :default}` |
  | `limit` (an agent's or an account's) | the limit leaves its row (a reset, a turn after it), or its deadline moves it or goes on (F-441) | `{:framework, :default}` past its deadline, else `{:framework, :passed}` |
  | any with an agent | its agent row ended or stopped first | `{:framework, :ended}` |
  | `dialog` (a startup dialog or a menu) | its agent row ended or stopped, though the row keeps the menu or dialog it last read (F-503b) | `{:framework, :ended}` |

  `{:framework, why}` names the framework's own close: `:expired` (a deadline passed, no
  default), `:default` (a deadline passed and its owner took its kind's default), `:ended`,
  `:withdrawn` (Claude Code or its screen no longer waits on it, no answer of ours), `:passed`
  (its owner's row moved on by its own rule), `:unknown` and `:logged_in`. It is read from the
  owner's row when the inbox sees the close, so for a `late` one it is the row as it is then.

  **A hidden mark** (F-254, `hide/3`, `unhide/3`). A person sets a prompt aside: it stays open
  and answerable, its owner and its answer path unchanged, and `read/3` shows `hidden: %{by,
  at}`. The mark is a fact in `Acts` (act `hide` or `unhide`, actor the person, target the
  prompt's id), the latest one wins, and nothing that answers a prompt reads it. A closed
  prompt's marks are ignored: they are read only for the prompts open now.

  **The parent told once.** When a delegate's prompt opens, its parent gets one notice through
  `Mailbox` (`Mailbox.notify/4`, kind `prompt`, from the delegate): ``From <delegate> (prompt):
  waiting on <kind>: <text> (prompt <id>)``, stored under the prompt's id, so a read after a
  restart finds it stored and the parent reads it once (`Prompt.tla`'s `ParentToldOnce`). A
  builder waiting on a dialog is so never read as idle with no word. A `denied` prompt's notice
  offers its parent only `deny`, since an allow is the operator's (F-567, `BlockedCall.tla`'s
  `Offered`): its last line reads "deny (an allow is the operator's)".

  **Cues.** It reads again on each cue of its owners (`reads/0`), one read for every cue queued
  before it (F-316, as `Inbox.tla`'s one `dirty` flag), and after a read that opened,
  moved or closed a prompt it calls `notify` with `%{topic: "prompts", ids: ids}`, the ids of
  those prompts: the inbox's one topic. An answer's own cue, once its row settled, is called
  from `answer/5`'s caller (F-295). The embedding app's tree starts one per instance.
  """

  use GenServer

  alias CodingAgentFramework.Store.{Queued, Skip}
  alias CodingAgentFramework.{Acts, Delegates, Intake, Logins, Mailbox, Mains, Refusals}
  alias CodingAgentFramework.Mains.Question
  alias CodingAgentFramework.Prompts.Hosts
  alias CodingAgentFramework.Refusals.Rule
  alias CodingAgentFramework.{Sessions, Stream}
  alias CodingAgentFramework.{Store, Usage, Watch}
  alias CodingAgentFramework.Watch.Words
  alias CodingAgentFramework.Sessions.{Agents, Dialog, Limit, Menu, Share}

  require Logger

  @timeout 5_000
  # F-828: one clock for every step of an answer before its press (`Menu.tla`'s Gone): the read,
  # the claim, and a lost claim's read-back. The press's own wait comes after it.
  @take 15_000
  # The claim's deadline lies this far inside the clock, which leaves the read-back its time;
  # `@reply` of it is the claim's answer's way back. Options `take:` and `claim_margin:` set them
  # per instance, for a test that loses a claim's answer without waiting the whole clock.
  @claim_margin 2_000
  @reply 500
  # An answer row's `until` lies past the press's wait by `Sessions`' own slack over the press
  # bound (its `press_wait/1`) and this much more.
  @press_slack 6_000
  # The sweep holds this process at most this long (its settles' timeouts together) and settles
  # at most `@sweep_rows` rows a turn; the rest wait for its timer.
  @sweep_budget 1_000
  @sweep_rows 20
  # How soon a sweep whose settle did not answer goes on.
  @sweep_again 5_000
  # The most characters of the classifier's reason a denial's text carries.
  @reason 4_000
  # Why a held call takes no allow (F-1049).
  @not_whole "The card has not all of the call's input."
  # The most bytes of a tool call's input, as JSON, a permission prompt's `tool_input` carries
  # (F-345), so a prompt and its `opened` fact stay small.
  @tool_input_bound 16_384
  # What most prompts have none of: the call that asks, and another host that it is on.
  @no_tool %{tool_name: nil, tool_input: nil, tool_input_cut: nil, host: nil}

  @kinds ~w(permission denied stop_cap dialog ask remedy login limit usage_credits unreadable
            restarts)
  # An unreadable screen's ways out (F-503c).
  @ways ~w(redraw interrupt end)

  @typedoc "A prompt, as the module doc says."
  @type prompt :: %{
          optional(:refuses) => %{String.t() => String.t()},
          id: String.t(),
          kind: String.t(),
          status: String.t(),
          agent: String.t() | nil,
          parent: String.t() | nil,
          project: String.t() | nil,
          subagent: String.t() | nil,
          text: String.t(),
          options: list,
          tool_name: String.t() | nil,
          tool_input: String.t() | nil,
          tool_input_cut: boolean | nil,
          host: String.t() | nil,
          rule: Rule.verdict() | nil,
          once:
            :ok
            | {:refused, :classifier_only | :input_cut | :pre_tool_use_not_held}
            | {:unknown, term}
            | nil,
          allow_reaches: String.t() | nil,
          symptom: symptom | nil,
          opened_at: integer | nil,
          deadline: integer | nil,
          hidden: %{by: String.t(), at: integer} | nil
        }

  @typedoc "A remedy prompt's raw symptom, as the `Watch` row keeps it (F-590)."
  @type symptom :: %{
          kind: String.t(),
          target: String.t(),
          reason: String.t() | nil,
          remedy: String.t() | nil
        }

  @typedoc "A closed prompt, as `answered/3` says."
  @type closed :: %{
          id: String.t(),
          kind: String.t(),
          status: String.t(),
          agent: String.t() | nil,
          parent: String.t() | nil,
          project: String.t() | nil,
          subagent: String.t() | nil,
          text: String.t() | nil,
          options: list | nil,
          tool_name: String.t() | nil,
          tool_input: String.t() | nil,
          tool_input_cut: boolean | nil,
          host: String.t() | nil,
          symptom: symptom | nil,
          opened_at: integer | nil,
          choice: term,
          by: String.t() | {:framework, atom},
          at: integer | nil,
          reason: term,
          grant: String.t() | nil,
          grant_why: String.t() | nil
        }

  # The most closed prompts one page of `answered/3` holds, and its default.
  @page 200
  @default_page 50

  @doc """
  Starts the inbox of one host. Options: `host:`, `intake:` (the host's `Intake`) and
  `intake_db:` (its file), `sessions:` (the `Sessions`) and `sessions_db:` (its file), `mailbox:`
  and `mailbox_db:` (its file, where the asks are read, F-541), `watch:` (the `Watch`) and `watch_db:` (its file), `acts:` (where each answer is a row,
  `answering/4`), and optionally `logins:` (the instance's
  `Logins`) with `logins_db:` (its file), `stream:` (the host's `Stream`) with `stream_db:` (its
  file), `delegates:` and `delegates_db:`, `mains:` and `mains_db:` (the starts that wait at a
  usage limit, F-196), `refusals:` (the host's `Refusals`, which decides a held denial, F-490d)
  with `read_back:` (the ms an allow of a `denied` prompt waits for its read-back, `Refusals`'
  default when absent, F-500) and `refusals_db:` (its file: with it, a held denial that can
  only be denied is never listed, since `Refusals` settles it, F-665), `acts_db:` (`acts:`'s
  file, where a remedy answered `act` is read), `hosts_db:` (the file with what other hosts' agents ask,
  `Prompts.Hosts`) with `host_order:` (a function of a host and of what `Link.write/2` takes, which stores an
  answer's order for that host), `restart:` (a function of a host, its end's `at` and
  who answers, which starts that host again; without it no `restarts` prompt is listed, F-958),
  `notify:` (a function of one cue), `clock:` (wall-clock ms, the instance's, as `Limits`' is, for
  a deadline), `press:` (the press bound a dialog's press waits, as `Sessions`' `Inlet` answers
  it; without it a dialog's answer is refused `{:bad, :press}`, F-828), `again_after:`
  (ms after a read whose facts did not all go in until it reads again, default 5 000, F-860),
  `take:` and `claim_margin:` (an answer's clock and its claim's margin, 15 000 and 2 000 by
  default; see `answer/5`), `tool_input_bound:` (the most bytes of a permission's input its
  `tool_input` carries, #{@tool_input_bound} by default, F-345) and `name:` (for the embedding
  app's tree; the library looks up no name).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  The topics of the cues it writes, each as its whole shape (`CodingAgentFramework.Cues`):
  `prompts`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(prompts)

  @doc "What it reads, for `Cues`: its owners' topics, each cue a read of every prompt."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads,
    do: %{
      topics: ~w(intake sessions mailbox watch logins stream delegates mains acts host_prompts
                 host_agents),
      cue: &cue/2
    }

  @doc "The kinds it reads."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "Hands it an owner's cue: the prompts are read again. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(prompts, _cue), do: GenServer.cast(prompts, :read)

  @doc """
  The prompts open now, oldest first, within `filter`: `agent:` (that agent's), `subtree:` (that
  agent's and every agent's under it), `kind:` (one of `kinds/0`), `hidden:` (`false` leaves out
  the prompts a person set aside, `true` keeps only those). Answers `{:ok, prompts}`,
  `{:refused, {:bad, :filter}}`, or `{:unknown, reason}` when an owner did not answer.

      Prompts.read(prompts, subtree: "app-main", kind: "permission", hidden: false)
      #=> {:ok, [%{id: "permission:41", kind: "permission", agent: "app-unit", hidden: nil, …}]}
  """
  @spec read(GenServer.server(), keyword, keyword) ::
          {:ok, [prompt]} | {:refused, term} | {:unknown, term}
  def read(prompts, filter \\ [], opts \\ []) do
    with :ok <- check_filter(filter), do: call(prompts, {:read, filter}, opts)
  end

  @doc """
  The prompts that closed, newest open first, one page of at most `limit:` (1 to #{@page},
  #{@default_page} by default), the next older page from `before:` (the last page's `next`),
  and only agent `agent:`'s when it is given (F-270): the prompts whose `agent` is that name,
  as `read/3`'s `agent:` reads open ones. That is the agent whose wait it is: the asker of an
  ask, a permission or a dialog, the agent a start waits to start as, and the agent a remedy is
  about. It is the agent an `opened` fact is keyed by, so the filter is a term of the ledger's
  query, on its index, and the page is bounded as without it.
  It is a separate read from `read/3`, not a filter on it, since a closed prompt has no owner's
  row: it is read from the ledger, its `opened` fact, its `answer` row and its `closed` fact in
  `Acts`.

  Each is `%{id, kind, status, agent, parent, project, subagent, text, options, tool_name,
  tool_input, tool_input_cut, opened_at, choice, by, at, reason}` (the three `tool_` fields as
  its `opened` fact holds them, each `nil` for a fact written before F-345): `status` is

  - `answered`: its answer through `answer/5` was taken; `choice` as given (JSON's terms: an
    ask's answers one per question, a deny with its message `["deny", message]`), `by` who
    answered (a person, the app, or an agent's parent by its name), `at` when (ms);
  - `withdrawn`: an ask withdrawn through `answer/5`; `reason` the reason the agent read;
  - `unknown`: an answer was handed on and its owner did not say whether it took it; `reason`
    the owner's answer, or `"interrupted"` when its caller ended before the settle and the next
    start interrupted its row (F-297);
  - `answering`: it left its owner while its answer's row is not yet settled, seen here only
    for one no read of the inbox listed (answered between two reads), since `read/3` lists one
    it knows `answering`, past a restart too (F-295, F-297); `choice`, `by` and `at` as its
    answer's row has them, and no `closed` fact is written for it;
  - `closed`: it left with no answer through the inbox: `choice` is nil, and `by` names who
    closed it, never nil (the module doc's "Each close a fact"): the actor its owner recorded
    (`app` for the app's callback, a name), or `{:framework, why}` for a close of the
    framework's, `why` one of `:expired`, `:default`, `:ended`, `:withdrawn`, `:passed`,
    `:unknown` and `:logged_in`. `at` is when the inbox saw it close, nil for a close found
    only by this read.

  A `denied` prompt answered `allow_once` also carries `grant`, how its one run ended (F-691,
  `model/tla/AllowOnce.tla`): `"open"` while the grant may still run, `"ran"` once the call ran
  on it, `"expired_unused"` once it ended unspent (no repeat in its window, or its message never
  delivered), or `"unknown"` when nobody can tell whether it ran: an answer under it may not have
  been read, or `Intake` lost it (F-1020). Every other closed prompt's `grant` is nil.
  `grant_why` is `"not_delivered"` beside an `"expired_unused"` whose message was taken back before
  the agent read it (F-1060): the agent did not leave the allow unused. It is `"session_ended"` when
  the agent's session ended or was replaced first, and `"mailbox_silent"` when `Mailbox` gave no
  answer up to the grant's deadline (F-1078). Else it is nil. A grant given again
  (`Refusals.allow_action/5`'s `once: true`) changes neither: they are the first one's.

  It pages by when each prompt opened, since that is a fact for every prompt. Answers `{:ok,
  %{prompts: closed, next: cursor}}`, `next` nil for a page shorter than its limit (the last);
  `{:refused, {:bad, key}}` for a key it does not take or a value it does not (`limit:` out of
  range, say), `{:refused, {:bad, :filter}}` for a filter that is not a keyword list,
  `{:refused, :no_ledger}` for an inbox started with no `acts_db:`, or `{:unknown, reason}`.

      Prompts.answered(prompts, agent: "app-unit", limit: 20)
      #=> {:ok, %{prompts: [%{id: "ask:12", status: "answered", by: "sam", …}], next: 431}}
      Prompts.answered(prompts, kind: "ask")
      #=> {:refused, {:bad, :kind}}
  """
  @spec answered(GenServer.server(), keyword, keyword) ::
          {:ok, %{prompts: [closed], next: integer | nil}} | {:refused, term} | {:unknown, term}
  def answered(prompts, filter \\ [], opts \\ []) do
    with true <- Keyword.keyword?(filter) or {:refused, {:bad, :filter}},
         :ok <- page_filter(filter) do
      page = {Keyword.get(filter, :limit, @default_page), filter[:before], filter[:agent]}
      call(prompts, {:answered, page}, opts)
    end
  end

  # Each key named, so a caller reads which one it got wrong.
  defp page_filter(filter) do
    Enum.find_value(filter, :ok, fn
      {:limit, n} when is_integer(n) and n in 1..@page -> nil
      {:before, id} when is_integer(id) -> nil
      {:agent, name} when is_binary(name) and name != "" -> nil
      {key, _} -> {:refused, {:bad, key}}
    end)
  end

  @doc """
  Sets open prompt `id` aside for `who`, a person: it stays open and answerable, and `read/3`
  shows it `hidden: %{by: who, at: ms}`. The mark is a fact in `Acts` (act `hide`), and nothing
  that answers a prompt reads it. Answers `{:ok, %{by, at}}`; `{:refused, {:hidden, mark}}`
  when it is hidden already; `{:refused, :settled}` or `{:refused, :no_prompt}` for one not
  open, as `answer/5`; `{:refused, {:bad, :who}}`; `{:refused, :no_ledger}`.

      Prompts.hide(prompts, "ask:12", "sam")
      #=> {:ok, %{by: "sam", at: 1_764_000_000_000}}
  """
  @spec hide(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def hide(prompts, id, who, opts \\ []), do: mark(prompts, id, who, :hide, opts)

  @doc """
  Brings hidden prompt `id` back, for `who`: a fact in `Acts` (act `unhide`), after which
  `read/3` shows it `hidden: nil`. Answers `{:ok, nil}`; `{:refused, :not_hidden}`; or as
  `hide/3`.

      Prompts.unhide(prompts, "ask:12", "sam")
      #=> {:ok, nil}
  """
  @spec unhide(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, nil} | {:refused, term} | {:unknown, term}
  def unhide(prompts, id, who, opts \\ []), do: mark(prompts, id, who, :unhide, opts)

  defp mark(prompts, id, who, act, opts) do
    if is_binary(who) and String.trim(who) != "" and is_binary(id),
      do: call(prompts, {:mark, id, who, act}, opts),
      else: {:refused, {:bad, :who}}
  end

  @doc """
  Answers prompt `id` with `choice`, as `who` (a person's name, or the app's), once:

  - `permission`: `"allow"`, `"deny"`, or `{"deny", message}` (the agent reads the message). An allow of
    a `permission` or a `denied` prompt whose text has not all of the input is refused `{:withheld, why}`
    (F-1049), and one whose input is not known `:input_not_known`;
  - `denied` (F-490d, `Refusals.decide_held/6`): `"allow"` (the call's exact rule is written and
    read back, then the agent is told it may retry; `Refusals`' refusals are its own, such as
    `:shared_directory`), `"allow_once"` (F-660: no rule; the agent may retry, and that one
    call runs; `{:ok, :allowed_once}`, or `Refusals.decide_held/6`'s refusal) or `"deny"` and
    `{"deny", message}` (no retry, and the agent reads the message). Its text adds the classifier's reason, and that `"allow"`'s rule is kept until removed. Without `refusals:` it is refused
    `:no_refusals`. A call whose rule is in force answers `"allow"` with nothing written
    (F-588): `{:ok, %{rule_id, rule, already: true}}` and a retry, or `{:refused,
    :classifier_holds}` when the call was denied under its rule, which leaves `"deny"`. Each
    answer settles the prompt (F-500): `{:ok, %{rule_id, rule}}` allowed,
    `{:ok, :denied}` denied, a refusal with its reason, or `{:unknown, reason}` with the hold
    answered no retry, as `{:unknown, :no_read_back}` when the session never read the rule
    back by `read_back:`. `answered/3` then shows it `answered` or `unknown` with that reason;
    it is never left open with its decision taken;
  - `stop_cap`: `"go_on"` (the cap's last block Claude Code honors) or `"end"` (the turn ends);
  - `dialog`: one of its options' labels; for a menu (`…:menu`), also `"esc"`, which presses
    Escape (`Sessions.answer_menu/5`: the marker moved to the label and read back on it before
    Enter). A menu has no default and no deadline: only a person's answer presses it, and its
    prompt leaves once a read of the pane no longer finds it, whoever answered. A menu prompt
    `unknown` is answered again when its press never sent Enter and the pane shows that menu
    with the marker on its first option (F-681); else refused `{:status, "unknown"}`, or
    `Sessions`' `{:shown, screen}` or `{:moved, label}`. A menu that does not show all of its
    call's text takes only its No and `esc` (F-1014): its prompt's `refuses` has each other
    label with why, and such an answer is refused `{:withheld, why}`. A host draws the text of a
    dialog whole and as plain text, or offers no Yes: that may rest on the text alone;
  - `ask`: one answer per question, as `Mailbox.answer/4` takes them, or `{:withdraw, reason}`
    (a person dismissed it, `Mailbox.withdraw/4`: one more settle);
  - `remedy`: `"approve"` (its kind's remedy back on the allow-list, the operator's widening)
    or `"leave"` (`Watch.answer/5`); for a state asked for its bound, `"act"` (the remedy once,
    which its healer takes at its next check under `who`'s claim, F-189's new-7) or `"leave"`;
  - `login`: `"check"`, once a person logged the account in (`bin/caf-login`): its login is
    checked again now (`Logins.recheck/3`), and the prompt closes when it is logged in. Its
    id, `login:<account>:<refused_at>`, names the refusal: an account refused again after a
    login is a new prompt with a new id, and the old id answers `{:refused, :settled}`.
    Another host's login is refused `{:on_host, host}` (F-891): the instance cannot run that
    host's check, and the prompt closes when the host tells the account logged in;
  - a start's `limit` (`limit:start:…`): `"wait"` (its default: the row waits for its reset,
    and the prompt leaves) or `"leave"` (the row refused `left`, its parent told),
    `Delegates.answer_wait/4` or `Mains.answer_wait/4`;
  - a resume's question (`limit:start:main:<row>:<account>:<asked_at>`, F-1093): `"resume"`, a yes
    for the account the id names, refused `{:no_room, account, reason}` while that account has
    no room, the prompt then open with the reason; or `"wait"`, not asked again for that refusal;
  - `limit`: `"go_on"` (the healer reads the screen again and the go-ons in a row start again)
    or `"leave"` (nothing more acts on that limit), and `"move"` where it offers one (a main's
    limit far from its reset, F-191: the healer moves it to the account the prompt names, the
    person's act); `usage_credits`: one of its options' labels,
    the menu's stop or its usage credits (`Sessions.answer_limit/6`).
  - the account's `limit` prompt (`limit:account:<account>:<until>`, F-416c): a list of the mains
    to move, some of its `ticked`, each once, or `"wait"` (none). Each main it lists takes its
    own answer through `Sessions.answer_limit/6`: a ticked one `"move"`, the others `"go_on"`.
    Answers `{:ok, %{moving: names, answers: %{name => answer}}}`.

  - `restarts` (F-958): `"start"`, which starts the host's processes with a new budget, by the act of
    `CodingAgentFramework.start_host_link/3`: `{:ok, :running}`. It starts only the end that the
    prompt is for: a host that runs, is starting, or ended again since is refused with that state,
    `:running`, `:starting` or `{:ended, last, at}`. So is one that could not start.

  The prompt is read now and must be `open`, and the choice one it offers; the owner then takes
  it (`Intake.answer/4` with `by: who`, `Sessions.answer_dialog/5` with `by: who`,
  `Mailbox.answer/4` or `Mailbox.withdraw/4`), in the caller's process. Answers the owner's
  `{:ok, value}`; `{:refused, :settled}` for a prompt answered, withdrawn, expired or gone since
  it opened, or answered on the pane first; `{:refused, :no_prompt}` for an id no owner has;
  `{:refused, {:bad, :choice}}` or `{:refused, {:bad, :who}}`; `{:refused, {:status, status}}`
  for a dialog's press a restart cut; `{:refused, :press_again}` for a denial whose last press is
  not settled yet, so an app tells the person to press again in a moment (F-1020); or the
  owner's other answers. Option `:timeout` (ms) for
  the read; the owner's call has its own bound.

  Every step before the owner takes it lies inside one clock of 15 000 ms (F-828, `Menu.tla`):
  a read that times out is `{:refused, {:not_taken, :read}}`; a claim `Acts` reads late writes
  nothing (`{:refused, :caller_gone}`), and a claim whose answer was lost is read back, then
  `{:refused, {:not_taken, :claim}}`, or `{:unknown, {:not_taken, {:claim, reason}}}` when the
  read-back was lost too. A dialog's press carries the clock's end, past which `Sessions`
  presses nothing. Each answer that does not end `{:ok, _}` is one log line naming its step.

      Prompts.answer(prompts, "permission:41", "allow", "person")
      #=> {:ok, :sent}
      Prompts.answer(prompts, "permission:41", "deny", "person")
      #=> {:refused, :settled}
  """
  @spec answer(GenServer.server(), String.t(), term, String.t(), keyword) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def answer(prompts, id, choice, who, opts \\ []) do
    began = System.monotonic_time(:millisecond)

    with {:ok, _} <- at(:read, who?(who)),
         {:ok, prompt, owners, notify} <- at(:read, read_prompt(prompts, id, opts)),
         {:ok, _} <- at(:read, answerable?(prompt) or refused_status(prompt.status)),
         {:ok, act} <- at(:read, choose(prompt, choice, who)),
         by = owners.clock.() + owners.take - (System.monotonic_time(:millisecond) - began),
         {:ok, row} <- claim_answer(prompts, owners, prompt, choice, who, by) do
      answer = hand(owners, prompt, act, who, press_opts(owners, by))
      Acts.answered(owners.acts, row, answer)
      settled(prompts, notify, prompt, answer)
      not_sent(id, :press, answer)
    else
      {:stop, step, answer} -> not_sent(id, step, answer)
    end
  end

  defp who?(who), do: (is_binary(who) and String.trim(who) != "") or {:refused, {:bad, :who}}

  # Each step's answer, or the step it stopped at with its answer, for the log line.
  defp at(_step, true), do: {:ok, true}
  defp at(_step, ok) when elem(ok, 0) == :ok, do: ok
  defp at(step, answer), do: {:stop, step, answer}

  # F-828: every answer that does not end sent is one line naming its prompt, the step it
  # stopped at and why, so a person's press that never reached the screen is found.
  defp not_sent(_id, _step, {:ok, _} = answer), do: answer

  defp not_sent(id, step, answer) do
    Logger.info("answer to #{id} not sent at #{step}: #{inspect(answer)}")
    answer
  end

  # Step 1. A read that timed out changed nothing of the answer, so the person may answer again
  # at once (`Menu.tla`'s ReadGone).
  defp read_prompt(prompts, id, opts) do
    case call(prompts, {:get, id}, opts) do
      {:unknown, {:timeout, _}} -> {:refused, {:not_taken, :read}}
      other -> other
    end
  end

  # Step 2 (`Menu.tla`'s ActsClaim, ClaimLost, ActsRead and ReadBackLost). The claim's state is
  # this try's own, so a claim whose answer was lost is read back by it. `Acts` refuses a claim
  # read past `by - @claim_margin`, which leaves the margin for the read-back inside the clock.
  # A dialog's row names `until`, its caller's last moment, which `sweep/1` settles it after.
  defp claim_answer(prompts, owners, prompt, choice, who, by) do
    clock = owners.clock
    token = "answer:" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    until = until(owners, prompt, by)
    claim_by = by - owners.claim_margin
    if until, do: GenServer.cast(prompts, {:until, until})
    call = [caller_deadline: claim_by, timeout: max(claim_by - clock.(), 0) + @reply]

    case answering(owners.acts, prompt, choice, who, state: token, until: until, call: call) do
      {:ok, row} -> {:ok, row}
      {:refused, _} = refused -> {:stop, :claim, refused}
      {:unknown, lost} -> read_back(owners, prompt.agent || prompt.id, token, by, lost)
    end
  end

  defp until(%{press: press}, %{kind: "dialog"}, by) when is_integer(press),
    do: by + press + @press_slack

  defp until(_owners, _prompt, _by), do: nil

  defp read_back(owners, target, token, by, lost) do
    left = fn -> [timeout: max(by - owners.clock.(), 1)] end

    case Acts.rows(owners.acts, [target: target, state: token], left.()) do
      {:ok, []} ->
        {:stop, :claim, {:refused, {:not_taken, :claim}}}

      {:ok, [row]} ->
        case Acts.settle(
               owners.acts,
               row.id,
               :failed,
               [reason: :caller_gone, free: true],
               left.()
             ) do
          {:ok, _} -> {:stop, :claim, {:refused, {:not_taken, :claim}}}
          _lost -> {:stop, :claim, {:unknown, {:not_taken, {:claim, lost}}}}
        end

      _lost ->
        {:stop, :claim, {:unknown, {:not_taken, {:claim, lost}}}}
    end
  end

  # Step 3: a press carries the clock's end, past which `Sessions` presses nothing.
  defp press_opts(owners, by),
    do: [press: owners[:press], caller_deadline: by, timeout: max(by - owners.clock.(), 1)]

  # F-295 (`Inbox.tla`'s CueSettled): the owner cues as it takes the answer, before its row in
  # `Acts` settles, and the read on that cue lists the prompt `answering`. Once the row has
  # settled, the inbox reads again, which writes its `closed` fact, and the prompt's cue goes
  # from here, so no restart of the inbox loses it; that read leaves it out of its own cue. The
  # read names the prompt (F-297), so one answered between two reads, which no read listed, has
  # its fact too. A refused answer moved nothing of its own, but the prompt may have left its
  # owner otherwise while its row was open: that read cues it as it would any move.
  defp settled(prompts, _notify, _prompt, {:refused, _}), do: GenServer.cast(prompts, :read)

  defp settled(prompts, notify, prompt, _answer) do
    GenServer.cast(prompts, {:settled, prompt})
    notify.(%{topic: "prompts", ids: [prompt.id]})
  end

  @doc """
  The answer's row in `Acts` (F-194, from F-179's new-4), claimed before the owner takes the
  answer and settled by the owner's answer (`Acts.answered/4`): actor `who`, target the prompt's
  agent (its id when it has none, a login's), act `answer`, and in its `detail` the prompt's
  `prompt` id, `kind`, `choice` as given, `opened_at` and `subagent`. Its `claimed_at` is when
  it was answered, so the time to answer is read from the row, never guessed. Each answer is an
  act of its own: one the owner refused leaves the prompt open for the next. Options (F-828):
  `state:`, the try's own state, by which a caller reads back a claim whose answer it lost (none
  by default); `until:`, written in the detail, the caller's last moment, after which an answer
  still claimed is settled `unknown` (`Menu.tla`'s Sweep); `call:`, `Acts.claim/6`'s call
  options (`caller_deadline:`, `timeout:`).

      Prompts.answering(acts, %{id: "permission:41", kind: "permission", agent: "app-unit",
        opened_at: 1_000, subagent: nil}, "allow", "sam")
      #=> {:ok, 12}
  """
  @spec answering(GenServer.server(), prompt, term, String.t(), keyword) ::
          {:ok, Acts.id()} | {:refused, term} | {:unknown, term}
  def answering(acts, prompt, choice, who, opts \\ []) do
    detail = %{
      prompt: prompt.id,
      kind: prompt.kind,
      choice: choice,
      opened_at: prompt.opened_at,
      subagent: prompt.subagent
    }

    detail = if opts[:until], do: Map.put(detail, :until, opts[:until]), else: detail
    call = Keyword.get(opts, :call, [])

    Acts.claim(
      acts,
      who,
      prompt.agent || prompt.id,
      opts[:state],
      :answer,
      [detail: detail] ++ call
    )
  end

  @doc """
  Answers the startup dialog `kind` (`"trust"`, `"imports"`, `"add_dir"`) agent `agent` shows, by its option
  `label`, as `who`: `answer/5` of that dialog's prompt, for a caller that names the agent and
  the dialog rather than the prompt (the operator's `answer_startup`). Answers as `answer/5`;
  `{:refused, :settled}` when the agent's row shows no such dialog but did once (its start went
  on, or it was answered), `{:refused, :no_prompt}` for an agent with no row.

      Prompts.answer_startup(prompts, "app-main", "trust", "Yes, I trust this folder", "operator")
      #=> {:ok, :sent}
  """
  @spec answer_startup(
          GenServer.server(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          keyword
        ) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def answer_startup(prompts, agent, kind, label, who, opts \\ []) do
    with {:ok, shown} <- read(prompts, [agent: agent, kind: "dialog"], opts) do
      case Enum.find(shown, &String.ends_with?(&1.id, ":" <> to_string(kind))) do
        %{id: id} -> answer(prompts, id, label, who, opts)
        nil -> answer(prompts, "dialog:#{agent}::#{kind}", label, who, opts)
      end
    end
  end

  # A menu whose answer settled unknown goes to `Sessions`, which answers it again only when
  # its press never sent Enter and the pane shows that menu unmoved (F-681).
  defp answerable?(%{status: "open"}), do: true

  defp answerable?(%{status: "unknown", kind: "dialog", id: id}),
    do: String.ends_with?(id, ":menu")

  defp answerable?(_prompt), do: false

  defp refused_status("answering"), do: {:refused, :settled}
  defp refused_status(status), do: {:refused, {:status, status}}

  defp call(prompts, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    GenServer.call(prompts, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_prompts}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @timeout)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    host = Keyword.fetch!(opts, :host)

    with {:ok, idb} <- Intake.Table.open(Keyword.fetch!(opts, :intake_db)),
         {:ok, agents} <- Agents.open(Keyword.fetch!(opts, :sessions_db), host),
         {:ok, mbdb} <- Mailbox.Table.open_read(Keyword.fetch!(opts, :mailbox_db)),
         {:ok, wdb} <- Watch.Table.open(Keyword.fetch!(opts, :watch_db)),
         {:ok, ldb} <- logins_db(opts[:logins_db]),
         {:ok, sdb} <- stream_db(opts[:stream_db]),
         {:ok, ddb} <- maybe(opts[:delegates_db], &Delegates.Table.open_read/1),
         {:ok, mdb} <- maybe(opts[:mains_db], &Mains.Starts.open/1),
         {:ok, adb} <- maybe(opts[:acts_db], &Acts.Table.open/1),
         {:ok, rdb} <- maybe(opts[:refusals_db], &Refusals.Table.open/1),
         {:ok, hdb} <- maybe(opts[:hosts_db], &Hosts.open/1) do
      owners = Map.new(~w(intake sessions mailbox watch acts)a, &{&1, Keyword.fetch!(opts, &1)})
      owners = Map.merge(owners, %{delegates: opts[:delegates], mains: opts[:mains]})
      owners = Map.merge(owners, %{refusals: opts[:refusals], read_back: opts[:read_back]})
      clock = Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end)

      s = %{
        host: host,
        idb: idb,
        agents: agents,
        mbdb: mbdb,
        wdb: wdb,
        ldb: ldb,
        sdb: sdb,
        ddb: ddb,
        mdb: mdb,
        adb: adb,
        rdb: rdb,
        hdb: hdb,
        # A dialog's press waits the press bound the tree gives (`press:`, F-828), the one
        # `Sessions`' `Inlet` answers; an answer's caller reads the clock to set its deadline.
        owners:
          Map.merge(owners, %{
            logins: opts[:logins],
            stream: opts[:stream],
            restart: opts[:restart],
            host_order: opts[:host_order],
            press: opts[:press],
            clock: clock,
            take: Keyword.get(opts, :take, @take),
            claim_margin: Keyword.get(opts, :claim_margin, @claim_margin)
          }),
        notify: Keyword.get(opts, :notify, fn _ -> :ok end),
        clock: clock,
        # The timer of the next answer row past its `until` (`sweep/1`), and when it fires.
        sweep: nil,
        # F-860: the timer that brings a read whose facts did not all go in (`read_again/2`).
        read_again: nil,
        again_after: Keyword.get(opts, :again_after, 5_000),
        tool_input_bound: Keyword.get(opts, :tool_input_bound, @tool_input_bound),
        # id -> status, as the last read found them: what the next cue says moved.
        shown: %{},
        # The prompts whose parent was told since this start; Mailbox's key keeps it once
        # across starts, and this keeps it to one call per start.
        told: MapSet.new(),
        # The prompts whose open is recorded in `Acts` since this start, the same way.
        opened: MapSet.new(),
        # id -> prompt, as the last read found them, and those gone whose close is not yet
        # written: a prompt in it that a read no longer lists has closed (F-270). The first
        # read rebuilds it from the ledger's answer rows (F-297, `rebuild/1`).
        seen: %{}
      }

      {:ok, s, {:continue, :read}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  # F-860: the queued `:read` casts are taken (`Queued.take/1`), so a read a busy store skipped,
  # or one with a fact `Acts` did not write, brings one more after `again_after:`. Only a later
  # cue brought it before. The sweep's own timer settles answer rows and never reads, so this
  # one alone brings a read back, and one skip arms one of them.
  defp read_again(s, outcome) do
    %{s | read_again: Queued.again(outcome, s.read_again, {:"$gen_cast", :read}, s.again_after)}
  end

  defp logins_db(nil), do: {:ok, nil}
  defp logins_db(path), do: Logins.Table.open(path)

  defp stream_db(nil), do: {:ok, nil}
  defp stream_db(path), do: Stream.Table.open(path)

  defp maybe(nil, _open), do: {:ok, nil}
  defp maybe(path, open), do: open.(path)

  @impl true
  def handle_continue(:read, s), do: {:noreply, s |> rebuild() |> reread() |> guarded(&arm/1)}

  @impl true
  # Every cue queued before this one is answered by this one read (F-316), as `HooksSilent`'s
  # queued checks are by one check (F-261): it reads the tables afresh, so it sees all they cued.
  def handle_cast(:read, s) do
    Queued.take({:"$gen_cast", :read})
    s = Skip.tick(__MODULE__, s, &reread/1)
    {:noreply, if(Skip.count(s).streak > 0, do: read_again(s, :busy), else: s)}
  end

  # An answer's row settled (F-295): its caller cues the prompt itself. A prompt no read listed
  # (answered between two reads) is the inbox's now, so this read writes its close (F-297).
  def handle_cast({:settled, %{id: id} = prompt}, s),
    do: {:noreply, reread(%{s | seen: Map.put_new(s.seen, id, prompt)}, [id])}

  # An answer about to be claimed names its `until`: the sweep's timer fires by then.
  def handle_cast({:until, until}, s), do: {:noreply, arm(s, until)}

  @impl true
  def handle_info(:sweep, s), do: {:noreply, guarded(%{s | sweep: nil}, &sweep/1)}

  # Not this module's message: logged, and the inbox goes on.
  def handle_info(message, s) do
    Logger.warning("prompts: an unexpected message: #{inspect(message, limit: 20)}")
    {:noreply, s}
  end

  # The sweep's and the timer's reads of the ledger, through `Skip.tick/3`, so a busy store
  # skips them rather than ending the inbox. A skip keeps the state from before, which may hold
  # no timer, so the timer is set again `@sweep_again` later.
  defp guarded(s, work) do
    s = Skip.tick(__MODULE__, s, work)

    case s do
      %{sweep: nil, busy: %{streak: n}} when n > 0 -> arm(s, s.clock.() + @sweep_again)
      s -> s
    end
  end

  # F-828 (`Menu.tla`'s Sweep): an answer row still claimed past its `until`, whose caller's
  # wait has ended, so its claim's answer and its read-back were both lost. It is settled
  # `unknown`, reason `caller_gone`, from here: at most `@sweep_rows` rows a turn, each settle
  # bounded by what is left of `@sweep_budget`, so this process waits on `Acts` for at most that
  # long and a waiting answer's read stays inside its clock. A settle that does not answer ends
  # the turn and the timer tries again.
  defp sweep(%{adb: nil} = s), do: s

  defp sweep(s) do
    ends = System.monotonic_time(:millisecond) + @sweep_budget

    done =
      Enum.reduce_while(overdue(s, s.clock.(), @sweep_rows), :ok, fn id, :ok ->
        left = ends - System.monotonic_time(:millisecond)
        fields = [reason: :caller_gone]

        case left > 0 and Acts.settle(s.owners.acts, id, :unknown, fields, timeout: left) do
          {:ok, _} -> {:cont, :ok}
          # Settled meanwhile by its caller: nothing left to do for it.
          {:refused, _} -> {:cont, :ok}
          _ -> {:halt, :again}
        end
      end)

    if done == :again, do: arm(s, s.clock.() + @sweep_again), else: arm(s)
  end

  @doc false
  # Public for the test that reads its query plan. A claimed row is an unsettled one, and naming
  # that too is what lets SQLite read the partial index on them, not every act.
  def claimed_where do
    "act = 'answer' AND #{Acts.Table.unsettled()} AND status = 'claimed' AND json_valid(detail)"
  end

  # The ids of answer rows still claimed past their `until`, oldest first, at most `limit`.
  defp overdue(s, now, limit) do
    sql = """
    SELECT id FROM acts WHERE #{claimed_where()}
    AND json_extract(detail, '$.until') <= ?1 ORDER BY id LIMIT ?2
    """

    for [id] <- Store.query(s.adb, sql, [now, limit]), do: id
  end

  # The timer to the earliest `until` of an answer still claimed, as the ledger has them now.
  defp arm(%{adb: nil} = s), do: s

  defp arm(s) do
    sql = """
    SELECT min(json_extract(detail, '$.until')) FROM acts WHERE #{claimed_where()}
    """

    case Store.query(s.adb, sql, []) do
      [[until]] when is_integer(until) -> arm(s, until)
      _none -> s
    end
  end

  # The timer fires at `until`, or stays when it fires sooner already.
  defp arm(%{sweep: {_ref, at}} = s, until) when at <= until, do: s

  defp arm(s, until) do
    with {ref, _at} <- s.sweep, do: Process.cancel_timer(ref)
    ref = Process.send_after(self(), :sweep, max(until - s.clock.(), 0))
    %{s | sweep: {ref, until}}
  end

  @impl true
  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request({:read, filter}, _from, s), do: {:reply, look(s, filter), s}

  # The read before an answer records each open too (F-254), so every prompt answered here has
  # its `opened` fact, which `answered/3` reads.
  defp handle_request({:get, id}, _from, s) do
    {:ok, all} = list(s)

    reply =
      case Enum.find(all, &(&1.id == id)) do
        nil -> gone(s, id)
        prompt -> {:ok, prompt, s.owners, s.notify}
      end

    {:reply, reply, opened(s, all)}
  end

  defp handle_request(_closed_or_mark, _from, %{adb: nil} = s),
    do: {:reply, {:refused, :no_ledger}, s}

  defp handle_request({:answered, page}, _from, s),
    do: {:reply, page(s, page, &late_closes(s, &1)), s}

  defp handle_request({:close_late, prompts}, _from, s),
    do: {:reply, late_closes(s, prompts), s}

  # One step in this process, so two marks of one prompt are taken in turn and each checks the
  # one before it. Its write cues `acts`, and the read again here cues `prompts` at once.
  defp handle_request({:mark, id, who, act}, _from, s) do
    with {:ok, all} <- list(s),
         {:ok, prompt} <- shown(s, all, id),
         :ok <- markable(prompt.hidden, act),
         {:ok, _} <- Acts.record(s.owners.acts, who, id, act, :verified) do
      {:reply, {:ok, marks(s, [id])[id]}, reread(s)}
    else
      other -> {:reply, other, s}
    end
  end

  defp shown(s, all, id) do
    case Enum.find(all, &(&1.id == id)) do
      nil -> gone(s, id)
      prompt -> {:ok, prompt}
    end
  end

  defp markable(nil, :hide), do: :ok
  defp markable(mark, :hide), do: {:refused, {:hidden, mark}}
  defp markable(nil, :unhide), do: {:refused, :not_hidden}
  defp markable(_mark, :unhide), do: :ok

  @doc """
  One page of closed prompts, as `answered/3` answers it, read on `s`, the inbox's state or a
  reader's handles. `close` gets the late closes (`close_late/3`). It reads the ledger's newest
  id, then the open prompts, then `opened` facts at or under that id, so a prompt opened after
  the list never passes for closed (`Inbox.tla`'s `Break_Inbox_MarkAfterList`).
  """
  @spec page(map, {pos_integer, integer | nil, String.t() | nil}, ([map] -> term)) ::
          {:ok, %{prompts: [closed], next: integer | nil}} | {:unknown, term}
  def page(s, {limit, before, agent}, close) do
    [[mark]] = Store.query(s.adb, "SELECT COALESCE(MAX(id), 0) FROM acts", [])

    with {:ok, all} <- list(s) do
      open = MapSet.new(all, & &1.id)
      facts = opened_facts(s, limit + MapSet.size(open), before, agent, mark)
      page = facts |> Enum.reject(&(&1.id in open)) |> Enum.take(limit)
      answers = answers(s, page)
      next = if length(page) == limit, do: List.last(page).fact

      # A close the inbox did not see (it closed while the inbox was down, or before F-270)
      # is named now, once, from its owner's row as it is now.
      shut = shut(s, page)
      late = for p <- page, shut[p.id] == nil, taken(answers[p.id] || []) == nil, do: p
      shut = if late == [], do: shut, else: close.(late) && shut(s, page)
      ends = of_prompts(s, page, :grant_end, &Map.put(&1, &2, &3))

      prompts =
        Enum.map(page, &(closed(&1, answers[&1.id] || [], shut[&1.id]) |> grant(ends[&1.id])))

      {:ok, %{prompts: prompts, next: next}}
    end
  end

  @doc """
  Has the inbox write the `closed` fact of each of `prompts` a page found closed with none. It
  reads their answer rows again and writes only where none is open or taken (`Inbox.tla`'s
  PageClose). Answers `:ok`, or as `read/3` does when the inbox does not answer.

      Prompts.close_late(prompts, [%{id: "ask:12", kind: "ask", agent: "app-unit"}])
      #=> :ok
  """
  @spec close_late(GenServer.server(), [map], keyword) ::
          :ok | {:refused, term} | {:unknown, term}
  def close_late(prompts, closed, opts \\ []), do: call(prompts, {:close_late, closed}, opts)

  defp late_closes(s, prompts) do
    answers = answers(s, prompts)

    for p <- prompts,
        rows = answers[p.id] || [],
        taken(rows) == nil and settling(rows) == nil,
        do: close(s, p, true)

    :ok
  end

  # The newest `opened` facts of this host before the cursor, not newer than `mark`, and of one
  # agent when `agent` names it (the fact's target, F-270), as prompts: `n` covers a page whatever
  # of them is open now.
  defp opened_facts(s, n, before, agent, mark) do
    args = ["prompts:" <> s.host] ++ List.wrap(before) ++ List.wrap(agent) ++ [mark]
    cursor = if before, do: " AND id < ?2", else: ""
    target = if agent, do: " AND target = ?#{length(args) - 1}", else: ""
    marked = " AND id <= ?#{length(args)}"
    where = "actor = ?1 AND act = 'opened'#{cursor}#{target}#{marked} ORDER BY id DESC LIMIT #{n}"

    for row <- Store.select(s.adb, "acts", Acts.Table.columns(), where, args),
        d = decode(row.detail),
        is_binary(d["prompt"]),
        do: Map.put(asked(d), :fact, row.id)
  end

  # What an `opened` fact's detail says was asked, as a prompt's fields.
  defp asked(d) do
    %{
      id: d["prompt"],
      kind: d["kind"],
      agent: d["agent"],
      parent: d["parent"],
      project: d["project"],
      subagent: d["subagent"],
      text: d["text"],
      options: d["options"],
      # A fact written before F-345 has none of the three: each reads `nil`.
      tool_name: d["tool_name"],
      tool_input: d["tool_input"],
      tool_input_cut: d["tool_input_cut"],
      host: d["host"],
      # A fact written before F-590 has none: it reads `nil`.
      symptom: fact_symptom(d["symptom"]),
      opened_at: d["opened_at"],
      deadline: d["deadline"]
    }
  end

  defp fact_symptom(%{} = d),
    do: %{kind: d["kind"], target: d["target"], reason: d["reason"], remedy: d["remedy"]}

  defp fact_symptom(_none), do: nil

  # F-297 (`Inbox.tla`'s Rebuilt): the first read after a start knows again each prompt of this
  # host whose answer's row is open, or taken or interrupted with no `closed` fact yet: what the
  # inbox knew before it stopped, and what the reads it lost would have made its own. One query
  # on the ledger, each answer row joined to its prompt's `opened` fact by that fact's key. One
  # whose row is open or interrupted is taken as listed `answering`, as it was, so the read that
  # lets it go cues it (a dead caller cues nothing); one whose rows are all closed closed while
  # the inbox was down, so its fact is `late`. The `+` keeps SQLite from walking the whole table by
  # its id to save the sort: it reads the `answer` rows alone (F-785).
  defp rebuild(%{adb: nil} = s), do: s

  defp rebuild(s) do
    prompt = "CASE WHEN json_valid(a.detail) THEN json_extract(a.detail, '$.prompt') END"

    sql = """
    SELECT o.detail, a.status FROM acts a
    JOIN acts o ON o.target = a.target AND o.state = ?1 || #{prompt}
    WHERE a.act = 'answer' AND (a.status IN ('claimed', 'acted') OR
      (a.status = 'interrupted' OR a.status = 'settled' AND a.outcome IN ('verified', 'unknown'))
      AND NOT EXISTS (SELECT 1 FROM acts c WHERE c.target = a.target AND c.state = ?2 || #{prompt}))
    ORDER BY +a.id
    """

    rows = Store.query(s.adb, sql, ["opened:#{s.host}:", "closed:#{s.host}:"])
    s = unclosed(s)

    # Each prompt's rows the query found, newest first.
    found =
      for [detail, status] <- rows, d = decode(detail), is_binary(d["prompt"]), reduce: %{} do
        acc ->
          Map.update(acc, d["prompt"], {asked(d), [status]}, fn {p, a} -> {p, [status | a]} end)
      end

    Enum.reduce(found, s, fn {id, {p, statuses}}, s ->
      open = Enum.any?(statuses, &(&1 in ["claimed", "acted"]))
      cut = not open and hd(statuses) == "interrupted"
      p = Map.merge(p, %{status: "answering", hidden: nil})
      p = if open, do: p, else: Map.put(p, :late, true)
      shown = if open or cut, do: Map.put(s.shown, id, {"answering", nil}), else: s.shown
      %{s | seen: Map.put(s.seen, id, p), shown: shown}
    end)
  end

  # F-1069: a parent may have been told of any prompt of its delegate with no close fact,
  # answered here or not, so the first read closes each one that is gone. Only a day back: an
  # older notice has gone in, or its parent has no process.
  defp unclosed(s) do
    sql = """
    SELECT o.detail FROM acts o
    WHERE o.act = 'opened' AND o.actor = ?1 AND json_valid(o.detail)
      AND json_extract(o.detail, '$.parent') IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM acts c WHERE c.target = o.target
        AND c.state = ?2 || json_extract(o.detail, '$.prompt'))
      AND o.claimed_at > ?3
    """

    since = s.clock.() - :timer.hours(24)

    for [detail] <- Store.query(s.adb, sql, ["prompts:" <> s.host, "closed:#{s.host}:", since]),
        d = decode(detail),
        is_binary(d["prompt"]),
        reduce: s do
      s ->
        p = Map.merge(asked(d), %{status: "open", hidden: nil, late: true})
        %{s | seen: Map.put(s.seen, d["prompt"], p)}
    end
  end

  # The `answer` rows of these prompts, by prompt id, oldest first. An answer's row is targeted
  # at the prompt's agent, or at its id when it has none (`answering/4`).
  defp answers(s, page) do
    of_prompts(s, page, :answer, fn acc, prompt, row ->
      Map.update(acc, prompt, [row], &(&1 ++ [row]))
    end)
  end

  # The `closed` fact of each of these prompts, by prompt id, targeted as its `opened` fact and
  # read by the key `close/4` wrote it with (F-785).
  defp shut(_s, []), do: %{}

  defp shut(s, page) do
    keys = Map.new(page, &{{&1.agent || &1.id, "closed:#{s.host}:#{&1.id}"}, &1.id})
    args = Enum.flat_map(keys, fn {{target, state}, _id} -> [target, state] end)
    pairs = Enum.map_join(1..map_size(keys), ",", &"(?#{2 * &1 - 1},?#{2 * &1})")

    for row <- Acts.Table.select(s.adb, "(target, state) IN (VALUES #{pairs})", args),
        into: %{},
        do: {keys[{row.target, row.state}], row}
  end

  # These prompts' rows of `act`, each with its prompt's id, for `put`. A row whose target is no
  # prompt's here is another's.
  defp of_prompts(s, page, act, put) do
    targets = MapSet.new(page, &(&1.agent || &1.id))
    ids = page |> Enum.map(& &1.id) |> Enum.uniq()

    for row <- Acts.Table.prompt_rows(s.adb, act, ids), row.target in targets, reduce: %{} do
      acc -> put.(acc, decode(row.detail)["prompt"], row)
    end
  end

  # A denial answered `allow_once` ends as its grant did (F-691, `AllowOnce.tla`'s Close): the
  # `grant_end` fact `Refusals` wrote, else `open` while the grant may still run.
  defp grant(p, %{detail: detail}) do
    ended = decode(detail)
    Map.merge(p, %{grant: ended["end"], grant_why: ended["why"]})
  end

  defp grant(%{status: "answered", choice: "allow_once"} = p, nil),
    do: Map.merge(p, %{grant: "open", grant_why: nil})

  defp grant(p, nil), do: Map.merge(p, %{grant: nil, grant_why: nil})

  # An answer row that closed its prompt: the one taken, else one whose outcome is unknown. A
  # refused answer left it open, so it says nothing here.
  defp taken(rows) do
    Enum.find(rows, &(&1.outcome == "verified")) || Enum.find(rows, &(&1.outcome == "unknown"))
  end

  # A closed prompt by its answer rows, else by its `closed` fact (F-270): who closed it, and
  # when the inbox saw it, nil for a close found late.
  defp closed(fact, rows, shut) do
    base = Map.drop(fact, [:fact, :deadline])

    case taken(rows) || settling(rows) || cut(rows) do
      # Gone from its owner, its answer's row not yet settled: past a restart of the inbox,
      # which lists such a prompt only while its last read did (F-295).
      %{status: status} = row when status in ["claimed", "acted"] ->
        by = %{by: row.actor, at: row.claimed_at, reason: nil}
        choice = decode(row.detail)["choice"]
        Map.merge(base, Map.merge(by, %{status: "answering", choice: choice}))

      # Its answer's caller ended before the settle, and the next start interrupted its row
      # (F-297): handed on, perhaps, its outcome unknown.
      %{status: "interrupted"} = row ->
        by = %{by: row.actor, at: row.claimed_at, reason: "interrupted"}
        choice = decode(row.detail)["choice"]
        Map.merge(base, Map.merge(by, %{status: "unknown", choice: choice}))

      nil ->
        d = decode(shut && shut.detail)
        by = load_by(d["by"])
        at = if shut && d["late"] != true, do: shut.claimed_at
        Map.merge(base, %{status: "closed", choice: nil, by: by, at: at, reason: nil})

      row ->
        choice = decode(row.detail)["choice"]
        by = %{by: row.actor, at: row.claimed_at}

        case {row.outcome, fact.kind, choice} do
          {"verified", "ask", ["withdraw", reason]} ->
            Map.merge(base, Map.merge(by, %{status: "withdrawn", choice: nil, reason: reason}))

          {"verified", _, _} ->
            Map.merge(base, Map.merge(by, %{status: "answered", choice: choice, reason: nil}))

          {"unknown", _, _} ->
            Map.merge(
              base,
              Map.merge(by, %{status: "unknown", choice: choice, reason: row.reason})
            )
        end
    end
  end

  # A read of every prompt: what opened, moved or closed is cued, and a delegate's new prompt
  # is told to its parent. The ids in `cued` are cued by their answer's caller, so this read
  # leaves them out.
  defp reread(s, cued \\ []) do
    {:ok, all} = list(s)
    # A mark set or taken back moves a prompt as its status does (F-254).
    now = Map.new(all, &{&1.id, {&1.status, &1.hidden}})

    moved =
      for {id, _} <- Map.merge(s.shown, now), s.shown[id] != now[id], id not in cued, do: id

    if moved != [], do: s.notify.(%{topic: "prompts", ids: Enum.sort(moved)})
    %{s | shown: now} |> opened(all) |> tell(all) |> closes(all)
  end

  # Each prompt's open as a fact (F-202, from F-199's new-3), so one never answered still counts:
  # one row in `Acts` per prompt id, the first time a read lists it, actor `prompts:<host>`,
  # act `opened`, its `detail` the prompt's id, kind, agent and `opened_at` (its own, or this
  # read's time for a prompt that has none). Its key keeps it once across restarts; a record
  # not written is tried again at the next read.
  defp opened(s, all) do
    for p <- all, not MapSet.member?(s.opened, p.id), reduce: s do
      s ->
        at = p.opened_at || s.clock.()
        # What was asked, so a closed prompt reads from this fact alone (F-254), and its
        # deadline, by which a close found late is named (F-270).
        asked =
          Map.take(p, [:kind, :agent, :parent, :project, :subagent, :text, :options, :deadline])
          |> Map.merge(Map.take(p, [:symptom | Map.keys(@no_tool)]))

        detail = [detail: Map.merge(asked, %{prompt: p.id, opened_at: at})]
        key = [state: "opened:#{s.host}:#{p.id}"]
        actor = "prompts:" <> s.host

        case Acts.record(s.owners.acts, actor, p.agent || p.id, :opened, :verified, detail, key) do
          {:ok, _} -> %{s | opened: MapSet.put(s.opened, p.id)}
          {:refused, {:already_claimed, _}} -> %{s | opened: MapSet.put(s.opened, p.id)}
          not_written -> read_again(s, not_written)
        end
    end
  end

  # Each close as a fact (F-270, from F-254's new-1): a prompt the last read listed and this one
  # does not has closed. Its notice to a parent is taken back first (F-1069), so a fact written
  # says that is done. One row in `Acts` then names who closed it (`closer/2`), read from its
  # owner's row now, in the read that found it gone. Actor `prompts:<host>`, act `closed`, keyed
  # `closed:<host>:<prompt id>`, so it is written once across restarts; one not written stays
  # in `seen` and is tried again at the next read. With no ledger file nothing is read back, so
  # nothing is written.
  defp closes(%{adb: nil} = s, _all), do: s

  defp closes(s, all) do
    open = Map.new(all, &{&1.id, &1})
    # A prompt the start's first read knew again from its closed rows closed while the inbox
    # was down (`rebuild/1`): its close is `late`.
    gone = for {id, p} <- s.seen, not Map.has_key?(open, id), do: p

    # F-1069: a `Mailbox` that does not answer is asked once in a pass, since each call may take
    # its whole timeout. The rest stay in `seen` for the next read.
    {tried, _asked} =
      Enum.map_reduce(gone, :ok, fn p, asked ->
        case take_back(s, p, asked) do
          :ok -> {{p, close(s, p, Map.get(p, :late, false))}, asked}
          unknown -> {{p, unknown}, unknown}
        end
      end)

    left = for {p, done} <- tried, done != :ok, do: p
    # A close that waits on an answer row still open waits for that answer, not for the store.
    failed = for {_p, done} <- tried, done not in [:ok, :settling], do: done
    s = Enum.reduce(failed, s, &read_again(&2, &1))
    %{s | seen: Map.merge(Map.new(left, &{&1.id, &1}), open)}
  end

  # One close's fact. `late` marks one found by `answered/3` with no fact: when it closed is not
  # known, and its closer is read from its owner's row as it is now.
  defp close(s, p, late) do
    case closer(s, p) do
      :settling -> :settling
      by -> close(s, p, by, late)
    end
  end

  defp close(s, p, by, late) do
    detail = Map.merge(%{prompt: p.id, kind: p.kind}, by_detail(by))
    detail = if late, do: Map.put(detail, :late, true), else: detail
    key = [state: "closed:#{s.host}:#{p.id}"]
    actor = "prompts:" <> s.host

    case Acts.record(
           s.owners.acts,
           actor,
           p.agent || p.id,
           :closed,
           :verified,
           [detail: detail],
           key
         ) do
      {:ok, _} -> :ok
      {:refused, {:already_claimed, _}} -> :ok
      not_written -> not_written
    end
  end

  # Who closed prompt `p`, never nil: whoever answered it here (its answer row, taken or
  # unknown), else its owner's row's word, else `{:framework, why}` for the framework's close.
  # An answer row still open names no one yet: its answer may be what closed it, so nothing is
  # written until it settles (F-295, `Inbox.tla`'s FactNamesAnswerer). A last answer row
  # interrupted (its caller ended between the hand and the settle) names its actor, its outcome
  # unknown (F-297): its answer may be what closed it, and nothing says it was not.
  defp closer(s, p) do
    rows = answers(s, [p])[p.id] || []

    case {taken(rows), settling(rows), cut(rows)} do
      {%{actor: actor}, _, _} -> actor
      {nil, %{}, _} -> :settling
      {nil, nil, %{actor: actor}} -> {:unknown, actor}
      {nil, nil, nil} -> owned(s, p)
    end
  end

  # An answer row claimed (or acted) and not yet settled by its owner's answer.
  defp settling(rows), do: Enum.find(rows, &(&1.status in ["claimed", "acted"]))

  # The last answer row, when its start ended it interrupted. Only the last: an answer claimed
  # after it found the prompt still open (`answer/5` claims only for an open one), so an earlier
  # interrupted row did not close it.
  defp cut(rows) do
    case List.last(rows) do
      %{status: "interrupted"} = row -> row
      _ -> nil
    end
  end

  # The closer as the `closed` fact's detail: an interrupted answer's actor says its outcome.
  defp by_detail({:unknown, actor}), do: %{by: actor, outcome: "unknown"}
  defp by_detail(by), do: %{by: dump_by(by)}

  # A hold names who decided it, or how it ended (`Intake.Table`'s `hold` and `actor`).
  defp owned(s, %{kind: kind, id: id} = p) when kind in ["permission", "denied", "stop_cap"] do
    case String.split(id, ":") do
      [_, n] ->
        case Intake.Table.rows_by_id(s.idb, [int(n)]) do
          [%{hold: hold, actor: actor}]
          when hold in ["answered", "passed"] and is_binary(actor) ->
            actor

          [%{hold: "expired"}] ->
            {:framework, :expired}

          [%{hold: "unknown"}] ->
            {:framework, :unknown}

          [%{hold: "passed"}] ->
            {:framework, :passed}

          _lost_or_none ->
            ended_or(s, p, :withdrawn)
        end

      _stream ->
        ended_or(s, p, :withdrawn)
    end
  end

  # A startup dialog pressed by the app's callback or the config names the press's act's actor;
  # one gone with no press of ours was answered on the pane, or its start ended.
  defp owned(s, %{kind: "dialog", id: id} = p) do
    with ["dialog", agent, _key, kind] when kind != "menu" <- String.split(id, ":"),
         %{} = row <- Agents.get(s.agents, agent),
         %{act: act} when is_integer(act) <-
           Enum.find_value(Dialog.answers(row), fn {k, a} ->
             if Atom.to_string(k) == kind and a.mark == "sent", do: a
           end),
         [%{actor: actor}] <- Acts.Table.select(s.adb, "id = ?1", [act]) do
      actor
    else
      _ -> ended_or(s, p, :withdrawn)
    end
  end

  # A remedy is the `Watch`'s wait about an agent, not the agent's: its state passed, or a
  # person's answer was copied onto its row elsewhere (F-183).
  defp owned(s, %{kind: "remedy", id: "remedy:" <> n} = p) do
    case Watch.Table.select(s.wdb, "id = ?1", [int(n)]) do
      [%{status: "answered", answered_by: by}] when is_binary(by) -> by
      _ -> due_or(s, p, :passed)
    end
  end

  # A login's prompt closes when a check finds the account logged in: one not answered here is
  # a check the framework made before a start or a resume.
  defp owned(_s, %{kind: "login"}), do: {:framework, :logged_in}

  # A start's wait: at its deadline its owner takes the wait, the kind's default. A resume's
  # question (F-1093) has no default, and its main may have ended.
  defp owned(s, %{kind: "limit", id: "limit:start:" <> key} = p) do
    with ["main", _row, _to, _at] <- String.split(key, ":"),
         true <- Agents.ended?(Agents.get(s.agents, p.agent)) do
      {:framework, :ended}
    else
      _ -> due_or(s, p, :passed)
    end
  end

  # A main's share prompt has no default: nothing but a person's answer acts on it (F-1089).
  defp owned(s, %{kind: "limit", id: "limit:share:" <> _} = p), do: ended_or(s, p, :passed)

  # An agent's or an account's `limit` prompt (F-441): the default only where the healer acted
  # at its deadline: its row marked `deadline_went` with this limit, written by the same write
  # that took the row out of `prompt` (`Limits`). A turn that cleared the limit, a person's
  # late answer on the pane, or a deadline the healer did not act on (a screen it could not
  # place, F-441c) is `passed`, theirs.
  defp owned(s, %{kind: "limit"} = p) do
    case ended_or(s, p, :passed) do
      {:framework, :ended} = ended -> ended
      _passed -> if deadline_acted?(s, p), do: {:framework, :default}, else: {:framework, :passed}
    end
  end

  defp owned(s, p), do: ended_or(s, p, :passed)

  # Its agent ended (or its process is gone), else its deadline passed, else `why`.
  defp ended_or(s, %{agent: agent, host: nil} = p, why) when is_binary(agent) do
    row = Agents.get(s.agents, agent)
    if gone?(row), do: {:framework, :ended}, else: due_or(s, p, why)
  end

  # An agent on another host has no row among these.
  defp ended_or(s, p, why), do: due_or(s, p, why)

  defp gone?(row), do: row == nil or Agents.ended?(row) or row.status == "stopped"

  # Past its deadline: its kind's default taken (a start's wait, the usage limit menu's stop),
  # or, for a kind with none, expired.
  defp due_or(s, p, why) do
    if is_integer(p[:deadline]) and s.clock.() >= p.deadline,
      do: {:framework, if(p.kind in ["limit", "usage_credits"], do: :default, else: :expired)},
      else: {:framework, why}
  end

  # The row of this prompt's agent, or of a main its account's prompt ticked, marked by the
  # healer as gone on at this prompt's deadline: `deadline_went` is the limit's `until`,
  # the last part of the prompt's id. The mark is read from the row as stored, so a close found
  # after the limit cleared still reads it (`Sessions.Limit.cleared/1` keeps it).
  defp deadline_acted?(s, p) do
    until = p.id |> String.split(":") |> List.last()

    Enum.any?(Map.get(p, :ticked) || List.wrap(p.agent), fn name ->
      with %{usage_limit: text} when is_binary(text) <- Agents.get(s.agents, name),
           {:ok, %{"deadline_went" => went}} when is_integer(went) <- JSON.decode(text) do
        Integer.to_string(went) == until
      else
        _ -> false
      end
    end)
  end

  @closers ~w(expired default ended withdrawn passed unknown logged_in)a

  defp dump_by({:framework, why}), do: ["framework", Atom.to_string(why)]
  defp dump_by(by), do: by

  defp load_by(["framework", why]) do
    case Enum.find(@closers, &(Atom.to_string(&1) == why)) do
      nil -> {:framework, :unknown}
      known -> {:framework, known}
    end
  end

  defp load_by(by) when is_binary(by), do: by
  defp load_by(_), do: {:framework, :unknown}

  # Prompt.tla's Notice: one notice per prompt of a delegate, under the prompt's key.
  defp tell(s, all) do
    # F-860d: the live rows and each prompt's owner, an ended one too, as `rows/1` gave them.
    rows = Map.new(Agents.live_and(s.agents, Enum.map(all, & &1.agent), []), &{&1.name, &1})

    # A remedy prompt is the Watch's about an agent, not the agent's own wait.
    for %{status: "open", agent: agent, parent: parent} = p <- all,
        p.kind != "remedy",
        not MapSet.member?(s.told, p.id),
        match?(%{kind: "delegate"}, rows[agent]) and is_binary(parent),
        reduce: s do
      s ->
        text = "waiting on #{p.kind}: #{parent_text(p)} (prompt #{p.id})"
        key = "prompt:" <> p.id
        opts = [key: key, kind: :prompt, from: agent, mode: :now, wake: parent_wake(p.kind)]

        case Mailbox.notify(s.owners.mailbox, parent, text, opts) do
          # Stored now or before, or refused for good (a parent no edge reaches): told.
          {tag, _} when tag in [:ok, :refused] -> %{s | told: MapSet.put(s.told, p.id)}
          {:unknown, _} -> s
        end
    end
  end

  # F-1069: a wake costs the parent a read of its whole context, and a person is shown these at
  # once. An unreadable screen's prompt wakes, since the parent can redraw it.
  defp parent_wake("unreadable"), do: true
  defp parent_wake(_kind), do: :news

  # F-1069: news may not be in yet when its prompt closes, and would then read as still open.
  # A row already on its way goes in, so a refusal is as good as a take-back.
  defp take_back(_s, %{parent: parent}, {:unknown, _} = asked) when is_binary(parent), do: asked

  defp take_back(s, %{id: id, parent: parent}, _asked) when is_binary(parent) do
    case Mailbox.take_back(s.owners.mailbox, "prompt:" <> id, "its prompt closed") do
      {:unknown, _} = unknown -> unknown
      _ -> :ok
    end
  end

  defp take_back(_s, _prompt, _asked), do: :ok

  # BlockedCall.tla's Offered (F-567): the parent's notice names only what its `answer` takes.
  # Of a denial that is a deny; the last line, the operator's choices, gives way to it.
  defp parent_text(%{kind: "denied", text: text}) do
    lines = String.split(text, "\n")
    Enum.join(Enum.drop(lines, -1), "\n") <> "\ndeny (an allow is the operator's)"
  end

  defp parent_text(%{text: text}), do: text

  @doc """
  `list/1`'s prompts that `filter` keeps, as `read/3` answers them.
  """
  @spec look(map, keyword) :: {:ok, [prompt]}
  def look(s, filter) do
    with {:ok, all} <- list(s) do
      rows = if Enum.any?(filter, &match?({:subtree, _}, &1)), do: lineage(s, all), else: []
      {:ok, filtered(all, filter, rows)}
    end
  end

  # F-860d: the rows `subtree/2` needs to place each prompt as it placed it in `rows/1`: each
  # prompt's owner and parent, and every row above them by the parent edges, ended ones too.
  # A row under the subtree's root that is above no prompt changes no answer. Each level of
  # parents not yet read is one query.
  defp lineage(s, all) do
    names = for p <- all, n <- [p.agent, p.parent], is_binary(n), uniq: true, do: n
    above(s, Agents.named(s.agents, names))
  end

  defp above(s, rows) do
    known = MapSet.new(rows, & &1.name)
    missing = for %{parent: p} <- rows, is_binary(p), p not in known, uniq: true, do: p

    case Agents.named(s.agents, missing) do
      [] -> rows
      more -> above(s, rows ++ more)
    end
  end

  @doc false
  def tool_input_bound, do: @tool_input_bound

  @doc """
  Every prompt open now, as one function of its owners' rows (the module doc's table): the
  `Intake` holds, the agent rows of `Sessions` and the asks of `Mailbox`, and a prompt the inbox
  knows (its last read listed it, or its start found its answer row open, F-297) that left its
  owner while its answer's row is open, `answering` (F-295). `s` is
  the process's state, or a reader's handles, which know a prompt by its open answer row
  (`Prompts.Reader`, F-785); answers `{:ok, prompts}`. Every owner's rows are read from its file,
  `Mailbox`'s asks too (F-541), so a read never waits on an owner's process.
  """
  @spec list(map) :: {:ok, [prompt]}
  def list(s) do
    # F-860d: each owner's source is read first, then the agent rows once: the live ones, and
    # each owner they lack by name or by session, in one query each, so an ended owner is found
    # as `rows/1` found it. The rows that keep a usage limit are read too, of every status.
    waiting = Intake.Table.waiting(s.idb, s.host)
    open = open_requests(folds(s))
    asks = Mailbox.Table.open_asks(s.mbdb)
    asked = Watch.Table.asked(s.wdb)
    acted = acted(s)
    names = Enum.map(asks, & &1.from) ++ Enum.map(asked ++ acted, & &1.target)
    sessions = Enum.map(waiting, & &1.session_id) ++ Enum.map(open, &elem(&1, 0))
    rows = Agents.live_and(s.agents, names, sessions, Agents.limited(s.agents))
    # F-503b (`Stall.tla`'s PromptOwnerLive): an agent row keeps the menu or dialog it last
    # read after its process ended, and a prompt is only a live owner's.
    live = Enum.reject(rows, &gone?/1)

    prompts =
      holds(s, rows, waiting) ++
        requests(s, rows, open) ++
        dialogs(live) ++
        menus(live) ++
        unreadables(live) ++
        Enum.map(asks, &ask(&1, rows)) ++
        remedies(rows, asked) ++
        acting(s, rows, acted) ++
        logins(s) ++
        on_hosts(s) ++
        restarts(s) ++
        limits(rows) ++ starts(s)

    # Only a permission names a tool (F-345), and only a remedy a symptom (F-590); every other
    # kind has the fields, `nil`.
    prompts =
      Enum.map(
        prompts,
        &Map.merge(
          Map.merge(@no_tool, %{rule: nil, once: nil, allow_reaches: nil, symptom: nil}),
          &1
        )
      )

    prompts = prompts ++ answering(s, prompts)
    marks = marks(s, Enum.map(prompts, & &1.id))
    prompts = Enum.map(prompts, &Map.put(&1, :hidden, marks[&1.id]))
    {:ok, Enum.sort_by(prompts, &{&1.opened_at || 0, &1.id})}
  end

  # F-295 (`Inbox.tla`'s Listed): a prompt the last read listed that has left its owner's rows
  # while its answer's row is open. Its owner took the answer and cued before the row settled
  # (the Mailbox since F-289), so it is `answering` until the row settles: a read on that cue
  # never finds it only gone, and its close is written once the row names who answered.
  defp answering(%{adb: nil}, _prompts), do: []

  defp answering(s, prompts) do
    open = MapSet.new(prompts, & &1.id)
    gone = for {id, p} <- known(s), not MapSet.member?(open, id), do: p
    answers = answers(s, gone)

    for p <- gone,
        rows = answers[p.id] || [],
        taken(rows) == nil and settling(rows) != nil,
        do: %{p | status: "answering"}
  end

  # The prompts that may be answering: the inbox's, those it knows; a reader's, which knows
  # nothing, those whose answer's row the ledger has open now, read after the owners' rows
  # (`Inbox.tla`'s Look and View, F-785). Each is as its `opened` fact asked it, as `rebuild/1`'s.
  defp known(%{seen: :ledger} = s) do
    prompt = "CASE WHEN json_valid(a.detail) THEN json_extract(a.detail, '$.prompt') END"

    sql = """
    SELECT o.detail FROM acts a JOIN acts o ON o.target = a.target AND o.state = ?1 || #{prompt}
    WHERE a.act = 'answer' AND a.status IN ('claimed', 'acted')
    """

    for [detail] <- Store.query(s.adb, sql, ["opened:#{s.host}:"]),
        d = decode(detail),
        is_binary(d["prompt"]),
        into: %{},
        do: {d["prompt"], Map.merge(asked(d), %{status: "answering", hidden: nil})}
  end

  defp known(s), do: s.seen

  # Each prompt's hidden mark (F-254): its latest `hide` or `unhide` fact in `Acts`, by id, nil
  # for none or an `unhide`. Read only for the prompts open now, so a closed one's is ignored.
  defp marks(%{adb: nil}, _ids), do: %{}
  defp marks(_s, []), do: %{}

  defp marks(s, ids) do
    where = "target IN (#{Store.marks(length(ids), 1)}) AND act IN ('hide', 'unhide')"

    for row <- Acts.Table.select(s.adb, where, ids), reduce: %{} do
      acc ->
        mark = if row.act == "hide", do: %{by: row.actor, at: row.claimed_at}
        Map.put(acc, row.target, mark)
    end
  end

  defp holds(s, rows, waiting) do
    by_session = Map.new(rows, &{{&1.account, &1.session_id}, &1})
    allowed = allowed(s, waiting)

    # Allow once needs each PreToolUse held (F-660): asked once a read, with a denial open.
    pre = if Enum.any?(waiting, &(&1.event == "PermissionDenied")), do: pre_tool_use(s)

    for row <- waiting, not deny_only?(s, row, by_session, allowed) do
      agent = by_session[{row.account, row.session_id}]
      data = decode(row.data)

      kind =
        cond do
          row.prompt == "stop_cap" -> "stop_cap"
          row.event == "PermissionDenied" -> "denied"
          true -> "permission"
        end

      fields = %{
        id: "#{kind}:#{row.id}",
        kind: kind,
        status: if(row.hold == "held", do: "open", else: "answering"),
        subagent: if(is_binary(data["agent_id"]), do: data["agent_id"]),
        # Its hold's time (F-202); a row of an earlier build is written again only as its hold
        # moves, and its `written_at` is that time.
        opened_at: row.held_at || row.written_at,
        deadline: row.deadline
      }

      fields = Map.merge(fields, tool(kind, data, s.tool_input_bound))
      fields = Map.put(fields, :rule, rule(kind, fields))
      fields = Map.put(fields, :once, once(kind, fields, pre))
      fields = Map.put(fields, :allow_reaches, allow_reaches(fields))
      Map.merge(of(agent), Map.merge(fields, hold_text(kind, data)))
    end
  end

  # DenyOnly.tla's Read (F-665): a held denial only a deny can answer is `Refusals`' to settle,
  # so no read lists it and no parent is asked. Its rules are read once a read, with a denial
  # held.
  defp allowed(%{rdb: nil}, _waiting), do: []

  defp allowed(s, waiting) do
    if Enum.any?(waiting, &(&1.event == "PermissionDenied")),
      do: Refusals.Table.allowed_rows(s.rdb, s.host, nil, nil),
      else: []
  end

  defp deny_only?(%{rdb: nil}, _row, _by_session, _allowed), do: false

  defp deny_only?(s, %{event: "PermissionDenied", hold: "held"} = row, by_session, allowed) do
    data = decode(row.data)

    call =
      Map.merge(tool("denied", data, s.tool_input_bound), %{
        refusal_id: "refusal:#{row.account}:#{row.session_id}:#{data["tool_use_id"]}",
        at: row.held_at || row.written_at
      })

    match?(
      {:deny_only, _},
      Refusals.deny_only(call, by_session[{row.account, row.session_id}], allowed)
    )
  end

  defp deny_only?(_s, _row, _by_session, _allowed), do: false

  # An allow rests on this text, so one that has not all of the input takes none (F-1049).
  defp hold_text(kind, data) when kind in ["permission", "denied"] do
    {how, input} = Menu.input(data["tool_input"])
    text = "#{Menu.seeable(data["tool_name"] || "A tool that is not named")}. #{input}"
    allows = if kind == "denied", do: ~w(allow allow_once), else: ~w(allow)

    # A denial says why the classifier refused (F-490d), that an allow keeps its rule, and that
    # an allow once writes none (F-660). The last line is the operator's choices (`parent_text/1`).
    text =
      if kind == "denied",
        do: "#{text}\nAuto mode denied it: #{reason(data["reason"])}\n#{choices(how)}",
        else: text

    if how == :whole,
      do: %{text: text, options: allows ++ ["deny"]},
      else: %{text: text, options: ["deny"], refuses: Map.new(allows, &{&1, @not_whole})}
  end

  defp hold_text("stop_cap", _data) do
    text =
      "its turn would end at Claude Code's cap of Stop blocks in a row: go on once more, or end"

    %{text: text, options: ~w(go_on end)}
  end

  defp choices(:whole),
    do:
      "allow (the rule is kept until removed), allow_once (this call runs once, no rule) or deny"

  defp choices(:part), do: "deny (its whole input is not here)"

  # Its later lines are indented, so none can pass as the choices.
  defp reason(reason) do
    {shown, left} = reason |> to_string() |> String.split_at(@reason)
    cut = if left == "", do: "", else: " (cut here: #{String.length(left)} more characters)"
    (shown |> Menu.seeable() |> String.replace("\n", "\n  ")) <> cut
  end

  # The held request's tool and its input as JSON, cut at `bound` bytes on a character's
  # boundary (F-345): the fields an app reads, where the text is for a person.
  defp tool(kind, data, bound) when kind in ["permission", "denied"] do
    {input, cut} =
      case data["tool_input"] do
        nil -> {nil, false}
        input -> cut_input(JSON.encode!(input), bound)
      end

    %{tool_name: data["tool_name"], tool_input: input, tool_input_cut: cut}
  end

  defp tool(_kind, _data, _bound), do: @no_tool

  # A denial's `"allow"` writes the call's exact rule (F-490d), so its verdict is read before the
  # press (F-514); a permission's allow writes none.
  defp rule("denied", fields), do: Rule.verdict(fields)
  defp rule(_kind, _fields), do: nil

  # A denial's `"allow_once"` verdict before the press (F-660): the call's, then whether `Intake`
  # holds each PreToolUse, which the grant's ask needs.
  defp once("denied", fields, pre) do
    case {Rule.once(fields), pre} do
      {:ok, true} -> :ok
      {:ok, false} -> {:refused, :pre_tool_use_not_held}
      {:ok, {_, reason}} -> {:unknown, reason}
      {refused, _} -> refused
    end
  end

  defp once(_kind, _fields, _pre), do: nil

  # `open` is the hold held now, in this read (F-995).
  defp allow_reaches(%{kind: "denied", status: "open", subagent: subagent}),
    do: Refusals.Words.reaches(subagent, true)

  defp allow_reaches(_fields), do: nil

  defp pre_tool_use(s) do
    case Intake.pre_tool_use?(s.owners.intake) do
      {:ok, held} -> held
      other -> other
    end
  end

  defp cut_input(json, bound) when byte_size(json) <= bound, do: {json, false}
  defp cut_input(json, bound), do: {whole(binary_part(json, 0, bound)), true}

  # The longest valid UTF-8 prefix: a cut inside a character drops that character's bytes.
  defp whole(bin) do
    if String.valid?(bin), do: bin, else: whole(binary_part(bin, 0, byte_size(bin) - 1))
  end

  # A headless delegate's `can_use_tool` requests, held in its fold (F-189's new-2): answered
  # through `Stream`, whose fold moves a request only from `held`.
  # The stream's folds that `open_requests/1` reads; none with no stream, or one not read.
  defp folds(%{sdb: nil}), do: []

  defp folds(s) do
    case Stream.Table.rows(s.sdb, s.host) do
      {:ok, %{rows: folds}} -> folds
      :unread -> []
    end
  end

  # F-860d: the requests that are prompts, as `{session, id, request}`: held or being answered,
  # in a fold that is not gone. `list/1` reads the agent rows of their sessions alone, so a gone
  # fold of an ended delegate brings no row, and `requests/3` makes a prompt of each.
  defp open_requests(folds) do
    for %{gone: false, session: session, requests: requests} <- folds,
        {id, %{state: state} = r} <- Enum.sort(requests),
        state in [:held, :answering],
        do: {session, id, r}
  end

  defp requests(s, rows, open) do
    by_session = Map.new(rows, &{&1.session_id, &1})

    for {session, id, %{state: state} = r} <- open do
      fields = %{
        id: "permission:stream:#{session}:#{id}",
        kind: "permission",
        status: if(state == :held, do: "open", else: "answering"),
        subagent: nil,
        opened_at: r[:held_at],
        deadline: nil
      }

      data = %{"tool_name" => r[:tool_name], "tool_input" => r[:input]}
      fields = Map.merge(fields, tool("permission", data, s.tool_input_bound))
      Map.merge(of(by_session[session]), Map.merge(fields, hold_text("permission", data)))
    end
  end

  defp menu_text(%{title: title} = d), do: [Enum.join([title | d[:detail] || []], " ")]
  defp menu_text(_dialog), do: []

  # A start's menu is keyed by its read (F-206), and so is an added directory (F-1097), so each
  # menu and each directory of one start is its own prompt.
  defp dialogs(rows) do
    for %{} = row <- rows, d = Agents.dialog(row), status = dialog_status(d.answers[d.kind]) do
      key = if Dialog.by_read?(d.kind), do: d.at, else: row.started_at

      fields = %{
        id: "dialog:#{row.name}:#{key}:#{d.kind}",
        kind: "dialog",
        status: status,
        subagent: nil,
        # A start's menu names its title (F-203) and the lines under it, which may be all that
        # tells it from the next (F-997); the imports dialog its paths, an added directory its one.
        text: Menu.seeable(Enum.join(["#{d.kind} dialog" | menu_text(d) ++ d.paths], ": ")),
        options: d.options,
        opened_at: row.updated_at,
        deadline: nil
      }

      Map.merge(of(row), fields)
    end
  end

  # A numbered menu on a running screen (F-198): a dialog with no default and no deadline, its
  # options and `esc`, open while the row's menu is that read's and not sent.
  defp menus(rows) do
    for %{} = row <- rows, m = Agents.menu(row), status = Menu.status(m) do
      fields = %{
        id: "dialog:#{row.name}:#{m["at"]}:menu",
        kind: "dialog",
        status: status,
        subagent: nil,
        text: Menu.text(m),
        options: Menu.choices(m),
        opened_at: m["at"],
        deadline: nil
      }

      # A Yes of a panel page opened before the card lost it is refused with its reason (F-1014).
      refuses = Menu.refuses(m)
      fields = if refuses == %{}, do: fields, else: Map.put(fields, :refuses, refuses)
      Map.merge(of(row), fields)
    end
  end

  # A screen still unreadable after its spell's one redraw (F-503c, `Inlet.tla`), or at two looks
  # while its session waits at a dialog (F-1095): one text for both, and a live row's only, so an
  # agent that ended has none. Its ways out are the options; no default and no
  # deadline, since only a person or the parent knows what the pane needs.
  defp unreadables(rows) do
    for %{} = row <- rows, u = Agents.unreadable(row) do
      id = "unreadable:#{row.name}:#{u["at"]}"

      text =
        "screen unreadable: the screen of #{row.name} still reads unrecognized, so " <>
          "messages to it wait. Ways out: redraw (a redraw key), interrupt " <>
          "(Escape, a person's only), end. A permission menu may be waiting on that screen. Then " <>
          "interrupt refuses the call it asks about: the agent's own call, and its turn ends " <>
          "too, or a subagent's call, and only that call. A parent answers with " <>
          "answer(agent: #{row.name}, request: #{id}, label: redraw), or end(agent: #{row.name})."

      fields = %{
        id: id,
        kind: "unreadable",
        status: "open",
        subagent: nil,
        text: text,
        options: @ways,
        opened_at: u["at"],
        deadline: nil
      }

      Map.merge(of(row), fields)
    end
  end

  # A dialog's prompt by its answer's mark: none or cleared, open; a press under way,
  # answering; cut or unknown, for a person; sent, gone.
  defp dialog_status(nil), do: "open"
  defp dialog_status(%{mark: "cleared"}), do: "open"
  defp dialog_status(%{mark: "pressing"}), do: "answering"
  defp dialog_status(%{mark: mark}) when mark in ["cut", "unknown"], do: mark
  defp dialog_status(_), do: nil

  defp ask(a, rows) do
    row = Enum.find(rows, &(&1.name == a.from)) || %{name: a.from}

    fields = %{
      id: "ask:#{a.id}",
      kind: "ask",
      status: "open",
      subagent: nil,
      text: Enum.map_join(a.questions, "\n", &"#{&1["header"]}: #{&1["question"]}"),
      options: a.questions,
      opened_at: a.asked_at,
      deadline: nil
    }

    Map.merge(of(row), fields)
  end

  defp remedies(rows, asked) do
    by_name = Map.new(rows, &{&1.name, &1})

    for sym <- asked do
      fields = %{
        id: "remedy:#{sym.id}",
        kind: "remedy",
        status: "open",
        subagent: nil,
        text: Words.remedy(sym),
        symptom: symptom(sym),
        options: Watch.choices(sym),
        opened_at: sym.asked_at,
        deadline: nil
      }

      Map.merge(of(by_name[sym.target]), fields)
    end
  end

  # A remedy answered `act` (F-196): `answering` while the person's act is the healer's to take
  # or under way, gone once its row in `Acts` has ended, whatever its outcome. A state that
  # passed with no act is gone too, passed before its act (F-203).
  # The remedies answered `act` that `acting/3` reads; none with no `Acts`.
  defp acted(%{adb: nil}), do: []

  defp acted(s),
    do: Watch.Table.select(s.wdb, "status IN ('answered', 'passed') AND answer = 'act'", [])

  defp acting(s, rows, acted) do
    by_name = Map.new(rows, &{&1.name, &1})

    for sym <- acted,
        act <- [person_act(s, sym)],
        if(act, do: act.status in ["claimed", "acted"], else: sym.status == "answered") do
      fields = %{
        id: "remedy:#{sym.id}",
        kind: "remedy",
        status: "answering",
        subagent: nil,
        text: Words.acting(sym, act && act.status),
        symptom: symptom(sym),
        options: Watch.choices(sym),
        opened_at: sym.asked_at,
        deadline: nil
      }

      Map.merge(of(by_name[sym.target]), fields)
    end
  end

  # A remedy prompt's raw symptom (F-590): the `Watch` row's kind, target, reason as stored and
  # remedy, so a tool matches on them while `text` is for a person.
  defp symptom(sym), do: Map.take(sym, [:kind, :target, :reason, :remedy])

  # The person's act of an answered state, one read of the rows (F-193's new-2): its row in
  # `Acts` by its actor and target whose detail's `symptom` is the state.
  defp person_act(s, sym) do
    s.adb
    |> Acts.Table.select("actor = ?1 AND target = ?2", [sym.answered_by, sym.target])
    |> Enum.find(&(decode(&1.detail)["symptom"] == sym.state))
  end

  # A start refused at a usage limit (F-196): its owner's row while it waits, open until a person
  # answers it for this reset; its deadline the row's, at which the owner takes the wait.
  defp starts(s) do
    waiting =
      Enum.map(
        if(s.ddb, do: Delegates.Table.with_status(s.ddb, s.host, ["waiting"]), else: []),
        &{"delegate", &1, delegate_request(&1)}
      ) ++
        Enum.map(
          if(s.mdb, do: Mains.Starts.with_status(s.mdb, s.host, "waiting"), else: []),
          &{"main", &1, main_request(&1)}
        )

    {asked, plain} =
      Enum.split_with(waiting, fn {owner, row, _request} ->
        owner == "main" and Question.of(row) != nil
      end)

    questions(s, Enum.map(asked, &elem(&1, 1))) ++ waits(plain)
  end

  defp waits(waiting) do
    for {owner, row, request} <- waiting, row.waited == nil do
      # F-1074: one that waits for an account not kept for the main sessions has no default: its
      # deadline is only when it asks again.
      kept = with {:ok, ["kept_for_mains", at]} <- decoded(row.reason), do: {:kept, at}

      {text, opened, deadline} =
        case kept do
          {:kept, at} ->
            {"#{owner} #{row.name} waits to start: #{Usage.kept_words(at)}. Wait or leave",
             row.created_at, nil}

          _limit ->
            {"#{owner} #{row.name} waits to start until a usage limit's reset at " <>
               "#{iso(row.until)}: wait (the default at #{iso(row.deadline)}) or leave",
             row.updated_at, row.deadline}
        end

      %{
        id: "limit:start:#{owner}:#{row.id}",
        kind: "limit",
        status: "open",
        agent: row.name,
        parent: if(owner == "delegate", do: request.parent),
        project: request.project,
        subagent: nil,
        text: text,
        options: ~w(wait leave),
        opened_at: opened,
        deadline: deadline
      }
    end
  end

  # Move.tla's Asked (F-1093): one prompt per main and refusal, which only an answer acts on.
  # None while a limit prompt of the main's own asks the same, or has been answered: it names an
  # account to move to for the limit that refused this resume.
  defp questions(s, asked) do
    now = div(s.clock.(), 1000)

    for row <- asked,
        %{"to" => to} = question when is_binary(to) <- [Question.of(row)],
        row.waited == nil,
        limit = s.agents |> Agents.get(row.name) |> Agents.unheld(now) |> Agents.limit() || %{},
        limit["move_to"] == nil do
      own = question["own"]

      Map.merge(of(nil), %{
        id: Question.id(row, question),
        kind: "limit",
        status: "open",
        agent: row.name,
        project: row.project,
        subagent: nil,
        text:
          "resume #{row.name} on account #{to}? #{cannot(own, question["why"])}; resume copies " <>
            "its conversation to #{to} and starts it there, wait leaves it stopped until #{own} " <>
            "can run it; unanswered, it waits" <> no_room(to, question["no_room"]),
        options: Question.options(),
        opened_at: question["at"],
        deadline: nil
      })
    end
  end

  defp no_room(_to, nil), do: ""
  defp no_room(to, why), do: ". The last yes was not followed: #{cannot(to, why)}"

  # Why the account runs no session now, in a person's words.
  defp cannot(account, ["allowance", at]) when is_integer(at),
    do: "#{account} has reached a usage limit, which resets at #{iso(at)}"

  defp cannot(account, ["login", "logged_out"]), do: "#{account} is not logged in"
  defp cannot(account, ["not_prepared" | _]), do: "#{account} is not set up"
  defp cannot(account, why), do: "#{account} cannot be used (#{JSON.encode!(why)})"

  defp decoded(nil), do: nil
  defp decoded(reason), do: JSON.decode(reason)

  # A waiting main's request, or none when its kept bytes do not read (F-390): its prompt still
  # shows, so a person can leave it, and `Mains` refuses the row at its deadline.
  defp main_request(row) do
    case Mains.Starts.request(row) do
      {:ok, request} -> request
      {:refused, :unreadable} -> %{project: nil}
    end
  end

  # A waiting delegate's request, or none when its kept bytes do not read (F-391): its prompt
  # still shows, so a person can leave it, and `Delegates` refuses the row at its deadline.
  defp delegate_request(row) do
    case Delegates.Table.request(row) do
      {:ok, request} -> request
      {:refused, :unreadable} -> %{parent: nil, project: nil}
    end
  end

  defp iso(ms) when is_integer(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp logins(%{ldb: nil}), do: []

  # The workstation's own, then each other host's (F-891): one login of one host is one prompt.
  defp logins(s) do
    own = for r <- Logins.Table.refused(s.ldb), do: {"login:#{r.account}", r}
    told = for r <- Logins.Hosts.refused(s.ldb), do: {"login:#{r.host}:#{r.account}", r}

    for {key, row} <- own ++ told do
      fields = %{
        id: "#{key}:#{row.refused_at}",
        kind: "login",
        status: "open",
        subagent: nil,
        text: login_text(row),
        options: ~w(check),
        opened_at: row.refused_at,
        deadline: nil
      }

      Map.merge(of(nil), fields)
    end
  end

  # What agents on other hosts ask or tell a person (F-891).
  defp on_hosts(%{hdb: nil}), do: []

  defp on_hosts(s) do
    for row <- Hosts.shown(s.hdb) do
      {input, cut} =
        if row.input, do: cut_input(row.input, s.tool_input_bound), else: {nil, false}

      fields = %{
        id: "#{row.kind}:host:#{row.id}",
        kind: row.kind,
        status: row.state,
        # A fact of a session that no agent's row names has none.
        agent: if(row.agent != "", do: row.agent),
        subagent: row.subagent,
        host: row.host,
        tool_name: row.tool,
        tool_input: input,
        tool_input_cut: row.cut or cut,
        opened_at: row.opened_at,
        deadline: nil
      }

      Map.merge(of(nil), Map.merge(fields, host_asks(row)))
    end
  end

  defp host_asks(%{kind: "denied"} = row) do
    text =
      "it is not known whether the #{row.tool || "tool"} call that you allowed once on host " <>
        "#{row.host} ran. The allow is used up"

    %{text: text, options: []}
  end

  defp host_asks(%{request: "passed:" <> _} = row) do
    text =
      "a request on host #{row.host} could not be read, and its agent waits for the answer. " <>
        "Look at the agent there, or end it"

    %{text: text, options: []}
  end

  defp host_asks(row) do
    data = %{
      "tool_name" => row.tool || "a tool that could not be read",
      "tool_input" => told(row)
    }

    asks = hold_text("permission", data)
    text = "on host #{row.host}: #{asks.text}"

    case row.state do
      "stale" ->
        %{text: text <> "\nThe request was over. Your answer changed nothing", options: []}

      "unknown" ->
        %{text: text <> "\nIt is not known whether the agent read your answer", options: []}

      _ ->
        %{asks | text: text}
    end
  end

  # A cut input is not JSON any more.
  defp told(%{input: nil}), do: nil

  defp told(row) do
    case !row.cut && JSON.decode(row.input) do
      {:ok, input} -> input
      _ -> {:cut, row.input}
    end
  end

  defp login_text(%{host: host} = row) do
    why = if row.state == "lost", do: "lost in a session: #{row.problem}", else: row.state

    "account #{row.account} is not logged in on host #{host} (#{why}): log it in on that host; " <>
      "this closes once the host reads it logged in"
  end

  # A plan on hold draws "Login expired" too (F-545's new-5), so a lost login may be a lapse.
  defp login_text(%{state: "lost"} = row) do
    "account #{row.account} lost its login in a session (#{row.problem}); its plan may also " <>
      "have lapsed, which looks the same: log it in with bin/caf-login, then answer check"
  end

  defp login_text(row) do
    "account #{row.account} is not logged in (#{row.state}): log it in with bin/caf-login, " <>
      "then answer check"
  end

  # HostDown.tla: each open `host_down` row is one end of one host. Only the function that starts a
  # host knows what a host is, so without it there is nothing to answer.
  defp restarts(%{owners: owners} = s) do
    rows =
      if owners[:restart],
        do: Watch.Table.select(s.wdb, "status = 'open' AND kind = 'host_down'", []),
        else: []

    for row <- rows, %{"host" => host, "last" => last} <- [decode(row.evidence)] do
      text =
        "the link to host #{host} is down: its processes ended too often, or could not start " <>
          "(last: #{last}). It stays down, and its agents run on unheard, until you answer start"

      fields = %{
        id: "restarts:#{host}:#{row.since}",
        kind: "restarts",
        status: "open",
        subagent: nil,
        text: text,
        options: ~w(start),
        opened_at: row.since,
        deadline: nil
      }

      Map.merge(of(nil), fields)
    end
  end

  # A host's name may hold a `:`, and `at` is a number.
  defp host_end("restarts:" <> key) do
    {host, [at]} = key |> String.split(":") |> Enum.split(-1)
    {Enum.join(host, ":"), at}
  end

  # The usage limit's prompts, by the row's step (`Sessions.Limit.prompt/1`); the mains of one
  # account's pool in one prompt (F-416c), and the mains at their account's weekly share (F-1089).
  defp limits(rows) do
    own =
      for row <- rows, l = Agents.limit(row), kind = Limit.prompt(l), l["pool"] == nil do
        fields = %{
          id: "#{kind}:#{row.name}:#{l["until"]}",
          kind: kind,
          status: "open",
          subagent: nil,
          text: limit_text(kind, l),
          options: Limit.options(l),
          opened_at: row.updated_at,
          deadline: l["deadline"]
        }

        Map.merge(of(row), fields)
      end

    own ++ pools(rows) ++ shares(rows)
  end

  # `Share.tla`'s Shown: one prompt per main and crossing, which only an answer acts on.
  defp shares(rows) do
    for row <- rows, entry = Share.shown(row) do
      Map.merge(of(row), %{
        id: "limit:share:#{row.name}:#{row.account}:#{entry["until"]}",
        kind: "limit",
        status: "open",
        subagent: nil,
        text:
          "move #{row.name} from account #{row.account} to account #{entry["to"]}? " <>
            "#{row.account} has used #{trunc(entry["used"])} % of its weekly allowance, which " <>
            "resets at #{DateTime.from_unix!(entry["until"])}; move starts the move, stay " <>
            "leaves it on #{row.account} and asks no more before that reset; unanswered, it stays",
        options: Share.options(),
        opened_at: entry["opened_at"],
        deadline: nil
      })
    end
  end

  # One prompt per account and limit (F-416c, `Limit.tla`'s AnswerAccount): every main whose
  # move to another account is asked, by its row's `pool`, each ticked to move. Its answer is
  # the mains to move, a list of `options`, or "wait", which moves none. Its deadline is the
  # earliest of its mains': past it each goes on where it is (F-441), and none moves (F-1089).
  defp pools(rows) do
    pooled =
      for row <- rows,
          l = Agents.limit(row),
          Limit.prompt(l) == "limit" and is_binary(l["pool"]) and is_binary(l["move_to"]),
          do: {l["pool"], row, l}

    for {pool, members} <- Enum.group_by(pooled, &elem(&1, 0), &Tuple.delete_at(&1, 0)) do
      members = Enum.sort_by(members, fn {row, _} -> row.name end)
      names = for {row, _} <- members, do: row.name
      {_, first} = hd(members)
      to = Enum.map_join(members, ", ", fn {row, l} -> "#{row.name} to #{l["move_to"]}" end)
      [account | _] = String.split(pool, ":")

      text =
        "usage limit (#{first["window"] || "window"}) of account #{account} until " <>
          "#{first["until"]}: move each main ticked (#{to}), or wait for the reset; " <>
          "unanswered, none moves: each goes on at the deadline if its screen reads as an " <>
          "ended turn or its process is gone, else it waits for you; " <>
          "the deadline shown is the earliest of its mains', each main's own on its row"

      Map.merge(of(nil), %{
        id: "limit:account:#{pool}",
        kind: "limit",
        status: "open",
        subagent: nil,
        text: text,
        options: names ++ ["wait"],
        ticked: names,
        opened_at: members |> Enum.map(fn {row, _} -> row.updated_at end) |> Enum.min(),
        deadline: members |> Enum.map(fn {_, l} -> l["deadline"] end) |> Enum.min()
      })
    end
  end

  defp limit_text("limit", l) do
    text =
      "usage limit (#{l["window"] || "window"}) until #{l["until"]}: #{l["why"] || "left to you"}"

    # F-191: a main's limit far from its reset offers the move beside the wait. F-441: one no
    # one answers goes on by itself at its deadline.
    text =
      if is_binary(l["move_to"]),
        do: text <> "; go_on waits for the reset, move moves it to #{l["move_to"]}",
        else: text

    if is_integer(l["deadline"]),
      do:
        text <>
          "; unanswered, it goes on at the deadline if its screen reads as an ended turn " <>
          "or its process is gone, else it waits for you",
      else: text
  end

  defp limit_text("usage_credits", l),
    do:
      "usage limit (#{l["window"] || "window"}) until #{l["until"]}: the account can spend " <>
        "usage credits; stop and wait, or spend (the stop at the deadline)"

  defp of(nil), do: %{agent: nil, parent: nil, project: nil}

  defp of(row),
    do: %{agent: row[:name], parent: Map.get(row, :parent), project: Map.get(row, :project)}

  defp decode(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = data} -> data
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  # An id that is no prompt now: its owner's row is there but settled, or there is none.
  defp gone(s, id) do
    case String.split(id, ":") do
      ["permission", "stream", session | request] when s.sdb != nil ->
        settled_if(stream_request?(s, session, Enum.join(request, ":")))

      [kind, "host", n] when kind in ["permission", "denied"] and s.hdb != nil ->
        settled_if(Hosts.get(s.hdb, int(n)) != nil)

      [kind, n] when kind in ["permission", "denied", "stop_cap"] ->
        settled_if(Intake.Table.rows_by_id(s.idb, [int(n)]) != [])

      ["dialog", agent, _start, _kind] ->
        settled_if(Agents.get(s.agents, agent) != nil)

      ["ask", n] ->
        settled_if(match?(%{kind: "ask"}, Mailbox.Table.get(s.mbdb, int(n))))

      ["restarts", _ | _] ->
        {host, at} = host_end(id)
        where = "kind = 'host_down' AND target = ?1 AND state = ?2"
        row = ["host:#{host}", "host_down:#{host}:#{at}"]
        settled_if(Watch.Table.select(s.wdb, where, row) != [])

      ["remedy", n] ->
        settled_if(Watch.Table.select(s.wdb, "id = ?1", [int(n)]) != [])

      ["limit", "start", "delegate", n] when s.ddb != nil ->
        settled_if(Delegates.Table.get(s.ddb, int(n)) != nil)

      ["limit", "start", "main", n | _question] when s.mdb != nil ->
        settled_if(Mains.Starts.get(s.mdb, int(n)) != nil)

      ["limit", "share", agent, _account, _until] ->
        settled_if(Agents.get(s.agents, agent) != nil)

      ["limit", "account", account, _until] ->
        settled_if(Agents.on_account?(s.agents, account))

      [kind, agent, _until] when kind in ["limit", "usage_credits"] ->
        settled_if(Agents.get(s.agents, agent) != nil)

      ["login", account, _refused_at] when s.ldb != nil ->
        settled_if(Map.has_key?(Logins.Table.rows(s.ldb), account))

      ["login", host, account, _refused_at] when s.ldb != nil ->
        settled_if(Map.has_key?(Logins.Hosts.rows(s.ldb), {host, account}))

      _ ->
        {:refused, :no_prompt}
    end
  end

  defp stream_request?(s, session, request) do
    case Stream.Table.rows(s.sdb, s.host) do
      {:ok, %{rows: folds}} ->
        Enum.any?(folds, &(&1.session == session and Map.has_key?(&1.requests, request)))

      :unread ->
        false
    end
  end

  defp settled_if(true), do: {:refused, :settled}
  defp settled_if(false), do: {:refused, :no_prompt}

  defp int(n) do
    case Integer.parse(n) do
      {i, ""} -> i
      _ -> -1
    end
  end

  # The choice as its owner takes it, checked against what the prompt offers.
  defp choose(%{tool_input: nil, kind: "permission"}, "allow", _who),
    do: {:refused, :input_not_known}

  defp choose(%{refuses: refuses}, label, _who) when is_map_key(refuses, label),
    do: {:refused, {:withheld, refuses[label]}}

  defp choose(%{kind: kind}, "allow", _who) when kind in ["permission", "denied"],
    do: {:ok, :allow}

  defp choose(%{kind: "denied"}, "allow_once", _who), do: {:ok, :allow_once}

  defp choose(%{kind: kind}, "deny", who) when kind in ["permission", "denied"],
    do: {:ok, {:deny, "Denied by #{who}."}}

  defp choose(%{kind: kind}, {"deny", message}, _who)
       when kind in ["permission", "denied"] and is_binary(message) and message != "",
       do: {:ok, {:deny, message}}

  defp choose(%{kind: "stop_cap"}, "go_on", _who), do: {:ok, :go_on}
  defp choose(%{kind: "stop_cap"}, "end", _who), do: {:ok, :end}

  defp choose(%{kind: "dialog", options: options}, label, _who) when is_binary(label),
    do: if(label in options, do: {:ok, label}, else: {:refused, {:bad, :choice}})

  defp choose(%{kind: "ask"}, {:withdraw, reason}, _who), do: {:ok, {:withdraw, reason}}
  defp choose(%{kind: "ask"}, answers, _who) when is_list(answers), do: {:ok, {:answer, answers}}

  defp choose(%{kind: "remedy", options: options}, choice, _who) when is_binary(choice),
    do: if(choice in options, do: {:ok, choice}, else: {:refused, {:bad, :choice}})

  defp choose(%{kind: "login"}, "check", _who), do: {:ok, :check}
  defp choose(%{kind: "restarts"}, "start", _who), do: {:ok, :start}

  # The account's prompt (F-416c): the mains to move, some of those it ticked, each once, or
  # "wait" (none).
  defp choose(%{id: "limit:account:" <> _}, "wait", _who), do: {:ok, []}

  defp choose(%{id: "limit:account:" <> _, ticked: names}, moving, _who)
       when is_list(moving) and moving != [] do
    if Enum.uniq(moving) == moving and Enum.all?(moving, &(&1 in names)),
      do: {:ok, moving},
      else: {:refused, {:bad, :choice}}
  end

  defp choose(%{id: "limit:account:" <> _}, _choice, _who), do: {:refused, {:bad, :choice}}

  defp choose(%{kind: kind, options: options}, choice, _who)
       when kind in ["limit", "usage_credits"],
       do: if(choice in options, do: {:ok, choice}, else: {:refused, {:bad, :choice}})

  defp choose(%{kind: "unreadable"}, choice, _who) when choice in @ways, do: {:ok, choice}

  defp choose(_prompt, _choice, _who), do: {:refused, {:bad, :choice}}
  # F-828: a dialog's and a menu's press take the press options (`press_opts/2`); every other
  # owner's call has its own bound.
  defp hand(owners, %{kind: "dialog"} = prompt, label, who, press),
    do: dialog(owners, prompt, label, [by: who] ++ press)

  defp hand(owners, prompt, act, who, _press), do: hand(owners, prompt, act, who)

  defp dialog(owners, %{agent: agent, id: "dialog:" <> key}, label, opts)
       when binary_part(key, byte_size(key), -5) == ":menu" do
    [_, at, "menu"] = String.split(key, ":")

    case Sessions.answer_menu(owners.sessions, agent, int(at), label, opts) do
      {:refused, {:answered, "unknown"}} -> {:refused, {:status, "unknown"}}
      {:refused, why} when why in [:no_session, :settled] -> {:refused, :settled}
      {:refused, {why, _}} when why in [:answered, :not_running] -> {:refused, :settled}
      other -> other
    end
  end

  defp dialog(owners, %{agent: agent, id: id}, label, opts) do
    [_, _, key, kind] = String.split(id, ":")
    # The id of a start's menu or an added directory names its read, which the answer must
    # still be for (F-206, F-1097).
    opts = if kind in ["start_menu", "add_dir"], do: opts ++ [at: int(key)], else: opts

    case Sessions.answer_dialog(owners.sessions, agent, kind, label, opts) do
      {:refused, why}
      when why == :no_session or elem(why, 0) in [:answered, :not_on_dialog, :shown, :read] ->
        {:refused, :settled}

      other ->
        other
    end
  end

  # The owner takes the answer, in the caller's process; its refusal of a request no longer
  # waiting is the same `settled` as the read's. A stream's request: its fold refuses an
  # answer to a request no longer held.
  defp hand(owners, %{kind: "permission", id: "permission:stream:" <> key}, decision, _who) do
    [session, request] = String.split(key, ":", parts: 2)
    label = if decision == :allow, do: "allow", else: {"deny", elem(decision, 1)}

    case Stream.answer(owners.stream, session, request, label) do
      {:refused, why} when why in [:no_request, :gone, :not_followed] -> {:refused, :settled}
      {:refused, {:request, _state}} -> {:refused, :settled}
      other -> other
    end
  end

  # Another host's (F-891): the order and the row's `answering` are one commit, which a second answer
  # finds. Its outcome is the row's, once the node told it.
  defp hand(owners, %{id: "permission:host:" <> n, host: host}, decision, who) do
    case owners.host_order.(host, &Hosts.decide(&1, int(n), decision, who)) do
      {:ok, []} -> {:refused, :settled}
      {:ok, [_n]} -> {:ok, :stored}
      other -> other
    end
  end

  # A held denial (F-490d): `Refusals` writes and reads back the rule, or tells the agent why
  # not, and answers the hold.
  defp hand(%{refusals: nil}, %{kind: "denied"}, _decision, _who), do: {:refused, :no_refusals}

  defp hand(owners, %{kind: "denied", id: "denied:" <> n, agent: agent}, decision, who) do
    wait = if owners.read_back, do: [wait: owners.read_back], else: []

    case Refusals.decide_held(owners.refusals, who, agent, int(n), decision, wait) do
      {:refused, :not_held} -> {:refused, :settled}
      other -> other
    end
  end

  defp hand(owners, %{kind: kind, id: id}, decision, who)
       when kind in ["permission", "stop_cap"] do
    [_, n] = String.split(id, ":")

    case Intake.answer(owners.intake, int(n), decision, by: who) do
      {:refused, {:not_held, _}} -> {:refused, :settled}
      other -> other
    end
  end

  # Who answered goes on the answer row, which the asker's check reads back (F-468).
  defp hand(owners, %{kind: "ask", id: "ask:" <> n}, {:answer, answers}, who),
    do: Mailbox.answer(owners.mailbox, int(n), answers, by: who)

  defp hand(owners, %{kind: "ask", id: "ask:" <> n}, {:withdraw, reason}, _who),
    do: Mailbox.withdraw(owners.mailbox, int(n), reason)

  defp hand(owners, %{kind: "remedy", id: "remedy:" <> n}, choice, who),
    do: Watch.answer(owners.watch, int(n), choice, who)

  # A check that finds it logged in closes the prompt; one still refused leaves it open.
  defp hand(owners, %{kind: "login", id: id}, :check, _who) do
    # Neither a host's name nor an account's has a `:`; the last part is the refusal's time.
    case String.split(id, ":") do
      ["login", account, _refused_at] ->
        with :ok <- Logins.recheck(owners.logins, account), do: {:ok, :logged_in}

      ["login", host, _account, _refused_at] ->
        {:refused, {:on_host, host}}
    end
  end

  defp hand(owners, %{kind: "restarts", id: id}, :start, who) do
    {host, at} = host_end(id)
    owners.restart.(host, int(at), who)
  end

  # A start's wait is its owner's row: `Delegates` or `Mains` lets one answer in per reset.
  defp hand(owners, %{kind: "limit", id: "limit:start:" <> key} = prompt, choice, who) do
    answer =
      case String.split(key, ":") do
        ["delegate", n] when choice == "leave" ->
          leave(owners, prompt, int(n), who)

        ["delegate", n] ->
          Delegates.answer_wait(owners.delegates, int(n), choice, who)

        ["main", n] ->
          Mains.answer_wait(owners.mains, int(n), choice, who)

        # F-1093: a yes names the account the person read.
        ["main", n, to, _at] ->
          said = if choice == "resume", do: {choice, to}, else: choice
          Mains.answer_wait(owners.mains, int(n), said, who)
      end

    case answer do
      {:refused, why} when why in [:settled, :no_start] -> {:refused, :settled}
      {:refused, {:no_delegate, _name}} -> {:refused, :settled}
      other -> other
    end
  end

  # Each main the account's prompt lists takes its own answer through `Sessions` (F-416c): a
  # ticked one "move", the others "go on", which waits for the reset. Answers each one's.
  defp hand(owners, %{id: "limit:account:" <> _, ticked: names}, moving, who) do
    answers =
      for name <- names, into: %{} do
        choice = if name in moving, do: "move", else: "go_on"
        {name, Sessions.answer_limit(owners.sessions, name, "limit", choice, who)}
      end

    {:ok, %{moving: moving, answers: answers}}
  end

  defp hand(owners, %{id: "limit:share:" <> crossing, agent: agent}, choice, who) do
    [_agent, account, until] = String.split(crossing, ":")
    Sessions.answer_share(owners.sessions, agent, {account, int(until)}, choice, who)
  end

  defp hand(owners, %{kind: kind, agent: agent}, choice, who)
       when kind in ["limit", "usage_credits"],
       do: Sessions.answer_limit(owners.sessions, agent, kind, choice, who)

  # F-503c: a way out of an unreadable screen. `end` is the agent's end by its kind: a
  # delegate's as its parent's fix, a main session's the operator's, whose app this is.
  defp hand(owners, %{kind: "unreadable", agent: agent, id: id} = prompt, way, who) do
    at = id |> String.split(":") |> List.last() |> int()

    case way do
      "end" -> end_agent(owners, prompt, who)
      _way when is_binary(prompt.parent) -> delegate_way(owners, prompt, way, who)
      "redraw" -> unreadable_way(owners, agent, at, :redraw, who)
      "interrupt" -> unreadable_way(owners, agent, at, :interrupt, who)
    end
  end

  # F-569: a leave refuses the waiting row, as its parent's `end` of it does, so it claims the
  # state that `end` claims (`fix_state/3`'s waiting row). A `wait` moves nothing that state
  # holds, so a claim of it would refuse the parent's end until the reset: it takes none.
  defp leave(owners, %{parent: parent, agent: agent}, id, who) do
    by = %{
      state: fn -> Delegates.fix_state(owners.delegates, parent, agent) end,
      check: &if(&1[:id] == id, do: :ok, else: {:refused, :settled}),
      fix: fn _state -> Delegates.answer_wait(owners.delegates, id, "leave", who) end
    }

    with {:ok, %{done: done}} <- Acts.fix(owners.acts, who, agent, "leave", by), do: {:ok, done}
  end

  # A delegate's way out is the `answer` fix MCP takes on its prompt (F-503c), claimed as one.
  defp delegate_way(%{delegates: nil}, _prompt, _way, _who), do: {:refused, :no_delegates}

  defp delegate_way(owners, %{parent: parent, agent: agent, id: id}, way, who) do
    case delegate_fix(owners, parent, agent, who, "answer", {:answer, id, way}) do
      {:refused, why} when why in [:no_session, :settled] -> {:refused, :settled}
      {:refused, {:not_running, _}} -> {:refused, :settled}
      other -> other
    end
  end

  defp check_filter(filter) when is_list(filter) do
    ok? =
      Enum.all?(filter, fn
        {key, name} when key in [:agent, :subtree] -> is_binary(name)
        {:kind, kind} -> kind in @kinds
        {:hidden, hidden} -> is_boolean(hidden)
        _ -> false
      end)

    if ok?, do: :ok, else: {:refused, {:bad, :filter}}
  end

  defp check_filter(_), do: {:refused, {:bad, :filter}}

  defp unreadable_way(owners, agent, at, way, who) do
    case Sessions.answer_unreadable(owners.sessions, agent, at, way, by: who) do
      {:refused, why} when why in [:no_session, :settled] -> {:refused, :settled}
      {:refused, {:not_running, _}} -> {:refused, :settled}
      other -> other
    end
  end

  defp end_agent(%{mains: nil}, %{parent: nil}, _who), do: {:refused, :no_mains}

  defp end_agent(owners, %{parent: nil, agent: agent}, _who),
    do: Mains.end_main(owners.mains, agent)

  defp end_agent(%{delegates: nil}, _prompt, _who), do: {:refused, :no_delegates}

  # F-561 (`Claim.tla`'s NoClaim), F-569 (`DelegateClaim.tla`): a person's act on a delegate is
  # the claimed act MCP's tools take, `Acts.fix/6` on `fix_state/3`'s state, so it and any
  # other act on that state refuse each other while one is in flight.
  defp end_agent(owners, %{parent: parent, agent: agent}, who),
    do: delegate_fix(owners, parent, agent, who, "end", :end)

  defp delegate_fix(owners, parent, agent, who, act, fix) do
    by = %{
      state: fn -> Delegates.fix_state(owners.delegates, parent, agent) end,
      check: &Delegates.fix_check(fix, &1),
      fix: &Delegates.fix(owners.delegates, parent, agent, fix, &1)
    }

    # F-631: an end takes over an earlier end of its state that acted but was not confirmed.
    opts = if fix == :end, do: [over: :unverified], else: []

    with {:ok, %{done: done}} <- Acts.fix(owners.acts, who, agent, act, by, opts),
         do: {:ok, done}
  end

  defp filtered(all, filter, rows) do
    Enum.reduce(filter, all, fn
      {:agent, name}, ps ->
        Enum.filter(ps, &(&1.agent == name))

      {:kind, kind}, ps ->
        Enum.filter(ps, &(&1.kind == kind))

      {:hidden, hidden}, ps ->
        Enum.filter(ps, &(&1.hidden != nil == hidden))

      # A start that waits has no agent row yet: its parent places it (F-196).
      {:subtree, name}, ps ->
        tree = subtree(rows, name)
        Enum.filter(ps, &(&1.agent in tree or (&1.parent != nil and &1.parent in tree)))
    end)
  end

  # The agent and every agent under it, by the rows' parent edges.
  defp subtree(rows, name) do
    children = Enum.group_by(rows, & &1.parent, & &1.name)
    walk([name], children, MapSet.new())
  end

  defp walk([], _children, seen), do: seen

  defp walk([name | rest], children, seen) do
    if MapSet.member?(seen, name),
      do: walk(rest, children, seen),
      else: walk(Map.get(children, name, []) ++ rest, children, MapSet.put(seen, name))
  end
end
