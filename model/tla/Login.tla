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
(* Models `CodingAgentFramework.Logins` (`login_start/3`, `send/4`, its   *)
(* read of each running login, its kill list) and `Logins.Window`.       *)
(*                                                                         *)
(* Left abstract: the screen's text (a read that changed it is a cue, not *)
(* a state); the status check's own process (its answer comes back as    *)
(* one step); a restart of Logins, which puts every stored window on the  *)
(* kill list, as an end does here; a login made outside the framework.   *)
(*                                                                         *)
(* Break: "none" is the design. "NoCheck" ends a login whose program      *)
(* exited `done` with no status check; "NoSlot" lets a second login of   *)
(* the account start; "IgnoreKill" ends a login and takes its kill as     *)
(* done whatever tmux answered. Each has a Break_Login_*.cfg that must    *)
(* fail.                                                                  *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    N,      \* the logins started, one after another, on one account
    E,      \* the ticks a login may run
    Break   \* "none", "NoCheck", "NoSlot", "IgnoreKill"

ASSUME Break \in {"none", "NoCheck", "NoSlot", "IgnoreKill"}
ASSUME N \in Nat /\ N >= 1 /\ E \in Nat /\ E >= 1

Ids == 1..N

VARIABLES
    state,    \* each login: "none", "running", "done", "failed"
    window,   \* each login's window: "none", "open", "gone"
    found,    \* whether Logins knows the window's pane id
    kill,     \* each window's kill: "none", or "pending" until tmux answers it
    prog,     \* each login's program: "none", "url", "read", "exited", "killed"
    code,     \* the code sent to each login: "none", "good", "bad"
    age,      \* ticks each login has run
    loggedIn  \* what `claude auth status` reads of the account

vars == <<state, window, found, kill, prog, code, age, loggedIn>>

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

\* `login_start`: refused `login_running` or `already_logged_in`, else a window of its own. tmux
\* answers the pane, or its answer is lost and the window may or may not have opened.
Start(i) ==
    /\ state[i] = "none"
    /\ Break = "NoSlot" \/ Running = {}
    /\ ~loggedIn
    /\ state' = [state EXCEPT ![i] = "running"]
    /\ \/ /\ window' = [window EXCEPT ![i] = "open"]
          /\ prog' = [prog EXCEPT ![i] = "url"]
          /\ found' = [found EXCEPT ![i] = TRUE]
       \/ /\ \E w \in {"open", "none"} :
                /\ window' = [window EXCEPT ![i] = w]
                /\ prog' = [prog EXCEPT ![i] = IF w = "open" THEN "url" ELSE "none"]
          /\ UNCHANGED found
    /\ UNCHANGED <<kill, code, age, loggedIn>>

\* A read of a login with no known pane finds its window by the session's tag.
Find(i) ==
    /\ state[i] = "running"
    /\ ~found[i]
    /\ window[i] = "open"
    /\ found' = [found EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<state, window, kill, prog, code, age, loggedIn>>

\* `send/4`: refused unless the login runs and its pane is known; the program reads the line.
Send(i, c) ==
    /\ state[i] = "running"
    /\ found[i]
    /\ prog[i] = "url"
    /\ code' = [code EXCEPT ![i] = c]
    /\ prog' = [prog EXCEPT ![i] = "read"]
    /\ UNCHANGED <<state, window, found, kill, age, loggedIn>>

\* The program exits, with a code it checked or with none; only a good code logs the account in.
Exit(i) ==
    /\ prog[i] \in {"url", "read"}
    /\ prog' = [prog EXCEPT ![i] = "exited"]
    /\ loggedIn' = (loggedIn \/ code[i] = "good")
    /\ UNCHANGED <<state, window, found, kill, code, age>>

\* The window ends under the login (its read answers `no_pane`), its program with it.
Vanish(i) ==
    /\ window[i] = "open"
    /\ window' = [window EXCEPT ![i] = "gone"]
    /\ prog' = [prog EXCEPT ![i] = IF @ = "exited" THEN "exited" ELSE "killed"]
    /\ UNCHANGED <<state, found, kill, code, age, loggedIn>>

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

\* Logins' read finds the program exited (its marker, once its pane is known) or the window
\* gone: the status check decides. Logged in is `done`, a check that could not tell `failed`.
Settle(i) ==
    /\ state[i] = "running"
    /\ (found[i] /\ prog[i] = "exited") \/ window[i] /= "open"
    /\ \E s \in (IF Break = "NoCheck" THEN {"done"}
                 ELSE IF loggedIn THEN {"done", "failed"} ELSE {"failed"}) :
          EndAs(i, s)
    /\ UNCHANGED <<found, prog, code, age, loggedIn>>

Tick(i) ==
    /\ state[i] = "running"
    /\ age[i] < E
    /\ age' = [age EXCEPT ![i] = @ + 1]
    /\ UNCHANGED <<state, window, found, kill, prog, code, loggedIn>>

\* Past its bound: ended `failed`, its window on the kill list.
Expire(i) ==
    /\ state[i] = "running"
    /\ age[i] >= E
    /\ EndAs(i, "failed")
    /\ UNCHANGED <<found, prog, code, age, loggedIn>>

\* tmux answers a kill: the pane is gone, killed now or before.
KillDone(i) ==
    /\ kill[i] = "pending"
    /\ kill' = [kill EXCEPT ![i] = "none"]
    /\ window' = [window EXCEPT ![i] = IF @ = "open" THEN "gone" ELSE @]
    /\ prog' = [prog EXCEPT ![i] = IF @ \in {"url", "read"} THEN "killed" ELSE @]
    /\ UNCHANGED <<state, found, code, age, loggedIn>>

\* A kill whose answer is lost: it may have ended the window, and it stays on the kill list.
KillLost(i) ==
    /\ kill[i] = "pending"
    /\ \E w \in {window[i], IF window[i] = "open" THEN "gone" ELSE window[i]} :
          /\ window' = [window EXCEPT ![i] = w]
          /\ prog' = [prog EXCEPT ![i] =
                         IF w = "gone" /\ @ \in {"url", "read"} THEN "killed" ELSE @]
    /\ UNCHANGED <<state, found, kill, code, age, loggedIn>>

