--------------------------------- MODULE Login --------------------------------
(***************************************************************************)
(* An account's login driven from the panel (F-482): `claude auth login`  *)
(* in a short-lived tmux window, its screen read and a code sent to it by *)
(* the operator, until a check of `claude auth status` reads the account  *)
(* logged in.                                                             *)
(*                                                                         *)
(* Logins: a start is refused while the account has a login running or   *)
(* reads logged in. It opens the login's own window; tmux's answer may be *)
(* lost, and then the login runs with no known pane until a read finds   *)
(* the window by its session's tag, or finds none. A send goes only to a  *)
(* running login whose pane is known. The login program shows its URL,   *)
(* reads one code, and exits, logged in only by a good code; it may also *)
(* exit with no code sent, or its window may end under it. Logins, at its *)
(* next read of an exited program or a window gone, runs the status      *)
(* check: `done` when it reads logged in, else `failed`, an answer that   *)
(* could not tell among them. A login that runs past its bound E is      *)
(* ended `failed` (expired). An ended login's window is killed by its     *)
(* pane id, and stays on the kill list until tmux answers the kill: a     *)
(* lost answer is tried again.                                            *)
(*                                                                         *)
(* A login lost on a session's screen (F-563): a session on the account  *)
(* ends a turn on "Login expired" or "Not logged in", whether `claude    *)
(* auth status` still reads it logged in (a refused refresh, a plan on   *)
(* hold) or not (the credentials gone). Sessions' look at the screen     *)
(* records it on the agent row once and marks the account `lost`, which  *)
(* opens the account's `login` prompt once. The mark stays until a       *)
(* login from the panel ends `done` or a person's `check` reads the      *)
(* account logged in; no check before a start runs while it stays, and   *)
(* a login from the panel starts though the status reads logged in.      *)
(* Nothing is typed into a session whose screen reads logged out: that   *)
(* reading is no ended turn, so the Inlet refuses a delivery and the     *)
(* limit healer's go-on alike. A person's own `/login` in the session    *)
(* draws over the line.                                                   *)
(*                                                                         *)
(* The pickup (F-582): the Inlet's guard is the account's mark, not the   *)
(* line alone. Nothing goes in while the mark is set, or before a look   *)
(* read the line. Once a check cleared the mark after the look read it,  *)
(* a delivery held for the session may go into the logged-out screen:   *)
(* its own request takes up the login on disk (F-571's new-1), so its    *)
(* turn runs on the login the server now takes, or ends on the line      *)
(* again. A look that reads that turn, or any screen but the line,       *)
(* clears the row's record. A session on another account is held by     *)
(* that account's mark, which stays set here.                           *)
(*                                                                         *)
(* The pass (F-881): `Mailbox` hands a held row in only in a pass, and    *)
(* the cleared mark is cued once (`cue`). A pass whose read of the mark   *)
(* did not answer (`UnreadMark`: `Logins` slow or gone) hands nothing in, *)
(* and arms the timer that makes the pass again (`PassAgain`). The mark   *)
(* answers again and again, so the row goes in (`PickupGoes`).            *)
(*                                                                         *)
(* A headless delegate on the account (F-570, `Headless`): its `Stream`   *)
(* result reads the same lines, so `Lose` and `Read` are the same steps,  *)
(* `Delegates`' read of the fold in place of the look at a screen. What   *)
(* differs: the read also ends the delegate's turn failed, never as its   *)
(* report; nothing draws over the line, as no person types into it; and  *)
(* `Sessions.Turn` reads the fold logged out, not ended, so `Mailbox`     *)
(* types nothing into it either. The delegate's brief turn is the one    *)
(* that loses the login. Its way back (F-582) is its parent's explicit    *)
(* resume, once, after the mark cleared and a check reads the account    *)
(* logged in. A resume is a new start, so it starts with no record of    *)
(* the line. caf does not resume it by itself.                            *)
(*                                                                         *)
(* The loss as a hook event (F-857): a turn an API error ended posts a    *)
(* `StopFailure` with `error: "authentication_failed"`, and a turn that   *)
(* ended well posts a `Stop`. Intake stores each as a row of the account *)
(* whose settings posted it, so the row names the session's account at  *)
(* the event, though the session moves after. A row's place in Intake's  *)
(* rows is its time here: the stale rule and the clear both go by it.    *)
(* Session 1 is the one whose screen is read; session 2 has no screen,   *)
(* may fail too, may move to account B, and may end a turn on a token    *)
(* still good in its memory before its own request fails. `Pane` says   *)
(* whether the look reads the logged-out line at all; the incident is   *)
(* `Pane = FALSE`, the event the only source.                            *)
(*                                                                         *)
(* The reader (`LoginEvents`) reads the rows past its stored place, in   *)
(* order. A failure written at or before the last login (`loginAt`) is  *)
(* stale and passed. Any other failure marks the account through         *)
(* `Logins.lost/4`, which keeps the first mark, so the prompt opens once, *)
(* and records the session as failed with its row's place. The place    *)
(* moves only once the mark answered: a busy store answers `unknown` and *)
(* the row is read again later; a restart after the mark but before the  *)
(* place was stored reads it again too, which marks nothing new. A Stop  *)
(* clears the mark only when its session failed while the mark stood and *)
(* the Stop is after that failure: its own request was refused, so a    *)
(* good answer proves a new login. The clear sets `loginAt` to the       *)
(* Stop's place. A person's `/login` in the pane draws its success line  *)
(* ("in"); a look at it, on a session that failed, runs `recheck/3` once *)
(* for that line, since the mark holds the mailbox and no turn may come. *)
(* A login from the panel and a `recheck/3` set `loginAt` as well.       *)
(*                                                                         *)
(* Models `CodingAgentFramework.Logins` (`login_start/3`, `send/4`,       *)
(* `lost/3`, its read of each running login, its kill list),             *)
(* `Logins.Window`, `Sessions`' look at a running session's screen, and, *)
(* headless, `Delegates.Turn.next/2`, `Stream.Fold.logged_out/1` and     *)
(* `Sessions.Turn.stream/1`; the pickup: `Inlet.type/4`'s `logged_out:`,  *)
(* `Mailbox`'s hold and its cue on `logins:<host>`; the headless resume: *)
(* `Delegates.fix/5`'s `:resume` of a row failed `{:logged_out, _}`; the *)
(* event: `LoginEvents` (its read of `Intake.Table.events/4` past its    *)
(* place, `Intake.place/5`), `Logins.lost/4`'s failed sessions, its      *)
(* `login_at` and `stopped/4`, and `Sessions`' look at the success line. *)
(*                                                                         *)
(* Left abstract: the screen's text (a read that changed it is a cue, not *)
(* a state); the operator's read of a login (`screen/3`, by its id or by *)
(* its account, F-572), one call that changes nothing and so is no step: *)
(* every state is one it may read, and a start refused while a login     *)
(* runs names that login; the status check's own process (its answer    *)
(* comes back as one step); a restart of Logins, which puts every stored *)
(* window on the kill list, as an end does here; a login made outside   *)
(* the framework; which part types (a delivery and a go-on are one       *)
(* `Type`); a second loss of the login, which repeats the first; which   *)
(* delivery goes in (one held delivery stands for all); a resume on      *)
(* another account, whose login this model does not hold.               *)
(*                                                                         *)
(* Break: "none" is the design. "NoCheck" ends a login whose program      *)
(* exited `done` with no status check; "NoSlot" lets a second login of   *)
(* the account start; "IgnoreKill" ends a login and takes its kill as     *)
(* done whatever tmux answered; "TypeLoggedOut" types a delivery or a    *)
(* go-on into a session whose screen reads logged out; "Reopen" marks    *)
(* the account at every look at that screen, each a new prompt;          *)
(* "ReportLoggedOut" takes a headless turn that ended on the line as the  *)
(* delegate's report; "TypeMarked" lets a held delivery into a logged-   *)
(* out screen the look read while the mark is still set; "OtherAccount"  *)
(* reads this account's mark for a session on another account.           *)
(* "DropUnread" arms no timer after a mark that did not answer, as the    *)
(* code did before F-881: the cue is spent and the row stays.             *)
(* The event's: "StaleEvent" compares the time of the read, not the      *)
(* row's, with the last login; "EventReopen" opens a prompt at each      *)
(* failure read; "DropBusy" moves the place past a row whose mark the   *)
(* busy store did not take; "SkipOnRestart" starts a restarted reader at *)
(* the end of the rows; "ReadAccount" marks the session's account at the *)
(* read, not the row's; "AnyStop" clears the mark at a Stop of any       *)
(* session; "NoPaneCheck" reads nothing of the pane's success line. Each *)
(* has a Break_Login_*.cfg that must fail.                                *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, Sequences

CONSTANTS
    N,      \* the logins started, one after another, on one account
    E,      \* the ticks a login may run
    Lost,     \* whether the login may be lost on a session's screen
    Headless, \* whether that session is a headless delegate, read from its stream
    Events,   \* whether sessions' hook events reach Intake (F-857)
    Pane,     \* whether the look (or the stream's read) reads the logged-out line
    R,        \* the rows Intake may store
    Break     \* "none", "NoCheck", "NoSlot", "IgnoreKill", "TypeLoggedOut", "Reopen",
              \* "ReportLoggedOut", "TypeMarked", "OtherAccount", "StaleEvent",
              \* "EventReopen", "DropBusy", "SkipOnRestart", "ReadAccount", "AnyStop",
              \* "NoPaneCheck", "DropUnread"

ASSUME Break \in {"none", "NoCheck", "NoSlot", "IgnoreKill", "TypeLoggedOut", "Reopen",
                  "ReportLoggedOut", "TypeMarked", "OtherAccount", "StaleEvent",
                  "EventReopen", "DropBusy", "SkipOnRestart", "ReadAccount", "AnyStop",
                  "NoPaneCheck", "DropUnread"}
ASSUME N \in Nat /\ N >= 1 /\ E \in Nat /\ E >= 1 /\ Lost \in BOOLEAN /\ Headless \in BOOLEAN
ASSUME Events \in BOOLEAN /\ Pane \in BOOLEAN /\ R \in Nat

Ids == 1..N
Sessions == {1, 2}
NoFail == [s \in Sessions |-> -1]

VARIABLES
    state,    \* each login: "none", "running", "done", "failed"
    window,   \* each login's window: "none", "open", "gone"
    found,    \* whether Logins knows the window's pane id
    kill,     \* each window's kill: "none", or "pending" until tmux answers it
    prog,     \* each login's program: "none", "url", "read", "exited", "killed"
    code,     \* the code sent to each login: "none", "good", "bad"
    age,      \* ticks each login has run
    loggedIn, \* what `claude auth status` reads of the account
    good,     \* whether the server takes the login on disk
    screen,   \* a session's screen on the account: "ok", "lost" (the line is its last),
              \* "busy" (a turn a pickup or a resume started runs), or "in" (the success
              \* line of a person's `/login` in the pane is its last)
    lostOnce, \* whether the login was lost yet
    seen,     \* the agent row's record that its screen shows the line
    mark,     \* the account's row reads `lost`
    opened,   \* `login` prompts opened since the mark was last cleared
    typed,    \* whether anything was typed into a logged-out screen while marked or unread
    report,   \* a headless delegate's turn: "none", "report" (its report), "failed",
              \* "resumed" (its parent's resume runs)
    resumes,  \* the headless delegate's resumes by its parent
    other,    \* whether anything was typed into a session on another account, still marked
    rows,     \* Intake's rows, in order: [kind: "fail" or "stop", s: session, acct: account]
    place,    \* the reader's stored place: the rows it has taken
    loginAt,  \* the place in the rows of the account's last login
    failedAt, \* each session's failure the mark recorded, by its place; -1 for none
    markB,    \* whether account B was marked, which never loses its login here
    dropped,  \* whether the reader passed a failure it owed a mark
    acct,     \* each session's account now
    failed,   \* whether each session's own request was refused since the loss
    stale,    \* whether a failure written before the last login marked the account
    badClear, \* whether a Stop cleared the mark while the server refuses the login
    rechecked, \* whether the success line now on the screen ran its recheck
    cue       \* the Mailbox's pass for the held row: "none", "due", or "timer" (armed)

login == <<state, window, found, kill, prog, code, age>>
lost == <<screen, lostOnce, seen, mark, opened, typed, report, resumes, other>>
marks == <<loginAt, failedAt>>
evRest == <<rows, place, markB, dropped, acct, failed, stale, badClear, rechecked>>
ev == <<marks, evRest>>
part == <<login, loggedIn, good, lost, ev>>
vars == <<part, cue>>

Running == {i \in Ids : state[i] = "running"}

Init ==
    /\ state = [i \in Ids |-> "none"]
    /\ window = [i \in Ids |-> "none"]
    /\ found = [i \in Ids |-> FALSE]
    /\ kill = [i \in Ids |-> "none"]
    /\ prog = [i \in Ids |-> "none"]
    /\ code = [i \in Ids |-> "none"]
    /\ age = [i \in Ids |-> 0]
    /\ loggedIn = FALSE
    /\ good = FALSE
    /\ screen = "ok"
    /\ lostOnce = FALSE
    /\ seen = FALSE
    /\ mark = FALSE
    /\ opened = 0
    /\ typed = FALSE
    /\ report = "none"
    /\ resumes = 0
    /\ other = FALSE
    /\ rows = <<>>
    /\ place = 0
    /\ loginAt = 0
    /\ failedAt = NoFail
    /\ markB = FALSE
    /\ dropped = FALSE
    /\ acct = [s \in Sessions |-> "A"]
    /\ failed = [s \in Sessions |-> FALSE]
    /\ stale = FALSE
    /\ badClear = FALSE
    /\ rechecked = FALSE
    /\ cue = "due"

\* `login_start`: refused `login_running` or `already_logged_in`, else a window of its own. tmux
\* answers the pane, or its answer is lost and the window may or may not have opened. An account
\* marked `lost` is not checked first: the status may read logged in what the server refuses.
Start(i) ==
    /\ state[i] = "none"
    /\ Break = "NoSlot" \/ Running = {}
    /\ ~loggedIn \/ mark
    /\ state' = [state EXCEPT ![i] = "running"]
    /\ \/ /\ window' = [window EXCEPT ![i] = "open"]
          /\ prog' = [prog EXCEPT ![i] = "url"]
          /\ found' = [found EXCEPT ![i] = TRUE]
       \/ /\ \E w \in {"open", "none"} :
                /\ window' = [window EXCEPT ![i] = w]
                /\ prog' = [prog EXCEPT ![i] = IF w = "open" THEN "url" ELSE "none"]
          /\ UNCHANGED found
    /\ UNCHANGED <<kill, code, age, loggedIn, good, lost, ev>>

\* A read of a login with no known pane finds its window by the session's tag.
Find(i) ==
    /\ state[i] = "running"
    /\ ~found[i]
    /\ window[i] = "open"
    /\ found' = [found EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<state, window, kill, prog, code, age, loggedIn, good, lost, ev>>

\* `send/4`: refused unless the login runs and its pane is known; the program reads the line.
Send(i, c) ==
    /\ state[i] = "running"
    /\ found[i]
    /\ prog[i] = "url"
    /\ code' = [code EXCEPT ![i] = c]
    /\ prog' = [prog EXCEPT ![i] = "read"]
    /\ UNCHANGED <<state, window, found, kill, age, loggedIn, good, lost, ev>>

\* The program exits, with a code it checked or with none; only a good code logs the account in,
\* and writes a login the server takes.
Exit(i) ==
    /\ prog[i] \in {"url", "read"}
    /\ prog' = [prog EXCEPT ![i] = "exited"]
    /\ loggedIn' = (loggedIn \/ code[i] = "good")
    /\ good' = (good \/ code[i] = "good")
    /\ UNCHANGED <<state, window, found, kill, code, age, lost, ev>>

\* The window ends under the login (its read answers `no_pane`), its program with it.
Vanish(i) ==
    /\ window[i] = "open"
    /\ window' = [window EXCEPT ![i] = "gone"]
    /\ prog' = [prog EXCEPT ![i] = IF @ = "exited" THEN "exited" ELSE "killed"]
    /\ UNCHANGED <<state, found, kill, code, age, loggedIn, good, lost, ev>>

\* An end puts the window on the kill list; "IgnoreKill" takes the kill as done whatever tmux
\* answered, so the window may stay.
EndAs(i, s) ==
    /\ state' = [state EXCEPT ![i] = s]
    /\ IF Break = "IgnoreKill"
          THEN /\ \E w \in {window[i], IF window[i] = "open" THEN "gone" ELSE window[i]} :
                    window' = [window EXCEPT ![i] = w]
               /\ UNCHANGED kill
          ELSE /\ kill' = [kill EXCEPT ![i] = "pending"]
               /\ UNCHANGED window

\* A check that read the account logged in clears its `lost` mark, and its prompt leaves. The
\* clear is cued on `logins:<host>`, and `Mailbox` reads its held rows again at that cue. The
\* login's place is now, the rows stored so far (F-857): a failure among them is stale.
Cleared(yes) ==
    IF yes
    THEN /\ mark' = FALSE
         /\ opened' = 0
         /\ loginAt' = Len(rows)
         /\ failedAt' = NoFail
    ELSE UNCHANGED <<mark, opened, marks>>

\* Logins' read finds the program exited (its marker, once its pane is known) or the window
\* gone: the status check decides. Logged in is `done`, a check that could not tell `failed`.
Settle(i) ==
    /\ state[i] = "running"
    /\ (found[i] /\ prog[i] = "exited") \/ window[i] /= "open"
    /\ \E s \in (IF Break = "NoCheck" THEN {"done"}
                 ELSE IF loggedIn THEN {"done", "failed"} ELSE {"failed"}) :
          /\ EndAs(i, s)
          /\ Cleared(s = "done")
    /\ UNCHANGED <<found, prog, code, age, loggedIn, good, screen, lostOnce, seen, typed, report,
                   resumes, other, evRest>>

Tick(i) ==
    /\ state[i] = "running"
    /\ age[i] < E
    /\ age' = [age EXCEPT ![i] = @ + 1]
    /\ UNCHANGED <<state, window, found, kill, prog, code, loggedIn, good, lost, ev>>

\* Past its bound: ended `failed`, its window on the kill list.
Expire(i) ==
    /\ state[i] = "running"
    /\ age[i] >= E
    /\ EndAs(i, "failed")
    /\ UNCHANGED <<found, prog, code, age, loggedIn, good, lost, ev>>

\* tmux answers a kill: the pane is gone, killed now or before.
KillDone(i) ==
    /\ kill[i] = "pending"
    /\ kill' = [kill EXCEPT ![i] = "none"]
    /\ window' = [window EXCEPT ![i] = IF @ = "open" THEN "gone" ELSE @]
    /\ prog' = [prog EXCEPT ![i] = IF @ \in {"url", "read"} THEN "killed" ELSE @]
    /\ UNCHANGED <<state, found, code, age, loggedIn, good, lost, ev>>

\* A kill whose answer is lost: it may have ended the window, and it stays on the kill list.
KillLost(i) ==
    /\ kill[i] = "pending"
    /\ \E w \in {window[i], IF window[i] = "open" THEN "gone" ELSE window[i]} :
          /\ window' = [window EXCEPT ![i] = w]
          /\ prog' = [prog EXCEPT ![i] =
                         IF w = "gone" /\ @ \in {"url", "read"} THEN "killed" ELSE @]
    /\ UNCHANGED <<state, found, kill, code, age, loggedIn, good, lost, ev>>

\* The account's login is lost under a running session: its next turn ends on "Login expired"
\* (a refresh refused, the status still logged in or not) or "Not logged in" (the credentials
\* gone, the status not logged in). Headless, the brief turn's result reads the line.
\* With `Events`, the failed turn posts its `StopFailure`, stored as session 1's row (F-857).
Fail(s) == [kind |-> "fail", s |-> s, acct |-> acct[s]]
Stop(s) == [kind |-> "stop", s |-> s, acct |-> acct[s]]

Lose ==
    /\ Lost /\ ~lostOnce
    /\ ~Headless \/ report = "none"
    /\ ~Events \/ Len(rows) < R
    /\ screen' = "lost"
    /\ lostOnce' = TRUE
    /\ \E l \in {loggedIn, FALSE} : loggedIn' = l
    /\ good' = FALSE
    /\ IF Events
          THEN /\ rows' = Append(rows, Fail(1))
               /\ failed' = [failed EXCEPT ![1] = TRUE]
          ELSE UNCHANGED <<rows, failed>>
    /\ UNCHANGED <<login, seen, mark, opened, typed, report, resumes, other, marks, place, markB,
                   dropped, acct, stale, badClear, rechecked>>

\* Sessions' look reads the line: recorded on the agent row once, and the account marked `lost`,
\* which opens its prompt unless the mark is already there. "Reopen" marks at every look, each
\* a new prompt, as a mark that kept no first time would. Headless, `Delegates` reads the line
\* in the stream and, in the same step, ends the delegate's turn failed. The mark records the
\* session as failed, at the rows stored so far. With `Pane` false the look misses the line.
Read ==
    /\ Pane
    /\ screen = "lost"
    /\ Break = "Reopen" \/ ~seen
    /\ seen' = TRUE
    /\ mark' = TRUE
    /\ opened' = IF mark /\ Break /= "Reopen" THEN opened ELSE opened + 1
    /\ failedAt' = IF failedAt[1] >= 0 THEN failedAt ELSE [failedAt EXCEPT ![1] = Len(rows)]
    /\ UNCHANGED rechecked
    /\ report' = IF Headless /\ report \in {"none", "resumed"} THEN "failed" ELSE report
    /\ UNCHANGED <<login, loggedIn, good, screen, lostOnce, typed, resumes, other, loginAt, rows,
                   place, markB, dropped, acct, failed, stale, badClear>>

\* A headless turn's result taken as the delegate's report: only one that ended and does not read
\* the line. "ReportLoggedOut" takes any result, as `Delegates.Turn.next/2` did before F-570.
Report ==
    /\ Headless /\ report \in {"none", "resumed"}
    /\ Break = "ReportLoggedOut" \/ screen = "ok"
    /\ report' = "report"
    /\ UNCHANGED <<login, loggedIn, good, screen, lostOnce, seen, mark, opened, typed, resumes,
                   other, ev>>

\* A look that reads any other screen, a turn running among them, clears the agent row's record.
Clear ==
    /\ screen /= "lost"
    /\ seen
    /\ seen' = FALSE
    /\ UNCHANGED <<login, loggedIn, good, screen, lostOnce, mark, opened, typed, report, resumes,
                   other, ev>>

\* The pickup: an interactive session's screen reads logged out, the look recorded the line, and
\* the account's mark was cleared since.
Pickup == ~Headless /\ screen = "lost" /\ seen /\ ~mark

\* A delivery or the limit healer's go-on: the Inlet types into a screen it reads as an ended
\* turn with an empty box. A logged-out screen takes one only as the pickup: its turn runs on
\* the login on disk. Headless, `Mailbox` writes only into a stream `Sessions.Turn` reads ended,
\* which a logged-out one is not. "TypeLoggedOut" types into any logged-out screen;
\* "TypeMarked" reads the row's record and not the account's mark. A screen that shows the
\* success line of a person's `/login` takes a delivery only once the mark is cleared: the
\* mark holds the mailbox's rows (F-857), so no turn comes to clear it. The pickup is a pass's.
Type ==
    /\ Pickup => cue = "due"
    /\ \/ screen = "ok"
       \/ screen = "in" /\ ~mark
       \/ Pickup
       \/ Break = "TypeLoggedOut" /\ screen = "lost"
       \/ Break = "TypeMarked" /\ ~Headless /\ screen = "lost" /\ seen
    /\ typed' = (typed \/ (screen = "lost" /\ ~Pickup))
    /\ screen' = IF screen \in {"lost", "in"} THEN "busy" ELSE screen
    /\ rechecked' = IF screen = "in" THEN FALSE ELSE rechecked
    /\ UNCHANGED <<login, loggedIn, good, lostOnce, seen, mark, opened, report, resumes, other,
                   marks, rows, place, markB, dropped, acct, failed, stale, badClear>>

\* The due pass reads the mark and gets no answer: the row stays held, and the timer is armed.
\* "DropUnread" arms none.
UnreadMark ==
    /\ Pickup /\ cue = "due"
    /\ cue' = IF Break = "DropUnread" THEN "none" ELSE "timer"
    /\ UNCHANGED part

\* The timer makes the pass again.
PassAgain ==
    /\ cue = "timer"
    /\ cue' = "due"
    /\ UNCHANGED part

\* A turn a pickup or a resume started ends: on the login the server takes, or on the line
\* again, which posts its own `StopFailure` while Intake has room (F-857): after a status read
\* that cleared the mark wrongly, the next failure marks again.
TurnEnd ==
    /\ screen = "busy"
    /\ screen' = IF good THEN "ok" ELSE "lost"
    /\ IF Events /\ ~good /\ Len(rows) < R
          THEN /\ rows' = Append(rows, Fail(1))
               /\ failed' = [failed EXCEPT ![1] = TRUE]
          ELSE UNCHANGED <<rows, failed>>
    /\ UNCHANGED <<login, loggedIn, good, lostOnce, seen, mark, opened, typed, report, resumes,
                   other, marks, place, markB, dropped, acct, stale, badClear, rechecked>>

\* A person's `/login` inside the session: the account is logged in, and the screen shows the
\* success line ("Login successful", `docs/cli-screens.md` S-99) under the `/login` echo. A
\* second `/login` draws a new line, which runs its own recheck. A headless delegate has no
\* pane to type it into.
PaneLogin ==
    /\ ~Headless
    /\ screen \in {"lost", "in"}
    /\ screen' = "in"
    /\ loggedIn' = TRUE
    /\ good' = TRUE
    /\ rechecked' = FALSE
    /\ UNCHANGED <<login, lostOnce, seen, mark, opened, typed, report, resumes, other, marks,
                   rows, place, markB, dropped, acct, failed, stale, badClear>>

\* The prompt answered `check` (`recheck/3`): the status read now; logged in clears the mark.
Recheck ==
    /\ mark
    /\ Cleared(loggedIn)
    /\ UNCHANGED <<login, loggedIn, good, screen, lostOnce, seen, typed, report, resumes, other,
                   evRest>>

\* Sessions' look at a session that failed reads the success line: `recheck/3` runs once for
\* that line, and again for a new one. A person just logged in, so the status read is fair
\* here. "NoPaneCheck" reads
\* nothing of the line.
PaneRead ==
    /\ Break /= "NoPaneCheck"
    /\ screen = "in" /\ mark /\ failedAt[1] >= 0 /\ ~rechecked
    /\ rechecked' = TRUE
    /\ Cleared(loggedIn)
    /\ UNCHANGED <<login, loggedIn, good, screen, lostOnce, seen, typed, report, resumes, other,
                   rows, place, markB, dropped, acct, failed, stale, badClear>>

\* Session 2's own request is refused: its turn ends and posts its `StopFailure`.
FailEvent ==
    /\ Events /\ Len(rows) < R
    /\ lostOnce /\ ~good /\ acct[2] = "A" /\ ~failed[2]
    /\ rows' = Append(rows, Fail(2))
    /\ failed' = [failed EXCEPT ![2] = TRUE]
    /\ UNCHANGED <<login, loggedIn, good, lost, marks, place, markB, dropped, acct, stale,
                   badClear, rechecked>>

\* A turn that ended well posts its `Stop`: session 1's once its screen shows an ended turn on a
\* login the server takes; session 2's on account B, on that login, or on a token still good in
\* its memory while its own request was not refused yet.
StopEvent(s) ==
    /\ Events /\ Len(rows) < R
    /\ IF s = 1 THEN screen = "ok" /\ good
                ELSE acct[2] = "B" \/ good \/ ~failed[2]
    /\ rows' = Append(rows, Stop(s))
    /\ UNCHANGED <<login, loggedIn, good, lost, marks, place, markB, dropped, acct, failed, stale,
                   badClear, rechecked>>

\* Session 2 moves to account B (the `Mover`): its next process runs under B's settings.
Move ==
    /\ Events /\ acct[2] = "A"
    /\ acct' = [acct EXCEPT ![2] = "B"]
    /\ UNCHANGED <<login, loggedIn, good, lost, marks, rows, place, markB, dropped, failed, stale,
                   badClear, rechecked>>

\* The reader. A failure is stale when written at or before the last login, a tie included;
\* "StaleEvent" compares the rows stored at the read instead, the time it was read.
StaleAt(k) == IF Break = "StaleEvent" THEN Len(rows) <= loginAt ELSE k <= loginAt

\* The account a row marks: the one whose settings posted it. "ReadAccount" takes the
\* session's account at the read.
Owner(r) == IF Break = "ReadAccount" THEN acct[r.s] ELSE r.acct

\* A Stop clears the mark when its session failed while the mark stood, and comes after that
\* failure in the rows. "AnyStop" takes a Stop of any session on the account.
Clears(k, r) ==
    /\ r.acct = "A" /\ mark
    /\ Break = "AnyStop" \/ (failedAt[r.s] >= 0 /\ k > failedAt[r.s])

\* What `Logins` does with row k: a fresh failure marks its account, keeping the first mark,
\* and records its session; a Stop that clears sets the login's place to its own.
Take(k) ==
    LET r == rows[k] IN
    IF r.kind = "fail" /\ ~StaleAt(k) /\ Owner(r) = "B"
    THEN /\ markB' = TRUE
         /\ UNCHANGED <<mark, opened, loginAt, failedAt, stale, badClear, rechecked>>
    ELSE IF r.kind = "fail" /\ ~StaleAt(k)
    THEN /\ mark' = TRUE
         /\ opened' = IF mark /\ Break /= "EventReopen" THEN opened ELSE opened + 1
         /\ failedAt' = IF failedAt[r.s] >= 0 THEN failedAt ELSE [failedAt EXCEPT ![r.s] = k]
         /\ UNCHANGED rechecked
         /\ stale' = (stale \/ k <= loginAt)
         /\ UNCHANGED <<loginAt, markB, badClear>>
    ELSE IF r.kind = "stop" /\ Clears(k, r)
    THEN /\ mark' = FALSE
         /\ opened' = 0
         /\ loginAt' = IF k > loginAt THEN k ELSE loginAt
         /\ failedAt' = NoFail
         /\ badClear' = (badClear \/ ~good)
         /\ UNCHANGED <<markB, stale, rechecked>>
    ELSE UNCHANGED <<mark, opened, loginAt, failedAt, markB, stale, badClear, rechecked>>

ReaderQuiet ==
    UNCHANGED <<login, loggedIn, good, screen, lostOnce, seen, typed, report, resumes, other,
                rows, dropped, acct, failed>>

\* Logins answered the row, and the place after it is stored.
ReadOk ==
    /\ Events /\ place < Len(rows)
    /\ place' = place + 1
    /\ Take(place + 1)
    /\ ReaderQuiet

\* Logins took the row, but the place was not stored (a restart came first): the row is read
\* again, as Intake may hand a row over again.
ReadAgain ==
    /\ Events /\ place < Len(rows)
    /\ Take(place + 1)
    /\ UNCHANGED place
    /\ ReaderQuiet

\* A failure the reader owes a mark: account A's, fresh.
Owed(k) == rows[k].kind = "fail" /\ rows[k].acct = "A" /\ k > loginAt

\* A busy store answers `unknown`: the design reads the row again later, a step that changes
\* nothing. "DropBusy" moves the place on.
ReadBusy ==
    /\ Break = "DropBusy" /\ Events /\ place < Len(rows)
    /\ place' = place + 1
    /\ dropped' = (dropped \/ Owed(place + 1))
    /\ UNCHANGED <<login, loggedIn, good, lost, marks, rows, markB, acct, failed, stale, badClear,
                   rechecked>>

\* A restart reads on from the stored place, a step that changes nothing. "SkipOnRestart"
\* starts at the end of the rows.
Restart ==
    /\ Break = "SkipOnRestart" /\ Events /\ place < Len(rows)
    /\ place' = Len(rows)
    /\ dropped' = (dropped \/ \E j \in (place + 1)..Len(rows) : Owed(j))
    /\ UNCHANGED <<login, loggedIn, good, lost, marks, rows, markB, acct, failed, stale, badClear,
                   rechecked>>

\* The parent's resume of its headless delegate failed on the line (`Delegates.fix/5`, `:resume`):
\* once, and only while the account's check reads it logged in, which no check does while the
\* mark is set. The resume is a new start: no record of the line, and its turn runs.
Resume ==
    /\ Headless /\ report = "failed" /\ resumes = 0
    /\ ~mark /\ loggedIn
    /\ report' = "resumed"
    /\ resumes' = 1
    /\ screen' = "busy"
    /\ seen' = FALSE
    /\ UNCHANGED <<login, loggedIn, good, lostOnce, mark, opened, typed, other, ev>>

\* A held delivery to a session on another account, whose screen reads logged out too: its own
\* account's mark holds it, set all through this model. "OtherAccount" reads this account's.
OtherMark == IF Break = "OtherAccount" THEN mark ELSE TRUE

TypeOther ==
    /\ Lost /\ ~Headless /\ lostOnce
    /\ ~OtherMark
    /\ other' = TRUE
    /\ UNCHANGED <<login, loggedIn, good, screen, lostOnce, seen, mark, opened, typed, report,
                   resumes, ev>>

Steps ==
    \/ Lose \/ Read \/ Clear \/ Type \/ TurnEnd \/ PaneLogin \/ Recheck \/ Report \/ Resume
    \/ TypeOther \/ PaneRead \/ FailEvent \/ Move \/ ReadOk \/ ReadAgain \/ ReadBusy \/ Restart
    \/ \E s \in Sessions : StopEvent(s)
    \/ \E i \in Ids :
        \/ Start(i) \/ Find(i)
        \/ \E c \in {"good", "bad"} : Send(i, c)
        \/ Exit(i) \/ Vanish(i) \/ Settle(i) \/ Tick(i) \/ Expire(i)
        \/ KillDone(i) \/ KillLost(i)

\* Any step but the pass's own. What makes the held row free to go in, the mark cleared or the
\* line recorded, is cued, so a pass is due. With no such row `cue` rests at "due".
Cued(A) == A /\ cue' = IF ~Pickup \/ ~Pickup' THEN "due" ELSE cue

Next == Cued(Steps) \/ UnreadMark \/ PassAgain

\* Type is strongly fair: a mark that does not answer takes a due pass from it, and a later
\* pass reads an answer.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A i \in Ids : /\ WF_vars(Cued(Find(i))) /\ WF_vars(Cued(Exit(i)))
                      /\ WF_vars(Cued(Settle(i))) /\ WF_vars(Cued(Tick(i)))
                      /\ WF_vars(Cued(Expire(i))) /\ WF_vars(Cued(KillDone(i)))
    /\ WF_vars(Cued(Read)) /\ WF_vars(Cued(Clear)) /\ WF_vars(Cued(TurnEnd))
    /\ WF_vars(Cued(ReadOk)) /\ WF_vars(Cued(PaneRead))
    /\ WF_vars(PassAgain) /\ SF_vars(Cued(Type))

TypeOK ==
    /\ state \in [Ids -> {"none", "running", "done", "failed"}]
    /\ window \in [Ids -> {"none", "open", "gone"}]
    /\ found \in [Ids -> BOOLEAN]
    /\ kill \in [Ids -> {"none", "pending"}]
    /\ prog \in [Ids -> {"none", "url", "read", "exited", "killed"}]
    /\ code \in [Ids -> {"none", "good", "bad"}]
    /\ age \in [Ids -> 0..E]
    /\ loggedIn \in BOOLEAN
    /\ good \in BOOLEAN
    /\ screen \in {"ok", "lost", "busy", "in"}
    /\ lostOnce \in BOOLEAN
    /\ seen \in BOOLEAN
    /\ mark \in BOOLEAN
    /\ opened \in Nat
    /\ typed \in BOOLEAN
    /\ report \in {"none", "report", "failed", "resumed"}
    /\ resumes \in 0..1
    /\ other \in BOOLEAN
    /\ rows \in Seq([kind : {"fail", "stop"}, s : Sessions, acct : {"A", "B"}])
    /\ Len(rows) <= R
    /\ place \in 0..Len(rows)
    /\ loginAt \in 0..R
    /\ failedAt \in [Sessions -> -1..R]
    /\ markB \in BOOLEAN
    /\ dropped \in BOOLEAN
    /\ acct \in [Sessions -> {"A", "B"}]
    /\ failed \in [Sessions -> BOOLEAN]
    /\ stale \in BOOLEAN
    /\ badClear \in BOOLEAN
    /\ rechecked \in BOOLEAN
    /\ cue \in {"none", "due", "timer"}

\* One login per account at a time.
OnePerAccount == Cardinality(Running) <= 1

\* A login answers done only when the check reads the account logged in: a step property, since
\* the login may be lost again after it.
DoneMeansLoggedIn ==
    [][\A i \in Ids : state[i] /= "done" /\ state'[i] = "done" => loggedIn']_vars

\* A window is open only while its login runs or its kill waits on tmux's answer: an ended
\* login whose kill was confirmed leaves none.
WindowWhileRunning ==
    \A i \in Ids : window[i] = "open" => state[i] = "running" \/ kill[i] = "pending"

\* Nothing is typed into a session whose screen reads logged out while its account is marked, or
\* before a look read the line.
NoTypeLoggedOut == ~typed

\* Nothing is typed into a session on another account while that account is marked.
NoTypeOther == ~other

\* A headless turn that ended on the line is never the delegate's report.
NoReportLoggedOut == ~(report = "report" /\ screen = "lost")

\* The account's `login` prompt is open exactly while it is marked `lost`: one prompt a mark.
PromptOnce == opened = IF mark THEN 1 ELSE 0

\* Every login that starts ends, done or failed.
Ends == \A i \in Ids : state[i] = "running" ~> state[i] \in {"done", "failed"}

\* Every ended login's window goes.
WindowGoes == \A i \in Ids : state[i] \in {"done", "failed"} ~> window[i] /= "open"

\* A screen that shows the line is read and the account marked, unless a person's `/login`
\* drew over it first.
LostRead == screen = "lost" ~> (seen \/ screen \in {"ok", "in"})

\* A headless delegate whose turn ended on the line ends failed, and its parent is told.
LostFails == Headless /\ screen = "lost" ~> report = "failed"

\* A marked account can be logged in from the panel: a start is open to it while none runs.
MarkedCanStart == mark /\ Running = {} => \A i \in Ids : state[i] = "none" => ENABLED Start(i)

\* Once the mark is cleared after the look read the line, a held delivery can go in, now or in
\* the pass its timer makes.
PickupCanRun == Pickup => ENABLED Type \/ cue = "timer"

\* And it goes in, though a pass's read of the mark may not answer (F-881).
PickupGoes == Pickup ~> ~Pickup

\* A logged-out interactive screen takes a delivery only as the pickup.
PickupOnlyCleared ==
    [][~Headless /\ screen = "lost" /\ screen' = "busy" => seen /\ ~mark]_vars

\* The row's record of the line goes once its screen shows a turn that ended on a login the
\* server takes, so a later loss is read and marked again.
RecordClears == seen /\ screen = "ok" ~> ~seen

\* F-857's rules. A failure written before the last login never marks the account.
NoStaleMark == ~stale

\* A fresh failure is never passed without its mark: not at a busy store, nor at a restart.
NoDrop == ~dropped

\* A failure marks the account the session ran on at the event, though it moved since.
NoMarkOther == ~markB

\* A Stop clears the mark only while the server takes the login.
NoBadClear == ~badClear

\* Every fresh failure stored is marked, unless a login comes after it first.
OwedMarks ==
    \A k \in 1..R : (k <= Len(rows) /\ Owed(k)) ~> (mark \/ k <= loginAt)

\* A Stop of a session that failed while the mark stood, after that failure, clears the mark.
StopClears ==
    \A k \in 1..R :
        (/\ k <= Len(rows) /\ rows[k].kind = "stop" /\ rows[k].acct = "A" /\ mark
         /\ failedAt[rows[k].s] >= 0 /\ k > failedAt[rows[k].s])
        ~> ~mark

\* Session 1's failure is the mark's: recorded already, or a fresh row the reader will take.
OwnFailure ==
    \/ failedAt[1] >= 0
    \/ \E k \in 1..Len(rows) : rows[k].kind = "fail" /\ rows[k].s = 1 /\ k > loginAt

\* A person's `/login` in the pane of a session that failed clears the mark with no new turn,
\* though the mark holds the mailbox.
PaneClears == (screen = "in" /\ mark /\ OwnFailure) ~> ~mark

=============================================================================
