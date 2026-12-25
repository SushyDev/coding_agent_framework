------------------------------ MODULE LentLogin ------------------------------
(***************************************************************************)
(* A login lent to another host (F-891, unit 3b). The workstation keeps an *)
(* account's whole login. Another host gets a copy of its access token,    *)
(* which ends and cannot be renewed there. The rules:                      *)
(*                                                                         *)
(* 1. Only the workstation renews. A copy never holds the renewal token.   *)
(* 2. The workstation renews a token that nears its end also when no       *)
(*    session there does, and sends each host the new copy.                *)
(* 3. A copy is sent as the input of a program on the host. The program    *)
(*    writes it under another name and renames it, so a cut leaves the     *)
(*    copy that was there.                                                 *)
(* 4. Each send has a number of its own, higher than the one before. The   *)
(*    host's program keeps the highest it saw, and refuses a lower one: a  *)
(*    program that runs late never puts an older copy over a newer one.    *)
(* 5. The workstation takes a copy as there only once the program said so. *)
(*    A send with no answer in its bound is made again, as a new send.     *)
(* 6. An agent whose copy ended waits for its login. It is not lost, its   *)
(*    account is not marked logged out there, and it goes on once a copy   *)
(*    that the service takes is there.                                     *)
(* 7. Only the workstation's own login is ever lost. A person logs in      *)
(*    there, once, and each host gets a copy.                              *)
(*                                                                         *)
(* Models CodingAgentFramework.Logins.Lent (the copy and its write on the  *)
(* host), Logins.Lender (the sends and the renewal), and the `lent:` of    *)
(* CodingAgentFramework.Logins (the wait). The agent's new turn after its  *)
(* wait is a module that does not exist yet.                               *)
(*                                                                         *)
(* What it abstracts. One account, one host, one agent. Tokens are numbers *)
(* in the order they were made. Any token but the last may end at any      *)
(* time, so also at the moment its renewal is made, which the service may  *)
(* do. How long before its end a token is renewed is not modeled. Nor is a *)
(* workstation whose store is lost, and with it the last number: the       *)
(* program's refusal then names the number it keeps. A read of the login   *)
(* while Claude Code writes it is no whole login, and is read again.       *)
(*                                                                         *)
(* Fairness: the workstation, the network and the host go on, and a person *)
(* logs in again after a loss. A cut, a token's end and a loss get none.   *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_LentLogin_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    N,     \* the tokens there may be, one after another
    Cuts,  \* how often the network may cut a send or its answer
    Loss,  \* TRUE: the service may end the workstation's own login, once
    Break  \* "none", or the rule removed (see Breaks)

Breaks == {
    "none",
    "LendsRenewal", \* the copy holds the renewal token, so the host renews
    "NoRenewal",    \* with no session on the workstation, nothing renews
    "InPlace",      \* the program writes over the copy, so a cut leaves half of one
    "OldReplaces",  \* the program compares no number
    "TrustsSend",   \* a send with no answer is taken as done
    "MarksLost",    \* a turn on an ended copy marks the account lost there
    "NoWake"        \* a new copy wakes no agent that waits
}

ASSUME N \in Nat \ {0} /\ Cuts \in Nat /\ Loss \in BOOLEAN /\ Break \in Breaks

Torn == -1

VARIABLES
    tok,     \* the workstation's token
    ended,   \* the tokens the service takes no more
    ws,      \* the workstation's own login: "ok" or "lost"
    losses,  \* how often the service ended it
    stolen,  \* a host's renewal ended it
    n,       \* the number of the last send
    inHand,  \* the send the workstation waits for, or 0
    sent,    \* the token of the last send
    known,   \* the token the workstation knows to be on the host, or 0
    wire,    \* the sends whose program has not run yet: [n, t]
    copy,    \* the token of the host's copy, 0 for none, or Torn
    mark,    \* the highest number the host's program saw
    agent,   \* "works", "waits" or "lost"
    cuts     \* the cuts so far

wsVars == <<tok, ws, losses, stolen>>
sendVars == <<n, inHand, sent, known>>
hostVars == <<copy, mark>>
vars == <<wsVars, ended, sendVars, wire, hostVars, agent, cuts>>

Init ==
    /\ tok = 1 /\ ended = {} /\ ws = "ok" /\ losses = 0 /\ stolen = FALSE
    /\ n = 0 /\ inHand = 0 /\ sent = 0 /\ known = 0 /\ wire = {}
    /\ copy = 0 /\ mark = 0 /\ agent = "waits" /\ cuts = 0

Live(t) == t \in 1..N /\ t \notin ended

-----------------------------------------------------------------------------
\* The workstation's login.

\* A session of the workstation renews, or the workstation itself for a token that nears its end.
Renew ==
    /\ ws = "ok" /\ tok < N
    /\ tok' = tok + 1
    /\ UNCHANGED <<ended, ws, losses, stolen, sendVars, wire, hostVars, agent, cuts>>

\* The renewal the workstation owes: its token is over, and no session there asked for a new one.
RenewDue == Break # "NoRenewal" /\ tok \in ended /\ Renew

End(t) ==
    /\ t \in 1..tok /\ t < N /\ t \notin ended
    /\ ended' = ended \union {t}
    /\ UNCHANGED <<wsVars, sendVars, wire, hostVars, agent, cuts>>

Lose ==
    /\ Loss /\ ws = "ok" /\ losses = 0 /\ tok < N
    /\ ws' = "lost" /\ losses' = 1 /\ ended' = ended \union 1..tok
    /\ UNCHANGED <<tok, stolen, sendVars, wire, hostVars, agent, cuts>>

\* A person logs in on the workstation.
LogIn ==
    /\ ws = "lost"
    /\ ws' = "ok" /\ tok' = tok + 1
    /\ UNCHANGED <<ended, losses, stolen, sendVars, wire, hostVars, agent, cuts>>

-----------------------------------------------------------------------------
\* The send. One at a time, so the numbers are in the order the tokens were read.

Send ==
    /\ ws = "ok" /\ inHand = 0 /\ known # tok
    /\ n' = n + 1 /\ inHand' = n + 1 /\ sent' = tok
    /\ wire' = wire \union {[n |-> n + 1, t |-> tok]}
    /\ UNCHANGED <<wsVars, ended, known, hostVars, agent, cuts>>

\* The bound of the send passes with no answer. Its program may still run later, which is a cut.
Bound ==
    /\ inHand # 0
    /\ IF \E m \in wire : m.n = inHand
         THEN cuts < Cuts /\ cuts' = cuts + 1
         ELSE cuts' = cuts
    /\ inHand' = 0
    /\ known' = IF Break = "TrustsSend" THEN sent ELSE known
    /\ UNCHANGED <<wsVars, ended, n, sent, wire, hostVars, agent>>

\* The program of a send never runs.
Drop(m) ==
    /\ cuts < Cuts /\ cuts' = cuts + 1
    /\ wire' = wire \ {m}
    /\ UNCHANGED <<wsVars, ended, sendVars, hostVars, agent>>

Takes(m) == Break = "OldReplaces" \/ m.n >= mark

\* The program runs. Its answer reaches the workstation while that still waits, or is cut.
Write(m) ==
    /\ wire' = wire \ {m}
    /\ IF Takes(m) THEN copy' = m.t /\ mark' = m.n ELSE UNCHANGED hostVars
    /\ \/ /\ inHand = m.n
          /\ inHand' = 0 /\ known' = m.t
          /\ UNCHANGED cuts
       \/ /\ inHand = m.n /\ cuts < Cuts /\ cuts' = cuts + 1
          /\ UNCHANGED <<inHand, known>>
       \/ /\ inHand # m.n
          /\ UNCHANGED <<inHand, known, cuts>>
    /\ UNCHANGED <<wsVars, ended, n, sent, agent>>

\* The program is cut: its input, or itself between keeping the number and renaming the copy. The
\* file under another name is left and never read.
CutWrite(m) ==
    /\ cuts < Cuts /\ cuts' = cuts + 1
    /\ wire' = wire \ {m}
    /\ copy' = IF Break = "InPlace" /\ Takes(m) THEN Torn ELSE copy
    /\ mark' \in IF Takes(m) THEN {mark, m.n} ELSE {mark}
    /\ UNCHANGED <<wsVars, ended, sendVars, agent>>

-----------------------------------------------------------------------------
\* The host.

\* A turn that needs the service finds no token there that it takes.
Refused ==
    /\ agent = "works" /\ ~Live(copy)
    /\ agent' = IF Break = "MarksLost" THEN "lost" ELSE "waits"
    /\ UNCHANGED <<wsVars, ended, sendVars, wire, hostVars, cuts>>

\* "NoWake" keeps only the start of the first agent, on the first copy.
GoesOn ==
    /\ Break # "NoWake" \/ mark = 1
    /\ agent = "waits" /\ Live(copy)
    /\ agent' = "works"
    /\ UNCHANGED <<wsVars, ended, sendVars, wire, hostVars, cuts>>

\* With the renewal token in its copy, Claude Code renews on the host, and the service ends the
\* renewal token the workstation still holds.
HostRenews ==
    /\ Break = "LendsRenewal" /\ copy = tok /\ ws = "ok" /\ tok < N
    /\ ws' = "lost" /\ stolen' = TRUE /\ ended' = ended \union 1..tok
    /\ UNCHANGED <<tok, losses, sendVars, wire, hostVars, agent, cuts>>

-----------------------------------------------------------------------------

Next ==
    \/ Renew \/ Lose \/ LogIn \/ Send \/ Bound \/ Refused \/ GoesOn \/ HostRenews
    \/ \E t \in 1..N : End(t)
    \/ \E m \in wire : Drop(m) \/ Write(m) \/ CutWrite(m)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(RenewDue) /\ WF_vars(LogIn) /\ WF_vars(Send) /\ WF_vars(Bound)
    /\ WF_vars(\E m \in wire : Write(m)) /\ WF_vars(Refused) /\ WF_vars(GoesOn)

TypeOK ==
    /\ tok \in 1..N /\ ended \subseteq 1..N /\ ws \in {"ok", "lost"} /\ losses \in 0..1
    /\ stolen \in BOOLEAN /\ n \in 0..(N + Cuts) /\ inHand \in 0..n /\ sent \in 0..N
    /\ known \in 0..N /\ wire \subseteq [n : 1..n, t : 1..N]
    /\ copy \in Torn..N /\ mark \in 0..n /\ agent \in {"works", "waits", "lost"}
    /\ cuts \in 0..Cuts

\* Only the service ends the workstation's login, never a host's copy.
OnlyHereRenews == ~stolen

\* An agent whose copy ended is never lost, and no host's account is marked.
NeverLost == agent # "lost"

\* The host's file is a whole copy, or none.
Whole == copy # Torn

\* An older copy never replaces a newer one.
NeverOlder == [][copy' >= copy]_copy

\* What the workstation takes as there is there, or a newer one.
KnownIsThere == copy >= known

\* However the network cuts, the agent works again in the end, on a token the service takes.
WorksAgain == <>[](agent = "works" /\ Live(copy))

=============================================================================