Next ==
    \E i \in Ids :
        \/ Start(i) \/ Find(i)
        \/ \E c \in {"good", "bad"} : Send(i, c)
        \/ Exit(i) \/ Vanish(i) \/ Settle(i) \/ Tick(i) \/ Expire(i)
        \/ KillDone(i) \/ KillLost(i)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A i \in Ids : WF_vars(Find(i)) /\ WF_vars(Exit(i)) /\ WF_vars(Settle(i))
                      /\ WF_vars(Tick(i)) /\ WF_vars(Expire(i)) /\ WF_vars(KillDone(i))

TypeOK ==
    /\ state \in [Ids -> {"none", "running", "done", "failed"}]
    /\ window \in [Ids -> {"none", "open", "gone"}]
    /\ found \in [Ids -> BOOLEAN]
    /\ kill \in [Ids -> {"none", "pending"}]
    /\ prog \in [Ids -> {"none", "url", "read", "exited", "killed"}]
    /\ code \in [Ids -> {"none", "good", "bad"}]
    /\ age \in [Ids -> 0..E]
    /\ loggedIn \in BOOLEAN

\* One login per account at a time.
OnePerAccount == Cardinality(Running) <= 1

\* A login answers done only when the check reads the account logged in.
DoneMeansLoggedIn == \A i \in Ids : state[i] = "done" => loggedIn

\* A window is open only while its login runs or its kill waits on tmux's answer: an ended
\* login whose kill was confirmed leaves none.
WindowWhileRunning ==
    \A i \in Ids : window[i] = "open" => state[i] = "running" \/ kill[i] = "pending"

\* Every login that starts ends, done or failed.
Ends == \A i \in Ids : state[i] = "running" ~> state[i] \in {"done", "failed"}

\* Every ended login's window goes.
WindowGoes == \A i \in Ids : state[i] \in {"done", "failed"} ~> window[i] /= "open"

=============================================================================
