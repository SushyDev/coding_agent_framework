----------------------------- MODULE Reconnect -----------------------------
(***************************************************************************)
(* An agent's MCP client across a restart of the framework's endpoint      *)
(* (F-720, then F-720b).                                                   *)
(*                                                                         *)
(* The endpoint keeps no MCP session, so the client has no session to     *)
(* lose. What it does lose is its own state. Claude Code 2.1.322 counts   *)
(* refused requests in a row; at the third it closes its transport and    *)
(* tries to connect again on its own: five tries with a growing wait,     *)
(* then up to eight more in the background, the first 28 s later. A      *)
(* background try can bring the client back alone: measured, one did so   *)
(* 94 s after a 71 s gap. The tries are more than F-720 read, and still   *)
(* bounded. As the bundle reads (not measured), after the last refused    *)
(* one the server is failed, its tools gone, and nothing tries again      *)
(* until `/mcp reconnect` is typed. A restart longer than all of those    *)
(* tries so leaves the agent with no framework tools until a person types *)
(* it. MaxTries stands for all the client's own tries.                    *)
(*                                                                         *)
(* The fix types it for the person. A part of its own starts after the    *)
(* endpoint's listener, last in the tree, so a restart of either starts   *)
(* it again. At its start every live interactive agent is due. At each    *)
(* cue it tries each due agent with no try under way, a few at a time in  *)
(* the code (one agent here): the write goes only into an idle turn with  *)
(* an empty box, checked in the one step that                             *)
(* types (the empty box is the Inlet's check, left inside "idle" here).   *)
(* A refused try typed nothing, and the agent stays due. A typed one      *)
(* reads its result line, and the agent is no longer due. One whose       *)
(* result line never shows is unknown and is never typed again by that   *)
(* part.                                                                   *)
(*                                                                         *)
(* F-720b: the command is `/mcp reconnect all`. It tries only the servers *)
(* that are not connected, so a connected client is left alone and a call *)
(* open on it is not cut: its result is "none needed", which settles the  *)
(* try. By name (`/mcp reconnect caf`, F-781) the command reconnects even  *)
(* a connected client, and its Enter cuts every call open on it. A call   *)
(* may open at any time, a background agent's in an idle turn too         *)
(* (`Reload.tla`'s `CallOpens`), so no check before the Enter could keep  *)
(* that safe; `all` needs none. A release whose reading has no wording of *)
(* the command (`Worded` FALSE) is refused `unknown_command` with nothing *)
(* typed, and that refusal settles the try.                                *)
(*                                                                         *)
(* One agent, and one call open at most on its client, which is enough to *)
(* cut. A held socket (`parts`' `fd`) makes a call wait instead of being  *)
(* refused; the model takes the worse case, a port that refuses.          *)
(*                                                                         *)
(* Models these parts of CodingAgentFramework:                             *)
(*   Reconnects   the due agents, the try at a cue, one at a time each;   *)
(*   Mailbox      `reconnect_mcp/4` with `:all`: the turn read in the     *)
(*                write's step;                                            *)
(*   Inlet        `reconnect_mcp/4`: `/mcp reconnect all` typed into an   *)
(*                idle turn with an empty box, the result line read,       *)
(*                unknown past its bound, `unknown_command` for a release  *)
(*                with no wording;                                         *)
(*   CodingAgentFramework  the tree's order: `mcp_http`, then the part,   *)
(*                last.                                                    *)
(* And, as the environment, Claude Code's HTTP MCP client as the 2.1.322  *)
(* bundle reads (F-720's build note).                                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Reconnect_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxRestarts, \* restarts of the endpoint over the run
    MaxErrors,   \* refused requests in a row before the client closes (3 on 2.1.322)
    MaxTries,    \* the client's own tries after it closes (5, then up to 8 more, on 2.1.322)
    Worded,      \* the release's reading has a wording of `/mcp reconnect`
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoReconnect",       \* no part: a failed client stays failed (the design before F-720)
    "TypeRunning",       \* the write is not checked against a running turn
    "BeforeListener",    \* the part starts before the listener serves
    "Retype",            \* an unknown write leaves the agent due, and is typed again
    "ReconnectConnected" \* the command reconnects a connected client too, as by name
}

ASSUME MaxRestarts \in Nat /\ MaxErrors \in Nat \ {0} /\ MaxTries \in Nat \ {0}
ASSUME Worded \in BOOLEAN /\ Break \in Breaks

VARIABLES
    up,       \* the endpoint's listener serves
    part,     \* the part runs
    client,   \* the agent's MCP client: "connected", "closed" (its own tries), "failed"
    errors,   \* its refused requests in a row
    tries,    \* its own tries since it closed
    turn,     \* the agent's turn: "running" or "idle"
    open,     \* a call is open on the client's connection, its answer not yet written
    due,      \* the part holds the agent due
    write,    \* the part's write: "none", "typing", or how it settled
    into,     \* the turn the last write was typed into: "none", "idle", "running"
    typed,    \* writes typed since the part started
    cut,      \* ghost: a write's Enter cut a call open on a connected client
    restarts

vars == <<up, part, client, errors, tries, turn, open, due, write, into, typed, cut, restarts>>

Settled == {"ok", "none_needed", "failed", "unknown", "unknown_command"}

TypeOK ==
    /\ up \in BOOLEAN /\ part \in BOOLEAN /\ due \in BOOLEAN
    /\ open \in BOOLEAN /\ cut \in BOOLEAN
    /\ client \in {"connected", "closed", "failed"}
    /\ errors \in 0..(MaxErrors - 1)
    /\ tries \in 0..(MaxTries - 1)
    /\ turn \in {"running", "idle"}
    /\ write \in {"none", "typing"} \cup Settled
    /\ into \in {"none", "idle", "running"}
    /\ typed \in 0..2
    /\ restarts \in 0..MaxRestarts
    /\ open => client = "connected"

Init ==
    /\ up = TRUE /\ part = TRUE /\ client = "connected" /\ errors = 0 /\ tries = 0
    /\ turn = "idle" /\ open = FALSE /\ due = FALSE /\ write = "none" /\ into = "none"
    /\ typed = 0 /\ cut = FALSE /\ restarts = 0

\* The command leaves this client alone: `all` tries only a server that is not connected.
Leaves == client = "connected" /\ Break # "ReconnectConnected"

\* The agent calls a tool in its turn. A served call clears the count; a refused one adds to
\* it, and the one that reaches MaxErrors closes the transport, which starts the client's tries
\* and ends any call open on it.
Call ==
    /\ client = "connected" /\ turn = "running"
    /\ IF up
          THEN errors' = 0 /\ UNCHANGED <<client, tries, open>>
          ELSE IF errors + 1 >= MaxErrors
                  THEN errors' = 0 /\ client' = "closed" /\ tries' = 0 /\ open' = FALSE
                  ELSE errors' = errors + 1 /\ UNCHANGED <<client, tries, open>>
    /\ UNCHANGED <<up, part, turn, due, write, into, typed, cut, restarts>>

\* A call opens on the connection while the listener serves, at any time: a background
\* agent's runs in an idle turn too.
CallOpens ==
    /\ up /\ client = "connected" /\ ~open /\ open' = TRUE
    /\ UNCHANGED <<up, part, client, errors, tries, turn, due, write, into, typed, cut, restarts>>

CallAnswered ==
    /\ open /\ open' = FALSE
    /\ UNCHANGED <<up, part, client, errors, tries, turn, due, write, into, typed, cut, restarts>>

\* One of the client's own tries: it connects when the listener serves. After its last refused
\* try the server is failed, and the client never tries again by itself.
Retry ==
    /\ client = "closed"
    /\ IF up
          THEN client' = "connected" /\ tries' = 0
          ELSE IF tries + 1 >= MaxTries
                  THEN client' = "failed" /\ tries' = 0
                  ELSE tries' = tries + 1 /\ UNCHANGED client
    /\ UNCHANGED <<up, part, errors, turn, open, due, write, into, typed, cut, restarts>>

TurnEnds ==
    /\ turn = "running" /\ turn' = "idle"
    /\ UNCHANGED <<up, part, client, errors, tries, open, due, write, into, typed, cut, restarts>>

\* A message or a person starts a turn. Not while the part's write holds the box: the `Inlet`
\* types for every session of its host in one queue, and the reload's pass left no waiter.
TurnStarts ==
    /\ turn = "idle" /\ write # "typing" /\ turn' = "running"
    /\ UNCHANGED <<up, part, client, errors, tries, open, due, write, into, typed, cut, restarts>>

\* The listener stops: the node's restart, or the listener's own. The part stops with it
\* (`:rest_for_one`), and a write under way is cut: whether its keys went is unknown, and a
\* command that ran now would find no listener. A call open then loses its answer to the
\* restart, not to a write.
Restart ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ part' = FALSE /\ due' = FALSE /\ open' = FALSE
    /\ restarts' = restarts + 1
    /\ IF write = "typing"
          THEN /\ write' = "unknown"
               /\ \/ /\ ~Leaves
                     /\ client' = "failed" /\ errors' = 0 /\ tries' = 0
                     /\ cut' = (cut \/ open)
                  \/ UNCHANGED <<client, errors, tries, cut>>
          ELSE UNCHANGED <<write, client, errors, tries, cut>>
    /\ UNCHANGED <<turn, into, typed>>

Start ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<part, client, errors, tries, turn, open, due, write, into, typed, cut,
                   restarts>>

\* The part starts after the listener, its place in the tree: the agent, live, is due.
PartStart ==
    /\ ~part /\ (up \/ Break = "BeforeListener")
    /\ part' = TRUE /\ due' = (Break # "NoReconnect") /\ write' = "none" /\ typed' = 0
    /\ UNCHANGED <<up, client, errors, tries, turn, open, into, cut, restarts>>

\* A try at a cue, one at a time: typed only into an idle turn, read in the step that types.
\* A running turn refuses it with nothing typed, so it is no step here, and the agent stays due.
Type ==
    /\ part /\ due /\ Worded /\ write # "typing" /\ typed < 2
    /\ (turn = "idle" \/ Break = "TypeRunning")
    /\ write' = "typing" /\ into' = turn /\ typed' = typed + 1
    /\ UNCHANGED <<up, part, client, errors, tries, turn, open, due, cut, restarts>>

\* A release with no wording of the command: refused `unknown_command` with nothing typed, and
\* that settles the try.
Unworded ==
    /\ part /\ due /\ ~Worded /\ write # "typing"
    /\ write' = "unknown_command" /\ due' = FALSE
    /\ UNCHANGED <<up, part, client, errors, tries, turn, open, into, typed, cut, restarts>>

\* What the command does once it runs: a connected client is left alone, with any call open on
\* it; any other connects when the listener serves and is failed otherwise. Under
\* ReconnectConnected a connected client is reconnected too, and its open call is cut.
Runs(result) ==
    IF Leaves
       THEN /\ result = "none_needed"
            /\ UNCHANGED <<client, errors, tries, open, cut>>
       ELSE /\ result = IF up THEN "ok" ELSE "failed"
            /\ client' = IF up THEN "connected" ELSE "failed"
            /\ errors' = 0 /\ tries' = 0
            /\ cut' = (cut \/ open) /\ open' = FALSE

\* The command runs and its result line is read: the agent is no longer due.
Result ==
    /\ part /\ write = "typing"
    /\ \E result \in Settled : Runs(result) /\ write' = result
    /\ due' = FALSE
    /\ UNCHANGED <<up, part, turn, into, typed, restarts>>

\* No result line within its bound: unknown. The command may have run. The agent is no longer
\* due, so this part never types it again.
NoResult ==
    /\ part /\ write = "typing"
    /\ write' = "unknown" /\ due' = (Break = "Retype")
    /\ \/ \E result \in Settled : Runs(result)
       \/ UNCHANGED <<client, errors, tries, open, cut>>
    /\ UNCHANGED <<up, part, turn, into, typed, restarts>>

Next ==
    \/ Call \/ CallOpens \/ CallAnswered \/ Retry \/ TurnEnds \/ TurnStarts
    \/ Restart \/ Start \/ PartStart \/ Type \/ Unworded \/ Result \/ NoResult

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Retry) /\ WF_vars(TurnEnds) /\ WF_vars(Start) /\ WF_vars(PartStart)
    /\ WF_vars(Result) /\ WF_vars(Unworded)
    \* A turn ends again and again, and each end is a cue: a try finds it idle.
    /\ SF_vars(Type)

\* No reconnect is typed into a running turn.
IntoIdle == into # "running"

\* A part types the command at most once for an agent: an unknown one is not typed again.
AtMostOnce == typed <= 1

\* The command is typed only while the listener serves, so it never fails the client itself.
TypedWhileUp == write = "typing" => up

\* No write cuts a call open on a connected client.
NoneCut == ~cut

\* A release with no wording of the command gets nothing typed.
NothingUnworded == ~Worded => typed = 0

\* Once the restarts are over, the client is connected again, or the one write that could do it
\* is recorded unknown: no person is needed for either.
Recovered == <>[](client = "connected" \/ write = "unknown")

\* Each try the part holds due settles, or the part stops.
Settles == [](part /\ due => <>(~due \/ ~part))

=============================================================================
