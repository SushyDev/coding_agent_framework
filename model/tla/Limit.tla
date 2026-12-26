-------------------------------- MODULE Limit --------------------------------
(***************************************************************************)
(* An account's usage limit (F-178), taken as the account's state with     *)
(* bounded remedies. Claude Code ends a turn at a limit with one record    *)
(* (a transcript line `apiError: "usage_limit_reached"` whose              *)
(* `quotaLimits` names the window and its reset, and, headless, the       *)
(* stream's `rate_limit_event` beside its result; never `StopFailure`,     *)
(* whose input carries no reset: F-181's new-1).                           *)
(* From any agent's record the framework marks the account limited until   *)
(* that reset, refuses every start, resume and lease on it until then, and *)
(* marks the agent `limited`, never idle. Then, by what the agent shows:   *)
(*                                                                         *)
(*   Claude Code's own wait   interactive, the reset under 24 h away, the  *)
(*        setting `autoContinueAtUsageLimit` on (the framework writes it   *)
(*        in every account's settings), and fewer than three automatic     *)
(*        continuations in a row: Claude Code waits and goes on by itself  *)
(*        at the reset. The framework only watches: a turn after the       *)
(*        reset clears the mark; the wait ended with no turn (Esc, an      *)
(*        exit) is taken as the menu's stop; a wait still shown past the   *)
(*        reset is a person's prompt, never a word typed into it.          *)
(*   the menu   otherwise: "Stop and wait for limit to reset", "Wait here, *)
(*        then continue automatically", and usage credits. The framework   *)
(*        presses "stop and wait" once, checked on the screen, found by    *)
(*        its label. Where the record says the account can spend           *)
(*        (`overageStatus`), it opens a `usage_credits` prompt first,      *)
(*        whose default at its deadline is the stop: credits only by a     *)
(*        person's answer. A press whose outcome is unknown is never sent  *)
(*        again; the menu still shown after it is a person's prompt.       *)
(*   headless   no wait: the turn ends with the limit. A delegate's        *)
(*        limited result is never its report (F-186's new-1): the turn its *)
(*        brief began is still open, and the word at the reset goes on     *)
(*        with it; Delegates resumes a gone process with that word, under  *)
(*        its lease, and does not count it as the resume after a kill      *)
(*        (Delegate.tla's).                                                *)
(*                                                                         *)
(* At the reset each limited agent whose own wait did not go on gets one   *)
(* word to go on through Mailbox, under a key of the agent and the limit,  *)
(* so it is stored once per limit; Mailbox hands it into an ended turn, or *)
(* by `launch` as a resume's prompt when the process is gone, under a      *)
(* lease the gate grants only once the account's limit passed. The agent   *)
(* row counts the go-ons in a row that each hit a limit again; past        *)
(* Bound of them the agent is a `limit` prompt, with no deadline. Its      *)
(* answers: go on, move (below), or leave it to the person (F-186), after  *)
(* which nothing acts on that limit until a turn runs or a new record.     *)
(*                                                                         *)
(* The move (F-181, decided by the operator): before the reset, where it   *)
(* is more than `move_after` away and another usable account has room, a   *)
(* delegate moves on its own, once per limit, the claim on its row first:  *)
(* one move through the Mover, resumed on the other account. A move        *)
(* refused, failed or unknown leaves it to a `limit` prompt, never to a    *)
(* second move. A main session never moves on its own: its `limit` prompt *)
(* offers the move beside the wait, and only a person's answer moves it.   *)
(* The word to go on is stored and held before the move (Hold), for every  *)
(* agent: a delegate whose report was taken and whose session lives       *)
(* (Finished; a later turn of it hit the limit) too, as Delegates.go_on    *)
(* stores it for a `finished` row with its report left taken (F-415).      *)
(*                                                                         *)
(* The screen read is bounded (F-416a). A screen the reader cannot place   *)
(* (`blind`: a footer that says a turn runs while the record shows none   *)
(* after the limit, a dialog of another kind, a read that fails) leaves    *)
(* the row at `look`, read again on a timer; past `look_after` (5 min) the *)
(* row's `limit` prompt opens from the record alone (LookBound), offering  *)
(* the move where the reset is far and another account has room. A main    *)
(* moves only by its answer, as from Away. In the code every interactive   *)
(* agent's screen may go unplaced; a configuration names those it checks   *)
(* so (Blindable, F-425).                                                  *)
(*                                                                         *)
(* Every delegate moves off a far-limited account (F-416b, decided by the  *)
(* operator), its own turn at the limit or not. Usage's record of the      *)
(* account, from any agent's evidence, is written onto each live           *)
(* delegate's row that has no limit of its own (Mark): the row is          *)
(* `limited` by the account's record (`acct`, no line of its own), so      *)
(* Mailbox holds its rows until the reset or the move. Then Away claims    *)
(* its move as any delegate's once its turn ended: a running one's turn    *)
(* ends by itself, or at the limit, whose own record then moves it with    *)
(* its word. A row moved on the account's record has no word: it           *)
(* has no turn to go on (Hold is only for a row with its own record), and  *)
(* the Mover's own word starts a headless one. A row moved is no longer    *)
(* limited; one not moved by the reset is cleared there (AcctEnds). A      *)
(* delegate at `look` is moved before its screen is read. A far reset is   *)
(* hours away, so the framework's steps come first (Nears).               *)
(*                                                                         *)
(* The mains of a far-limited account are asked in one prompt (F-416c,     *)
(* decided by the operator): it lists each main whose move is due          *)
(* (`listed`; Away, or LookBound past the bound, which folds the main in   *)
(* in place of a prompt of its own), each ticked to move. Its answer is    *)
(* the set of mains to move (AnswerAccount): each ticked one moves once,   *)
(* as by its own "move", and the others wait as by "go on"; "wait" is the  *)
(* empty set. No main moves without it or its deadline (below).            *)
(*                                                                         *)
(* A limit prompt no one answers has a deadline (F-441, decided by the     *)
(* operator: a main limited for days sat at its unanswered prompt). The    *)
(* account's prompt, past `main_move_after`, moves each main it lists      *)
(* while another account has room (AccountDeadline); with none, it waits.  *)
(* At the reset plus the margin, a prompt no one answered goes on by       *)
(* itself, the word as GoOn's (PromptDeadline): once per limit (`noted`),  *)
(* never past Bound go-ons in a row, and never into a screen only a person *)
(* may change (the menu after a press whose outcome is unknown, Claude     *)
(* Code's own wait). An answer before the deadline wins.                   *)
(*                                                                         *)
(* A limit belongs to the conversation and the account it was read from   *)
(* (F-498). The row's limit names both (`limConv`, `limWhere`). An agent   *)
(* started anew as a new conversation (Renewed: a main's start under a     *)
(* new session id, on another account with room or on this one once the   *)
(* gate admits it), or running on another account after a move, runs     *)
(* where its limit does not apply: no turn of the new conversation can     *)
(* follow the record, which is in another transcript, so Continued never  *)
(* comes. The healer clears such a limit (Foreign), as Continued does, and *)
(* Mailbox hands the agent its rows again. An account's mark (`acct`)      *)
(* names its account alone: a new conversation on the same account is      *)
(* still the account's. Every act is decided on a limit that belongs       *)
(* (Current).                                                              *)
(*                                                                         *)
(* A move copies the agent's transcript, its limit records included, under *)
(* the other account. Usage reads each account's transcripts, so it reads  *)
(* the copied record there too. That record names this account's reset,   *)
(* not the other account's window, and the other account's own reading     *)
(* shows it under its limit: Usage does not take it as the other           *)
(* account's (ReadCopied; CopiedMarks is the design before).               *)
(*                                                                         *)
(* Models Usage (the account's record: `limited_until`, read from any      *)
(* agent's evidence), the Scheduler's gate on it, Sessions' turn state     *)
(* (`limited`, its remedy's phase on the agent row, and the checked press  *)
(* of the menu), Mailbox's word to go on (its key, and the hand into an    *)
(* ended turn or by `launch`), Intake (the `StopFailure` hook and the      *)
(* Notification hook's `quota_auto_resume_*`, read here as the turn and    *)
(* the screen they report), and the screen reader (Screen's kinds          *)
(* `usage_limit_menu` and `usage_limit_wait`). Prompts' two kinds are rows *)
(* here (`cp`, `pp`); their answer's claim is Prompt.tla's. The code       *)
(* (F-186): Limits, the healer that reads each record onto the row and     *)
(* takes each phase; Sessions.Limit, the row's field; Sessions'            *)
(* put_limit, answer_limit and press_limit. And (F-187) Delegates.Turn's   *)
(* reading of a headless delegate's turn, and Delegates.go_on, the word's  *)
(* resume of a delegate (F-191: an interactive one's too, read from its    *)
(* transcript). And (F-191) Away and MoveAct: Limits' remedy `move` of     *)
(* kind `limit_far` (its claim, `mv`, the act on the row's limit, once per *)
(* limit; a main's limit prompt with `move_to`, Sessions.Limit's answer    *)
(* "move"), Mover.room (`room`) and Mover.move with that claim; the        *)
(* move's own steps, from a live process or a gone one, are Move.tla's.    *)
(*                                                                         *)
(* A start refused at a limit (F-196, F-193's new-1): new work, a          *)
(* delegate's start, a main's start or a resume that must leave its        *)
(* account, picks its account (Usage.pick inside Delegates and Mains)      *)
(* among the usable ones; another with room takes it. When every usable    *)
(* one is limited the pick refuses, and the start's owner writes its row   *)
(* `waiting` with the soonest reset: the start's `limit` prompt (Prompts'  *)
(* `limit:start:<row>`), answered `wait`, its default at its deadline (the *)
(* reset plus a margin), or `leave`, the row refused `left`. At the reset  *)
(* plus the margin the owner picks again and asks for its lease again,     *)
(* under the row's own request id; a newer limit makes the row wait again  *)
(* for that reset. A restart keeps the row, and its timer is set again     *)
(* from it. The code: Delegates' and Mains' `waiting` rows (Delegates.Table *)
(* and Mains.Starts), their timers and answer_wait, and Prompts' reading   *)
(* of them. The parent's notice is Delegate.tla's (F-170), as a queued     *)
(* start's.                                                                *)
(*                                                                         *)
(* A pick whose account checks could not tell (F-932: the logins store     *)
(* busy, say) decides nothing. A new start answers its caller unknown and  *)
(* writes no row; its caller may send it again. A row picked again at its  *)
(* reset stays `again` and is asked again at the owner's next pass; it     *)
(* wakes once more at its bound, so no cue is needed. The bound is the     *)
(* reset plus the margin plus `check_wait:`, read from the row, so a       *)
(* restart keeps it. Past the bound the row is given up, `unchecked`:      *)
(* its accounts could not be checked.                                      *)
(*                                                                         *)
(* Left abstract: time but the reset's order (a reset is one step, and the *)
(* framework's clock reads it as the record's `resetsAt` passed); the      *)
(* windows' kinds (five-hour, weekly: one window here, which may close    *)
(* again after its reset, the account's or one model's, `wm`); the other  *)
(* accounts, as one that has room or not and never limits here, and the   *)
(* move as one step                                                        *)
(* (its drain, end, copy and resume are Move.tla's); every row             *)
(* to the agent but the word (Mailbox holds the others for a limited       *)
(* agent until the reset, as it holds the word); the statusline's numbers  *)
(* (evidence of the same record, earlier); a person's answer's claim and   *)
(* the prompts' restarts (Prompt.tla's). The press is one step, its check  *)
(* and its keys, as Dialog.tla's is. The framework's restart loses its     *)
(* memory only: a word stored whose agent row is not yet written.          *)
(*                                                                         *)
(* Fairness: the framework's steps, Mailbox's hand, a working turn's hit   *)
(* in a closed window, Claude Code's own wait at the reset, a prompt's     *)
(* deadline, and time reaching the reset. A window's closing, a turn's     *)
(* normal end, a person's acts (at the viewer, or a prompt's answer), a    *)
(* wait gone stale and restarts happen or not.                             *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Limit_<value>.cfg that TLC must fail.                       *)
(*                                                                         *)
(* A window is the whole account's (five-hour, weekly) or one model's      *)
(* (F-564: a model's weekly window). A model's window limits only the     *)
(* agents on that model: their turns hit it, Usage's record of it marks    *)
(* only them (Mark), only they move off it (Sweepable), and a start on     *)
(* another model is picked and admitted on the account (Pick, Admit). The  *)
(* agents on another model are OtherModel, the start's model StartOther;   *)
(* each window, at its close, is the account's or the model's (`wm`).      *)
(* ModelHoldsAll is the design before: a model's window holds every agent  *)
(* and every start on the account, and OwnModelOnly fails.                 *)
(*                                                                         *)
(* The boxes' contracts this adds (Boxes.tla composes them): the           *)
(* Scheduler grants nothing on an account its record says limited          *)
(* (NoStartOnLimited, Boxes' StartOnLimited); Sessions' turn state         *)
(* `limited` is not an ended turn, and Mailbox marks into it only once the *)
(* limit's reset passed (Boxes' MarkIntoLimited); Prompts gains the kind   *)
(* `usage_credits`, owned by Sessions' checked press, as `startup` is.     *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Agents,       \* the agents on the account
    Headless,     \* the headless ones; the rest are interactive
    Mains,        \* the main sessions; the rest are delegates
    Finished,     \* interactive delegates whose report was taken, their sessions live (F-415)
    Swept,        \* delegates the account's record moves (F-416b; every delegate in the code)
    Pooled,       \* mains whose move is offered in their account's one prompt (F-416c; every main
                  \* in the code)
    Blindable,    \* interactive agents whose screen the reader may fail to place (F-416a; every
                  \* interactive agent in the code; F-425 scoped it so a configuration may leave
                  \* it out where another checks it)
    Renewed,      \* agents a start may begin anew as a new conversation (F-498; every main in
                  \* the code)
    Others,      \* another account exists that a move may go to
    CanSpend,     \* the account's record allows usage credits (`overageStatus`)
    MaxLimits,    \* the most times the account's window closes in one behavior
    Bound,        \* go-ons in a row that each hit a limit again, before a person's prompt
    AutoMax,      \* Claude Code's automatic continuations in a row (3 on 2.1.322)
    MaxOutside,   \* a person's acts at the viewer and answers, and stale waits, in all
    MaxRestarts,  \* restarts of the framework
    Starts,       \* a start of new work is asked for in the behavior (F-196)
    OtherModel,   \* agents on another model than the one a model's window names (F-564)
    StartOther,   \* the start, and the other request, are on that other model (F-564)
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "DefaultSpends",   \* the usage_credits prompt's default at its deadline is the credits
    "NoGate",          \* the Scheduler grants a lease whatever the account's record says
    "IgnoreOwnWait",   \* at the reset a word goes to every limited agent, its own wait or not
    "NoKey",           \* the word is stored with no key, so a restart stores it again
    "TrustOwnWait",    \* Claude Code's own wait is trusted to go on: its end is not watched
    "RetryUnknown",    \* a press whose outcome is unknown is pressed again
    "Unchecked",       \* the press goes without the screen read to show the menu
    "NoBound",         \* go-ons that hit the limit again are not counted
    "MoveMain",        \* a main session is moved as a delegate is, on the framework's own
    "MoveTwice",       \* the move's claim is not checked, so a limit may be moved from twice
    "LimitReport",     \* a headless delegate's result at a limit is taken as its report
    "NoRepick",        \* a waiting start goes at its reset on the pick it was refused by
    "RefuseFinished",  \* the word before a move is refused for a delegate whose report was taken
    "NoLookBound",     \* a screen the reader cannot place is waited on, with no bound
    "WaitTurn",        \* a delegate moves only once its own turn hit the limit
    "MoveListed",      \* the account's prompt's answer moves every main it lists, ticked or not
    "AskTwice",        \* a main joins its account's prompt again for a limit it was asked for
    "TwoPrompts",      \* a main past the bound gets its own prompt besides the account's
    "NoDeadline",      \* a limit prompt no one answers waits for good (the design before F-441)
    "EarlyMove",       \* the account's prompt moves a main before its deadline came
    "BlindGoesOn",     \* a screen the reader could not place goes on at its deadline by the witness
    "NoWakeAgain",     \* a prompt past its deadline is not read again: a screen placed later waits
    "KeepForeign",     \* a limit stays the row's whatever conversation or account it runs as now
    "CopiedMarks",     \* a moved agent's copied record marks the account it was copied to
    "ModelHoldsAll",   \* a model's window holds every agent and start on the account
    "StalePrompt",     \* a word refused as no turn is at the limit opens a prompt (F-566)
    "AskUnbounded",    \* a start picked again asks while its checks cannot tell, with no bound
    "GiveUpFirst"      \* a start picked again is given up at its first check that cannot tell
}

ASSUME Break \in Breaks
ASSUME Finished \subseteq (Agents \ Headless) \ Mains
ASSUME Swept \subseteq Agents \ Mains
ASSUME Pooled \subseteq Mains
ASSUME Blindable \subseteq Agents \ Headless
ASSUME Renewed \subseteq Agents
ASSUME Headless \subseteq Agents /\ Mains \subseteq Agents /\ Others \in BOOLEAN
ASSUME OtherModel \subseteq Agents
ASSUME CanSpend \in BOOLEAN /\ Starts \in BOOLEAN /\ StartOther \in BOOLEAN
ASSUME MaxLimits \in Nat \ {0} /\ Bound \in Nat \ {0} /\ AutoMax \in Nat
ASSUME MaxOutside \in Nat /\ MaxRestarts \in Nat

Interactive == Agents \ Headless
Limits == 0..MaxLimits
Labels == {"stop", "spend"}

\* The remedy's phase on the agent row, while it is `limited`:
\*   look      the screen is to be read
\*   own       Claude Code's own wait shows: watched
\*   credits   the usage_credits prompt is open, the menu waiting on it
\*   press     a press of `label` to send, checked
\*   unknown   a press whose outcome is unknown
\*   idle      the turn ended, nothing on the screen to answer: waiting for the reset
\*   send      the word to go on is owed, and counted
\*   word      the word to go on is stored, its turn not yet seen
\*   prompt    a person's `limit` prompt is open
\*   left      a person answered it "leave": theirs until a turn runs or a new record
\*   move      a move to another account is claimed, its act to run
\*   moved     the move ran: the agent runs on the other account
Steps == {"none", "look", "own", "credits", "press", "unknown", "idle", "send", "word",
          "prompt", "left", "move", "moved"}

\* A start of new work (F-196), its owner's row:
\*   none      not asked for
\*   new       asked for, its account to pick; no row yet
\*   waiting   the pick refused at a limit: the row waits for the soonest reset, `sAt`
\*   again     the reset passed: its owner picks again, under the row's own request id
\*   granted   it started on this account
\*   there     it started on another account, which had room
\*   left      a person answered its prompt "leave": the row is refused
\*   cut       a restart cut it before its row was written; its caller is answered unknown
\*   unchecked picked again, its accounts could not be checked until its bound: given up
StartRows == {"none", "new", "waiting", "again", "granted", "there", "left", "cut", "unchecked"}

VARIABLES
    \* the account's window, the environment
    n,          \* the limits so far: the window closed n times
    win,        \* "open" or "closed"
    wm,         \* the window is the whole account's ("account") or one model's ("model")
    near,       \* the current limit's reset is under 24 h away
    far,        \* ... and more than `move_after` away (only where Others)
    room,       \* another usable account has room (only where Others)
    \* Claude Code, per agent
    cc,         \* a -> its turn: "working", "done" (ended), "hit" (ended at a limit), "idle"
                \* (ended at a limit, the menu or the wait left)
    screen,     \* a -> "input", "menu" or "wait"; a headless agent's is "input"
    live,       \* a -> its process lives
    autos,      \* a -> automatic continuations in a row
    stale,      \* a -> its own wait shows but will not go on
    hits,       \* a -> limit records it wrote (its transcript, its StopFailure, its stream)
    hitLim,     \* a -> the limit its last record names
    menus,      \* a -> menus it showed
    blind,      \* a -> the screen reader cannot place what a's screen shows (F-416a)
    conv,       \* a -> its conversation: a start anew begins another (F-498)
    outside,    \* a person's acts and stale waits so far
    \* the framework, durable
    rec,        \* Usage: the account's record, the limit it is limited by until its reset (0: none)
    seen,       \* Sessions: a -> the records of a it read
    lim,        \* Sessions: a -> the limit a's row is `limited` for (0: not limited)
    step,       \* Sessions: a -> the remedy's phase (Steps)
    label,      \* Sessions: a -> the label of the press to send
    byPerson,   \* Sessions: a -> that label is a person's answer
    cp,         \* Prompts: a -> its usage_credits prompt is open
    pp,         \* Prompts: a -> its limit prompt is open
    goes,       \* Sessions: a -> go-ons in a row since a turn ended by itself or a person answered
    noted,      \* Sessions: a -> the limit of the last word the row counted (0: none)
    due,        \* Mailbox: a -> words to go on due to a
    wkey,       \* Mailbox: a -> the limit of the word stored under a's key (0: none)
    req,        \* Scheduler: another start's request: "none", "asked", "granted", "refused"
    where,      \* Sessions: a -> "here", or "there" once moved to the other account
    mv,         \* Acts: a -> the limit whose move was claimed (or asked of a person; 0: none)
    mvBy,       \* Sessions: a -> the claimed move is a person's answer
    held,       \* Mailbox: a -> the limit whose word to go on is stored and held for its move
    acct,       \* Sessions: a -> its row is limited by the account's record alone (F-416b)
    limConv,    \* Sessions: a -> the conversation its limit was read from (F-498)
    limWhere,   \* Sessions: a -> the account its limit was read on (F-498)
    listed,     \* Prompts: the mains the account's one prompt lists, open while any (F-416c)
    asked,      \* a -> a person's answer, or its prompt's deadline, chose to move a, not yet
                \* acted on (a ghost)
    amoves,     \* a -> k -> the account prompt's answers that moved a at limit k (a ghost)
    due_dl,     \* a -> the account prompt's deadline for a came while a was listed (a ghost)
    dlMove,     \* a -> a's move to act on is its prompt's deadline's (a ghost)
    reported,   \* Delegates: a -> its report was taken (a headless delegate's)
    sr,         \* Delegates or Mains: the start's row (StartRows)
    sAt,        \* ... the limit whose reset its row waits for (0: none)
    sp,         \* Prompts: the start's limit prompt is open
    sb,         \* ... the row's bound for asking again passed (the reset + margin + resume_wait)
    st,         \* ... the ticks it was asked again at, mod 2 (a ghost)
    \* the framework, in memory
    pend,       \* a -> the limit of a word stored whose agent row does not yet say so (0: none)
    restarts,
    \* ghosts
    stored,     \* a -> k -> words to go on stored for a at limit k
    ownGone,    \* a -> the limits at which Claude Code's own wait went on
    pressedOn,  \* a -> the menu of a the framework last pressed (0: none)
    streak,     \* a -> the framework's go-ons since a turn ended by itself or a person answered
    grants,     \* leases granted on the account
    moves,      \* a -> k -> the framework's own moves of a at limit k
    wrong       \* the faults a guard failed to stop, by name

ccVars == <<cc, screen, live, autos, stale, hits, hitLim, menus>>
rowVars == <<seen, lim, step, label, byPerson, cp, pp, goes, noted>>
moveVars == <<far, room, where, mv, mvBy, held>>
ghosts == <<stored, ownGone, pressedOn, streak, grants, moves, wrong>>
poolVars == <<listed, asked, amoves, due_dl, dlMove>>
startVars == <<sr, sAt, sp, sb, st>>
sessVars == <<conv, limConv, limWhere>>
vars == <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts, ghosts,
          moveVars, reported, startVars, blind, acct,
          poolVars, sessVars>>

\* Every action but Report, the start's, the screen's placing and a start anew leaves the
\* report, the start, `blind` and the conversation as they are (Base); KeptRow's write the row's
\* own (`acct` and whose limit it is) and KeptPool's the account's prompt (`poolVars`); Kept's
\* write neither. MoveAct and Foreign write both.
Base(A) == A /\ UNCHANGED <<reported, startVars, blind, conv>>
KeptRow(A) == Base(A) /\ UNCHANGED poolVars
KeptPool(A) == Base(A) /\ UNCHANGED <<acct, limConv, limWhere>>
Kept(A) == KeptRow(A) /\ UNCHANGED <<acct, limConv, limWhere>>

-----------------------------------------------------------------------------
(* Reading the state *)

\* The reset of limit k has passed: its window opened again, or a later one closed.
Passed(k) == n > k \/ win = "open"

\* Usage's record says the account is limited now: until its reset.
Limited == rec > 0 /\ ~Passed(rec)

\* A model's window may close where some agent or the start is on another model (F-564).
ModelWins == OtherModel # {} \/ StartOther

\* The window limits agent a: it is the account's, or a is on its model.
InScope(a) == wm = "account" \/ a \notin OtherModel

\* ... as the framework holds it: by the window's model, or (ModelHoldsAll) every agent.
Holds(a) == InScope(a) \/ Break = "ModelHoldsAll"

\* Usage's record limits the start now: the account's window, or the start's own model's.
LimitsStart == Limited /\ (wm = "account" \/ ~StartOther \/ Break = "ModelHoldsAll")

\* The Scheduler's gate, on the request's model: a start's, or agent a's resume.
Admit == ~LimitsStart \/ Break = "NoGate"
AdmitFor(a) == ~(Limited /\ Holds(a)) \/ Break = "NoGate"

\* An ended turn Mailbox may hand a row into: the input box shows and the turn ended,
\* at a limit for a headless agent (its stream's result).
TurnOver(a) ==
    /\ live[a] /\ screen[a] = "input"
    /\ cc[a] \in {"done", "idle"} \/ (a \in Headless /\ cc[a] = "hit")

Max(x, y) == IF x >= y THEN x ELSE y

\* The row's limit is a's now (F-498): read from the conversation a runs as, on the account it
\* runs on; an account's mark names its account alone. Under KeepForeign any limit is taken so.
Own(a) == lim[a] = 0 \/ (limWhere[a] = where[a] /\ (acct[a] \/ limConv[a] = conv[a]))
Belongs(a) == Own(a) \/ Break = "KeepForeign"

\* Every limit record of a is read: an act is decided on the newest evidence (Team.tla's Needed),
\* and on a limit that is a's now.
Current(a) == seen[a] = hits[a] /\ Belongs(a)

\* a's limit is far from its reset and another usable account has room: its move is due, once
\* per limit (Away).
AwayReady(a) ==
    Others /\ lim[a] > 0 /\ ~Passed(lim[a]) /\ far /\ room /\ Current(a) /\ mv[a] # lim[a]

\* A delegate on the account that its record, far from its reset, is to move (F-416b): live and
\* here, not yet claimed for this limit, its row with no limit or this one, read or waiting.
Sweepable(a) ==
    /\ a \in Swept /\ Others /\ Limited /\ far /\ room /\ live[a] /\ where[a] = "here"
    /\ Holds(a) /\ mv[a] # rec
    /\ lim[a] = 0 \/ (lim[a] = rec /\ step[a] \in {"look", "idle", "own"})

-----------------------------------------------------------------------------
(* The account and Claude Code *)

\* The account's use reaches a limit: the window closes until a reset, under 24 h away or not.
Close ==
    /\ win = "open" /\ n < MaxLimits
    /\ win' = "closed" /\ n' = n + 1
    /\ wm' \in IF ModelWins THEN {"account", "model"} ELSE {"account"}
    /\ near' \in BOOLEAN
    /\ far' \in IF Others THEN BOOLEAN ELSE {FALSE}
    /\ UNCHANGED <<ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts, ghosts, room,
                   where, mv, mvBy, held>>

\* Time reaches the reset.
\* A far reset (`far`) is hours away: time first brings it near (Nears) where the account's
\* record moves delegates (Swept).
Reset ==
    /\ win = "closed" /\ (~far \/ Swept = {})
    /\ win' = "open"
    /\ UNCHANGED <<n, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts, ghosts,
                   moveVars>>

\* Time brings a far reset near (under `move_after`). The framework's steps take seconds and a
\* far reset is hours away, so this comes only once no delegate waits to be moved (Sweepable,
\* below), the move's claim made.
Nears ==
    /\ Swept # {} /\ far /\ win = "closed"
    /\ \A a \in Swept : ~Sweepable(a)
    /\ far' = FALSE
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   ghosts, room, where, mv, mvBy, held>>

\* Usage reads a limit record of another agent on the account, one this spec does not name
\* (a main, another delegate): the account is limited, whatever the agents here show.
Elsewhere ==
    /\ Swept # {} /\ win = "closed" /\ rec < n
    /\ rec' = n
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rowVars, due, wkey, req, pend, restarts, ghosts,
                   moveVars>>

\* A turn that runs while the window is closed ends at the limit, and its record is written.
\* An interactive session waits by itself where it can, or shows the menu. A model's window
\* stops only the turns of its model.
Hit(a) ==
    /\ live[a] /\ cc[a] = "working" /\ win = "closed" /\ where[a] = "here" /\ InScope(a)
    /\ cc' = [cc EXCEPT ![a] = "hit"]
    /\ hits' = [hits EXCEPT ![a] = @ + 1]
    /\ hitLim' = [hitLim EXCEPT ![a] = n]
    /\ LET s == IF a \in Headless THEN "input"
                ELSE IF near /\ autos[a] < AutoMax THEN "wait" ELSE "menu"
       IN  /\ screen' = [screen EXCEPT ![a] = s]
           /\ menus' = [menus EXCEPT ![a] = IF s = "menu" THEN @ + 1 ELSE @]
    /\ UNCHANGED <<n, win, wm, near, live, autos, stale, outside, rec, rowVars, due, wkey, req, pend,
                   restarts, ghosts, moveVars>>

\* A turn ends by itself.
TurnEnds(a) ==
    /\ live[a] /\ cc[a] = "working"
    /\ cc' = [cc EXCEPT ![a] = "done"]
    /\ autos' = [autos EXCEPT ![a] = 0]
    /\ streak' = [streak EXCEPT ![a] = 0]
    /\ UNCHANGED <<n, win, wm, near, screen, live, stale, hits, hitLim, menus, outside, rec, rowVars,
                   due, wkey, req, pend, restarts, stored, ownGone, pressedOn, grants, wrong, moveVars, moves>>

\* Claude Code's own wait goes on at the reset: the turn continues, no message resent.
AutoGo(a) ==
    /\ live[a] /\ screen[a] = "wait" /\ ~stale[a] /\ Passed(hitLim[a])
    /\ screen' = [screen EXCEPT ![a] = "input"]
    /\ cc' = [cc EXCEPT ![a] = "working"]
    /\ autos' = [autos EXCEPT ![a] = @ + 1]
    /\ ownGone' = [ownGone EXCEPT ![a] = @ \cup {hitLim[a]}]
    /\ UNCHANGED <<n, win, wm, near, live, stale, hits, hitLim, menus, outside, rec, rowVars, due, wkey,
                   req, pend, restarts, stored, pressedOn, streak, grants, wrong, moveVars, moves>>

\* The outside: a person's acts and a stale wait, bounded together.
Outside == outside < MaxOutside /\ outside' = outside + 1

\* The wait shows but will not go on (`quota_auto_resume_stale`, or nothing at all).
GoesStale(a) ==
    /\ Outside
    /\ live[a] /\ screen[a] = "wait" /\ ~stale[a]
    /\ stale' = [stale EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<n, win, wm, near, cc, screen, live, autos, hits, hitLim, menus, rec, rowVars, due,
                   wkey, req, pend, restarts, ghosts, moveVars>>

\* A person at the viewer presses Esc on the wait: it ends, the turn ended.
Esc(a) ==
    /\ Outside
    /\ live[a] /\ screen[a] = "wait"
    /\ screen' = [screen EXCEPT ![a] = "input"]
    /\ cc' = [cc EXCEPT ![a] = "idle"]
    /\ stale' = [stale EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<n, win, wm, near, live, autos, hits, hitLim, menus, rec, rowVars, due, wkey, req,
                   pend, restarts, ghosts, moveVars>>

\* What an option of the menu does, whoever presses it.
Apply(a, l) ==
    CASE l = "stop" ->
           screen' = [screen EXCEPT ![a] = "input"] /\ cc' = [cc EXCEPT ![a] = "idle"]
      [] l = "wait" ->
           screen' = [screen EXCEPT ![a] = "wait"] /\ UNCHANGED cc
      [] l = "spend" ->
           screen' = [screen EXCEPT ![a] = "input"] /\ cc' = [cc EXCEPT ![a] = "working"]

\* A person at the viewer answers the menu first, by any option it shows.
Choose(a, l) ==
    /\ Outside
    /\ live[a] /\ screen[a] = "menu"
    /\ l = "spend" => CanSpend
    /\ Apply(a, l)
    /\ UNCHANGED <<n, win, wm, near, live, autos, stale, hits, hitLim, menus, rec, rowVars, due, wkey,
                   req, pend, restarts, ghosts, moveVars>>

\* A person types a prompt into an ended turn.
Type(a) ==
    /\ Outside
    /\ a \in Interactive /\ live[a] /\ screen[a] = "input" /\ cc[a] \in {"done", "idle"}
    /\ cc' = [cc EXCEPT ![a] = "working"]
    /\ UNCHANGED <<n, win, wm, near, screen, live, autos, stale, hits, hitLim, menus, rec, rowVars, due,
                   wkey, req, pend, restarts, ghosts, moveVars>>

\* The process ends, its turn not running: a person exits, or a headless process ends.
Exit(a) ==
    /\ Outside
    /\ live[a] /\ cc[a] # "working"
    /\ live' = [live EXCEPT ![a] = FALSE]
    /\ screen' = [screen EXCEPT ![a] = "input"]
    /\ stale' = [stale EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<n, win, wm, near, cc, autos, hits, hitLim, menus, rec, rowVars, due, wkey, req, pend,
                   restarts, ghosts, moveVars>>

\* The screen reader cannot place what an interactive agent at its limit shows (F-415's new-1):
\* a footer that says a turn runs while its transcript shows no turn after the limit, a dialog
\* of another kind (a limit menu whose labels it does not place among them), a read that fails.
\* It may stay so for good, or be placed again later. Look reads it, and a `limit` prompt's
\* deadline reads it again every `look_after` (F-441c), so it changes only while the row is at
\* `look` or `prompt`. Only the agents a configuration names in Blindable go blind (F-425): each
\* blind agent doubles its states there, so a large configuration may leave it to another that
\* checks it.
Unplaced ==
    UNCHANGED <<n, win, wm, near, cc, screen, live, autos, stale, hits, hitLim, menus, outside, rec,
                rowVars, due, wkey, req, pend, restarts, ghosts, moveVars, reported, startVars,
                acct, poolVars, sessVars>>

Blind(a) ==
    /\ a \in Blindable /\ live[a] /\ step[a] \in {"look", "prompt"} /\ ~blind[a]
    /\ blind' = [blind EXCEPT ![a] = TRUE]
    /\ Unplaced

Sees(a) ==
    /\ blind[a] /\ step[a] \in {"look", "prompt"}
    /\ blind' = [blind EXCEPT ![a] = FALSE]
    /\ Unplaced

\* Another start, resume or lease on the account is asked for.
Ask ==
    /\ req = "none"
    /\ req' = "asked"
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, pend, restarts, ghosts, moveVars>>

-----------------------------------------------------------------------------
(* The framework *)

\* Sessions reads a's new limit record: Usage takes it as the account's, limited until its
\* reset, and a's row is `limited`, its screen to be read. An open limit prompt stays, and so
\* does a press whose outcome is unknown: a record read late never makes it pressable again.
\* The prompt is the row's step, so its step stays too (F-186's new-3): nothing acts on the
\* row until the person answers or a turn runs. A move claimed on the account's record stays too
\* (F-416b: a running delegate may hit the limit itself first); the row is now its own record's,
\* so its word is held before the move.
Read(a) ==
    /\ hits[a] > seen[a]
    /\ seen' = [seen EXCEPT ![a] = hits[a]]
    /\ rec' = Max(rec, hitLim[a])
    /\ lim' = [lim EXCEPT ![a] = hitLim[a]]
    /\ step' = [step EXCEPT ![a] =
                    IF @ \in {"unknown", "prompt"} \/ (@ = "move" /\ acct[a]) THEN @ ELSE "look"]
    /\ cp' = [cp EXCEPT ![a] = FALSE]
    /\ acct' = [acct EXCEPT ![a] = FALSE]
    \* The record is of the conversation a runs as, on its account: the reader reads only that
    \* one's transcript or stream (F-498).
    /\ limConv' = [limConv EXCEPT ![a] = conv[a]]
    /\ limWhere' = [limWhere EXCEPT ![a] = where[a]]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, label, byPerson, pp, goes, noted, due, wkey, req,
                   pend, restarts, ghosts, moveVars>>

\* The screen read: Claude Code's own wait is watched; the menu is pressed, or first asked of
\* a person where the account can spend; an ended turn waits for the reset. A screen the reader
\* cannot place (`blind`) is not read: LookBound.
Look(a) ==
    /\ step[a] = "look" /\ cc[a] \notin {"working", "done"} /\ Current(a)
    /\ ~(a \in Swept /\ AwayReady(a))
    /\ a \in Headless \/ ~live[a] \/ ~blind[a]
    /\ CASE a \in Headless \/ ~live[a] \/ screen[a] = "input" ->
              step' = [step EXCEPT ![a] = "idle"] /\ UNCHANGED <<label, byPerson, cp>>
         [] screen[a] = "wait" ->
              step' = [step EXCEPT ![a] = "own"] /\ UNCHANGED <<label, byPerson, cp>>
         [] screen[a] = "menu" /\ CanSpend ->
              /\ step' = [step EXCEPT ![a] = "credits"]
              /\ cp' = [cp EXCEPT ![a] = TRUE]
              /\ UNCHANGED <<label, byPerson>>
         [] screen[a] = "menu" ->
              /\ step' = [step EXCEPT ![a] = "press"]
              /\ label' = [label EXCEPT ![a] = "stop"]
              /\ byPerson' = [byPerson EXCEPT ![a] = FALSE]
              /\ UNCHANGED cp
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, pp, goes, noted, due, wkey, req,
                   pend, restarts, ghosts, moveVars>>

\* The screen read is bounded (F-416a): while the reader cannot place a's screen (`blind`), Look
\* takes no step, and the row is read again on a timer. Past the bound (`look_after`) the row's
\* limit prompt opens from the record alone, the screen never waited on past it. Where the reset
\* is far and another account has room, the prompt offers the move, once per limit as Away's
\* does; only a person's answer moves the agent. The bound is a time, so it may pass before a
\* screen that can be placed is read; the code reads first. Under NoLookBound nothing does.
LookBound(a) ==
    /\ Break # "NoLookBound"
    /\ step[a] = "look" /\ cc[a] \notin {"working", "done"} /\ Current(a)
    /\ ~(a \in Swept /\ AwayReady(a))
    /\ a \in Interactive /\ live[a]
    /\ step' = [step EXCEPT ![a] = "prompt"]
    /\ LET offer == Others /\ ~Passed(lim[a]) /\ far /\ room /\ mv[a] # lim[a]
           joins == a \in Pooled /\ offer
       IN  /\ mv' = IF offer THEN [mv EXCEPT ![a] = lim[a]] ELSE mv
           /\ pp' = [pp EXCEPT ![a] = ~joins \/ Break = "TwoPrompts"]
           /\ listed' = IF joins THEN listed \cup {a} ELSE listed
           /\ due_dl' = IF joins THEN [due_dl EXCEPT ![a] = FALSE] ELSE due_dl
    /\ UNCHANGED <<asked, amoves, dlMove>>
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, goes, noted,
                   due, wkey, req, pend, restarts, ghosts, far, room, where, mvBy, held>>

\* A person answers the usage_credits prompt.
AnswerCredits(a, l) ==
    /\ Outside
    /\ step[a] = "credits" /\ cp[a]
    /\ cp' = [cp EXCEPT ![a] = FALSE]
    /\ step' = [step EXCEPT ![a] = "press"]
    /\ label' = [label EXCEPT ![a] = l]
    /\ byPerson' = [byPerson EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<n, win, wm, near, ccVars, rec, seen, lim, pp, goes, noted, due, wkey, req, pend,
                   restarts, ghosts, moveVars>>

\* Its deadline takes the default, the stop, as the framework's. Under DefaultSpends, credits.
CreditsDefault(a) ==
    /\ step[a] = "credits" /\ cp[a]
    /\ cp' = [cp EXCEPT ![a] = FALSE]
    /\ step' = [step EXCEPT ![a] = "press"]
    /\ label' = [label EXCEPT ![a] = IF Break = "DefaultSpends" THEN "spend" ELSE "stop"]
    /\ byPerson' = [byPerson EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, pp, goes, noted, due, wkey, req,
                   pend, restarts, ghosts, moveVars>>

\* The menu is gone before the answer (a person at the viewer, an exit): withdrawn, and the
\* screen read again.
CreditsGone(a) ==
    /\ step[a] = "credits" /\ ~(live[a] /\ screen[a] = "menu")
    /\ cp' = [cp EXCEPT ![a] = FALSE]
    /\ step' = [step EXCEPT ![a] = "look"]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, pp, goes, noted,
                   due, wkey, req, pend, restarts, ghosts, moveVars>>

\* The checked press, in one step: the screen must show the menu, or nothing goes and the
\* screen is read again. A press that goes lands, with its outcome known or not, or does not
\* land, unknown. Under Unchecked it goes whatever the screen shows.
Press(a) ==
    /\ step[a] = "press" /\ Current(a)
    /\ IF live[a] /\ (screen[a] = "menu" \/ Break = "Unchecked")
       THEN /\ pressedOn' = [pressedOn EXCEPT ![a] = menus[a]]
            /\ wrong' = wrong
                 \cup (IF pressedOn[a] = menus[a] THEN {"pressed twice"} ELSE {})
                 \cup (IF screen[a] # "menu" THEN {"pressed off the menu"} ELSE {})
                 \cup (IF label[a] = "spend" /\ ~byPerson[a] THEN {"spent unasked"} ELSE {})
            /\ \/ /\ screen[a] = "menu" /\ Apply(a, label[a])
                  /\ step' = [step EXCEPT ![a] = "idle"]
               \/ /\ screen[a] = "menu" /\ Apply(a, label[a])
                  /\ step' = [step EXCEPT ![a] = "unknown"]
               \/ /\ UNCHANGED <<cc, screen>>
                  /\ step' = [step EXCEPT ![a] = "unknown"]
       ELSE /\ step' = [step EXCEPT ![a] = "look"]
            /\ UNCHANGED <<cc, screen, pressedOn, wrong>>
    /\ UNCHANGED <<n, win, wm, near, live, autos, stale, hits, hitLim, menus, outside, rec, seen, lim,
                   label, byPerson, cp, pp, goes, noted, due, wkey, req, pend, restarts, stored,
                   ownGone, streak, grants, moveVars, moves>>

\* A press whose outcome is unknown is never sent again: the screen read shows where it went.
\* The menu still shown is a person's prompt. Under RetryUnknown it is pressed again.
Unsure(a) ==
    /\ step[a] = "unknown"
    /\ IF live[a] /\ screen[a] = "menu"
       THEN IF Break = "RetryUnknown"
            THEN step' = [step EXCEPT ![a] = "press"] /\ UNCHANGED pp
            ELSE step' = [step EXCEPT ![a] = "prompt"] /\ pp' = [pp EXCEPT ![a] = TRUE]
       ELSE step' = [step EXCEPT ![a] = "look"] /\ UNCHANGED pp
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, goes, noted,
                   due, wkey, req, pend, restarts, ghosts, moveVars>>

\* Claude Code's own wait, watched: ended with no turn (Esc, an exit), it is the menu's stop;
\* still shown once the reset passed, a person's prompt (the margin is left abstract: this step
\* may come before the wait goes on, and its prompt is then withdrawn). Under TrustOwnWait
\* nothing watches it.
Abandoned(a) ==
    /\ Break # "TrustOwnWait"
    /\ step[a] = "own" /\ cc[a] \notin {"working", "done"}
    /\ ~live[a] \/ screen[a] # "wait"
    /\ step' = [step EXCEPT ![a] = "look"]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, pp, goes,
                   noted, due, wkey, req, pend, restarts, ghosts, moveVars>>

Overdue(a) ==
    /\ Break # "TrustOwnWait"
    /\ step[a] = "own" /\ live[a] /\ screen[a] = "wait" /\ Passed(lim[a])
    /\ step' = [step EXCEPT ![a] = "prompt"]
    /\ pp' = [pp EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, goes, noted,
                   due, wkey, req, pend, restarts, ghosts, moveVars>>

\* At the reset, the agent row says first that a word to go on is owed, and counts it once per
\* limit; past Bound go-ons in a row, a person's prompt instead. Under IgnoreOwnWait a word goes
\* while Claude Code's own wait shows; under NoBound the go-ons are not counted. A word
\* sent again for a limit already counted (`noted`, a person's "go on" after its word failed) is
\* not one more go-on in a row, in `goes` or in `streak` (F-441c).
GoOn(a) ==
    /\ step[a] = "idle" \/ (Break = "IgnoreOwnWait" /\ step[a] = "own")
    /\ cc[a] \notin {"working", "done"} /\ ~acct[a]
    /\ Passed(lim[a]) /\ Current(a)
    /\ IF goes[a] >= Bound /\ Break # "NoBound"
       THEN /\ step' = [step EXCEPT ![a] = "prompt"]
            /\ pp' = [pp EXCEPT ![a] = TRUE]
            /\ UNCHANGED <<goes, noted, streak>>
       ELSE /\ step' = [step EXCEPT ![a] = "send"]
            /\ goes' = [goes EXCEPT ![a] = IF noted[a] # lim[a] THEN @ + 1 ELSE @]
            /\ noted' = [noted EXCEPT ![a] = lim[a]]
            /\ streak' = [streak EXCEPT ![a] = IF noted[a] # lim[a] THEN @ + 1 ELSE @]
            /\ UNCHANGED pp
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, due, wkey,
                   req, pend, restarts, stored, ownGone, pressedOn, grants, wrong, moveVars, moves>>

\* Mailbox stores the word under a's key for the limit, then the agent row says it is on its
\* way; a restart between the two sends it again, and the key stores nothing more. Under NoKey
\* every send stores a row. The turn not running here (`cc`) is the transcript's witness
\* (Witness).
Send(a) ==
    /\ step[a] = "send" /\ pend[a] = 0 /\ Current(a)
    /\ cc[a] \notin {"working", "done"}
    /\ IF wkey[a] # lim[a] \/ Break = "NoKey"
       THEN /\ due' = [due EXCEPT ![a] = @ + 1]
            /\ wkey' = [wkey EXCEPT ![a] = lim[a]]
            /\ stored' = [stored EXCEPT ![a][lim[a]] = @ + 1]
       ELSE UNCHANGED <<due, wkey, stored>>
    /\ pend' = [pend EXCEPT ![a] = lim[a]]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, req, restarts, ownGone, pressedOn,
                   streak, grants, wrong, moveVars, moves>>

\* The word's send fails (F-441): Mailbox or Delegates refused it, its outcome is unknown (it
\* may be stored), or a restart cut its claim. The row is the `limit` prompt, its go-on counted
\* (`noted`), whose deadline sends it again below Bound (PromptDeadline). Bounded with a
\* person's acts, as the outside's. A failure is read only while no turn ran after the limit
\* (F-566): Delegates reads the turn again as it takes the word, and a turn after the limit is
\* its refusal `not_limited`, which is no failure; Continued clears the row. Under StalePrompt
\* that refusal opens the prompt, while the session works.
WordFails(a) ==
    /\ Outside
    /\ step[a] = "send" /\ pend[a] = 0 /\ Current(a)
    /\ cc[a] \notin {"working", "done"} \/ Break = "StalePrompt"
    /\ \/ UNCHANGED <<due, wkey, stored>>
       \/ /\ wkey[a] # lim[a]
          /\ due' = [due EXCEPT ![a] = @ + 1]
          /\ wkey' = [wkey EXCEPT ![a] = lim[a]]
          /\ stored' = [stored EXCEPT ![a][lim[a]] = @ + 1]
    /\ step' = [step EXCEPT ![a] = "prompt"]
    /\ pp' = [pp EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<n, win, wm, near, ccVars, rec, seen, lim, label, byPerson, cp, goes, noted, req,
                   pend, restarts, ownGone, pressedOn, streak, grants, wrong, moveVars, moves>>

\* Mailbox's answer comes back: the row says the word of that limit is on its way.
Sent(a) ==
    /\ pend[a] > 0
    /\ pend' = [pend EXCEPT ![a] = 0]
    /\ step' = [step EXCEPT ![a] = IF @ = "send" /\ lim[a] = pend[a] THEN "word" ELSE @]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, pp, goes,
                   noted, due, wkey, req, restarts, ghosts, moveVars>>

\* Mailbox hands a word into an ended turn; to a process that is gone, by `launch`, as the
\* prompt of a resume, under a lease the gate admits.
Deliver(a) ==
    /\ due[a] > 0
    /\ \/ /\ TurnOver(a)
          /\ UNCHANGED <<live, grants, wrong>>
       \/ /\ ~live[a] /\ AdmitFor(a)
          /\ live' = [live EXCEPT ![a] = TRUE]
          /\ grants' = grants + 1
          /\ wrong' = IF Limited /\ InScope(a) THEN wrong \cup {"resumed while limited"} ELSE wrong
    /\ due' = [due EXCEPT ![a] = @ - 1]
    /\ cc' = [cc EXCEPT ![a] = "working"]
    /\ screen' = [screen EXCEPT ![a] = "input"]
    /\ UNCHANGED <<n, win, wm, near, autos, stale, hits, hitLim, menus, outside, rec, rowVars, wkey,
                   req, pend, restarts, stored, ownGone, pressedOn, streak, moveVars, moves>>

\* A turn ran after the limit: a's own wait, the word, a person. The row is no longer limited,
\* and its open prompts are withdrawn. The turn is read after the record in the record's own
\* transcript, so only a turn of the conversation the record is in (F-498): one moved keeps it,
\* its conversation copied; one started anew has none.
Continued(a) ==
    /\ lim[a] > 0 /\ cc[a] \in {"working", "done"} /\ ~acct[a] /\ limConv[a] = conv[a]
    /\ lim' = [lim EXCEPT ![a] = 0]
    /\ step' = [step EXCEPT ![a] = "none"]
    /\ cp' = [cp EXCEPT ![a] = FALSE]
    /\ pp' = [pp EXCEPT ![a] = FALSE]
    /\ listed' = listed \ {a}
    /\ asked' = [asked EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<amoves, due_dl, dlMove>>
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, label, byPerson, goes, noted, due,
                   wkey, req, pend, restarts, ghosts, moveVars>>

\* A turn that ended by itself ends the go-ons in a row.
Ended(a) ==
    /\ lim[a] = 0 /\ cc[a] = "done" /\ goes[a] > 0
    /\ goes' = [goes EXCEPT ![a] = 0]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, step, label, byPerson, cp, pp,
                   noted, due, wkey, req, pend, restarts, ghosts, moveVars>>

\* A person answers the limit prompt, "go on": the go-ons in a row start again, and the screen
\* is read again. A person who saw the menu still shown after a press whose outcome is unknown
\* clears that press by this answer, so the menu may be pressed once more.
AnswerLimit(a) ==
    /\ Outside
    /\ pp[a]
    /\ pp' = [pp EXCEPT ![a] = FALSE]
    /\ goes' = [goes EXCEPT ![a] = 0]
    /\ streak' = [streak EXCEPT ![a] = 0]
    /\ step' = [step EXCEPT ![a] = IF @ # "prompt" THEN @ ELSE IF acct[a] THEN "idle" ELSE "look"]
    /\ pressedOn' = [pressedOn EXCEPT ![a] = 0]
    /\ UNCHANGED <<n, win, wm, near, ccVars, rec, seen, lim, label, byPerson, cp, noted, due, wkey, req,
                   pend, restarts, stored, ownGone, grants, wrong, moveVars, moves>>

\* The transcript's witness (F-441): the newest record of a is its limit record, and no user or
\* assistant record follows it. It says no turn ran yet, whatever the screen shows, and only
\* under BlindGoesOn does it go on alone; F-441b's Mailbox reads it at delivery.
Witness(a) == cc[a] \in {"hit", "idle"}   \* the same as cc[a] \notin {"working", "done"}

\* The margin past the reset (2 min): Claude Code's own wait that goes on went on within it (50 s
\* measured, F-181), so a wait still shown then is one that will not go on (stale). This is time,
\* not what the framework reads: the healer's deadline comes after the margin.
Margin(a) == ~(live[a] /\ screen[a] = "wait" /\ ~stale[a])

\* A prompt no one answered goes on by itself at its deadline (F-441): its limit passed, its
\* record read, fewer than Bound go-ons in a row, its turn not running, the margin passed, and,
\* by what the reader saw: the process gone, or the screen placed as an ended turn. A screen
\* placed as the menu or Claude Code's own wait stays a person's: a word there may go into a turn
\* that runs. So does a screen it could not place (`blind`), whatever the transcript's witness
\* says (F-441c): the witness says no turn ran yet, never that none will, and the real screen
\* may be the menu whose "wait" a person picks. F-441b's delivery read lifts this. Under
\* BlindGoesOn the witness alone goes on.
GoesOnAt(a) ==
    /\ Passed(lim[a]) /\ Current(a) /\ ~acct[a] /\ goes[a] < Bound
    /\ cc[a] \notin {"working", "done"}
    /\ Margin(a)
    /\ \/ ~live[a]
       \/ ~blind[a] /\ screen[a] = "input"
       \/ blind[a] /\ Witness(a) /\ Break = "BlindGoesOn"

\* An agent's own limit prompt at its deadline. With no word counted for this limit, the row is
\* `idle`, and GoOn sends the word. After a word of this limit failed (refused, unknown or cut:
\* `noted` is this limit), the deadline is the next `look_after`, and the word is sent again as
\* one more go-on in a row, below Bound; past it the prompt is a person's (PersonsOnly), and the
\* code raises the symptom `stuck_limit`. Under NoDeadline it waits for an answer for good.
PromptDeadline(a) ==
    /\ Break # "NoDeadline"
    /\ step[a] = "prompt" /\ pp[a] /\ GoesOnAt(a)
    /\ pp' = [pp EXCEPT ![a] = FALSE]
    /\ IF noted[a] # lim[a]
       THEN /\ step' = [step EXCEPT ![a] = "idle"]
            /\ UNCHANGED <<goes, streak>>
       ELSE /\ step' = [step EXCEPT ![a] = "send"]
            /\ goes' = [goes EXCEPT ![a] = @ + 1]
            /\ streak' = [streak EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, noted,
                   due, wkey, req, pend, restarts, stored, ownGone, pressedOn, grants, wrong,
                   moveVars, moves>>

\* Time reaches the account's prompt's deadline for a main it lists (`main_move_after` after
\* it joined). Only a ghost: AccountDeadline's move waits for it.
Tick(a) ==
    /\ a \in listed /\ ~due_dl[a]
    /\ due_dl' = [due_dl EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<listed, asked, amoves, dlMove>>
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   ghosts, moveVars>>

\* The account's prompt at its deadline, for one main it lists (F-441): past `main_move_after`,
\* while another account has room and the reset is ahead, the main moves as if ticked by an
\* answer (`asked`, `amoves`); with no room, it waits, and at the reset plus the margin goes on
\* as PromptDeadline does. Either way it leaves the prompt. The move waits for the deadline
\* (`due_dl`, Tick); under EarlyMove it does not. In the code the move is the framework's
\* remedy `move` of kind `limit_far`, on its allow-list and within its cap; off or capped, the
\* main waits and goes on, which this step's choice of branch leaves open.
AccountDeadline(a) ==
    /\ Break # "NoDeadline"
    /\ a \in listed /\ step[a] = "prompt"
    /\ \/ /\ Others /\ room /\ ~Passed(lim[a]) /\ Current(a)
          /\ due_dl[a] \/ Break = "EarlyMove"
          /\ step' = [step EXCEPT ![a] = "move"]
          /\ mvBy' = [mvBy EXCEPT ![a] = TRUE]
          /\ asked' = [asked EXCEPT ![a] = TRUE]
          /\ amoves' = [amoves EXCEPT ![a][lim[a]] = @ + 1]
          /\ dlMove' = [dlMove EXCEPT ![a] = TRUE]
       \/ /\ GoesOnAt(a)
          /\ step' = [step EXCEPT ![a] = "idle"]
          /\ UNCHANGED <<mvBy, asked, amoves, dlMove>>
    /\ listed' = listed \ {a}
    /\ UNCHANGED due_dl
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, pp, goes,
                   noted, due, wkey, req, pend, restarts, ghosts, far, room, where, mv, held>>

\* A person answers the limit prompt "leave": the limit is theirs, and nothing acts on it until
\* a turn runs (Continued) or a new record is read (Read).
Leave(a) ==
    /\ Outside
    /\ pp[a] /\ step[a] = "prompt"
    /\ pp' = [pp EXCEPT ![a] = FALSE]
    /\ step' = [step EXCEPT ![a] = "left"]
    /\ UNCHANGED <<n, win, wm, near, ccVars, rec, seen, lim, label, byPerson, cp, goes, noted, due,
                   wkey, req, pend, restarts, ghosts, moveVars>>

\* Another usable account has room, or no longer has: another agent's use, its reset. Its
\* room is its own, never its usage credits.
Rooms ==
    /\ Others
    /\ room' = ~room
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   ghosts, far, where, mv, mvBy, held>>

\* Before the reset, an agent whose limit's reset is more than `move_after` away (`far`), with
\* another usable account that has room, is moved: the agent row says first that this limit's
\* move is claimed (the act's row in Acts), once per limit. A delegate moves on its own; a main
\* session never does: its limit prompt opens, offering the move beside the wait. Under MoveMain
\* a main moves as a delegate does; under MoveTwice the claim is not checked. A swept
\* delegate (F-416b) is moved from `look` too, before its screen is read, and a row limited by
\* the account's record alone once its turn ended: a running one's turn ends by itself or at
\* the limit, its own record then.
\* A main in Pooled (F-416c) is not asked on its own: it joins its account's one prompt, which
\* lists every main asked for the limit (`listed`), each ticked to move. Under AskTwice a pooled
\* main's claim is not checked, so it may be asked again for a limit it was asked for.
Away(a) ==
    /\ Others
    /\ step[a] \in {"idle", "own"} \/ (step[a] = "look" /\ a \in Swept)
    /\ cc[a] \notin {"working", "done"} \/ (acct[a] /\ cc[a] = "done")
    /\ ~Passed(lim[a]) /\ far /\ room /\ Current(a)
    /\ mv[a] # lim[a] \/ Break = "MoveTwice" \/ (Break = "AskTwice" /\ a \in Pooled)
    /\ mv' = [mv EXCEPT ![a] = lim[a]]
    /\ IF a \in Mains /\ Break # "MoveMain"
       THEN /\ step' = [step EXCEPT ![a] = "prompt"]
            /\ pp' = [pp EXCEPT ![a] = a \notin Pooled]
            /\ listed' = IF a \in Pooled THEN listed \cup {a} ELSE listed
            /\ due_dl' = IF a \in Pooled THEN [due_dl EXCEPT ![a] = FALSE] ELSE due_dl
            /\ UNCHANGED mvBy
       ELSE /\ step' = [step EXCEPT ![a] = "move"]
            /\ mvBy' = [mvBy EXCEPT ![a] = FALSE]
            /\ UNCHANGED <<pp, listed, due_dl>>
    /\ UNCHANGED <<asked, amoves, dlMove>>
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, goes, noted,
                   due, wkey, req, pend, restarts, ghosts, far, room, where, held>>

\* A person answers a limit prompt "move": the move is theirs, a main's or a delegate's.
AnswerMove(a) ==
    /\ Outside
    /\ Others /\ pp[a] /\ step[a] = "prompt"
    /\ pp' = [pp EXCEPT ![a] = FALSE]
    /\ step' = [step EXCEPT ![a] = "move"]
    /\ mvBy' = [mvBy EXCEPT ![a] = TRUE]
    /\ asked' = IF a \in Pooled THEN [asked EXCEPT ![a] = TRUE] ELSE asked
    /\ UNCHANGED <<listed, amoves, due_dl, dlMove>>
    /\ goes' = [goes EXCEPT ![a] = 0]
    /\ streak' = [streak EXCEPT ![a] = 0]
    /\ UNCHANGED <<n, win, wm, near, ccVars, rec, seen, lim, label, byPerson, cp, noted, due, wkey, req,
                   pend, restarts, stored, ownGone, pressedOn, grants, wrong, far, room, where, mv,
                   moves, held>>

\* A person answers the account's one prompt (F-416c) with the mains to move, `moving`, a set of
\* those it lists; "wait" is the empty set. Each main ticked moves as by its own "move" answer,
\* once; each other one waits as by "go on". The prompt closes with the answer, and has no
\* deadline. Under MoveListed every main it lists moves, ticked or not.
AnswerAccount(moving) ==
    /\ Outside
    /\ Others /\ listed # {} /\ moving \subseteq listed
    /\ LET moves_ == IF Break = "MoveListed" THEN listed ELSE moving
       IN  /\ step' = [a \in Agents |->
                         IF a \in moves_ THEN "move" ELSE IF a \in listed THEN "look" ELSE step[a]]
           /\ mvBy' = [a \in Agents |-> a \in moves_ \/ mvBy[a]]
           /\ amoves' = [a \in Agents |->
                           IF a \in moves_ THEN [amoves[a] EXCEPT ![lim[a]] = @ + 1] ELSE amoves[a]]
    /\ asked' = [a \in Agents |-> a \in moving \/ asked[a]]
    /\ goes' = [a \in Agents |-> IF a \in listed THEN 0 ELSE goes[a]]
    /\ streak' = [a \in Agents |-> IF a \in listed THEN 0 ELSE streak[a]]
    /\ listed' = {}
    /\ UNCHANGED <<due_dl, dlMove>>
    /\ UNCHANGED <<n, win, wm, near, ccVars, rec, seen, lim, label, byPerson, cp, pp, noted, due, wkey,
                   req, pend, restarts, stored, ownGone, pressedOn, grants, wrong, far, room, where,
                   mv, moves, held>>

\* The claimed move's word to go on, stored first under the limit's key and held while the agent
\* is limited (F-191; its carrying by the move's resume is Move.tla's WordStored), so a failed
\* move's word at the reset is the same row. A delegate whose report was taken and whose session
\* lives (Finished: an interactive one after its report, a later turn of it at the limit) gets
\* it as any agent does (F-415): its turn at the limit is still to go on after the move, and its
\* report stays taken. Under RefuseFinished it is refused for such a row, and nothing goes on.
Hold(a) ==
    /\ step[a] = "move" /\ held[a] # lim[a] /\ cc[a] \notin {"working", "done"} /\ Current(a)
    /\ ~acct[a]
    /\ ~(Break = "RefuseFinished" /\ reported[a])
    /\ held' = [held EXCEPT ![a] = lim[a]]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   ghosts, far, room, where, mv, mvBy>>

\* The Mover's one move, decided on the newest record: drained, ended, the conversation
\* copied, resumed on the other account under its name and session id, where it runs. Refused
\* (no account with room) or failed, it stays here, limited and idle, and a limit prompt tells a
\* person. Unknown, it may have moved: a person's prompt, never a second move.
Moved(a) ==
    /\ where' = [where EXCEPT ![a] = "there"]
    /\ live' = [live EXCEPT ![a] = TRUE]
    /\ cc' = [cc EXCEPT ![a] = "working"]
    /\ screen' = [screen EXCEPT ![a] = "input"]
    /\ stale' = [stale EXCEPT ![a] = FALSE]
    /\ acct' = [acct EXCEPT ![a] = FALSE]

\* A row limited by the account's record alone (acct, F-416b) has no word held: it moves idle,
\* or once its running turn ended; while the turn runs the Mover's drain may fail it to the
\* prompt. Moved, its row is not limited: the limit was the other account's.
MoveAct(a) ==
    /\ step[a] = "move" /\ Current(a)
    /\ acct[a] \/ (cc[a] \notin {"working", "done"} /\ held[a] = lim[a])
    /\ moves' = [moves EXCEPT ![a][lim[a]] = IF mvBy[a] THEN @ ELSE @ + 1]
    /\ wrong' =
           wrong \cup (IF a \in Mains /\ ~(mvBy[a] /\ (asked[a] \/ a \notin Pooled))
                        THEN {"moved a main unasked"} ELSE {})
                 \cup (IF a \in Mains /\ dlMove[a] /\ ~due_dl[a]
                        THEN {"moved a main early"} ELSE {})
    /\ asked' = [asked EXCEPT ![a] = FALSE]
    /\ dlMove' = [dlMove EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<listed, amoves, due_dl>>
    /\ \/ /\ room /\ cc[a] # "working" /\ Moved(a)
          /\ step' = [step EXCEPT ![a] = IF acct[a] THEN "none" ELSE "moved"]
          /\ lim' = [lim EXCEPT ![a] = IF acct[a] THEN 0 ELSE @]
          /\ UNCHANGED pp
       \/ /\ step' = [step EXCEPT ![a] = "prompt"]
          /\ pp' = [pp EXCEPT ![a] = TRUE]
          /\ UNCHANGED <<cc, screen, live, stale, where, lim, acct>>
       \/ /\ room /\ cc[a] # "working" /\ Moved(a)
          /\ step' = [step EXCEPT ![a] = "prompt"]
          /\ pp' = [pp EXCEPT ![a] = TRUE]
          /\ UNCHANGED lim
    /\ UNCHANGED <<n, win, wm, near, autos, hits, hitLim, menus, outside, rec, seen, label,
                   byPerson, cp, goes, noted, due, wkey, req, pend, restarts, stored, ownGone,
                   pressedOn, streak, grants, far, room, mv, mvBy, held, limConv, limWhere>>

\* Usage's record of the account, far from its reset or not, is written onto a live delegate's
\* row that has no limit (F-416b): `limited` by it, its own record none, waiting. Its move is
\* Away's. Under WaitTurn it is not: a delegate is limited only by its own turn.
Mark(a) ==
    /\ Break # "WaitTurn"
    /\ a \in Swept /\ lim[a] = 0 /\ live[a] /\ where[a] = "here" /\ Limited /\ Current(a)
    /\ Holds(a)
    /\ lim' = [lim EXCEPT ![a] = rec]
    /\ step' = [step EXCEPT ![a] = "idle"]
    /\ acct' = [acct EXCEPT ![a] = TRUE]
    /\ limConv' = [limConv EXCEPT ![a] = conv[a]]
    /\ limWhere' = [limWhere EXCEPT ![a] = where[a]]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, label, byPerson, cp, pp, goes, noted,
                   due, wkey, req, pend, restarts, ghosts, moveVars>>

\* At the reset a row limited by the account's record alone is not limited any more, and its
\* prompt is withdrawn: it has no turn to go on, so no word goes (GoOn is its own record's).
AcctEnds(a) ==
    /\ acct[a] /\ Passed(lim[a]) /\ step[a] # "move"
    /\ lim' = [lim EXCEPT ![a] = 0]
    /\ step' = [step EXCEPT ![a] = "none"]
    /\ pp' = [pp EXCEPT ![a] = FALSE]
    /\ acct' = [acct EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, label, byPerson, cp, goes, noted,
                   due, wkey, req, pend, restarts, ghosts, moveVars, limConv, limWhere>>

\* A start begins a anew as a new conversation (F-498): its process gone, a person's or a main's
\* start under a new session id, on another account with room, or on this one where the gate
\* admits it. Its new transcript has no record of the limit: no turn of it follows the record
\* (Continued), and no record of the old one is read after it (a start comes once the old
\* record was read; the reader reads the conversation the row runs as). Bounded with a person's
\* acts.
NewSession(a) ==
    /\ Outside
    /\ a \in Renewed /\ ~live[a] /\ step[a] # "move" /\ seen[a] = hits[a]
    /\ \/ Others /\ room /\ where' = [where EXCEPT ![a] = "there"] /\ UNCHANGED grants
       \/ AdmitFor(a) /\ where' = [where EXCEPT ![a] = "here"] /\ grants' = grants + 1
    /\ conv' = [conv EXCEPT ![a] = @ + 1]
    /\ live' = [live EXCEPT ![a] = TRUE]
    /\ cc' = [cc EXCEPT ![a] = "working"]
    /\ screen' = [screen EXCEPT ![a] = "input"]
    /\ stale' = [stale EXCEPT ![a] = FALSE]
    /\ autos' = [autos EXCEPT ![a] = 0]
    /\ blind' = [blind EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<n, win, wm, near, hits, hitLim, menus, rec, rowVars, due, wkey, req, pend,
                   restarts, stored, ownGone, pressedOn, streak, moves, wrong, far, room, mv,
                   mvBy, held, reported, startVars, acct, poolVars, limConv, limWhere>>

\* A limit that is not a's now (F-498): read from another conversation than the one a runs as,
\* or on another account than the one it runs on (a start anew, a move). It is cleared as
\* Continued clears one, its prompts withdrawn, its counts kept: a runs where it does not apply,
\* so Mailbox hands it its rows again. Under KeepForeign it stays.
Foreign(a) ==
    /\ Break # "KeepForeign"
    /\ lim[a] > 0 /\ ~Belongs(a)
    /\ lim' = [lim EXCEPT ![a] = 0]
    /\ step' = [step EXCEPT ![a] = "none"]
    /\ cp' = [cp EXCEPT ![a] = FALSE]
    /\ pp' = [pp EXCEPT ![a] = FALSE]
    /\ acct' = [acct EXCEPT ![a] = FALSE]
    /\ listed' = listed \ {a}
    /\ asked' = [asked EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<amoves, due_dl, dlMove>>
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, label, byPerson, goes, noted, due,
                   wkey, req, pend, restarts, ghosts, moveVars, limConv, limWhere>>

\* Usage reads a moved agent's transcript under the other account, where the move copied it with
\* its limit records (F-498). No limit is reached on the other account in this spec, so a mark
\* there from a copied record is always foreign. The design takes no such mark: the record's
\* reset is not the other account's window, whose own reading is under its limit. Under
\* CopiedMarks it is taken.
ReadCopied(a) ==
    /\ Break = "CopiedMarks"
    /\ where[a] = "there" /\ hits[a] > 0
    /\ wrong' = wrong \cup {"marked another account"}
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   stored, ownGone, pressedOn, streak, grants, moves, moveVars>>

\* Delegates reads a headless delegate's turn from its stream: the `result` that ends the turn
\* its brief (or its word to go on) began is its report, and its work ends there. A result at a
\* limit (`api_error: "usage_limit_reached"`) is not one (F-186's new-1): the turn is still
\* open, and the word at the reset goes on with it. Under LimitReport it is taken as the report.
Report(a) ==
    /\ a \in Headless \ Mains /\ ~reported[a]
    /\ cc[a] = "done" \/ (Break = "LimitReport" /\ cc[a] = "hit")
    /\ reported' = [reported EXCEPT ![a] = TRUE]
    /\ wrong' = IF cc[a] = "hit" THEN wrong \cup {"reported a limit"} ELSE wrong
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   stored, ownGone, pressedOn, streak, grants, moves, moveVars, startVars, blind,
                   acct, poolVars, sessVars>>

\* A start of new work is asked for: a delegate's, a main's, or a resume that must leave its
\* account.
StartAsked ==
    /\ Starts /\ sr = "none"
    /\ sr' = "new"
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   ghosts, moveVars, reported, sAt, sp, sb, st, blind, acct, poolVars, sessVars>>

\* Its owner picks its account on Usage's record (Usage.pick): another usable account with
\* room takes it; this one only while its record says it is not limited. Refused at a limit
\* (StartRefusedAtLimit), the row is written `waiting` for the soonest reset, its limit prompt
\* open. A row picked again at its reset that meets a newer limit waits for that one.
Pick ==
    /\ sr \in {"new", "again"}
    /\ CASE Others /\ room ->
              sr' = "there" /\ UNCHANGED <<sAt, sp, sb, grants>>
         [] LimitsStart ->
              /\ sr' = "waiting" /\ sAt' = rec /\ sp' = TRUE /\ sb' = FALSE
              /\ UNCHANGED grants
         [] OTHER ->
              sr' = "granted" /\ grants' = grants + 1 /\ UNCHANGED <<sAt, sp, sb>>
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts, st,
                   stored, ownGone, pressedOn, streak, wrong, moveVars, moves, reported, blind,
                   acct, poolVars, sessVars>>

\* The pick's account checks could not tell (F-932). A new start's caller is answered unknown,
\* and no row is written. A row picked again is asked again at the next tick, until its bound;
\* past it the row is given up. Under AskUnbounded it is never given up; under GiveUpFirst it is
\* given up at once.
PickUnsure ==
    /\ sr \in {"new", "again"}
    /\ CASE sr = "new" -> sr' = "none" /\ UNCHANGED st
         [] (sb /\ Break # "AskUnbounded") \/ Break = "GiveUpFirst" ->
              sr' = "unchecked" /\ UNCHANGED st
         [] OTHER -> st' = ~st /\ UNCHANGED sr
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   ghosts, moveVars, reported, sAt, sp, sb, blind, acct, poolVars, sessVars>>

\* Time passes the bound of a row picked again: its reset plus the margin plus `resume_wait`.
StartBound ==
    /\ sr = "again" /\ ~sb
    /\ sb' = TRUE
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   ghosts, moveVars, reported, sr, sAt, sp, st, blind, acct, poolVars, sessVars>>

\* A person answers the start's limit prompt "wait": the row waits for its reset as it would.
AnswerWait ==
    /\ Outside
    /\ sr = "waiting" /\ sp
    /\ sp' = FALSE
    /\ UNCHANGED <<n, win, wm, near, ccVars, rec, rowVars, due, wkey, req, pend, restarts, ghosts,
                   moveVars, reported, sr, sAt, sb, st, blind, acct, poolVars, sessVars>>

\* ... or "leave": the row is refused, `left`, and nothing starts.
AnswerLeave ==
    /\ Outside
    /\ sr = "waiting" /\ sp
    /\ sr' = "left" /\ sp' = FALSE
    /\ UNCHANGED <<n, win, wm, near, ccVars, rec, rowVars, due, wkey, req, pend, restarts, ghosts,
                   moveVars, reported, sAt, sb, st, blind, acct, poolVars, sessVars>>

\* Its deadline, the reset plus the margin, takes the default, the wait, as the framework's.
WaitDefault ==
    /\ sr = "waiting" /\ sp /\ Passed(sAt)
    /\ sp' = FALSE
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   ghosts, moveVars, reported, sr, sAt, sb, st, blind, acct, poolVars, sessVars>>

\* At the reset plus the margin, its prompt answered or its default taken, the owner picks again
\* under the row's own request id (Pick). Under NoRepick it starts on the pick it was refused by.
StartAtReset ==
    /\ sr = "waiting" /\ ~sp /\ Passed(sAt)
    /\ IF Break = "NoRepick"
       THEN sr' = "granted" /\ grants' = grants + 1
       ELSE sr' = "again" /\ UNCHANGED grants
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, req, pend, restarts,
                   stored, ownGone, pressedOn, streak, wrong, moveVars, moves, reported, sAt, sp,
                   sb, st, blind, acct, poolVars, sessVars>>

\* The Scheduler answers the other request at once: granted only where the gate admits.
Answer ==
    /\ req = "asked"
    /\ IF Admit
       THEN req' = "granted" /\ grants' = grants + 1
       ELSE req' = "refused" /\ UNCHANGED grants
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, rowVars, due, wkey, pend, restarts, stored,
                   ownGone, pressedOn, streak, wrong, moveVars, moves>>

\* A restart of the framework: its memory goes, every row stays.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ pend' = [a \in Agents |-> 0]
    \* A move claimed and not yet acted on: the claim a restart cut is a person's prompt
    \* (Heal.tla's Ask), never acted on again.
    /\ step' = [a \in Agents |-> IF step[a] = "move" THEN "prompt" ELSE step[a]]
    /\ pp' = [a \in Agents |-> pp[a] \/ step[a] = "move"]
    \* A start's row stays: a waiting one's timer is set again from it, and one picked again
    \* at its reset waits to be picked again. A start whose row was not yet written is cut.
    /\ sr' = CASE sr = "new" -> "cut" [] sr = "again" -> "waiting" [] OTHER -> sr
    /\ UNCHANGED <<n, win, wm, near, ccVars, outside, rec, seen, lim, label, byPerson, cp, goes, noted,
                   due, wkey, req, ghosts, moveVars, reported, sAt, sp, sb, st, blind, acct, poolVars, sessVars>>

-----------------------------------------------------------------------------

Init ==
    /\ n = 0 /\ win = "open" /\ wm = "account" /\ near = FALSE /\ far = FALSE
    /\ room \in IF Others THEN BOOLEAN ELSE {FALSE}
    /\ where = [a \in Agents |-> "here"]
    /\ mv = [a \in Agents |-> 0]
    /\ mvBy = [a \in Agents |-> FALSE]
    /\ reported = [a \in Agents |-> a \in Finished]
    /\ held = [a \in Agents |-> 0]
    /\ acct = [a \in Agents |-> FALSE]
    /\ listed = {} /\ asked = [a \in Agents |-> FALSE]
    /\ due_dl = [a \in Agents |-> FALSE] /\ dlMove = [a \in Agents |-> FALSE]
    /\ amoves = [a \in Agents |-> [k \in Limits |-> 0]]
    /\ moves =[a \in Agents |-> [k \in Limits |-> 0]]
    /\ cc = [a \in Agents |-> "working"]
    /\ screen = [a \in Agents |-> "input"]
    /\ live = [a \in Agents |-> TRUE]
    /\ autos = [a \in Agents |-> 0]
    /\ stale = [a \in Agents |-> FALSE]
    /\ hits = [a \in Agents |-> 0]
    /\ hitLim = [a \in Agents |-> 0]
    /\ menus = [a \in Agents |-> 0]
    /\ blind = [a \in Agents |-> FALSE]
    /\ conv = [a \in Agents |-> 0]
    /\ limConv = [a \in Agents |-> 0]
    /\ limWhere = [a \in Agents |-> "here"]
    /\ outside = 0
    /\ rec = 0
    /\ seen = [a \in Agents |-> 0]
    /\ lim = [a \in Agents |-> 0]
    /\ step = [a \in Agents |-> "none"]
    /\ label = [a \in Agents |-> "stop"]
    /\ byPerson = [a \in Agents |-> FALSE]
    /\ cp = [a \in Agents |-> FALSE]
    /\ pp = [a \in Agents |-> FALSE]
    /\ goes = [a \in Agents |-> 0]
    /\ noted = [a \in Agents |-> 0]
    /\ due = [a \in Agents |-> 0]
    /\ wkey = [a \in Agents |-> 0]
    /\ req = "none"
    /\ pend = [a \in Agents |-> 0]
    /\ restarts = 0
    /\ sr = "none" /\ sAt = 0 /\ sp = FALSE /\ sb = FALSE /\ st = FALSE
    /\ stored = [a \in Agents |-> [k \in Limits |-> 0]]
    /\ ownGone = [a \in Agents |-> {}]
    /\ pressedOn = [a \in Agents |-> 0]
    /\ streak = [a \in Agents |-> 0]
    /\ grants = 0
    /\ wrong = {}

Framework(a) ==
    \/ Look(a) \/ CreditsDefault(a) \/ CreditsGone(a) \/ Press(a) \/ Unsure(a)
    \/ Abandoned(a) \/ Overdue(a) \/ GoOn(a) \/ Send(a) \/ Sent(a) \/ Deliver(a) \/ Ended(a)
    \/ Hold(a) \/ PromptDeadline(a)

\* The steps that write the account's prompt (`listed`) or the ghosts of its answer.
PoolSteps(a) ==
    Continued(a) \/ Away(a) \/ LookBound(a) \/ AnswerMove(a) \/ AccountDeadline(a) \/ Tick(a)

\* The framework's steps that write `acct`.
RowFramework(a) == Read(a) \/ Mark(a) \/ AcctEnds(a)

Person(a) ==
    \/ GoesStale(a) \/ Esc(a) \/ Type(a) \/ Exit(a) \/ AnswerLimit(a) \/ Leave(a) \/ WordFails(a)
    \/ \E l \in {"stop", "wait", "spend"} : Choose(a, l)
    \/ \E l \in Labels : AnswerCredits(a, l)

Start == StartAsked \/ Pick \/ PickUnsure \/ StartBound \/ AnswerWait \/ AnswerLeave \/ WaitDefault \/ StartAtReset

Next ==
    \/ Kept(Close \/ Reset \/ Ask \/ Answer \/ Rooms \/ Nears \/ Elsewhere)
    \/ Restart \/ Start
    \/ \E moving \in SUBSET listed : KeptPool(AnswerAccount(moving))
    \/ \E a \in Agents :
          \/ Kept(Hit(a) \/ TurnEnds(a) \/ AutoGo(a) \/ Framework(a) \/ Person(a))
          \/ KeptRow(RowFramework(a))
          \/ KeptPool(PoolSteps(a))
          \/ Base(MoveAct(a)) \/ Base(Foreign(a)) \/ Kept(ReadCopied(a))
          \/ NewSession(a)
          \/ Report(a)
          \/ Blind(a) \/ Sees(a)

Fairness ==
    /\ WF_vars(Kept(Reset)) /\ WF_vars(Kept(Answer)) /\ WF_vars(Kept(Nears))
    /\ WF_vars(Pick \/ PickUnsure) /\ WF_vars(StartBound) /\ WF_vars(WaitDefault)
    /\ WF_vars(StartAtReset)
    /\ \A a \in Agents :
          /\ WF_vars(Kept(Hit(a))) /\ WF_vars(Kept(AutoGo(a)))
          /\ WF_vars(KeptRow(Read(a))) /\ WF_vars(Kept(Look(a))) /\ WF_vars(Kept(CreditsDefault(a)))
          /\ WF_vars(Kept(CreditsGone(a))) /\ WF_vars(Kept(Press(a))) /\ WF_vars(Kept(Unsure(a)))
          /\ WF_vars(Kept(Abandoned(a))) /\ WF_vars(Kept(Overdue(a))) /\ WF_vars(Kept(GoOn(a)))
          /\ WF_vars(Kept(Send(a))) /\ WF_vars(Kept(Sent(a))) /\ WF_vars(Kept(Deliver(a)))
          /\ WF_vars(KeptPool(Continued(a))) /\ WF_vars(Kept(Ended(a)))
          /\ WF_vars(KeptPool(Away(a))) /\ WF_vars(Kept(Hold(a))) /\ WF_vars(Base(MoveAct(a)))
          /\ WF_vars(KeptPool(LookBound(a))) /\ WF_vars(KeptRow(Mark(a)))
          /\ WF_vars(KeptRow(AcctEnds(a))) /\ WF_vars(Base(Foreign(a)))
          \* A prompt past its deadline is read again every `look_after` (F-441c), so a deadline
          \* enabled again and again, as its screen is placed again, is taken. Under NoWakeAgain
          \* it is read once, and only a deadline that stays enabled is taken.
          /\ IF Break = "NoWakeAgain"
             THEN WF_vars(Kept(PromptDeadline(a))) /\ WF_vars(KeptPool(AccountDeadline(a)))
             ELSE SF_vars(Kept(PromptDeadline(a))) /\ SF_vars(KeptPool(AccountDeadline(a)))
          /\ WF_vars(KeptPool(Tick(a)))
          \* A swept delegate's move is claimed at a check that finds room, however often the other
          \* account's room comes and goes: its look waits for that move, not the screen.
          /\ a \in Swept => SF_vars(KeptPool(Away(a)))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ n \in Limits /\ win \in {"open", "closed"} /\ wm \in {"account", "model"}
    /\ near \in BOOLEAN
    /\ cc \in [Agents -> {"working", "done", "hit", "idle"}]
    /\ screen \in [Agents -> {"input", "menu", "wait"}]
    /\ live \in [Agents -> BOOLEAN] /\ autos \in [Agents -> Nat]
    /\ stale \in [Agents -> BOOLEAN]
    /\ hits \in [Agents -> Nat] /\ hitLim \in [Agents -> Limits] /\ menus \in [Agents -> Nat]
    /\ blind \in [Agents -> BOOLEAN]
    /\ outside \in 0..MaxOutside
    /\ rec \in Limits /\ seen \in [Agents -> Nat] /\ lim \in [Agents -> Limits]
    /\ step \in [Agents -> Steps] /\ label \in [Agents -> Labels]
    /\ byPerson \in [Agents -> BOOLEAN] /\ cp \in [Agents -> BOOLEAN] /\ pp \in [Agents -> BOOLEAN]
    /\ goes \in [Agents -> Nat] /\ due \in [Agents -> Nat] /\ wkey \in [Agents -> Limits]
    /\ req \in {"none", "asked", "granted", "refused"}
    /\ noted \in [Agents -> Limits]
    /\ pend \in [Agents -> Limits] /\ restarts \in 0..MaxRestarts
    /\ far \in BOOLEAN /\ room \in BOOLEAN /\ where \in [Agents -> {"here", "there"}]
    /\ mv \in [Agents -> Limits] /\ mvBy \in [Agents -> BOOLEAN] /\ held \in [Agents -> Limits]
    /\ acct \in [Agents -> BOOLEAN]
    /\ conv \in [Agents -> Nat] /\ limConv \in [Agents -> Nat]
    /\ limWhere \in [Agents -> {"here", "there"}]
    /\ listed \subseteq Pooled /\ asked \in [Agents -> BOOLEAN]
    /\ due_dl \in [Agents -> BOOLEAN] /\ dlMove \in [Agents -> BOOLEAN]
    /\ reported \in [Agents -> BOOLEAN]
    /\ sr \in StartRows /\ sAt \in Limits /\ sp \in BOOLEAN /\ sb \in BOOLEAN /\ st \in BOOLEAN

\* The start's limit prompt is its waiting row's: open only while the row waits, and a row
\* waits only for a limit Usage read.
StartPromptIsRow == /\ sp => sr = "waiting"
                    /\ sr = "waiting" => sAt > 0

\* A headless delegate's result at a limit is never its report.
LimitNotReport == "reported a limit" \notin wrong

\* No usage credits but by a person's answer: the framework presses the credits only as a
\* person answered its usage_credits prompt.
NeverSpends == "spent unasked" \notin wrong

\* No start, resume or lease is granted on an account its record says limited.
NoStartOnLimited ==
    [][grants' > grants =>
         \/ ~LimitsStart
         \* (F-564) a resume of an agent on another model than the window's
         \/ \E a \in OtherModel : ~live[a] /\ live'[a] /\ ~(Limited /\ InScope(a))]_vars

\* (F-564) A model's window holds no agent and no start on another model: no row of theirs is
\* marked by it, and no start of theirs waits for it.
OwnModelOnly ==
    /\ \A a \in OtherModel : ~(acct[a] /\ lim[a] = n /\ wm = "model")
    /\ (sr = "waiting" /\ sAt = n /\ wm = "model") => ~StartOther

\* ... and a word's resume is never admitted while the account is limited.
NoResumeOnLimited == "resumed while limited" \notin wrong

\* At most one word to go on per agent per limit, and none to an agent whose own wait went on
\* at that limit.
GoOnOnce ==
    \A a \in Agents : \A k \in Limits :
        /\ stored[a][k] <= 1
        /\ k \in ownGone[a] => stored[a][k] = 0

\* The menu is pressed at most once each time it shows, and only while it shows; once more
\* only after a person who saw it still shown cleared a press whose outcome is unknown.
MenuPressedOnce == {"pressed twice", "pressed off the menu"} \cap wrong = {}

\* The framework's go-ons in a row, with no turn ended by itself and no person's answer
\* between, never pass Bound.
BoundedRetries == \A a \in Agents : streak[a] <= Bound

\* A main session is moved only by a person's answer of its limit prompt, or of its account's
\* prompt that ticked it (F-416c), or by that prompt's deadline once it came (F-441).
NeverMovesMain == {"moved a main unasked", "moved a main early"} \cap wrong = {}

\* An account is marked limited only by a record written on it, never by one a move copied
\* there (F-498).
NoCopiedMark == "marked another account" \notin wrong

\* A limit prompt opens only while its limit holds (F-566): by the account's mark on the row, or,
\* for the row's own record, while no turn ran after it (the transcript's witness). A session that
\* went on by itself is never asked about. Continued withdraws a prompt open when a turn runs. A
\* restart's prompt for a cut move is a person's whatever the turn shows (Heal.tla's Ask), and
\* Continued withdraws it the same way.
PromptOpensLimited ==
    [][\A a \in Agents :
          (~pp[a] /\ pp'[a] /\ restarts' = restarts)
              => (lim[a] > 0 /\ (acct[a] \/ cc[a] \notin {"working", "done"}))]_vars

\* The framework moves an agent at most once per limit; a refused, failed or unknown move
\* leaves it to a person.
MoveOnce == \A a \in Agents : \A k \in Limits : moves[a][k] <= 1

\* The account's prompt moves a main at most once per limit (F-416c): a main asked for a limit is
\* not asked again for it.
AccountMoveOnce == \A a \in Agents : \A k \in Limits : amoves[a][k] <= 1

\* A main the account's prompt lists is asked there alone: its row's step is the prompt, and it
\* has no prompt of its own beside it (F-416c, a main past the bound folds in).
OnePrompt == \A a \in listed : step[a] = "prompt" /\ ~pp[a]

\* What only a person may end (F-441): a screen the framework never types into (the menu after a
\* press whose outcome is unknown, Claude Code's own wait gone stale), or the prompt past Bound
\* go-ons in a row that each hit a limit again.
PersonsOnly(a) == (live[a] /\ screen[a] \in {"menu", "wait"}) \/ (pp[a] /\ goes[a] >= Bound)

\* The prompt of a live screen the reader could not place, for good (F-441c, until F-441b's
\* delivery read). It must last: a screen placed again later is read again past the deadline,
\* and goes on. Under NoWakeAgain it is not, and the row is left at its prompt.
BlindForGood(a) == [](live[a] /\ blind[a] /\ step[a] = "prompt")

\* Liveness: every agent marked limited is limited no more (it went on, or moved), or a person
\* took it ("leave"), or only a person may end it. An open prompt is no escape (F-441): one no
\* one answers moves or goes on by itself, unless its screen stays unplaced (F-441c).
NoAgentLeftLimited ==
    \A a \in Agents :
        lim[a] > 0 ~> (lim[a] = 0 \/ step[a] = "left" \/ PersonsOnly(a) \/ BlindForGood(a))

\* Liveness: a claimed move runs, or is a person's prompt: it never stops at its word (F-415).
MoveEnds == \A a \in Agents : step[a] = "move" ~> step[a] # "move"

\* Liveness (F-416b): a delegate on an account whose record is far from its reset, another
\* account with room, has its move claimed for that limit, idle or running, its own turn at the
\* limit or not; unless the other account has no room any more, or its process ended first (a
\* gone delegate with no limit of its own has nothing to move). MoveOnce keeps it to one move.
SweptMoved == \A a \in Swept : Sweepable(a) ~> (mv[a] = rec \/ ~room \/ ~live[a])

\* Liveness: a row at `look` leaves it: the screen read places it, or past the bound its limit
\* prompt opens from the record alone, even when the screen is never placed (F-416a).
LookEnds == \A a \in Agents : step[a] = "look" ~> step[a] # "look"

\* Liveness (F-498): a limit that is not the agent's now, read from another conversation or on
\* another account, is cleared, whatever its step: the agent runs where it does not apply, so
\* nothing holds its rows by it and no prompt of it stays open. A record of the new
\* conversation read first replaces it with a limit of the agent's own.
ForeignCleared == \A a \in Agents : (lim[a] > 0 /\ ~Own(a)) ~> (lim[a] = 0 \/ Own(a))

\* Liveness: every limit record is read: the agent's row says so.
RecordRead == \A a \in Agents : hits[a] > seen[a] ~> hits[a] = seen[a]

\* Liveness: a start refused at a limit is, after its reset, granted here or on another account,
\* or left by a person, or given up past its bound when its accounts could not be checked.
StartWaitEnds == sr = "waiting" ~> sr \in {"granted", "there", "left", "unchecked"}

\* A start picked again is given up for checks that could not tell only past its bound (F-932).
GiveUpAtBound == sr = "unchecked" => sb

=============================================================================
