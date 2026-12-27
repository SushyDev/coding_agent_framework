------------------------------ MODULE HostDown ------------------------------
(***************************************************************************)
(* A host whose processes spent their restart budget, and the person who   *)
(* is asked to start them again (F-958). The host stays down until someone *)
(* starts it, so the prompt for it must not be missed, must not outlive    *)
(* that end, and its answer must start nothing but that end.               *)
(*                                                                         *)
(* Models Link.Hosts (`host`, `last`: in memory, each end with a number of *)
(* its own, its `at`), StuckLinks (`due`, `seen`: one check at a time,     *)
(* which reads the host and then writes), its rows in Watch (`row`:        *)
(* durable, one for each end, never opened again once passed), HostLinks'  *)
(* start (PageStarts, and Taken by an answer), and the `restarts` kind of  *)
(* Prompts, which is an open row read by one function, so it has no state  *)
(* of its own here.                                                        *)
(*                                                                         *)
(* Prompt.tla has the prompt's own rules: one answer, its claim in Acts,   *)
(* who may give it. There the prompt opens in the same step as the end,    *)
(* and there is one end. Here the ends are many and the row comes later.   *)
(*                                                                         *)
(* Left abstract: what ended and why, which is text; the budget itself,    *)
(* which is OTP's; and the host's own state. A host that is off or that    *)
(* nobody can reach is `running` here: its dials end, and none of the      *)
(* instance's processes does (Carrier.tla).                                *)
(*                                                                         *)
(* Fairness: the framework's steps happen, and so does a person's answer   *)
(* while the host is down. Nobody has to answer for a host that runs. An   *)
(* end, a start by the page, a busy store, a read that got no answer and   *)
(* the restarts happen or not.                                             *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    MaxEnds,      \* ends of the host's processes
    MaxFaults,    \* busy writes and reads with no answer, together
    MaxRestarts,  \* restarts of the instance and of the detector alone, together
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "SilentGiveUp",  \* an end is no row: it is only logged, as before F-958
    "CueOnly",       \* a check whose write met a busy store does not come again
    "PassUnread",    \* a row passes when the host starts or did not answer, not only when it runs
    "SameNumber",    \* two ends have one number, as two in one millisecond had
    "AnsweredOnly",  \* a row passes only by an answer, not by the page's start
    "AnyEnd"         \* an answer starts whatever end the host is at now
}

ASSUME Break \in Breaks

Ends == 1..MaxEnds

VARIABLES
    host,      \* starting, running, or ended
    last,      \* the number of the last end, 0 for none
    ends,      \* ghost: how many there were
    row,       \* n -> none, open, passed
    due,       \* a check of the detector is on its way: its start, a cue or its timer
    seen,      \* what the check under way read: [host, last], or None
    recorded,  \* that check has written its row, and passes the others next
    answer,    \* the end that an answer on its way names, 0 for none
    wrong,     \* ghost: an answer started an end that it did not name
    faults, restarts

vars == <<host, last, ends, row, due, seen, recorded, answer, wrong, faults, restarts>>

None == [host |-> "none", last |-> 0]

Init ==
    /\ host = "starting" /\ last = 0 /\ ends = 0
    /\ row = [n \in Ends |-> "none"]
    /\ due = TRUE /\ seen = None /\ recorded = FALSE
    /\ answer = 0 /\ wrong = FALSE /\ faults = 0 /\ restarts = 0

\* The host's processes ended for good: from `running` past the budget, or they could not start.
\* The end has a number greater than the last one's, and the detector is cued.
Down ==
    /\ ends < MaxEnds
    /\ host' = "ended"
    /\ ends' = ends + 1
    /\ last' = IF Break = "SameNumber" /\ last > 0 THEN last ELSE ends + 1
    /\ due' = TRUE

Up == host' = "running" /\ due' = TRUE /\ UNCHANGED <<last, ends>>

End ==
    /\ host = "running" /\ Down
    /\ UNCHANGED <<row, seen, recorded, answer, wrong, faults, restarts>>

\* Link.Hosts starts its hosts, each after the instance's own start.
Starts ==
    /\ host = "starting" /\ (Up \/ Down)
    /\ UNCHANGED <<row, seen, recorded, answer, wrong, faults, restarts>>

\* A person starts it on the page: start_host_link/3 names the end that it read.
PageStarts ==
    /\ host = "ended" /\ (Up \/ Down)
    /\ UNCHANGED <<row, seen, recorded, answer, wrong, faults, restarts>>

\* A person answers an open prompt. The answer is on its way, and names the prompt's end.
Answers ==
    /\ answer = 0
    /\ \E n \in Ends : row[n] = "open" /\ answer' = n
    /\ UNCHANGED <<host, last, ends, row, due, seen, recorded, wrong, faults, restarts>>

\* Link.Hosts takes it only for the end that the host is at. Any other is refused by name, and the
\* row stays until a check passes it. Under AnsweredOnly the answer passes the row, and nothing
\* else does.
Taken ==
    /\ answer # 0
    /\ IF host = "ended" /\ (answer = last \/ Break = "AnyEnd")
       THEN (Up \/ Down) /\ wrong' = (wrong \/ answer # last)
       ELSE UNCHANGED <<host, last, ends, due, wrong>>
    /\ row' = IF Break = "AnsweredOnly" THEN [row EXCEPT ![answer] = "passed"] ELSE row
    /\ answer' = 0
    /\ UNCHANGED <<seen, recorded, faults, restarts>>

\* A check answers every cue before it. What it read may be old by the time it writes.
Reads ==
    /\ due /\ seen = None
    /\ seen' = [host |-> host, last |-> last]
    \* `starting` settles nothing, so the check comes again.
    /\ due' = (host = "starting")
    /\ UNCHANGED <<host, last, ends, row, recorded, answer, wrong, faults, restarts>>

\* The host did not answer in time.
Unread ==
    /\ due /\ seen = None /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ seen' = IF Break = "PassUnread" THEN [host |-> "starting", last |-> 0] ELSE None
    /\ due' = (Break # "PassUnread")
    /\ UNCHANGED <<host, last, ends, row, recorded, answer, wrong, restarts>>

\* The end's row, once: a row that passed is never opened again.
Records ==
    /\ seen # None /\ ~recorded
    /\ row' = IF seen.host = "ended" /\ row[seen.last] = "none" /\ Break # "SilentGiveUp"
              THEN [row EXCEPT ![seen.last] = "open"] ELSE row
    /\ recorded' = TRUE
    /\ UNCHANGED <<host, last, ends, due, seen, answer, wrong, faults, restarts>>

\* ... and then every other open row passes, but for a host that is starting.
Stays(n) ==
    \/ Break = "AnsweredOnly"
    \/ seen.host = "starting" /\ Break # "PassUnread"
    \/ seen.host = "ended" /\ n = seen.last

Passes ==
    /\ seen # None /\ recorded
    /\ row' = [n \in Ends |-> IF row[n] = "open" /\ ~Stays(n) THEN "passed" ELSE row[n]]
    /\ seen' = None /\ recorded' = FALSE
    /\ UNCHANGED <<host, last, ends, due, answer, wrong, faults, restarts>>

\* Either write met a busy store: the check ends, and comes again.
Busy ==
    /\ seen # None /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ seen' = None /\ recorded' = FALSE
    /\ due' = (due \/ Break # "CueOnly")
    /\ UNCHANGED <<host, last, ends, row, answer, wrong, restarts>>

\* The detector alone starts again. Its start is a check.
DetectorRestarts ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ due' = TRUE /\ seen' = None /\ recorded' = FALSE
    /\ UNCHANGED <<host, last, ends, row, answer, wrong, faults>>

\* The instance starts again: every host with a new budget, the calls gone, the rows kept.
InstanceRestarts ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ host' = "starting" /\ answer' = 0
    /\ due' = TRUE /\ seen' = None /\ recorded' = FALSE
    /\ UNCHANGED <<last, ends, row, wrong, faults>>

Next ==
    \/ End \/ Starts \/ PageStarts \/ Answers \/ Taken
    \/ Reads \/ Unread \/ Records \/ Passes \/ Busy
    \/ DetectorRestarts \/ InstanceRestarts

Fairness ==
    /\ WF_vars(Starts) /\ WF_vars(host = "ended" /\ Answers) /\ WF_vars(Taken)
    /\ WF_vars(Reads) /\ WF_vars(Records) /\ WF_vars(Passes)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
TypeOK ==
    /\ host \in {"starting", "running", "ended"}
    /\ last \in 0..MaxEnds /\ ends \in 0..MaxEnds
    /\ row \in [Ends -> {"none", "open", "passed"}]
    /\ due \in BOOLEAN /\ recorded \in BOOLEAN /\ wrong \in BOOLEAN
    /\ answer \in 0..MaxEnds /\ faults \in 0..MaxFaults /\ restarts \in 0..MaxRestarts

\* An answer starts only the end that its prompt named.
OnlyNamed == ~wrong

\* A prompt is for an end that was.
NoneInvented == \A n \in Ends : row[n] # "none" => n <= last

\* A host that is down has its prompt, unless it is started first.
Asked == \A n \in Ends :
    (host = "ended" /\ last = n) ~> (row[n] = "open" \/ host # "ended" \/ last # n)

\* So it does not stay down with nobody asked.
StartedAgain == host = "ended" ~> host # "ended"

\* No prompt outlives its end, whoever started the host.
Closes == \A n \in Ends : row[n] = "open" ~> row[n] = "passed"

=============================================================================
