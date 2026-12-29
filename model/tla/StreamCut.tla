----------------------------- MODULE StreamCut -----------------------------
(***************************************************************************)
(* An event log that becomes shorter than the offset Stream stored (F-974):*)
(* Stream.tla, where the log may lose its end once.                        *)
(*                                                                         *)
(* The offset is synced with its row, and the log is not. So a loss of     *)
(* power can take the log's end, and a person can cut the file. A resumed  *)
(* process appends to what is left. Read on from the old offset, its       *)
(* events below it would never be handled.                                 *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Stream       the look at the place each read starts from, and a       *)
(*                follow again after the place is gone (FollowsCut);       *)
(*   Stream.Fold  the offset it sets then;                                 *)
(*   Delegates    the stops: a plain one, and a forced one (StopForced).   *)
(*                                                                         *)
(* It extends Stream.tla and changes nothing in it. The rules:             *)
(*                                                                         *)
(* 1. The place of a row is its offset in the log. It is gone once the log *)
(*    ended before it. A read sees that by the byte before the offset,     *)
(*    which is a newline as long as the place stands. So it is seen also   *)
(*    after the log grew past the offset again.                            *)
(* 2. A read takes no event from a log whose place is gone. While the      *)
(*    process lives, the row's outcome stays unknown (CutIsRead).          *)
(* 3. Once the process is gone, such a log counts as read to its end, so   *)
(*    its exit is seen, and settles the row's messages as any exit does.   *)
(* 4. A follow again sets the offset to the log's end, not to the old one  *)
(*    (KeepOffset), and not to the start (FromStart), whose events were    *)
(*    handled.                                                             *)
(* 5. An end reads the log first, so none is marked while the place is     *)
(*    gone. A forced stop alone takes that read's unknown as an answer. It *)
(*    ends the process by a signal, which waits for no turn (StopReads).   *)
(*                                                                         *)
(* handled[i] = -1 says that a follow again passed event i over, unread.   *)
(* That can happen only after a cut under a live process: what a loss of   *)
(* power leaves below the offset was handled.                              *)
(*                                                                         *)
(* Left abstract: the look itself, so another byte or another file that    *)
(* has a newline there by chance; the end a log loses after the offset,    *)
(* which nobody can see (the loss is a step here, and Stream reads on);    *)
(* and what else a loss of power takes. The transcript stays whole here,   *)
(* and so do the spool's files, which StreamLink.tla's PowerOff takes.     *)
(*                                                                         *)
(* After a person cut the log of a live process, an event it lost is never *)
(* read. A message or a request may wait for it until the process exits.   *)
(* So StreamCut_Person checks one property over time, EndsWhenForced. The  *)
(* forced stop of a process whose log was not cut is not modeled here. A   *)
(* cut inside a line also joins the live process's next event to what is   *)
(* left of that line, so that configuration does not check NoJoinedEvent.  *)
(*                                                                         *)
(* CutBreak: "none" is the design. Every other value removes one rule and  *)
(* has a Break_StreamCut_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Stream

CONSTANTS
    By,        \* who takes the log's end: "power" or "person"
    CutBreak   \* "none", or the rule removed (see CutBreaks)

CutBreaks == {
    "none",
    "KeepOffset",  \* a follow again keeps the offset past the log's end
    "FromStart",   \* a follow again reads the log from its start
    "CutIsRead",   \* a read goes on once the log is longer than the offset again
    "StopReads"    \* a forced stop too waits for a read of the log
}

ASSUME By \in {"power", "person"} /\ CutBreak \in CutBreaks /\ Break = "none"

VARIABLES
    forced, \* memory: a forced stop is asked, and has not ended the process yet
    place   \* "whole": nothing lost yet; "gone": the log ended before the offset, with no
            \* process; "cut": the same, under a live one; "after": lost, and the place stands

cvars == <<vars, place, forced>>

Gone == place \in {"gone", "cut"}

CInit == Init /\ place = "whole" /\ forced = FALSE

-----------------------------------------------------------------------------

\* The log keeps its first n lines, and maybe a part of the next one.
Keeps(n) ==
    /\ log' = SubSeq(log, 1, n) /\ handled' = SubSeq(handled, 1, n)
    /\ place' = IF n >= offset THEN "after" ELSE IF alive' THEN "cut" ELSE "gone"

\* The host loses its power: every process ends, the claim commands too.
PowerLost ==
    /\ By = "power" /\ place = "whole"
    /\ alive' = FALSE /\ pipe' = <<>> /\ tail' = None
    /\ req' = [r \in Reqs |-> IF req[r] = "pending" THEN "gone" ELSE req[r]]
    /\ \E n \in 0..Len(log) :
         /\ Keeps(n)
         /\ cutEnd' \in IF n < Len(log) THEN BOOLEAN ELSE {cutEnd \/ tail # None}
    /\ cat' = [l \in Lines |-> IF cat[l] = "none" THEN "none" ELSE "done"]
    /\ up' = FALSE /\ mine' = {} /\ telling' = FALSE /\ hand' = {} /\ forced' = FALSE
    /\ UNCHANGED <<lives, fifos, turn, heard, turns, ansTaken, spool, cfifo, aspool, restarts, resumes,
                   offset, idle, seen, gone, row, gen, hold, report, ending, reading, wmem, begun, undo,
                   written, awritten, partialRead, malformed, dwrong, wrong, endCut, endEarly,
                   endLost, joined>>

\* A person cuts the file, while the process lives or after it. The process
\* appends, so its next event goes to the new end.
PersonCuts ==
    /\ By = "person" /\ place = "whole"
    /\ \E n \in 0..(Len(log) - 1) : alive' = alive /\ Keeps(n)
    /\ cutEnd' \in BOOLEAN
    /\ UNCHANGED <<lives, fifos, turn, pipe, tail, heard, turns, req, ansTaken, disk, fw, written,
                   awritten, partialRead, malformed, dwrong, wrong, endCut, endEarly, endLost,
                   joined, forced>>

ReadsOn == ~Gone \/ CutBreak = "CutIsRead"

\* Stream's steps. While the place is gone: no read, no end, no plain follow
\* again. A forced stop is over once its process is.
Follows ==
    /\ Next /\ UNCHANGED place
    /\ offset' # offset => ReadsOn
    /\ ending = "none" /\ ending' # "none" => ~Gone
    /\ resumes' # resumes => ~Gone
    /\ forced' = (forced /\ up' /\ alive')

\* The operator forces a stop of a process whose log was cut.
StopForced ==
    /\ up /\ alive /\ place = "cut" /\ ~forced /\ forced' = TRUE
    /\ UNCHANGED <<vars, place>>

\* SIGTERM, whatever its turn does.
StopEnds ==
    /\ up /\ alive /\ forced /\ (~Gone \/ CutBreak # "StopReads")
    /\ Die /\ forced' = FALSE
    /\ UNCHANGED <<lives, fifos, turn, log, heard, turns, ansTaken, disk, fw, ghosts, place>>

ExitSeenCut ==
    /\ Gone /\ ExitSeenOnce(TRUE) /\ UNCHANGED <<place, forced>>

\* What is below the offset was handled, a cut last line with it. After a
\* cut under a live process, what is not handled is passed over.
FollowsCut ==
    /\ Gone /\ place' = "after" /\ UNCHANGED forced
    /\ LET end == Len(log) + (IF cutEnd THEN 1 ELSE 0)
           at == CASE CutBreak = "KeepOffset" -> offset
                   [] CutBreak = "FromStart" -> 0
                   [] OTHER -> end
           passed == [i \in DOMAIN handled |->
                        IF place = "cut" /\ handled[i] = 0 THEN -1 ELSE handled[i]]
       IN FollowFrom(at, passed, IF place = "cut" THEN -1 ELSE 1)

CNext ==
    \/ Follows \/ PowerLost \/ PersonCuts \/ StopForced \/ StopEnds \/ ExitSeenCut \/ FollowsCut

CSpec ==
    /\ CInit /\ [][CNext]_cvars /\ OtherFairness
    /\ WF_vars(Read /\ ReadsOn) /\ WF_vars(ExitSeenCut) /\ WF_vars(StopEnds)

-----------------------------------------------------------------------------
(* What must hold *)

CTypeOK == place \in {"whole", "gone", "cut", "after"} /\ Len(handled) = Len(log)

\* An offset is past the log's end only while its place is gone. (KeepOffset)
OffsetInLog == ~Gone => offset <= Len(log)

\* Every event below the offset was handled, or passed over after a cut under a live process.
NoneSkipped == ~Gone => \A i \in 1..offset : handled[i] \in {1, -1}

\* A read moves the offset only from a place that stands. (CutIsRead)
ReadsInPlace == [][offset' # offset /\ resumes' = resumes => ~Gone]_cvars

\* A forced stop ends a live process whose log was cut, whatever its turn does. (StopReads)
EndsWhenForced == forced ~> ~alive

=============================================================================
