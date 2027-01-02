-------------------------------- MODULE Dialog --------------------------------
(***************************************************************************)
(* A startup dialog (F-140): an interactive start that stops before its    *)
(* first turn on Claude Code's own dialogs, the folder trust dialog and    *)
(* the external imports dialog, shown in that order. Neither sends a hook  *)
(* event and no session file exists while one is shown, so the start reads *)
(* its pane: the agent row says `dialog`, with the dialog's kind, and      *)
(* waits on a person; the start's deadline does not end it, and its lease  *)
(* stays held. The answer comes from outside, by the option's label: a     *)
(* person's (the app's view, the operator's MCP), or the app's callback    *)
(* for a kind it chose to answer, or the operator's rule (below); nothing  *)
(* else answers on its own. The answer                                     *)
(* is marked on the row before its press goes, and the press is checked:   *)
(* the pane must still show that dialog, or nothing goes. The press runs  *)
(* in a task whose answer comes back as a message (F-144), so Sessions     *)
(* answers other calls meanwhile, the mark `pressing`. A press is sent at  *)
(* most once per dialog: one whose outcome is unknown is never sent again, *)
(* and one a restart cut (`cut`) only once more, after a person who saw    *)
(* the pane still show that dialog cleared it (`cleared`). A person may    *)
(* stop a row on a dialog, by SIGTERM to its held program's record; it is  *)
(* then stopped, as "No, exit" leaves it. Past the dialogs the program     *)
(* writes its session file and the start goes on as before. Each answer is *)
(* a prompt (Prompt.tla, instanced as P; F-167): the row's mark is the     *)
(* prompt's status (`pressing` is answering, `sent` answered, then         *)
(* unknown and cut; a cleared press is open again), and its row in Acts    *)
(* is the prompt's claim on its state. A press refused, the pane no        *)
(* longer showing its dialog, withdraws the prompt: the dialog never       *)
(* shows again. A numbered menu no rule names that a start meets (F-203,   *)
(* kind `start_menu`) is one more such dialog, which the app's callback    *)
(* never answers; its checked press reads the marker back before Enter.    *)
(* Each dialog a start shows is its own read and its own prompt (F-206):   *)
(* the row keeps an answer by the read that found its dialog, not by its   *)
(* kind, so a start that shows several menus one after another asks a      *)
(* person each, and presses each at most once. The trust and imports       *)
(* dialogs show once a start, so for them a read and a kind are one key.   *)
(* The added-directory dialog (F-1097, kind `add_dir`) shows once for each *)
(* directory no mark covers, one after another, so each is its own read    *)
(* too, told from the next by its path. No rule answers it, in any folder  *)
(* (Break AddDirByRule): the app's callback may, else a person does. Its   *)
(* "no" ends a start that carries a prompt and lets any other go on with   *)
(* no such directory, so here it does either.                              *)
(*                                                                         *)
(* Models Sessions' read of a starting session's pane and its answer       *)
(* (`Sessions.answer_dialog/5`), a person's clear (`clear_dialog/4`) and   *)
(* stop (`stop/3` of a row on a dialog), the Inlet's checked press         *)
(* (`Inlet.choose/5`), the callback the app may give (`dialog:`), the      *)
(* status lists of `Sessions.Table` the Scheduler's lease reads, and       *)
(* `Sessions.Dialog`'s reads (`seen/3`, a start's menu by its `at`).       *)
(*                                                                         *)
(* Left abstract: time (a deadline is a step); what a label says beyond    *)
(* "yes" and "no" (the trust dialog's "no" exits; the imports dialog's     *)
(* goes on with imports off); the session file's contents; other           *)
(* sessions. The dialogs a start shows one after another differ from each  *)
(* other (a start's menus by their titles, as an onboarding's steps do),   *)
(* so each draw is one read: `Dialogs[i]` is read `i`. The same menu drawn *)
(* again after its press was sent is a new read in the code, as in         *)
(* Menu.tla. A person at the viewer may answer the dialog shown at any     *)
(* step, as a person can. The program draws its first screen before the    *)
(* start's deadline: a pane still blank then is a start that failed, as    *)
(* before this spec, and is left out.                                      *)
(*                                                                         *)
(* Fairness: Sessions' steps (its reads, the press of a marked answer,     *)
(* the confirm, the settle) and Recoveries' end of an orphan happen while  *)
(* possible; a person, the app's view and restarts happen or not.          *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Dialog_<value>.cfg that TLC must fail.                      *)
(*                                                                         *)
(* Sessions' contract for a startup dialog, and today the Prompts box's    *)
(* for the kind `startup` (F-163): a press only when asked, only on the    *)
(* dialog named, at most once and once more only after a person's clear    *)
(* (OnlyAsked, OnNamed, AtMostOnce); a row on a dialog never ended as an   *)
(* orphan; its lease held while its process lives (LeaseWhileLive); the    *)
(* start goes on past the dialogs (GoesOn). Boxes.tla's ShowDialog,        *)
(* Answer, Press, Told, SettlePrompt and Clear are this spec's read, its   *)
(* mark (`pressing` is Prompts' answering), its checked press, its         *)
(* message back and a person's clear; its `keys` in flight are the         *)
(* press's outcome left unknown here. Boxes.tla's OneAnswer counts         *)
(* presses that land, so AtMostOnce (presses sent, the cut one included)   *)
(* implies it. Its KeptAcrossRestart is Boxes.tla's: a row on a dialog     *)
(* the pane shows has its prompt waiting. The row is Prompt.tla's now:     *)
(* Open at the read, Answer at the take, Hand and LetGo at the press,      *)
(* Settle at the task's answer, Cut, Readopt and CutAndReadopt at the      *)
(* restarts, Clear at a person's clear, and its OnlyRightful is checked    *)
(* here; the evidence a restart settles by (Readopted) stays this spec's.  *)
(* AutoAnswer and RetryUnknown are Prompt's AnyAnswerer and RetryUnknown,  *)
(* PromptInMemory its InMemory. Its LeaseWhileLive is Boxes.tla's for the  *)
(* dialog statuses.                                                        *)
(*                                                                         *)
(* Restarts (F-164): the whole one (Restart, then Recover) and the agent's *)
(* own process's (RestartAgent, B4's), both bounded by MaxRestarts. With   *)
(* one agent here they lose the same memory, since the press's task is     *)
(* the agent process's; the agent's own restart differs in what runs on:   *)
(* Prompts, whose answer on its way may reach the new process, and the     *)
(* Scheduler and Recoveries, which never stop.                             *)
(*                                                                         *)
(* An end asked mid-start (F-231; with Ends): the operator's end of a main *)
(* session, or a stop of a delegate, asked while the row waits on a        *)
(* dialog. It answers the dialog shown by its exit option, the trust       *)
(* dialog's "No, exit", as a person's answer is: a prompt's answer, its    *)
(* press checked (AskEnd, EndPress). A dialog with no exit option (the     *)
(* imports dialog, a start's menu), one whose answer is marked, or a       *)
(* process still live after the press, gets SIGTERM to its held program's  *)
(* record (EndTerm), as a person's Stop. Once the process is gone the row  *)
(* is ended (EndDone), and the start that waited is refused, `ended`. From *)
(* the ask on the row is never confirmed running: a session asked to end   *)
(* runs no later turn (NoTurnAfterEnd), and an asked end ends (EndEnds),   *)
(* or answers unknown: its process outlived the TERM (EndOutlived), or a   *)
(* restart cut the call, which a person may ask again. Models              *)
(* `Sessions.end_main/3` and `stop/3` of a row on a dialog, and            *)
(* `Mains.end_main/3`, which asks it of a start that waits on a dialog.    *)
(*                                                                         *)
(* An end of an unconfirmed row (F-841; with EndsUnconfirmed): a stop of   *)
(* an interactive delegate whose start is starting or unknown, no dialog   *)
(* the row's. In the ask's own step (AskEnd, EndHeld) the held program's   *)
(* record, its pid and start time, is read by the row's own socket, and    *)
(* the end answers: the code reads `held/2` inside the stop's call, before *)
(* the name is put in `pending`. Nothing is pressed. Read, the process     *)
(* gets SIGTERM, or is gone and gets nothing, and the end goes on as       *)
(* EndTerm's. Unread, the end is refused, `unread`, and holds the name for *)
(* no step, so ends asked without end never keep a start from being        *)
(* confirmed (GoesOn); it may be asked again: a record may fail to read    *)
(* and read again (RecordChanges, with no fairness); a start still in its  *)
(* worktree or setup holds none yet. That refusal comes only so            *)
(* (UnreadOnlyUnread), and no other (NeverRefused). A starting row's own   *)
(* call may be under way: the end joins it, and the start's Deadline, a    *)
(* Read and the rule go on under the end, as `late/3` does under a joined  *)
(* stop; Confirm does not. No process its record does not name gets a      *)
(* signal (TermsOnlyHeld), and a row stopped has no live process           *)
(* (EndedIsGone). A settle and a look skip a name a call holds, so the row *)
(* is not confirmed running under its end (NoTurnAfterEnd). Models         *)
(* `stop/3` of a starting or unknown row (`stop_unconfirmed/5`), its       *)
(* `held/2`, a start's check with a stop joined, and `settling/3`'s skip.  *)
(*                                                                         *)
(* The operator's rule (F-286; with Trusted): the folder trust dialog and  *)
(* the imports dialog (F-313) of a folder the rule names, a worktree the   *)
(* framework made or a main session's checkout the app configured, are    *)
(* the framework's to answer, "yes", with no person: each its prompt's     *)
(* answer, claimed and checked as any press (Rule). Any other folder's,    *)
(* and a start's menu, wait on a person or the app's callback as before.   *)
(* In Prompt's terms the rule answers as the app does, for the two kinds   *)
(* it names; its row in Acts names the framework. The code marks the rule's answer in the same write *)
(* as the read's dialog, so no view sees it open; here they are two steps. *)
(* The rule names a new account's first-run screens too (F-499), in any   *)
(* folder: the theme picker ("theme") and the security notes ("notes"),   *)
(* each answered by its selected default. A start's menu is never the     *)
(* rule's (Break MenuByRule).                                            *)
(* Models `Sessions`' rule (`ruled?/2`, `decide_by_rule/3`), the row's     *)
(* `trust`, and `Mains`' `trusted: :checkout`.                             *)
(*                                                                         *)
(* The release (F-410; with ReleaseFails). The pane is read as the row's   *)
(* release draws it, so a start whose `claude --version` read failed reads *)
(* no dialog. While the release is not known the start reads it again,     *)
(* each read able to fail, for good too (ReadRelease, with no fairness).   *)
(* Past the deadline with none, the row is `unknown`, reason `release`,    *)
(* and the start answers that: never an orphan, since its pane may show a  *)
(* dialog no one read. A release read later lets the next read of the     *)
(* unknown row's pane find its dialog (F-151's peek). Models `Sessions`'   *)
(* `release/3`, its read again in a task while the release is nil          *)
(* (`reread/3`), the deadline's `late/2` and a starting row's settle.     *)
(*                                                                         *)
(* The viewer (F-424; with ViewerFails). The pane is read through the      *)
(* row's viewer, which may not have opened, or be lost, and a read may     *)
(* fail for other reasons; while it fails (`viewer` none) nothing is read, *)
(* and a failed read is not a read that found no dialog. Reads fail and    *)
(* succeed again on their own (ViewerChanges, with no fairness). A start   *)
(* whose deadline's read fails is `unknown`, reason `viewer`, and answers  *)
(* that: never an orphan. A later read of the unknown row's pane finds its *)
(* dialog, as for the release. Models `Sessions`' `look_at/2`, which tells *)
(* a failed read (`{:unread, why}`) from one with no dialog (`:none`).     *)
(*                                                                         *)
(* The screen (F-426; with ScreenStrange). A dialog may be drawn so that   *)
(* Screen does not recognize it, as a new release may draw one: the read   *)
(* succeeds and names no shape, so it is neither a dialog nor a screen     *)
(* with no dialog, and it never becomes the row's. Which reads are so is   *)
(* fixed at the start (`strange`). A start whose deadline reads one is     *)
(* `unknown`, reason `screen`, and answers that: never an orphan. Only a   *)
(* read that recognized a screen with no dialog may make an orphan. A      *)
(* person at the viewer may move it on, and a dialog after it is read.     *)
(* Models `look_at/2`'s third outcome, `{:unrecognized, release}`.         *)
(*                                                                         *)
(* A busy store (F-792; with MaxBusy). Sessions takes an answer in one     *)
(* handler: its claim in Acts, then its mark on the row, so no other       *)
(* message runs between them. When the mark's write meets a busy store,    *)
(* nothing is marked and nothing is pressed (TakeUnmarked): the claim is   *)
(* freed as a refusal's is (FreeOwed), at once, or once the store is free  *)
(* when Acts is busy too (`owed`, in memory). Until then the prompt stays  *)
(* open and each answer of its state is refused: the dialog goes to a      *)
(* person, and a rule's answer waits. A restart loses what is owed. Its    *)
(* adopt, itself owed while the store is busy (`adopting`), frees each     *)
(* claim no mark names (`unmarked`: the row's marks name each act by its   *)
(* id). A press goes only after its mark, so none of those pressed, and    *)
(* none can still press. Adopt may run after this life's own busy takes    *)
(* and free theirs too: their owed free then finds the claim settled. A    *)
(* read of the marks that fails frees nothing, and adopt stays owed. The   *)
(* press's answer is told to its caller before its mark is written, and    *)
(* the mark waits for the store (Pressed): a restart between them cuts the *)
(* press, as any. An end whose exit press meets the busy store is told     *)
(* unknown and may be asked again; one whose exit answer is claimed gets   *)
(* SIGTERM, as a marked one does. The row's other writes are steps here    *)
(* that may come late, as any step may. The store is busy at most MaxBusy  *)
(* times, and each busy streak ends. Breaks PressUnmarked, NoFree and      *)
(* KeepLostFree.                                                           *)
(*                                                                         *)
(* A person's answer carries its caller's deadline (F-828, `MaxAsks` > 0): *)
(* Prompts' one clock from the person's answer (`Menu.tla` models its read *)
(* and claim before the press). Sessions takes an answer read past it as   *)
(* `caller_gone`: nothing is claimed or marked, so the prompt stays open,  *)
(* and the person, told, answers again, and that answer is taken. Without  *)
(* the deadline (NoPressDeadline) an old answer is taken after the person  *)
(* moved on, and its label pressed in place of the latest one's.           *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Dialogs,      \* the kinds the program shows, in order, e.g. <<"trust", "imports">>; a
                  \* start's menu ("menu") may show more than once
    Auto,         \* the kinds the app's callback answers ("yes"); {} by default: it asks
    MaxRestarts,  \* restarts of Sessions and of the agent's own process
    Ends,         \* whether an end may be asked of the row on a dialog (F-231)
    Trusted,      \* whether the operator's rule names the start's folder (F-286)
    ReleaseFails, \* whether the start's release read may fail (F-410)
    ViewerFails,  \* whether a read of the start's pane may fail (F-424)
    ScreenStrange, \* whether a dialog may be drawn so that Screen does not recognize it (F-426)
    MaxBusy,      \* the times the store may be busy (F-792); 0 leaves it free
    MaxAsks,      \* answers a person gives under a caller's deadline (F-828); 0: no deadline
    EndsUnconfirmed, \* whether an end may be asked of a starting or unknown row (F-841)
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "AutoAnswer",    \* Sessions answers the trust dialog by itself, as F-137 did
    "Unchecked",     \* the press goes without the pane read to show the dialog it names
    "RetryUnknown",  \* an answer whose press is unknown, or cut by a restart, is pressed again
    "DeadlineEnds",  \* the start's deadline ends a row whose pane shows a dialog, as an orphan
    "DialogFree",    \* a row on a dialog counts as free, so its lease is released
    "NoRead",        \* the pane is read only while the start's call waits, not after an answer
    "ClearTwice",    \* a press a restart cut may be cleared again after its second try
    "PromptInMemory", \* an open prompt is kept in memory, so a whole restart loses it
    "ByKind",        \* answers are kept by kind (F-203): a read whose kind has a prompt opens none
    "EndRefused",    \* an end asked while the start waits on a dialog is refused, as before F-231
    "TrustAny",      \* the rule presses the trust dialog of a folder it does not name
    "ImportsAny",    \* the rule presses the imports dialog of a folder it does not name
    "ReleaseUnnamed", \* a start with no release goes unknown as `no_session_file`, as F-404 found
    "ViewerUnread",  \* a failed read of the pane reads as no dialog, as F-410's new-1 found
    "ScreenUnread",  \* an unrecognized screen reads as no dialog, as F-424's new-1 found
    "MenuByRule",    \* the rule presses a start's menu as it presses a first-run screen
    "AddDirByRule",  \* the rule presses the added-directory dialog, which it does not name (F-1097)
    "PressUnmarked", \* a take whose mark met the busy store presses all the same, with no mark
    "NoFree",        \* a take whose mark met the busy store leaves its claim, freed by nothing
    "KeepLostFree",  \* adopt frees no claim, so a free a restart lost is never made
    "NoPressDeadline", \* Sessions takes an answer read past its caller's deadline (before F-828)
    "UnconfirmedRefused", \* an end of a starting or unknown row is refused, as before F-841
    "TermsUnproven", \* an end of a starting or unknown row signals with its record unread
    "EndConfirms",   \* a look confirms such a row running while its end is under way
    "UnreadWhenRead" \* an end of such a row is refused `unread` with its record read
}

ASSUME Break \in Breaks
ASSUME MaxBusy \in Nat
ASSUME MaxAsks \in Nat

\* F-828: a person's answer carries its caller's deadline.
Late == MaxAsks > 0
ASSUME Trusted \in BOOLEAN
ASSUME ReleaseFails \in BOOLEAN
ASSUME ViewerFails \in BOOLEAN
ASSUME ScreenStrange \in BOOLEAN
ASSUME EndsUnconfirmed \in BOOLEAN

\* A new account's first-run screens (F-499): the theme picker, then the security notes. The
\* rule answers them in any folder.
FirstRunKinds == {"theme", "notes"}

\* The kinds the operator's rule answers: the first-run screens anywhere, and of a folder it
\* names, the trust dialog (F-286) and the imports dialog (F-313).
RuleKinds == FirstRunKinds \cup (IF Trusted THEN {"trust", "imports"} ELSE {})

\* The order 2.1.322 shows them in (F-140's captures), for the configurations.
TrustThenImports == <<"trust", "imports">>

\* The trust dialog alone: an end's exit press and a restart that cuts it, in a fast check.
TrustOnly == <<"trust">>

\* A new account's onboarding: the trust dialog, then two menus no rule names (F-206).
TrustThenMenus == <<"trust", "menu", "menu">>

\* A new account's first start (F-499): its onboarding, the theme picker and the security notes,
\* then the trust dialog (2.1.322 shows the onboarding first), then a menu no rule names.
FirstRunThenTrust == <<"theme", "notes", "trust", "menu">>

\* A start given two directories no mark covers (F-1097): 2.1.358 asks about each in turn.
AddedTwice == <<"add_dir", "add_dir">>

\* The onboarding, then the trust dialog alone: the fast check.
FirstRunOnly == <<"theme", "notes", "trust">>

N == Len(Dialogs)
Reads == 1..N
Kinds == {Dialogs[i] : i \in Reads}
Labels == {"yes", "no"}
Statuses == {"starting", "dialog", "running", "unknown", "orphan", "stopped", "ended"}

\* The row's release: read, or none (the start's `claude --version` read failed); and the reason
\* an unknown row gives.
Releases == {"read", "none"}
Whys == {"none", "release", "viewer", "screen", "no_session_file"}

\* Whether a read of the pane succeeds now: open, or none (the viewer did not open or was lost,
\* or the Inlet's read answered a failure).
Viewers == {"open", "none"}

\* Whether a read of the held program's record, its pid and start time by the row's own socket,
\* succeeds now (F-841).
Records == {"read", "unread"}

\* The statuses of a row whose start is not confirmed and shows no dialog the row's (F-841).
Unconfirmed == {"starting", "unknown"}

\* The end's own steps: asked, its exit press under way, its TERM owed or sent; then ended,
\* refused (EndRefused, UnconfirmedRefused), unknown (the process outlived the TERM), cut (a
\* restart) or unread (a starting or unknown row's held record did not read, F-841).
Ending == {"asked", "pressed", "term", "termed"}
EndStates == {"none", "ended", "refused", "unknown", "cut", "unread"} \cup Ending

ASSUME Auto \subseteq Kinds

\* No app's callback answers a start's menu: it has no default, so only a person's answer
\* presses it (OnlyRightful).
ASSUME "menu" \notin Auto

VARIABLES
    at,        \* the program: 0 nothing drawn, i a dialog Dialogs[i] (read i), N+1 past them
    live,      \* the program's process lives
    status,    \* the agent row's status
    shown,     \* the agent row's dialog: the read that found it, or 0 for none
    up,        \* Sessions runs
    restarts,
    call,      \* a person's answers on their way to Sessions: [read, label, n (its number),
               \* gone (its caller's deadline passed)]; one unless an answer's caller gave up
    \* read i's prompt, as Prompt.tla's row (P): its answer's mark
    pst,       \* the row: i -> its status: answering is pressing, answered is sent
    pep,       \* the row: i -> the number of its state
    pclaims,   \* Acts: the answers' claims, [by, t (the read), s, act (the label), n]
    pending,   \* in memory: the claims marked answering whose task has not pressed yet
    pdone, pacted, ptwice, pcut, pwrong,   \* Prompt's and Claim's own, ghosts but pdone
    results,   \* in memory: the tasks' answers not yet taken: [read, mark]
    cleared,   \* the agent row: the reads whose cut press a person cleared, once
    lease,     \* the Scheduler's lease of the start: "held" or "released"
    sent,      \* ghost: i -> the presses sent for read i
    asked,     \* ghost: the reads a person or the app's callback asked to answer
    wrong,     \* ghost: reads whose press landed on another screen
    unasked,   \* ghost: reads pressed that no one asked to answer
    killedOn,  \* ghost: the read the screen showed when Recoveries ended the process, 0 none
    ending,    \* the end asked of the row (F-231): one of EndStates
    endRead,   \* the read the end's exit press answers, 0 for none
    release,   \* the row's release (F-410): one of Releases
    why,       \* the reason the row gives once unknown: one of Whys
    viewer,    \* whether a read of the pane succeeds (F-424): one of Viewers
    strange,   \* the reads whose dialog Screen does not recognize (F-426); fixed at the start
    busy,      \* the store is busy (F-792): a write meets it
    busies,    \* the times it was
    owed,      \* in memory: the claims whose mark met the busy store, their free owed
    adopting,  \* in memory: a restart's adopt, which frees the claims no mark names, is owed
    unmarked,  \* Acts and the row: the claims whose row no mark names, left by a busy take
    asks,      \* F-828: the answers a person gave, numbered; the last is the latest
    stale,     \* ghost: answers taken that were not the person's latest
    record,    \* whether the held program's record reads (F-841): one of Records
    stray,     \* ghost: a signal went to a process no read record named
    endAsk     \* ghost: flips at each end asked (with EndsUnconfirmed), so each ask is a step

pRow == <<pst, pep, pclaims, pending, pdone, pacted, ptwice, pcut, pwrong>>
askVars == <<asks, stale>>
endVars == <<ending, endRead, stray, endAsk>>
relVars == <<release, why, viewer, strange, record>>
busyVars == <<busy, busies, owed, adopting, unmarked>>

vars == <<at, live, status, shown, up, restarts, call, pRow, results, cleared, lease,
          sent, asked, wrong, unasked, killedOn, endVars, relVars, busyVars, askVars>>

\* Everything but the row's prompts, the end, the release and the store.
NoRow == <<at, live, status, shown, up, restarts, call, results, cleared, lease, sent, asked,
           wrong, unasked, killedOn>>

\* The prompt of each read: a person answers it, or the app's callback for a kind it chose.
\* Its owner is this spec: the press, and the evidence a restart settles it by.
P == INSTANCE Prompt WITH
       Ps <- Reads, Agents <- {"agent"}, Parent <- [a \in {"agent"} |-> "none"],
       Persons <- {"person"}, ParentKinds <- {}, AppKinds <- Auto \cup RuleKinds,
       DefaultKinds <- {},
       ExpireKinds <- {}, HeldPs <- {}, Cap <- 0, Budget <- 1, MaxRestarts <- MaxRestarts,
       MaxTools <- 0,
       Break <- CASE Break = "AutoAnswer" -> "AnyAnswerer"
                  [] Break = "TrustAny" -> "AnyAnswerer"
                  [] Break = "ImportsAny" -> "AnyAnswerer"
                  [] Break = "MenuByRule" -> "AnyAnswerer"
                  [] Break = "AddDirByRule" -> "AnyAnswerer"
                  [] Break = "RetryUnknown" -> "RetryUnknown"
                  [] Break = "PromptInMemory" -> "InMemory"
                  [] OTHER -> "none",
       st <- pst, ep <- pep, kind <- [i \in Reads |-> Dialogs[i]],
       asker <- [i \in Reads |-> "agent"],
       claims <- pclaims, acting <- pending, cdone <- pdone, acted <- pacted, twice <- ptwice,
       cut <- pcut, pwrong <- pwrong,
       up <- up, restarts <- restarts,
       hconn <- [p \in {} |-> FALSE], hrow <- [p \in {} |-> "none"], hmarking <- {},
       hout <- [p \in {} |-> <<>>], hwrong <- {},
       took <- [i \in Reads |-> 0], orec <- [i \in Reads |-> "none"], otold <- {},
       told <- [i \in Reads |-> 0],
       turn <- "working", blocks <- 0, tools <- 0, crashes <- 0, gaveUp <- FALSE

OnDialog == at \in Reads
\* The pane shows read i's dialog: its kind, and for a menu its title, detail and options, for an
\* added directory its path.
Shows(i) == at = i

\* What a press with `label` does to the screen it lands on: the trust dialog's "no" exits, and
\* an added directory's "no" exits or goes on without it, by how the start was made.
Lands(label) ==
    \/ /\ label = "no" /\ Dialogs[at] \in {"trust", "add_dir"}
       /\ live' = FALSE /\ at' = at
    \/ /\ ~(label = "no" /\ Dialogs[at] = "trust")
       /\ at' = at + 1 /\ live' = live

\* The dialog the pane shows becomes the row's, and its read's prompt opens once. Under ByKind
\* a read opens none when another of its kind has one: its answer, kept by kind, is marked.
ByKindMarked == \E j \in Reads : j # at /\ Dialogs[j] = Dialogs[at] /\ pst[j] # "none"

OpensShown ==
    IF pst[at] = "none" /\ ~(Break = "ByKind" /\ ByKindMarked) THEN P!Open(at) ELSE UNCHANGED pRow

\* Sessions takes an answer of read i (press/8): its claim, then its mark, in one handler. With
\* the store free, Prompt's Answer. With it busy, the claim and no mark (F-792): nothing is
\* pressed, the row names no act of it, and its free is owed. Under NoFree no free is owed;
\* under PressUnmarked the call holds the claim and presses it.
Takes(i, who, label) ==
    IF busy
    THEN /\ P!TakeUnmarked(i, who, label, Break = "PressUnmarked")
         /\ unmarked' = unmarked \cup {P!Claimed(i, who, label)}
         /\ owed' = IF Break = "NoFree" THEN owed ELSE owed \cup {P!Claimed(i, who, label)}
    ELSE P!Answer(i, who, label) /\ UNCHANGED <<unmarked, owed>>

-----------------------------------------------------------------------------
(* The program *)

Draw ==
    /\ live /\ at = 0
    /\ at' = 1
    /\ UNCHANGED <<live, status, shown, up, restarts, call, pRow, results, cleared, lease, sent,
                   asked, wrong, unasked, killedOn>>

\* A person at the viewer answers the dialog shown, by its own keys.
ViewerPress(label) ==
    /\ live /\ OnDialog
    /\ Lands(label)
    /\ UNCHANGED <<status, shown, up, restarts, call, pRow, results, cleared, lease, sent, asked,
                   wrong, unasked, killedOn>>

-----------------------------------------------------------------------------
(* Sessions *)

\* The pane read while the row has no session file: a dialog shown is the row's, and opens its
\* prompt. Under NoRead only the start's call reads it. Only a row whose release is read has its
\* pane read (the Inlet refuses `no_release`); an unknown row's is read too (F-151's peek). A
\* read that fails (F-424) reads nothing, nor does one of a screen Screen does not recognize
\* (F-426).
Read ==
    /\ up /\ live /\ OnDialog
    /\ release = "read" /\ viewer = "open" /\ at \notin strange
    /\ status \in {"starting", "dialog", "unknown"}
    /\ Break = "NoRead" => status = "starting"
    /\ shown # at
    /\ status' = "dialog"
    /\ shown' = at
    /\ OpensShown
    /\ UNCHANGED <<at, live, up, restarts, call, results, cleared, lease, sent, asked, wrong,
                   unasked, killedOn>>

\* The app's callback, at a dialog it reads: an answer for a kind it chose, marked first.
\* Under AutoAnswer Sessions answers the trust dialog with no one asking.
Callback ==
    /\ up /\ status = "dialog" /\ shown # 0 /\ pst[shown] = "open" /\ shown \notin cleared
    /\ Dialogs[shown] \in Auto \/ (Break = "AutoAnswer" /\ Dialogs[shown] = "trust")
    /\ Takes(shown, IF Dialogs[shown] \in Auto THEN "app" ELSE "sessions", "yes")
    /\ asked' = IF Dialogs[shown] \in Auto THEN asked \cup {shown} ELSE asked
    /\ UNCHANGED <<at, live, status, shown, up, restarts, call, results, cleared, lease, sent,
                   wrong, unasked, killedOn, busy, busies, adopting>>

\* The operator's rule, at a first-run screen it reads in any folder (F-499), or a trust or imports
\* dialog of a folder the rule names: "yes" (a first-run screen's selected default), claimed and
\* marked first, as the app's callback is. Under TrustAny the rule presses the trust dialog of any
\* folder, under ImportsAny the imports dialog, under MenuByRule a start's menu, and under
\* AddDirByRule the added-directory dialog.
Rule ==
    /\ up /\ status = "dialog" /\ shown # 0 /\ pst[shown] = "open" /\ shown \notin cleared
    /\ \/ Dialogs[shown] \in RuleKinds
       \/ Break = "TrustAny" /\ Dialogs[shown] = "trust"
       \/ Break = "ImportsAny" /\ Dialogs[shown] = "imports"
       \/ Break = "MenuByRule" /\ Dialogs[shown] = "menu"
       \/ Break = "AddDirByRule" /\ Dialogs[shown] = "add_dir"
    /\ Takes(shown, "app", "yes")
    /\ asked' = IF Dialogs[shown] \in RuleKinds THEN asked \cup {shown} ELSE asked
    /\ UNCHANGED <<at, live, status, shown, up, restarts, call, results, cleared, lease, sent,
                   wrong, unasked, killedOn, busy, busies, adopting>>

\* A person reads the row's dialog in a view and answers it by a label: the answer names its
\* read (the prompt's id). F-828: it is numbered, and a person answers again once every answer
\* on its way was given up by its caller (told it ended), whatever Sessions does with it later.
Answer(label) ==
    /\ status = "dialog" /\ shown # 0
    /\ IF Late
       THEN /\ asks < MaxAsks /\ \A c \in call : c.gone
            /\ asks' = asks + 1
            /\ call' = call \cup {[read |-> shown, label |-> label, n |-> asks + 1, gone |-> FALSE]}
       ELSE /\ call = {}
            /\ call' = {[read |-> shown, label |-> label, n |-> 0, gone |-> FALSE]}
            /\ UNCHANGED asks
    /\ asked' = asked \cup {shown}
    /\ UNCHANGED <<at, live, status, shown, up, restarts, pRow, results, cleared, lease, sent,
                   wrong, unasked, killedOn, stale>>

\* F-828: an answer's caller's deadline passes while Sessions has not taken it; its caller is
\* told it ended, and the person may answer again.
Gone(c) ==
    /\ Late /\ c \in call /\ ~c.gone
    /\ call' = (call \ {c}) \cup {[c EXCEPT !.gone = TRUE]}
    /\ UNCHANGED <<at, live, status, shown, up, restarts, pRow, results, cleared, lease, sent,
                   asked, wrong, unasked, killedOn, askVars>>

\* Sessions takes the answer: marked answering (Prompt's Answer, its claim taken) when its
\* prompt is open, a cut press a person cleared among them, else refused (an answer already
\* sent, or unknown, is never sent twice). The press goes to a task. Under RetryUnknown an
\* unknown one is taken again. A state whose claim waits for its free refuses it (F-792), and a
\* take whose mark meets the busy store answers unknown (Skip.call). F-828: an answer read past
\* its caller's deadline is refused `caller_gone`: no claim, no mark, the prompt as it was.
Take(c) ==
    /\ up /\ c \in call
    /\ call' = call \ {c}
    /\ IF Late /\ c.gone /\ Break # "NoPressDeadline"
       THEN UNCHANGED <<pRow, unmarked, owed, stale>>
       ELSE IF P!Answerable(c.read) /\ P!Claimable(c.read)
       THEN /\ Takes(c.read, "person", c.label)
            /\ stale' = IF c.n < asks THEN stale \cup {c.n} ELSE stale
       ELSE UNCHANGED <<pRow, unmarked, owed, stale>>
    /\ UNCHANGED asks
    /\ UNCHANGED <<at, live, status, shown, up, restarts, results, cleared, lease, sent, asked,
                   wrong, unasked, killedOn, busy, busies, adopting>>

\* A press "sent" is one that landed (Lands). The Inlet reads the dialog left after its Enter,
\* and reads a pane gone as left (F-242): only a landed press ends the process while one is
\* under way, since an end's SIGTERM waits for the press's answer (EndAfterPress), so a pane
\* gone then is the trust dialog's "no" landed, Lands' live' = FALSE. A person's own "no" at
\* the viewer (ViewerPress) between the Enter and the read looks the same to the Inlet; the
\* row is stopped either way, and a press sent is never pressed again, as an unknown one.
\* The task's checked press, in one step: the pane must show the dialog the answer names (its
\* kind; a menu's title, detail and options; an added directory's path), or nothing goes (the
\* claim let go). A press that goes is
\* the claim's act: it lands on what the pane shows; its outcome is known (sent) or not
\* (unknown), and an unknown one may not have landed. Its answer comes back as a message; until Sessions takes it the prompt stays
\* answering. Under Unchecked the press goes whatever the pane shows.
Press(p) ==
    /\ up /\ p \in pending
    /\ IF live /\ (Shows(p.t) \/ (Break = "Unchecked" /\ OnDialog))
       THEN /\ P!Hand(p)
            /\ sent' = [sent EXCEPT ![p.t] = @ + 1]
            /\ wrong' = IF at # p.t THEN wrong \cup {p.t} ELSE wrong
            /\ unasked' = IF p.t \notin asked THEN unasked \cup {p.t} ELSE unasked
            /\ \/ Lands(p.act) /\ results' = results \cup {[read |-> p.t, mark |-> "sent"]}
               \/ Lands(p.act) /\ results' = results \cup {[read |-> p.t, mark |-> "unknown"]}
               \/ UNCHANGED <<at, live>>
                  /\ results' = results \cup {[read |-> p.t, mark |-> "unknown"]}
       ELSE /\ P!LetGo(p)
            /\ results' = results \cup {[read |-> p.t, mark |-> "none"]}
            /\ UNCHANGED <<at, live, sent, wrong, unasked>>
    /\ UNCHANGED <<status, shown, up, restarts, call, cleared, lease, asked, killedOn>>

\* Sessions takes the task's answer, Prompt's Settle: sent is answered, unknown stays unknown.
\* A refusal pressed nothing: the pane no longer shows that dialog (a person's keys at the
\* viewer moved it on, or the process exited), and it never shows it again, so the prompt is
\* withdrawn, read by its owner. The task's caller is told its answer first; the mark waits
\* while the store is busy (F-792), and a restart before it cuts the press.
Pressed(r) ==
    /\ up /\ ~busy /\ r \in results
    /\ results' = results \ {r}
    /\ P!Settle(r.read, CASE r.mark = "sent" -> "answered"
                          [] r.mark = "unknown" -> "unknown"
                          [] OTHER -> "withdrawn")
    /\ UNCHANGED <<at, live, status, shown, up, restarts, call, cleared, lease, sent, asked,
                   wrong, unasked, killedOn>>

\* A person who saw the pane still show the dialog, its first option selected, clears a press
\* a restart cut, once: its prompt is open again, and that press is checked as any. Under
\* ClearTwice a press cut after its clear is cut again, so it may be cleared again.
Clear(i) ==
    /\ up /\ live /\ status = "dialog" /\ Shows(i) /\ pst[i] = "cut"
    /\ P!Clear(i, "open")
    /\ cleared' = cleared \cup {i}
    /\ UNCHANGED <<at, live, status, shown, up, restarts, call, results, lease, sent, asked,
                   wrong, unasked, killedOn>>

\* A person stops a row on a dialog: SIGTERM to its held program's record. The process exits,
\* or outlives the stop's deadline and the row waits as before.
Stop ==
    /\ up /\ live /\ status = "dialog"
    /\ live' \in BOOLEAN
    /\ UNCHANGED <<at, status, shown, up, restarts, call, pRow, results, cleared, lease, sent,
                   asked, wrong, unasked, killedOn>>

\* Past the dialogs the session file names the process: the start goes on, as before.
\* A row whose end is under way is never confirmed: its call holds the row (F-231). An unknown
\* row is confirmed the same way, at a settle; not one whose end is under way, since a settle
\* and a look skip a name a call holds, and a start's check with a stop joined never confirms
\* (F-841). Under EndConfirms a starting or unknown row is confirmed under its end.
Confirm ==
    /\ up /\ live /\ at = N + 1
    /\ status \in {"starting", "dialog", "unknown"}
    /\ ending \notin Ending \/ (Break = "EndConfirms" /\ status \in Unconfirmed)
    /\ status' = "running" /\ shown' = 0
    /\ UNCHANGED <<at, live, up, restarts, call, pRow, results, cleared, lease, sent, asked, wrong,
                   unasked, killedOn>>

\* The start's deadline, with no session file: the pane is read in the same step, and a
\* dialog makes the row wait on a person; anything else is an orphan, for Recoveries. Under
\* DeadlineEnds the pane is not read. A row with no release reads no pane (F-410): it is
\* unknown, reason `release`, and the start answers that; under ReleaseUnnamed the reason is
\* `no_session_file`, as F-404 found. A read that fails (F-424) is unknown, reason `viewer`;
\* under ViewerUnread it reads as no dialog, so the row is an orphan. A read of a screen Screen
\* does not recognize (F-426) is unknown, reason `screen`; under ScreenUnread it reads as no
\* dialog, so the row is an orphan.
Deadline ==
    /\ up /\ live /\ status = "starting" /\ at \in Reads
    /\ IF release = "none"
       THEN /\ status' = "unknown" /\ shown' = shown /\ UNCHANGED pRow
            /\ why' = IF Break = "ReleaseUnnamed" THEN "no_session_file" ELSE "release"
       ELSE IF viewer = "none" /\ Break # "ViewerUnread"
       THEN /\ status' = "unknown" /\ shown' = shown /\ UNCHANGED pRow
            /\ why' = "viewer"
       ELSE IF at \in strange /\ Break # "ScreenUnread"
       THEN /\ status' = "unknown" /\ shown' = shown /\ UNCHANGED pRow
            /\ why' = "screen"
       ELSE /\ IF OnDialog /\ viewer = "open" /\ at \notin strange /\ Break # "DeadlineEnds"
               THEN status' = "dialog" /\ shown' = at /\ OpensShown
               ELSE status' = "orphan" /\ shown' = shown /\ UNCHANGED pRow
            /\ UNCHANGED why
    /\ UNCHANGED <<at, live, up, restarts, call, results, cleared, lease, sent, asked, wrong,
                   unasked, killedOn, release, viewer, strange, record>>

\* A read of the pane fails, or succeeds again (F-424): the viewer did not open, or was lost and
\* reopened (Recoveries), or the Inlet's read answered a failure. No fairness: it may fail for
\* good.
ViewerChanges ==
    /\ ViewerFails
    /\ viewer' = IF viewer = "open" THEN "none" ELSE "open"
    /\ UNCHANGED <<release, why, strange, record, at, live, status, shown, up, restarts, call,
                   pRow, results, cleared, lease, sent, asked, wrong, unasked, killedOn>>

\* A read of the held program's record fails, or reads again (F-841, with EndsUnconfirmed): the
\* record of the hold's process, its pid and start time, from the row's own socket. No
\* fairness: it may fail for good.
RecordChanges ==
    /\ EndsUnconfirmed
    /\ record' = IF record = "read" THEN "unread" ELSE "read"
    /\ UNCHANGED <<release, why, viewer, strange, at, live, status, shown, up, restarts, call,
                   pRow, results, cleared, lease, sent, asked, wrong, unasked, killedOn>>

\* The release read again while it is not known: by the start's check, and its late answer once
\* the row is unknown. A read may fail each time, so it never has to come: no fairness.
ReadRelease ==
    /\ up /\ release = "none" /\ status \in {"starting", "unknown"}
    /\ release' = "read"
    /\ UNCHANGED <<why, viewer, strange, record, at, live, status, shown, up, restarts, call,
                   pRow, results, cleared, lease, sent, asked, wrong, unasked, killedOn>>

\* Recoveries ends an orphan's process.
Kill ==
    /\ live /\ status = "orphan"
    /\ live' = FALSE
    /\ killedOn' = killedOn \cup {IF OnDialog THEN at ELSE 0}
    /\ UNCHANGED <<at, status, shown, up, restarts, call, pRow, results, cleared, lease, sent,
                   asked, wrong, unasked>>

\* The process gone (its socket dead): stopped, so its name is free.
Settle ==
    /\ up /\ ~live /\ status \notin {"stopped", "ended"}
    /\ status' = "stopped" /\ shown' = 0
    /\ UNCHANGED <<at, live, up, restarts, call, pRow, results, cleared, lease, sent, asked, wrong,
                   unasked, killedOn>>

\* The Scheduler releases the lease once the row's owner says the work ended: its row free.
\* Under DialogFree a row on a dialog counts as free.
Release ==
    /\ lease = "held"
    /\ status \in {"stopped", "ended"} \/ (Break = "DialogFree" /\ status = "dialog")
    /\ lease' = "released"
    /\ UNCHANGED <<at, live, status, shown, up, restarts, call, pRow, results, cleared, sent,
                   asked, wrong, unasked, killedOn>>

\* An end under way is the call's, in memory: a restart cuts it, and its caller is told
\* unknown. A person may ask it again.
CutEnd ==
    /\ ending' = IF ending \in Ending THEN "cut" ELSE ending
    /\ UNCHANGED <<endRead, stray, endAsk>>

\* A restart: the call under way, the answers not pressed (their claims, Prompt's Cut) and
\* the tasks' answers not taken are lost (a task ends with Sessions); the row stays. So are
\* the frees owed (F-792); their claims stay in Acts, named by no mark.
Restart ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1
    /\ call' = {} /\ results' = {}
    /\ P!Cut
    /\ CutEnd
    /\ owed' = {}
    /\ UNCHANGED <<at, live, status, shown, cleared, lease, sent, asked, wrong, unasked,
                   killedOn, busy, busies, adopting, unmarked>>

\* The evidence an answering prompt settles by once Sessions reads its row again: its press
\* may have gone, so it is cut, never pressed again unless a person clears it, and a press cut
\* after its clear is unknown. Under RetryUnknown it is open again, to be answered again;
\* under ClearTwice it is cut again.
Readopted ==
    [i \in Reads |->
       CASE Break = "RetryUnknown" -> "open"
         [] i \in cleared /\ Break # "ClearTwice" -> "unknown"
         [] OTHER -> "cut"]

\* ... and its adopt is owed when a claim no mark names is left (F-792; Adopt). With none it
\* frees nothing, so it is left out.
Recover ==
    /\ ~up
    /\ up' = TRUE
    /\ P!Readopt(Readopted)
    /\ adopting' = (unmarked # {})
    /\ UNCHANGED <<at, live, status, shown, restarts, call, results, cleared, lease, sent, asked,
                   wrong, unasked, killedOn, busy, busies, owed, unmarked>>

\* The agent's own process crashes and its supervisor starts it again, in one step (B4;
\* F-164): nothing reads its memory in between. Its press tasks end with it, so the answers
\* not pressed and the tasks' answers not taken are lost. A person's answer on its way is lost
\* with it, or reaches the new process, since Prompts runs on; the Scheduler and Recoveries run
\* on too. The row stays, and the init reads its prompts again, as Recover does.
RestartAgent ==
    /\ up /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ call' \in {call, {}}
    /\ results' = {}
    /\ P!CutAndReadopt(Readopted)
    /\ CutEnd
    /\ owed' = {} /\ adopting' = (unmarked # {})
    /\ UNCHANGED <<at, live, status, shown, up, cleared, lease, sent, asked, wrong, unasked,
                   killedOn, busy, busies, unmarked>>

\* The store is busy (F-792), at most MaxBusy times, and each streak ends (StoreFree).
StoreBusy ==
    /\ ~busy /\ busies < MaxBusy
    /\ busy' = TRUE /\ busies' = busies + 1
    /\ UNCHANGED <<NoRow, pRow, owed, adopting, unmarked>>

StoreFree ==
    /\ busy /\ busy' = FALSE
    /\ UNCHANGED <<NoRow, pRow, busies, owed, adopting, unmarked>>

\* The free owed of a take whose mark met the busy store: settled failed, its state freed, as a
\* refusal's. One adopt freed already is settled: nothing changes. The model's claim has no id,
\* so the free takes it only while no mark names it.
FreeOwed(c) ==
    /\ up /\ ~busy /\ c \in owed
    /\ owed' = owed \ {c}
    /\ P!Unclaim({c} \cap unmarked)
    /\ unmarked' = unmarked \ {c}
    /\ UNCHANGED <<NoRow, busy, busies, adopting>>

\* A restart's adopt frees each open claim of its rows that no mark names: a press goes only
\* after its mark, in the claim's own handler, so none of them pressed or can press. It needs
\* the store (a read of the marks that fails frees nothing, and adopt stays owed), so it may
\* run late, after this life's own busy takes. Under KeepLostFree it frees nothing.
Adopt ==
    /\ up /\ ~busy /\ adopting
    /\ adopting' = FALSE
    /\ IF Break = "KeepLostFree"
       THEN UNCHANGED <<pRow, unmarked>>
       ELSE P!Unclaim(unmarked) /\ unmarked' = {}
    /\ UNCHANGED <<NoRow, busy, busies, owed>>

-----------------------------------------------------------------------------
(* An end asked mid-start (F-231) *)

Others == <<at, live, status, shown, up, restarts, call, pRow, results, cleared, lease, sent,
            asked, wrong, unasked, killedOn>>

\* The end of a starting or unknown row (F-841), in the ask's own step: no dialog is the row's,
\* so nothing is pressed. The held program's record is read by the row's own socket. Read, its
\* process gets SIGTERM by pid and start time, or is gone and gets nothing, and the end goes on
\* as EndTerm's. Unread, the end is refused, and says so (`unread`): no process that is not
\* proven the row's gets a signal. The code reads `held/2` and answers inside the stop's own
\* call, before the name is put in `pending` (`stop_unconfirmed/5`), so no other message runs
\* between the ask and the read, and a refused end holds the name for no step: a start is
\* confirmed between two ends however many come. Under UnconfirmedRefused the end is refused
\* `{:not_running, status}`, as before F-841. Under TermsUnproven the signal goes with the
\* record unread. Under UnreadWhenRead the end is refused `unread` with the record read.
EndHeld ==
    /\ up
    /\ CASE Break = "UnconfirmedRefused" ->
              ending' = "refused" /\ UNCHANGED <<live, stray>>
         [] Break = "UnreadWhenRead" ->
              ending' = "unread" /\ UNCHANGED <<live, stray>>
         [] record = "read" \/ Break = "TermsUnproven" ->
              /\ ending' = "termed" /\ live' \in {FALSE, live}
              /\ stray' = (stray \/ (live /\ record = "unread"))
         [] OTHER ->
              ending' = "unread" /\ UNCHANGED <<live, stray>>

\* The operator's end of the main session, or a stop, asked of the row on a dialog; again
\* after a restart cut one. One whose process outlived its TERM is left, as a stop's
\* `no_exit` is, to a person: asked again and again it would TERM a process that ignores it.
\* With EndsUnconfirmed, an end of a starting or unknown row too (F-841), and again after one
\* refused for its unread record: that record may read now. Each ask flips `endAsk`, so a
\* refusal after a refusal is a step of its own.
AskEnd ==
    /\ Ends /\ ending \in {"none", "cut", "unread"}
    /\ \/ status = "dialog" /\ ending' = "asked" /\ UNCHANGED <<live, stray>>
       \/ EndsUnconfirmed /\ status \in Unconfirmed /\ EndHeld
    /\ endRead' = 0
    /\ endAsk' = IF EndsUnconfirmed THEN ~endAsk ELSE endAsk
    /\ UNCHANGED <<at, status, shown, up, restarts, call, pRow, results, cleared, lease, sent,
                   asked, wrong, unasked, killedOn>>

\* The trust dialog shown, its answer open: its exit option, as a person's answer, marked and
\* its press checked as any. Anything else gets SIGTERM. Under EndRefused it is refused, as
\* `{:starting, name}` was. An exit answer whose state is claimed, its free owed, gets SIGTERM
\* as a marked one does (F-792). One whose mark meets the busy store pressed nothing: the call
\* answers unknown (Skip.call), and a person may ask again, as after a restart.
HasExit(i) == i # 0 /\ Dialogs[i] = "trust" /\ P!Answerable(i) /\ P!Claimable(i)

EndPress ==
    /\ up /\ ending = "asked" /\ status = "dialog"
    /\ IF Break = "EndRefused"
       THEN ending' = "refused" /\ UNCHANGED <<endRead, stray, endAsk, Others, busyVars>>
       ELSE IF HasExit(shown)
       THEN /\ Takes(shown, "person", "no")
            /\ asked' = asked \cup {shown}
            /\ IF busy THEN ending' = "cut" /\ UNCHANGED <<endRead, stray, endAsk>>
                       ELSE /\ ending' = "pressed" /\ endRead' = shown
                            /\ UNCHANGED <<stray, endAsk>>
            /\ UNCHANGED <<at, live, status, shown, up, restarts, call, results, cleared, lease,
                           sent, wrong, unasked, killedOn, busy, busies, adopting>>
       ELSE ending' = "term" /\ UNCHANGED <<endRead, stray, endAsk, Others, busyVars>>

\* The press answered, and the process still lives: it pressed nothing, or not in time.
EndAfterPress ==
    /\ up /\ ending = "pressed" /\ pst[endRead] # "answering" /\ live
    /\ ending' = "term"
    /\ UNCHANGED <<endRead, stray, endAsk, Others>>

\* SIGTERM to the held program's record: the process exits, or outlives it.
EndTerm ==
    /\ up /\ ending = "term"
    /\ ending' = "termed" /\ live' \in {FALSE, live}
    /\ UNCHANGED <<endRead, stray, endAsk, at, status, shown, up, restarts, call, pRow, results,
                   cleared, lease, sent, asked, wrong, unasked, killedOn>>

\* The stop's deadline with the process alive: the end answers unknown, and the row waits on
\* its dialog as before.
EndOutlived ==
    /\ up /\ ending = "termed" /\ live
    /\ ending' = "unknown"
    /\ UNCHANGED <<endRead, stray, endAsk, Others>>

\* The process gone, its press answered: the row is ended, its name never starts again.
EndDone ==
    /\ up /\ ending \in Ending /\ status = "stopped"
    /\ ending = "pressed" => pst[endRead] # "answering"
    /\ status' = "ended" /\ ending' = "ended"
    /\ UNCHANGED <<endRead, stray, endAsk, at, live, shown, up, restarts, call, pRow, results,
                   cleared, lease, sent, asked, wrong, unasked, killedOn>>

\* EndPress takes a dialog's answer, so it keeps the store's state itself.
EndSteps ==
    \/ EndPress
    \/ (EndAfterPress \/ EndTerm \/ EndOutlived \/ EndDone) /\ UNCHANGED busyVars

-----------------------------------------------------------------------------

Init ==
    /\ at = 0 /\ live = TRUE
    /\ status = "starting" /\ shown = 0
    /\ up = TRUE /\ restarts = 0
    /\ call = {}
    /\ pst = [i \in Reads |-> "none"] /\ pep = [i \in Reads |-> 0]
    /\ pclaims = {} /\ pending = {} /\ pdone = {} /\ pacted = {} /\ ptwice = FALSE
    /\ pcut = {} /\ pwrong = {}
    /\ results = {} /\ cleared = {}
    /\ lease = "held"
    /\ sent = [i \in Reads |-> 0]
    /\ asked = {} /\ wrong = {} /\ unasked = {} /\ killedOn = {}
    /\ ending = "none" /\ endRead = 0
    /\ release \in IF ReleaseFails THEN Releases ELSE {"read"}
    /\ why = "none"
    /\ viewer \in IF ViewerFails THEN Viewers ELSE {"open"}
    /\ strange \in IF ScreenStrange THEN SUBSET Reads ELSE {{}}
    /\ busy = FALSE /\ busies = 0 /\ owed = {} /\ adopting = FALSE /\ unmarked = {}
    /\ asks = 0 /\ stale = {}
    /\ record \in IF EndsUnconfirmed THEN Records ELSE {"read"}
    /\ stray = FALSE /\ endAsk = FALSE

\* The steps before F-231 and F-410 leave the end and the release as they are; a restart cuts
\* the end. Those before F-792 leave the store's state too.
Kept ==
    \/ Draw \/ Read \/ Confirm \/ Kill \/ Settle \/ Release \/ Stop
    \/ \E l \in Labels : ViewerPress(l)
    \/ \E p \in pending : Press(p)
    \/ \E r \in results : Pressed(r)
    \/ \E i \in Reads : Clear(i)

\* The steps that take an answer, and the store's own (F-792).
Busied ==
    \/ Callback \/ Rule \/ Recover
    \/ StoreBusy \/ StoreFree \/ Adopt \/ \E c \in owed : FreeOwed(c)

\* A person's answers (F-828): given, given up, taken.
Asked ==
    \/ (\E l \in Labels : Answer(l)) /\ UNCHANGED <<endVars, relVars, busyVars>>
    \/ (\E c \in call : Gone(c)) /\ UNCHANGED <<endVars, relVars, busyVars>>
    \/ (\E c \in call : Take(c)) /\ UNCHANGED <<endVars, relVars>>

Next ==
    \/ Kept /\ UNCHANGED <<endVars, relVars, busyVars, askVars>>
    \/ Busied /\ UNCHANGED <<endVars, relVars, askVars>>
    \/ Asked
    \/ (Restart \/ RestartAgent \/ (AskEnd /\ UNCHANGED busyVars) \/ EndSteps)
       /\ UNCHANGED <<relVars, askVars>>
    \/ (Deadline \/ ReadRelease \/ ViewerChanges \/ RecordChanges)
       /\ UNCHANGED <<endVars, busyVars, askVars>>

\* A step before F-231, the end, the release and the store left as they are.
K(A) == A /\ UNCHANGED <<endVars, relVars, busyVars, askVars>>

\* A step of Busied, the end, the release and the answers given left as they are.
B(A) == A /\ UNCHANGED <<endVars, relVars, askVars>>

\* The deadline comes (the clock moves): a start whose release stays unknown is not left
\* starting. A busy streak ends, and what it owed is made then.
Fairness ==
    /\ WF_vars(K(Draw)) /\ WF_vars(K(Read)) /\ WF_vars(B(Callback)) /\ WF_vars(B(Rule))
    /\ WF_vars((\E c \in call : Take(c)) /\ UNCHANGED <<endVars, relVars>>)
    /\ WF_vars(K(Confirm)) /\ WF_vars(K(Kill)) /\ WF_vars(K(Settle)) /\ WF_vars(K(Release))
    /\ WF_vars(B(Recover))
    /\ WF_vars(K(\E p \in pending : Press(p))) /\ WF_vars(K(\E r \in results : Pressed(r)))
    /\ WF_vars(EndSteps /\ UNCHANGED <<relVars, askVars>>)
    /\ WF_vars(Deadline /\ UNCHANGED <<endVars, busyVars, askVars>>)
    /\ WF_vars(B(StoreFree)) /\ WF_vars(B(Adopt)) /\ WF_vars(B(\E c \in owed : FreeOwed(c)))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

Max1(k) == IF k > 1 THEN k ELSE 1

TypeOK ==
    /\ at \in 0..(N + 1) /\ live \in BOOLEAN
    /\ status \in Statuses /\ shown \in 0..N
    /\ pst \in [Reads -> P!Statuses] /\ pep \in [Reads -> Nat]
    /\ up \in BOOLEAN /\ restarts \in 0..MaxRestarts
    /\ call \subseteq [read : Reads, label : Labels, n : 0..MaxAsks, gone : BOOLEAN]
    /\ Cardinality(call) <= Max1(MaxAsks)
    /\ asks \in 0..MaxAsks /\ stale \subseteq 1..MaxAsks
    /\ pending \subseteq pclaims
    /\ results \subseteq [read : Reads, mark : {"none", "sent", "unknown"}]
    /\ cleared \subseteq Reads
    /\ lease \in {"held", "released"}
    /\ ending \in EndStates /\ endRead \in 0..N
    /\ release \in Releases /\ why \in Whys /\ viewer \in Viewers /\ strange \subseteq Reads
    /\ busy \in BOOLEAN /\ busies \in 0..MaxBusy /\ adopting \in BOOLEAN
    /\ unmarked \subseteq pclaims
    /\ record \in Records /\ stray \in BOOLEAN /\ endAsk \in BOOLEAN

\* A claim no mark names (F-792) was never pressed, and no call holds it to press: so adopt,
\* which frees each, frees no claim whose press went or can still go.
UnmarkedUnpressed == \A c \in unmarked : <<c.t, c.s>> \notin pacted /\ c \notin pending

\* ... and each is freed once the store is free, across a restart too.
UnmarkedFreed == unmarked # {} ~> unmarked = {}

\* F-828: an answer is taken only while it is the person's latest; one whose caller gave up is
\* refused, so a person who answered again never has the older label pressed.
NoStaleTake == stale = {}

\* Nothing answers a dialog unless a person, the app's callback or the operator's rule asked
\* for that read.
OnlyAsked == unasked = {}

\* ... and Prompt's: every answer's claim is a person's, or the app's for a kind it chose; a
\* start's menu's, a person's only.
OnlyRightful == P!OnlyRightful

\* A press lands only on the dialog it names.
OnNamed == wrong = {}

\* Each read's answer is pressed at most once, whatever its outcome, and once more only after
\* a person cleared a press a restart cut.
AtMostOnce == \A i \in Reads : sent[i] <= IF i \in cleared THEN 2 ELSE 1

\* A process waiting on a dialog is never ended as an orphan.
NotEndedOnDialog == killedOn \cap Reads = {}

\* The start's lease is held while its process lives.
LeaseWhileLive == lease = "released" => ~live

\* A row on a dialog the pane still shows has its prompt waiting, across either restart: open,
\* answering, or its press cut or unknown (Boxes.tla's, with its keys in flight the press's
\* unknown here). Each read its own: a second menu of one start waits on a person too.
KeptAcrossRestart ==
    \A i \in Reads : status = "dialog" /\ shown = i /\ live /\ Shows(i) => pst[i] \in P!Waiting

\* A dialog the pane shows becomes the row's, after any answer, so a view shows the one shown,
\* unless the row names its release as why it reads no pane (F-410), or a read of the pane fails
\* (F-424), or Screen does not recognize that dialog (F-426).
DialogShown ==
    \A i \in Reads :
        (at = i /\ live)
            ~> (shown = i \/ at # i \/ ~live \/ why = "release" \/ viewer = "none" \/ i \in strange)

\* A start whose pane shows a dialog offers it (the row `dialog`), or ends with its release, its
\* failed read or its unrecognized screen named (F-410, F-424, F-426): never a row that waits on
\* an unread dialog with no reason (F-404's new-1), nor an orphan.
Offered ==
    (status = "starting" /\ OnDialog /\ live)
        ~> (status = "dialog" \/ why \in {"release", "viewer", "screen"} \/ ~OnDialog \/ ~live)

\* An unknown row says why: only a release never read, a read of the pane that failed, or a
\* screen Screen does not recognize, makes one here.
UnknownNamed == status = "unknown" => why \in {"release", "viewer", "screen"}

\* Past the dialogs, the start goes on: the row runs.
GoesOn == (at = N + 1 /\ live) ~> (status = "running" \/ ~live)

\* The first-run screens anywhere, and in a folder the rule names the trust and imports dialogs,
\* pass with no person (F-286, F-313, F-499):
\* each leaves the pane, the process ends, or its press is unknown or cut, for a person as any
\* such press; a person who clears a cut press answers it then.
RulePasses ==
    \A i \in Reads :
        (Dialogs[i] \in RuleKinds /\ Shows(i) /\ live)
            ~> (~Shows(i) \/ ~live \/ pst[i] \in {"unknown", "cut"} \/ i \in cleared)

\* A session asked to end runs no later turn: from the ask until it is answered, the row is
\* never confirmed running, and once ended it never runs again (F-231).
NoTurnAfterEnd == ending \in Ending \cup {"ended"} => status # "running"

\* An asked end ends: the row ended, or the end answered unknown (the process outlived its
\* TERM, or a restart cut the call). Never refused (F-231), but `unread` as UnreadOnlyUnread
\* allows (F-841). An end of a starting or unknown row signals in its ask's own step, so its
\* SIGTERM sent (`termed`) ends the same way.
EndEnds == ending \in {"asked", "termed"} ~> ending \in {"ended", "unknown", "cut", "unread"}

\* An end is never refused (F-231), but `unread` as UnreadOnlyUnread allows (F-841). An end of
\* a starting or unknown row answers in its ask's own step, so this says it of that answer.
NeverRefused == ending # "refused"

\* An end is refused `unread` only at its own ask, of a starting or unknown row whose held
\* record does not read at that step (F-841): never of a row whose record reads, nor of a row
\* on a dialog. Each ask flips `endAsk`, so a refusal after a refusal is judged too.
UnreadOnlyUnread ==
    [][ending' = "unread" /\ <<ending, endAsk>>' # <<ending, endAsk>>
         => endAsk' # endAsk /\ status \in Unconfirmed /\ record = "unread"]_vars

\* A signal goes only to a process its held record names, read by the row's own socket with
\* its start time (F-841): never one not proven the row's.
TermsOnlyHeld == ~stray

\* An end ends the process, not only its row (F-841): a row stopped or ended has no live
\* process. With NoTurnAfterEnd, a look that would confirm the row while its end is under way
\* does not, so the process the end signals is the one the row would have run.
EndedIsGone == status \in {"stopped", "ended"} => ~live

=============================================================================
