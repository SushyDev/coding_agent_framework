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
(* 8. A host tells each wait for a login once, as a fact, and a host that  *)
(*    is set up again tells its own. The fact clears what the workstation  *)
(*    knows to be there. So the same copy goes again, once for each fact.  *)
(* 9. The answer of a send from before such a fact says nothing: the copy  *)
(*    it speaks of may be gone (unit 4).                                   *)
(*                                                                         *)
(* Models CodingAgentFramework.Logins.Lent (the copy and its write on the  *)
(* host), Logins.Lender (the sends and the renewal), and the `lent:` of    *)
(* CodingAgentFramework.Logins (the wait). The agent's new turn after its  *)
(* wait, and rules 8 and 9 in Logins.Hosts and Logins.Lender, do not exist *)
(* yet.                                                                    *)
(*                                                                         *)
(* What it abstracts. One account, one host, one agent. Tokens are numbers *)
(* in the order they were made. Any token but the last may end at any      *)
(* time, so also at the moment its renewal is made, which the service may  *)
(* do. How long before its end a token is renewed is not modeled. Nor is a *)
(* workstation whose store is lost, and with it the last number: the       *)
(* program's refusal then names the number it keeps. A read of the login   *)
(* while Claude Code writes it is no whole login, and is read again. That  *)
(* each fact crosses once is Link.tla's: here it only comes late.          *)
(*                                                                         *)
(* Fairness: the workstation, the network and the host go on, and a person *)
(* logs in again after a loss. A cut, a token's end, a loss and a host set *)
(* up again get none.                                                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_LentLogin_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    N,     \* the tokens there may be, one after another
    Cuts,  \* how often the network may cut a send or its answer
    Loss,  \* TRUE: the service may end the workstation's own login, once
    Wipes, \* how often the host may be set up again, its files and its store gone
    Break  \* "none", or the rule removed (see Breaks)

Breaks == {
    "none",
    "LendsRenewal", \* the copy holds the renewal token, so the host renews
    "NoRenewal",    \* with no session on the workstation, nothing renews
    "InPlace",      \* the program writes over the copy, so a cut leaves half of one
    "OldReplaces",  \* the program compares no number
    "TrustsSend",   \* a send with no answer is taken as done
    "MarksLost",    \* a turn on an ended copy marks the account lost there
    "NoWake",       \* a new copy wakes no agent that waits
    "KeepsHash",    \* a host's fact clears nothing
    "OldAnswer",    \* the answer of a send from before the fact counts
    "ClearsAlways"  \* the same copy goes for as long as the agent waits
}

ASSUME N \in Nat \ {0} /\ Cuts \in Nat /\ Loss \in BOOLEAN /\ Wipes \in Nat /\ Break \in Breaks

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
    heard,   \* the host's facts applied so far
    began,   \* `heard` as the last send began
    same,    \* ghost: the sends of the workstation's token
    wire,    \* the sends whose program has not run yet: [n, t]
    answer,  \* the token in the answer under way to the send in hand, or 0
    facts,   \* the host's facts not applied yet
    copy,    \* the token of the host's copy, 0 for none, or Torn
    mark,    \* the highest number the host's program saw
    agent,   \* "works", "waits" or "lost"
    wipes,   \* how often the host was set up again
    cuts     \* the cuts so far

wsVars == <<tok, ws, losses, stolen>>
sendVars == <<n, inHand, sent, known, heard, began>>
hostVars == <<copy, mark>>
netVars == <<wire, answer, facts>>
vars == <<wsVars, ended, sendVars, same, netVars, hostVars, agent, wipes, cuts>>

Init ==
    /\ tok = 1 /\ ended = {} /\ ws = "ok" /\ losses = 0 /\ stolen = FALSE
    /\ n = 0 /\ inHand = 0 /\ sent = 0 /\ known = 0 /\ heard = 0 /\ began = 0 /\ same = 0
    /\ wire = {} /\ answer = 0 /\ facts = 0
    /\ copy = 0 /\ mark = 0 /\ agent = "waits" /\ wipes = 0 /\ cuts = 0

Live(t) == t \in 1..N /\ t \notin ended

-----------------------------------------------------------------------------
\* The workstation's login.

\* A session of the workstation renews, or the workstation itself for a token that nears its end.
Renew ==
    /\ ws = "ok" /\ tok < N
    /\ tok' = tok + 1 /\ same' = 0
    /\ UNCHANGED <<ended, ws, losses, stolen, sendVars, netVars, hostVars, agent, wipes, cuts>>

\* The renewal the workstation owes: its token is over, and no session there asked for a new one.
RenewDue == Break # "NoRenewal" /\ tok \in ended /\ Renew

End(t) ==
    /\ t \in 1..tok /\ t < N /\ t \notin ended
    /\ ended' = ended \union {t}
    /\ UNCHANGED <<wsVars, sendVars, same, netVars, hostVars, agent, wipes, cuts>>

Lose ==
    /\ Loss /\ ws = "ok" /\ losses = 0 /\ tok < N
    /\ ws' = "lost" /\ losses' = 1 /\ ended' = ended \union 1..tok
    /\ UNCHANGED <<tok, stolen, sendVars, same, netVars, hostVars, agent, wipes, cuts>>

\* A person logs in on the workstation.
LogIn ==
    /\ ws = "lost"
    /\ ws' = "ok" /\ tok' = tok + 1 /\ same' = 0
    /\ UNCHANGED <<ended, losses, stolen, sendVars, netVars, hostVars, agent, wipes, cuts>>

-----------------------------------------------------------------------------
\* The send. One at a time, so the numbers are in the order the tokens were read.

Send ==
    /\ ws = "ok" /\ inHand = 0
    /\ known # tok \/ (Break = "ClearsAlways" /\ agent = "waits")
    /\ n' = n + 1 /\ inHand' = n + 1 /\ sent' = tok /\ began' = heard
    /\ same' = same + 1
    /\ wire' = wire \union {[n |-> n + 1, t |-> tok]}
    /\ UNCHANGED <<wsVars, ended, known, heard, answer, facts, hostVars, agent, wipes, cuts>>

\* The program's answer reaches the workstation while that still waits.
Answered ==
    /\ inHand # 0 /\ answer # 0
    /\ inHand' = 0 /\ answer' = 0
    /\ known' = IF began = heard \/ Break = "OldAnswer" THEN answer ELSE known
    /\ UNCHANGED <<wsVars, ended, n, sent, heard, began, same, wire, facts, hostVars, agent, wipes,
                   cuts>>

\* The bound of the send passes with no answer. Its program may still run later, or its answer is
\* lost, which is a cut.
Bound ==
    /\ inHand # 0
    /\ IF answer # 0 \/ \E m \in wire : m.n = inHand
         THEN cuts < Cuts /\ cuts' = cuts + 1
         ELSE cuts' = cuts
    /\ inHand' = 0 /\ answer' = 0
    /\ known' = IF Break = "TrustsSend" THEN sent ELSE known
    /\ UNCHANGED <<wsVars, ended, n, sent, heard, began, same, wire, facts, hostVars, agent, wipes>>

\* A host's fact: its agent waits for a login. What was known to be there is known no more.
Hears ==
    /\ facts > 0 /\ facts' = facts - 1 /\ heard' = heard + 1
    /\ known' = IF Break = "KeepsHash" THEN known ELSE 0
    /\ UNCHANGED <<wsVars, ended, n, inHand, sent, began, same, wire, answer, hostVars, agent, wipes,
                   cuts>>

\* The program of a send never runs.
Drop(m) ==
    /\ cuts < Cuts /\ cuts' = cuts + 1
    /\ wire' = wire \ {m}
    /\ UNCHANGED <<wsVars, ended, sendVars, same, answer, facts, hostVars, agent, wipes>>

Takes(m) == Break = "OldReplaces" \/ m.n >= mark

\* The program runs, and answers when the workstation still waits for it.
Write(m) ==
    /\ wire' = wire \ {m}
    /\ IF Takes(m) THEN copy' = m.t /\ mark' = m.n ELSE UNCHANGED hostVars
    /\ answer' = IF inHand = m.n THEN m.t ELSE answer
    /\ UNCHANGED <<wsVars, ended, sendVars, same, facts, agent, wipes, cuts>>

\* The program is cut: its input, or itself between keeping the number and renaming the copy. The
\* file under another name is left and never read.
CutWrite(m) ==
    /\ cuts < Cuts /\ cuts' = cuts + 1
    /\ wire' = wire \ {m}
    /\ copy' = IF Break = "InPlace" /\ Takes(m) THEN Torn ELSE copy
    /\ mark' \in IF Takes(m) THEN {mark, m.n} ELSE {mark}
    /\ UNCHANGED <<wsVars, ended, sendVars, same, answer, facts, agent, wipes>>

-----------------------------------------------------------------------------
\* The host.

\* A turn that needs the service finds no token there that it takes. The wait is told.
Refused ==
    /\ agent = "works" /\ ~Live(copy)
    /\ agent' = IF Break = "MarksLost" THEN "lost" ELSE "waits"
    /\ facts' = facts + 1
    /\ UNCHANGED <<wsVars, ended, sendVars, same, wire, answer, hostVars, wipes, cuts>>

\* "NoWake" keeps only the start of the first agent, on the first copy.
GoesOn ==
    /\ Break # "NoWake" \/ mark = 1
    /\ agent = "waits" /\ Live(copy)
    /\ agent' = "works"
    /\ UNCHANGED <<wsVars, ended, sendVars, same, netVars, hostVars, wipes, cuts>>

\* The host is set up again: its copy, its number and its store are gone, and its new store tells
\* that the account has no login. A program sent before may still run.
Wipe ==
    /\ wipes < Wipes /\ wipes' = wipes + 1
    /\ copy' = 0 /\ mark' = 0 /\ agent' = "waits" /\ facts' = facts + 1
    /\ UNCHANGED <<wsVars, ended, sendVars, same, wire, answer, cuts>>

\* With the renewal token in its copy, Claude Code renews on the host, and the service ends the
\* renewal token the workstation still holds.
HostRenews ==
    /\ Break = "LendsRenewal" /\ copy = tok /\ ws = "ok" /\ tok < N
    /\ ws' = "lost" /\ stolen' = TRUE /\ ended' = ended \union 1..tok
    /\ UNCHANGED <<tok, losses, sendVars, same, netVars, hostVars, agent, wipes, cuts>>

-----------------------------------------------------------------------------

Next ==
    \/ Renew \/ Lose \/ LogIn \/ Send \/ Answered \/ Bound \/ Hears \/ Refused \/ GoesOn \/ Wipe
    \/ HostRenews
    \/ \E t \in 1..N : End(t)
    \/ \E m \in wire : Drop(m) \/ Write(m) \/ CutWrite(m)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(RenewDue) /\ WF_vars(LogIn) /\ WF_vars(Send) /\ WF_vars(Answered) /\ WF_vars(Bound)
    /\ WF_vars(Hears) /\ WF_vars(\E m \in wire : Write(m)) /\ WF_vars(Refused) /\ WF_vars(GoesOn)

TypeOK ==
    /\ tok \in 1..N /\ ended \subseteq 1..N /\ ws \in {"ok", "lost"} /\ losses \in 0..1
    /\ stolen \in BOOLEAN /\ n \in 0..(N + Cuts + heard) /\ inHand \in 0..n /\ sent \in 0..N
    /\ known \in 0..N /\ wire \subseteq [n : 1..n, t : 1..N] /\ answer \in 0..N
    /\ heard \in 0..(N + Wipes) /\ began \in 0..heard /\ facts \in 0..(N + Wipes)
    /\ copy \in Torn..N /\ mark \in 0..n /\ agent \in {"works", "waits", "lost"}
    /\ wipes \in 0..Wipes /\ cuts \in 0..Cuts

\* Only the service ends the workstation's login, never a host's copy.
OnlyHereRenews == ~stolen

\* An agent whose copy ended is never lost, and no host's account is marked.
NeverLost == agent # "lost"

\* The host's file is a whole copy, or none.
Whole == copy # Torn

\* An older copy never replaces a newer one. A host set up again has none.
NeverOlder == [][wipes' = wipes => copy' >= copy]_vars

\* What the workstation takes as there is there, or a newer one, or a fact comes that corrects it.
KnownIsThere == copy >= known \/ facts > 0

\* The same copy goes once, and once more at most for each fact and each cut.
FewSends == same <= 1 + heard + cuts

\* However the network cuts, the agent works again in the end, on a token the service takes.
WorksAgain == <>[](agent = "works" /\ Live(copy))

=============================================================================
