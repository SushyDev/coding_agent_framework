defmodule CodingAgentFramework.Mailbox do
  @moduledoc """
  Every delivery (`docs/design.md`, "Delivery", "Agents working together", "Messages";
  `model/tla/Delivery.tla`): a message, the app's word, a delegate's brief and its word to go on
  after a resume, a reply, the framework's notice in a reply's place, and the report, which is
  the reply to the brief. Each is one row of `Mailbox.Table`, with one mark and one settle; only
  the transport differs (`Mailbox.Transport`). The caller's supervision tree starts one per
  host, with no name:

      {:ok, mailbox} = Mailbox.start_link(db: db, grants: grants, stream: stream,
        sessions_db: db, host: "laptop")
      Mailbox.message(mailbox, "app-main", "app-unit-review", "Rebase on main first.")
      #=> {:ok, {:queued, 1}}

  **Stored first.** A message is checked by `Grants.may_message?/3`, then stored `queued`
  before anything else. `Delegates` stores a delegate's brief (`brief/5`) before it starts it,
  the word to go on (`go_on/4`) before it resumes it, and its report (`report/6`) once its turn
  ended.

  **The mark.** Per addressee, while no row to it is `sending`, the first `queued` row (one made
  due again first, then the oldest) is marked `sending` with its transport and the process it
  is for, then handed on. A refusal undoes the mark; an unknown answer keeps it for the
  evidence. The hand-on runs in a task of its own, whose answer comes back as a message, so
  `message/5`, `status/3` and every other call answer while a write (a typed one takes seconds)
  runs; the row is `sending` meanwhile and no evidence settles it until the answer is in
  (`Delivery.tla`'s `hand`). The transport is the addressee's:

  - `stream`, for a headless delegate (its agent row, read through `Sessions.Agents`): only
    into an ended turn of its current process (`Stream`'s fold idle, live, no end marked, its
    agent row
    `running`), written through `Stream` under the row's uuid; the first row to a new process
    is marked before its start (`launch/4`, `via: :stream`) and written by the start right
    after its hold, since the process writes its init only after it read a line (F-152). A text
    whose line is longer than `Stream.Line.max_message/0`, its rides included, is written to
    the agent's due directory as a typed row's is below, and the line names that file (F-1026).
    While the file can't be written the row stays `queued`, and only a timer tries again
    (5 s). With no `home:` a row too long by itself is `undelivered`, and its sender is told;
  - `call`, for a report an `end` takes at once (`take_report/4`), and
    for a reply or a notice a waiting `run_delegate` takes (`await/4`), only before the
    call's deadline; `told/3` settles it, and the end of the process that waits makes it due
    again;
  - `waiter`, for an interactive session (any agent row not headless), when `Mailbox` was
    given `intake:`: only while its row is `running` and `Intake` holds a waiter for it, into
    an ended turn or queued by Claude Code into a running one, handed to `Intake.deliver/5`
    with the row's uuid on a last line (`Transport.Waiter`). `{:ok, :sent}` keeps the row
    `sending`: the session's transcript, read through `transcripts:` at the account's
    directory (`accounts:`), settles it, or `take_bound:` ms (10 s by default) with no line
    makes it due again. With no waiter its rows stay `queued`, `attempt` `:no_waiter`, until
    `Intake`'s waiter cue;
  - `typed`, for an interactive session with no waiter held, when `Mailbox` was given `inlet:`
    (with `registry:`, `transcripts:` and `accounts:`): only while its row is `running` and its
    session file reads idle, or `shell` (its turn ended with a background command still
    running, which may never end: F-406), handed to `Inlet.type/4` with the row's uuid at its end
    (`Transport.Typed`), which pastes it, any number of lines, into a tmux buffer named for the
    row's uuid (F-279). The `Inlet` reads the turn again in its own step, with the screen as
    the session's recorded release draws it, and pastes only into an ended turn with an empty
    box. The transcript settles it, as a waiter's row. A row past the paste's bound
    (`Transport.Typed.bound/0`) is written whole to `<home>/due/<agent>/<id>.md`
    (`Sessions.due_dir/2`, which each start of the agent may read by `--add-dir`),
    and the line pasted names that file in backticks, framed with the row's sender
    (`Transport.pointer_line/2`, `Transport.Typed.pointer/2`, F-172). A row whose text the
    `Inlet` refused (a control character other than newline and tab), one too long with no
    `home:`, or one the `Inlet` refused on its session's screen (a pane it cannot read, F-540),
    is not typed again: it waits for a waiter (F-240, `Delivery.tla`'s `Wake`, `WaitBound` and
    `ScreenRefused`; `Transport.Typed.stuck?/1`). Before its screen refusal, the `Inlet` sends one
    redraw key; a write the pane is still unrecognized after is unknown (F-548, `ScreenUnknown`),
    and the agent's unreadable prompt opens (`Sessions.unreadable/3`, F-503c). With the session
    idle and no waiter held, the wake line, `[framework] a
    message is waiting for you. [wake <uuid>]` (`Transport.Typed.wake/1`, the row's uuid in a
    mark that is never a delivery's), is typed once in its place, its mark (`woke_at`) written
    before its keys: that turn's end brings a waiter, which carries the row whole. `wait_bound:`
    ms (10 minutes by default) from the wake line's
    mark with no waiter, the row is `undelivered`, `attempt` `["wait_bound", refusal]`, never
    sent, and its sender gets a notice, ``undelivered: message <id> to <agent>, after <n> s``.
    Rows go in order per addressee, one in flight, so the rows behind it wait as long and no
    longer.

  - `launch` (F-137), for the first row to an interactive session's new process: marked by
    `launch/4` before the start that carries it as its prompt, told the start's answer by
    `launched/3` (refused, due again), and settled by the transcript's user line with its mark
    (`Transport.Launch`), in the session the start made: from the offset the mark read when it
    is the session the agent row named then (a resume), else from its first byte (F-282). A row
    longer than the workstation's argument carries
    (`ClaudeCLI.prompt_max/1`) is written to the agent's due directory as a typed row's is, and
    the prompt is one line naming that file (`Transport.Launch.pointer/2`, F-155). A mark whose
    caller lost its answer is undone by that caller's next call (`launch_lost/4`); a mark is read
    by no evidence until the start's answer and no longer than the start's deadline, past which,
    with no agent row, a brief ends and any other row is due again (F-284). A brief's launch row
    is `delivered` once `Delegates` stored the report under its uuid, whatever the transcript's
    window shows (F-440).

  - `tool_context` (F-458), for a row stored with `mode: :now` while the addressee's turn runs:
    `Intake` asks `tool_context/6` as it answers a held `PostToolUse` of that turn's session,
    and the rows open to it go in as that answer's `additionalContext`, each framed as a
    waiter's row, in order, as many as fit. They are marked `delivered` in one write before `Intake` writes
    its answer, so a row goes in at most once. A turn that ends with no tool call leaves them
    `queued`, and the next turn's transport takes them as any row; to an idle session a `now`
    row goes as any row.

  Without `intake:` or `inlet:` a main session's rows stay `queued`, `attempt` `:no_delivery`,
  unless a call takes them.

  While a move of the addressee is under way (`Sessions.Agents.moving?/1`, F-133), no row is
  marked by the stream or the waiter: its rows stay `queued` and go to the process the move
  resumes, and a waiter row is settled against the transcript of the account the agent row
  names, after the resume the copy. A waiting call still takes its answer, since the drain waits
  for it.

  While the addressee is `limited` and its usage limit's reset has not passed (F-185,
  `Sessions.Agents.unheld/2`, `Boxes.tla`'s `NoRowIntoLimit`), no row is marked either: a row
  handed in would start a turn into the limit. Once the reset passed, its turn is read as any
  row's, and its rows go into its ended turn.

  While an interactive addressee's look recorded its screen logged out (`Agents.logged_out/1`,
  F-563) and `marked:` does not read its account unmarked, no row is marked either (F-582,
  `Login.tla`'s Type). A check that clears the mark is cued on `logins:<host>`, and the rows go
  in at that cue: the `Inlet` types into the logged-out screen once `logged_out:` reads the line
  recorded and the mark cleared, and the turn's own request takes up the new login (F-571's
  new-1). Nothing is typed into the pane to log it in. A pass reads each such account's mark once,
  outside the Mailbox's process. A mark that does not answer (`{:unknown, _}`) holds the rows too,
  and a pass 5 s later reads it again (F-881). A refusal holds them with no such pass.

  While a finished delegate's seat is not held (F-301, `delegate:`, `Delegate.tla`'s `Gated`), no
  row to it is marked either: its lease was released, and a row handed in would start a turn
  with none. The seat is read in the step that marks. Its rows stay `queued` until `Delegates`
  is granted a lease for its next turn.

  **No row stays open for ever** (F-440, `Delivery.tla`'s `Expire`, `OpenSettles` and
  `ToldOnlyIfNotIn`). A row still `queued` `deliver_bound:` ms after it was stored (an hour by
  default) is `undelivered` once no process of its addressee runs (one that the app let wait has that
  hour from its latest time on, F-1104): the agent row is gone, not
  `running`, or names no process. While the addressee's process runs, its rows never expire
  (F-458, `AliveNeverExpires`): a turn that works for hours gets them by a tool call's context or
  at its end. A row `sending` shows a sign of going in, so it is never given up on: a launch
  row while its start's process lives, a stream row written to its process, a waiter's or a
  typed row while the take bound runs or its `enqueue` line is there. Its transport makes it
  `queued` again once that sign is gone, and the bound takes it then. An expired row's
  `attempt` is `["deliver_bound", %{"status", "via", "attempt"}]`, the row as it was then. Each
  sender gets one notice per pass from `"framework"`, with a key of its own and no `reply_to`,
  naming its rows: ``undelivered after <n> s: message <id> to <agent>, …``. The
  operator gets one for each row, which `reply/2` finds. A reply that comes
  later still lands. A reply, a notice or an answer tells no one. A row a hand-on holds waits
  for that answer, and is read again five minutes later. The first pass after a start expires
  every row past its bound, after settling the launch rows whose reports were stored.
  A quiet row is not given up on by the bound.

  **Quiet rows** (F-488, `Delivery.tla`'s `Rides`). A row sent with `wake: false` is never
  handed on by itself, so it starts no turn. The next waking row to the same addressee carries
  it, by any transport but `call`: its text goes ahead of that row's, with its own delivery
  mark, in the order the rows are picked. It is marked `sending`, `via` `"ride"`, `at` that
  row's id, and settles as that row settles: delivered, `unknown`, or else due again in its
  place (F-638). A quiet `now` row is also taken by a tool call's context (F-591). It asks for
  no answer and holds no end (`open_to/3` leaves it out while `queued`).

  **News** (F-1033, `Delivery.tla`'s `NewsDue`). The framework stores some rows to a parent as
  news: they ask nothing and tell of no failure. News rides as a quiet row does, with its full
  text. Once `news_bound:` has passed since its store, a pass makes it a waking row, which carries
  what else is due. The row holds both, so a restart loses nothing. Unlike a quiet row it goes in
  by itself in the end, so it holds its addressee's end, and no call waits behind it. Two rows are
  news (`Owed.tla`): a reply whose turn ended with background work open, while the word that tells
  the end of that work is owed (`word/5`), and that word, when a message of the delegate's own has
  woken the parent since its request went in. News that stands for a waking row, by carrying or
  superseding it, is a waking row.

  **News with its own latest time** (F-1104, `ReportWaits.tla`). The embedding app can say of a
  delegate's turn that what it hands up may wait (`Delegates.report_waits/3`). The report, a reply
  and a word of that turn are then news until the time the app gave, in place of `news_bound:`. An
  error, a notice and the delegate's own message wake as always. `wake_news/4` takes the word back.

  **One turn for every row due** (F-638, `Delivery.tla`'s `AllInOneTurn`). A mark carries
  every other row due to its addressee the same way, waking or quiet, so N rows due cost the
  agent one turn, not N. The text keeps the pick's order, each row with its own mark, the
  carrier's mark last. A pointer to a file names each ride's mark too. A waking message that
  rode is answered by the turn it went in with: a headless turn's result, which names only its
  carrier, answers each ride whose `at` is that carrier. While a brief or a word to go on is
  due, or carries, only the quiet rows ahead of it ride, as before: that turn is the report's.

  **Answers.** A delivered message's turn ends with a `result` that names its uuid; that
  result's text is stored as a reply from the delegate to the message's sender (to its parent,
  the sender of its brief, for a message from `framework`), `reply_to` the message's uuid, with
  the result's `subtype` and `is_error`. When the process ended during the message's turn with
  no result, a notice from `"framework"` says so in its place. The table's unique `reply_to`
  lets in one answer per row. An interactive delegate's turn writes no result: `Delegates` reads
  the answer from its transcript and stores it through `answered/5`, under the same key
  (F-257). The answers to a brief or a word to go on are `Delegates'`: it
  decides between a finish, a resume and a second kill, and hands the report here.

  **Asks.** An agent asks a person through `ask/4`: a row from it to the operator, kept for the
  app and never delivered, read by `open_asks/2` and `asked/3`. The app answers through
  `answer/4`: a row from the operator to the agent that asked, under the ask's uuid, delivered
  as any row is (`Team.tla`'s `Ask`, `Answers`). A person who dismisses the ask in the app
  withdraws it (`withdraw/4`, F-172): a row under the same key that tells the agent why, so an
  answer and a withdrawal race to one settle (`Prompt.tla`'s `AnswerNow`, `WithdrawNow`).

  **An agent on another host** (F-929, `HostMail.tla`; `hosts:`). A row to it goes as an order on
  its host's link, `via` `host`, with the rows due behind it in one text (`Transport.Host`). It
  goes while a run of the agent lives there. That host holds the order until the turn has ended.
  The link's word settles the row: `done` delivers it. `refused` makes it due again, first, for
  another run only. While the run that refused it lives, the row and those after it wait, and the
  deliver bound counts. `unknown` is told to the sender, and the row is never sent again; a word
  that comes later still settles it, and is told too. Each row `sending` for `held_bound:` with no
  word tells its sender once that it is on its way.

  A pass looks at the rows that are due or `sending`, and at those with a word past its cursor
  (F-972): a row that is settled costs nothing until its host says more. The cursor is in memory. A
  start takes the highest number first and then looks at every row once.

  Its answer is the report of the turn that names it (F-931, `HostReply.tla`), stored as any reply
  is, for each message that went in that text. A pass reads the turns that its cursor has not passed,
  in the order they came. It passes a turn that answers no message, as one of the agent's own, and
  stores nothing: `Delegates` reads those for itself. When the message's run is over with no answer,
  its sender is told. `exited` is certain, so that notice takes the reply's place. Any other end is
  not, and a reply that comes later still reaches the sender. A run that was given up is such a one:
  its reply says so, names no head, and so puts aside no other row (F-642).

  **Ended.** Once a delegate's session ended for good (its `end_session` went in and its
  process is gone, or its agent row says it ended), or its start was refused (`ended/3`), its
  `queued` rows are settled `ended`.

  **Withdrawn** (F-1099, `Delivery.tla`'s `Withdraw`). The sender of a message may take it back
  while it is `queued` (`withdraw_message/4`). Its row is then `withdrawn`, for good. It is no
  failure, so no one gets a notice. This is a `status`; the `kind` `withdrawn` is an ask's
  (`withdraw/4`).

  **A carrier that does not arrive** (F-965, `Carried.tla`). When a row that carries others ends
  `undelivered` or `ended`, or a newer head supersedes it, the rows it carried are taken up in the
  same transaction (`Table.free/2`): one of them is due in its place, so its text goes once. With
  the addressee gone for good that one ends too. A carrier that rests `unknown` may have arrived,
  so its rows stay `carried`. When another host says that a carrier was read after all, a row due
  in its place that did not go yet is carried again.

  It reads every open row again at its start, at each `cue/2` (of `Stream`, `Sessions`,
  `Delegates`, `Transcripts` and `Intake`'s waiters, as `reads/0` declares; a waiter row's
  transcript only on the last two) and at a waiter row's take bound; after each write
  `notify` gets `%{topic: "mailbox", ids: [id]}`, and `ids: []` when a call's wait ended with no
  row, which a move's drain waits on (F-798).

  **A settle never holds a call** (F-289, `Delivery.tla`'s `Read`, `Apply`). A pass reads the
  other parts (`Stream`, `Acts`, `Intake`, `Registry`, the transcripts) in a task of its own,
  and its answer is applied here to the table as it is then: a row's evidence decides only
  while the row is as it was read. One pass reads at a time; the cues meanwhile make one more
  after it. So every call answers within this process's own step, which writes only its table
  (a resume's `launch/4` once its session's offset is read, from `Transcripts`' memory).
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.{Acts, Grants, Inlet, Intake, Registry, Sessions, Store}
  alias CodingAgentFramework.Stream
  alias CodingAgentFramework.{ClaudeCLI, Programs, Transcripts, Widget}
  alias CodingAgentFramework.Sessions.{Agents, Due, Hosts, Turn}
  alias CodingAgentFramework.Mailbox.{Ask, Quoted, Table, Transport}
  alias CodingAgentFramework.Stream.Fold

  @step 5_000
  # How soon a message that met a busy store is sent again while no cue comes (F-810): a
  # `sending` row holds back a move and a handover of its agent all that time.
  @repay 5_000
  # The most a mark for a host carries in one text (F-929): a quarter of the link's longest line,
  # which `Mailbox` does not read. A row longer than that goes alone.
  @host_room 262_144
  # The same for a `now` mark (F-937), in bytes: what a tool call's hook takes. With more in its text
  # no hook could take the order, and the message would wait for the turn's end.
  @host_now_room 10_000
  # What makes a row of an order due again for any run, also the one it was marked for.
  @off_carrier [status: "queued", via: nil, at: nil, sent_at: nil, run: nil]
  # The turns of other hosts that one pass takes (F-931), each a report of 128 KiB at most. A host that
  # was away for a night has many, and a call waits for no more than these.
  @turns 20
  @host_turns "host_turns"
  # The words of other hosts that one pass takes (F-972), each two reads of a row.
  @words 100
  # A pass's reads (F-835): each row's evidence and each addressee's look is its own task, at
  # most `@readers` at once. Each call in it has its own `@step`, and a look or a `now` row's
  # evidence makes at most two calls in sequence, so a read is killed only once it ran past
  # both: `@read_bound`.
  @readers 4
  @read_bound 2 * @step + 1_000
  # The take bound (`docs/design.md`, "Delivery"): Claude Code 2.1.322 writes the `enqueue`
  # line within about a second of the waiter's answer (measured for F-127).
  @take_bound 10_000
  # How long after its take a `now` row no hold settled is `unknown` (F-458, `Delivery.tla`'s
  # ToolContextTimeout): past any hold's deadline, which Intake keeps under 8.5 s, so a hold that
  # still holds the row never meets it.
  @tool_context_bound 10_000
  # The Inlet's typed write: its reads, the keys, and the box seen before the Enter.
  @inlet 10_000
  # A switch's write: the typed write, then a `/model`'s look for its "Switch model?" dialog
  # and the press (F-796).
  @switch_inlet @inlet + Inlet.switch_press(Inlet.see())
  # How long a row the Inlet refused waits for a waiter (F-240): long enough for a person's turn
  # under way to end and start one. Not measured.
  @wait_bound 600_000
  # How long a row may stay `queued` (F-440): past it the row is `undelivered`. Long enough for
  # a delegate's turn under way to end and take a row. Not measured.
  @deliver_bound 3_600_000
  # F-503b: how long a row may wait before its sender is told why, and `held/2` names it on the
  # agent's line. Short against the deliver bound, so a sender hears long before it.
  @held_bound 120_000
  # F-1033: how long news waits for a row to ride before it wakes. Decided, not measured.
  @news_bound 900_000
  # How soon a row past its bound that a hand-on holds is read again, as `Limits`' `look_after:`.
  @held_again 300_000
  # A typed command's: its reads, its keys, and its result line (F-233).
  @reload 15_000
  # How long a reload waits, once it passed a waiter, for the turn and the screen to read idle
  # (F-241). The pass ends the hold at once and the turn had already ended, so this is a margin.
  @hold 5_000
  # How often that wait reads them again.
  @look 100
  # A switch's bounds (F-356): how long it waits for a turn under way to end with nothing typed,
  # how long its read-back waits for a draw that names the new value, and how recent a reading
  # must be to answer a switch to the value in force with nothing typed. Not measured.
  @switch_wait 60_000
  @read_back 10_000
  @fresh 30_000
  # How often the wait reads the turn again, in this process's step: each read is a Registry read.
  @switch_look 250
  # How long a resume's launch waits for its session's offset (F-289): well within the launch
  # call's 5 s, so the call answers in its bound even while `Transcripts` reads a slow file.
  @offset 2_000
  # The sender of a notice and of the words to go on; no agent has this name, as an agent's
  # name holds its project's.
  @framework "framework"
  # A message's `ref` (F-449): a unit or record key, in the shape of an agent's name.
  @ref ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/
  # The most uuids one `widgets/4` call reads.
  @widgets_max 1_000

  @doc """
  Starts a `Mailbox`. Options: `db:`, `grants:`, `stream:` and `host:` (where the delegates
  run), `sessions_db:` (the file of `Sessions`' table, read through `Sessions.Agents`), and
  optionally `notify:`; for the
  waiter transport, `intake:` with `transcripts:` and `accounts:` (an `Accounts`), and
  `take_bound:` (ms, 10 000 by default); for the typed transport, `inlet:` with `registry:` (the
  host's `Registry`), `transcripts:` and `accounts:`, and `home:`, the framework home `Sessions`
  was given, whose due directories carry a row too long to type or to launch with, and
  `wait_bound:` (ms, 600 000 by default: how long a row the `Inlet` refused waits for a
  waiter); `deliver_bound:` (ms, 3 600 000 by default: how long a row stays `queued`, F-440);
  `tool_context_bound:` (ms, 10 000 by default: how long after its take a `now` row no hold settled
  is `unknown`, F-458; it must exceed `Intake`'s `tool_deadline:`);
  `held_bound:` (ms, 120 000 by default: how long a held message waits before its sender is told
  why, once, F-503b); `read_bound:` (ms, 11 000 by default: how long one of a settle pass's
  reads may run before it is killed, F-835);
  `os:`, the
  workstation's operating system (`Programs.os/1`, this VM's own by default), whose argument
  limit (`ClaudeCLI.prompt_max/1`) bounds a launch's prompt; `frame:`, a function that frames a
  row's text with its sender (`frame/1` by default, F-170); `acts:`, the instance's `Acts`,
  whose forced end of an agent settles its rows left `sending` at `Mailbox`'s own settle
  (F-172; without it only `ended_while_sending/3` settles them); `delegate:`, a function of an
  agent's name that answers its latest `Delegates` row, `%{status, report, seat, seated}`, or
  nil (`Delegates.Work.delegate/2`): `seated` says whether a row may go in to it now (F-301),
  and a send and a pass read the rest (F-639); with none, every row may go in, and only an
  agent row's end refuses a send; `marked:`, a function of an account that answers
  `Logins.marked/3`'s `{:ok, boolean}` (F-582; without it, a row to a session whose screen
  reads logged out waits until a look reads another screen); `sessions:`, the host's `Sessions`, which writes a switch's
  confirmed model or effort on the agent row (`set_model/4`, `set_effort/4`), with that switch's
  bounds in ms, `switch_wait:` (60 000), `switch_read_back:` (10 000) and `switch_fresh:` (30 000),
  which a config's `parts` may set; `notify_asks:` (true by default), whether an ask has its
  asker's main session push it to the operator's phone (`ask/4`, F-483), which `parts` may set
  too; `news_bound:`, the ms news waits for a row to ride before it wakes its addressee by itself
  (900 000 by default, F-1033), which `parts` may set; and `hosts:`, for agents on other hosts (F-929; without it every agent is here), a map of two
  functions. `home:` takes an agent's name and answers `:here`, `{:host, host, fence}`, or `{:unknown,
  reason}`, which leaves its rows `queued` with no bound. The reason `:starting` is for a start that
  still waits. After `{:removed, host}` its queued rows end, and each sender is told that the host was
  removed and the message was not sent. It is asked often, so it must be one short read.
  `order:` takes a host and an order for `Sessions.Hosts.orders/3`, and answers as `Link.write/2`
  does. It runs in a task, never in this process.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `mailbox`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(mailbox)

  @doc """
  The sender's frame on the text an agent reads (F-170): every row but a brief and a word to go
  on, which are the delegate's own first prompt, names whose it is, so a main session with
  several delegates always knows. `row` is `%{from: name, kind: kind, to: name, text: text}`:
  `kind` is `"message"`, `"reply"`, `"report"` (the answer to a brief), `"notice"` or
  `"answer"` (a person's answer to an ask), and `from` the agent the row is from, or for the
  framework's notice in a reply's or a report's place, the agent whose row it answers; and
  optionally `account`, the sender's account, which `Mailbox` reads from the sender's agent row
  (F-188's new-3), and `head`, the head a delegate's worktree had as its report or reply was
  stored, its first 12 characters shown (F-642), so an app that runs agents on several accounts
  needs no frame of its own. The
  frame is a first line of its own, `From <name> (<kind>):` or `From <name> on <account>
  (<kind>):`, or for a one-line text the start of that line, so a short typed row stays one
  line. An app's `frame:` answers the text in its
  place: a non-empty string, or the row is not handed on (`attempt` `{:bad, :frame}`). The
  delivery mark goes after the framed text, so each row is still settled by its own uuid line.

      iex> CodingAgentFramework.Mailbox.frame(%{from: "app-api", kind: "report", to: "app-main",
      ...>   text: "Done.\\nAll tests pass."})
      "From app-api (report):\\n\\nDone.\\nAll tests pass."
      iex> CodingAgentFramework.Mailbox.frame(%{from: "app-main", kind: "message", to: "app-api",
      ...>   text: "Rebase first."})
      "From app-main (message): Rebase first."
      iex> CodingAgentFramework.Mailbox.frame(%{from: "app-api", kind: "reply", to: "app-main",
      ...>   text: "Yes.", account: "work"})
      "From app-api on work (reply): Yes."
      iex> CodingAgentFramework.Mailbox.frame(%{from: "app-api", kind: "reply", to: "app-main",
      ...>   text: "Green.", head: "9f3c2a1b7d4e5f60"})
      "From app-api (reply, head 9f3c2a1b7d4e): Green."
  """
  @spec frame(map) :: String.t()
  def frame(%{from: from, kind: kind, text: text} = row) do
    on = if is_binary(row[:account]), do: " on #{row.account}", else: ""
    at = if is_binary(row[:head]), do: ", head #{String.slice(row.head, 0, 12)}", else: ""
    label = "From #{from}#{on} (#{kind}#{at}):"
    if String.contains?(text, "\n"), do: label <> "\n\n" <> text, else: label <> " " <> text
  end

  @doc """
  Sends `text` from agent `from` to agent `to`: `{:ok, {:queued, id}}` once its row is stored,
  or `{:refused, reason}` with no row (`Grants`' reason, or `{:bad, :message}`).

  A message no process of its addressee will take is refused at send, so its sender learns at
  once what to do next (F-556, F-639, `Delegate.tla`'s MessageRefused and NeverUnreached).
  `{:ended, said}`: its agent row ended, with no later start's brief stored since, or it is a
  delegate finished or failed whose agent row is `stopping` or free (its end is under way, or
  its process exited; such a delegate is never resumed). `{:finished, said}`: a message with
  `wake: false` to a finished delegate whose seat is closing or free (F-301), with no waking
  row to it: nothing would carry it, and the delegate ends by itself while quiet. `said` is
  `%{status: status, report: report, session: session, next: text}`: `status` and `report` are
  the delegate's last `Delegates` row's status and its report's state (`taken`, `held`,
  `unreported`; nil with no such row, where `status` is the agent row's), `session` is the
  agent row's status, and `next` says what to do: start it again, or send with wake true. A
  message to a finished delegate that wakes it is stored, and takes it up again.
  `{:on_host, host}`: the tree has the agent on another host, and `hosts:` says that its mail stays
  here, so nothing would carry it (F-891).

  A row stored before its addressee's process ended, which it never took, is written `ended`
  at once, and its sender gets a notice from `"framework"` first: ``not delivered: message
  <id> to <agent>: <why>, …``, under a key of the row's own. Option `:key`: a
  string the sender chose; a message sent again from the same sender to the same recipient
  under the same key stores no second row and answers `{:ok, {:queued, id}}` with the first
  row's id, so a sender that got `{:unknown, _}` can send again safely. A key is per sender and
  recipient: the same key to another agent, or from another sender, is another message, and it
  never meets a `notify/4` key.

  Option `:ref`: the unit or record key the message is about, as its sender names it (at most
  64 bytes: a letter or digit, then letters, digits, `_`, `.` or `-`), else `{:refused, {:bad,
  :ref}}`. Option `:quiet`: a boolean, true for a message its sender marks quiet, such as a
  progress report, else `{:refused, {:bad, :quiet}}`. Both are stored on the row and carried in
  its widget (`widgets/4`); neither changes how it is delivered (F-449).

  Option `:mode` (F-458): `:now`, the default, or `:next_turn`, else
  `{:refused, {:bad, :mode}}`. A `next_turn` row goes into the addressee's next ended turn. A
  `now` row goes into a running turn at its next tool call, as that call's hook's
  `additionalContext` (`tool_context/6`); with no tool call before the turn ends, or to an idle
  session, it goes as a queued row does. To an agent on another host it goes the same ways, by an
  order of its own (F-937). A host whose build does not know that order refuses it, and the row then
  becomes a `next_turn` row.

  Option `:wake`: a boolean, true by default, or `:news`, as `notify/4`'s (F-1069: for the
  operator, since an agent's `message` tool takes only a boolean), else
  `{:refused, {:bad, :wake}}`. A message sent
  with `wake: false` is quiet (F-488): it never starts a turn by itself. It rides the next row
  that wakes its addressee, ahead of that row's text, and no turn answers it. A quiet `now` row
  also goes into a running turn at its next tool call, as any `now` row (F-591): a tool call
  starts no turn, so a turn of the addressee's own, or a person's, takes it.

      Mailbox.message(mailbox, "app-fix", "app-main", "Done.", key: "done")
      #=> {:ok, {:queued, 6}}
      Mailbox.message(mailbox, "app-fix", "app-main", "Tests pass.", ref: "F-12", quiet: true)
      #=> {:ok, {:queued, 7}}
      Mailbox.message(mailbox, "app-main", "app-fix", "Stop: the API changed.", mode: :now)
      #=> {:ok, {:queued, 8}}
      Mailbox.message(mailbox, "app-fix", "app-main", "Still running.", wake: false)
      #=> {:ok, {:queued, 9}}
      Mailbox.message(mailbox, "app-main", "app-done", "Rebase on main.")
      #=> {:refused, {:ended, %{status: "finished", report: "taken", session: "ended", …}}}
  """
  def message(mailbox, from, to, text, opts \\ []) do
    sent = Map.new(Keyword.take(opts, [:key, :ref, :quiet, :mode, :wake]))
    call(mailbox, {:message, from, to, text, sent}, opts)
  end

  @doc """
  Takes the `now` rows queued to agent `to` for a tool call's hook in its session `session_id`
  (F-458, `Delivery.tla`'s `ToolContextTake`): `{:ok, %{text: text, ids: ids}}`, each row
  framed with its sender and its uuid on a last line, as a waiter's is, joined by blank lines in
  the order stored. They are marked `sending`, `via` `tool_context`, in one write before this
  answers, and stay so until `settle_tool_context/4` settles them: `:delivered` once the hook's
  answer is written, `:put_back` when nothing was.

  `until` is the time (`System.os_time(:millisecond)`) after which a take would come too late
  for the hook's answer. From then on this takes nothing and writes nothing, so a caller whose
  call timed out never leaves rows taken that it does not know of.

  `{:ok, :none}` when there is none to take: `until` passed, no `now` row queued, `session_id`
  not the agent's session now, a row to it in flight (so `now` rows keep their order), or the
  agent's rows held (a move, a limit, a seat not held, an end). Rows are taken in order while
  their text fits in `room` characters; the first that does not fit, and every row after it,
  stay queued and go at the turn's end as any row.

  A headless agent's result names only what went in as a line. So this puts the waking rows into
  the fold of the turn that runs (`Stream.hook/4`), in the caller's process, and the turn's end
  answers them (F-950, `Delivery.tla`'s ToolContextFold). When that fails, it answers why, and no
  text may go. Rows that surely are not in the fold are queued again; else they stay as they are,
  and the tool context bound settles them.

      until = System.os_time(:millisecond) + 4_500
      Mailbox.tool_context(mailbox, "app-fix", "6f1c…", 10_000, until)
      #=> {:ok, %{text: "From app-main (message): Stop: the API changed.\\n…", ids: [8]}}
  """
  @spec tool_context(
          GenServer.server(),
          String.t(),
          String.t(),
          non_neg_integer,
          integer,
          keyword
        ) ::
          {:ok, %{text: String.t(), ids: [integer]} | :none}
          | {:refused, term}
          | {:unknown, term}
  def tool_context(mailbox, to, session_id, room, until, opts \\ [])

  def tool_context(mailbox, to, session_id, room, until, opts)
      when is_binary(to) and is_binary(session_id) and is_integer(room) and room >= 0 and
             is_integer(until) do
    with {:ok, %{fold: fold} = took} <-
           call(mailbox, {:tool_context, to, session_id, room, until}, opts),
         {:in, {:ok, :in}, _ids} <- {:in, into_fold(fold, until), took.ids} do
      {:ok, Map.delete(took, :fold)}
    else
      {:in, no, ids} ->
        # A uuid that the fold already has is not surely out of it.
        if match?({:refused, why} when why != :duplicate_uuid, no),
          do: call(mailbox, {:settle_tool_context, ids, :put_back}, timeout: left(until))

        no

      answer ->
        answer
    end
  end

  def tool_context(_mailbox, _to, _session_id, _room, _until, _opts),
    do: {:refused, {:bad, :tool_context}}

  # An interactive agent's rows, and quiet ones alone, have nothing to put in.
  defp into_fold(%{uuids: []}, _until), do: {:ok, :in}

  defp into_fold(%{stream: stream, session: session, uuids: uuids}, until),
    do: Stream.hook(stream, session, uuids, timeout: left(until))

  defp left(until), do: max(until - now(), 1)

  @doc """
  Settles the `now` rows `ids` that `tool_context/6` took (F-458, `Delivery.tla`'s
  `ToolContextSettle`, `ToolContextPutBack` and `ToolContextPlugGone`): `:delivered` once the
  hook's answer that carried them is written; `:put_back` when that answer was never handed to
  the plug (the hold released, its deadline passed, a drain, an answer that came late);
  `:unknown` when the plug ended after it was handed the answer. A put-back row is `queued`
  again, as it was, and the next ended turn's transport takes it as any row. An unknown row
  waits for its mark in the session's transcript (`Transport.ToolContext`). A row `sending`
  `via` `tool_context` moves, and one the tool context bound made `unknown` moves by
  `:delivered` or `:put_back`. Answers `{:ok, ids}`, the rows it moved.

  `:put_back` first takes a headless agent's rows out of its session's fold (`Stream.unhook/4`), in
  the caller's process. When that has no answer, it answers so and moves none: they stay `sending`
  until the tool context bound, and as `unknown` each pass tries it again (F-950).

      Mailbox.settle_tool_context(mailbox, [8], :delivered)
      #=> {:ok, [8]}
  """
  @spec settle_tool_context(
          GenServer.server(),
          [integer],
          :delivered | :put_back | :unknown,
          keyword
        ) ::
          {:ok, [integer]} | {:refused, term} | {:unknown, term}
  def settle_tool_context(mailbox, ids, outcome, opts \\ [])

  def settle_tool_context(mailbox, ids, :put_back, opts) when is_list(ids) do
    with {:ok, {stream, sessions}} <- call(mailbox, {:hooked_into, ids}, opts),
         nil <- Enum.find_value(sessions, &still_in(stream, &1, opts)),
         do: call(mailbox, {:settle_tool_context, ids, :put_back}, opts)
  end

  def settle_tool_context(mailbox, ids, outcome, opts)
      when is_list(ids) and outcome in [:delivered, :put_back, :unknown],
      do: call(mailbox, {:settle_tool_context, ids, outcome}, opts)

  def settle_tool_context(_mailbox, _ids, _outcome, _opts),
    do: {:refused, {:bad, :settle_tool_context}}

  # Why `uuids` may still be in the fold of `session`, or nil once they are out.
  defp still_in(stream, {session, uuids}, opts) do
    case Stream.unhook(stream, session, uuids, timeout: Keyword.get(opts, :timeout, @step)) do
      {:ok, :out} -> nil
      no -> no
    end
  end

  @doc """
  The widget of each row to agent `to` stored under one of `uuids` (F-449;
  `CodingAgentFramework.Widget.delivery/2`): `{:ok, %{uuid => widget}}`. A uuid no row to `to`
  has is left out, so a mark another agent's transcript quotes gives no widget. The senders'
  host and account are read from their agent rows now; an answer adds its ask's id and fields
  (`Widget.answer/4`). One read of the rows, one of the rows they answer and one of the agents,
  however many uuids. Bounded: at most 1,000 uuids, else `{:refused, {:bad, :uuids}}`.

      {:ok, %{"u1" => %{kind: "delivery.report"}}} = Mailbox.widgets(mailbox, "app-main", ["u1"])
  """
  def widgets(mailbox, to, uuids, opts \\ []), do: call(mailbox, {:widgets, to, uuids}, opts)

  @doc """
  Stores `text` as a message from `framework` to agent `to`, delivered as any message is: the
  embedding app's word to an agent, such as a job's late end. `to` must be an agent the tree
  holds (`Grants.may_use?/2`), not the operator. Option `:key`: a message stored under the same key before is
  not stored again, so a repeat of one event (a late end handed twice) is dropped. Option
  `:kind`: `:msg` (the default) or `:notice`, a word no turn answers, so the addressee's next
  result is never read as a reply to it: a delegate's turn of its own told to its parent
  (F-155); or `:prompt`, a notice from agent `from:` (an agent of the tree), that it waits on a
  person (F-179, `Prompts`): the addressee reads it as `From <from> (prompt): <text>`, and no
  turn answers it either; or `:notify`, the framework's word to a main session to push an ask
  to the operator's phone (F-483, `ask/4`), which no turn answers. Option `:wake`: false stores
  it quiet, as `message/5`'s does (F-488): it rides the addressee's next waking row. `:news` does
  the same up to `news_bound:`, and then wakes (F-1033): for a word that asks nothing. Option
  `:quiet`: true marks it as its sender's progress, as `message/5`'s does (F-449); it changes
  only its widget. Option `:mode` (F-1065), required: `:next_turn`, or `:now`, as `message/5`'s:
  the row, of any kind, goes into a running turn at its next tool call. Every caller says which,
  since a `next_turn` row waits for the turn's end. Answers
  `{:ok, {:queued, id}}`, `{:ok, :stored_before}`, or `{:refused, reason}` with no row
  (`{:bad, :kind}` for another kind, `{:bad, :wake}` or `{:bad, :quiet}` for one that is not
  such a value, `{:bad, :mode}` for no mode or another one).

      Mailbox.notify(mailbox, "app-main", "Job mcp-a-7 ended: exit 0.",
        key: "job:mcp-a-7", mode: :next_turn)
      #=> {:ok, {:queued, 9}}
      Mailbox.notify(mailbox, "app-main", "waiting on a permission: Bash", key: "prompt:p",
        kind: :prompt, from: "app-unit", mode: :now)
      #=> {:ok, {:queued, 10}}
      Mailbox.notify(mailbox, "app-main", "Delegate app-unit, in progress: …", key: "turn:h:u",
        kind: :notice, wake: false, quiet: true, mode: :next_turn)
      #=> {:ok, {:queued, 11}}
  """
  def notify(mailbox, to, text, opts \\ []) do
    {key, kind} = {Keyword.get(opts, :key), Keyword.get(opts, :kind, :msg)}
    {from, wake} = {Keyword.get(opts, :from, @framework), Keyword.get(opts, :wake, true)}
    {quiet, mode} = {Keyword.get(opts, :quiet, false), Keyword.get(opts, :mode)}
    call(mailbox, {:notify, to, text, key, kind, from, wake, quiet, mode}, opts)
  end

  @doc """
  Stores delegate `to`'s brief from its parent `from` under `uuid`, the uuid `Delegates` chose
  before its start: `{:ok, {:queued, id}}`, or `{:ok, :stored_before}` when a row of `uuid` is
  stored already. No `Grants` check: `Delegates` checked the start.

      Mailbox.brief(mailbox, "app-main", "app-unit-review", "Review it.", uuid)
      #=> {:ok, {:queued, 3}}
  """
  def brief(mailbox, from, to, text, uuid),
    do: store(mailbox, %{from: from, to: to, text: text, uuid: uuid, kind: "brief"})

  @doc """
  Stores the word a resumed delegate `to` gets to go on with its brief, from `framework`, under
  `uuid`: it goes before every other row due to `to`, as a resend does. Answers as `brief/5`.
  """
  def go_on(mailbox, to, text, uuid) do
    row = %{from: @framework, to: to, text: text, uuid: uuid, kind: "resume", again: true}
    store(mailbox, row)
  end

  @doc """
  Stores delegate `from`'s report to its parent `to`, as the answer to its brief's uuid `key`:
  `{:reply, text, result}` (a finish, from the delegate, with the result's `subtype` and
  `is_error`), or `{:notice, text}` (a second kill or a refused resume, from `framework`).
  Answers `{:ok, {:queued, id}}`, or `{:ok, :stored_before}` when `key` has an answer already.

  Option `:head`: the head the delegate's worktree has now, which a reply names (F-642,
  `Reply.tla`). A reply reaches `to` once: one whose text, whitespace aside, a message or reply
  of `from`'s to `to` stored since the brief already holds is stored `carried`, its
  `replaced_by` that row, and is never delivered, unless its turn ended with an error. A reply naming a head supersedes each earlier
  one of `from`'s to `to`, not yet delivered, that names another head: that one is
  `superseded`, its `replaced_by` the new one, and is never delivered. Either answers as stored.
  When the result has a `turn`, the uuids of the messages that its turn answered beside the brief
  (F-950, a headless delegate's), a reply carries the report only when it answers one of them.
  With `outside_of`, the uuids of the messages whose turn's reply the report quotes (`Quoted`), a
  reply to one of them that `to` has or gets with that text is not told again (F-1070): the report
  is news, and names that reply once it is delivered. With nothing else to tell it is carried. An
  error wakes.
  With `host_turn`, the turn's id in `host_turns`, the report carries the answers of that turn that come after
  it (F-891).

  Option `:since` (wall-clock ms): when the brief was given, for one that is no row here, as on another host.
  Option `:tail`: a line that the framework adds below a reply. Whether `to` has the reply already is judged without it.

  Option `:drops` (F-644, `Progress.tla`): the keys of the chain's progress notices, which the
  report replaces. In the step that stores the report, each row from `framework` to `to` under
  one of those keys that is still `queued`, quiet and in no hand is written `undelivered`, with
  attempt `{:replaced, key}`, so no later turn takes it. One already riding a carrier settles
  with it. Answers `{:refused, {:bad, :drops}}` with no row for a value that is no list of
  strings. Option `:until`: the report is news until then (wall-clock ms, F-1104), when it is no
  error and no notice. Option `:timeout` (ms, default 5 000): how long the caller waits for the
  answer.

      Mailbox.report(mailbox, "app-unit-review", "app-main", brief_uuid, {:reply, "Done.", %{}})
      #=> {:ok, {:queued, 5}}
      Mailbox.report(mailbox, "app-unit-review", "app-main", brief_uuid,
        {:reply, "Rebased; done.", %{}}, head: "9f3c2a1b", drops: ["turn:h:u"])
      #=> {:ok, {:queued, 6}}
  """
  def report(mailbox, from, to, key, answer, opts \\ []) do
    row =
      case answer do
        {:reply, text, result} ->
          %{from: from, kind: "reply", text: text, subtype: result[:subtype]}
          |> Map.merge(%{is_error: result[:is_error], head: opts[:head], turn: result[:turn]})
          |> Map.merge(%{host_turn: result[:host_turn], since: opts[:since], tail: opts[:tail]})
          |> Map.put(:outside_of, result[:outside_of])
          |> waits(from, opts[:until])

        {:notice, text} ->
          %{from: @framework, kind: "notice", text: text}
      end

    row = Map.merge(row, %{to: to, uuid: Stream.uuid(), reply_to: key})
    call(mailbox, {:report, row, Keyword.get(opts, :drops, [])}, Keyword.take(opts, [:timeout]))
  end

  @doc """
  Stores interactive delegate `from`'s answer to the message stored under `uuid`, read from its
  transcript by `Delegates` (F-257, `Reply.tla`): `{:reply, text}`, the reply of the turn the
  message went into, or `:ended`, its process gone in that turn with no reply, for which the
  notice from `framework` goes in its place. Either goes to the message's sender under the
  message's uuid, as a headless delegate's reply does, so one answer goes in per message.
  Answers `{:ok, {:queued, id}}`, `{:ok, :stored_before}`, or `{:refused, reason}` with no row:
  `:no_message`, `:not_a_message` (a row to another agent, or one no turn answers: a brief, a
  word to go on, a notice, an answer), `:not_delivered` (its row not yet settled delivered),
  `:no_sender`. Option `:timeout` as for `report/6`. Option `:head`: the head the delegate's
  worktree has now, as for `report/6`; a reply is carried or supersedes as there, a row of
  `from`'s holding its text counting from when the message was delivered (F-642). Option
  `open: true`: background work of that turn is still open. The reply is then news (F-1033) while
  the word that tells that work's end is owed. Option `:until` as for `report/6`.

      Mailbox.answered(mailbox, "app-unit-review", uuid, {:reply, "Yes, green."}, head: "9f3c")
      #=> {:ok, {:queued, 8}}
  """
  def answered(mailbox, from, uuid, answer, opts \\ []),
    do:
      call(
        mailbox,
        {:answered, from, uuid, answer, Map.new(Keyword.take(opts, [:head, :open, :until]))},
        Keyword.take(opts, [:timeout])
      )

  @doc """
  Marks the first `queued` row to interactive session `to` `sending` by `launch` (F-137,
  `Transport.Launch`): its text, with its uuid on a last line, is the prompt argument of the
  start or resume the caller makes next, which must end by `deadline` (wall-clock ms). The
  caller tells the start's answer with `launched/3`. For a resume (the agent row names a
  session), the answer comes once that session's transcript offset is read from `Transcripts`'
  table (`Transcripts.offset/4`, F-289, F-405), with no file read, within 2 s; a session it never read,
  or one whose offset is not read by then, is settled from the transcript's first byte. Answers `{:ok, %{id, uuid, text}}`,
  `{:ok, :none}` when no row is due, or `{:refused, reason}` with nothing marked:
  `{:sending, ids}` while a row to `to` is in flight, `:no_transcripts` for a `Mailbox` with no
  waiter or typed transport, which settles none.

  With `via: :stream`, the row is the first line of a headless delegate's start (F-152): a
  headless process writes its `system`/`init` only after it read a line, so its start writes
  this row through `Stream` right after the hold, under the row's uuid, before it waits for the
  init. The row is marked `sending` by `stream`, its text as it is, and settles by the replay
  as any `stream` row (`Transport.Stream`); until the start's answer, and after a restart until
  `deadline`, a fold with no line of it decides nothing.

      Mailbox.launch(mailbox, "app-unit-review", deadline)
      #=> {:ok, %{id: 3, uuid: "…", text: "Review it.\\n\\n[delivery …]"}}
      Mailbox.launch(mailbox, "app-unit-review", deadline, via: :stream)
      #=> {:ok, %{id: 3, uuid: "…", text: "Review it."}}
  """
  def launch(mailbox, to, deadline, opts \\ []),
    do: call(mailbox, {:launch, to, deadline, Keyword.get(opts, :via, :launch)}, opts)

  @doc """
  The answer of the start `launch/4` marked row `id` for: `{:ok, %{session_id, pid}}` keeps it
  `sending` until the transcript shows its user line, or no process of the start runs, however
  long a startup dialog holds the first turn (F-153); `{:refused, _}` makes it due again, under
  its same uuid; `{:unknown, _}` keeps it as `{:ok, _}` does. Answers `{:ok, status}` or
  `{:refused, {:not_launched, status}}`.

  A `stream` row a headless start was handed (F-152) is settled by its session's fold from the
  answer on, whatever the answer: a start refused after its hold may have written the line,
  and one refused before holds none of it, so the fold makes it due again.
  """
  def launched(mailbox, id, answer), do: call(mailbox, {:launched, id, answer}, [])

  @doc """
  The caller of `launch/4` for `to` by `deadline` did not get its answer (`{:unknown, _}`: its
  call timed out while `Mailbox` was busy) and makes no start (F-284, `Delivery.tla`'s
  `MarkLost`). The row that call marked, if `Mailbox` took it after all, is undone as a refused
  start's is (`launched/3`): due again, under its same uuid, `attempt` `:launch_lost`, and the
  caller settles it as for any start it refused (`ended/3`). `Mailbox` takes calls from one
  process in the order sent, so this call, sent after the `launch/4` call from the same process,
  always finds that call's mark made or never to be made: the caller may go on whatever this
  call answers. Answers `{:ok, ids}`, the rows it undid. A mark an earlier `Mailbox` process
  made is undone too, unless a start answered it: `Delegates` calls this for a start a restart of
  the whole tree cut before `Sessions` took it (F-593), so its name is free before the deadline.

      Mailbox.launch_lost(mailbox, "app-unit-review", deadline)
      #=> {:ok, [3]}
  """
  def launch_lost(mailbox, to, deadline, opts \\ []),
    do: call(mailbox, {:launch_lost, to, deadline}, opts)

  @doc """
  Delegate `to` will never take a row: its start was refused. Its `queued` rows are settled
  `ended`, each message's sender told first, as for any row written `ended`. Answers
  `{:ok, ids}`.
  """
  def ended(mailbox, to, opts \\ []), do: call(mailbox, {:ended, to}, opts)

  @doc """
  Agent `to`'s end was forced by the operator (F-170, `Delivery.tla`'s ForceSettled): each row
  still `sending` to it settles `unknown`, `attempt` `ended_while_sending`. `Mailbox` given
  `acts:` does the same at each of its own settles, for every ended agent whose forced end's row
  `Acts` holds (F-172), so a restart between the end and this call leaves no row `sending`. Its text may or may
  not have gone in, and no evidence will come: it is never due again, so never sent twice, and
  never counted delivered. A hand-on of it still under way answers into nothing. Only once no
  process of `to` may live (`Sessions.Agents.free?/1`): else `{:refused, {:not_free, status}}`,
  and nothing is settled. Answers `{:ok, ids}`, the rows it settled.

      Mailbox.ended_while_sending(mailbox, "app-epic")
      #=> {:ok, [7]}
  """
  def ended_while_sending(mailbox, to, opts \\ []),
    do: call(mailbox, {:ended_while_sending, to}, opts)

  @doc """
  The one row stored under `uuid` will never go in: the brief of a main session's start that
  was refused (`Mains`, F-143), while other rows to that name stay queued for its next start.
  A `queued` row is settled `ended`; answers `{:ok, :ended}`, `{:ok, status}` for a row already
  settled, or `{:refused, {:not_queued, status}}` for one in flight, or `{:refused,
  :no_message}`. A message's `id` names it too: a parent's end settles the parent's own messages
  so (`Delegates`), and its answer names them, so no notice is stored for its sender.

      Mailbox.settle_row(mailbox, "6f1c…")
      #=> {:ok, :ended}
  """
  def settle_row(mailbox, row, opts \\ []), do: call(mailbox, {:settle_row, row}, opts)

  @doc """
  Agent `from` asks a person (`docs/design.md`, `ask`; `Team.tla`'s `Ask`), with `questions`
  as `Mailbox.Ask.questions/1` checks them. The ask is a row from `from` to the operator, kept
  for the app as a reply to the operator is, and never delivered: nothing waits on it. Answers
  at once `{:ok, {:asked, id}}`, or `{:refused, reason}` with no row: `Grants`' reason,
  `:no_operator`, `{:not_an_agent, from}` for the operator itself, or `{:bad, :questions}`.

  The push (F-483): the asker's main session, the root of its tree, has the operator's phone
  told of the ask through Claude Code's PushNotification (`Ask.push/4`, the first question's
  header). A main session's own ask answers `{:ok, {:asked, id, line}}`, the line for its
  `ask` tool's answer. A delegate's ask stores a row of kind `notify` from `framework` to its
  main session, keyed `notify:<id>` as `notify/4` keys one, and delivered as any message is.
  Option `notify_asks: false` of `start_link/1` turns both off.

      Mailbox.ask(mailbox, "app-unit-review", [question])
      #=> {:ok, {:asked, 12}}
  """
  def ask(mailbox, from, questions, opts \\ []),
    do: call(mailbox, {:ask, from, questions}, opts)

  @doc "The asks not answered yet, oldest first: `{:ok, asks}`, each as `asked/3` shows one."
  def open_asks(mailbox, opts \\ []), do: call(mailbox, :open_asks, opts)

  @doc """
  Ask `id`, for the app: `{:ok, %{id, from, questions, asked_at, answer}}`, `answer` nil until
  it is settled, then `%{id, kind, text, status, answers}`: `kind` `answer` or `withdrawn`
  (`withdraw/4`), the text the agent gets, its row's status (`queued`, `sending`, `delivered`,
  or `ended` when the agent ended first) and the answers as `answer/4` took them, labels and
  text (nil for a withdrawal, and for an answer an earlier build stored); or `{:refused,
  :no_ask}`.
  """
  def asked(mailbox, id, opts \\ []), do: call(mailbox, {:asked, id}, opts)

  @doc """
  The person's answer to ask `ask_id` (`Team.tla`'s `Answers`): one entry per question, in
  order, each `%{"labels" => [label], "text" => text}` as `Mailbox.Ask.answers/2` checks it. It
  is stored as a row from the operator to the agent that asked, under the ask's uuid, and
  delivered as any row is, one line per question and then its marker `[answer <ask id> <row
  uuid>]` on a line of its own (`Mailbox.Ask.marker/2`, F-468), so an idle agent wakes to it; to
  an agent that ended first it is stored and settled `ended`. Option `by:` names who answered
  (a person, or a delegate's parent), kept as the row's `answered_by`; the operator's name when
  it is not given. The ask settles once: the table's unique key refuses a second answer, or an
  answer after a withdrawal (`withdraw/4`). Answers `{:ok, {:queued, id}}`, or `{:refused,
  reason}`: `:no_ask`, `:settled`, `{:bad, :answers}` or `{:bad, :by}`.

      Mailbox.answer(mailbox, 12, [%{"labels" => ["Rebase"], "text" => ""}])
      #=> {:ok, {:queued, 13}}
  """
  def answer(mailbox, ask_id, answers, opts \\ []),
    do: call(mailbox, {:answer, ask_id, answers, Keyword.get(opts, :by)}, opts)

  @doc """
  Reads the stored answer to ask `ask_id` for `agent`, the agent that asked (F-468), from the
  table now. Answers `{:ok, %{ask, answer_uuid, answered_by, labels, answers, at}}`, or
  `{:refused, reason}`: `:unknown_ask`, `:not_yours` for another agent's ask, or
  `:not_answered` while it is open or once it was withdrawn. `answers` is the whole answer,
  one `%{labels, text}` per question, with the person's own text; `labels` is the labels alone,
  a list per question; `at` is the ms the answer was stored.

  The stored answer is what the agent acts on, not a message's text. A message can copy a real
  marker `[answer <ask id> <uuid>]` under other labels or text, and only this read shows that.

      Mailbox.check_answer(mailbox, "app-unit", 12)
      #=> {:ok, %{ask: 12, answer_uuid: "6f1c…", answered_by: "operator",
      #=>   labels: [["Rebase"]], answers: [%{labels: ["Rebase"], text: "after the fix"}],
      #=>   at: 1_765_000_000_000}}
  """
  def check_answer(mailbox, agent, ask_id, opts \\ []),
    do: call(mailbox, {:check_answer, agent, ask_id}, opts)

  @doc """
  Withdraws open ask `ask_id` (F-172, `Prompt.tla`'s `WithdrawNow`): the person dismissed it in
  the app, and the agent that asked should stop waiting. `reason`, a non-empty string, goes to
  the agent once, as an answer does: a row from the operator under the ask's uuid, kind
  `withdrawn`, delivered as any row is. An answer and a withdrawal race to one settle: the
  first is stored, and the second is refused `:settled`. Answers `{:ok, {:queued, id}}`, or
  `{:refused, reason}`: `:no_ask`, `:settled`, or `{:bad, :reason}`.

      Mailbox.withdraw(mailbox, 12, "Dismissed: the release went out without it.")
      #=> {:ok, {:queued, 13}}
  """
  def withdraw(mailbox, ask_id, reason, opts \\ []),
    do: call(mailbox, {:withdraw, ask_id, reason}, opts)

  @doc """
  Takes back the framework's message stored under `key` (`notify/4`'s), when what it says is no
  longer true (F-1060, `AllowOnce.tla`'s `TakeBack`). `{:ok, :taken_back}`: it is `undelivered`,
  now or since before, and no transport takes it. Its `attempt` is `["taken_back", reason]`. Else
  nothing changes, and the answer says why: `{:refused, :delivered}`; `{:refused, :on_its_way}`, a
  transport has it, and it goes in or is due again; `{:refused, :unknown}`, it may have gone in; or
  `{:refused, :no_message}`, none is stored under `key`. The take-back and a transport's mark are
  steps of this process, so only one of the two happens.

      Mailbox.take_back(mailbox, "once:refusal:work:s1:toolu_1", "its allow once ended")
      #=> {:ok, :taken_back}
  """
  @spec take_back(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, :taken_back} | {:refused, term} | {:unknown, term}
  def take_back(mailbox, key, reason, opts \\ []) when is_binary(key) and is_binary(reason),
    do: call(mailbox, {:take_back, key, reason}, opts)

  @doc """
  Takes message `id` back for its sender `by`, when no agent was handed it yet (F-1099,
  `Delivery.tla`'s `Withdraw`). Its row is `withdrawn` from then on: no transport takes it, and it
  wakes no one. Answers `{:ok, %{id, to, text}}`, with `text` as `by` sent it, and the same again
  for a message that is `withdrawn` already. Else nothing changes, and the answer is
  `{:refused, reason}`:

  - `{:already_sent, status}`: its text is in, or may be. `status` is `sending`, `delivered` or
    `unknown`. A row that is `queued` while its wake line is typed also reads `sending` here;
  - `{:not_waiting, status}`: it was given up before, `undelivered` or `ended`;
  - `:not_yours`: another one sent it;
  - `:not_a_message`: `by` sent it as a brief or as the answer to an ask;
  - `:unknown_message`: there is no row `id`.

  The withdrawal and a mark are steps of this process, so only one of the two happens. A message
  that an agent on another host may have is `sending` until its host says otherwise, and is refused.
  The row keeps its `key:`: the same text sent again under that key answers this row's id, and goes
  nowhere. Send it under a new key.

      Mailbox.withdraw_message(mailbox, "operator", 12)
      #=> {:ok, %{id: 12, to: "app-main", text: "Hold the release."}}
  """
  @spec withdraw_message(GenServer.server(), String.t(), integer, keyword) ::
          {:ok, %{id: integer, to: String.t(), text: String.t()}}
          | {:refused, term}
          | {:unknown, term}
  def withdraw_message(mailbox, by, id, opts \\ []) when is_binary(by) and is_integer(id),
    do: call(mailbox, {:withdraw_message, by, id}, opts)

  @doc """
  Waits up to `timeout` ms for the answer to the row stored under `key` (a delegate's report,
  the answer to its brief) to `to`, and takes it for a call that answers with it
  (`run_delegate`): the `call` transport. Once it is `queued`, first among `to`'s rows from its
  sender, no row to `to` is `sending`, and only before the deadline, it is marked `sending` by
  the call in the same step, so it goes no other way. The caller then says `told/3`, from the
  process that waited: when that process ends first, the row is due again. Answers `{:ok, %{id,
  from, kind, text}}`; `{:unknown, :timeout}` at the deadline, the row then due as any other;
  or `{:refused, reason}`: `:awaited` (another call waits on it), or `{:status, status}` for one
  already taken, delivered or ended. For an answer `carried` or `superseded` (F-642) the call
  takes the row that holds its word, whose `id` it answers, with the answer's own `kind`. When
  that row goes another way, or went, it is refused `{:carried, %{id, uuid, status}}`, that row's
  (F-950).

      Mailbox.await(mailbox, "app-main", brief_uuid, 60_000)
      #=> {:ok, %{id: 5, from: "app-unit-review", kind: "reply", text: "Done."}}
  """
  def await(mailbox, to, key, timeout) when is_integer(timeout) and timeout >= 0 do
    # The deadline is the caller's, on the node's clock: a request that waits in the queue does
    # not move it, so the row is never taken after the caller stopped waiting.
    deadline = System.monotonic_time(:millisecond) + timeout
    call(mailbox, {:await, to, key, deadline}, timeout: timeout + @step)
  end

  @doc """
  Takes the report of delegate `name` that is due to its parent `to`, for a call that answers with
  it now (`end`, F-1076): `await/4`'s take by the same rules, with no wait. The caller then says
  `told/3`, as after `await/4`. Answers `{:ok, %{id, from, kind, text}}`, or `{:refused, :not_due}`
  when no report of its last brief is `queued`, in no hand and first among `to`'s rows from it.

      Mailbox.take_report(mailbox, "app-main", "app-unit-review")
      #=> {:ok, %{id: 5, from: "app-unit-review", kind: "reply", text: "Done."}}
  """
  def take_report(mailbox, to, name, opts \\ []),
    do: call(mailbox, {:take_report, to, name}, opts)

  @doc """
  How the endpoint's write of row `id`, which `await/4` or `take_report/4` took, went: `:written` makes it
  `delivered`, anything else due again, first. Answers `{:ok, :delivered}`, `{:ok, :queued}`,
  or `{:refused, {:not_taken, status}}`.
  """
  def told(mailbox, id, written), do: call(mailbox, {:told, id, written}, [])

  @doc """
  What became of row `id`: `{:ok, %{id, from, to, kind, status, via, attempt, reply_to, subtype,
  is_error}}`, `status` being `queued`, `sending`, `delivered`, `ended`, `withdrawn` (its sender took it back,
  `withdraw_message/4`), `kept` (a row to the operator, never delivered) or `unknown` (in flight at a
  forced end, never resent, F-170), `reply_to` the uuid
  of the row an answer answers (`key:<key>` for a `notify/4` stored under a key, `msg:<n>:<from><m>:<to><key>`
  (`n` and `m` the names' byte lengths) for a `message/5` stored under one, nil for any other), and `subtype` and `is_error` a reply's result's; or `{:refused, :no_message}`.
  """
  def status(mailbox, id, opts \\ []), do: call(mailbox, {:status, id}, opts)

  @doc """
  The answer to the row stored under `key` (the report, for a brief's uuid), as `status/3`
  answers a row, or `{:refused, :no_answer}`. An answer `carried` or `superseded` (F-642) answers
  as the row that holds its word in its place, which `replaced_by` names, so a report counts as
  delivered once that row is.
  """
  def answer_to(mailbox, key, opts \\ []), do: call(mailbox, {:answer_to, key}, opts)

  @doc """
  The reply to message `id`, or the notice in its place, as `status/3` answers a row and with
  its `text`: how the app reads the answer to the operator's message, which is `kept` for it
  and never delivered ("Agents working together"). The notice says that
  the message was not delivered or not sent, that it is not known whether it was read, or that it
  was read and no reply came. What the message is now decides: once it was read after all,
  only its reply answers it. A message that waits has none, also when its sender was told that it
  waits. One that is `unknown` on this host has no notice, and its `status/3` alone says it. `{:refused, :no_message}` for no such row,
  `{:refused, :no_answer}` while none has come.

      Mailbox.reply(mailbox, 12)
      #=> {:ok, %{id: 14, from: "app-unit", to: "operator", kind: "reply", status: "kept",
      #=>   text: "The tests pass.", …}}
  """
  def reply(mailbox, id), do: call(mailbox, {:reply, id}, [])

  @doc """
  The ids of the rows to `to` still `queued` or `sending`: `{:ok, ids}`. A quiet row still
  `queued` is left out (F-488): it waits for a row that wakes `to`, so it holds no stop, end or
  seat, and is `ended` with `to`. With `status: :sending`, only those `sending`. With
  `status: :waking`, news still before its bound is left out too: it is no stall (F-1077).
  `Sessions` reads it before a stop, through the `open_to:`
  function the embedding app hands it:

      open_to = fn name, which -> Mailbox.open_to(mailbox, name, status: which) end
      open_to.("app-main", :sending)
      #=> {:ok, []}
  """
  def open_to(mailbox, to, opts \\ []),
    do: call(mailbox, {:open_to, to, Keyword.get(opts, :status, :open)}, opts)

  @doc """
  `open_to/3` of each of `names` and `answer_to/3` of each of `keys`, in one call (F-927):
  `{:ok, %{open: ids by name, answers: rows by key}}`. A name with no open row has `[]`. A key
  with no answer yet is left out. `Delegates`' settle asks this once for all its rows, and asks
  `open_to/3` again of a row it is about to act on. `words` has, by name, the message for which a
  delegate may still owe its parent a word (`word/5`), as `Table.words/2` gives it. `news` has
  the ids in `open` that are news before its bound (F-1033), still `queued`.

      Mailbox.due(mailbox, ["app-fix", "app-idle"], [brief_uuid])
      #=> {:ok, %{open: %{"app-fix" => [42], "app-idle" => []}, news: [], words: %{},
      #=>   answers: %{brief_uuid => %{id: 40, status: "delivered", …}}}}
  """
  @spec due(GenServer.server(), [String.t()], [String.t()], keyword) ::
          {:ok,
           %{
             open: %{String.t() => [integer]},
             news: [integer],
             answers: %{String.t() => map},
             words: %{String.t() => map}
           }}
          | {:refused, term}
          | {:unknown, term}
  def due(mailbox, names, keys, opts \\ []), do: call(mailbox, {:due, names, keys}, opts)

  @doc """
  The framework's words to `to` stored after the row `uuid` names, whatever their kind, oldest
  first (F-960):
  `{:ok, [%{key, status, marks, later}]}`. `key` is the one `notify/4` was given, or nil. `marks`
  are the uuids by which a turn may carry it: its own, and that of the row it rode in on. `later`
  says whether it was stored after the row of `after:` too, a uuid (`uuid` itself by default).
  `Delegates` reads by it whether the end of a run, a job or a held wait is in a turn yet.
  With `since:` (wall-clock ms) and `uuid` nil, they are those stored from then on: the brief of an agent on
  another host is no row here (F-891).

      Mailbox.notices(mailbox, "app-fix", brief_uuid)
      #=> {:ok, [%{key: "run:run-7:ended", status: "delivered", marks: ["6f0c…"], later: true}]}
  """
  @spec notices(GenServer.server(), String.t(), String.t() | nil, keyword) ::
          {:ok,
           [%{key: String.t() | nil, status: String.t(), marks: [String.t()], later: boolean}]}
          | {:refused, term}
          | {:unknown, term}
  def notices(mailbox, to, uuid, opts \\ []) do
    from = if since = opts[:since], do: {:since, since}, else: uuid
    call(mailbox, {:notices, to, from, Keyword.get(opts, :after, uuid)}, opts)
  end

  @doc """
  Settles the word delegate `name` owes its parent for the message stored under `uuid` (F-938,
  `model/tla/Owed.tla`). A waking message from the parent asks for work, and its first reply may not
  be the end of it. So the row notes `word_due`, and once the delegate is at rest `Delegates` calls
  this, once, with `what`:

    * `{:reply, text}`: the delegate went on after that reply, and `text` is its last one, or nil
      for a last turn without one. The parent is woken with it. When a message of the delegate's own
      woke the parent in that last turn, it is not woken again: the row is `carried` by a message
      with the same text, and one in other words makes it a quiet row. When such a message came
      earlier, but since the request went in, the row is news (F-1033). With `text` nil it wakes.
      A row delivered to the parent since the request that holds `text`, as the report may, is
      named by its delivery mark, and `text` is left out; with the report the row is news. One
      still on its way carries the row, which goes with its text when that one does not.
    * `{:notice, text}`: the framework's word in its place, as for a process that is gone.
    * `:none`: nothing came after the reply, or its parent ended it, so nothing is told.

  The row and the end of the debt are one write, and the end covers each older message. Options:
  `key:`, the notice's key; `rest: true` to refuse while a row to the delegate is open; and
  `since:`, when its last turn began, in wall-clock ms; with nil, when it is not known, the row is
  neither `carried` nor quiet. `until:`, as for `report/6`, for a reply that would wake.

  Answers `{:ok, {:queued, id}}`, `{:ok, :closed}`, `{:ok, :stored_before}` for a `key` taken, or
  `{:refused, reason}`: `:not_due`, `:not_answered`, or `{:open, ids}`.

      Mailbox.word(mailbox, "app-fix", uuid, {:reply, "Landed."}, key: "word:" <> uuid, rest: true)
      #=> {:ok, {:queued, 51}}
  """
  @spec word(GenServer.server(), String.t(), String.t(), term, keyword) ::
          {:ok, {:queued, integer} | :closed | :stored_before}
          | {:refused, term}
          | {:unknown, term}
  def word(mailbox, name, uuid, what, opts \\ []) do
    {bound, opts} = Keyword.split(opts, [:timeout])
    call(mailbox, {:word, name, uuid, what, Map.new(opts)}, bound)
  end

  @doc """
  The parent of delegate `name` ended it (F-1084). The word stored under `key` for message `uuid`,
  with the reply `reply`, is `carried` when it is still `queued` and the parent has a delivered row
  with that reply since its message went in: it says nothing new, so it wakes nobody. Any other
  word is left as it is. Answers `{:ok, :carried}` or `{:ok, :left}`.

      Mailbox.word_had(mailbox, "app-fix", uuid, "Landed.", "word:" <> uuid)
      #=> {:ok, :carried}
  """
  @spec word_had(GenServer.server(), String.t(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, :carried | :left} | {:refused, term} | {:unknown, term}
  def word_had(mailbox, name, uuid, reply, key, opts \\ []),
    do: call(mailbox, {:word_had, name, uuid, reply, key}, Keyword.take(opts, [:timeout]))

  @doc """
  The app took back its word that what a turn of delegate `name` hands up may wait until `until`
  (F-1104, `ReportWaits.tla`'s `Woken`): each row of it that waits is a waking row from now on.
  Option `:since` (wall-clock ms, default 0): only the rows stored from then on. Answers
  `{:ok, %{due: ids, in: in?}}`: the rows that go in now, and whether another one is in already or
  goes in with another row. Called again it answers the same and changes nothing.

      Mailbox.wake_news(mailbox, "app-unit-review", 1_785_000_000_000)
      #=> {:ok, %{due: [5], in: false}}
  """
  @spec wake_news(GenServer.server(), String.t(), integer, keyword) ::
          {:ok, %{due: [integer], in: boolean}} | {:refused, term} | {:unknown, term}
  def wake_news(mailbox, name, until, opts \\ []) do
    since = opts[:since] || 0
    call(mailbox, {:wake_news, name, until, since}, Keyword.take(opts, [:timeout]))
  end

  @doc """
  What was stored since row `above` (F-654): `{:ok, %{last: id, to: names}}`, `last` the newest
  row's id (0 with none) and `to` the addressees of the rows above `above`, each once. With
  `above` nil, `to` is `:all`: a reader with no mark reads every name itself. `Delegates`' seat
  pass keeps the `last` it read and asks only for what is above it.

      Mailbox.stored_after(mailbox, 40)
      #=> {:ok, %{last: 42, to: ["app-fix"]}}
  """
  def stored_after(mailbox, above, opts \\ []) when is_integer(above) or is_nil(above),
    do: call(mailbox, {:stored_after, above}, opts)

  @doc """
  The rows to `to` still `queued` or `sending`, in the order they go (F-488): `{:ok, rows}`, each
  `%{id, from, kind, status, wake, via, sent_at}`, never its text. `wake` is false for a row sent
  with `wake: false`, which waits for the next row that wakes `to` and goes in with it. `via` is
  the transport a `sending` row went by and `sent_at` when (ms), each nil when none is written
  (F-798), and `sent_at` is nil for one on its way to another host. `look` and an agent's detail show
  them as `pending`.

      Mailbox.pending(mailbox, "app-main")
      #=> {:ok, [%{id: 8, from: "app-fix", kind: "msg", status: "queued", wake: false,
      #=>   via: nil, sent_at: nil}]}
  """
  def pending(mailbox, to, opts \\ []), do: call(mailbox, {:pending, to}, opts)

  @doc """
  The keys of the calls of agent `to` that wait here now for an answer (`await/4`, a
  `run_delegate` under way): `{:ok, keys}`. A move's drain waits until there is none, and until
  no row to `to` is `sending` (`open_to/3`), a row a call took included.

  A call whose client gave up may wait on here to its own deadline, which can be a day: the
  process that serves it does not see its client go. So the turn of an interactive `to` is read
  now (F-798), and when it has ended, the waits that began before the read are dropped, each
  answered `{:unknown, :turn_ended}`, and `keys` is empty. The report they waited for then goes
  to `to` as any row does (`Delivery.tla`'s CallerEnds). A turn that runs, or one that is not
  read, drops nothing.

      Mailbox.awaited(mailbox, "app-main")
      #=> {:ok, []}
  """
  def awaited(mailbox, to, opts \\ []), do: call(mailbox, {:awaited, to}, opts)

  @doc """
  What holds each addressee's rows now (F-503b, `Stall.tla`'s Held): for every agent with a row
  `queued` and none `sending`, or one on its way to another host (F-929), its oldest row's `id`,
  `from` and `since` (ms) and `why`, in words: a move under way, a usage limit and whose it is (its session's, or an account's mark),
  a finished delegate's seat not held, the last refusal of a try (a turn running, a screen the
  `Inlet` cannot place, no waiter), or else a turn not ended. An ended agent's rows end, and are
  left out. A quiet row (`wake: false`, F-488) waits for a carrier, so it holds nothing and is
  left out too. Option `at:` (wall-clock ms, now by default) reads a limit's reset at that time.

      Mailbox.held(mailbox)
      #=> {:ok, %{"app-fix" => %{id: 12, from: "app-main", since: 1_765_240_000_000,
      #=>   why: "account spare's usage limit until 2026-12-11T09:00:00Z"}}}
  """
  def held(mailbox, opts \\ []),
    do: call(mailbox, {:held, Keyword.get_lazy(opts, :at, &now/0)}, opts)

  @doc """
  Hands it a reader's cue: every open row is read again. A `waiter` row's lines are read from
  its transcript only on a `transcripts:` cue or a waiter's (and at its take bound): the other
  cues leave it as it is. A `registry:` cue (F-835) reads no transcript: its pass only looks at
  the addressees with a row due, on the session files the `Registry` stored before it cued.
  Answers `:ok` at once.
  """
  def cue(mailbox, %{topic: topic}) when is_binary(topic),
    do: GenServer.cast(mailbox, {:cue, transcript?(topic)})

  @doc "What `Mailbox` reads, for `Cues` (see `cue/2`)."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads do
    %{
      topics:
        ~w(stream sessions delegates transcripts logins registry intake:*:*:waiters host_agents:*),
      cue: &cue/2
    }
  end

  defp transcript?("transcripts:" <> _), do: true
  defp transcript?("registry:" <> _), do: :looks
  defp transcript?(topic), do: String.ends_with?(topic, ":waiters")

  defp store(mailbox, row), do: call(mailbox, {:store, row}, [])

  @doc """
  Types `/reload-plugins` into interactive agent `name`'s session and reads its result line
  (F-233, `Inlet.reload_plugins/3`): the operator's act, which reloads a changed plugin into a
  running session. It is checked as a typed message is: the turn is read in the write's own
  step, from the agent's row, its session file and its waiter, so it goes only where a message
  could be typed, and never twice. The `Inlet` works in a task, so this process waits on no
  pane. Answers `{:ok, :reloaded}`, or refused `:headless` (a headless delegate has no screen,
  and loads its plugins at its next start), `{:no_agent, name}`, `:no_inlet` (no typed
  transport), or as the `Inlet` answers.

  An idle session the framework delivers to by the waiter has one holding its turn (F-241,
  `Reload.tla`). With a row to it open (queued or sending), the row goes first by that waiter,
  and the reload is refused `:message_due`: the operator tries again. Else the waiter's hold
  ends with a pass (`Intake.pass_waiter/4`: its program exits 0 and wakes nothing), so no
  waiter holds until a turn of the session ends, and the reload is typed once the turn reads
  idle with no waiter and the screen idle with an empty box, read again every 100 ms for
  `hold:` ms (5 000 by default). Past it with nothing typed it is `{:unknown, {:held,
  refusal}}`, the `Inlet`'s last refusal: the pass changed the session. A row that comes
  meanwhile has no waiter, so it is typed, in a step of the `Inlet` of its own. Option
  `timeout:` (ms, `hold:` and 20 000 by default).

  A turn may end after this process read it and before the `Inlet` does (F-986). The waiter
  that then holds it is passed too, once and within `hold:`: past that, or when one more turn
  began and ended, the answer is the `Inlet`'s `{:refused, {:turn, :waiter}}`. An agent whose
  release is not known yet (`Sessions`' "The release") is refused `:no_release`, and one whose
  release has no screen reading `{:unknown_release, release}` (`Inlet.typable/1`). Both keep
  their waiter, as no message could be typed to them.

      Mailbox.reload_plugins(mailbox, "app-main")
      #=> {:ok, :reloaded}
  """
  def reload_plugins(mailbox, name, opts \\ []),
    do: operator_command(mailbox, name, &Inlet.reload_plugins/3, opts)

  @doc """
  Types `/mcp reconnect <server>` into interactive agent `name`'s session, `server` a name or
  `:all`, and reads its result line (F-781, `Inlet.reconnect_mcp/4`): the operator's act, which
  reconnects an MCP server of a running session. It is checked, held and refused as
  `reload_plugins/3` is, and answers as `Inlet.reconnect_mcp/4` does. Options as
  `reload_plugins/3`'s, and `result:`, the ms its result line is read for.

      Mailbox.reconnect_mcp(mailbox, "app-main", "docs")
      #=> {:ok, %{done: :reconnected, server: "docs"}}
  """
  def reconnect_mcp(mailbox, name, server, opts \\ []) do
    own = Keyword.take(opts, [:result, :calls])
    write = fn inlet, session, o -> Inlet.reconnect_mcp(inlet, session, server, o ++ own) end

    # A bad name is refused before this process's step, so it passes no waiter.
    with :ok <- Inlet.check_server(server), do: operator_command(mailbox, name, write, opts)
  end

  # A typed command of the operator's, `write` the `Inlet`'s call that types it and reads it.
  defp operator_command(mailbox, name, write, opts) do
    hold = Keyword.get(opts, :hold, @hold)
    timeout = Keyword.get(opts, :timeout, hold + @reload + @step)

    call(mailbox, {:operator_command, write, name, hold, timeout - hold - @step},
      timeout: timeout
    )
  end

  @doc """
  Switches interactive agent `name`'s running session to `model`: `/model <model>` typed into
  its idle turn, read back from its status line, and the agent row's `model` moved to the
  operator's word once a draw since the Enter names it (F-356, `Reload.tla`'s switch). A
  resume then launches at it.

  The checks answer at once: `{:refused, :unknown_model}` for a name a start's model check
  refuses or one with a space (`ClaudeCLI.model?/1`; no list of models is kept, so a model
  Claude Code does not know ends `{:unknown, :no_read_back}`), `{:model_refused, model}` for one
  the instance refuses (F-915), `{:model_replaced, model, new}` for one it replaces (F-1054),
  `{:no_agent, name}`, `:headless`
  (no screen, no status line), `:ended` (the row is not running, or its process was replaced),
  `{:not_running, status}` (a start under way), `:no_inlet`, `:no_sessions`,
  `:no_status_line` (the session drew none, so nothing could read it back), and `{:registry,
  reason}` (its reading could not be read; nothing was typed). Then:

  1. **Already in force.** A reading first read within `fresh:` ms (30 000) that names `model`
     answers ok with nothing typed, and the row is written from that reading as a confirmed
     switch writes it (`Reload.tla`'s `SwitchInForce`). The account's status line redraws
     every 10 s (`Accounts.prepare/3`'s `refreshInterval`, F-357), so an idle session has such
     a reading.
  2. **The wait.** In `Mailbox`'s own step, as the reload's pass is: with a row open to the
     agent it waits for that row to go first by the waiter; with a turn under way, for its end;
     with the turn ended and a waiter holding, the waiter is passed (it exits 0 and wakes
     nothing). With the release not known yet it waits for that, and passes no waiter (F-986).
     Past `wait:` ms (60 000) with nothing typed: `{:refused, :busy}`, or `{:refused,
     :no_release}` when the release was all it waited for. A release with no screen reading
     is refused `{:unknown_release, release}` at once, its waiter kept.
  3. **The keys**, in one step of the `Inlet` (`Inlet.command/4`), into an idle turn with an
     empty box. The reading's digest from just before is kept. A refusal of the turn or the
     screen is the wait's again; any other refusal or unknown is the answer.
  4. **The read-back.** The `Registry` is read until a reading whose digest differs from the
     one kept names `model` (`model.id` is the word, or holds it between dashes: `opus` in
     `claude-opus-4-5`), within `read_back:` ms (10 000): then `Sessions.switched/5` writes the
     row, the word to `model` and that reading's `model.id` to `model_id` (F-357), and the
     answer is `{:ok, %{model: model}}`. Past it, `{:unknown, :no_read_back}`, the
     row unchanged: the command went in, and no draw since named it; or, when the screen then
     shows 2.1.354's "Switch model?" dialog, `{:unknown, {:model_switch_shown, name}}` with
     the model it names (F-796).

  On 2.1.354 a `/model` into a session whose prompt cache is warm switches only on the "Switch
  model?" dialog's Yes. `Inlet.command/4` presses it in the keys' own step when it names
  `model`, and the read-back above follows as for any switch. A dialog naming another model is
  never pressed: `{:unknown, {:model_switch, name}}`, the row unchanged. Either release saves a
  switch as the account's default for new sessions ("Set model to … and saved as your
  default"), in the config directory every session of the account shares.

  The bounds are the instance's (`switch_wait:`, `switch_read_back:`, `switch_fresh:`); options
  `wait:`, `read_back:` and `fresh:` (ms) set them for one call, and `timeout:` the call's own (by
  default their sum and the steps').

      Mailbox.set_model(mailbox, "app-main", "sonnet")
      #=> {:ok, %{model: "sonnet"}}
  """
  @spec set_model(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, %{model: String.t()}} | {:refused, term} | {:unknown, term}
  def set_model(mailbox, name, model, opts \\ []) do
    if ClaudeCLI.model?(model),
      do: switch(mailbox, name, {:model, model}, opts),
      else: {:refused, :unknown_model}
  end

  @doc """
  Switches interactive agent `name`'s running session to effort `level`, one of
  `ClaudeCLI.efforts/0`: `/effort <level>` typed and read back as `set_model/4` does, from the
  status line's `effort.level`. A confirmed switch writes `effort` with `effort_source`
  `"status_line"`. Answers `{:ok, %{effort: level}}`, `{:refused, :bad_effort}` for a level not
  in the list, and the rest as `set_model/4` does. Claude Code may lower a level the model does
  not take; the read-back then never names it, and the answer is `{:unknown, :no_read_back}`.

      Mailbox.set_effort(mailbox, "app-main", "high")
      #=> {:ok, %{effort: "high"}}
  """
  @spec set_effort(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, %{effort: String.t()}} | {:refused, term} | {:unknown, term}
  def set_effort(mailbox, name, level, opts \\ []) do
    if level in ClaudeCLI.efforts(),
      do: switch(mailbox, name, {:effort, level}, opts),
      else: {:refused, :bad_effort}
  end

  # The instance's bounds, under the caller's own: the call waits for them all, each read of
  # the reading and each pass a step, and the Inlet's write its own bound.
  defp switch(mailbox, name, change, opts) do
    with {:ok, bounds} <- call(mailbox, :switch_bounds, []) do
      bounds = Map.merge(bounds, Map.new(Keyword.take(opts, [:wait, :read_back, :fresh])))

      timeout =
        Keyword.get(opts, :timeout, bounds.wait + bounds.read_back + @switch_inlet + 5 * @step)

      call(mailbox, {:switch, name, change, bounds}, timeout: timeout)
    end
  end

  defp call(mailbox, request, opts) do
    timeout = Keyword.get(opts, :timeout, @step)
    GenServer.call(mailbox, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_mailbox}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @step)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         host = Keyword.fetch!(opts, :host),
         {:ok, agents} <- Agents.open(Keyword.fetch!(opts, :sessions_db), host),
         {:ok, hosts} <- hosts(opts[:hosts], opts[:sessions_db]) do
      s = Map.new(~w(grants stream host)a, &{&1, Keyword.fetch!(opts, &1)})
      s = Map.put(s, :hosts, hosts)
      notify = Keyword.get(opts, :notify, fn _ -> :ok end)
      # The interactive transports' parts: the waiter with `intake:`, the typed write with
      # `inlet:`, both settled by the transcript. With neither, a main session has no transport.
      waiter =
        if opts[:intake] || opts[:inlet],
          do: Map.new(~w(transcripts accounts)a, &{&1, Keyword.fetch!(opts, &1)}),
          else: %{}

      bound = Keyword.get(opts, :take_bound, @take_bound)
      waiter = Map.merge(waiter, %{intake: opts[:intake], bound: bound})

      typed =
        if opts[:inlet],
          do: %{
            inlet: opts[:inlet],
            registry: Keyword.fetch!(opts, :registry),
            wait_bound: Keyword.get(opts, :wait_bound, @wait_bound)
          }

      # `calls`: row id to the call that took it; `waits`: key to the call waiting for it;
      # `hands`: a hand-on's task ref to the row it hands on and what its answer writes.
      s = Map.merge(s, %{db: db, agents: agents, notify: notify, calls: %{}, waits: %{}})

      s =
        Map.merge(s, %{home: opts[:home], os: Keyword.get_lazy(opts, :os, &Programs.local_os/0)})

      s = Map.merge(s, %{hands: %{}, launching: MapSet.new()})
      # `pass`: the reader task of the settle under way; `again`: nil, or a pass is due after
      # it (true when it reads waiter rows); `first`: the first pass reads Stream's logs first.
      s = Map.merge(s, %{pass: nil, again: nil, first: true})
      # `host_word`: the number of the last word of another host that was looked at, nil until the
      # start has looked at every row (F-972).
      s = Map.put(s, :host_word, nil)
      # `repay_timer`: the `:repay` timer armed while a message is owed (F-810).
      # `operators`: the rows to the operator an earlier build stored are not yet kept (F-810).
      # `pass_timer`: the `:pass` timer, armed once after a pass that must be made again.
      # `unwritten`: the rows whose due file could not be written since that timer last ran.
      s = Map.merge(s, %{repay_timer: nil, operators: true, pass_timer: nil})
      s = Map.put(s, :unwritten, MapSet.new())
      s = Map.put(s, :frame, Keyword.get(opts, :frame, &frame/1))
      s = Map.put(s, :acts, opts[:acts])
      s = Map.put(s, :refused_models, Keyword.get(opts, :refused_models, []))
      s = Map.put(s, :replaced_models, Keyword.get(opts, :replaced_models, %{}))
      s = Map.put(s, :sessions, opts[:sessions])
      # `marks`: each account's mark as the last pass read it, with when (F-881).
      s = Map.merge(s, %{marked: opts[:marked], marks: %{}})

      s =
        Map.put(s, :switch, %{
          wait: Keyword.get(opts, :switch_wait, @switch_wait),
          read_back: Keyword.get(opts, :switch_read_back, @read_back),
          fresh: Keyword.get(opts, :switch_fresh, @fresh)
        })

      s = Map.put(s, :delegate, Keyword.get(opts, :delegate, fn _ -> nil end))
      s = Map.put(s, :notify_asks, Keyword.get(opts, :notify_asks, true))
      bound = Keyword.get(opts, :deliver_bound, @deliver_bound)
      s = Map.merge(s, %{deliver_bound: bound, expiry: nil})

      s =
        Map.put(
          s,
          :tool_context_bound,
          Keyword.get(opts, :tool_context_bound, @tool_context_bound)
        )

      held = Keyword.get(opts, :held_bound, @held_bound)
      s = Map.merge(s, %{held_bound: held, told_held: MapSet.new()})
      s = Map.put(s, :news_bound, Keyword.get(opts, :news_bound, @news_bound))
      # `unreached`: the rows whose read the last pass cut (F-767, F-835). A restart loses it,
      # and the next pass reads in id order once.
      s = Map.put(s, :unreached, MapSet.new())
      s = Map.put(s, :read_bound, Keyword.get(opts, :read_bound, @read_bound))
      {:ok, Map.merge(s, %{waiter: waiter, typed: typed}), {:continue, :read}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  defp hosts(nil, _path), do: {:ok, nil}

  defp hosts(%{home: _, order: _} = hosts, path),
    do: with({:ok, db} <- Hosts.open(path), do: {:ok, Map.put(hosts, :db, db)})

  # A restart settles what it finds marked, from Stream's rows read to the end of each log; a
  # row a call took finds no call in memory, and is due again. A waiter's or typed row is settled
  # at its take bound, which no timer of the last process carries over; a headless start's first
  # line, at its start's deadline; a launch row has none, but one whose start's answer never
  # came is read again at that start's deadline (F-284).
  @impl true
  def handle_continue(:read, s) do
    for %{via: via, status: "sending", sent_at: at} <- Table.open_rows(s.db),
        via in ["waiter", "typed", "stream"],
        is_integer(at),
        do: bound(s, at)

    for %{via: "launch", status: "sending", sent_at: at, at: nil} <- Table.open_rows(s.db),
        is_integer(at),
        do: at_deadline(at)

    # A `now` row the last process left sending may have gone in: its bound makes it unknown,
    # and its marker settles it (`Delivery.tla`'s MailboxRestart, ToolContextTimeout, MarkerSettle).
    for %{via: "tool_context", sent_at: at} <- Table.open_rows(s.db),
        is_integer(at),
        do: tool_context_timer(s, at)

    # A row the Inlet refused waits for its wait bound, which runs from that refusal (F-240).
    for %{status: "queued"} = m <- Table.open_rows(s.db),
        Transport.Typed.stuck?(m.attempt),
        do: wait_timer(s, m)

    {:noreply, settle(s, true)}
  end

  def handle_continue(:settle, s), do: {:noreply, settle(s)}

  @impl true
  def handle_cast({:cue, transcript?}, s),
    do: {:noreply, ticked(s, &settle(&1, transcript?)) |> repaid()}

  @impl true
  def handle_call(request, from, state) do
    # A read takes no write lock, so its answer never says the store is busy.
    if read?(request),
      do: handle_request(request, from, state),
      else: Skip.call(state, fn -> handle_request(request, from, state) end)
  end

  @read_calls [
    :check_answer,
    :asked,
    :reply,
    :open_to,
    :due,
    :notices,
    :stored_after,
    :held,
    :pending,
    :awaited,
    :widgets,
    :hooked_into
  ]

  defp read?(request) when request in [:open_asks, :switch_bounds], do: true
  defp read?(request) when is_tuple(request), do: elem(request, 0) in @read_calls
  defp read?(_request), do: false

  defp handle_request({:message, from, to, text, sent}, _from, s) do
    {key, ref, quiet} = {sent[:key], sent[:ref], Map.get(sent, :quiet, false)}
    mode = Map.get(sent, :mode, :now)
    wake = Map.get(sent, :wake, true)

    with true <-
           (Enum.all?([from, to, text], &(is_binary(&1) and &1 != "")) and
              (is_nil(key) or is_binary(key))) or {:refused, {:bad, :message}},
         true <- is_nil(ref) or (is_binary(ref) and ref =~ @ref) or {:refused, {:bad, :ref}},
         true <- is_boolean(quiet) or {:refused, {:bad, :quiet}},
         true <- mode in [:now, :next_turn] or {:refused, {:bad, :mode}},
         true <- wake in [true, false, :news] or {:refused, {:bad, :wake}},
         grants = Grants.read(s.grants),
         :ok <- Grants.may_message?(grants, from, to),
         :ok <- carried(s, grants, to),
         :ok <- reachable(s, to, wake) do
      row = %{from: from, to: to, text: text, uuid: Stream.uuid(), kind: "msg"}
      row = Map.merge(row, %{ref: ref, quiet: quiet, mode: Atom.to_string(mode), wake: wake})
      row = if key, do: Map.put(row, :reply_to, message_key(from, to, key)), else: row
      row = Map.put(row, :word_due, word_due?(s, from, to, wake))

      case put(s, row) do
        # A repeat answers as the first send did, so the sender need not tell the two apart.
        nil when is_binary(key) ->
          {:reply, {:ok, {:queued, Table.answer(s.db, message_key(from, to, key)).id}}, s}

        id ->
          announce(s, id)
          {:reply, {:ok, {:queued, id}}, s, {:continue, :settle}}
      end
    else
      refused -> {:reply, refused, s}
    end
  end

  # Delivery.tla's ToolContextTake: the `now` rows queued to `to`, marked sending in one write
  # before the hook's answer carries them; `settle_tool_context` settles them. Only before
  # `until`, so a caller that gave up on this call finds nothing taken; only to the session the
  # agent row names now, and only while no row to it is in flight, so `now` rows keep their
  # order.
  # `target/3`'s holds (a move, a limit, a seat, an end) keep them queued, as they keep any row.
  defp handle_request({:tool_context, to, session, room, until}, _from, s) do
    rows = Enum.filter(Table.open_rows(s.db), &(&1.to_agent == to))
    handing = handing(s)

    with true <- now() < until,
         false <- Enum.any?(rows, &in_flight?/1),
         {_, %{session_id: ^session} = srow} <- now_target(target(s, to, %{})),
         [_ | _] = taken <- now_rows(s, rows, handing, room) do
      # The reader's place in the session's transcript now, as a hand-on keeps it (F-835): the
      # hook's answer carries the rows, so their lines come after it. 0 when it has none.
      fields = [status: "sending", via: "tool_context", session_id: session, at: srow.pid]
      fields = fields ++ [attempt: nil, sent_at: now(), from_byte: offset(s, srow)]
      Store.transaction(s.db, fn -> for {m, _} <- taken, do: Table.update(s.db, m.id, fields) end)
      for {m, _} <- taken, do: announce(s, m.id)
      tool_context_timer(s, now())
      text = Enum.map_join(taken, "\n\n", &elem(&1, 1))
      # A quiet row asks for no answer, so the turn's result is not its.
      waking = for {m, _} <- taken, Agents.headless?(srow), not quiet?(m), do: m.uuid
      fold = %{stream: s.stream, session: session, uuids: waking}
      {:reply, {:ok, %{text: text, ids: Enum.map(taken, &elem(&1, 0).id), fold: fold}}, s}
    else
      _ -> {:reply, {:ok, :none}, s}
    end
  end

  # The headless sessions whose folds may have the rows `ids`, with their uuids.
  defp handle_request({:hooked_into, ids}, _from, s) do
    rows =
      for id <- ids,
          m = Table.get(s.db, id),
          tool_context_open?(m),
          Agents.headless?(Agents.get(s.agents, m.to_agent)),
          do: m

    {:reply, {:ok, {s.stream, Enum.group_by(rows, & &1.session_id, & &1.uuid)}}, s}
  end

  # Delivery.tla's ToolContextSettle, ToolContextPutBack and ToolContextPlugGone: only a row the
  # take left sending, or one the bound made unknown, moves. A row put back is due as it was,
  # not first, since nothing of it went in. An unknown one waits for its marker.
  defp handle_request({:settle_tool_context, ids, outcome}, _from, s) do
    moved =
      for id <- ids,
          m = Table.get(s.db, id),
          tool_context_open?(m),
          outcome != :unknown or m.status == "sending",
          do: id

    fields = tool_context_settled(outcome)
    # One answer carried them all or none, so they move together, as the take marked them.
    update = fn -> for id <- moved, do: Table.update(s.db, id, fields) end
    if moved != [], do: Store.transaction(s.db, update)
    for id <- moved, do: announce(s, id)
    {:reply, {:ok, moved}, s, {:continue, :settle}}
  end

  # The key goes in `reply_to`, whose unique index takes one row per key; a key is never a
  # row's uuid, since it carries its own prefix, nor a message's key, whose prefix is `msg:`.
  defp handle_request({:notify, to, text, key, kind, from, wake, quiet, mode}, _from, s) do
    with true <- kind in [:msg, :notice, :prompt, :notify] or {:refused, {:bad, :kind}},
         true <- mode in [:now, :next_turn] or {:refused, {:bad, :mode}},
         true <- wake in [true, false, :news] or {:refused, {:bad, :wake}},
         true <- is_boolean(quiet) or {:refused, {:bad, :quiet}},
         true <-
           (Enum.all?([to, text], &(is_binary(&1) and &1 != "")) and
              (is_nil(key) or is_binary(key))) or {:refused, {:bad, :message}},
         grants = Grants.read(s.grants),
         :ok <- Grants.may_use?(grants, to),
         # A prompt's notice is its asker's: an agent of the tree, never the framework.
         :ok <- if(kind == :prompt, do: Grants.may_use?(grants, from), else: :ok),
         from = if(kind == :prompt, do: from, else: @framework),
         # The operator is no agent: nothing would deliver to it.
         true <- to != Grants.operator(s.grants) or {:refused, {:not_an_agent, to}},
         :ok <- carried(s, grants, to) do
      row = %{
        from: from,
        to: to,
        text: text,
        uuid: Stream.uuid(),
        kind: Atom.to_string(kind),
        wake: wake,
        quiet: quiet,
        mode: Atom.to_string(mode)
      }

      stored(s, put(s, Map.put(row, :reply_to, key && "key:" <> key)))
    else
      refused -> {:reply, refused, s}
    end
  end

  defp handle_request({:ask, from, questions}, _from, s) do
    operator = Grants.operator(s.grants)

    with {:ok, questions} <- Ask.questions(questions),
         true <- is_binary(from) or {:refused, {:bad, :message}},
         true <- operator != nil or {:refused, :no_operator},
         true <- from != operator or {:refused, {:not_an_agent, from}},
         grants = Grants.read(s.grants),
         :ok <- Grants.may_use?(grants, from),
         # Read before the ask is stored, so a tree that cannot name the main stores nothing.
         {:ok, root} <- if(s.notify_asks, do: Grants.main_of(grants, from), else: {:ok, nil}) do
      row = %{from: from, to: operator, text: JSON.encode!(questions), kind: "ask"}

      case put(s, Map.put(row, :uuid, Stream.uuid())) do
        nil ->
          {:reply, {:unknown, :not_stored}, s}

        id ->
          announce(s, id)
          pushed(s, from, id, hd(questions)["header"], root)
      end
    else
      refused -> {:reply, refused, s}
    end
  end

  defp handle_request({:widgets, to, uuids}, _from, s) do
    if is_binary(to) and is_list(uuids) and length(uuids) <= @widgets_max and
         Enum.all?(uuids, &is_binary/1) do
      rows = s.db |> Table.by_uuids(Enum.uniq(uuids)) |> Enum.filter(&(&1.to_agent == to))
      answered = rows |> Enum.map(& &1.reply_to) |> Enum.filter(&is_binary/1) |> Enum.uniq()
      answered = Map.new(Table.by_uuids(s.db, answered), &{&1.uuid, &1})
      # F-860d: only the senders' rows, ended ones too; a name has one row.
      senders = for m <- rows, do: elem(sender_of(&answered[&1], m), 0)
      agents = Map.new(Agents.named(s.agents, senders), &{&1.name, &1})
      {:reply, {:ok, Map.new(rows, &{&1.uuid, widget(answered, agents, &1)})}, s}
    else
      {:reply, {:refused, {:bad, :uuids}}, s}
    end
  end

  # The query is the table's, which `Prompts` reads from the file itself (F-541).
  defp handle_request(:open_asks, _from, s), do: {:reply, {:ok, Table.open_asks(s.db)}, s}

  defp handle_request({:asked, id}, _from, s) do
    case Table.get(s.db, id) do
      %{kind: "ask"} = m -> {:reply, {:ok, Table.shown_ask(s.db, m)}, s}
      _ -> {:reply, {:refused, :no_ask}, s}
    end
  end

  # The answer's row is keyed by the ask's uuid in `reply_to`, whose unique index lets in the
  # first answer only, across restarts (`Team.tla`'s AnswerOnce).
  defp handle_request({:answer, id, answers, by}, _from, s) do
    with true <- by == nil or (is_binary(by) and String.trim(by) != "") or {:refused, {:bad, :by}},
         %{kind: "ask"} = m <- Table.get(s.db, id) || {:refused, :no_ask},
         questions = JSON.decode!(m.text),
         {:ok, answers} <- Ask.answers(questions, answers) do
      # The marker names the row's own uuid, so `check_answer` finds this row and no other.
      uuid = Stream.uuid()
      text = Ask.text(id, questions, answers) <> "\n" <> Ask.marker(id, uuid)
      row = %{from: m.to_agent, to: m.from_agent, text: text, answered_by: by || m.to_agent}
      row = Map.merge(row, %{uuid: uuid, kind: "answer", reply_to: m.uuid})
      # The labels as the app gave them, beside the agent's text (F-138's new-3).
      row = Map.put(row, :answer, JSON.encode!(answers))

      settle_ask(s, id, row)
    else
      %{} -> {:reply, {:refused, :no_ask}, s}
      refused -> {:reply, refused, s}
    end
  end

  # F-468: a read of the store only. The asker is checked against the ask's own row, so a
  # marker that names another agent's ask is refused. The whole stored answer comes back,
  # since a message can copy a real marker under other labels or text (F-468's new-3).
  defp handle_request({:check_answer, agent, id}, _from, s) do
    with {:ask, %{kind: "ask"} = m} <- {:ask, is_integer(id) && Table.get(s.db, id)},
         true <- m.from_agent == agent or {:refused, :not_yours},
         # A withdrawal holds the answer's key, and is no answer.
         %{kind: "answer"} = a <- Table.answer(s.db, m.uuid) || {:refused, :not_answered} do
      answers =
        for answer <- JSON.decode!(a.answer || "[]"),
            do: %{labels: answer["labels"] || [], text: answer["text"] || ""}

      # A row stored before `answered_by` was added has the operator as its sender.
      found = %{ask: id, answer_uuid: a.uuid, answered_by: a.answered_by || a.from_agent}
      found = Map.merge(found, %{labels: Enum.map(answers, & &1.labels), answers: answers})

      {:reply, {:ok, Map.put(found, :at, a.created_at)}, s}
    else
      {:refused, _} = refused -> {:reply, refused, s}
      {:ask, _} -> {:reply, {:refused, :unknown_ask}, s}
      %{kind: "withdrawn"} -> {:reply, {:refused, :not_answered}, s}
    end
  end

  # The withdrawal takes the same key as an answer, so the first of the two is the one settle.
  defp handle_request({:withdraw, id, reason}, _from, s) do
    with %{kind: "ask"} = m <- Table.get(s.db, id) || {:refused, :no_ask},
         true <- (is_binary(reason) and String.trim(reason) != "") or {:refused, {:bad, :reason}} do
      text = "Ask #{id} was withdrawn: " <> (reason |> String.split() |> Enum.join(" "))
      row = %{from: m.to_agent, to: m.from_agent, text: text, kind: "withdrawn"}
      settle_ask(s, id, Map.merge(row, %{uuid: Stream.uuid(), reply_to: m.uuid}))
    else
      %{} -> {:reply, {:refused, :no_ask}, s}
      refused -> {:reply, refused, s}
    end
  end

  defp handle_request({:take_back, key, reason}, _from, s) do
    m = Table.answer(s.db, "key:" <> key)

    answer =
      case m do
        nil ->
          {:refused, :no_message}

        %{status: "queued"} ->
          if MapSet.member?(handing(s), m.id) do
            {:refused, :on_its_way}
          else
            write(s, m, status: "undelivered", attempt: {:taken_back, reason})
            {:ok, :taken_back}
          end

        %{status: "delivered"} ->
          {:refused, :delivered}

        %{status: "unknown"} ->
          {:refused, :unknown}

        %{status: status} when status in ["undelivered", "ended"] ->
          {:ok, :taken_back}

        _sending ->
          {:refused, :on_its_way}
      end

    {:reply, answer, s}
  end

  # `Delivery.tla`'s `Withdraw`. The rows that waited behind it go in the pass that follows.
  defp handle_request({:withdraw_message, by, id}, _from, s) do
    m = Table.get(s.db, id)

    case m && withdrawable(s, m, by) do
      nil ->
        {:reply, {:refused, :unknown_message}, s}

      {:refused, _} = refused ->
        {:reply, refused, s}

      :ok ->
        if m.status == "queued", do: write(s, m, status: "withdrawn")
        {:reply, {:ok, %{id: id, to: m.to_agent, text: m.text}}, s, {:continue, :settle}}
    end
  end

  # F-644 (`Progress.tla`'s Report): the drop is in the report's own step, so no mark comes
  # between and carries a replaced notice in with the report.
  defp handle_request({:report, row, drops}, _from, s) do
    cond do
      not (is_list(drops) and Enum.all?(drops, &is_binary/1)) ->
        {:reply, {:refused, {:bad, :drops}}, s}

      not Enum.all?([row.from, row.to, row.text, row.uuid], &(is_binary(&1) and &1 != "")) ->
        {:reply, {:refused, {:bad, :message}}, s}

      true ->
        since = row[:since] || with %{created_at: at} <- Table.by_uuid(s.db, row.reply_to), do: at
        id = walk_put(s, row, since || 0)
        replaced(s, row.to, drops, row.reply_to)
        stored(s, id)
    end
  end

  defp handle_request({:store, row}, _from, s) do
    if Enum.all?([row.from, row.to, row.text, row.uuid], &(is_binary(&1) and &1 != "")),
      do: stored(s, put(s, row)),
      else: {:reply, {:refused, {:bad, :message}}, s}
  end

  # The mark before a start: one row in flight per addressee, the first due, for the process
  # the start makes; its transcript's offset now bounds what its settle reads. The row is in
  # `launching` until the start's answer: no evidence settles it before.
  defp handle_request({:launch, to, deadline, via}, caller, s) do
    # Rides whose carrier settled go back first, so they ride this start (F-488).
    s = settle_rides(s)
    rows = for %{to_agent: ^to} = m <- Table.open_rows(s.db), do: m

    case {Enum.filter(rows, &in_flight?/1), List.wrap(carrier(rows))} do
      _ when via == :launch and not is_map_key(s.waiter, :transcripts) ->
        {:reply, {:refused, :no_transcripts}, s}

      {[_ | _] = sending, _} ->
        {:reply, {:refused, {:sending, Enum.map(sending, & &1.id)}}, s}

      {[], []} ->
        {:reply, {:ok, :none}, s}

      # Delivery.tla's stream row for a start: marked while no process of it runs (`at` nil),
      # for the session the agent row names at a resume, or the start's answer names.
      {[], [m]} when via == :stream ->
        with {:ok, text, rides} <- stream_line(s, m) do
          ride(s, m, rides)
          srow = Agents.get(s.agents, to)
          mark = [status: "sending", via: "stream", session_id: srow && srow.session_id, at: nil]
          write(s, m, mark ++ [attempt: nil, sent_at: deadline])
          at_deadline(deadline)
          s = %{s | launching: MapSet.put(s.launching, m.id)}
          {:reply, {:ok, %{id: m.id, uuid: m.uuid, text: text}}, s}
        else
          # The start is refused with a brief or a word to go on, and its caller ends it. Another
          # row would refuse every start after this one too, so it ends and the next row is read.
          {:refused, {:too_long, :no_home}} when m.kind not in ["brief", "resume"] ->
            handle_request({:launch, to, deadline, via}, caller, too_long(s, m))

          refused ->
            {:reply, refused, s}
        end

      # A resume's offset is read in a task, which answers the caller (`launch_offset/5`).
      {[], [m]} ->
        with {:ok, text, rides} <- launch_text(s, to, m) do
          ride(s, m, rides)
          srow = Agents.get(s.agents, to)
          sid = srow && srow.session_id
          mark = [status: "sending", via: "launch", session_id: sid, at: nil, attempt: nil]
          from = if is_binary(sid), do: nil, else: 0
          write(s, m, mark ++ [from_byte: from, sent_at: deadline])
          at_deadline(deadline)
          s = %{s | launching: MapSet.put(s.launching, m.id)}
          reply = {:ok, %{id: m.id, uuid: m.uuid, text: text}}

          if is_binary(sid),
            do: {:noreply, launch_offset(s, m, srow, caller, reply)},
            else: {:reply, reply, s}
        else
          other -> {:reply, other, s}
        end
    end
  end

  defp handle_request({:launched, id, answer}, _from, s) do
    s = %{s | launching: MapSet.delete(s.launching, id)}

    case {Table.get(s.db, id), answer} do
      # A headless start's first line went in through Stream before its init: its fold settles
      # it from now on, as any stream row.
      {%{status: "sending", via: "stream"} = m, {:ok, %{session_id: sid}}} ->
        write(s, m, session_id: sid, sent_at: nil, attempt: nil)
        {:reply, {:ok, "sending"}, s, {:continue, :settle}}

      # A start refused after its hold (a stop of one never confirmed) may have written the
      # line: the fold of the session it was held as decides, as at any exit; one refused
      # before it holds no line of it, and the row is due again.
      {%{status: "sending", via: "stream"} = m, {:refused, why}} ->
        sid = m.session_id || session_of(s, m)
        write(s, m, session_id: sid, sent_at: nil, attempt: why)
        {:reply, {:ok, "sending"}, s, {:continue, :settle}}

      # Unknown: the start's deadline, kept as `sent_at`, bounds the wait for its line.
      {%{status: "sending", via: "stream"} = m, {_unknown, why}} ->
        write(s, m, attempt: why)
        if is_integer(m.sent_at), do: bound(s, m.sent_at)
        {:reply, {:ok, "sending"}, s, {:continue, :settle}}

      # The mark's offset is of the session the agent row named before the start: a resume's,
      # whose transcript the start writes on. A new session's transcript is read from its start.
      {%{status: "sending", via: "launch"} = m, {:ok, %{session_id: sid} = started}} ->
        from = if sid == m.session_id, do: m.from_byte, else: 0
        fields = [session_id: sid, from_byte: from, at: started[:pid], sent_at: now()]
        write(s, m, fields ++ [attempt: nil])
        {:reply, {:ok, "sending"}, s}

      {%{status: "sending", via: "launch"} = m, {:refused, why}} ->
        write(s, m, status: "queued", via: nil, at: nil, sent_at: nil, attempt: why)
        {:reply, {:ok, "queued"}, s, {:continue, :settle}}

      {%{status: "sending", via: "launch"} = m, {_unknown, why}} ->
        write(s, m, attempt: why)
        {:reply, {:ok, "sending"}, s}

      {%{status: status}, _} ->
        {:reply, {:refused, {:not_launched, status}}, s}

      {nil, _} ->
        {:reply, {:refused, :no_message}, s}
    end
  end

  # Delivery.tla's MarkLost: the mark's caller never got its answer and starts nothing. A mark
  # an earlier process made is out of hand (NoStart's case, F-593): the caller's word that no
  # start comes stands for the deadline that would say so. A start's ok answer sets a launch
  # row's `at` and clears a stream row's `sent_at`, so a started row never matches.
  defp handle_request({:launch_lost, to, deadline}, _from, s) do
    rows =
      for %{to_agent: ^to, status: "sending", sent_at: ^deadline} = m <- Table.open_rows(s.db),
          m.via in ["launch", "stream"] and m.at == nil,
          do: m

    lost = fn m, s ->
      write(s, m, status: "queued", via: nil, at: nil, sent_at: nil, attempt: :launch_lost)
      %{s | launching: MapSet.delete(s.launching, m.id)}
    end

    case steps(s, rows, lost) do
      {:ok, s} -> {:reply, {:ok, Enum.map(rows, & &1.id)}, s}
      {:busy, s} -> {:reply, {:unknown, :store_busy}, s}
    end
  end

  defp handle_request({:ended, to}, _from, s) do
    rows = for %{to_agent: ^to, status: "queued"} = m <- Table.open_rows(s.db), do: m
    {:reply, {:ok, end_rows(s, rows, "its start was refused")}, s}
  end

  defp handle_request({:ended_while_sending, to}, _from, s) do
    srow = Agents.get(s.agents, to)

    if srow != nil and Agents.free?(srow) do
      rows = for %{to_agent: ^to, status: "sending"} = m <- Table.open_rows(s.db), do: m

      case unknown(s, rows) do
        {:ok, s} -> {:reply, {:ok, Enum.map(rows, & &1.id)}, s}
        {:busy, s} -> {:reply, {:unknown, :store_busy}, s}
      end
    else
      {:reply, {:refused, {:not_free, srow && srow.status}}, s}
    end
  end

  defp handle_request({:settle_row, row}, _from, s) do
    reply =
      case if(is_integer(row), do: Table.get(s.db, row), else: Table.by_uuid(s.db, row)) do
        nil ->
          {:refused, :no_message}

        %{status: "queued"} = m ->
          write(s, m, status: "ended")
          {:ok, :ended}

        %{status: "sending"} ->
          {:refused, {:not_queued, "sending"}}

        %{status: status} ->
          {:ok, status}
      end

    {:reply, reply, s}
  end

  defp handle_request({:await, to, key, deadline}, from, s) do
    answer = Table.answer(s.db, key)
    m = holder(s, answer, 16)

    cond do
      Map.has_key?(s.waits, key) ->
        {:reply, {:refused, :awaited}, s}

      m != nil and m.status != "queued" ->
        {:reply, {:refused, not_taken(answer, m)}, s}

      true ->
        # A call with no time left takes only a row it can take now, and never waits.
        left = deadline - System.monotonic_time(:millisecond)
        # The timer names this wait: one a take or a 0 ms answer canceled too late must not end
        # a later wait on the same key.
        ref = make_ref()
        timer = Process.send_after(self(), {:waited, key, ref}, max(left, 0))
        # The caller's own end drops its wait, and is seen for the row it takes (CallerSeen).
        seen = Process.monitor(elem(from, 0))
        w = %{from: from, to: to, deadline: deadline, timer: timer, ref: ref, seen: seen}
        s = put_in(s.waits[key], w)
        s = take_waiting(s)

        if left <= 0 and Map.has_key?(s.waits, key) do
          {:reply, {:unknown, :timeout}, drop_wait(s, key)}
        else
          {:noreply, s}
        end
    end
  end

  defp handle_request({:take_report, to, name}, {pid, _tag}, s) do
    with %{from_agent: ^to, uuid: key} <- Table.brief(s.db, name),
         false <- Map.has_key?(s.waits, key),
         %{} = answer <- Table.answer(s.db, key),
         %{status: "queued", to_agent: ^to} = m <- holder(s, answer, 16),
         false <- MapSet.member?(handing(s), m.id),
         true <- first?(s, m) do
      {row, s} = call_takes(s, m, answer.kind, pid)
      {:reply, {:ok, row}, s}
    else
      _ -> {:reply, {:refused, :not_due}, s}
    end
  end

  defp handle_request({:told, id, written}, _from, s) do
    case Table.get(s.db, id) do
      # The write comes before the demonitor (F-810): a busy store puts back the state from
      # before the call, and the monitor it keeps must still be live, so the caller's end
      # still makes the row due again.
      %{status: "sending", via: "call"} = m ->
        if written == :written do
          write(s, m, status: "delivered", delivered_at: now())
          {:reply, {:ok, :delivered}, unwatch(s, id), {:continue, :settle}}
        else
          again(s, m, :write_failed)
          {:reply, {:ok, :queued}, unwatch(s, id), {:continue, :settle}}
        end

      %{status: status} ->
        {:reply, {:refused, {:not_taken, status}}, s}

      nil ->
        {:reply, {:refused, :no_message}, s}
    end
  end

  defp handle_request({:status, id}, _from, s),
    do: {:reply, shown(Table.get(s.db, id) || {:refused, :no_message}), s}

  defp handle_request({:answered, from, uuid, answer, opts}, _from, s) do
    m = Table.by_uuid(s.db, uuid)

    cond do
      m == nil ->
        {:reply, {:refused, :no_message}, s}

      # A quiet row asks for no answer (F-488).
      m.to_agent != from or m.kind not in [nil, "msg"] or quiet?(m) ->
        {:reply, {:refused, :not_a_message}, s}

      m.status != "delivered" ->
        {:reply, {:refused, :not_delivered}, s}

      sender(s, m) == nil ->
        {:reply, {:refused, :no_sender}, s}

      true ->
        row = m |> answer_row(sender(s, m), outcome(answer)) |> or_news(m, opts[:open] == true)

        row =
          if row.kind == "reply",
            do: row |> Map.put(:head, opts[:head]) |> waits(from, opts[:until]),
            else: row

        stored(s, walk_put(s, row, m.delivered_at || m.created_at))
    end
  end

  defp handle_request({:answer_to, key}, _from, s),
    do: {:reply, answer_shown(s, key), s}

  # The checks of a reload or a reconnect read here, its write in a task that answers the caller
  # itself: the turn read again in the Inlet's step, as a typed row's is (`type_line/4`).
  defp handle_request({:operator_command, write, name, hold, timeout}, from, s) do
    row = s.agents |> Agents.get(name) |> Agents.unheld(div(now(), 1000))
    typable = row && Inlet.typable(row.release)

    cond do
      row == nil ->
        {:reply, {:refused, {:no_agent, name}}, s}

      Agents.headless?(row) ->
        {:reply, {:refused, :headless}, s}

      s.typed == nil ->
        {:reply, {:refused, :no_inlet}, s}

      # Before the pass: the session would be left with no waiter, and nothing can be typed.
      typable != :ok ->
        {:reply, typable, s}

      true ->
        case pass(s, name, row) do
          {_, _} = answer ->
            {:reply, answer, s}

          passed ->
            reads = Map.take(s, [:agents, :typed, :waiter])
            turn = fn -> turn_now(reads, name, row.pid) end
            opts = [release: row.release, turn: turn, timeout: timeout]
            inlet = s.typed.inlet
            mailbox = self()
            type = fn -> write.(inlet, name, opts) end
            back = fn -> GenServer.call(mailbox, {:reload_pass, name, row}, @step) end
            deadline = now() + hold

            Task.start(fn ->
              GenServer.reply(from, guarded(fn -> reload(passed, type, back, deadline) end))
            end)

            {:noreply, s}
        end
    end
  end

  # The pass a reload comes back for (`Reload.tla`'s `SecondPass`).
  defp handle_request({:reload_pass, name, row}, _from, s), do: {:reply, pass(s, name, row), s}

  # The switch's checks of the row read here; its wait, keys and read-back in a task that
  # answers the caller itself, each pass back in this process's step (`switch_pass`).
  defp handle_request({:switch, name, change, bounds}, from, s) do
    row = s.agents |> Agents.get(name) |> Agents.unheld(div(now(), 1000))

    allowed =
      with {:model, model} <- change,
           do: ClaudeCLI.allowed(model, s.refused_models, s.replaced_models)

    cond do
      match?({:refused, _}, allowed) ->
        {:reply, allowed, s}

      row == nil ->
        {:reply, {:refused, {:no_agent, name}}, s}

      Agents.headless?(row) ->
        {:reply, {:refused, :headless}, s}

      row.status in ["stopped", "ended"] ->
        {:reply, {:refused, :ended}, s}

      row.status != "running" ->
        {:reply, {:refused, {:not_running, row.status}}, s}

      s.typed == nil ->
        {:reply, {:refused, :no_inlet}, s}

      s.sessions == nil ->
        {:reply, {:refused, :no_sessions}, s}

      true ->
        reads = Map.take(s, [:agents, :typed, :waiter, :sessions])
        mailbox = self()

        Task.start(fn ->
          GenServer.reply(from, guarded(fn -> switching(mailbox, reads, row, change, bounds) end))
        end)

        {:noreply, s}
    end
  end

  defp handle_request({:switch_pass, name, pid}, _from, s),
    do: {:reply, switch_pass(s, name, pid), s}

  defp handle_request(:switch_bounds, _from, s), do: {:reply, {:ok, s.switch}, s}

  defp handle_request({:reply, id}, _from, s) do
    case Table.get(s.db, id) do
      %{uuid: uuid} = m ->
        case Table.answer(s.db, uuid) || in_place(s, m) do
          nil -> {:reply, {:refused, :no_answer}, s}
          answer -> {:reply, with_text(shown(answer), answer), s}
        end

      nil ->
        {:reply, {:refused, :no_message}, s}
    end
  end

  defp handle_request({:stored_after, above}, _from, s) do
    {last, to} = Table.stored_after(s.db, above)
    {:reply, {:ok, %{last: last, to: if(above, do: to, else: :all)}}, s}
  end

  defp handle_request({:open_to, to, which}, _from, s) do
    ids =
      for %{to_agent: ^to} = m <- Table.open_rows(s.db),
          (which == :open and holds?(m)) or (which == :waking and holds?(m) and not news?(m)) or
            m.status == "sending",
          do: m.id

    {:reply, {:ok, ids}, s}
  end

  defp handle_request({:due, names, keys}, _from, s) do
    held = for m <- Table.open_rows(s.db), holds?(m), do: m
    ids = Enum.group_by(held, & &1.to_agent, & &1.id)
    answers = for key <- keys, {:ok, row} <- [answer_shown(s, key)], into: %{}, do: {key, row}
    open = Map.new(names, &{&1, Map.get(ids, &1, [])})
    news = for m <- held, news?(m), do: m.id
    reply = %{open: open, news: news, answers: answers, words: Table.words(s.db, names)}
    {:reply, {:ok, reply}, s}
  end

  defp handle_request({:notices, to, uuid, later}, _from, s) do
    from = with(%{id: id} <- later && Table.by_uuid(s.db, later), do: id)

    rows =
      for m <- Table.notices(s.db, to, uuid) do
        carrier = if m.via == "ride", do: Table.get(s.db, m.at)
        marks = for %{uuid: mark} <- [m, carrier], is_binary(mark), do: mark
        %{key: key(m.reply_to), status: m.status, marks: marks, later: from == nil or m.id > from}
      end

    {:reply, {:ok, rows}, s}
  end

  # `Owed.tla`'s Close, Word, Gone and Overdue.
  defp handle_request({:word, name, uuid, what, opts}, _from, s) do
    open = for %{to_agent: ^name} = m <- Table.open_rows(s.db), holds?(m), do: m.id

    case Table.words(s.db, [name]) do
      %{^name => %{uuid: ^uuid, answer: nil}} ->
        {:reply, {:refused, :not_answered}, s}

      %{^name => %{uuid: ^uuid}} when open != [] and is_map_key(opts, :rest) ->
        {:reply, {:refused, {:open, open}}, s}

      %{^name => %{uuid: ^uuid} = m} ->
        id =
          Store.transaction(s.db, fn ->
            :ok = Table.word_paid(s.db, name, m.id)
            if what != :none, do: put(s, word_row(s, name, m, what, opts))
          end)

        if what == :none, do: {:reply, {:ok, :closed}, s}, else: stored(s, id)

      _none ->
        {:reply, {:refused, :not_due}, s}
    end
  end

  # `Owed.tla`'s End and CarriedIsHeld (F-1084): the row the word names is found as `held/6` does.
  defp handle_request({:word_had, name, uuid, reply, key}, _from, s) do
    with %{from_agent: parent, to_agent: ^name} = m <- Table.by_uuid(s.db, uuid),
         %{from_agent: @framework, to_agent: ^parent, status: "queued"} = word <-
           Table.answer(s.db, "key:" <> key),
         given = m.delivered_at || m.created_at,
         id when is_integer(id) <- Table.carrier(s.db, name, parent, reply, given),
         %{status: "delivered"} <- Table.get(s.db, id) do
      :ok = Table.carry_queued(s.db, word.id, id)
      announce(s, word.id)
      {:reply, {:ok, :carried}, s}
    else
      _left -> {:reply, {:ok, :left}, s}
    end
  end

  defp handle_request({:wake_news, name, until, since}, _from, s) do
    wake = fn -> Table.wake_news(s.db, name, until, since) end
    {due, in?} = Store.transaction(s.db, wake)
    for id <- due, do: announce(s, id)
    {:reply, {:ok, %{due: due, in: in?}}, s, {:continue, :settle}}
  end

  defp handle_request({:held, at}, _from, s), do: {:reply, {:ok, held_now(s, at)}, s}

  defp handle_request({:pending, to}, _from, s) do
    rows =
      for %{to_agent: ^to} = m <- Table.open_rows(s.db),
          do: %{
            id: m.id,
            from: m.from_agent,
            kind: m.kind,
            status: m.status,
            wake: not quiet?(m),
            via: m.via,
            sent_at: if(m.via == "host", do: nil, else: m.sent_at)
          }

    {:reply, {:ok, rows}, s}
  end

  # F-798: the turn is read in a task, since this process waits on no file. The refs name the
  # waits that began before the read, so a later turn's wait on the same key is never dropped.
  defp handle_request({:awaited, to}, from, s) do
    waits = for {key, %{to: ^to} = w} <- s.waits, do: {key, w.ref}
    row = if waits != [] and s.typed != nil, do: Agents.get(s.agents, to)

    if row == nil or Agents.headless?(row) do
      {:reply, {:ok, Enum.map(waits, &elem(&1, 0))}, s}
    else
      reads = Map.take(s, [:agents, :typed, :waiter])
      mailbox = self()

      Task.start(fn ->
        turn = guarded(fn -> turn_now(reads, to, row.pid) end)
        send(mailbox, {:turn_read, from, waits, turn in [:ok, {:refused, :waiter}]})
      end)

      {:noreply, s}
    end
  end

  # A waiter's row reached its take bound: settled now, by the transcript as it is.
  @impl true
  def handle_info(:bound, s), do: {:noreply, settle(s, true)}

  # A hand-on's answer: the row is settled by it as the transport says, and evidence reads it
  # again from the next settle on.
  # An answer that kept the mark is settled at once: evidence that came in meanwhile was left.
  # A refusal is not settled at once (F-844): the pass would read the stored rows as before
  # and hand the row on again, two row writes a round for as long as the part refuses. The
  # `:pass` timer's pass, or an earlier cue, tries it again. A refusal for good (`stuck?`) asks
  # its own pass at once, for its wake line (`refused/2`).
  # A pass's reads: applied here, then the pass a cue asked for meanwhile, if any.
  # A pass's writes are a cue's settle: a busy store stops them at the step it met (F-469),
  # and the next cue or bound reads again.
  def handle_info({ref, read}, %{pass: ref} = s) do
    Process.demonitor(ref, [:flush])
    s = %{ticked(s, &applied(&1, read)) | pass: nil}
    s = with %{unreached: ids} <- read, do: %{s | unreached: ids}, else: (_raised -> s)
    again = s.again

    {:noreply, if(again == nil, do: s, else: ticked(%{s | again: nil}, &settle(&1, again)))}
  end

  def handle_info({ref, answer}, %{hands: hands} = s) when is_map_key(hands, ref) do
    Process.demonitor(ref, [:flush])
    {m, _after_hand} = hands[ref]
    s = handed(s, ref, answer)

    case written(answer) do
      {:refused, _} -> {:noreply, pass_later(s)}
      # A link that does not answer is asked again at the timer too, not at once (F-929).
      {:unknown, _} when m.via == "host" -> {:noreply, pass_later(s)}
      _ -> {:noreply, s, {:continue, :settle}}
    end
  end

  # A task's answer that no pass or hand-on holds: never a crash of the Mailbox (F-469).
  def handle_info({ref, answer}, s) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    Logger.warning("Mailbox took an answer no step holds: #{inspect(answer, limit: 5)}")
    {:noreply, s}
  end

  def handle_info({:waited, key, ref}, s) do
    case s.waits[key] do
      %{ref: ^ref, from: from} ->
        GenServer.reply(from, {:unknown, :timeout})
        {:noreply, waits_ended(s, [key])}

      _stale ->
        {:noreply, s}
    end
  end

  def handle_info({:turn_read, from, waits, ended?}, s) do
    waits = for {key, ref} <- waits, match?(%{ref: ^ref}, s.waits[key]), do: key

    if ended? do
      for key <- waits, do: GenServer.reply(s.waits[key].from, {:unknown, :turn_ended})
      GenServer.reply(from, {:ok, []})
      {:noreply, waits_ended(s, waits)}
    else
      GenServer.reply(from, {:ok, waits})
      {:noreply, s}
    end
  end

  # CallerSeen: the process that took a row ended before it said how its write went. The write
  # may have reached the agent; the row is due again, for another transport.
  # A hand-on's task ended with no answer: the write may have gone in, as an unknown answer.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{hands: hands} = s)
      when is_map_key(hands, ref),
      do: {:noreply, handed(s, ref, {:unknown, {:exit, reason}}), {:continue, :settle}}

  # A DOWN comes once, so a busy store keeps it owed (F-810, `Skip.owe/4`), its call's monitor
  # still in `calls`, and it runs again. Its one write comes before its announce, so a run that
  # met the busy store changed nothing; a second run finds no monitor and does nothing.
  def handle_info({:DOWN, ref, :process, _pid, _reason} = down, s) do
    case Enum.find(s.calls, fn {_id, r} -> r == ref end) do
      {id, _} ->
        s = owing(s, down, &gone(&1, id))
        {:noreply, if(down in Skip.owed(s), do: s, else: settle(s))}

      # An owed DOWN whose row a `told` settled since: nothing is left to do, so it is repaid.
      nil ->
        # A DOWN of a process that waits ends its waits; neither writes the store.
        gone = for {key, %{seen: ^ref}} <- s.waits, do: key
        s = if(down in Skip.owed(s), do: owing(s, down, & &1), else: s)
        {:noreply, waits_ended(s, gone)}
    end
  end

  # The owed messages go again after a cue that met no busy store, or at `@repay` while one is
  # owed: a quiet Mailbox gets no cue, and a `sending` row holds back a move of its agent.
  def handle_info(:pass, s) do
    s = %{s | pass_timer: nil, unwritten: MapSet.new()}
    {:noreply, ticked(s, &settle(&1, true))}
  end

  def handle_info(:repay, s),
    do: {:noreply, %{s | repay_timer: nil} |> Skip.repay() |> repay_later()}

  defp gone(s, id) do
    s = %{s | calls: Map.delete(s.calls, id)}
    with %{status: "sending", via: "call"} = m <- Table.get(s.db, id), do: again(s, m, :gone)
    s
  end

  defp owing(s, message, work), do: Skip.owe(__MODULE__, s, message, work) |> repay_later()

  # After a cue: only when it met no busy store, so a held store is not met twice per cue.
  defp repaid(s), do: if(Skip.count(s).streak == 0, do: Skip.repay(s), else: s)

  defp repay_later(%{repay_timer: nil} = s) do
    if Skip.owed(s) != [],
      do: %{s | repay_timer: Process.send_after(self(), :repay, @repay)},
      else: s
  end

  defp repay_later(s), do: s

  # The one store: a row to the operator is no session's, so it is `kept` from the start and
  # out of `Table.open_rows/1`: no settle reads it again (F-138's new-1).
  defp put(s, row) do
    operator = Grants.operator(s.grants)
    row = if operator && row.to == operator, do: Map.put(row, :status, "kept"), else: row
    Table.store(s.db, row)
  end

  # F-642 (`Reply.tla`'s OneCopy and StaleNeverDelivered): a delegate's report or reply reaches
  # its addressee once, and never after a later one that names another head. A row of the
  # delegate's to it since `since` that holds the same text carries it; a reply naming a head
  # supersedes the earlier ones not yet delivered. A row to the operator is kept as before.
  defp walk_put(s, %{kind: "reply"} = row, since) do
    {tail, row} = Map.pop(row, :tail)
    operator = Grants.operator(s.grants)

    carrier =
      row.to != operator &&
        (not failed?(row) && Table.carrier(s.db, row.from, row.to, row.text, since, row[:turn]))

    row =
      cond do
        carrier -> carried(row, carrier)
        row.to == operator -> row
        true -> told_in_part(s, row)
      end

    row = if tail, do: %{row | text: row.text <> "\n\n" <> tail}, else: row

    # A row may supersede the one that carries it, and is then due itself (F-965).
    {id, freed} =
      Store.transaction(s.db, fn ->
        id = put(s, row)

        old =
          if is_integer(id) and is_binary(row[:head]) and row.to != operator,
            do: Table.supersede(s.db, row.from, row.to, row.head, id),
            else: []

        {id, Enum.flat_map(old, &Table.free(s.db, &1))}
      end)

    for m <- freed, do: announce(s, m)
    id
  end

  defp walk_put(s, row, _since), do: put(s, row)

  defp carried(row, id), do: Map.merge(row, %{status: "carried", replaced_by: id})

  # `Carried.tla`'s Report (F-1070): the parent has or gets the reply that the report quotes, by a
  # row that wakes. The rest is news. A row still on its way may never go in, so it is not named.
  defp told_in_part(s, %{outside_of: [_ | _] = uuids, is_error: error} = row)
       when error != true do
    with {own, reply} <- Quoted.split(row.text),
         id when is_integer(id) <- Table.twin(s.db, uuids, row.to, reply),
         %{is_error: failed} = held when failed != 1 <- Table.get(s.db, id) do
      case {own, held} do
        {nil, _held} -> carried(row, id)
        {_, %{status: "delivered"}} -> %{row | text: Quoted.named(own, held.uuid)} |> news()
        {_, %{wake: 1}} -> news(row)
        _news_or_quiet -> row
      end
    else
      _none -> row
    end
  end

  defp told_in_part(_s, row), do: row

  defp news(row), do: Map.put(row, :wake, :news)

  # F-1104 (`ReportWaits.tla`'s Hand): the app said that what this turn of `name` hands up may wait
  # until `until`. An error wakes, and a quiet row stays quiet.
  defp waits(row, name, until) do
    if until == nil or row[:wake] == false or failed?(row),
      do: row,
      else: row |> news() |> Map.merge(%{news_until: until, news_of: name})
  end

  defp word_row(s, name, m, what, opts) do
    row = %{from: @framework, to: m.from, uuid: Stream.uuid(), kind: "notice"}
    row = Map.put(row, :reply_to, "key:" <> opts.key)

    case what do
      {:notice, text} ->
        Map.put(row, :text, text)

      {:reply, reply} ->
        lead = "Delegate #{name} has ended the work your message #{m.id} asked for"
        text = if reply, do: ":\n\n" <> reply, else: ", with no reply in its last turn."
        row = Map.merge(Map.put(row, :text, lead <> text), said(s, name, m, reply, opts[:since]))
        row = waits(row, name, opts[:until])
        if reply && row[:status] == nil, do: held(s, row, name, m, reply, lead), else: row
    end
  end

  # `Owed.tla`'s NamedIsHeld (F-1033): the parent has `reply` by another row since its message `m`
  # went in, such as the report. The word names that row, and news is enough when it is the report.
  # One still on its way may end undelivered or superseded: it carries the word, which then goes
  # itself, with its text (F-965). The reply to `m` does not carry it: that one says no end.
  defp held(s, row, name, m, reply, lead) do
    id = Table.carrier(s.db, name, m.from, reply, m.given)

    case id && Table.get(s.db, id) do
      nil ->
        row

      %{status: "delivered"} = held ->
        in_it = if Quoted.split(held.text), do: "in ", else: ""
        text = ". Its last reply is #{in_it}the text of delivery #{held.uuid}."
        row = %{row | text: lead <> text}
        if report?(s, held), do: Map.put_new(row, :wake, :news), else: row

      %{reply_to: to} when to == m.uuid ->
        row

      _on_its_way ->
        Map.merge(row, %{status: "carried", replaced_by: id})
    end
  end

  defp report?(s, %{kind: "reply", reply_to: uuid}) when is_binary(uuid),
    do: match?(%{kind: kind} when kind in ["brief", "resume"], Table.by_uuid(s.db, uuid))

  defp report?(_s, _row), do: false

  # `Owed.tla`'s OneCopy and OneWake: what the delegate told its parent itself in its last turn,
  # begun at `since` (nil: not known), and its SilentEndWakes: what it told it since it was asked.
  defp said(s, name, m, reply, since) do
    said = if since, do: Table.woke(s.db, name, m.from, since), else: []
    same = reply && Enum.find(said, &(String.trim(&1.text) == String.trim(reply)))

    cond do
      same -> %{status: "carried", replaced_by: same.id}
      said != [] -> %{wake: false}
      reply && Table.woke(s.db, name, m.from, m.given) != [] -> %{wake: :news}
      true -> %{}
    end
  end

  # A waking message from a delegate's parent asks for work (`word/5`). One to a delegate on another
  # host is not settled here.
  defp word_due?(s, from, to, wake) do
    wake != false and from != Grants.operator(s.grants) and home(s, to) == :here and
      match?(%{from_agent: ^from}, Table.brief(s.db, to))
  end

  # The row that holds answer `m`'s word: `m`, or for one carried or superseded the row its
  # `replaced_by` names, followed at most `hops` times.
  defp holder(_s, m, 0), do: m

  defp holder(s, %{status: status, replaced_by: id} = m, hops)
       when status in ["carried", "superseded"] and is_integer(id),
       do: holder(s, Table.get(s.db, id) || m, hops - 1)

  defp holder(_s, m, _hops), do: m

  # Rows to the operator an earlier build stored `queued` are kept, once, by the first pass.
  defp keep_operators(s) do
    operator = Grants.operator(s.grants)

    for %{to_agent: ^operator, status: "queued"} = m <- Table.open_rows(s.db),
        do: Table.update(s.db, m.id, status: "kept", attempt: nil)

    s
  end

  defp settle_ask(s, ask_id, row) do
    case put(s, row) do
      nil ->
        {:reply, {:refused, :settled}, s}

      id ->
        unpushed(s, ask_id)
        stored(s, id)
    end
  end

  # F-483: a push for an ask that is settled would only call the operator to nothing. Its
  # notify row, still queued and in no hand, ends undelivered, as the deliver bound ends one
  # (`Delivery.tla`'s `Expire`); a row already going in is left to its transport.
  defp unpushed(s, ask_id) do
    handing = handing(s)

    case Table.answer(s.db, "key:notify:#{ask_id}") do
      %{status: "queued"} = m ->
        unless MapSet.member?(handing, m.id),
          do: write(s, m, status: "undelivered", attempt: {:ask_settled, ask_id})

      _ ->
        :ok
    end
  end

  # A replaced notice still queued is written undelivered, as `unpushed/2` ends a settled ask's
  # push. A ride's text is in its carrier's already, so it is left to settle with it.
  defp replaced(s, to, drops, key) do
    keys = MapSet.new(drops, &("key:" <> &1))
    handing = handing(s)

    for %{to_agent: ^to, from_agent: @framework, status: "queued"} = m <- Table.open_rows(s.db),
        quiet?(m) and MapSet.member?(keys, m.reply_to) and not MapSet.member?(handing, m.id),
        do: write(s, m, status: "undelivered", attempt: {:replaced, key})

    :ok
  end

  defp stored(s, nil), do: {:reply, {:ok, :stored_before}, s}

  defp stored(s, id) do
    announce(s, id)
    {:reply, {:ok, {:queued, id}}, s, {:continue, :settle}}
  end

  # F-483: the push for an ask comes from the asker's main session, the one on Remote Control.
  # A main session reads its line in the ask's answer; a delegate's main is told by a row keyed
  # by the ask, so a second store of it is dropped.
  defp pushed(s, _from, id, _header, nil), do: {:reply, {:ok, {:asked, id}}, s}

  defp pushed(s, from, id, header, %{main: from, project: project}),
    do: {:reply, {:ok, {:asked, id, Ask.push(:self, project, id, header)}}, s}

  defp pushed(s, _from, id, header, %{main: main, project: project}) do
    text = Ask.push(:notify, project, id, header)
    row = %{from: @framework, to: main, text: text, uuid: Stream.uuid(), kind: "notify"}
    stored_quietly(s, put(s, Map.put(row, :reply_to, "key:notify:#{id}")))
    {:reply, {:ok, {:asked, id}}, s, {:continue, :settle}}
  end

  defp answer_shown(s, key),
    do: shown(holder(s, Table.answer(s.db, key), 16) || {:refused, :no_answer})

  defp shown({:refused, _} = refused), do: refused

  defp shown(m) do
    keys = [:id, :kind, :status, :via, :attempt, :reply_to, :subtype, :replaced_by]

    {:ok,
     Map.take(m, keys)
     |> Map.merge(%{from: m.from_agent, to: m.to_agent, is_error: bool(m.is_error)})}
  end

  # The notice that stands for a reply, by what the row is now. One that was read after all waits for its reply, so an
  # earlier notice counts no more. `held`, `host-away` and `host-in` stand for none: a reply may still come.
  defp in_place(s, m) do
    words =
      case m.status do
        "ended" -> ["ended", "host-removed"]
        "undelivered" -> ["host-out", "expired"]
        "unknown" -> ["host-unknown"]
        "delivered" -> ["host-none"]
        _ -> []
      end

    Enum.find_value(words, &Table.answer(s.db, "key:#{&1}:" <> m.uuid))
  end

  # Whether `by` may take row `m` back. A host's word that it went in may be in the table before a
  # pass read it (`HostMail.tla`'s `WentIn`).
  defp withdrawable(s, m, by) do
    cond do
      m.from_agent != by -> {:refused, :not_yours}
      m.kind not in [nil, "msg"] -> {:refused, :not_a_message}
      m.status == "withdrawn" -> :ok
      m.status in ["sending", "delivered", "unknown"] -> {:refused, {:already_sent, m.status}}
      m.status != "queued" -> {:refused, {:not_waiting, m.status}}
      MapSet.member?(handing(s), m.id) -> {:refused, {:already_sent, "sending"}}
      m.host != nil and host_has?(s, m) -> {:refused, {:already_sent, "delivered"}}
      true -> :ok
    end
  end

  defp host_has?(%{hosts: nil}, _m), do: false
  defp host_has?(s, m), do: Transport.Host.settle(m, words(s, m), m.fence) == :delivered

  defp with_text({:ok, shown}, m), do: {:ok, Map.put(shown, :text, m.text)}

  defp bool(n), do: %{1 => true, 0 => false}[n]

  # Every open row, read against Stream's rows and Sessions' rows; a failed read decides nothing.
  # A waiter's row is read against its transcript only when `transcript?` (F-127's new-1): on a
  # cue of the transcripts or the waiters, at its take bound and at the start. A launch row is
  # read at every cue, as a typed one is: its process's end, a `sessions` cue, is its evidence too.
  #
  # A pass (F-289, `Delivery.tla`'s `Read` and `Apply`): what the other parts hold (Stream's
  # folds, Acts' forced ends, Intake's waiters, Registry's session files, the transcripts) is
  # read in a task, so a call never waits on a file or a program; its answer is applied here, to
  # the table as it is then. A row's transcript decides only while the row is as it was read.
  # One pass reads at a time: the cues that come meanwhile make one more, after it.
  # F-810: a pass a busy store skipped is owed. Without a timer only the next cue made it again,
  # and a message sent meanwhile stayed queued until some other event. One `:pass` timer is armed
  # however many ticks the busy store skips; it runs a settle at `@repay`.
  defp ticked(s, work) do
    skipped = Skip.count(s).skipped
    s = Skip.tick(__MODULE__, s, work)
    if Skip.count(s).skipped > skipped, do: pass_later(s), else: s
  end

  defp pass_later(%{pass_timer: nil} = s),
    do: %{s | pass_timer: Process.send_after(self(), :pass, @repay)}

  defp pass_later(s), do: s

  defp settle(s, transcript? \\ false)

  # The first pass keeps the rows to the operator an earlier build stored `queued` (F-810): it is
  # one write, after the start, so a busy store fails no start, and no pass reads such a row as
  # due before it is kept. This build stores no row to the operator `queued`, so the write is
  # right after this start's calls too. A busy store leaves it, and the pass, to the next cue or
  # to the `:pass` timer.
  defp settle(%{operators: true} = s, transcript?) do
    case Skip.write(__MODULE__, s, fn -> keep_operators(s) end) do
      {:ok, s} ->
        settle(%{s | operators: false}, transcript?)

      {:busy, s} ->
        pass_later(s)
    end
  end

  defp settle(%{pass: nil} = s, transcript?) do
    rows = Table.open_rows(s.db)
    handing = handing(s)
    groups = Enum.group_by(rows, & &1.to_agent)
    # A pass a `registry` cue made only looks (F-835): it reads no row's transcript.
    read? = transcript? != :looks

    seen =
      for %{status: "sending", via: via} = m <- rows,
          read?,
          via in ["typed", "launch"] or (via == "waiter" and transcript? == true),
          not MapSet.member?(handing, m.id) and not launching?(s, m),
          unstarted(s, m) == :read,
          do: m

    # An unknown `now` row is read at every other pass: its marker, or its turn's end, settles it.
    seen = seen ++ for(%{status: "unknown", via: "tool_context"} = m <- rows, read?, do: m)
    # The rows whose read the last pass cut go first (F-767, F-835).
    {first, rest} = Enum.split_with(seen, &MapSet.member?(s.unreached, &1.id))
    seen = first ++ rest

    # Only an addressee whose first row is due may be marked, and only it is read for it.
    looks =
      for {to, g} <- groups, not Enum.any?(g, &in_flight?/1), carrier(g) != nil, do: to

    ended = if s.acts, do: for({to, g} <- groups, sending?(g), do: to), else: []
    r = Map.take(s, [:agents, :stream, :acts, :typed, :waiter, :first, :marked, :read_bound])
    r = Map.merge(r, %{marks: s.marks, tool_context_bound: s.tool_context_bound})
    names = Map.keys(groups)
    task = Task.async(fn -> guarded(fn -> reads(marks(r, names), seen, looks, ended) end) end)
    %{s | pass: task.ref, first: false}
  end

  defp settle(s, transcript?), do: %{s | again: more(s.again, transcript?)}

  # The cues that come while a pass runs share the one pass after it, which reads the most any of
  # them asked for: only looks (a `registry` cue), the rows, or the rows and the waiters'
  # transcripts. That pass starts once this one is applied, so it reads after the last cue.
  defp more(a, b),
    do: Enum.max_by([a, b], &Map.fetch!(%{nil => 0, :looks => 1, false => 2, true => 3}, &1))

  defp sending?(rows), do: Enum.any?(rows, &(&1.status == "sending"))

  # A row in flight to its addressee: sending, or a `now` row whose write is unknown until its
  # marker settles it (`Delivery.tla`'s First and ToolContextTake): no other row to the addressee is
  # marked or taken meanwhile, so rows keep their order.
  defp in_flight?(%{status: "sending"}), do: true
  defp in_flight?(%{status: "unknown", via: "tool_context"}), do: true
  defp in_flight?(_row), do: false

  # A `now` row a hold may still settle: sending, or unknown.
  defp tool_context_open?(%{via: "tool_context", status: status}),
    do: status in ["sending", "unknown"]

  defp tool_context_open?(_row), do: false

  # The passes that read a `now` row taken at `at`: once its bound passed, which may make it
  # unknown, and once its grace passed too, which may make an unknown one due again.
  defp tool_context_timer(s, at) do
    for due <- [at + s.tool_context_bound, at + s.tool_context_bound + s.waiter.bound],
        do: Process.send_after(self(), :bound, max(due - now(), 0) + 1)
  end

  # An unknown `now` row's evidence (`Transport.ToolContext`): whether its turn ended, read before
  # its transcript. A held hook holds its turn, so no write of the row comes after that end.
  defp tool_context_seen(r, m, folds) do
    srow = Agents.get(r.agents, m.to_agent)
    {ended, missed} = tool_context_ended(r, srow, m, folds)

    seen =
      cond do
        # No agent row: nothing is left to deliver to, and nothing to read.
        srow == nil -> :none
        not is_map_key(r.waiter, :transcripts) -> :unread
        true -> lines(r, srow, %{m | from_byte: place(r, srow, m)}, &Transport.ToolContext.seen/2)
      end

    {seen, more, text} = seen_part(seen)
    {in_fold, out} = in_fold(r, srow, m, %{ended: ended, seen: seen})
    %{ended: ended, seen: seen, in_fold: in_fold, missed: missed ++ more ++ out, text: text}
  end

  # `Delivery.tla`'s MarkerOut (F-950): a headless agent's row that this pass will make due again is
  # taken out of the fold first, and only such a row. Whether it may still be there, with the call
  # that did not answer.
  defp in_fold(r, srow, m, seen) do
    evidence = %{now: r.now, bound: r.tool_context_bound, grace: r.waiter.bound, seen: seen}

    with true <- Agents.headless?(srow),
         :again <- Transport.ToolContext.settle(m, evidence),
         no when no != {:ok, :out} <-
           Stream.unhook(r.stream, m.session_id, [m.uuid], timeout: @step) do
      {true, miss("Stream.unhook", no)}
    else
      _ -> {false, []}
    end
  end

  # The turn the row was taken for has ended: its process is gone, its fold ended the turn, a
  # waiter is held, or the session file reads idle. With it, the calls that did not answer.
  defp tool_context_ended(r, srow, m, folds) do
    cond do
      srow == nil or srow.pid != m.at or Agents.free?(srow) ->
        {true, []}

      Agents.headless?(srow) ->
        ended = [:ended, :logged_out, :gone, :not_running]
        {Turn.headless(srow, folds && folds[m.session_id]) in ended, []}

      true ->
        interactive_ended(r, srow)
    end
  end

  # One `waiter?` for both (F-835): a held waiter ends the turn, none hands its answer to the
  # turn's read, and an answer that is not `{:ok, _}` decides nothing, never read as none held.
  defp interactive_ended(r, srow) do
    case waiter?(r, srow) do
      {:ok, true} ->
        {true, []}

      {:ok, false} = held when r.typed != nil ->
        turn = turn_now(r, srow.name, srow.pid, held)
        {turn == :ok, miss("turn_now", turn)}

      held ->
        {false, miss("Intake.waiter?", held)}
    end
  end

  # F-767: an evidence call that did not answer, by name: it timed out, or failed. A refusal
  # that is an answer (a turn still running) is none.
  defp miss(call, answer), do: if(unanswered?(answer), do: [{call, elem(answer, 1)}], else: [])

  # F-840: an answer that is no answer, since its call timed out or failed. The Registry cues
  # only when its rows change, so after one no cue may come for an idle session. An answer of
  # the session's state (a turn running, a waiter held, another process) is an answer, and
  # that state's end cues.
  defp unanswered?({:unknown, _}), do: true
  defp unanswered?({:refused, {kind, _}}) when kind in [:timeout, :exit], do: true
  defp unanswered?(_answer), do: false

  # A look (`look/2`) that decided nothing: Intake's answer was none, or with none held, the
  # turn's read was none. `turn_now/4` answers a failed read refused, with its reason.
  defp unanswered_look?(%{held: {:ok, false}, turn: turn}), do: unanswered?(turn)
  defp unanswered_look?(%{held: {:ok, _}}), do: false
  defp unanswered_look?(%{held: _}), do: true

  # A row's lines as `lines/4` answers them, with what its transcript read cost (`text`), or
  # what a row answers with no read made.
  defp seen_part({{:unread, miss}, %{ms: _} = text}), do: {:unread, [miss], text}
  defp seen_part({seen, %{ms: _} = text}), do: {seen, [], text}
  defp seen_part(seen), do: seen_part({seen, %{ms: 0}})

  # The reader task's reads. `now` is taken before the fold is read, so a start's deadline
  # passed by then means its line, had the start written it, is in that fold. After the registry,
  # the rows' evidence and the addressees' looks are read in parallel (F-835): the pass takes as
  # long as its slowest read, not their sum, and its answer is applied as before.
  defp reads(r, seen, looks, ended) do
    if r.first, do: Stream.read(r.stream, timeout: @step)
    now = now()

    {folds, unreadable} =
      with {:ok, %{rows: rows, unreadable: bad}} <- Stream.rows(r.stream, timeout: @step),
           do: {Map.new(rows, &{&1.session, &1}), bad},
           else: (_ -> {nil, []})

    {forced_ms, forced} =
      timed(fn -> for(to <- ended, act = forced_end(r, to), into: %{}, do: {to, act}) end)

    {registry_ms, r} = timed(fn -> registry(Map.put(r, :now, now), seen, looks) end)
    counts = {length(seen), length(looks)}
    items = Enum.map(seen, &{:seen, &1}) ++ Enum.map(looks, &{:look, &1})

    {read_ms, answers} =
      timed(fn ->
        parallel(items, r.read_bound, fn
          {:seen, m} -> evidence(r, m, folds)
          {:look, to} -> look(r, to)
        end)
      end)

    seen = for {{:seen, m}, {:ok, part}} <- answers, into: %{}, do: {m.id, {m, part}}
    cut = for {item, {:cut, why}} <- answers, do: {item, why}
    looks = for {{:look, to}, {:ok, look}} <- answers, look != nil, into: %{}, do: {to, look}
    looks = Map.merge(looks, Map.new(for({{:look, to}, _} <- cut, do: {to, :cut})))
    # A row whose read was cut is read first in the next pass (F-767).
    unreached = for {{:seen, m}, _} <- cut, into: MapSet.new(), do: m.id
    missed = for {_, {_, part}} <- seen, miss <- Map.get(part, :missed, []), do: miss
    missed = missed ++ for({_, why} <- cut, do: {"a pass's read", why})
    slow_pass(now, {forced_ms, registry_ms}, {counts, read_ms, missed})
    read = %{now: now, folds: folds, unreadable: unreadable, forced: forced}
    read = Map.merge(read, %{seen: seen, looks: looks})
    Map.merge(read, %{unreached: unreached, marks: r.marks})
  end

  # F-881: the `lost` mark of each account a waiting row's session lost its login on, read once
  # per pass and here in the task, so a `Logins` that does not answer never stops the Mailbox.
  # A mark that did not answer is not asked again within `@repay`: the passes other cues make
  # meanwhile do not wait for it.
  defp marks(r, names) do
    accounts =
      for name <- names,
          row = Agents.get(r.agents, name),
          lost_screen?(row),
          uniq: true,
          do: row.account

    {kept, asked} = Enum.split_with(accounts, &unread_lately?(r.marks[&1]))

    answers =
      for {account, answer} <- parallel(asked, r.read_bound, &marked(r, &1)), into: %{} do
        answer = with {:ok, mark} <- answer, do: mark, else: ({:cut, why} -> {:unknown, why})
        {account, {answer, now()}}
      end

    %{r | marks: r.marks |> Map.take(kept) |> Map.merge(answers)}
  end

  defp unread_lately?({{:unknown, _}, at}), do: now() - at < @repay
  defp unread_lately?(_mark), do: false

  # F-835: a pass's reads, at most `@readers` at once, each in its own task within `bound`
  # (`read_bound:`). One that runs past it is killed, and one that raises or exits is caught:
  # either answers `{:cut, why}` for its own row or addressee alone, which decides nothing in this
  # pass. The answers keep the order of `items`, whatever order the reads end in. Each task is
  # linked to the pass's task, so the pass's end ends its reads.
  defp parallel(items, bound, read) do
    items
    |> Task.async_stream(fn item -> guarded(fn -> {:read, read.(item)} end) end,
      max_concurrency: @readers,
      timeout: bound,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(items, fn
      {:ok, {:read, answer}}, item -> {item, {:ok, answer}}
      {:ok, raised}, item -> {item, {:cut, raised}}
      {:exit, :timeout}, item -> {item, {:cut, {:timeout, bound}}}
      {:exit, why}, item -> {item, {:cut, {:exit, why}}}
    end)
  end

  # F-835: one read of each account's rows, which the pass's looks and turns share. Looks read
  # the rows the `Registry` stored at its last read: it writes them, then cues `registry`, and
  # that cue starts a pass. A pass with a `now` row to read reads the registry now first, as
  # before (F-767): that row's evidence is whether its turn ended, read before its transcript.
  # A pass with no look and no `now` row reads nothing of the registry.
  defp registry(%{typed: %{registry: registry}} = r, seen, looks) do
    now_rows = for %{via: "tool_context"} = m <- seen, do: m.to_agent

    accounts =
      for name <- Enum.uniq(now_rows ++ looks),
          %{account: account} when is_binary(account) <- [Agents.get(r.agents, name)],
          uniq: true,
          do: account

    read =
      if now_rows != [] and accounts != [],
        do: Registry.read(registry, timeout: @step),
        else: {:ok, :stored}

    rows =
      Map.new(accounts, fn account ->
        {account,
         with({:ok, _} <- read, do: rows_of(Registry.rows(registry, account, timeout: @step)))}
      end)

    Map.put(r, :registry_rows, rows)
  end

  defp registry(r, _seen, _looks), do: r

  defp rows_of({:ok, %{rows: files}}), do: {:ok, files}
  defp rows_of(:unread), do: {:refused, :registry_unread}
  defp rows_of(other), do: other

  defp timed(read) do
    started = System.monotonic_time(:millisecond)
    value = read.()
    {System.monotonic_time(:millisecond) - started, value}
  end

  # F-638: a row due to an idle agent waits for the pass under way and then one more. In the
  # field a pass took about 30 s, and a message went in 27 to 31 s after its seat was held. The
  # pass names what it read and how long each part took, so the slow read can be found.
  # F-767: it also names the evidence calls that timed out or failed, each call a 5 s bound.
  # F-835: the rows' evidence and the looks are read together, `@readers` at once.
  defp slow_pass(started, {forced_ms, registry_ms}, {{rows, looks}, read_ms, missed}) do
    took = now() - started

    if took >= @step,
      do:
        Logger.warning(
          "Mailbox: a settle pass read for #{took} ms: the fold and forced ends " <>
            "#{took - registry_ms - read_ms} ms (forced #{forced_ms}), " <>
            "the registry #{registry_ms} ms, #{rows} rows' evidence and #{looks} addressees' " <>
            "looks #{read_ms} ms, #{@readers} at once#{misses(missed)}"
        )
  end

  defp misses([]), do: ""

  defp misses(missed) do
    {timeouts, failed} = Enum.split_with(missed, &match?({_, {:timeout, _}}, &1))

    named =
      for {list, what} <- [{timeouts, "timed out"}, {failed, "failed"}],
          list != [],
          do: calls(list, what)

    " (" <> Enum.join(named, "; ") <> ")"
  end

  defp calls(missed, what) do
    counts =
      missed
      |> Enum.frequencies_by(&elem(&1, 0))
      |> Enum.map_join(", ", fn {c, n} -> "#{c} #{n}" end)

    "#{length(missed)} calls #{what}: #{counts}"
  end

  defp evidence(r, %{via: "launch"} = m, _folds), do: launch_seen(r, m)
  defp evidence(r, %{via: "tool_context"} = m, folds), do: tool_context_seen(r, m, folds)
  defp evidence(r, m, _folds), do: seen(r, m)

  # What a mark to an interactive addressee needs of its session now: whether a waiter is held,
  # and with none and the typed write, the turn as `turn_now/3` reads it. A hand-on reads both
  # again in its own step (Intake's waiter, the Inlet's turn), so an older read costs a refusal.
  defp look(r, to) do
    with {:waiter, srow} <- target(r, to, %{}),
         true <- Agents.running?(srow) and is_integer(srow.pid) and is_binary(srow.session_id) do
      held = waiter?(r, srow)
      # The turn's read takes this answer, so a look asks Intake once (F-835).
      turn = if held == {:ok, false} and r.typed != nil, do: turn_now(r, to, srow.pid, held)
      %{pid: srow.pid, session_id: srow.session_id, held: held, turn: turn}
    else
      _ -> nil
    end
  end

  # The pass's reads, applied. A raise in the task decided nothing. Each step makes its writes
  # before it acts outside the process: a busy store stops the pass at the step it met and
  # keeps the steps before it, with the hands, marks and calls they made (F-469).
  defp applied(s, %{now: _} = read) do
    s = %{s | marks: read.marks}

    applied =
      with {:ok, s} <- forced(s, read.forced),
           {:ok, s} <- step(s, &reported/1),
           {:ok, s} <- hosted(s) do
        if read.folds == nil, do: expired(s), else: delivered(s, read)
      end

    passed(applied)
  end

  defp applied(s, _raised) do
    s
    |> step(&reported/1)
    |> passed(&hosted/1)
    |> passed(fn s -> step(s, &settle_rides/1) end)
    |> passed(&expired/1)
    |> passed()
  end

  defp delivered(s, read) do
    with {:ok, s} <- step(s, &settle_reads(&1, read)),
         # After its carrier's settle, before any mark: a ride follows its carrier (F-488).
         {:ok, s} <- step(s, &settle_rides/1),
         # After the settles: a row its transport made due again, with no sign left of going
         # in, is given up on in this pass, before it is marked again.
         {:ok, s} <- step(s, &expire/1),
         groups = Enum.group_by(Table.open_rows(s.db), & &1.to_agent),
         {:ok, s} <-
           steps(s, groups, fn {to, rows}, s ->
             {rows, target} = drain_word(s, to, rows, read.folds)
             deliver(s, rows, looked(target, read.looks))
           end) do
      {:ok, take_waiting(s)}
    end
  end

  defp settle_reads(s, read) do
    s = %{
      s
      | launching: MapSet.filter(s.launching, &match?(%{status: "sending"}, Table.get(s.db, &1)))
    }

    handing = handing(s)

    # A ride has no evidence of its own: `settle_rides/1` settles it by its carrier (F-488). A row
    # to a host has the link's word, which `hosted/1` read.
    for m <- Table.open_rows(s.db),
        in_flight?(m),
        m.via not in ["ride", "host"],
        not MapSet.member?(handing, m.id) and not launching?(s, m),
        do: settle_read(s, m, read)

    replies(s, read.folds)
    # A row that `Stream` did not take out is tried again: no cue may come for it.
    in_fold? = Enum.any?(read.seen, &match?({_id, {_m, %{in_fold: true}}}, &1))
    if in_fold?, do: pass_later(s), else: s
  end

  defp expired(s) do
    with {:ok, s} <- step(s, &expire/1), do: {:ok, take_waiting(s)}
  end

  defp passed({_ok_or_busy, s}), do: s
  defp passed({:ok, s}, next), do: next.(s)
  defp passed(busy, _next), do: busy

  defp step(s, work), do: Skip.write(__MODULE__, s, fn -> work.(s) end)
  defp steps(s, items, step), do: Skip.steps(__MODULE__, s, items, step)

  @read %{"waiter" => :waiter, "typed" => :typed, "launch" => :launch}

  # A brief's launch row whose report `Delegates` took: the turn it started ended, so it went
  # in, whatever its transcript's window shows (F-440, `Delivery.tla`'s `took`). A live store
  # showed a window held past its file's end; why is not known. The report is stored under the
  # brief's own uuid. A resume's launch row settles by its own window alone. Read from the table
  # alone, so a pass whose reads failed settles it too.
  defp reported(s) do
    handing = handing(s)

    for %{status: "sending", via: "launch", kind: "brief"} = m <- Table.open_rows(s.db),
        not MapSet.member?(handing, m.id) and not launching?(s, m),
        Table.answer(s.db, m.uuid) != nil,
        do: settled(s, m, :delivered)

    s
  end

  # The rows to agents on other hosts, by the link's words (F-929, `HostMail.tla`'s Tells and
  # Follows). Read from the store alone, so a pass whose reads failed settles them too. A row whose
  # call to the link is under way waits for it, so no two calls for one hand are under way.
  defp hosted(%{hosts: nil} = s), do: {:ok, s}

  defp hosted(s) do
    handing = handing(s)
    # The number before the rows: a word that comes between the two is past it (NumberLast).
    word = s.host_word || Hosts.last_word(s.hosts.db)
    rows = if s.host_word, do: Table.host_due(s.db), else: Table.host_rows(s.db)
    rows = Enum.reject(rows, &MapSet.member?(handing, &1.id))

    with {:ok, s} <- steps(s, rows, &host_row(&2, &1)),
         {:ok, s} <- host_words(%{s | host_word: word}),
         do: host_answers(s)
  end

  defp host_row(s, m) do
    # The fence first: see `Transport.Host.settle/3`.
    agent = Hosts.agent(s.hosts.db, m.host, m.to_agent)
    host_settled(s, m, Transport.Host.settle(m, words(s, m), agent && agent.fence))
  end

  # The rows of the words past the cursor. The cursor passes a word whatever its row became, and also
  # one with no row here, or one bad word would hold up all behind it. Only a busy store stops it.
  defp host_words(s) do
    news = Hosts.words_after(s.hosts.db, s.host_word, @words)

    with {:ok, s} <- steps(s, news, &host_word(&2, &1)) do
      # More may be left: the next pass, at once.
      {:ok, if(length(news) == @words, do: %{s | again: more(s.again, false)}, else: s)}
    end
  end

  defp host_word(s, %{n: n, message: uuid}) do
    rows = Enum.filter(Table.by_uuids(s.db, [uuid]), &follows?/1)
    %{Enum.reduce(rows, s, &host_row(&2, &1)) | host_word: n}
  end

  # Not a row that is `sending`: each pass looks at it, and its call may be under way.
  defp follows?(%{host: nil}), do: false
  defp follows?(%{status: "unknown", via: via}), do: via == "host"
  defp follows?(%{status: status}), do: status in ["queued", "undelivered"]

  # `HostReply.tla`. First which runs are over, and only then the turns: a run's turns are told before
  # its end, so one that is not there by then was not told. The other way round, a turn and the end
  # that come between the two reads tell a sender that no reply came, and it is there (TurnsFirst).
  defp host_answers(s) do
    over =
      for m <- Table.owed_rows(s.db),
          why = Enum.find_value(words(s, m), & &1.run_over),
          do: {m, why}

    turns = Hosts.turns_after(s.hosts.db, Table.cursor(s.db, @host_turns), @turns)

    with {:ok, s} <- steps(s, turns, &host_reply(&2, &1)) do
      # More may be left, and one of them may answer a row in `over`: the next pass, at once.
      if length(turns) == @turns,
        do: {:ok, %{s | again: more(s.again, false)}},
        else: steps(s, over, &host_no_reply(&2, &1))
    end
  end

  # The turn may be a delegate's report too, which its parent has by then: one turn goes to an agent once.
  # `report/6` looks the other way round.
  # The replies of one turn and the cursor are one commit. A turn that answers nothing here moves the
  # cursor too, or it would hold up every reply after it: one of the agent's own, one to a quiet row,
  # to a brief (`Delegates`'), to a message that is not here, or to one with no sender.
  defp host_reply(s, turn) do
    agent = Hosts.agent(s.hosts.db, turn.host, turn.agent)
    reply = Transport.Host.reply(turn, agent != nil and agent.fence > turn.fence)

    ids =
      Store.transaction(s.db, fn ->
        ids =
          for %{to_agent: to} = carrier when to == turn.agent <-
                Table.by_uuids(s.db, Enum.filter(turn.messages, &is_binary/1)),
              m <- [carrier | Table.host_riders(s.db, carrier.id)],
              answers?(m),
              to = sender(s, m) do
            row = Map.put(answer_row(m, to, {:result, reply}), :host_turn, turn.id)
            twin = Table.of_host_turn(s.db, turn.id, to)
            row = if twin, do: Map.merge(row, %{status: "carried", replaced_by: twin}), else: row
            id = put(s, row)
            if m.owed, do: Table.update(s.db, m.id, owed: nil)
            id
          end

        Table.cursor(s.db, @host_turns, turn.id)
        ids
      end)

    for id <- ids, id != nil, do: announce(s, id)
    s
  end

  # First the notice, then the row, as in `host_settled/3`. A turn of this pass may have answered it.
  defp host_no_reply(s, {m, why}) do
    if Table.get(s.db, m.id).owed do
      case {why, sender(s, m)} do
        {_why, nil} -> :ok
        {"exited", to} -> reply_row(s, m, to, :exited)
        {why, _to} -> host_told(s, m, "none", Transport.Host.no_reply(m, why))
      end

      write(s, m, owed: nil)
    end

    s
  end

  # Whether a turn's end is the answer to `m`: not to a quiet row, a brief, a reply or a notice.
  defp answers?(m), do: m.kind in [nil, "msg"] and not quiet?(m)

  defp words(s, m), do: Hosts.words(s.hosts.db, m.uuid)

  defp host_settled(s, _m, :keep), do: s
  # A row in another one's text goes with that one's order.
  defp host_settled(s, m, :ask), do: if(m.at == nil, do: order(s, m), else: s)

  defp host_settled(s, m, {:queued, why}) do
    again(s, m, why)
    s
  end

  # `HostLanes.tla`, rule 3, in one write. With no run named, the run that refused it may have it.
  defp host_settled(s, m, {:next_turn, why}) do
    due = [status: "queued", via: nil, at: nil, again: 1, attempt: why, sent_at: nil]
    write(s, m, due ++ [mode: "next_turn", run: nil])
    s
  end

  # First the notice, under a key of its own, then the row: a restart between the two tells it once.
  defp host_settled(s, m, :delivered) do
    if m.status in ["unknown", "undelivered"] do
      read = "message #{m.id} to #{m.to_agent} was read after all."
      host_told(s, m, "in", read <> " If you sent it again, it was read twice.")
    end

    # The turn that answers it may have been read before.
    owed? = answers?(m) and sender(s, m) != nil and Table.answer(s.db, m.uuid) == nil
    owed = if owed?, do: 1
    write(s, m, status: "delivered", attempt: nil, delivered_at: now(), owed: owed)
    s
  end

  # Refused for the text itself (`HostMail.tla`, rules 13 and 14). A row that rides goes with its
  # carrier, in that one's commit.
  defp host_settled(s, %{at: nil} = m, {:text, {:refused, reason} = why}) do
    text =
      "not delivered: message #{m.id} to #{m.to_agent} is longer than a line to it takes, and host " <>
        "#{m.host} could not give it as a file (#{reason}). Send a shorter one."

    fits? = with({:ok, own} <- framed(s, m), do: not too_long?(m, own)) == true
    length_refused(s, m, why, text, fits?)
    s
  end

  defp host_settled(s, m, {:text, why}) do
    if not match?(%{status: "sending", via: "host"}, Table.get(s.db, m.at)),
      do: write(s, m, @off_carrier ++ [attempt: why])

    s
  end

  defp host_settled(s, m, {:unknown, why}) do
    host_told(
      s,
      m,
      "unknown",
      "not known whether message #{m.id} to #{m.to_agent} was read: #{unknown_why(m, why)}. " <>
        "It may have been read, and #{m.to_agent} may have acted on it. It is not sent again. " <>
        "If you send it again, it can arrive twice."
    )

    write(s, m, status: "unknown", attempt: why)
    s
  end

  defp host_settled(s, m, {:undelivered, why}) do
    text = "message #{m.id} to #{m.to_agent} was not read. Send it again if it is still needed."
    host_told(s, m, "out", text)
    write(s, m, status: "undelivered", attempt: why)
    s
  end

  defp unknown_why(m, :given_up), do: "#{m.to_agent} was given up on #{m.host} before it answered"

  defp unknown_why(m, "removed"),
    do: "host #{m.host} was removed, and may still run #{m.to_agent}"

  defp unknown_why(m, nil), do: "host #{m.host} could not tell"
  defp unknown_why(m, why), do: "host #{m.host} could not tell (#{why})"

  defp host_told(s, m, word, text, wake \\ true) do
    with false <- m.kind in ["reply", "notice", "answer"],
         to when is_binary(to) <- sender(s, m) do
      row = %{from: @framework, to: to, text: text, uuid: Stream.uuid(), kind: "notice"}
      row = Map.merge(row, %{wake: wake, reply_to: "key:host-#{word}:" <> m.uuid})
      stored_quietly(s, put(s, row))
    end
  end

  # The deliver bound (F-440, `Delivery.tla`'s `Expire`): a row still `queued` `deliver_bound:`
  # ms after `wakes_from/1` is `undelivered` once no process of its addressee runs (F-458): a
  # seat not held, a limit, no transport. A turn that works for hours keeps its rows, which go
  # in by a tool call's context or at its end. A `sessions` cue reads them again when the process
  # ends. A row `sending` has a sign of
  # going in, and waits for its transport to settle it or make it due again. A row in a hand
  # waits for that answer. The table is read as it is now, so a row its evidence settled is
  # never also undelivered. Each sender is told once per pass, of all its rows.
  defp expire(s) do
    {handing, now} = {handing(s), now()}
    # Before the pass picks a row: news past its bound is picked as any waking row (F-1033). No
    # write of a row tells of it, so it is cued: a free seat is asked for then (F-1081).
    for id <- Table.news_due(s.db, now, s.news_bound), do: announce(s, id)

    expired =
      for %{status: "queued"} = m <- Table.open_rows(s.db),
          # A row that waits for a carrier, not for a turn, is never given up on (F-488).
          not rides?(m),
          now >= wakes_from(m) + s.deliver_bound,
          not MapSet.member?(handing, m.id),
          expirable?(s, m) do
        last = %{status: m.status, via: m.via, attempt: decoded(m.attempt)}
        write(s, m, status: "undelivered", attempt: {:deliver_bound, last})
        m
      end

    expired
    |> Enum.reject(&(&1.kind in ["reply", "notice", "answer"]))
    |> Enum.group_by(&sender(s, &1))
    |> Enum.each(fn {to, rows} -> tell_expired(s, to, rows) end)

    s |> tell_held(now) |> expiry(handing, now)
  end

  # The deliver bound gives up on a row only while no process of its addressee runs: the agent
  # row is gone, not running, or names no process (F-458, `Delivery.tla`'s Expire).
  # On another host (F-929) also while its process runs, for a row which that run refused: only
  # another run gets it, and none may come. With its host not known, a process of it may run.
  defp expirable?(s, m) do
    case home(s, m.to_agent) do
      :here ->
        srow = Agents.get(s.agents, m.to_agent)
        not (srow != nil and Agents.running?(srow) and is_integer(srow.pid))

      {:host, host, fence} ->
        agent = Hosts.agent(s.hosts.db, host, m.to_agent)
        not lives_there?(agent, fence) or refused_there?(m, agent)

      {:unknown, _} ->
        false
    end
  end

  # An attempt a refusal stored as JSON is kept as that value, not as a string of it, as the
  # wait bound's `attempt` keeps it.
  defp decoded(nil), do: nil

  defp decoded(attempt) do
    case JSON.decode(attempt) do
      {:ok, value} -> value
      {:error, _} -> attempt
    end
  end

  # The notice to one sender of its rows the bound gave up on, never under a row's own uuid, so a
  # reply that comes later still lands (`Delivery.tla`'s `TellExpired`). A person reads by their
  # message's id (`reply/2`), so each of theirs has its own.
  defp tell_expired(_s, nil, _rows), do: :ok

  defp tell_expired(s, to, rows) do
    if to == Grants.operator(s.grants) do
      for m <- rows, do: tell_expired(s, to, [m], "key:expired:" <> m.uuid)
    else
      tell_expired(s, to, rows, nil)
    end
  end

  defp tell_expired(s, to, rows, key) do
    named = Enum.map_join(rows, ", ", &"message #{&1.id} to #{&1.to_agent}")
    text = "undelivered after #{div(s.deliver_bound, 1000)} s: #{named}"
    row = %{from: @framework, to: to, text: text, uuid: Stream.uuid(), kind: "notice"}
    stored_quietly(s, put(s, Map.put(row, :reply_to, key)))
  end

  # One timer for the next queued row to reach the bound. A row past it that a hand-on holds is
  # read again `@held_again` later.
  defp expiry(s, handing, now) do
    if s.expiry, do: Process.cancel_timer(s.expiry)

    # A row whose addressee's process runs has no due: a cue of that process's end reads it.
    dues =
      for %{status: "queued"} = m <- Table.open_rows(s.db), not rides?(m), expirable?(s, m) do
        due = wakes_from(m) + s.deliver_bound
        if due <= now and MapSet.member?(handing, m.id), do: now + @held_again, else: due
      end

    # A held message not yet told wakes the pass at its held bound.
    dues = dues ++ for(m <- told_due(s, held_now(s, now)), do: m.created_at + s.held_bound)
    dues = dues ++ for(m <- away_due(s), do: m.updated_at + s.held_bound)
    news = for %{status: "queued", wake: 2} = m <- Table.open_rows(s.db), do: m
    dues = dues ++ Enum.map(news, &(&1.news_until || &1.created_at + s.news_bound))

    case dues do
      [] -> %{s | expiry: nil}
      _ -> %{s | expiry: Process.send_after(self(), :bound, max(Enum.min(dues) - now, 0) + 1)}
    end
  end

  # A row settled by its transcript only on the evidence read for it as it is now; one written
  # since (its answer, its start's answer) is read again by the pass that write asked for.
  defp settle_read(s, m, read) do
    case unstarted(s, m) do
      :read -> settled(s, m, read_settle(s, m, read))
      :waits -> :ok
      settle -> settled(s, m, settle)
    end
  end

  # A `now` row: sending, by its bound alone; unknown, by what the pass read of it.
  defp read_settle(s, %{via: "tool_context"} = m, read) do
    seen =
      case read.seen[m.id] do
        {^m, part} -> part
        _ -> nil
      end

    # The grace is the take bound: how long a waiter's line may take to reach the transcript.
    evidence = %{now: read.now, bound: s.tool_context_bound, grace: s.waiter.bound, seen: seen}
    Transport.ToolContext.settle(m, evidence)
  end

  defp read_settle(s, m, read) do
    session = m.session_id || session_of(s, m)
    evidence = %{fold: read.folds[session], calls: s.calls, now: read.now}
    unreadable? = session != nil and session in read.unreadable

    case {@read[m.via], read.seen[m.id]} do
      # F-978: its session's fold can't be read, which is not that the fold has no trace of it.
      _ when unreadable? -> :keep
      {nil, _} -> Transport.settle(m, evidence)
      {key, {^m, part}} -> Transport.settle(m, Map.put(evidence, key, part))
      _ -> :keep
    end
  end

  defp looked({:waiter, srow}, looks), do: {:waiter, srow, looks[srow.name]}
  defp looked(target, _looks), do: target

  # Rows still `sending` at a forced end settle unknown, never resent, never delivered
  # (`Delivery.tla`'s ForceSettled, ForcedSettles; F-170, F-172).
  # Each row's write, then what it changes here: a busy store stops at the row it met (F-469).
  defp unknown(s, rows), do: steps(s, rows, &unknown_one(&2, &1))

  defp unknown_one(s, m) do
    write(s, m, status: "unknown", attempt: :ended_while_sending)
    s = unwatch(s, m.id)
    %{s | launching: MapSet.delete(s.launching, m.id)}
  end

  # Mailbox's own ForceSettled, before any transport reads its evidence: a row `sending` to an
  # agent whose row ended, with no process of it left, whose end the operator forced (the
  # end's claim in `Acts`, `detail` `force`, made before that end). Each settle is a row of
  # `Acts`, as the operator's call writes it. A read of `Acts` that fails decides nothing. The
  # pass reads `Acts` (`found`, by agent); an agent row ends for good, so it is read here again.
  defp forced(s, found) when map_size(found) == 0, do: {:ok, s}

  defp forced(s, found) do
    rows =
      for %{status: "sending", to_agent: to} = m <- Table.open_rows(s.db),
          srow = Agents.get(s.agents, to),
          srow != nil and Agents.ended?(srow) and Agents.free?(srow),
          %{actor: actor} <- [found[to]],
          do: {m, actor}

    steps(s, rows, fn {m, actor}, s ->
      s = unknown_one(s, m)

      Acts.record(s.acts, actor, m.to_agent, "settle", :unknown,
        reason: :ended_while_sending,
        detail: %{row: m.id}
      )

      s
    end)
  end

  # The forced end's row of agent `to`, once its row ended with no process left, else nil.
  defp forced_end(r, to) do
    srow = Agents.get(r.agents, to)
    if srow != nil and Agents.ended?(srow) and Agents.free?(srow), do: forced_act(r, srow)
  end

  defp forced_act(s, srow) do
    case Acts.rows(s.acts, [target: srow.name, act: "end"], timeout: @step) do
      {:ok, acts} ->
        Enum.find(acts, fn a ->
          a.detail == Store.text(%{force: true}) and a.outcome != "failed" and
            (not is_integer(srow.ended_at) or a.claimed_at <= srow.ended_at)
        end)

      _ ->
        nil
    end
  end

  # A headless start's first row names no session until the start's answer: after a restart,
  # its agent row's.
  defp session_of(s, m) do
    srow = Agents.get(s.agents, m.to_agent)
    srow && srow.session_id
  end

  defp handing(s), do: MapSet.new(Map.values(s.hands), fn {m, _} -> m.id end)

  # A hand-on's answer as its write gave it: a typed or waiter write's comes with the offset
  # its hand-on read, a wake line's and a Stream mark's without.
  defp written({from, answer}) when is_integer(from), do: answer
  defp written(answer), do: answer

  # A row settled while its hand-on ran (`ended_while_sending/3`) takes no answer of it. An
  # answer whose write meets a busy store is counted and left, as a restart leaves it: the
  # row stays `sending`, and its transport settles it (F-469).
  defp handed(s, ref, answer) do
    {{m, after_hand}, hands} = Map.pop(s.hands, ref)
    s = %{s | hands: hands}

    taken =
      Skip.write(__MODULE__, s, fn ->
        if match?(%{status: "sending"}, Table.get(s.db, m.id)), do: after_hand.(s, m, answer)
      end)

    case taken do
      {:ok, _} -> s
      {:busy, s} -> s
    end
  end

  # The hand-on, in a task: `hand_on` runs there, and `after_hand` writes its answer here. The
  # task is linked, so it ends with this process; the row is then settled by its transport's
  # restart policy. `hand_on` answers its part's outcome; a raise, throw or exit in it is an
  # unknown answer, since the write may have gone in.
  defp hand_on(s, m, hand_on, after_hand) do
    task = Task.async(fn -> guarded(hand_on) end)
    put_in(s.hands[task.ref], {m, after_hand})
  end

  # A write that raised may have gone in: unknown, never refused.
  defp guarded(write) do
    write.()
  rescue
    e -> {:unknown, {:raised, e.__struct__}}
  catch
    kind, _ -> {:unknown, {kind, :hand_on}}
  end

  # A row marked for a start is settled by no evidence until the start's answer, and no longer
  # than the start's deadline (`sent_at`): by then `Sessions` took the start's call or never will
  # (`caller_deadline`, F-166), and an answer that has not come is lost (F-284).
  defp launching?(s, m) do
    MapSet.member?(s.launching, m.id) and not (is_integer(m.sent_at) and now() >= m.sent_at)
  end

  # Delivery.tla's NoStart (F-284): a row marked for a start whose start made no process (`at`
  # nil) while its addressee has no agent row, which `Sessions` writes before anything else. Until
  # the start's deadline the start may still write it, and the row waits. Past it nothing of the
  # row went in: a brief ends, since a later start stores its own and this one would go in in its
  # place; any other row is due again, for the addressee's next start (F-143). A row for a resume
  # names an agent row, and its evidence decides as before.
  defp unstarted(s, %{via: via, at: nil, sent_at: deadline} = m)
       when via in ["launch", "stream"] and is_integer(deadline) do
    cond do
      Agents.get(s.agents, m.to_agent) != nil -> :read
      now() < deadline -> :waits
      m.kind == "brief" -> :no_start
      true -> :again
    end
  end

  defp unstarted(_s, _m), do: :read

  # The start's deadline: a row marked for it is read again then, answered or not.
  defp at_deadline(deadline),
    do: Process.send_after(self(), :bound, max(deadline - now(), 0) + 1)

  defp settled(_s, _m, :keep), do: :ok

  defp settled(s, m, :no_start), do: write(s, m, status: "ended", attempt: :no_start)

  defp settled(s, m, :delivered) do
    # A pointer's file stays: the line is taken before the agent reads the file, in the turn it
    # starts, and nothing tells when that read is done. The framework keeps its data.
    write(s, m, status: "delivered", attempt: nil, delivered_at: now())
  end

  defp settled(s, m, :again), do: again(s, m, nil)

  # A `now` row past its bound, which no hold settled: it may have gone in, so its marker
  # settles it (`Delivery.tla`'s ToolContextTimeout).
  defp settled(s, m, :unknown), do: write(s, m, status: "unknown", attempt: :tool_context_bound)

  # Due again, first, under its same uuid.
  defp again(s, m, why),
    do: write(s, m, status: "queued", via: nil, at: nil, again: 1, attempt: why, sent_at: nil)

  # ReplyStored and NoticeStored: a delivered message's turn ended with a result that names it
  # (the fold keeps it on the message, so a later turn's never replaces it), or its process
  # ended with none (`:exited`). Either one row goes to its sender under the message's uuid,
  # whose unique index lets in one reply or one notice, across restarts and cues. A waking
  # message that rode a row into the turn is answered by that turn too (F-638): the result
  # names only its carrier, which `at` names.
  defp replies(s, folds) do
    for {sid, fold} <- folds,
        ended = for({u, _} <- fold.messages, turn_ended?(Fold.outcome(fold, u)), do: u) do
      for m <- Table.unanswered(s.db, sid, ended),
          to = sender(s, m),
          mates = hooked_with(fold, m.uuid) ++ reported(s, m, fold, m.uuid),
          do: reply_row(s, m, to, Fold.outcome(fold, m.uuid), mates, open?(fold, m.uuid))

      for m <- Table.unanswered_rides(s.db, sid, ended),
          to = sender(s, m),
          %{uuid: carrier} <- [Table.get(s.db, m.at)],
          mates = reported(s, m, fold, carrier),
          do: reply_row(s, m, to, Fold.outcome(fold, carrier), mates, open?(fold, carrier))
    end
  end

  # A command of the turn that message `uuid` began is open still (F-943's chain).
  defp open?(fold, uuid), do: match?(%{closed: false}, Fold.chain(fold, uuid))

  # A message from `framework` is answered to the delegate's parent, the sender of its brief.
  defp sender(s, %{from_agent: @framework} = m) do
    case Table.brief(s.db, m.to_agent) do
      %{from_agent: parent} -> parent
      nil -> nil
    end
  end

  defp sender(_s, m), do: m.from_agent

  defp turn_ended?({:result, _}), do: true
  defp turn_ended?(outcome), do: outcome == :exited

  # `Reply.tla`'s OneCopy (F-950): a message a hook brought in shares its turn's reply with the
  # messages `mates`. When its sender has that reply already, as the report or for a message of
  # its own, it is not sent again. Nor is one that it has as the delegate's own message of this
  # turn (F-1072, F-642's rule, as for an interactive delegate).
  defp reply_row(s, m, to, outcome, mates \\ [], open? \\ false) do
    row = m |> answer_row(to, outcome) |> or_news(m, open?)
    row = waits(row, m.to_agent, until(s, m, outcome))

    twin =
      row.kind == "reply" && (Table.twin(s.db, mates, to, row.text) || said_twin(s, m, row))

    row = if twin, do: Map.merge(row, %{status: "carried", replaced_by: twin}), else: row
    stored_quietly(s, put(s, row))
  end

  # F-1104: the latest time the app gave with its word, when it said it of this result's turn. The
  # word is read in the step that stores the row, so one taken back before it makes no news.
  defp until(s, m, {:result, %{began: began}}) when is_integer(began) do
    case delegate(s, m.to_agent) do
      %{waits: {^began, until}} -> until
      _none -> nil
    end
  end

  defp until(_s, _m, _outcome), do: nil

  # No turn is listed, so only a message counts, never a reply (F-950). Since `m` went in: an
  # earlier message is another turn's. An error wakes.
  defp said_twin(s, m, row) do
    since = m.delivered_at || m.created_at
    not failed?(row) && Table.carrier(s.db, row.from, row.to, row.text, since, [])
  end

  # A turn that ended with an error. An interactive turn's answer has neither field.
  defp failed?(row), do: row[:is_error] == true or row[:subtype] not in [nil, "success"]

  # F-983: a report that waited for the framework's message, such as a held wait's end, is the reply
  # to it, and the parent gets both. The report may be stored first. One stored before the message
  # is another turn's, and an equal text of it carries nothing. The report also quotes the reply to
  # any message whose turn ended the brief's work (F-1070). `uuid` is the message `m` went in by.
  defp reported(s, m, fold, uuid) do
    with true <- m.from_agent == @framework or ended_work?(s, fold, uuid),
         %{uuid: brief} <- Table.brief(s.db, m.to_agent),
         %{id: id} when id > m.id <- Table.answer(s.db, brief),
         do: [brief],
         else: (_ -> [])
  end

  # By the fold, never by the text: two turns may end with the same short words. An error wakes.
  defp ended_work?(s, fold, uuid) do
    turn = [uuid | Fold.same_turn(fold, uuid) || []]
    quoted = for {_, %{chain: %{outside: %{uuids: uuids}}}} <- fold.messages, u <- uuids, do: u

    not match?({:result, %{is_error: true}}, Fold.outcome(fold, uuid)) and
      (Enum.any?(turn, &(&1 in quoted)) or
         Enum.any?(Table.by_uuids(s.db, turn), &(&1.from_agent == @framework)))
  end

  defp hooked_with(fold, uuid),
    do: if(fold.messages[uuid][:hook], do: Fold.same_turn(fold, uuid) || [], else: [])

  # The reply to `m` from its addressee, or the framework's notice when its process ended first.
  defp answer_row(m, to, {:result, r}) do
    row = %{from: m.to_agent, to: to, text: r.text, uuid: Stream.uuid(), kind: "reply"}
    Map.merge(row, %{reply_to: m.uuid, subtype: r.subtype, is_error: r.is_error})
  end

  defp answer_row(m, to, :exited) do
    row = %{from: @framework, to: to, text: notice(m), uuid: Stream.uuid(), kind: "notice"}
    Map.put(row, :reply_to, m.uuid)
  end

  # `Owed.tla`'s ReplyNewsHasEnd (F-1033): a reply is news while its turn left work `open?` and the
  # word that tells the work's end is owed. An error or a process that is gone wakes.
  defp or_news(%{kind: "reply", subtype: subtype} = row, %{word_due: 1}, true)
       when subtype in [nil, "success"],
       do: if(row.is_error == true, do: row, else: Map.put(row, :wake, :news))

  defp or_news(row, _m, _open?), do: row

  # An interactive turn's answer as a headless result's: it has no result line, so no subtype.
  defp outcome({:reply, text}), do: {:result, %{text: text, subtype: nil, is_error: nil}}
  defp outcome(:ended), do: :exited

  defp notice(m),
    do:
      "Your message #{m.id} went in to #{m.to_agent}, and its process ended before it " <>
        "answered: no reply will come. Resume it to ask again."

  defp stored_quietly(_s, nil), do: :ok
  defp stored_quietly(s, id), do: announce(s, id)

  # The addressee and its transport, by its agent row (`Sessions.Agents`): a headless
  # delegate's stream, with the fold of its session; an interactive session's waiter or typed
  # write, when this Mailbox was given an `Intake` or an `Inlet`. Anything else has none.
  # F-690 (`Move.tla`'s Escalates): a move whose drain passed its bound tells the agent what
  # holds it, a framework notice under a `drain:` key. That row alone goes in while the move is
  # under way, as to a session that runs: never while its row is `stopping`, and the move's
  # stop waits for it as for any row `sending`.
  defp drain_word(s, to, rows, folds) do
    case target(s, to, folds) do
      :moving ->
        case Enum.filter(rows, &drain_word?/1) do
          [] -> {rows, :moving}
          words -> {words, target(s, to, folds, true)}
        end

      target ->
        {rows, target}
    end
  end

  defp drain_word?(m),
    do: m.from_agent == @framework and match?("drain:" <> _, key(m.reply_to))

  # Where the agent runs (F-929): `hosts:`' `home:`, and here with none. A pass's reads ask nothing
  # of a host, so their map has no `hosts`.
  defp home(%{hosts: %{home: home}}, to), do: home.(to)
  defp home(_s, _to), do: :here

  defp target(s, to, folds, drain_word \\ false) do
    case home(s, to) do
      :here -> target_here(s, to, folds, drain_word)
      {:host, _host, _fence} = there -> there
      {:unknown, {:removed, _host} = removed} -> removed
      {:unknown, _why} -> :home_unknown
    end
  end

  defp target_here(s, to, folds, drain_word) do
    srow = s.agents |> Agents.get(to) |> Agents.unheld(div(now(), 1000))

    cond do
      Agents.ended?(srow) ->
        {:ended, srow}

      # A move under way (Move.tla's MarkWhileEnding): no row that would start a turn goes in
      # until the session runs on the other account; a waiting call's answer still may, and
      # so may the drain's word (F-690).
      Agents.moving?(srow) and not drain_word ->
        :moving

      # F-639 (`Delegate.tla`'s RowsEnded once Gone): a delegate finished or failed whose
      # process is gone is never resumed, so its rows are answered now, not at its agent row's
      # end, which a later settle of `Delegates` writes.
      stopped?(s, to, srow) ->
        {:gone, srow}

      # A usage limit's reset not yet passed (Boxes.tla's NoRowIntoLimit): a row handed in
      # would start a turn into the limit. After it, the turn is read as any row's.
      Agents.limit(srow) != nil ->
        :limited

      # A finished delegate whose seat is not held (F-301, `Delegate.tla`'s Gated): a row handed
      # in would start a turn with no lease. Read in this step, the one that marks.
      not seated?(s, to) ->
        :unseated

      # A screen the look read logged out, its account still marked (F-582, `Login.tla`'s
      # Type): held, never handed to the Inlet, until a check clears the mark.
      # An unread mark holds it too, and is read again (F-881).
      lost = lost_held(s, srow) ->
        lost

      Agents.headless?(srow) and is_binary(srow.session_id) ->
        {:stream, srow, folds[srow.session_id]}

      Agents.headless?(srow) ->
        :not_started

      srow != nil and (s.waiter.intake != nil or s.typed != nil) ->
        {:waiter, srow}

      true ->
        :none
    end
  end

  # The addressees whose rows wait, none of them `sending`, each with its oldest row and why.
  defp held_now(s, at) do
    # A quiet row waits for a carrier by design, so it holds nothing (F-488).
    waking = Enum.reject(Table.open_rows(s.db), &rides?/1)

    for {to, rows} <- Enum.group_by(waking, & &1.to_agent),
        not Enum.any?(rows, &(&1.status == "sending" and &1.via != "host")),
        oldest = Enum.min_by(rows, & &1.created_at),
        why = Enum.find_value(rows, &way_cause/1) || hold_cause(s, to, oldest, at),
        since = min(wakes_from(oldest), at),
        into: %{},
        do: {to, %{why: why, since: since, id: oldest.id, from: oldest.from_agent}}
  end

  # From when a waking row is waited for. One that the app let wait (F-1104) may be hours old as it
  # wakes, and has its whole bound from its latest time on.
  defp wakes_from(m), do: max(m.created_at, m.news_until || 0)

  # F-503b (`Stall.tla`'s ShowHeld): each message held past `held_bound:` tells its sender why,
  # once, under a key of its own; a restart that tells it again stores nothing.
  defp tell_held(s, now) do
    held = held_now(s, now)

    told =
      for m <- told_due(s, held), now >= m.created_at + s.held_bound, reduce: s.told_held do
        told ->
          held_notice(s, m, held[m.to_agent].why, now)
          MapSet.put(told, m.id)
      end

    told =
      for m <- away_due(s), now >= m.updated_at + s.held_bound, reduce: told do
        told ->
          away_notice(s, m, now)
          MapSet.put(told, {:away, m.id})
      end

    %{s | told_held: told}
  end

  # A host that is not heard gives no word, and nothing bounds that (F-929). So the sender of a
  # message on its way is told once, from its mark on. `updated_at` is the mark's time, or that of
  # the link's last answer that differed.
  defp away_due(s) do
    for %{status: "sending", via: "host", kind: kind} = m <- Table.open_rows(s.db),
        kind in [nil, "msg"] and not quiet?(m),
        not MapSet.member?(s.told_held, {:away, m.id}),
        do: m
  end

  defp away_notice(s, m, now) do
    host_told(
      s,
      m,
      "away",
      "message #{m.id} to #{m.to_agent} is on its way to host #{m.host}, which has not answered " <>
        "for #{div(now - m.updated_at, 1000)} s. It may still be read, or be read already. If you " <>
        "send it again, it can arrive twice.",
      :news
    )
  end

  defp way_cause(%{status: "sending", via: "host"} = m),
    do: "message #{m.id} is on its way to host #{m.host}, which has not answered yet"

  defp way_cause(_row), do: nil

  defp told_due(s, held) do
    for %{status: "queued", kind: kind} = m <- Table.open_rows(s.db),
        kind in [nil, "msg"] and Map.has_key?(held, m.to_agent),
        not quiet?(m),
        not MapSet.member?(s.told_held, m.id),
        do: m
  end

  defp held_notice(s, m, why, now) do
    with to when is_binary(to) <- sender(s, m) do
      age = div(now - m.created_at, 1000)
      text = "held: message #{m.id} to #{m.to_agent} has waited #{age} s: #{why}"
      row = %{from: @framework, to: to, text: text, uuid: Stream.uuid(), kind: "notice"}
      # The message still waits, and its end undelivered is told by a row that wakes.
      row = Map.merge(row, %{wake: :news, reply_to: "key:held:" <> m.uuid})
      stored_quietly(s, put(s, row))
    end
  end

  # Why `target/3` and the transports leave a row queued, in the order `target/3` reads them.
  defp hold_cause(s, to, oldest, at) do
    case home(s, to) do
      :here -> cause_here(s, to, oldest, at)
      {:host, host, fence} -> cause_there(s, host, fence, oldest)
      {:unknown, :starting} -> "it has not started on its host yet"
      # This pass ends it, and says so.
      {:unknown, {:removed, _host}} -> nil
      {:unknown, why} -> "its host is not known: #{Store.text(why)}"
    end
  end

  defp cause_there(s, host, fence, oldest) do
    agent = Hosts.agent(s.hosts.db, host, oldest.to_agent)

    cond do
      ended_there?(agent, fence) -> nil
      refused_there?(oldest, agent) -> "its last try was refused: #{oldest.attempt}"
      not lives_there?(agent, fence) -> "no process of it is known to run on host #{host}"
      true -> "it has not been handed on yet"
    end
  end

  defp cause_here(s, to, oldest, at) do
    srow = s.agents |> Agents.get(to) |> Agents.unheld(div(at, 1000))
    limit = Agents.limit(srow)

    cond do
      srow == nil -> "no agent row of it yet"
      Agents.ended?(srow) -> nil
      Agents.moving?(srow) -> "a move of it under way"
      limit != nil -> limit_cause(limit)
      not seated?(s, to) -> "its seat is not held: it is finished, and waits for a lease"
      lost = lost_held(s, srow) -> lost_cause(lost, srow.account)
      is_binary(oldest.attempt) -> "its last try was refused: #{oldest.attempt}"
      true -> "its turn has not ended"
    end
  end

  defp lost_cause(:logged_out, account),
    do: "account #{account} lost its login, and waits for a login"

  defp lost_cause(:mark_unread, account),
    do: "its screen reads logged out, and account #{account}'s login could not be read yet"

  defp limit_cause(%{"until" => until} = limit) do
    whose =
      if limit["account"] == true,
        do: "account #{limit["read_on"]}'s usage limit",
        else: "its session's usage limit"

    "#{whose} until #{until |> DateTime.from_unix!() |> DateTime.to_iso8601()}"
  end

  # The look a pass makes in its task has no gate: the step that marks reads it.
  defp seated?(%{delegate: _} = s, to), do: not match?(%{seated: false}, delegate(s, to))
  defp seated?(_r, _to), do: true

  # `Delegates`' latest row of `to` (`Delegates.Work.delegate/2`), or nil: no such row, or no
  # `delegate:` function given.
  defp delegate(%{delegate: delegate}, to), do: delegate.(to)
  defp delegate(_r, _to), do: nil

  # Finished or failed, and its agent row free: its process is gone, and no process of this
  # row runs again. A stop under way (`stopping`) may still fail and leave it running, so it
  # is not read here; a send refuses it (`reachable/3`).
  defp stopped?(s, to, srow) do
    srow != nil and Agents.free?(srow) and done?(delegate(s, to))
  end

  defp done?(drow), do: match?(%{status: status} when status in ~w(finished failed), drow)

  # An interactive row whose screen a look read logged out (`Agents.logged_out/1`), its account
  # not read unmarked. With no `marked:` nothing clears it but a look that reads another screen.
  # The mark is the pass's own read (`marks/2`), never asked here, in the Mailbox's process. The
  # `Inlet` reads it once more before it types (`pickup/2`).
  defp lost_held(s, srow) do
    if lost_screen?(srow) do
      case s.marks[srow.account] do
        {{:ok, false}, _at} -> nil
        # The screen was read logged out after this pass read the marks.
        nil -> :mark_unread
        {{:unknown, _}, _at} -> :mark_unread
        _marked_or_refused -> :logged_out
      end
    end
  end

  defp lost_screen?(srow),
    do: srow != nil and not Agents.headless?(srow) and Agents.logged_out(srow) != nil

  defp marked(%{marked: marked}, account) when is_function(marked, 1), do: marked.(account)
  defp marked(_s, _account), do: {:refused, :no_marked}

  # The Inlet's `logged_out:` (`Login.tla`'s Pickup): read in the write's step, once the screen
  # reads logged out. Only a line the look recorded, on an account now read unmarked, takes it.
  defp pickup(reads, name) do
    row = Agents.get(reads.agents, name)

    cond do
      Agents.logged_out(row) == nil -> {:refused, :unread}
      marked(reads, row.account) == {:ok, false} -> :ok
      true -> {:refused, :marked}
    end
  end

  defp deliver(s, rows, :none) do
    for %{status: "queued"} = m <- rows,
        m.attempt != "no_delivery",
        do: write(s, m, attempt: :no_delivery)

    s
  end

  defp deliver(s, _rows, :home_unknown), do: s

  # A person removed its host. What the link had is settled by the removal's word, so these never went.
  # First the notice, under a key of its own: a restart between the two tells it once.
  defp deliver(s, rows, {:removed, host}) do
    for %{status: "queued"} = m <- rows do
      text = "not sent: message #{m.id} to #{m.to_agent}: host #{host} was removed. "

      host_told(
        s,
        m,
        "removed",
        text <> "Start #{m.to_agent} again, then send the message again."
      )

      write(s, m, status: "ended", attempt: {:removed, host})
    end

    s
  end

  defp deliver(s, _rows, :not_started), do: s
  defp deliver(s, _rows, :moving), do: s
  defp deliver(s, _rows, :limited), do: s
  defp deliver(s, _rows, :logged_out), do: s
  # F-881: the login's end is cued once, and this pass may have spent that cue, so the timer's
  # pass reads the mark again (`Login.tla`'s UnreadMark and PassAgain).
  defp deliver(s, _rows, :mark_unread), do: pass_later(s)
  defp deliver(s, _rows, :unseated), do: s

  # An agent that ended takes nothing: no process of it runs again (EndedNotDelivered). A row
  # stored since its end is a later start's, a brief stored before `Sessions` writes that start
  # or a message `not_ended/2` let in behind it, and waits for it (F-556). "Since" is read from
  # the end's own time, which only the end writes, never the row's last write (F-165).
  defp deliver(s, rows, {:ended, srow}) do
    end_rows(s, rows, ended_why(srow), &before_end?(&1, srow.ended_at))
    s
  end

  # F-639: every row still queued, since no later start of the name is under way: one would
  # have written a newer `Delegates` row first.
  defp deliver(s, rows, {:gone, srow}) do
    end_rows(s, rows, stopped_why(srow))
    s
  end

  defp deliver(s, rows, {:stream, srow, fold}) do
    cond do
      # EndedFirst: queued rows only; a sending one is settled first.
      match?(%{gone: true, ending: true}, fold) ->
        end_rows(s, rows, session_ended(srow))
        s

      # One row in flight per addressee, and a quiet row never by itself (F-488).
      Enum.any?(rows, &in_flight?/1) or not ready?(srow, fold) or carrier(rows) == nil ->
        s

      carrier(rows).id in s.unwritten ->
        s

      true ->
        mark(s, carrier(rows), srow.session_id, fold.resumes)
    end
  end

  # A main session's waiter: one row in flight, to a running session that has a waiter held now
  # (each turn's end starts one). Claude Code takes the text into an ended turn, or queues it
  # into a running one (a person's prompt started a turn while the last turn's waiter waited);
  # nothing is typed either way. A session with no waiter gets the Inlet's typed write, into an
  # ended turn only; with no Inlet, or a text it refused, its rows stay due, and `Intake`'s
  # waiter cue tries them again. `look` is what the pass read of the session (`look/2`); a
  # session it did not read as it runs now (its first row came due in this pass) is read by
  # the next pass.
  defp deliver(s, rows, {:waiter, srow, look}) do
    m = carrier(rows)

    cond do
      m == nil or Enum.any?(rows, &in_flight?/1) ->
        s

      not Agents.running?(srow) or not is_integer(srow.pid) or not is_binary(srow.session_id) ->
        s

      # Its look was cut (F-835): it decides nothing, and the timer's pass reads it again, since
      # no cue may come. The timer's wait keeps a read that keeps raising from a loop of passes.
      look == :cut ->
        pass_later(s)

      # A look whose own read did not answer decides nothing either (F-840), and the timer's
      # pass reads it again.
      match?(%{pid: pid, session_id: sid} when pid == srow.pid and sid == srow.session_id, look) ->
        s = interactive(s, m, srow, look)
        if unanswered_look?(look), do: pass_later(s), else: s

      true ->
        %{s | again: s.again || false}
    end
  end

  # An agent on another host (F-929): an order on its link, while a run of it lives there and did not
  # refuse the row. One mark of each mode is under way (`HostLanes.tla`, rule 1). The node holds an
  # order until a tool call or the turn's end takes it, so no turn is read here. A brief or a word to
  # go on goes with its start's order, and what is behind it waits for that start. An end there ends
  # the rows, whenever they were stored: its time is another clock's.
  defp deliver(s, rows, {:host, host, fence}) do
    agent = Hosts.agent(s.hosts.db, host, hd(rows).to_agent)
    marked? = Enum.any?(rows, &in_flight?/1)

    cond do
      Enum.any?(rows, &(&1.kind in ["brief", "resume"])) ->
        s

      ended_there?(agent, fence) and not marked? ->
        end_rows(s, rows, ended_why(Map.put(agent, :session_id, agent.session)))
        s

      lives_there?(agent, fence) ->
        # `now` first: a quiet `now` row rides with either, and gets in sooner with that one.
        {now, others} = Enum.split_with(rows, &(&1.mode == "now"))
        s |> lane(now, host, agent) |> lane(others, host, agent)

      true ->
        s
    end
  end

  # The rows of one mode. A row in another one's text has no mark of its own, and that other one may
  # be of the other mode.
  defp lane(s, rows, host, agent) do
    m = carrier(rows)
    marked? = Enum.any?(rows, &(in_flight?(&1) and not (&1.via == "host" and &1.at != nil)))

    if m == nil or marked? or refused_there?(m, agent),
      do: s,
      else: mark_there(s, m, host, agent)
  end

  defp ended_there?(agent, fence),
    do: agent != nil and agent.fence == fence and agent.status in ["refused", "ended"]

  defp lives_there?(agent, fence) do
    agent != nil and agent.fence == fence and Agents.running?(agent) and not agent.gone and
      not agent.lost
  end

  # Whether the row's last mark was for the run that the agent has now. Such a row is due again only
  # because that run refused it, so another run may take it and this one never will.
  defp refused_there?(m, agent) do
    agent != nil and m.host == agent.host and m.fence == agent.fence and m.run == run(agent)
  end

  # A run may have no name, and that is not "no mark".
  defp run(agent), do: agent.run || ""

  # `HostMail.tla`'s Marks: the row and those in its text, in one commit, then the order.
  defp mark_there(s, m, host, agent) do
    case framed(s, m) do
      {:ok, text} ->
        # A tool call would give the agent all that is in a `now` order's text, so no row that waits
        # for the turn's end is in it. A waking `now` row waits for no turn's end.
        now? = m.mode == "now"
        room = if now?, do: @host_now_room, else: @host_room
        fits? = &(&1.mode == m.mode or (rides?(&1) and not now?))
        {_text, rides} = if alone?(m), do: {text, []}, else: with_rides(s, m, text, room, fits?)
        # A quiet row has no deliver bound, so it may outlive the row whose refusal it shared.
        rides = Enum.reject(rides, &refused_there?(&1, agent))
        mark = [status: "sending", via: "host", session_id: nil, attempt: nil]
        mark = mark ++ [host: host, fence: agent.fence, run: run(agent)]
        mark = mark ++ [sent_at: Transport.Host.held()]
        rows = [{m, nil} | Enum.map(rides, &{&1, m.id})]

        Store.transaction(s.db, fn ->
          for {r, at} <- rows, do: Table.update(s.db, r.id, mark ++ [at: at, hand: r.hand + 1])
        end)

        for {r, _at} <- rows, do: announce(s, r.id)
        order(s, Table.get(s.db, m.id))

      {:refused, why} ->
        tried(s, m, why)
        s
    end
  end

  # `HostMail.tla`'s Asks: the order of the row's hand, its text made again from the rows marked with
  # it. The link takes a hand once, so it is asked until the hand is in the table.
  defp order(s, m) do
    mine? = &(&1.id == m.id or (&1.via == "host" and &1.at == m.id))
    rows = Enum.filter(Table.open_rows(s.db), mine?)

    texts =
      for r <- rows, {:ok, text} <- [framed(s, r)] do
        if r.id == m.id, do: text, else: Transport.Waiter.text(text, r.uuid)
      end

    if length(texts) == length(rows) do
      body = %{"uuid" => m.uuid, "text" => Enum.join(texts, "\n\n")}
      kind = if m.mode == "now", do: "now", else: "message"
      order = %{agent: m.to_agent, kind: kind, fence: m.fence, body: body, hand: m.hand}
      order = Map.put(order, :rides, for(r <- rows, r.id != m.id, do: {r.uuid, r.hand}))
      ask = s.hosts.order
      hand_on(s, m, fn -> ask.(m.host, order) end, &ordered/3)
    else
      # The app's frame took each text at the mark and refuses one now.
      tried(s, m, {:bad, :frame})
      pass_later(s)
    end
  end

  # Only the table says that the order was written. One refusal is for good, and says that it was
  # not: a line longer than the link takes.
  defp ordered(_s, _m, {:ok, _}), do: :ok

  defp ordered(s, m, {:refused, {:too_large, size, most}} = refused) do
    text = "not delivered: message #{m.id} to #{m.to_agent} takes #{size} bytes on the link to "
    text = text <> "host #{m.host}, which takes #{most}. Send a shorter one."
    length_refused(s, m, refused, text, true)
  end

  # The link writes nothing for a removed host any more. An earlier call for this hand may have been
  # written, and then the removal's word settles the row. With no word it never went, nor what rides it.
  defp ordered(s, m, {:refused, :removed}) do
    if Transport.Host.settle(m, words(s, m), m.fence) == :ask do
      back = @off_carrier ++ [attempt: :removed]
      for r <- Table.host_rows(s.db), r.via == "host" and r.at == m.id, do: write(s, r, back)
      write(s, m, back)
    end
  end

  defp ordered(s, m, {_refused_or_unknown, why}), do: tried(s, m, why)

  # No row ends for the length of others. One with rides that `fits?` alone goes again, once, with
  # none (`alone?/1`), also to the same run. Any other is undelivered, and its sender is told. The
  # rides are due again, for the same run too: nothing refused them for themselves.
  defp length_refused(s, m, why, text, fits?) do
    rides = for %{status: "sending"} = r <- Table.host_riders(s.db, m.id), do: r.id
    again? = rides != [] and fits?
    if not again?, do: host_told(s, m, "out", text)

    fields =
      if again?,
        do: @off_carrier ++ [again: 1, attempt: {:alone, why}],
        else: [status: "undelivered", attempt: why]

    freed =
      write(s, m, fields, fn db, id ->
        for r <- rides, do: Table.update(db, r, @off_carrier ++ [attempt: :carrier])
        if again?, do: rides, else: rides ++ Table.free(db, id)
      end)

    for id <- [m.id | freed], do: announce(s, id)
  end

  # `decoded/1` has the tuple as a list.
  defp alone?(m), do: match?(["alone", _why], decoded(m.attempt))

  defp tried(s, m, why), do: if(m.attempt != Store.text(why), do: write(s, m, attempt: why))

  # Ends the `queued` rows of `rows` that `ends?` holds of, then by the same rule each row that is due
  # in the place of one of them (F-965). Answers the ids of all.
  defp end_rows(s, rows, why, ends? \\ fn _row -> true end)
  defp end_rows(_s, [], _why, _ends?), do: []

  defp end_rows(s, rows, why, ends?) do
    ended = for %{status: "queued"} = m <- rows, ends?.(m), do: {m.id, end_row(s, m, why)}
    due = for {_id, changed} <- ended, id <- changed, do: Table.get(s.db, id)
    Enum.map(ended, &elem(&1, 0)) ++ end_rows(s, due, why, ends?)
  end

  # Both times are wall-clock milliseconds, so within the end's own millisecond the order is
  # not known. A brief there waits: a later start's brief may follow its end that closely, and
  # a start's own brief cannot go unsent and its start end within one millisecond (a refused
  # start's brief is settled by `ended/3` instead). An end with no time yet (a file an earlier
  # build wrote, until `Sessions` opens it) ends no brief.
  # F-556 (`Delegate.tla`'s RowsEnded, NeverJustEnded): a message its addressee will never
  # take is answered to its sender as not delivered, with why, before the row is written
  # `ended`. The notice's key is the row's own, so a pass that ends it again after a restart
  # stores no second notice. A reply, a notice or an answer tells no one, as at the deliver
  # bound.
  defp end_row(s, m, why) do
    with kind when kind in [nil, "msg"] <- m.kind,
         to when is_binary(to) <- sender(s, m) do
      text =
        "not delivered: message #{m.id} to #{m.to_agent}: #{why}, and no process of it runs. " <>
          "Start #{m.to_agent} again, then send the message again."

      row = %{from: @framework, to: to, text: text, uuid: Stream.uuid(), kind: "notice"}
      stored_quietly(s, put(s, Map.put(row, :reply_to, "key:ended:" <> m.uuid)))
    end

    write(s, m, status: "ended")
  end

  defp ended_why(%{status: "refused"}), do: "its start was refused"

  defp ended_why(%{reason: reason} = srow) when is_binary(reason),
    do: "#{session_ended(srow)} (#{reason})"

  defp ended_why(srow), do: session_ended(srow)

  # The session the notice is about, by its id and the time it ended (F-591): a later start of
  # the same name runs another session, so "it ended" alone reads as that one's end.
  defp session_ended(srow) do
    id = if is_binary(srow.session_id), do: " #{srow.session_id}", else: ""

    at =
      if is_integer(srow.ended_at),
        do: " at #{srow.ended_at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()}",
        else: ""

    "its session#{id} ended#{at}"
  end

  defp stopped_why(srow) do
    id = if is_binary(srow.session_id), do: " #{srow.session_id}", else: ""
    why = if is_binary(srow.reason), do: " (#{srow.reason})", else: ""
    "its session#{id} stopped#{why}"
  end

  # F-556, F-639 (`Delegate.tla`'s MessageRefused, NeverUnreached): a message no process of its
  # addressee will take is refused at send, so its sender learns at once what to do next. Gone:
  # its agent row ended, or it is finished or failed and its agent row stopping or free (its
  # end under way, or its process exited; such a delegate is never resumed). A brief stored
  # since an end is a later start's, under way: a message then waits for that start, as the
  # brief does. A quiet message to a finished delegate whose seat is closing or free, with no
  # waking row to it, has nothing to carry it: no lease is asked for a quiet row.
  defp reachable(s, to, wake) do
    srow = Agents.get(s.agents, to)
    drow = delegate(s, to)

    cond do
      # An end there answers each row as it is read (`deliver/3`).
      home(s, to) != :here -> :ok
      Agents.ended?(srow) and later_start?(s, to, srow) -> :ok
      Agents.ended?(srow) or ending?(srow, drow) -> {:refused, {:ended, said(to, srow, drow)}}
      wake == false and unwoken?(s, to, drow) -> {:refused, {:finished, said(to, srow, drow)}}
      true -> :ok
    end
  end

  # An agent that the tree has on another host, while `hosts:` does not send its mail there (F-891): its row
  # would wait here for a session that never comes. So nothing is stored.
  defp carried(s, grants, to) do
    host = Grants.on_host(grants, to)
    if host != nil and home(s, to) == :here, do: {:refused, {:on_host, host}}, else: :ok
  end

  defp later_start?(s, to, srow) do
    brief = Table.brief(s.db, to)
    brief != nil and not before_end?(brief, srow.ended_at)
  end

  defp ending?(srow, drow) do
    srow != nil and not Agents.moving?(srow) and
      (srow.status == "stopping" or Agents.free?(srow)) and done?(drow)
  end

  defp unwoken?(s, to, drow) do
    match?(%{status: "finished", seat: seat} when seat in ~w(closing free), drow) and
      not Enum.any?(Table.open_rows(s.db), &(&1.to_agent == to and not quiet?(&1)))
  end

  # What a refusal names (F-639): the delegate's last status and its report's state, from
  # `Delegates`' row (the agent row's status where there is none), its agent row's status as
  # `session`, and what its sender does next.
  defp said(to, srow, drow) do
    drow = drow || %{}
    session = srow && srow.status

    next =
      if session == "running",
        do:
          "#{to} is finished and quiet, and nothing carries a message with wake false: " <>
            "send it with wake true to take #{to} up again",
        else: "no process of #{to} will take a message: start #{to} again, then send it again"

    %{status: drow[:status] || session, report: drow[:report], session: session, next: next}
  end

  defp before_end?(m, at) when is_integer(at), do: m.created_at < at
  defp before_end?(_m, nil), do: false

  defp interactive(s, m, srow, %{held: {:ok, true}}), do: hand(s, m, srow)

  defp interactive(s, m, srow, %{held: held, turn: turn}) do
    refused = Transport.Typed.stuck?(m.attempt)

    cond do
      # Only a waiter known absent: an unread one may be there, and its turn not ended.
      held == {:ok, false} and s.typed != nil and not refused ->
        type(s, m, srow, turn)

      refused and held == {:ok, false} and s.typed != nil ->
        stuck(s, m, srow, turn)

      m.attempt != "no_waiter" and not refused ->
        write(s, m, attempt: :no_waiter)
        s

      true ->
        s
    end
  end

  # A row the Inlet refused, its session idle with no waiter (`Delivery.tla`'s `Stuck`, F-240):
  # no waiter comes until a turn of it ends. Wake: the wake line, typed once in its place, its
  # mark written first, so a restart never types it again; that turn's end brings the waiter,
  # which carries the row. WaitBound: past the bound none came. The row is undelivered, never
  # sent, its sender told, and the next row to the session goes now, not at the next cue,
  # which may never come. A turn running now ends with a waiter: neither, yet.
  defp stuck(s, _m, _srow, {:refused, _}), do: s

  defp stuck(s, m, srow, :ok) do
    cond do
      waited?(s, m) ->
        write(s, m, status: "undelivered", attempt: {:wait_bound, JSON.decode!(m.attempt)})
        told(s, m)
        send(self(), :bound)
        s

      m.woke_at == nil ->
        wake(s, m, srow)

      true ->
        s
    end
  end

  defp wake(s, m, srow) do
    write(s, m, woke_at: now())
    wait_timer(s, Table.get(s.db, m.id))
    reads = Map.take(s, [:agents, :typed, :waiter, :marked])
    turn = fn -> turn_now(reads, srow.name, srow.pid) end
    inlet = s.typed.inlet
    lost = fn -> pickup(reads, srow.name) end
    opts = [release: srow.release, turn: turn, buffer: "caf-wake-#{m.uuid}", timeout: @inlet]
    opts = [logged_out: lost] ++ opts
    # Its answer writes nothing: the row stays queued, and the waiter or the bound settles it.
    # A redraw that left the screen unrecognized tells the parent, as a row's does.
    hand_on(
      s,
      m,
      fn -> Inlet.type(inlet, srow.name, Transport.Typed.wake(m.uuid), opts) end,
      fn
        s, m, {:unknown, {:screen, :unrecognized}} -> unreadable(s, m)
        _s, _m, _ -> :ok
      end
    )
  end

  # The undelivered row's notice to its sender, under its key, as a process's end gives one.
  defp told(s, m), do: undelivered(s, m, "after #{div(s.typed.wait_bound, 1000)} s")

  defp undelivered(s, m, why) do
    to = sender(s, m)
    text = "undelivered: message #{m.id} to #{m.to_agent}, #{why}"
    row = %{from: @framework, to: to, text: text, uuid: Stream.uuid(), kind: "notice"}
    if to, do: stored_quietly(s, put(s, Map.put(row, :reply_to, m.uuid)))
  end

  # A row to a headless session that is too long for a line, with no home to write its file in:
  # its sender is told, and the next pass hands on the rows behind it.
  defp too_long(s, m) do
    write(s, m, status: "undelivered", attempt: {:too_long, :no_home})
    most = Stream.Line.max_message()

    undelivered(
      s,
      m,
      "its text has #{byte_size(m.text)} bytes, and a line takes #{most} with its JSON. " <>
        "Send a shorter one."
    )

    %{s | again: s.again || false}
  end

  # Mark, then the hand-on: refused undoes the mark (nothing was marked in Stream); unknown
  # stays sending for Stream's fold to settle.
  defp mark(s, m, sid, at) do
    case stream_line(s, m) do
      {:ok, text, rides} ->
        ride(s, m, rides)
        mark(s, m, sid, at, text)

      # `Delivery.tla`'s WaitBound for a headless session: no waiter ever takes it there.
      {:refused, {:too_long, :no_home}} ->
        too_long(s, m)

      # Its file could not be written, as on a full disk. No cue says that this ended, so the
      # `:pass` timer alone tries again.
      {:unknown, {:due_file, _} = why} ->
        tried(s, m, why)
        pass_later(%{s | unwritten: MapSet.put(s.unwritten, m.id)})

      {:refused, why} ->
        tried(s, m, why)
        s
    end
  end

  defp mark(s, m, sid, at, text) do
    write(s, m, status: "sending", via: "stream", session_id: sid, at: at)
    stream = s.stream

    hand_on(
      s,
      m,
      fn -> Stream.write(stream, sid, {:message, m.uuid, text}, timeout: @step) end,
      fn
        _s, _m, {:ok, _} -> :ok
        s, m, {:refused, why} -> write(s, m, status: "queued", via: nil, at: nil, attempt: why)
        s, m, {:unknown, why} -> write(s, m, attempt: why)
      end
    )
  end

  # Mark, then the hand-on, as `mark/4`. The hand-on reads the transcript's offset before its
  # write, which bounds what its settle reads, and its answer writes it (F-289): until then no
  # settle reads the row, and a restart before it reads the transcript from its first byte. Sent
  # or unknown starts the take bound: the text may have been read.
  defp hand(s, m, srow), do: with_framed(s, m, &hand(&1, m, srow, &2))

  defp hand(s, m, srow, text) do
    mark = [status: "sending", via: "waiter", session_id: srow.session_id, at: srow.pid]
    write(s, m, mark ++ [from_byte: nil, sent_at: nil])
    text = Transport.Waiter.text(text, m.uuid)
    {intake, reads} = {s.waiter.intake, Map.take(s, [:waiter])}

    hand_on(
      s,
      m,
      fn ->
        from = offset(reads, srow)
        {from, Intake.deliver(intake, srow.account, srow.session_id, text, timeout: @step)}
      end,
      &sent/3
    )
  end

  # A waiter's or typed write's answer, with the offset its hand-on read: sent or unknown
  # starts the take bound, refused undoes the mark.
  defp sent(s, m, {from, answer}) when is_integer(from), do: sent(s, m, answer, from_byte: from)
  defp sent(s, m, answer), do: sent(s, m, answer, [])

  defp sent(s, m, {:ok, :sent}, from) do
    write(s, m, [sent_at: now(), attempt: nil] ++ from)
    bound(s, now())
  end

  defp sent(s, m, {:refused, why}, _from) do
    write(s, m, status: "queued", via: nil, at: nil, sent_at: nil, attempt: why)
    refused(s, m)
  end

  defp sent(s, m, {:unknown, why}, from) do
    write(s, m, [sent_at: now(), attempt: why] ++ from)
    if why == {:screen, :unrecognized}, do: unreadable(s, m)
    bound(s, now())
  end

  # The Inlet's redraw left the screen unrecognized (F-548, `Inlet.tla`'s SecondRead): the
  # addressee's unreadable prompt opens on its agent row (F-503c, `Inlet.tla`'s Open), which the
  # inbox lists for a person and tells a delegate's parent. The Inlet answers so once per
  # spell, and `Sessions` keeps one open prompt a row. An answer other than opened or open
  # leaves no prompt: it is logged, since the row's own attempt still says why it waits.
  defp unreadable(%{sessions: nil}, _m), do: :ok

  defp unreadable(s, m) do
    case Sessions.unreadable(s.sessions, m.to_agent, timeout: @step) do
      {:ok, _opened_or_open} ->
        :ok

      other ->
        Logger.warning("unreadable prompt of #{m.to_agent} not opened: #{inspect(other)}")
        :ok
    end
  end

  defp waiter?(%{waiter: %{intake: nil}}, _srow), do: {:ok, false}

  defp waiter?(s, srow),
    do: Intake.waiter?(s.waiter.intake, srow.account, srow.session_id, timeout: @step)

  # The typed write: marked only once the session file reads idle, or `shell`, a turn ended with
  # a background command still running, which may never end (F-406), so a row is not marked and
  # unmarked at every cue while a turn runs; the Inlet reads the turn again in its own step,
  # with the screen. `sent_at` at the mark is the latest the keys can go in, the Inlet's call
  # timeout past it, so a restart before the answer waits that long and the bound. `turn` is
  # the pass's read (`look/2`).
  defp type(s, m, srow, turn) do
    case turn do
      :ok ->
        type_line(s, m, srow, line(s, m, srow))

      {:refused, why} ->
        if m.attempt != Store.text(why), do: write(s, m, attempt: why)
        s
    end
  end

  # The text pasted: the row's own within the paste's bound (F-279), any number of lines, or
  # else one line that names the file its text is written to in the agent's due directory,
  # which its start may read (F-142). Nothing is pasted yet, so a file that could not be
  # written refuses the write.
  defp line(s, m, srow) do
    with {:ok, text} <- framed(s, m) do
      {text, rides} = with_rides(s, m, text)
      pasted = Transport.Typed.text(text, m.uuid)

      if byte_size(pasted) <= Transport.Typed.bound() do
        {:ok, pasted, rides}
      else
        with {:ok, line} <- pointed(s, srow.name, m, text, rides) do
          {:ok, Transport.Typed.pointer(line, m.uuid), rides}
        else
          {:unknown, why} -> {:refused, why}
          refused -> refused
        end
      end
    end
  end

  # The line in place of `text`, once the file it names holds `text`.
  defp pointed(s, name, m, text, rides) do
    with {:ok, path} <- due_file(s, name, m, text),
         {:ok, line} <- pointer(s, m, path),
         do: {:ok, ride_marks(line, rides)}
  end

  # The text of a stream line (F-1026): the row's own with its rides, or for one longer than
  # `Stream.Line` takes, a line naming its file, as a typed row's. The line is measured, not the
  # text, since its JSON is longer. With no home no file is written, so the row goes without its
  # rides if it fits then.
  defp stream_line(s, m) do
    with {:ok, own} <- framed(s, m) do
      {text, rides} = with_rides(s, m, own)

      cond do
        not too_long?(m, text) ->
          {:ok, text, rides}

        s.home == nil and not too_long?(m, own) ->
          {:ok, own, []}

        true ->
          with {:ok, line} <- pointed(s, m.to_agent, m, text, rides), do: {:ok, line, rides}
      end
    end
  end

  defp too_long?(m, text),
    do: Stream.Line.encode({:message, m.uuid, text}) == {:refused, :too_long}

  # A pointer's line with the marks of the rows riding it (F-638): their texts are in the file,
  # and a turn's reader finds each row that went in with it by its mark in the transcript.
  defp ride_marks(line, rides),
    do: line <> Enum.map_join(rides, &(" " <> Transport.Waiter.mark(&1.uuid)))

  # The line that names the file a row's text is in, framed with its sender as the text is.
  defp pointer(_s, %{kind: kind}, path) when kind in ["brief", "resume"],
    do: {:ok, Transport.pointer_line(path, false)}

  defp pointer(s, m, path), do: framed(s, %{m | text: Transport.pointer_line(path)})

  # The text an agent reads of row `m`, framed with its sender by `frame/1` or the app's
  # `frame:` (F-170); a brief and a word to go on are the delegate's own prompt, as they are.
  # Every transport's text comes from here, so a mark the row's text quotes is quoted on every
  # route (`Transport.Waiter.quoted/1`, F-858), and each bound is checked on that text.
  defp framed(_s, %{kind: kind} = m) when kind in ["brief", "resume"],
    do: {:ok, Transport.Waiter.quoted(m.text)}

  defp framed(s, m) do
    {from, kind} = sender_of(&Table.by_uuid(s.db, &1), m)
    account = with %{account: a} <- Agents.get(s.agents, from), do: a
    text = Transport.Waiter.quoted(m.text)
    row = %{from: from, kind: kind, to: m.to_agent, text: text, account: account, head: m.head}

    case s.frame.(row) do
      text when is_binary(text) and text != "" -> {:ok, text}
      _ -> {:refused, {:bad, :frame}}
    end
  end

  # A row's widget (F-449): whose it is and its kind as its frame names them, with that agent's
  # host and account. A message's `reply_to` holds its key, so only an answer's names a row.
  # `answered` and `agents` are read once per call, by uuid and by name.
  defp widget(answered, agents, m) do
    {from, frame} = sender_of(&answered[&1], m)
    kind = if frame == "message", do: "msg", else: frame
    agent = agents[from] || %{}
    reply_to = if m.kind in ["reply", "notice", "answer", "withdrawn"], do: m.reply_to
    row = %{m | reply_to: reply_to, quiet: m.quiet == 1}
    sender = %{from: from, kind: kind, host: agent[:host], account: agent[:account]}
    answered(answered, m, Widget.delivery(row, sender))
  end

  defp answered(answered, %{kind: "answer", answer: answer, reply_to: ask} = m, widget)
       when is_binary(answer) do
    case answered[ask] do
      %{kind: "ask"} = a ->
        pairs = Enum.zip(JSON.decode!(a.text), JSON.decode!(answer))
        answered = %{by: m.answered_by || m.from_agent, at: m.created_at}
        Widget.answer(widget, a.id, pairs, answered)

      _ ->
        widget
    end
  end

  defp answered(_answered, _m, widget), do: widget

  # Whose the row is: a reply's or a report's agent; for the framework's notice in a reply's
  # or a report's place, the agent whose row it answers, found by `row_of`, by uuid.
  defp sender_of(row_of, %{kind: kind} = m) when kind in ["reply", "notice"] do
    case m.reply_to && row_of.(m.reply_to) do
      %{kind: "brief", to_agent: to} ->
        {if(kind == "reply", do: m.from_agent, else: to), "report"}

      %{to_agent: to} when kind == "notice" ->
        {to, "notice"}

      _ ->
        {m.from_agent, kind}
    end
  end

  defp sender_of(_row_of, %{kind: kind} = m) when kind in [nil, "msg"],
    do: {m.from_agent, "message"}

  defp sender_of(_row_of, m), do: {m.from_agent, m.kind}

  # The agent row a `now` row may go into: a running interactive session's, or a headless one's.
  # A headless session's turn is not read here: the hook's post is the evidence. Claude Code
  # posts a PostToolUse only inside a turn, and the turn waits on the held hook, so it runs
  # while the take does. The session the hook names must still be the agent row's.
  defp now_target({:waiter, srow}),
    do: if(Agents.running?(srow) and is_integer(srow.pid), do: {:waiter, srow})

  defp now_target({:stream, srow, _fold}), do: {:stream, srow}
  defp now_target(_target), do: nil

  defp tool_context_settled(:delivered),
    do: [status: "delivered", attempt: nil, delivered_at: now()]

  defp tool_context_settled(:unknown), do: [status: "unknown", attempt: :plug_gone]

  # Due again for its next turn, as it was before the take: nothing of it went in.
  defp tool_context_settled(:put_back),
    do: [status: "queued", via: nil, at: nil, sent_at: nil, attempt: :put_back]

  # The `now` rows to take, each with its text as a waiter's, in order while they fit in `room`
  # with a blank line between: the first that does not fit, whose frame is refused, or that a
  # hand-on holds, stops the take, so none goes before a row stored earlier. A quiet row is taken
  # too (F-591): a tool call starts no turn, and a delegate that only takes turns of its own
  # would else never get it.
  defp now_rows(s, rows, handing, room) do
    rows
    |> Enum.filter(&(&1.status == "queued" and &1.mode == "now"))
    |> Enum.reduce_while({[], -2}, fn m, {taken, used} ->
      with false <- MapSet.member?(handing, m.id),
           {:ok, framed} <- framed(s, m),
           text = Transport.Waiter.text(framed, m.uuid),
           used = used + 2 + String.length(text),
           true <- used <= room do
        {:cont, {[{m, text} | taken], used}}
      else
        _ -> {:halt, {taken, used}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # A transport's mark with the framed text, or none: a frame refused is the row's attempt.
  defp with_framed(s, m, mark) do
    case framed(s, m) do
      {:ok, text} ->
        {text, rides} = with_rides(s, m, text)
        ride(s, m, rides)
        mark.(s, text)

      {:refused, why} ->
        if m.attempt != Store.text(why), do: write(s, m, attempt: why)
        s
    end
  end

  # The launch's prompt: the row's text, or for one longer than the host's argument carries,
  # a short line naming the file its text is in, as a typed row's pointer (F-155).
  defp launch_text(s, to, m) do
    with {:ok, framed} <- framed(s, m),
         {framed, rides} = with_rides(s, m, framed),
         text = Transport.Launch.text(framed, m.uuid),
         {:ok, max} <- ClaudeCLI.prompt_max(s.os) do
      if byte_size(text) <= max,
        do: {:ok, text, rides},
        else:
          with(
            {:ok, line} <- pointed(s, to, m, framed, rides),
            do: {:ok, Transport.Launch.pointer(line, m.uuid), rides}
          )
    end
  end

  # The pick (F-488, `Delivery.tla`'s `First`): an addressee's first waking row due, or nil. A
  # quiet row is never handed on by itself, so a quiet row alone waits, and news until its bound.
  defp carrier(rows), do: Enum.find(rows, &(&1.status == "queued" and not rides?(&1)))

  # A row that never goes in by itself.
  defp quiet?(m), do: m.wake == 0

  # A row that does not go in by itself now: a quiet one, or news before its bound (F-1033).
  defp rides?(m), do: m.wake in [0, 2]

  # News before its bound, not yet on its way in.
  defp news?(m), do: m.status == "queued" and m.wake == 2

  # Whether an open row holds its addressee's stop, end and seat (`open_to/3`).
  defp holds?(m), do: not (m.status == "queued" and quiet?(m))

  # The rows a mark of `m` carries (`Delivery.tla`'s `Rides`, F-488, F-638): every other row due
  # to its addressee, each framed with its own delivery mark, so N rows due cost the agent one
  # turn, not N. Before F-638 only quiet rows rode, and four notices to an idle main went in one
  # turn each, the last minutes after the first. The text keeps the pick's order with `m`'s own
  # text in its place; `m`'s mark comes last, where its transport puts it, and each row is found
  # by its own mark. While a brief or a word to go on is due, or is `m`, only the quiet rows
  # ahead of `m` ride: that turn's answer is the report. A ride whose frame is refused is left
  # due; a mark of another row may carry it. With `room`, the first rides that fit in that many
  # bytes with `text` go, and the others stay due. Only a row that `fits?` holds of rides.
  defp with_rides(s, m, text, room \\ nil, fits? \\ fn _row -> true end) do
    due = for r <- Table.open_rows(s.db), r.to_agent == m.to_agent, r.status == "queued", do: r
    report? = Enum.any?([m | due], &(&1.kind in ["brief", "resume"]))

    rides =
      for r <- due,
          r.id != m.id and fits?.(r),
          (rides?(r) and ahead?(r, m)) or not report?,
          {:ok, framed} <- [framed(s, r)],
          do: {r, Transport.Waiter.text(framed, r.uuid)}

    rides = if room, do: fitting(rides, room - byte_size(text)), else: rides
    {ahead, behind} = Enum.split_with(rides, fn {r, _} -> ahead?(r, m) end)
    text = Enum.map_join(ahead, &(elem(&1, 1) <> "\n\n")) <> text
    {text <> Enum.map_join(behind, &("\n\n" <> elem(&1, 1))), Enum.map(rides, &elem(&1, 0))}
  end

  defp fitting(rides, room) do
    rides
    |> Enum.scan({nil, 0}, fn {_, text} = r, {_, used} -> {r, used + 2 + byte_size(text)} end)
    |> Enum.take_while(fn {_, used} -> used <= room end)
    |> Enum.map(&elem(&1, 0))
  end

  # The order `Table.open_rows/1` picks in: a row made due again first, then the oldest.
  defp ahead?(r, m), do: {-r.again, r.id} < {-m.again, m.id}

  # Each ride is marked with its carrier, in the carrier's step: `at` names the carrier's id.
  defp ride(s, m, rides) do
    for r <- rides, do: write(s, r, status: "sending", via: "ride", at: m.id, attempt: nil)
    :ok
  end

  # A row riding a carrier settles as it did, read from the table alone (F-488,
  # `Delivery.tla`'s `RideSettles`): delivered with it, unknown with it at a forced end, and
  # else (due again, ended at a start that never ran, given up on) due again in its place, so it
  # rides the next carrier. It is never dropped.
  defp settle_rides(s) do
    for %{status: "sending", via: "ride"} = r <- Table.open_rows(s.db) do
      case Table.get(s.db, r.at) do
        %{status: "sending"} -> :ok
        %{status: "delivered"} -> settled(s, r, :delivered)
        %{status: "unknown", attempt: why} -> write(s, r, status: "unknown", attempt: why)
        %{again: again} -> ride_again(s, r, again)
        nil -> again(s, r, :carrier)
      end
    end

    s
  end

  # Due again in its place against its carrier (F-638, `Delivery.tla`'s RideSettles;
  # `Break_Delivery_RideJumps`): first only if it or its carrier was, so a row that rode behind
  # a carrier whose mark was refused never goes in ahead of it.
  defp ride_again(s, r, again) do
    again = max(r.again || 0, again || 0)

    write(s, r,
      status: "queued",
      via: nil,
      at: nil,
      again: again,
      attempt: :carrier,
      sent_at: nil
    )
  end

  # The row's whole text in the agent's due directory, written whole and renamed into place.
  defp due_file(%{home: nil}, _name, _m, _text), do: {:refused, {:too_long, :no_home}}

  defp due_file(s, name, m, text), do: Due.write(s.home, name, "#{m.id}", text)

  defp type_line(s, m, _srow, {:refused, why}) do
    write(s, m, attempt: why)
    refused(s, m)
    s
  end

  # The hand-on reads the transcript's offset before the keys, as `hand/4`'s does.
  defp type_line(s, m, srow, {:ok, text, rides}) do
    ride(s, m, rides)
    mark = [status: "sending", via: "typed", session_id: srow.session_id, at: srow.pid]
    write(s, m, mark ++ [from_byte: nil, sent_at: now() + @inlet])
    reads = Map.take(s, [:agents, :typed, :waiter, :marked])
    turn = fn -> turn_now(reads, srow.name, srow.pid) end
    inlet = s.typed.inlet

    hand_on(
      s,
      m,
      fn ->
        from = offset(reads, srow)
        opts = [release: srow.release, turn: turn, buffer: "caf-#{m.uuid}", timeout: @inlet]
        opts = [logged_out: fn -> pickup(reads, srow.name) end] ++ opts
        {from, Inlet.type(inlet, srow.name, text, opts)}
      end,
      &sent/3
    )
  end

  # The turn of `name`'s process `pid` read now: its row, its session file and its waiter. A
  # pass's look or `now` row hands the waiter answer it read, `{:ok, false}`, in `held`.
  defp turn_now(s, name, pid, held \\ nil) do
    with %{} = row <- s.agents |> Agents.get(name) |> Agents.unheld(div(now(), 1000)),
         {:ok, files} <- files(s, row),
         {:ok, held} <- held || waiter?(s, row) do
      Transport.Typed.turn(Turn.interactive(row, files, held, now()), row.pid == pid)
    else
      nil -> {:refused, :no_row}
      {_, why} -> {:refused, why}
    end
  end

  # A pass's turn reads take its one read of the account's rows (F-835); any other, a
  # hand-on's, reads the registry now.
  defp files(%{registry_rows: rows} = s, row) do
    case Map.fetch(rows, row.account) do
      {:ok, files} -> files
      :error -> files(Map.delete(s, :registry_rows), row)
    end
  end

  defp files(s, row) do
    with {:ok, _} <- Registry.read(s.typed.registry, timeout: @step),
         do: rows_of(Registry.rows(s.typed.registry, row.account, timeout: @step))
  end

  # A reload into an idle session whose waiter holds its turn (F-241, `Reload.tla`'s `Asks`), in
  # this process's step, so no row is handed to that waiter meanwhile: a row open to the session
  # goes first by it, and the reload is refused; else the hold ends with a pass. `:as_is` for
  # any other turn, which the Inlet reads again in its step.
  defp pass(s, name, row) do
    with {:refused, :waiter} <- turn_now(s, name, row.pid),
         false <- Enum.any?(Table.open_rows(s.db), &(&1.to_agent == name)) do
      case Intake.pass_waiter(s.waiter.intake, row.account, row.session_id, timeout: @step) do
        {:ok, :passed} -> :passed
        # Its hold ended in between, by its deadline or a cut: nothing left to pass.
        {:refused, :no_waiter} -> :passed
        {:refused, :in_flight} -> {:refused, :message_due}
        other -> other
      end
    else
      true -> {:refused, :message_due}
      _ -> :as_is
    end
  end

  # The reload's write, `type`. With no pass, the Inlet's answer; but a waiter it read, whose
  # turn ended since this process read it, is looked at for a pass by `back`, once
  # (`InletRefuses`, `SecondPass`): a loop would follow the session's turns.
  defp reload(:as_is, type, back, deadline) do
    with {:refused, {:turn, :waiter}} = refused <- type.() do
      case if(now() < deadline, do: back.(), else: refused) do
        :passed -> reload(:passed, type, back, deadline)
        :as_is -> type.()
        answer -> answer
      end
    end
  end

  # After a pass, until `deadline`, a refusal of the turn or of the screen is read again
  # (`ReloadKeys`): the passed waiter's hold is ending. Past it, unknown with nothing typed
  # (`ReloadBound`).
  defp reload(:passed, type, back, deadline) do
    case type.() do
      {:refused, {kind, _}} = refused when kind in [:turn, :screen] ->
        if now() >= deadline do
          {:unknown, {:held, elem(refused, 1)}}
        else
          receive do
          after
            @look -> reload(:passed, type, back, deadline)
          end
        end

      answer ->
        answer
    end
  end

  # The switch (F-356, `Reload.tla`'s `SwitchAsks` to `ReadBound`), in its own task: the value
  # in force answers at once; else it waits, types and reads back.
  defp switching(mailbox, reads, row, change, bounds) do
    case line_now(reads, row) do
      {:ok, nil} ->
        {:refused, :no_status_line}

      {:ok, line} ->
        if now() - line.line_at <= bounds.fresh and names?(line, change),
          do: confirmed(reads, row, change, line),
          else: switch_wait(mailbox, reads, row, change, bounds, now() + bounds.wait)

      other ->
        unread(other)
    end
  end

  # A read of the reading that failed before the keys: nothing was typed.
  defp unread({:unknown, reason}), do: {:refused, {:registry, reason}}
  defp unread(other), do: other

  # Waits for an idle turn with no row open and no waiter, in `Mailbox`'s step (`SwitchPass`),
  # then types in the Inlet's (`SwitchKeys`, `SwitchEnter`). Past `deadline` with nothing typed
  # it is refused with what it waited for (`SwitchBusy`).
  defp switch_wait(mailbox, reads, row, change, bounds, deadline) do
    again = fn why ->
      if now() >= deadline do
        {:refused, why}
      else
        receive do
        after
          @switch_look -> switch_wait(mailbox, reads, row, change, bounds, deadline)
        end
      end
    end

    case pass_call(mailbox, row) do
      {:wait, why} ->
        again.(why)

      {:typable, release} ->
        with {:ok, line} when line != nil <- line_now(reads, row) do
          case switch_keys(reads, %{row | release: release}, change) do
            {:ok, how} when how in [:sent, :pressed] ->
              read_back(reads, row, change, line.line_digest, now() + bounds.read_back)

            {:refused, {kind, _}} when kind in [:turn, :screen] ->
              again.(:busy)

            other ->
              other
          end
        else
          {:ok, nil} -> {:refused, :no_status_line}
          other -> unread(other)
        end

      other ->
        other
    end
  end

  # A pass whose call did not answer in its step is waited on again: nothing was typed, and a
  # waiter it may have passed holds nothing the switch needs.
  defp pass_call(mailbox, row) do
    GenServer.call(mailbox, {:switch_pass, row.name, row.pid}, @step)
  catch
    :exit, _ -> {:wait, :busy}
  end

  defp switch_keys(reads, row, change) do
    text = switch_text(change)
    turn = fn -> turn_now(reads, row.name, row.pid) end
    opts = [release: row.release, turn: turn, timeout: @switch_inlet]
    Inlet.command(reads.typed.inlet, row.name, text, opts)
  end

  defp switch_text({:model, model}), do: "/model " <> model
  defp switch_text({:effort, level}), do: "/effort " <> level

  # The pass's step: a row open to the agent goes first, a turn under way ends first, and a
  # waiter that holds the ended turn is passed (Reload.tla's `SwitchPass`).
  defp switch_pass(s, name, pid) do
    if Enum.any?(Table.open_rows(s.db), &(&1.to_agent == name)) do
      {:wait, :busy}
    else
      case turn_now(s, name, pid) do
        turn when turn in [:ok, {:refused, :waiter}] -> typable_pass(s, name, turn)
        {:refused, why} when why in [:no_row, :other_process] -> {:refused, :ended}
        {:refused, _turn} -> {:wait, :busy}
      end
    end
  end

  # No waiter is passed for a release that can't be typed into (`PassedHasWayIn`). It is read
  # here, not with the switch's checks: a start whose read of it failed gets it later.
  defp typable_pass(s, name, turn) do
    row = Agents.get(s.agents, name)

    case Inlet.typable(row.release) do
      :ok when turn == :ok -> {:typable, row.release}
      :ok -> waiter_pass(s, row)
      {:refused, :no_release} -> {:wait, :no_release}
      refused -> refused
    end
  end

  defp waiter_pass(s, row) do
    case Intake.pass_waiter(s.waiter.intake, row.account, row.session_id, timeout: @step) do
      {:ok, :passed} -> {:typable, row.release}
      {:refused, :no_waiter} -> {:typable, row.release}
      # A text is in flight to it: that row goes first.
      {:refused, :in_flight} -> {:wait, :busy}
      other -> other
    end
  end

  # The read-back (`Confirm`): a reading other than the one read before the keys, so a draw
  # made since the Enter, that names the new value. Past `deadline`, unknown (`ReadBound`).
  defp read_back(reads, row, change, before, deadline) do
    case line_now(reads, row) do
      {:ok, %{line_digest: digest} = line} when digest != before ->
        if names?(line, change),
          do: confirmed(reads, row, change, line),
          else: later(reads, row, change, before, deadline)

      {:ok, _same} ->
        later(reads, row, change, before, deadline)

      {:unknown, _} ->
        later(reads, row, change, before, deadline)

      other ->
        other
    end
  end

  # Past the read-back's bound, the screen is looked at once: a "Switch model?" dialog still up
  # is named with its model (F-796), so it does not read as a plain missing read-back.
  defp unread_back(reads, row) do
    case Inlet.switch_shown(reads.typed.inlet, row.name, row.release, timeout: @step) do
      {:shown, name} -> {:unknown, {:model_switch_shown, name}}
      :none -> {:unknown, :no_read_back}
    end
  end

  defp later(reads, row, change, before, deadline) do
    if now() >= deadline do
      unread_back(reads, row)
    else
      receive do
      after
        @look -> read_back(reads, row, change, before, deadline)
      end
    end
  end

  # The row's write, by its one writer: the answer is the value now on the row. A model keeps
  # the reading's `model.id` beside the operator's word (F-357), the id that confirmed it.
  defp confirmed(reads, row, {field, value} = change, line) do
    written = if field == :model, do: {:model, value, line.line_model}, else: change

    case Sessions.switched(reads.sessions, row.name, row.pid, written, timeout: @step) do
      {:ok, _row} -> {:ok, %{field => value}}
      {:refused, why} when why in [:no_session, :replaced] -> {:refused, :ended}
      {:refused, {:not_running, _}} -> {:refused, :ended}
      other -> other
    end
  end

  # The session's newest status line reading, the Registry's row of its process read now: nil
  # when it drew none.
  defp line_now(reads, row) do
    with {:ok, files} <- files(reads, row) do
      file = Enum.find(files, &(&1.session_id == row.session_id and &1.pid == row.pid))
      {:ok, if(file && file.line_digest, do: file)}
    end
  end

  # Whether a reading names the value: the level as drawn; the model's word as its `model.id`
  # or a run of its dash-separated parts (`opus` in `claude-opus-4-5`).
  defp names?(%{line_effort: effort}, {:effort, level}), do: effort == level

  defp names?(%{line_model: id}, {:model, model}) when is_binary(id),
    do: id == model or String.contains?("-" <> id <> "-", "-" <> model <> "-")

  defp names?(_line, _change), do: false

  defp bound(s, sent_at),
    do: Process.send_after(self(), :bound, max(sent_at + s.waiter.bound - now(), 0) + 1)

  # A text the Inlet, or the pointer's file, refused starts its row's wait bound.
  # Its wake line goes at once, not at the next cue.
  defp refused(s, m) do
    m = Table.get(s.db, m.id)

    if Transport.Typed.stuck?(m.attempt) do
      wait_timer(s, m)
      send(self(), :bound)
    end
  end

  # A refused row's wait bound runs from its wake line's mark, or with none yet from the
  # refusal, its last write (`updated_at`): nothing else writes the row while it waits, and a
  # restart reads the same time.
  defp waited?(s, m), do: now() >= waits_from(m) + s.typed.wait_bound

  defp waits_from(m), do: m.woke_at || m.updated_at

  defp wait_timer(%{typed: nil}, _m), do: :ok

  defp wait_timer(s, m),
    do: Process.send_after(self(), :bound, max(waits_from(m) + s.typed.wait_bound - now(), 0) + 1)

  defp now, do: System.os_time(:millisecond)

  # The waiter's evidence for row `m`: its lines in the transcript of its session, read now
  # from the offset its mark kept, and whether the process it was handed to is gone. The time
  # is taken before the read: a take bound passed by then means its line, had it come, was read.
  defp seen(s, m) do
    srow = Agents.get(s.agents, m.to_agent)
    gone = srow == nil or srow.pid != m.at or Agents.free?(srow)
    now = now()
    {seen, missed, text} = seen_part(lines(s, srow, %{m | from_byte: place(s, srow, m)}))
    %{seen: seen, gone: gone, now: now, bound: s.waiter.bound, missed: missed, text: text}
  end

  # A launch row's evidence: its own user line (`Transport.Launch.seen/2`), and whether the
  # start's process is gone: before the start's answer the row names no process, and the start
  # is gone once its agent row holds none. Until the start's answer (a restart cut it, or it was
  # unknown) its session is the agent row's now, which the start rewrites: the mark's names the
  # session before it, the one its offset is of, and another session is read from its first
  # byte (F-282).
  defp launch_seen(s, m) do
    srow = Agents.get(s.agents, m.to_agent)
    gone = srow == nil or Agents.free?(srow) or (m.at != nil and srow.pid != m.at)
    sid = if m.at == nil and srow != nil, do: srow.session_id || m.session_id, else: m.session_id
    # The mark's place holds only in the same file, by the same process, never rewritten (F-835).
    from =
      if sid == m.session_id and not gone,
        do: kept_place(s, srow.account, sid, m.from_byte),
        else: 0

    m = %{m | session_id: sid, from_byte: from}

    seen =
      if is_binary(m.session_id),
        do: lines(s, srow, m, &Transport.Launch.seen/2),
        else: :none

    {seen, missed, text} = seen_part(seen)
    %{seen: seen, gone: gone, missed: missed, text: text}
  end

  # The row's lines, or `{:unread, miss}` naming the call that did not answer (F-767), with what
  # its transcript read cost. The row's own session file is read in the pass's task, never in
  # the reader's process, so a busy reader costs the pass nothing.
  defp lines(s, srow, m, seen \\ &Transport.Waiter.seen/2) do
    with %{} <- srow,
         {:ok, path} <- transcript(s, %{srow | session_id: m.session_id || srow.session_id}) do
      case file_text(s, path, m) do
        {{:ok, %{bytes: bytes}}, text} -> {seen.(bytes, m.uuid), text}
        {{:refused, :no_file}, text} -> {:none, text}
        {answer, text} -> {{:unread, {"Transcripts.file_text", failed(answer)}}, text}
      end
    else
      {:refused, :no_file} -> :none
      _ -> :unread
    end
  end

  # One row's transcript read, within its own 5 s. The rows read in parallel (F-835), so no
  # pass total cuts one short of it.
  defp file_text(s, path, m) do
    {ms, answer} =
      timed(fn ->
        Transcripts.file_text(s.waiter.transcripts, path, m.from_byte || 0, timeout: @step)
      end)

    {answer, %{ms: ms}}
  end

  # F-835: where a row's transcript read starts. Its mark's place was read before the mark from
  # the reader's offset, so the row's line lies past it while it is the same file, only appended
  # to: the row's process is the agent's now (a move or a resume names another account's or
  # session's file) and the reader has found no rewrite of that file. Else the first byte, which
  # reads more, never less.
  defp place(r, srow, m) do
    if srow != nil and srow.pid == m.at,
      do: kept_place(r, srow.account, m.session_id || srow.session_id, m.from_byte),
      else: 0
  end

  defp kept_place(%{waiter: %{transcripts: t}}, account, sid, from)
       when is_integer(from) and from > 0 do
    case Transcripts.reached(t, account, sid) do
      {:ok, %{rewrites: 0}} -> from
      _ -> 0
    end
  end

  defp kept_place(_r, _account, _sid, _from), do: 0

  defp failed({:unknown, why}), do: why
  defp failed(answer), do: answer

  # How much of the session's transcript the reader has folded, from its table (F-835): no file
  # read and no wait behind the reader's own reads, which before F-835 ran out of their 5 s on a
  # busy reader and gave 0. A row's lines come after its mark, so after this place. A session
  # the reader never read, or an answer refused, is read from the first byte, as before.
  defp offset(%{waiter: %{transcripts: t}}, srow) do
    case Transcripts.offset(t, srow.account, srow.session_id) do
      {:ok, offset} -> offset
      _ -> 0
    end
  end

  defp offset(_s, _srow), do: 0

  # A resume's launch (F-289): its session's offset as the reader holds it, from its table
  # (`Transcripts.offset/4`, no file read, and not behind the reader's reads: F-405), read in a
  # task before the caller's start, which may begin once it answers. No offset within
  # `@offset` (a session never read) is the file's first byte: the settle reads more, never
  # less. A settle
  # reads from the first byte until the offset is written back here, a write the start's own
  # answer may come before: it goes only on the row as marked, of the session it was read for.
  defp launch_offset(s, m, srow, caller, reply) do
    transcripts = s.waiter.transcripts

    read = fn ->
      case Transcripts.offset(transcripts, srow.account, srow.session_id, timeout: @offset) do
        {:ok, offset} -> offset
        _ -> 0
      end
    end

    hand_on(
      s,
      m,
      fn ->
        from = guarded(read)
        GenServer.reply(caller, reply)
        from
      end,
      fn s, m, from ->
        with true <- is_integer(from),
             %{via: "launch", from_byte: nil, session_id: sid} = row when sid == srow.session_id <-
               Table.get(s.db, m.id),
             do: write(s, row, from_byte: from)
      end
    )
  end

  # By the rule every part names a row's transcript with, the reader's live pass among them
  # (F-819), so the two never name two files for one session.
  defp transcript(s, srow), do: Agents.transcript(s.waiter.accounts, srow)

  # Into an ended turn of the current process only, never to a session whose row is stopping:
  # `Sessions`' turn function for a headless session.
  defp ready?(srow, fold), do: Turn.headless(srow, fold) == :ended

  # The call transport's take: each waiting call whose row is due, first among its addressee's
  # rows from its sender, with none to it in flight, takes it now, before its deadline.
  # Each take is a step: a busy store leaves its wait parked, with its timer (F-469). An answer
  # that another row carries is taken as that row, or the call would wait to its deadline (F-950).
  defp take_waiting(s) do
    s.waits
    |> then(
      &steps(s, &1, fn {key, w}, s ->
        answer = Table.answer(s.db, key)
        m = holder(s, answer, 16)

        cond do
          m == nil or m.to_agent != w.to ->
            s

          m.status == "queued" ->
            if first?(s, m), do: take(s, key, w, m, answer.kind), else: s

          m.id != answer.id and m.status == "delivered" ->
            GenServer.reply(w.from, {:refused, not_taken(answer, m)})
            waits_ended(s, [key])

          true ->
            s
        end
      end)
    )
    |> elem(1)
  end

  defp first?(s, m) do
    rows = for %{to_agent: to} = r <- Table.open_rows(s.db), to == m.to_agent, do: r

    # A call carries no quiet row, so it takes none while one is due ahead (F-488). News holds
    # none: it is a waking row that is not due yet (F-1033).
    not Enum.any?(rows, &in_flight?/1) and
      not Enum.any?(rows, fn r ->
        r.id != m.id and r.status == "queued" and r.from_agent == m.from_agent and
          (r.again > m.again or (r.again == m.again and r.id < m.id))
      end) and
      not Enum.any?(rows, &(&1.status == "queued" and quiet?(&1) and ahead?(&1, m)))
  end

  # Why a call does not take `answer`, whose word row `m` holds.
  defp not_taken(%{id: id}, %{id: id} = m), do: {:status, m.status}
  defp not_taken(_answer, m), do: {:carried, Map.take(m, [:id, :uuid, :status])}

  defp take(s, key, w, m, kind) do
    if System.monotonic_time(:millisecond) < w.deadline do
      {row, s} = call_takes(s, m, kind, elem(w.from, 0))
      GenServer.reply(w.from, {:ok, row})
      drop_wait(s, key)
    else
      GenServer.reply(w.from, {:unknown, :timeout})
      drop_wait(s, key)
    end
  end

  # The mark of a row that call `pid` answers with. Its end before `told/3` makes the row due again.
  defp call_takes(s, m, kind, pid) do
    write(s, m, status: "sending", via: "call", at: nil, attempt: nil)
    s = put_in(s.calls[m.id], Process.monitor(pid))
    {%{id: m.id, from: m.from_agent, kind: kind, text: m.text}, s}
  end

  # A wait that ends with no row writes nothing, so no write cues the drain that waits on it
  # (F-798): the cue is sent here, with no row's id.
  defp waits_ended(s, []), do: s

  defp waits_ended(s, keys) do
    s = Enum.reduce(keys, s, &drop_wait(&2, &1))
    s.notify.(%{topic: "mailbox", ids: []})
    s
  end

  defp drop_wait(s, key) do
    {w, waits} = Map.pop!(s.waits, key)
    Process.cancel_timer(w.timer)
    Process.demonitor(w.seen, [:flush])
    %{s | waits: waits}
  end

  defp unwatch(s, id) do
    {ref, calls} = Map.pop(s.calls, id)
    if ref, do: Process.demonitor(ref, [:flush])
    %{s | calls: calls}
  end

  # Every settle's write. What it means for the rows that `m` carried is in the same transaction
  # (F-965, `Carried.tla`). Answers the ids of those it changed.
  defp write(s, m, fields) do
    changed =
      case {m.status, fields[:status]} do
        {_, bad} when bad in ["undelivered", "ended", "withdrawn"] ->
          write(s, m, fields, &Table.free/2)

        {"undelivered", "delivered"} ->
          write(s, m, fields, &Table.retake/2)

        _ ->
          with :ok <- Table.update(s.db, m.id, fields), do: []
      end

    for id <- [m.id | changed], do: announce(s, id)
    changed
  end

  defp write(s, m, fields, carried) do
    Store.transaction(s.db, fn ->
      Table.update(s.db, m.id, fields)
      carried.(s.db, m.id)
    end)
  end

  defp announce(s, id), do: s.notify.(%{topic: "mailbox", ids: [id]})

  # A message's key in `reply_to`: one row per sender, recipient and key (F-305). Each name is
  # led by its byte length, so no two triples spell one string, and `msg:` keeps it apart from
  # a notice's `key:` and from a uuid.
  defp message_key(from, to, key),
    do: "msg:#{byte_size(from)}:#{from}#{byte_size(to)}:#{to}#{key}"

  @doc """
  The key a row was stored under, read from its `reply_to` (F-364): the `key:` given to
  `message/5` or `notify/4`, or nil for a row stored under none, whose `reply_to` is nil or the
  uuid of the row it answers. It reads the two forms this module writes and nothing else.

      iex> CodingAgentFramework.Mailbox.key("msg:8:operator8:app-mainsend-1")
      "send-1"
      iex> CodingAgentFramework.Mailbox.key("key:job:mcp-a-7")
      "job:mcp-a-7"
      iex> CodingAgentFramework.Mailbox.key(nil)
      nil
  """
  @spec key(String.t() | nil) :: String.t() | nil
  def key("key:" <> key), do: key

  def key("msg:" <> rest) do
    with {_from, rest} <- named(rest), {_to, key} <- named(rest), do: key
  end

  def key(_reply_to), do: nil

  # One length-led name of `message_key/3`, and what follows it.
  defp named(bytes) do
    with {n, ":" <> rest} when n >= 0 and byte_size(rest) >= n <- Integer.parse(bytes),
         do: {binary_part(rest, 0, n), binary_part(rest, n, byte_size(rest) - n)},
         else: (_ -> nil)
  end
end
