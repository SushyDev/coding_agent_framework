--------------------------------- MODULE Menu ---------------------------------
(***************************************************************************)
(* A numbered menu on a running interactive session's screen (F-198): any  *)
(* menu of Claude Code's that no rule names, drawn with its numbered       *)
(* options, the marker on one, and "Enter to confirm · Esc to cancel". The *)
(* permission menu with no numbers, No first, is one too (F-996). A menu   *)
(* sends no hook event, so Sessions reads the pane: a menu read becomes    *)
(* the agent row's, which Prompts shows as a `dialog` prompt, its options  *)
(* the labels plus `esc`. It has no default and no deadline: nothing       *)
(* answers it but a person. A person's answer is marked on the row before  *)
(* its press goes, and the press is checked and read back: the pane must   *)
(* still show that menu, or no key goes; the keys that move the marker go; *)
(* the pane is read again, and only with the marker on the label answered  *)
(* does Enter go. `esc` is Escape, checked the same way. A press whose      *)
(* Enter or Escape may have gone and whose outcome is unknown (the menu    *)
(* still shown after it) is never sent again: the person answers at the    *)
(* viewer. The row's menu goes once a read finds the menu gone, whoever    *)
(* answered it, so its prompt leaves the inbox.                            *)
(*                                                                         *)
(* An answer is an act (F-664): before its mark it claims the row's menu   *)
(* in `Acts`, keyed by the read that found it, and the claim of a key is   *)
(* taken once. A press refused before any key went acted on nothing, so    *)
(* its claim is freed with its mark, and the person may answer again.      *)
(*                                                                         *)
(* An unknown press keeps which of its keys may have gone (F-681): only    *)
(* the keys that move the marker (the marker never read on the label, so   *)
(* no Enter went), or an Enter or Escape. A menu whose press went no       *)
(* further than the marker may be answered again while the pane shows      *)
(* that menu with the marker on its first option, under a claim keyed by   *)
(* that try. One whose Enter or Escape may have gone, or one a restart     *)
(* cut, is never pressed again: no key goes on a draw after an Enter or    *)
(* Escape of the framework's.                                              *)
(*                                                                         *)
(* A person's answer goes through Prompts first (F-828, `MaxAsks` > 0):    *)
(* Prompts reads the prompt, claims the answer's own row in `Acts`, and    *)
(* then asks Sessions for the press, all under one clock that starts as   *)
(* the person answers (`Prompts`' take, 15 s). Each call before the press *)
(* carries that deadline: a read not answered by it claimed nothing, so   *)
(* the answer is refused and may be given again at once; Acts takes a     *)
(* claim read past it as `caller_gone` and writes nothing; Sessions takes *)
(* a press read past it as `caller_gone` and presses nothing. A claim's   *)
(* answer lost after it landed is read back from its row, which is then   *)
(* settled; when that read is lost too, Prompts' own read settles a claim *)
(* still open once its caller's wait has ended (Sweep). So a press goes   *)
(* only for the person's latest answer, and no answer's row stays open.   *)
(* The same steps run before a dialog's press (`Dialog.tla`).             *)
(*                                                                         *)
(* Models Sessions' read of a running row's pane for a menu, its answer    *)
(* (`Sessions.answer_menu/5`), its claim (`Acts.claim/6`, settled by       *)
(* `Acts.settle/5`, `free: true` for a refusal) and its press in a task,   *)
(* the Inlet's checked press with its read-back (`Inlet.choose/5` with     *)
(* `{:menu, …}`, its `:esc`), and the row's `menu` field                   *)
(* (`Sessions.Menu`), whose mark is the prompt's status in `Prompts`:      *)
(* none open, pressing answering, unknown kept for a person, sent gone.    *)
(*                                                                         *)
(* Left abstract: time; what a menu asks and what its options do (a label  *)
(* is a label); the rest of the screen. A menu's identity is its content   *)
(* (`Menus`: the code's title, detail and options): two calls' menus often *)
(* share a title and options, and only the detail names the call (F-997;   *)
(* under NoDetail they are one menu to every read, under NoDetailBack to   *)
(* the read before Enter). A person at the viewer may move the marker or   *)
(* answer the menu at any step, and a key of the framework's may land on   *)
(* the marker or not.                                                      *)
(*                                                                         *)
(* Two calls may draw equal menus (F-1011), and a press answers only the   *)
(* menu its card was read from. Two things tell them apart. A call posts   *)
(* its `PreToolUse` before its menu is drawn. A read of the pane reads the *)
(* calls posted before it and again after it, and the row keeps both: a    *)
(* call posted past the first (`place`) that is equal to an earlier one    *)
(* posted by the second (`asked`) is the sign of another menu. The card's  *)
(* own call is always among `asked`, also when it was posted between the   *)
(* two. A call that had run by the first is left out: the menu is not its. *)
(* Calls that run side by side are all posted before the first menu, and   *)
(* Claude Code draws a count on each ("1 of 2"), which is compared too.    *)
(* Both are checked before the marker's keys and again right before Enter  *)
(* or Escape; that check and its key are one step here, and a few ms apart *)
(* in the code. A call that posts nothing has no sign and is not modeled.  *)
(*                                                                         *)
(* A call posted during a read, after an equal one that never ran, would   *)
(* count against the read's own card, though the menu may be its own. So   *)
(* such a read opens no card, and the calls and the pane are read once     *)
(* more, at once: the card has the second read's pane and calls. When the  *)
(* second meets such a call too, its card opens all the same. The next     *)
(* read then finds a new menu, so one draw may have two cards.             *)
(* Each has a claim of its own: the code keys it by the time of the read   *)
(* (`Sessions.menu_act/5` claims `menu: at`, the `at` that                 *)
(* `Sessions.Menu.seen/4` wrote), and the model by the draw and the place. *)
(*                                                                         *)
(* A call that never runs, refused at its menu or dropped with its turn,   *)
(* has no post of its own that says so. It is left out of `asked` too once *)
(* it has ended (`over`, with `Turns`), else an equal call posted later    *)
(* would count against every card of its session. A main agent's calls end *)
(* with their turn: a `Stop` that was not blocked, the session's end, or a *)
(* later `PreToolUse` or prompt of the main agent under another            *)
(* `prompt_id`, one first posted after the call: a post of an older turn,  *)
(* stored late, ends nothing (AnyId). A prompt queued into a running turn  *)
(* posts at once, under that turn's id, and ends nothing (PromptEnds).    *)
(* A subagent's calls end with its own `SubagentStop`, never with the main *)
(* agent's turn, which ends while a background subagent's menu stands      *)
(* (TurnEndsAll). A call whose menu a press of ours refused is marked,     *)
(* when its card can be of one call only (MarkLast). An end not known is   *)
(* no end: it costs a press at most. The ends are read with the calls that *)
(* ran, before the pane (EndAfter). Under `Tall` a call that ran ends by a *)
(* step of its own (`Over`), and with `Turns` one that never ran does as   *)
(* here (`Menu_TallTurns`).                                                *)
(*                                                                         *)
(* `Intake` may store a post after one that came later, while its store is *)
(* busy. So an end counts for a call only when both its row and its        *)
(* arrival are later than the call's, and so must another `prompt_id`'s    *)
(* first post be. When the two disagree the call stays open. LateEnds is   *)
(* an end stored late; judged by its row alone it would end the calls that *)
(* came after it (LateEnd).                                                *)
(*                                                                         *)
(* `Intake` answers a call's hook though its store is busy, and owes the  *)
(* call's row (F-1031, `Owes`). Its menu is drawn, and no read of the     *)
(* table finds the call. So a file beside the store notes each such call, *)
(* from before its hook is answered until after its row is written. A row *)
(* may also be lost: given up, or owed when `Intake` ends. Its entry stays*)
(* until the call has ended. A read looks at the pane, then the file, then*)
(* the table: a row not written when the pane was drawn is noted still, or*)
(* in the table by then. So the three are one step here, but in FileFirst *)
(* and TableFirst, whose first look is as old as the press (`snap`). With *)
(* an entry nothing is known of the calls (`Dark`): no card opens or      *)
(* changes, and no key goes. A hook that never reached `Intake` leaves no *)
(* entry, and is not modeled.                                             *)
(*                                                                         *)
(* A read's steps are apart only with `Races`. No configuration of the     *)
(* gate has `Races` with a restart or a deadline, so none puts one of      *)
(* these between two steps of a read. `slow/Menu_EqualRestart`, run by     *)
(* hand, does so with a restart; no configuration does with a deadline.    *)
(*                                                                         *)
(* The code's sign is `Sessions.Calls.another/4`, which `Inlet.choose/5`   *)
(* asks as `another:`. A subagent's call equal to the menu's, posted while *)
(* the menu stands, is not modeled: the code takes it for the sign.        *)
(*                                                                         *)
(* A menu taller than its pane, or one Claude Code cuts, shows a part of   *)
(* its call's text (F-1014, `Tall`). Calls of different text may show the  *)
(* same part (`Part`), so the screen does not say whose menu it is. The    *)
(* card's text is that of a stored `PermissionRequest`. Such a request may *)
(* be stored after its menu is drawn, or never. The calls that fit are     *)
(* those posted and not known to have ended: one with a stored request     *)
(* when its text shows that part, and one with none unless its end tells   *)
(* it apart (`Ruled`). An end is a hash of the call's last characters. It  *)
(* rules a call out only against the end of a stored request that fits,    *)
(* and only when both ends are ones the pane shows (`EndSeen`). A call     *)
(* that asks nobody is posted too, and side-by-side menus come in any      *)
(* order. A Yes is taken only with one stored request that fits and no     *)
(* other call that may; No and Escape with any, and they refuse one of the *)
(* calls the card was read with. `Fit` is computed at the read, before the *)
(* marker's keys, and again right before Enter or Escape. A call has ended *)
(* when it ran, when its agent stopped, or when a No of the framework's    *)
(* was read as sent on a card with one call that fits. The code of `Tall`  *)
(* follows in the next units of F-1014. The pane may take another size at  *)
(* any step (`Resize`): it keeps that of the last person who attached.     *)
(*                                                                         *)
(* With `MaxAsks` > 0 it also models `Prompts.answer/5`'s steps: its read, *)
(* the answer's claim (`Acts.claim/6` with `caller_deadline:`), the read  *)
(* of a claim whose answer was lost (`Acts.rows/3` by the claim's state)  *)
(* and the sweep of a claim past its caller's wait (`Prompts`' read).     *)
(*                                                                         *)
(* Fairness: Sessions' steps (its reads, the take, the press, the read-    *)
(* back, the task's answer, the recover) happen while possible, and so do *)
(* Acts' and Prompts' steps and the passing of a caller's deadline; a     *)
(* person, the program's draws and restarts happen or not.                *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Menu_<value>.cfg that TLC must fail.                        *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Menus,        \* the menus the program may draw, by content, e.g. {"m1", "m2"}
    Labels,       \* each menu's options, in order, e.g. <<"a", "b">>; the marker
                  \* starts on the first
    MaxDraws,     \* how many times the program draws a menu
    Batches,      \* how many equal calls may be posted at once, to run side by side, e.g. {1, 2}
    Others,       \* whether unequal calls are posted too, a subagent's; under Tall, calls that
                  \* ask nobody
    Races,        \* whether a call may be posted or answered during a read of the pane, and may
                  \* never run (one denied); else a read is one step, and each call answered runs
    Turns,        \* whether calls are a main agent's or a subagent's, and end with its turn
    MaxRestarts,  \* restarts of Sessions
    MaxTries,     \* how many times a person answers a menu again after an unknown press
    Tall,         \* F-1014: whether the pane shows only a part of each menu; else all of it
    MaxPosts,     \* under Tall, how many calls are posted
    Paired,       \* under Tall, whether a stored request always tells its call (each call of an
                  \* agent of its own); else all calls are one agent's, with inputs a hook corrected
    MaxAsks,      \* answers given through Prompts' steps (F-828); 0: straight to Sessions
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "Default",      \* Sessions answers a menu's first option when no one answered it
    "Unchecked",    \* the press goes without the pane read to show the menu it names
    "NoReadBack",   \* Enter goes after the keys without the marker read on the label
    "RetryUnknown", \* an answer whose Enter or Escape may have gone is answered again, as one
                    \* whose keys only moved the marker is
    "KeepGone",     \* the row's menu stays after a read finds the menu gone
    "KeepClaim",    \* a press refused before any key went keeps its claim, as before F-664
    "NoDetail",     \* a menu is told from another without its detail, in every read (F-997)
    "NoDetailBack", \* the read before Enter tells the menu without its detail
    "NoPressDeadline", \* Sessions takes a press read past its caller's deadline (before F-828)
    "NoClaimDeadline", \* Acts takes an answer's claim read past its caller's deadline
    "NoSweep",      \* a claim whose answer and read-back were both lost stays open
    "NoSign",       \* no check looks for an equal call posted since the card's read (F-1011)
    "NoSignBack",   \* the check right before Enter does not look for it
    "NoSignLeft",   \* the read after Enter does not look for it
    "NoSignSeen",   \* the row keeps its menu though an equal call was posted since its read
    "NoCount",      \* a menu is told from another without its count
    "PlaceAfter",   \* the calls posted are read after the pane alone, not before it
    "OneId",        \* the calls posted are read before the pane alone, not after it
    "RanAfter",     \* the calls that had run are read after the pane, not before it
    "EveryCall",    \* any call posted since is taken for the sign, a subagent's among them
    "KeepRefused",  \* a card refused for the sign stays open until the next read
    "NoRepeat",     \* a read that meets a call that counts against its card opens it all the same
    "FirstPane",    \* the read once more reads the calls alone, and keeps the pane of the first
    "Loop",         \* the pane is read again for as long as a read meets such a call
    \* F-1014, under Tall:
    "HashTells",    \* a call with no stored request is never counted as one that fits
    "YesMissing",   \* a Yes is taken with no stored request that fits
    "FirstOfSeveral", \* with several that fit, the first stored one is taken as the menu's
    "KeepEnded",    \* a call that has ended still fits
    "KeepNo",       \* a No of the framework's does not end its call
    "KeepText",     \* a card keeps the text it was made with
    "InPlace",      \* a card whose call no longer fits is changed, not replaced
    "AfterUnknown", \* a card whose press is unknown is replaced as an open one is
    "PairLive",     \* a request is given to the one call that has not ended, though it may be of
                    \* one that has
    "NoFits",       \* no check of a press looks at the calls that fit
    "NoFitsBack",   \* the check right before Enter does not look at them
    "WaitText",     \* no card is made until a stored request fits
    "OldCard",      \* an answer to a card is taken by the card that replaced it
    "NoEnds",       \* no end ever rules a call out
    "EndHidden",    \* the end of a call is trusted though the pane does not show it
    "SizeTells",    \* after Enter, a pane that shows another part reads as answered
    "EndHiddenText", \* a call's end is held against that of a request whose end the pane hides
    "OldEnd",       \* a call whose input was corrected keeps the end of its old text
    "DropOne",      \* a stored request is dropped once one of the calls it may be of has ended
    "DropUnmatched", \* a stored request that has no posted call's input is dropped
    "KeepUnsure",   \* a stored request whose call is not sure is never dropped
    \* F-1011, under Turns:
    "NoEnd",        \* a call that never ran counts for the rest of its session
    "EndAfter",     \* the calls that ended are read after the pane, not before it
    "PromptEnds",   \* any later prompt ends the main agent's calls, one queued into their turn too
    "AnyId",        \* a post of an older turn, stored late, ends the calls of the turn that runs
    "LateEnd",      \* an end stored late is judged by its row alone, not by when it came
    "TurnEndsAll",  \* the main agent's turn ends a subagent's calls too
    "MarkLast",     \* a press that refused marks the newest equal call, not its card's
    \* F-1031, under Owes:
    "OwedUnseen",   \* the calls are read all the same while a row of theirs is owed or lost
    "FileFirst",    \* what is owed is read before the pane, not after it
    "TableFirst",   \* what is owed is read after the calls in the table, not before them
    "NoteFirst",    \* the file's entry goes before its row is written
    "LostForgotten", \* a row given up, or owed when Intake ends, leaves the file
    "NoteStays",    \* the file's entry stays after its row is written
    "LostStays"     \* a lost call keeps the calls unknown after it has ended
}

ASSUME Break \in Breaks /\ MaxAsks \in Nat /\ Races \in BOOLEAN /\ Turns \in BOOLEAN
ASSUME Tall \in BOOLEAN /\ (Tall => ~Races /\ MaxAsks = 0 /\ MaxTries = 0)

\* F-828: the answer goes through Prompts' steps before the press.
Late == MaxAsks > 0
Asks == 1..MaxAsks
Steps == {"read", "claim", "resolve", "press"}

\* Two options, for the configurations: one move of the marker, and Esc.
AB == <<"a", "b">>
\* One option, for the configuration with three equal menus.
A == <<"a">>

Ls == {Labels[i] : i \in 1..Len(Labels)}
First == Labels[1]
Choices == Ls \cup {"esc"}
Marks == {"none", "pressing", "sent", "unknown"}
Keys == {"none", "marker", "end"}
NoCount == <<0, 0>>
None == [m |-> "none", c |-> NoCount, mark |-> "none", label |-> "none", at |-> 0, place |-> 0,
         asked |-> {}, o |-> FALSE, snap |-> {}, met |-> FALSE,
         keys |-> "none", try |-> 0, tx |-> {},
         un |-> {}, card |-> {}, dead |-> {}]
NoMenu == [m |-> "none", c |-> NoCount, sel |-> "none", n |-> 0, i |-> 0]

\* F-1014's texts, for the configurations of Tall, and the part each shows on a pane that is `big_`
\* or not. "a" and "b" show the same part and the same end. "h" shows that part too on a small pane
\* alone, and its own end is never on the pane. "q" shows another part and end. "r" shows what "a"
\* does, and is the corrected input of a call that was posted with another: the end of the new text
\* is not kept, so the call has none until its request is stored. "u" is as "r", but the hook that
\* corrected it is not known: the end of its old text is kept, and only its request, which has no
\* posted call's input, tells. Until that is stored nothing does, so here its menu is drawn after
\* it.
Part(m, big_) == IF m \in {"a", "b", "r", "u"} \/ (m = "h" /\ ~big_) THEN "p" ELSE m
End(m) == IF m \in {"a", "b", "r", "u"} THEN "e" ELSE m
EndSeen(m) == m # "h"
\* The end kept with a call's post, which is all that is known of its text before its request.
EndKept(m) == m # "r" \/ Break = "OldEnd"
PostEnd(m) == IF m \in {"r", "u"} THEN "old" ELSE End(m)

VARIABLES
    screen,    \* the pane: the menu drawn, [m, c (its count, <<1, 2>> for "1 of 2"), sel (the
               \* marker's label), n (its draw)], or NoMenu
    draws,     \* the menus drawn so far
    row,       \* the agent row's menu: None, or [m, c, mark, label (the answer marked), at (the
               \* draw its read found), place (the equal calls posted before that read), asked
               \* (the equal calls the menu may be of, by number: see Asked), dead (ghost: those
               \* of `asked` that had ended when their read began), met (ghost: both
               \* reads met a call that counts against the card: see Meets), keys (an
               \* unknown press's: "marker" when only the keys that move the marker may have
               \* gone, "end" when an Enter or Escape may have),
               \* try (the answers again after an unknown; KeyOf is its claim's key)]
    up,        \* Sessions runs
    restarts,
    call,      \* a person's answer on its way to Sessions: {} or {[m, label, at]}, at the draw of
               \* the card answered
    task,      \* the press in flight: {} or {[m, c, place, asked, dead, met, label, by, step, at]}, step
               \* "check", "back" or "left" (Enter or Escape went), at its claim's key
    results,   \* the task's answer not yet taken: {} or {[m, mark, keys, at]}
    claims,    \* the keys whose claim `Acts` holds: open, or settled and not freed
    sent,      \* ghost: n -> the Enters and Escapes of the framework's that went on draw n
    late,      \* ghost: draws a key of the framework's went on after its Enter or Escape there
    confirmed, \* ghost: the [n, label, by] each Enter or Escape of the framework's answered
    wrongs,    \* ghost: draws a framework press landed on as another menu, or whose Enter
               \* confirmed a label other than the one answered
    asks,      \* F-828: the answers a person gave, numbered; the last is the latest
    ans,       \* the answer under way in Prompts: {} or {[n, m, label, st]}, st a step
    aq,        \* Acts' queue: <<[n, kind]>>, kind "claim" or "read" (the read-back)
    aopen,     \* the answers whose own row `Acts` holds claimed, not settled
    gones,     \* the answers whose caller's deadline has passed
    lateClaims, \* ghost: answers whose claim Acts wrote after their caller's deadline
    posts,     \* F-1011: m -> the calls posted so far whose menu is m
    wait,      \* the menus of posted calls not yet drawn: <<[m, c]>>
    other,     \* changes with each unequal call posted: a subagent's comes under the same session
    ran,       \* m -> the numbers of its calls that ran once their menu was answered; one denied
               \* never runs
    subs,      \* m -> the numbers of its calls that a subagent posted; the rest are the main agent's
    over,      \* m -> the numbers of its calls that ended and never ran
    owed,      \* F-1031: m -> the numbers of its calls whose row is still to be written
    lost,      \* m -> those whose row never will be
    noted,     \* m -> those with an entry in the file of what is owed
    look,      \* the read of the pane under way: {} or {[p (posts, read first), r (the calls that
               \* ran or ended, read first), e (ghost: those that had), o (other), s (the pane, read next), seen (whether it was), nth (1, or 2
               \* for the read once more)]}
    again,     \* ghost: draws that stood while a press was refused for the sign: n -> times
    strays,    \* ghost: draws an Enter or Escape went on that the card was not read from
    lies,      \* ghost: draws whose press was answered against what the pane had shown
    big,       \* F-1014: the pane's size: whether it is the larger of two
    askers,    \* the calls <<m, number>> that ask a person, each with a menu
    stored,    \* those whose `PermissionRequest` is stored
    could,     \* the pairs <<c, d>>: the stored request of c may be of d, by its input
    nos,       \* ghost, under KeepNo (else `ran` has them): the calls whose No the
               \* framework read as sent, on a card with one call
    untrue     \* ghost: draws read into a card whose one text is another call's

\* What a configuration puts On: a call's row may be owed (F-1031); and under Tall, calls of one text
\* have one input, and calls of others do not.
Owes == FALSE
ByText == FALSE
On == TRUE
bvars == <<owed, lost, noted>>
evars == <<subs, over, bvars>>
tvars == <<big, askers, stored, could, nos, untrue, evars>>

mvars == <<posts, wait, other, ran, look, again, strays, lies, tvars>>

pvars == <<asks, ans, aq, aopen, gones, lateClaims>>

vars == <<screen, draws, row, up, restarts, call, task, results, claims, sent, late, confirmed,
          wrongs, pvars, mvars>>

Draws == 1..MaxDraws
Tries == 0..MaxTries
\* The numbers that a menu's calls may have.
Numbers == IF Tall THEN 1..MaxPosts ELSE Draws
\* Whether two menus read as one: by all their content, the detail among it. Under NoDetail the
\* menus differ in the detail alone, and it is not compared.
Same(m, o) == m = o \/ (Break = "NoDetail" /\ m # "none" /\ o # "none")
SameCount(c, d) == c = d \/ Break = "NoCount"
\* Under Tall the calls that fit tell a menu from another (`Fits`), never its lines: another size of
\* the pane draws others.
Shows(m) == screen.m # "none" /\ (Tall \/ Same(screen.m, m))
\* Whether a call posted past the place of `r` (a row or a task), by the time `n` calls were, is
\* equal to an earlier one its menu may be of: the sign of another menu. The code counts any call
\* when it knows none the menu may be of; here it does not, as a subagent's is always there.
\* `calls` are those posted by then.
Past(r, calls) == \E j \in calls : j > r.place /\ \E i \in r.asked : i < j
\* The calls the table has, and the last of them.
InTable == [m \in Menus |-> (1..posts[m]) \ (owed[m] \cup lost[m])]
Last == [m \in Menus |-> IF InTable[m] = {} THEN 0
                         ELSE CHOOSE i \in InTable[m] : \A j \in InTable[m] : j <= i]
\* What a press of `r` finds in the table, and in the file.
RowsOf(r) == IF Break = "TableFirst" /\ r.snap # {} THEN CHOOSE x \in r.snap : TRUE ELSE InTable
NotesOf(r) == IF Break = "FileFirst" /\ r.snap # {} THEN CHOOSE x \in r.snap : TRUE ELSE noted
\* Whether the entries `notes` keep the calls unknown, when the calls `r` had ended.
Dark(notes, r) ==
    /\ Owes /\ Break # "OwedUnseen"
    /\ \E m \in Menus : \E i \in notes[m] : i \notin lost[m] \/ i \notin r[m] \/ Break = "LostStays"
\* Under EveryCall an unequal call posted is taken for the sign too.
Sign(r) ==
    /\ ~Tall /\ Break # "NoSign"
    /\ Past(r, RowsOf(r)[r.m]) \/ (Break = "EveryCall" /\ other # r.o)
\* The calls that ran, and those that ended and never did.
GoneCalls == [m \in Menus |-> ran[m] \cup over[m]]
\* What a read of the calls finds of them, first of all.
Ended == IF Break = "NoEnd" THEN ran ELSE GoneCalls
\* The calls of `m` the menu just read may be of: those posted by the end of the read that had not
\* run or ended at its start.
Asked(l, m) ==
    (IF Break = "OneId" THEN 1..l.p[m] ELSE InTable[m])
        \ (IF Break = "RanAfter" THEN ran[m]
           ELSE IF Break = "EndAfter" THEN l.r[m] \cup over[m] ELSE l.r[m])
\* The calls of `m` whose menu stands or is still to be drawn: the last ones posted, but under Tall,
\* where menus come in any order.
Live(m) ==
    IF Tall
    THEN {i \in 1..posts[m] : \/ screen.m = m /\ screen.i = i
                              \/ \E k \in 1..Len(wait) : wait[k].m = m /\ wait[k].i = i}
    ELSE IF screen.m = m \/ (wait # <<>> /\ Head(wait).m = m)
    THEN (posts[m] - Len(wait) + (IF screen.m = "none" THEN 1 ELSE 0))..posts[m]
    ELSE {}
\* Whether a call posted during the read, past its first look at the calls, counts against the card
\* it would open.
Meets(l) ==
    /\ l.s.m # "none"
    /\ Past([place |-> l.p[l.s.m], asked |-> Asked(l, l.s.m)], InTable[l.s.m])
\* The menu on the pane is answered: its call runs, or never does. It is the last one drawn, so its
\* number is that of the calls posted but for those not yet drawn.
Runs ==
    IF Tall THEN UNCHANGED ran ELSE
    LET one == [ran EXCEPT ![screen.m] = @ \cup {posts[screen.m] - Len(wait)}]
    IN ran' \in IF Races THEN {ran, one} ELSE {one}
\* F-1014: every call that may be posted, and the calls whose stored request is surely theirs.
Calls == Menus \X (1..MaxPosts)
May(c) == {d \in Calls : <<c, d>> \in could}
Known == {c \in stored : May(c) = {c}}
\* Whether the stored request of `c` is dropped, when the calls `r` had ended: once every call it
\* may be of has. One that has no posted call's input is never dropped, since its call is not known.
Dropped(c, r) ==
    LET done == {d \in May(c) : d[2] \in r[d[1]]}
    IN /\ Break # "KeepEnded" /\ (Break = "KeepUnsure" => c \in Known)
       /\ \/ done = May(c) /\ (done # {} \/ Break = "DropUnmatched")
          \/ Break = "DropOne" /\ done # {}
\* Whether a stored request says that a hook unseen corrects inputs: then no end is trusted.
Unseen(r) == \E c \in stored : May(c) = {} /\ ~Dropped(c, r)
\* A card of a part names no menu that a read could tell; the calls that fit do.
SomeMenu == CHOOSE m \in Menus : TRUE
\* Whether the end of a call `m` with no stored request tells it apart from the calls `tx`,
\* whose stored requests fit.
Ruled(m, tx) ==
    /\ Break # "NoEnds"
    /\ EndKept(m) /\ (EndSeen(m) \/ Break = "EndHidden")
    /\ \E d \in tx : End(d[1]) # PostEnd(m) /\ (EndSeen(d[1]) \/ Break = "EndHiddenText")
\* The calls that may be the one of a menu that shows `part`, when the calls `r` (m -> their
\* numbers) had ended: `tx` with a stored request, `un` with none that is surely its own. A request
\* whose call is not sure stays until it is dropped.
Fit(part, r) ==
    LET all == {c \in Calls :
                    c[2] <= posts[c[1]] /\ (c[2] \notin r[c[1]] \/ Break = "KeepEnded")}
        tx == {c \in stored : ~Dropped(c, r) /\ Part(c[1], big) = part}
        one == IF Break = "FirstOfSeveral" /\ tx # {}
               THEN {CHOOSE c \in tx : \A d \in tx : c[2] <= d[2]}
               ELSE tx
    IN [tx |-> one,
        un |-> IF \/ Break \in {"HashTells", "FirstOfSeveral"}
                  \/ Break = "PairLive" /\ Cardinality(all) = 1 /\ tx # {} THEN {}
               ELSE {c \in all \ Known : Unseen(r) \/ ~Ruled(c[1], tx)}]
All(f) == f.tx \cup f.un
\* Whether a card, or what fits now, names one call and no other may be it.
One(f) == Cardinality(f.tx) = 1 /\ f.un = {}
Yes == First
\* The call whose menu the pane shows: known to the model alone.
Cur == <<screen.m, screen.i>>
\* What a press of `t` needs of the calls that fit now: for a Yes the very call of its card alone;
\* for a No or Escape, none that its card was not read with.
Fits(t) ==
    LET f == Fit(Part(screen.m, big), Ended)
    IN IF t.label = Yes
       THEN (One(f) /\ f.tx = t.tx) \/ (Break = "YesMissing" /\ f.tx = {})
       ELSE All(f) # {} /\ All(f) \subseteq t.fits
\* What the person who pressed had read: the one call, or for a No the calls that fitted.
Hits(t) == IF t.label = Yes THEN t.saw = {Cur} ELSE Cur \in t.saw

\* Whether the pane shows the very menu `o` names (a row or a task): its content, its count, and no
\* equal call posted since its read.
Stands(o) == Shows(o.m) /\ SameCount(screen.c, o.c) /\ ~Sign(o)
StandsBack(t) ==
    /\ Shows(t.m) \/ (Break = "NoDetailBack" /\ screen.m # "none")
    /\ SameCount(screen.c, t.c)
    /\ ~Sign(t) \/ Break = "NoSignBack"
    /\ ~Dark(NotesOf(t), Ended)
    /\ Tall => Fits(t) \/ Break \in {"NoFits", "NoFitsBack"}
\* Whether the pane shows the menu `t` names. Under Tall it can't be told; `Hits` looks at Enter.
Named(t) == Tall \/ screen.m = t.m
\* The key of the row's claim: the read that found its menu, told by its draw and its place, since a
\* later read may find the same draw with a newer place (the code keys it by the read's time).
KeyOf(try) == <<row.at, try, row.place, row.card>>
Key == KeyOf(row.try)

Result(t, mark, keys) == {[m |-> t.m, mark |-> mark, keys |-> keys, at |-> t.at, n |-> t.n]}

\* F-828: answer `n`'s caller is answered: its answer ends in Prompts, and its row in `Acts` is
\* settled. Answer 0 (no Prompts steps, or Sessions' own) has neither.
Told(n) ==
    /\ ans' = {a \in ans : a.n # n}
    /\ aopen' = aopen \ {n}
    /\ UNCHANGED <<asks, aq, gones, lateClaims>>

\* A key the framework sent that ends the menu (Enter or Escape) goes; it lands, or not; one
\* that lands answers it. The pane is read next (Left).
Ends(t, label) ==
    /\ sent' = [sent EXCEPT ![screen.n] = @ + 1]
    /\ strays' = IF (IF Tall THEN ~Hits(t) ELSE screen.n # t.at[1])
                 THEN strays \cup {screen.n} ELSE strays
    /\ task' = {[t EXCEPT !.step = "left",
                          !.on = IF Tall THEN <<screen.n, Part(screen.m, big)>> ELSE <<>>]}
    /\ \/ /\ screen' = NoMenu
          /\ confirmed' = IF Tall THEN confirmed
                          ELSE confirmed \cup {[n |-> screen.n, label |-> label, by |-> t.by]}
          /\ Runs
       \/ UNCHANGED <<screen, confirmed, ran>>

-----------------------------------------------------------------------------
(* The program and a person at the viewer *)

\* The program posts `k` equal calls, once no menu of an earlier call is left: one alone, whose
\* menu has no count, or several that run side by side, each menu with its count. With Turns they
\* are the main agent's, or a subagent's (`s`).
Post(m, k, s) ==
    /\ ~Tall /\ screen.m = "none" /\ wait = <<>> /\ draws + k <= MaxDraws
    /\ posts' = [posts EXCEPT ![m] = @ + k]
    /\ wait' = [i \in 1..k |-> [m |-> m, c |-> IF k = 1 THEN NoCount ELSE <<i, k>>,
                              i |-> 0]]
    /\ subs' = IF s THEN [subs EXCEPT ![m] = @ \cup ((posts[m] + 1)..(posts[m] + k))] ELSE subs
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, other, ran, over, look, again, strays, lies, pvars, big,
                   askers, stored, could, nos, untrue, lost>>
    /\ \E o \in (IF Owes THEN {{}, {posts[m] + k}} ELSE {{}}) :
         /\ owed' = [owed EXCEPT ![m] = @ \cup o]
         /\ noted' = [noted EXCEPT ![m] = @ \cup o]

\* F-1031: everything but what is owed stays.
OwedOnly == UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                        confirmed, wrongs, posts, wait, other, ran, subs, over, look, again,
                        strays, lies, pvars, big, askers, stored, could, nos, untrue>>
\* The store is free again: the row of call `i` is written. Its entry goes after that.
WriteRow(m, i) ==
    /\ i \in owed[m] /\ owed' = [owed EXCEPT ![m] = @ \ {i}]
    /\ UNCHANGED <<lost, noted>> /\ OwedOnly
Unnote(m, i) ==
    /\ i \in noted[m] \ lost[m]
    /\ IF i \in owed[m] THEN Break = "NoteFirst" ELSE Break # "NoteStays"
    /\ noted' = [noted EXCEPT ![m] = @ \ {i}]
    /\ UNCHANGED <<owed, lost>> /\ OwedOnly
\* The row is given up, past the most that is kept, or Intake ends with it.
LoseRow(m, i) ==
    /\ i \in owed[m] /\ owed' = [owed EXCEPT ![m] = @ \ {i}]
    /\ lost' = [lost EXCEPT ![m] = @ \cup {i}]
    /\ noted' = IF Break = "LostForgotten" THEN [noted EXCEPT ![m] = @ \ {i}] ELSE noted
    /\ OwedOnly

\* The calls of `ends` that never ran have ended.
EndCalls(ends) ==
    /\ over' = [m \in Menus |-> over[m] \cup (ends[m] \ ran[m])]
    /\ over' # over
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, subs, look, again, strays, lies,
                   pvars, big, askers, stored, could, nos, untrue, bvars>>

\* The main agent's turn ends, and its calls with it: none of their menus stands or is to come.
\* Under PromptEnds a prompt is taken for that end, which a person may queue at any moment. Under
\* AnyId a late post of a turn that ended is, once there is one.
TurnEnds ==
    /\ Turns
    /\ (\A m \in Menus : Live(m) \subseteq subs[m])
       \/ Break = "PromptEnds"
       \/ (Break = "AnyId" /\ \E m \in Menus : ~(over[m] \subseteq subs[m]))
    /\ EndCalls([m \in Menus |->
                    (1..posts[m]) \ (IF Break = "TurnEndsAll" THEN {} ELSE subs[m])])

\* The subagent ends, and its calls with it.
SubEnds ==
    /\ Turns
    /\ \A m \in Menus : Live(m) \cap subs[m] = {}
    /\ EndCalls(subs)

\* An end is stored late: it came after the calls up to `j`, none of whose menus stands or is to
\* come, and others were posted since. It ends those it came after, the main agent's or a subagent's
\* (`s`). Under LateEnd it ends every one stored before it.
LateEnds ==
    /\ Turns
    /\ \E j \in Numbers, s \in BOOLEAN :
         LET whose == [m \in Menus |-> IF s THEN subs[m] ELSE (1..posts[m]) \ subs[m]]
             came == [m \in Menus |-> whose[m] \cap (1..j)]
         IN /\ \E m \in Menus : came[m] # {} /\ j < posts[m]
            /\ \A m \in Menus : came[m] \cap Live(m) = {}
            /\ EndCalls(IF Break = "LateEnd" THEN whose ELSE came)

\* F-1014: a call is posted at any moment, of any agent: one that asks, whose menu will be drawn,
\* or one that asks nobody. With Turns it is the main agent's, or a subagent's (`s`).
PostTall(m, asks_, s) ==
    /\ Tall /\ (asks_ \/ Others)
    /\ Cardinality({c \in Calls : c[2] <= posts[c[1]]}) < MaxPosts
    /\ asks_ => draws + Len(wait) < MaxDraws
    /\ posts' = [posts EXCEPT ![m] = @ + 1]
    /\ LET c == <<m, posts[m] + 1>>
       IN IF asks_ THEN /\ wait' = Append(wait, [m |-> m, c |-> NoCount, i |-> c[2]])
                        /\ askers' = askers \cup {c}
                   ELSE UNCHANGED <<wait, askers>>
    /\ subs' = IF s THEN [subs EXCEPT ![m] = @ \cup {posts[m] + 1}] ELSE subs
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, other, ran, look, again, strays, lies, pvars, big,
                   stored, could, nos, untrue, over, bvars>>

\* The request of a call that asks is stored, at any moment after its post, or never.
Store(c) ==
    /\ c \in askers \ stored
    /\ stored' = stored \cup {c}
    \* A request has no id of its call. Its input tells the call under Paired. Else it may be of any
    \* posted by then, one that has ended among them, or under ByText of any of those with its text.
    /\ could' = could \cup {<<c, d>> : d \in
           IF c[1] = "u" THEN {} ELSE IF Paired THEN {c}
           ELSE {d \in Calls : d[2] <= posts[d[1]] /\ d[1] # "u" /\ (ByText => d[1] = c[1])}}
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, look, again, strays, lies, pvars,
                   big, askers, nos, untrue, evars>>

\* A person attaches with a terminal of another size, or the framework sizes the pane, at any
\* moment. The pane keeps that size when the person leaves.
Resize ==
    /\ Tall /\ big' = ~big
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, look, again, strays, lies, pvars,
                   askers, stored, could, nos, untrue, evars>>

\* A call is known to have ended: it ran, or its agent stopped. Not while its menu waits or stands.
Over(c) ==
    /\ Tall /\ c[2] <= posts[c[1]] /\ c[2] \notin GoneCalls[c[1]] /\ c # Cur
    /\ ~\E k \in 1..Len(wait) : <<wait[k].m, wait[k].i>> = c
    /\ ran' = [ran EXCEPT ![c[1]] = @ \cup {c[2]}]
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, look, again, strays, lies, pvars, tvars>>

\* An unequal call is posted, at any moment: a subagent works while a menu stands.
Other ==
    /\ Others /\ ~Tall
    /\ other' = ~other
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, ran, look, again, strays, lies, pvars, tvars>>

\* The next posted call's menu is drawn, the marker on its first option. Under Tall any posted
\* call's may be next: the menu "1 of 2" was recorded for the call posted second.
Draw ==
    /\ screen.m = "none" /\ wait # <<>>
    /\ draws' = draws + 1
    /\ \E k \in (IF Tall THEN 1..Len(wait) ELSE {1}) :
         /\ wait[k].m = "u" => <<"u", wait[k].i>> \in stored
         /\ screen' = [m |-> wait[k].m, c |-> wait[k].c, sel |-> First, n |-> draws + 1,
                       i |-> wait[k].i]
         /\ wait' = SubSeq(wait, 1, k - 1) \o SubSeq(wait, k + 1, Len(wait))
    /\ UNCHANGED <<row, up, restarts, call, task, results, claims, sent, late, confirmed, wrongs>>
    /\ UNCHANGED <<posts, other, ran, look, again, strays, lies, pvars, tvars>>

\* A person moves the marker at the viewer.
ViewerMove(l) ==
    /\ screen.m # "none" /\ screen.sel # l
    /\ screen' = [screen EXCEPT !.sel = l]
    /\ UNCHANGED <<draws, row, up, restarts, call, task, results, claims, sent, late, confirmed,
                   wrongs, pvars, mvars>>

\* A person answers the menu at the viewer (Enter or Esc): it leaves.
ViewerAnswer ==
    /\ screen.m # "none"
    /\ screen' = NoMenu
    /\ Runs
    /\ UNCHANGED <<draws, row, up, restarts, call, task, results, claims, sent, late, confirmed,
                   wrongs, posts, wait, other, look, again, strays, lies, pvars, tvars>>

-----------------------------------------------------------------------------
(* Sessions *)

\* A read of the pane begins while no press of the row's menu is under way: the calls posted, and
\* those that ran, are read first.
Look ==
    /\ Races /\ up /\ row.mark # "pressing" /\ look = {}
    /\ look' = {[p |-> Last, r |-> Ended, e |-> GoneCalls, o |-> Break = "EveryCall" /\ other,
                 s |-> NoMenu, seen |-> FALSE, nth |-> 1]}
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, again, strays, lies, pvars, tvars>>

\* Then the pane: a call may be posted, or answered, before it and after it.
Pane ==
    /\ up /\ \E l \in look : ~l.seen /\ look' = {[l EXCEPT !.s = screen, !.seen = TRUE]}
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, again, strays, lies, pvars, tvars>>

\* Then the calls posted once more: a menu shown becomes the row's, unmarked and keyed by the draw
\* it found, when it is another menu than the row's (by its content, its count, or an equal call
\* posted before this read of the pane and past the row's place) or the row's was sent; a screen
\* with no menu takes the row's away. Under KeepGone a menu gone is left on the row.
Seen(l) ==
    LET s == l.s
        p == IF Break = "PlaceAfter" THEN Last ELSE l.p
    IN row' = IF s.m = "none"
              THEN IF Break = "KeepGone" THEN row ELSE None
              ELSE IF \/ ~Same(row.m, s.m) \/ ~SameCount(row.c, s.c) \/ row.mark = "sent"
                      \/ Break \notin {"NoSign", "NoSignSeen"} /\ Past(row, 1..p[s.m])
                      \/ l.o # row.o
              THEN [None EXCEPT !.m = s.m, !.c = s.c, !.at = s.n, !.place = p[s.m],
                                 !.asked = Asked(l, s.m), !.o = l.o,
                                 !.dead = Asked(l, s.m) \cap l.e[s.m], !.met = l.nth = 2 /\ Meets(l)]
              ELSE row

\* F-1014: the card of a menu that shows only a part. It is changed in place while every call it was
\* read with that has a text still fits, and no other call came to fit: so a person who reads an
\* older page of it never answers another call. Else it is a new card. One whose press is unknown
\* stays until none of its calls fits. The code keys a card by the time of its read. So an answer on
\* its way to a card that is replaced is refused, also when the new one names the same calls.
SeenTall(l) ==
    LET s == l.s
        f == Fit(Part(s.m, big), l.r)
        new == [None EXCEPT !.m = SomeMenu, !.c = s.c, !.at = s.n, !.tx = f.tx, !.un = f.un,
                            !.card = All(f)]
        moved == IF row.mark = "unknown" /\ Break # "AfterUnknown"
                 THEN All(row) \cap All(f) = {}
                 ELSE ~(row.tx \subseteq f.tx) \/ ~(All(f) \subseteq All(row))
        next == IF s.m = "none" THEN None
                ELSE IF Break = "WaitText" /\ f.tx = {} THEN row
                ELSE IF row.m = "none" \/ row.mark = "sent" THEN new
                ELSE IF Break = "KeepText" THEN row
                ELSE IF moved /\ Break # "InPlace" THEN new
                ELSE [row EXCEPT !.tx = f.tx, !.un = f.un]
        \* Whether the card stays the one a person may have answered.
        kept == /\ next # None /\ row # None /\ row.mark # "sent"
                /\ moved => Break \in {"KeepText", "InPlace"}
    IN /\ row' = next
       /\ call' = IF kept \/ Break = "OldCard" THEN call ELSE {[c EXCEPT !.at = 0] : c \in call}
       /\ untrue' = IF s.m # "none" /\ One(f) /\ f.tx # {<<s.m, s.i>>}
                    THEN untrue \cup {s.n} ELSE untrue
       /\ UNCHANGED <<big, askers, stored, could, nos, evars>>

\* F-1031: a menu read while a call's row is not in the table leaves the row's menu as it is.
SeenAny(l) ==
    IF Tall THEN SeenTall(l)
    ELSE /\ IF l.s.m # "none" /\ Dark(noted, l.r) THEN UNCHANGED row ELSE Seen(l)
         /\ UNCHANGED <<call, tvars>>

\* The first read met a call that counts against its card: nothing of it is kept, and the calls and
\* the pane are read once more. The calls read last here and first there are one step: one posted
\* between the two is as one posted before both. Under FirstPane the first read's pane is kept.
Twice(l) ==
    /\ look' = {[p |-> Last, r |-> Ended, e |-> GoneCalls,
                 o |-> Break = "EveryCall" /\ other, nth |-> l.nth + 1,
                 s |-> IF Break = "FirstPane" THEN l.s ELSE NoMenu, seen |-> Break = "FirstPane"]}
    /\ UNCHANGED <<row, call, tvars>>

Read ==
    /\ up
    /\ \/ \E l \in look : /\ l.seen
                          /\ IF Meets(l) /\ ~Dark(noted, l.r)
                                /\ (l.nth = 1 \/ Break = "Loop") /\ Break # "NoRepeat"
                             THEN Twice(l)
                             ELSE SeenAny(l) /\ look' = {}
       \/ /\ ~Races /\ row.mark # "pressing"
          /\ SeenAny([p |-> Last, r |-> Ended, e |-> GoneCalls, o |-> FALSE, s |-> screen,
                      nth |-> 1])
          /\ look' = {}
    /\ UNCHANGED <<screen, draws, up, restarts, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, again, strays, lies, pvars>>

\* An answer may be taken: the row's menu is unmarked.
Open == row # None /\ row.mark = "none"

\* F-681: an answer may be taken again: the row's press is unknown with only the keys that move
\* the marker gone, and the pane, read now, shows that menu with the marker on its first option.
\* Under RetryUnknown an Enter or Escape may have gone too.
Again ==
    /\ ~Tall /\ row # None /\ row.mark = "unknown" /\ row.try < MaxTries
    /\ row.keys = "marker" \/ Break = "RetryUnknown"
    /\ Stands(row) /\ ~Dark(noted, Ended) /\ screen.sel = First

\* F-1014: a card of a part offers its Yes only with one text and no other call that may be it.
Offered(l) == Tall /\ l = Yes => One(row) \/ (Break = "YesMissing" /\ row.tx = {})

\* A person reads the row's menu in the inbox and answers it by a label or `esc`. With Prompts'
\* steps (F-828) the answer is numbered and goes to Prompts' read first; a person answers again
\* only once the last answer was answered.
Answer(l) ==
    /\ Open \/ Again
    /\ Offered(l)
    /\ IF Late
       THEN /\ ans = {} /\ asks < MaxAsks
            /\ asks' = asks + 1
            /\ ans' = {[n |-> asks + 1, m |-> row.m, label |-> l, st |-> "read", at |-> row.at]}
            /\ UNCHANGED <<call, aq, aopen, gones, lateClaims>>
       ELSE /\ call = {}
            /\ call' = {[m |-> row.m, label |-> l, n |-> 0, at |-> row.at, card |-> row.card,
                         saw |-> All(row)]}
            /\ UNCHANGED pvars
    /\ UNCHANGED <<screen, draws, row, up, restarts, task, results, claims, sent, late,
                   confirmed, wrongs, mvars>>

\* Marked pressing, its press in a task, which carries the claim's key and the answer's number.
\* A read of the pane under way is dropped.
Mark(m, l, by, try, n, saw) ==
    /\ row' = [row EXCEPT !.mark = "pressing", !.label = l, !.keys = "none", !.try = try]
    /\ task' = {[m |-> m, c |-> row.c, place |-> row.place, asked |-> row.asked, o |-> row.o,
                 dead |-> row.dead, met |-> row.met, label |-> l, by |-> by, step |-> "check",
                 at |-> KeyOf(try),
                 n |-> n, tx |-> row.tx, fits |-> All(row), saw |-> saw, on |-> <<>>,
                 snap |-> IF Break = "TableFirst" THEN {InTable}
                          ELSE IF Break = "FileFirst" THEN {noted} ELSE {}]}
    /\ look' = {}

\* Sessions takes the answer when the row shows that menu, it may be taken, and its key's claim
\* is taken in `Acts`; else refused, and nothing goes. An answer again claims the next try's
\* key, so the unknown try's claim stays settled. F-828: a press read past its caller's
\* deadline is refused `caller_gone` and presses nothing (under NoPressDeadline it is taken).
Take(c) ==
    /\ up /\ c \in call /\ task = {}
    /\ call' = call \ {c}
    /\ IF Late /\ c.n \in gones /\ Break # "NoPressDeadline"
       THEN UNCHANGED <<row, task, claims, look>> /\ Told(c.n)
       ELSE IF Open /\ row.m = c.m /\ row.at = c.at /\ row.card = c.card /\ Offered(c.label)
               /\ Key \notin claims
       THEN /\ Mark(c.m, c.label, "person", row.try, c.n, c.saw) /\ claims' = claims \cup {Key}
            /\ UNCHANGED pvars
       ELSE IF Again /\ row.m = c.m /\ row.at = c.at
       THEN /\ Mark(c.m, c.label, "person", row.try + 1, c.n, c.saw)
            /\ claims' = claims \cup {KeyOf(row.try + 1)}
            /\ UNCHANGED pvars
       ELSE UNCHANGED <<row, task, claims, look>> /\ Told(c.n)
    /\ UNCHANGED <<screen, draws, up, restarts, results, sent, late, confirmed, wrongs>>
    /\ UNCHANGED <<posts, wait, other, ran, again, strays, lies, tvars>>

\* Under Default, Sessions answers an unmarked menu itself, its first option.
Default ==
    /\ Break = "Default" /\ up /\ task = {} /\ row # None /\ row.mark = "none"
    /\ Mark(row.m, First, "sessions", row.try, 0, {})
    /\ UNCHANGED <<screen, draws, up, restarts, call, results, claims, sent, late, confirmed,
                   wrongs, posts, wait, other, ran, again, strays, lies, pvars, tvars>>

\* The task's first step: the pane must show the menu the answer names, or nothing goes
\* (refused; `sign` when an equal call was posted since the card's read). Escape ends it; for a
\* label the keys that move the marker go, and land or not (a key lost, a person's key between).
\* Under Unchecked the keys go whatever menu the pane shows.
Check(t) ==
    /\ up /\ t \in task /\ t.step = "check"
    /\ IF \/ Stands(t) /\ ~Dark(NotesOf(t), Ended) /\ (Tall => Fits(t) \/ Break = "NoFits")
          \/ Break = "Unchecked" /\ screen.m # "none"
       THEN /\ late' = IF sent[screen.n] > 0 THEN late \cup {screen.n} ELSE late
            /\ wrongs' = IF ~Named(t) THEN wrongs \cup {screen.n} ELSE wrongs
            /\ IF t.label = "esc"
               THEN Ends(t, "esc") /\ UNCHANGED results
               ELSE /\ screen' \in {screen, [screen EXCEPT !.sel = t.label]}
                    /\ task' = {[t EXCEPT !.step = "back"]}
                    /\ UNCHANGED <<sent, confirmed, results, strays, ran>>
            /\ UNCHANGED again
       ELSE /\ task' = {}
            /\ results' = Result(t, "none", IF ~Dark(noted, Ended) /\ (Sign(t) \/ Tall)
                                           THEN "sign" ELSE "none")
            /\ again' = IF ~Tall /\ ~Dark(noted, Ended) /\ screen.n = t.at[1] /\ again[screen.n] < 2
                        THEN [again EXCEPT ![screen.n] = @ + 1] ELSE again
            /\ UNCHANGED <<screen, sent, late, confirmed, wrongs, strays, ran>>
    /\ UNCHANGED <<draws, row, up, restarts, call, claims, posts, wait, other, look, lies, pvars,
                   tvars>>

\* The read-back: Enter goes only once the pane shows that menu with the marker on the label
\* answered; else no Enter goes, and the press is unknown, only its marker's keys gone. Under
\* NoReadBack Enter goes on whatever the marker is on.
Back(t) ==
    /\ up /\ t \in task /\ t.step = "back"
    /\ IF (StandsBack(t) /\ screen.sel = t.label) \/ (Break = "NoReadBack" /\ screen.m # "none")
       THEN /\ wrongs' = IF screen.sel # t.label \/ ~Named(t) THEN wrongs \cup {screen.n}
                         ELSE wrongs
            /\ Ends(t, screen.sel) /\ UNCHANGED results
       ELSE /\ task' = {}
            /\ results' = Result(t, "unknown", "marker")
            /\ UNCHANGED <<screen, sent, confirmed, wrongs, strays, ran>>
    /\ UNCHANGED <<draws, row, up, restarts, call, claims, late, posts, wait, other, look, again,
                   lies, pvars, tvars>>

\* After the Enter or Escape: the pane is read, and then the calls posted. A pane that no longer
\* shows that very menu says that it was answered (sent), also when an equal menu stands there:
\* its call was posted before it was drawn. The same menu still there is unknown, and so is a pane
\* that no read could tell. Under NoSignLeft an equal menu counts as the same.
Left(t) ==
    /\ up /\ t \in task /\ t.step = "left"
    /\ task' = {}
    /\ \/ LET there == /\ Shows(t.m) /\ SameCount(screen.c, t.c)
                       /\ ~Sign(t) \/ Break = "NoSignLeft"
                       /\ Tall => /\ All(Fit(Part(screen.m, big), Ended)) \cap t.fits # {}
                                  /\ Break = "SizeTells" => Part(screen.m, big) = t.on[2]
              mark == IF there THEN "unknown" ELSE "sent"
              \* A No, or Escape, read as sent on a card with one call that fits ends that call.
              no == IF Tall /\ ~there /\ t.label # Yes /\ Cardinality(t.fits) = 1
                    THEN t.fits ELSE {}
          IN /\ Shows(t.m) => ~Dark(noted, Ended)
             /\ results' = Result(t, mark, "end")
             /\ lies' = IF Tall
                        THEN IF ~there /\ screen.n = t.on[1] THEN lies \cup {screen.n} ELSE lies
                        ELSE IF there # (screen.n = t.at[1]) THEN lies \cup {t.at[1]} ELSE lies
             /\ nos' = IF Break = "KeepNo" THEN nos \cup no ELSE nos
             /\ ran' = IF Break = "KeepNo" \/ ~Tall THEN ran
                       ELSE [m \in Menus |-> ran[m] \cup {c[2] : c \in {d \in no : d[1] = m}}]
       \/ results' = Result(t, "unknown", "end") /\ UNCHANGED <<lies, nos, ran>>
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, claims, sent, late, confirmed, wrongs,
                   posts, wait, other, look, again, strays, pvars, big, askers, stored,
                   could, untrue, evars>>

\* Sessions takes the task's answer and settles its claim: sent or unknown stays marked and
\* claimed, with the keys that went; a refusal, which pressed nothing, takes the mark back and
\* frees the claim (`free: true`), and the next read finds what the pane shows. A refused answer
\* again goes back to the unknown it answered. Under KeepClaim the refusal's claim stays. A card
\* refused for the sign leaves the row at once, and the next read finds the menu that stands; under
\* KeepRefused it stays open, and a person may press it in vain again.
Pressed(r) ==
    /\ up /\ r \in results
    /\ results' = {}
    /\ row' = IF row.m = r.m /\ row.mark = "pressing"
              THEN IF r.keys = "sign" /\ Break # "KeepRefused"
                   THEN None
                   ELSE IF r.mark = "none" /\ row.try > 0
                   THEN [row EXCEPT !.mark = "unknown", !.keys = "marker", !.try = @ - 1]
                   ELSE IF r.mark = "none"
                   THEN [row EXCEPT !.mark = "none", !.label = "none"]
                   ELSE [row EXCEPT !.mark = r.mark, !.keys = r.keys]
              ELSE row
    /\ claims' = IF r.mark = "none" /\ Break # "KeepClaim" THEN claims \ {r.at} ELSE claims
    /\ Told(r.n)
    /\ UNCHANGED <<screen, draws, up, restarts, call, task, sent, late, confirmed, wrongs, mvars>>

\* A press of ours refused the call (`esc` stands for No too) and read as sent: the call is marked as
\* ended, when the card can be of one call only. The mark is lost once a read takes the row away.
\* Under MarkLast the newest equal call is marked, which may be another's.
\* Under Tall it changes nothing: `Left` has ended that call then.
MarkRefused ==
    /\ Turns /\ up /\ row.mark = "sent" /\ row.label = "esc" /\ Cardinality(row.asked) = 1
    /\ EndCalls([m \in Menus |-> IF m # row.m THEN {}
                                 ELSE IF Break = "MarkLast" THEN {posts[m]} ELSE row.asked])

\* A restart: the call under way, the task and its answer are lost (the task ends with
\* Sessions); the row stays, and so does its claim, closed as interrupted.
Restart ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1
    /\ call' = {} /\ task' = {} /\ results' = {} /\ look' = {}
    /\ UNCHANGED <<screen, draws, row, claims, sent, late, confirmed, wrongs, pvars>>
    /\ UNCHANGED <<posts, wait, other, ran, again, strays, lies, tvars>>

\* Recover: a press marked pressing may have gone, its Enter or Escape with it, so it is
\* unknown, never pressed again.
Recover ==
    /\ ~up
    /\ up' = TRUE
    /\ row' = IF row.mark = "pressing" THEN [row EXCEPT !.mark = "unknown", !.keys = "end"]
              ELSE row
    /\ UNCHANGED <<screen, draws, restarts, call, task, results, claims, sent, late, confirmed,
                   wrongs, pvars, mvars>>

-----------------------------------------------------------------------------
(* Prompts' steps before the press (F-828), and Acts *)

PKept == UNCHANGED <<screen, draws, row, up, restarts, task, results, claims, sent, late,
                     confirmed, wrongs, mvars>>

\* Time passes: the answer's one deadline (Prompts' take, 15 s from the person's answer) passes.
Gone(a) ==
    /\ a \in ans /\ a.n \notin gones
    /\ gones' = gones \cup {a.n}
    /\ UNCHANGED <<asks, ans, aq, aopen, lateClaims, call>> /\ PKept

\* Prompts answers its read in time: the claim of the answer's own row goes to Acts.
ReadTaken(a) ==
    /\ a \in ans /\ a.st = "read" /\ a.n \notin gones
    /\ ans' = {[a EXCEPT !.st = "claim"]}
    /\ aq' = Append(aq, [n |-> a.n, kind |-> "claim"])
    /\ UNCHANGED <<asks, aopen, gones, lateClaims, call>> /\ PKept

\* The read is not answered by the deadline: nothing was claimed, so the answer is refused
\* (`{:not_taken, :read}`) and may be given again at once.
ReadGone(a) ==
    /\ a \in ans /\ a.st = "read" /\ a.n \in gones
    /\ ans' = {}
    /\ UNCHANGED <<asks, aq, aopen, gones, lateClaims, call>> /\ PKept

\* Acts takes the next claim: read past its caller's deadline it is refused `caller_gone` and
\* writes nothing (under NoClaimDeadline it is written). Its answer reaches a caller still waiting
\* on it, or is lost; a claim written goes on to the press.
ActsClaim ==
    /\ aq # <<>> /\ Head(aq).kind = "claim"
    /\ aq' = Tail(aq)
    /\ LET h == Head(aq)
           waiting == {a \in ans : a.n = h.n /\ a.st = "claim"}
       IN IF h.n \in gones /\ Break # "NoClaimDeadline"
          THEN /\ \/ ans' = ans \ waiting
                  \/ UNCHANGED ans
               /\ UNCHANGED <<asks, aopen, gones, lateClaims, call>>
          ELSE /\ aopen' = aopen \cup {h.n}
               /\ lateClaims' = IF h.n \in gones THEN lateClaims \cup {h.n} ELSE lateClaims
               /\ \/ /\ waiting # {}
                     /\ ans' = {[a EXCEPT !.st = "press"] : a \in ans}
                     /\ call' = call \cup {[m |-> a.m, label |-> a.label, n |-> a.n, at |-> a.at,
                                              card |-> {}, saw |-> {}] : a \in ans}
                  \/ UNCHANGED <<ans, call>>
               /\ UNCHANGED <<asks, gones>>
    /\ PKept

\* The claim's answer did not come by the deadline: its row is read back by the claim's state.
ClaimLost(a) ==
    /\ a \in ans /\ a.st = "claim" /\ a.n \in gones
    /\ ans' = {[a EXCEPT !.st = "resolve"]}
    /\ aq' = Append(aq, [n |-> a.n, kind |-> "read"])
    /\ UNCHANGED <<asks, aopen, gones, lateClaims, call>> /\ PKept

\* Acts answers the read-back, after the claim it queued behind: a row written is settled
\* (`failed`, `free: true`, nothing pressed), and the answer is refused (`{:not_taken, :claim}`).
ActsRead ==
    /\ aq # <<>> /\ Head(aq).kind = "read"
    /\ aq' = Tail(aq)
    /\ IF \E a \in ans : a.n = Head(aq).n /\ a.st = "resolve"
       THEN Told(Head(aq).n)
       ELSE UNCHANGED <<asks, ans, aopen, gones, lateClaims>>
    /\ UNCHANGED call /\ PKept

\* The read-back is not answered within the clock: nothing is known, so the answer is unknown,
\* and a row written stays open for the sweep.
ReadBackLost(a) ==
    /\ a \in ans /\ a.st = "resolve"
    /\ ans' = {}
    /\ UNCHANGED <<asks, aq, aopen, gones, lateClaims, call>> /\ PKept

\* The press is not answered past its caller's whole wait and no press of it runs: unknown, and
\* its row settled so (`Acts.answered/4`).
PressLost(a) ==
    /\ a \in ans /\ a.st = "press" /\ a.n \in gones
    /\ ~\E t \in task : t.n = a.n
    /\ ~\E r \in results : r.n = a.n
    /\ Told(a.n)
    /\ UNCHANGED call /\ PKept

\* Prompts' read settles an answer's row still claimed once its caller's wait has ended (its
\* `until`), outcome unknown. Under NoSweep it stays open.
Sweep(n) ==
    /\ Break # "NoSweep"
    /\ n \in aopen /\ ~\E a \in ans : a.n = n
    /\ aopen' = aopen \ {n}
    /\ UNCHANGED <<asks, ans, aq, gones, lateClaims, call>> /\ PKept

PromptsNext ==
    \/ \E a \in ans : Gone(a) \/ ReadTaken(a) \/ ReadGone(a) \/ ClaimLost(a) \/ ReadBackLost(a)
                      \/ PressLost(a)
    \/ ActsClaim \/ ActsRead
    \/ \E n \in aopen : Sweep(n)

-----------------------------------------------------------------------------

Init ==
    /\ screen = NoMenu /\ draws = 0
    /\ row = None
    /\ up = TRUE /\ restarts = 0
    /\ call = {} /\ task = {} /\ results = {} /\ claims = {}
    /\ sent = [n \in Draws |-> 0] /\ late = {} /\ confirmed = {} /\ wrongs = {}
    /\ asks = 0 /\ ans = {} /\ aq = <<>> /\ aopen = {} /\ gones = {} /\ lateClaims = {}
    /\ posts = [m \in Menus |-> 0] /\ wait = <<>> /\ look = {} /\ strays = {} /\ lies = {}
    /\ other = FALSE /\ ran = [m \in Menus |-> {}] /\ again = [n \in Draws |-> 0]
    /\ big = FALSE /\ askers = {} /\ stored = {} /\ could = {} /\ nos = {} /\ untrue = {}
    /\ subs = [m \in Menus |-> {}] /\ over = [m \in Menus |-> {}]
    /\ owed = [m \in Menus |-> {}] /\ lost = [m \in Menus |-> {}] /\ noted = [m \in Menus |-> {}]

Next ==
    \/ \E m \in Menus, k \in Batches, s \in {FALSE, Turns} : Post(m, k, s)
    \/ \E m \in Menus, i \in Draws : WriteRow(m, i) \/ Unnote(m, i) \/ LoseRow(m, i)
    \/ TurnEnds \/ SubEnds \/ LateEnds \/ MarkRefused
    \/ \E m \in Menus, a \in BOOLEAN, s \in {FALSE, Turns} : PostTall(m, a, s)
    \/ \E c \in askers : Store(c)
    \/ \E c \in Calls : Over(c)
    \/ \E l \in Ls : ViewerMove(l)
    \/ Resize
    \/ Draw \/ Other \/ ViewerAnswer \/ Look \/ Pane \/ Read \/ Default \/ Restart \/ Recover
    \/ \E l \in Choices : Answer(l)
    \/ \E c \in call : Take(c)
    \/ \E t \in task : Check(t) \/ Back(t) \/ Left(t)
    \/ \E r \in results : Pressed(r)
    \/ PromptsNext

\* Without Races, Read is the whole read.
\* Look, Pane and Read are strong-fair: answers taken again and again, each refused, mark the row
\* pressing between reads, and the code reads the pane again after each press's answer.
Fairness ==
    /\ SF_vars(Look) /\ SF_vars(Pane) /\ SF_vars(Read)
    /\ WF_vars(Recover) /\ WF_vars(\E c \in call : Take(c))
    /\ WF_vars(\E t \in task : Check(t)) /\ WF_vars(\E t \in task : Back(t))
    /\ WF_vars(\E t \in task : Left(t)) /\ WF_vars(\E r \in results : Pressed(r))
    /\ WF_vars(PromptsNext)
    /\ WF_vars(\E m \in Menus, i \in Draws : WriteRow(m, i))
    /\ WF_vars(\E m \in Menus, i \in Draws : Unnote(m, i))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

\* An answer given up while its call still waits for Sessions leaves that call, and the next answer
\* adds its own (F-828).
Max1(k) == IF k > 1 THEN k ELSE 1

TypeOK ==
    /\ screen.m = "none" \/ (screen.m \in Menus /\ screen.sel \in Ls /\ screen.n \in Draws)
    /\ draws \in 0..MaxDraws
    /\ row = None \/ (row.m \in Menus /\ row.mark \in Marks /\ row.label \in Choices \cup {"none"}
                      /\ row.at \in Draws /\ row.keys \in Keys /\ row.try \in Tries
                      /\ row.place \in 0..MaxDraws /\ row.asked \subseteq Draws
                      /\ row.met \in BOOLEAN)
    /\ ran \in [Menus -> SUBSET Numbers]
    /\ stored \subseteq askers /\ askers \subseteq Calls
    /\ could \subseteq stored \X Calls
    /\ row.dead \subseteq row.asked
    /\ subs \in [Menus -> SUBSET Numbers] /\ over \in [Menus -> SUBSET Numbers]
    /\ \A m \in Menus : owed[m] \cup lost[m] \cup noted[m] \subseteq 1..posts[m]
    /\ \A m \in Menus : owed[m] \cap lost[m] = {}
    /\ Owes => ~Tall /\ ~Late
    /\ Batches \subseteq Draws /\ Cardinality(look) <= 1
    /\ posts \in [Menus -> 0..(IF Tall THEN MaxPosts ELSE MaxDraws)]
    /\ draws + Len(wait) <= MaxDraws
    /\ up \in BOOLEAN /\ restarts \in 0..MaxRestarts
    /\ Cardinality(call) <= Max1(MaxAsks) /\ Cardinality(task) <= 1 /\ Cardinality(results) <= 1
    /\ claims \subseteq Draws \X Tries \X (0..MaxDraws) \X SUBSET (Menus \X (1..MaxPosts))
    /\ asks \in 0..MaxAsks /\ Cardinality(ans) <= 1
    /\ ans \subseteq [n : Asks, m : Menus, label : Choices, st : Steps, at : Draws]
    /\ aq \in Seq([n : Asks, kind : {"claim", "read"}]) /\ Len(aq) <= 2 * MaxAsks
    /\ aopen \subseteq Asks /\ gones \subseteq Asks /\ lateClaims \subseteq Asks
    /\ \A c \in call : c.n \in 0..MaxAsks

\* No default: every key of the framework's that answers a menu comes from a person's answer.
OnlyAsked == \A c \in confirmed : c.by = "person"

\* A press lands only on the menu it names, and Enter confirms only the label answered.
OnNamed == wrongs = {}

\* F-1011: an Enter or Escape goes only on the draw the card was read from, never on an equal menu
\* that came after it (NoSign, NoSignBack, NoCount, PlaceAfter, OneId, RanAfter, EndAfter,
\* PromptEnds, AnyId, LateEnd, TurnEndsAll, MarkLast).
OnRead == strays = {}

\* F-1011: a press whose menu was read as gone is not told unknown, and one whose menu was read as
\* standing is not told sent (NoSignLeft).
ToldTrue == lies = {}

\* F-1011: a person's press on the menu that stands is refused once at most, when both reads for
\* its card met a call that counts against it (EveryCall, KeepRefused).
RefusedOnce == \A n \in Draws : again[n] <= 1

\* F-1011: a card opens after two reads at most, whatever they met (Loop).
TwoReads == \A l \in look : l.nth <= 2

\* F-1011: a press on the menu that stands is never refused when one of the two reads met no such
\* call (NoRepeat).
RefusedMet ==
    \A t \in task : t.step = "check" /\ screen.n = t.at[1] /\ ~Stands(t) => t.met

\* F-1011: a press on the menu that stands is never refused only for a call that had ended when the
\* read for its card began (NoEnd).
RefusedLive ==
    \A t \in task : t.step = "check" /\ screen.n = t.at[1] /\ ~Stands(t)
                    => Past([t EXCEPT !.asked = @ \ t.dead], InTable[t.m])

\* F-1011: no call is taken as ended while its menu stands or is still to be drawn.
EndedIsOver == \A m \in Menus : over[m] \cap Live(m) = {}

\* A menu's draw is answered at most once, whatever the outcome: one Enter or Escape of the
\* framework's goes on it at most, and no key of the framework's goes on it after one (F-681:
\* an answer again follows only keys that move the marker).
AtMostOnce == (\A n \in Draws : sent[n] <= 1) /\ late = {}

\* A menu the inbox shows open can be answered: no claim holds its key, so a person's answer
\* after a refused press is taken, not refused as already claimed (F-664).
OpenIsFree == (row # None /\ row.mark = "none") => Key \notin claims

\* F-681: a menu whose press only moved the marker, shown again with the marker on its first
\* option, can be answered again: its next try's key is free.
AgainIsFree == Again => KeyOf(row.try + 1) \notin claims

\* The row's menu goes once the pane no longer shows a menu, so its prompt leaves the inbox.
LeavesWhenGone == (screen.m = "none" /\ row # None) ~> (row = None \/ screen.m # "none")

\* A menu the pane shows becomes the row's.
MenuShown == \A m \in Menus : Shows(m) ~> (row.m = m \/ ~Shows(m))

\* F-1011: an open card of an older menu does not stay: while the pane shows a menu, the row comes
\* to hold that very one, and a press of it is not refused for the sign (NoSignSeen).
FreshCard == \A n \in Draws : (screen.n = n) ~> (screen.n # n \/ (row.at = n /\ Stands(row)))

\* F-1031: a row that was owed keeps no card away once it is written (NoteStays). A lost one does
\* until its call has ended (LostStays).
OwedCard ==
    \A n \in Draws : (screen.n = n) ~> \/ screen.n # n \/ (row.at = n /\ Stands(row))
                                       \/ \E m \in Menus : ~(lost[m] \subseteq GoneCalls[m])

\* F-1014: a card that gives one text gives that of the menu its read found.
TextTrue == untrue = {}

\* F-1014: a card never leaves the menu's own text out: once stored, its request is one that fits.
OwnFits == Tall /\ screen.m # "none" /\ Cur \in stored => Cur \in Fit(Part(screen.m, big), Ended).tx

\* F-1014: a menu that shows a part comes to a card, though no request of it is ever stored.
CardShown == (screen.m # "none") ~> (screen.m = "none" \/ row.m # "none")

\* F-1014: the text comes: once the menu's request is stored, and every other call has ended, has a
\* text that shows another part, or an end that rules it out, its card gives the one text.
\* A press under way or unknown keeps its card.
\* It says so of the calls and requests alone, never by the rule (`Dropped`) it checks: a break of
\* the rule would else hide what it breaks. `Spent`: every call a request may be of has ended.
Spent(d) == May(d) # {} /\ \A e \in May(d) : e[2] \in GoneCalls[e[1]]
Alone(c) ==
    \A d \in Calls :
        \/ d = c \/ d[2] > posts[d[1]]
        \/ (d[2] \in GoneCalls[d[1]] \/ d \in nos) /\ (d \in stored \ Known => Spent(d))
        \/ d \in Known /\ Part(d[1], big) # Part(c[1], big)
        \/ /\ d \notin stored /\ ~\E u \in stored : May(u) = {}
           /\ EndSeen(c[1]) /\ EndSeen(d[1])
           /\ EndKept(d[1]) /\ PostEnd(d[1]) # End(c[1])
Clear(c) == Cur = c /\ c \in Known /\ Alone(c)
\* What fits then is that one request, whatever the card has yet.
ClearFits ==
    Tall => \A c \in Calls :
        Clear(c) => LET f == Fit(Part(c[1], big), Ended) IN f.tx = {c} /\ f.un = {}
TextComes ==
    \A c \in Calls :
        Clear(c) ~> \/ ~Clear(c)
                    \/ row.tx = {c} /\ row.un = {}
                    \/ row.mark \in {"pressing", "unknown"}

\* F-828: a press goes only for the person's latest answer, never for one its caller was
\* answered about and the person has moved on from (NoPressDeadline).
PressOnlyLatest == \A t \in task : t.by = "person" /\ Late => t.n = asks

\* Acts writes no answer's claim past its caller's deadline (NoClaimDeadline).
NoLateClaim == lateClaims = {}

\* No answer's row stays claimed for good, even when its claim's answer and the read of it were
\* both lost (NoSweep).
ClaimEnds == \A n \in Asks : (n \in aopen) ~> (n \notin aopen)

=============================================================================
