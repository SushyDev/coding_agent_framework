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
(* A headless delegate on the account (F-570, `Headless`): its `Stream`   *)
(* result reads the same lines, so `Lose` and `Read` are the same steps,  *)
(* `Delegates`' read of the fold in place of the look at a screen. What   *)
(* differs: the read also ends the delegate's turn failed, never as its   *)
(* report; nothing draws over the line, as no person types into it; and  *)
(* `Sessions.Turn` reads the fold logged out, not ended, so `Mailbox`     *)
(* types nothing into it either. The delegate's brief turn is the one    *)
(* that loses the login.                                                  *)
(*                                                                         *)
(* Models `CodingAgentFramework.Logins` (`login_start/3`, `send/4`,       *)
(* `lost/3`, its read of each running login, its kill list),             *)
(* `Logins.Window`, `Sessions`' look at a running session's screen, and, *)
(* headless, `Delegates.Turn.next/2`, `Stream.Fold.logged_out/1` and     *)
(* `Sessions.Turn.stream/1`.                                              *)
(*                                                                         *)
(* Left abstract: the screen's text (a read that changed it is a cue, not *)
(* a state); the operator's read of a login (`screen/3`, by its id or by *)
(* its account, F-572), one call that changes nothing and so is no step: *)
(* every state is one it may read, and a start refused while a login     *)
(* runs names that login; the status check's own process (its answer    *)
(* comes back as one step); a restart of Logins, which puts every stored *)
(* window on the kill list, as an end does here; a login made outside   *)
(* the framework; which part types (a delivery and a go-on are one       *)
(* `Type`); a second loss of the login, which repeats the first.         *)
(*                                                                         *)
(* Break: "none" is the design. "NoCheck" ends a login whose program      *)
(* exited `done` with no status check; "NoSlot" lets a second login of   *)
(* the account start; "IgnoreKill" ends a login and takes its kill as     *)
(* done whatever tmux answered; "TypeLoggedOut" types a delivery or a    *)
(* go-on into a session whose screen reads logged out; "Reopen" marks    *)
(* the account at every look at that screen, each a new prompt;          *)
(* "ReportLoggedOut" takes a headless turn that ended on the line as the  *)
(* delegate's report. Each has a Break_Login_*.cfg that must fail.        *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    N,      \* the logins started, one after another, on one account
    E,      \* the ticks a login may run
    Lost,     \* whether the login may be lost on a session's screen
    Headless, \* whether that session is a headless delegate, read from its stream
    Break     \* "none", "NoCheck", "NoSlot", "IgnoreKill", "TypeLoggedOut", "Reopen",
              \* "ReportLoggedOut"

ASSUME Break \in {"none", "NoCheck", "NoSlot", "IgnoreKill", "TypeLoggedOut", "Reopen",
                  "ReportLoggedOut"}
ASSUME N \in Nat /\ N >= 1 /\ E \in Nat /\ E >= 1 /\ Lost \in BOOLEAN /\ Headless \in BOOLEAN

Ids == 1..N

VARIABLES
    state,    \* each login: "none", "running", "done", "failed"
    window,   \* each login's window: "none", "open", "gone"
    found,    \* whether Logins knows the window's pane id
    kill,     \* each window's kill: "none", or "pending" until tmux answers it
    prog,     \* each login's program: "none", "url", "read", "exited", "killed"
    code,     \* the code sent to each login: "none", "good", "bad"
    age,      \* ticks each login has run
    loggedIn, \* what `claude auth status` reads of the account
    screen,   \* a session's screen on the account: "ok", or "lost" (the line is its last)
    lostOnce, \* whether the login was lost yet
    seen,     \* the agent row's record that its screen shows the line
    mark,     \* the account's row reads `lost`
    opened,   \* `login` prompts opened since the mark was last cleared
    typed,    \* whether anything was typed into the session while its screen read "lost"
    report    \* a headless delegate's brief turn: "none", "report" (its report), "failed"

login == <<state, window, found, kill, prog, code, age>>
lost == <<screen, lostOnce, seen, mark, opened, typed, report>>
vars == <<login, loggedIn, lost>>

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
    /\ screen = "ok"
    /\ lostOnce = FALSE
    /\ seen = FALSE
    /\ mark = FALSE
    /\ opened = 0
    /\ typed = FALSE
    /\ report = "none"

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
    /\ UNCHANGED <<kill, code, age, loggedIn, lost>>

\* A read of a login with no known pane finds its window by the session's tag.
Find(i) ==
    /\ state[i] = "running"
    /\ ~found[i]
    /\ window[i] = "open"
    /\ found' = [found EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<state, window, kill, prog, code, age, loggedIn, lost>>

\* `send/4`: refused unless the login runs and its pane is known; the program reads the line.
Send(i, c) ==
    /\ state[i] = "running"
    /\ found[i]
    /\ prog[i] = "url"
    /\ code' = [code EXCEPT ![i] = c]
    /\ prog' = [prog EXCEPT ![i] = "read"]
    /\ UNCHANGED <<state, window, found, kill, age, loggedIn, lost>>

\* The program exits, with a code it checked or with none; only a good code logs the account in.
Exit(i) ==
    /\ prog[i] \in {"url", "read"}
    /\ prog' = [prog EXCEPT ![i] = "exited"]
    /\ loggedIn' = (loggedIn \/ code[i] = "good")
    /\ UNCHANGED <<state, window, found, kill, code, age, lost>>

\* The window ends under the login (its read answers `no_pane`), its program with it.
Vanish(i) ==
    /\ window[i] = "open"
    /\ window' = [window EXCEPT ![i] = "gone"]
    /\ prog' = [prog EXCEPT ![i] = IF @ = "exited" THEN "exited" ELSE "killed"]
    /\ UNCHANGED <<state, found, kill, code, age, loggedIn, lost>>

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

\* A check that read the account logged in clears its `lost` mark, and its prompt leaves.
Cleared(yes) ==
    IF yes THEN mark' = FALSE /\ opened' = 0 ELSE UNCHANGED <<mark, opened>>

\* Logins' read finds the program exited (its marker, once its pane is known) or the window
\* gone: the status check decides. Logged in is `done`, a check that could not tell `failed`.
Settle(i) ==
    /\ state[i] = "running"
    /\ (found[i] /\ prog[i] = "exited") \/ window[i] /= "open"
    /\ \E s \in (IF Break = "NoCheck" THEN {"done"}
                 ELSE IF loggedIn THEN {"done", "failed"} ELSE {"failed"}) :
          /\ EndAs(i, s)
          /\ Cleared(s = "done")
    /\ UNCHANGED <<found, prog, code, age, loggedIn, screen, lostOnce, seen, typed, report>>

Tick(i) ==
    /\ state[i] = "running"
    /\ age[i] < E
    /\ age' = [age EXCEPT ![i] = @ + 1]
    /\ UNCHANGED <<state, window, found, kill, prog, code, loggedIn, lost>>

\* Past its bound: ended `failed`, its window on the kill list.
Expire(i) ==
    /\ state[i] = "running"
    /\ age[i] >= E
    /\ EndAs(i, "failed")
    /\ UNCHANGED <<found, prog, code, age, loggedIn, lost>>

\* tmux answers a kill: the pane is gone, killed now or before.
KillDone(i) ==
    /\ kill[i] = "pending"
    /\ kill' = [kill EXCEPT ![i] = "none"]
    /\ window' = [window EXCEPT ![i] = IF @ = "open" THEN "gone" ELSE @]
    /\ prog' = [prog EXCEPT ![i] = IF @ \in {"url", "read"} THEN "killed" ELSE @]
    /\ UNCHANGED <<state, found, code, age, loggedIn, lost>>

\* A kill whose answer is lost: it may have ended the window, and it stays on the kill list.
KillLost(i) ==
    /\ kill[i] = "pending"
    /\ \E w \in {window[i], IF window[i] = "open" THEN "gone" ELSE window[i]} :
          /\ window' = [window EXCEPT ![i] = w]
          /\ prog' = [prog EXCEPT ![i] =
                         IF w = "gone" /\ @ \in {"url", "read"} THEN "killed" ELSE @]
    /\ UNCHANGED <<state, found, kill, code, age, loggedIn, lost>>

\* The account's login is lost under a running session: its next turn ends on "Login expired"
\* (a refresh refused, the status still logged in or not) or "Not logged in" (the credentials
\* gone, the status not logged in). Headless, the brief turn's result reads the line.
Lose ==
    /\ Lost /\ ~lostOnce
    /\ ~Headless \/ report = "none"
    /\ screen' = "lost"
    /\ lostOnce' = TRUE
    /\ \E l \in {loggedIn, FALSE} : loggedIn' = l
    /\ UNCHANGED <<login, seen, mark, opened, typed, report>>

\* Sessions' look reads the line: recorded on the agent row once, and the account marked `lost`,
\* which opens its prompt unless the mark is already there. "Reopen" marks at every look, each
\* a new prompt, as a mark that kept no first time would. Headless, `Delegates` reads the line
\* in the stream and, in the same step, ends the delegate's turn failed.
Read ==
    /\ screen = "lost"
    /\ Break = "Reopen" \/ ~seen
    /\ seen' = TRUE
    /\ mark' = TRUE
    /\ opened' = IF mark /\ Break /= "Reopen" THEN opened ELSE opened + 1
    /\ report' = IF Headless /\ report = "none" THEN "failed" ELSE report
    /\ UNCHANGED <<login, loggedIn, screen, lostOnce, typed>>

\* A headless brief turn's result taken as the delegate's report: only one that does not read
\* the line. "ReportLoggedOut" takes any result, as `Delegates.Turn.next/2` did before F-570.
Report ==
    /\ Headless /\ report = "none"
    /\ Break = "ReportLoggedOut" \/ screen /= "lost"
    /\ report' = "report"
    /\ UNCHANGED <<login, loggedIn, screen, lostOnce, seen, mark, opened, typed>>

\* A look that reads any other screen clears the agent row's record.
Clear ==
    /\ screen = "ok"
    /\ seen
    /\ seen' = FALSE
    /\ UNCHANGED <<login, loggedIn, screen, lostOnce, mark, opened, typed, report>>

\* A delivery or the limit healer's go-on: the Inlet types only into a screen it reads as an
\* ended turn with an empty box, which a logged-out screen is not. Headless, `Mailbox` writes
\* only into a stream `Sessions.Turn` reads ended, which a logged-out one is not.
Type ==
    /\ Break = "TypeLoggedOut" \/ screen /= "lost"
    /\ typed' = (typed \/ screen = "lost")
    /\ UNCHANGED <<login, loggedIn, screen, lostOnce, seen, mark, opened, report>>

\* A person's `/login` inside the session: the account is logged in, and the screen moves on.
\* A headless delegate has no pane to type it into.
PaneLogin ==
    /\ ~Headless
    /\ screen = "lost"
    /\ screen' = "ok"
    /\ loggedIn' = TRUE
    /\ UNCHANGED <<login, lostOnce, seen, mark, opened, typed, report>>

\* The prompt answered `check` (`recheck/3`): the status read now; logged in clears the mark.
Recheck ==
    /\ mark
    /\ Cleared(loggedIn)
    /\ UNCHANGED <<login, loggedIn, screen, lostOnce, seen, typed, report>>

Next ==
    \/ Lose \/ Read \/ Clear \/ Type \/ PaneLogin \/ Recheck \/ Report
    \/ \E i \in Ids :
        \/ Start(i) \/ Find(i)
        \/ \E c \in {"good", "bad"} : Send(i, c)
        \/ Exit(i) \/ Vanish(i) \/ Settle(i) \/ Tick(i) \/ Expire(i)
        \/ KillDone(i) \/ KillLost(i)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A i \in Ids : WF_vars(Find(i)) /\ WF_vars(Exit(i)) /\ WF_vars(Settle(i))
                      /\ WF_vars(Tick(i)) /\ WF_vars(Expire(i)) /\ WF_vars(KillDone(i))
    /\ WF_vars(Read) /\ WF_vars(Clear)

TypeOK ==
    /\ state \in [Ids -> {"none", "running", "done", "failed"}]
    /\ window \in [Ids -> {"none", "open", "gone"}]
    /\ found \in [Ids -> BOOLEAN]
    /\ kill \in [Ids -> {"none", "pending"}]
    /\ prog \in [Ids -> {"none", "url", "read", "exited", "killed"}]
    /\ code \in [Ids -> {"none", "good", "bad"}]
    /\ age \in [Ids -> 0..E]
    /\ loggedIn \in BOOLEAN
    /\ screen \in {"ok", "lost"}
    /\ lostOnce \in BOOLEAN
    /\ seen \in BOOLEAN
    /\ mark \in BOOLEAN
    /\ opened \in Nat
    /\ typed \in BOOLEAN
    /\ report \in {"none", "report", "failed"}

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

\* Nothing is typed into a session whose screen reads logged out.
NoTypeLoggedOut == ~typed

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
LostRead == screen = "lost" ~> (seen \/ screen = "ok")

\* A headless delegate whose turn ended on the line ends failed, and its parent is told.
LostFails == Headless /\ screen = "lost" ~> report = "failed"

\* A marked account can be logged in from the panel: a start is open to it while none runs.
MarkedCanStart == mark /\ Running = {} => \A i \in Ids : state[i] = "none" => ENABLED Start(i)

=============================================================================
