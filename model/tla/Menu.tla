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
(* A read's steps are apart only with `Races`. No configuration of the     *)
(* gate has `Races` with a restart or a deadline, so none puts one of      *)
(* these between two steps of a read. `slow/Menu_EqualRestart`, run by     *)
(* hand, does so with a restart; no configuration does with a deadline.    *)
(*                                                                         *)
(* The code of the sign follows in the next unit of F-1011. Until then the *)
(* code compares a menu by its content and its count, and keeps no         *)
(* `place`. So it does not hold these yet, for equal calls one after       *)
(* another: `OnRead`, `ToldTrue` and `FreshCard`.                          *)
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
    Labels,       \* each menu's options, in order; the marker starts on the first, e.g. <<"a", "b">>
    MaxDraws,     \* how many times the program draws a menu
    Batches,      \* how many equal calls may be posted at once, to run side by side, e.g. {1, 2}
    Others,       \* whether unequal calls are posted too, a subagent's
    Races,        \* whether a call may be posted or answered during a read of the pane, and may
                  \* never run (one denied); else a read is one step, and each call answered runs
    MaxRestarts,  \* restarts of Sessions
    MaxTries,     \* how many times a person answers a menu again after an unknown press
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
    "Loop"          \* the pane is read again for as long as a read meets such a call
}

ASSUME Break \in Breaks /\ MaxAsks \in Nat /\ Races \in BOOLEAN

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
         asked |-> {}, o |-> FALSE, met |-> FALSE, keys |-> "none", try |-> 0]
NoMenu == [m |-> "none", c |-> NoCount, sel |-> "none", n |-> 0]

VARIABLES
    screen,    \* the pane: the menu drawn, [m, c (its count, <<1, 2>> for "1 of 2"), sel (the
               \* marker's label), n (its draw)], or NoMenu
    draws,     \* the menus drawn so far
    row,       \* the agent row's menu: None, or [m, c, mark, label (the answer marked), at (the
               \* draw its read found), place (the equal calls posted before that read), asked
               \* (the equal calls the menu may be of, by number: see Asked), met (ghost: both
               \* reads met a call that counts against the card: see Meets), keys (an
               \* unknown press's: "marker" when only the keys that move the marker may have
               \* gone, "end" when an Enter or Escape may have),
               \* try (the answers again after an unknown; KeyOf is its claim's key)]
    up,        \* Sessions runs
    restarts,
    call,      \* a person's answer on its way to Sessions: {} or {[m, label, at]}, at the draw of
               \* the card answered
    task,      \* the press in flight: {} or {[m, c, place, asked, met, label, by, step, at]}, step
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
    look,      \* the read of the pane under way: {} or {[p (posts, read first), r (ran, read
               \* first), o (other), s (the pane, read next), seen (whether it was), nth (1, or 2
               \* for the read once more)]}
    again,     \* ghost: draws that stood while a press was refused for the sign: n -> times
    strays,    \* ghost: draws an Enter or Escape went on that the card was not read from
    lies       \* ghost: draws whose press was answered against what the pane had shown

mvars == <<posts, wait, other, ran, look, again, strays, lies>>

pvars == <<asks, ans, aq, aopen, gones, lateClaims>>

vars == <<screen, draws, row, up, restarts, call, task, results, claims, sent, late, confirmed,
          wrongs, pvars, mvars>>

Draws == 1..MaxDraws
Tries == 0..MaxTries
\* Whether two menus read as one: by all their content, the detail among it. Under NoDetail the
\* menus differ in the detail alone, and it is not compared.
Same(m, o) == m = o \/ (Break = "NoDetail" /\ m # "none" /\ o # "none")
SameCount(c, d) == c = d \/ Break = "NoCount"
Shows(m) == screen.m # "none" /\ Same(screen.m, m)
\* Whether a call posted past the place of `r` (a row or a task), by the time `n` calls were, is
\* equal to an earlier one its menu may be of: the sign of another menu. The code counts any call
\* when it knows none the menu may be of; here it does not, as a subagent's is always there.
Past(r, n) == \E j \in (r.place + 1)..n : \E i \in r.asked : i < j
\* Under EveryCall an unequal call posted is taken for the sign too.
Sign(r) ==
    /\ Break # "NoSign"
    /\ Past(r, posts[r.m]) \/ (Break = "EveryCall" /\ other # r.o)
\* The calls of `m` the menu just read may be of: those posted by the end of the read that had not
\* run at its start.
Asked(l, m) ==
    (1..(IF Break = "OneId" THEN l.p[m] ELSE posts[m]))
        \ (IF Break = "RanAfter" THEN ran[m] ELSE l.r[m])
\* Whether a call posted during the read, past its first look at the calls, counts against the card
\* it would open.
Meets(l) ==
    /\ l.s.m # "none"
    /\ Past([place |-> l.p[l.s.m], asked |-> Asked(l, l.s.m)], posts[l.s.m])
\* The menu on the pane is answered: its call runs, or never does. It is the last one drawn, so its
\* number is that of the calls posted but for those not yet drawn.
Runs ==
    LET one == [ran EXCEPT ![screen.m] = @ \cup {posts[screen.m] - Len(wait)}]
    IN ran' \in IF Races THEN {ran, one} ELSE {one}
\* Whether the pane shows the very menu `o` names (a row or a task): its content, its count, and no
\* equal call posted since its read.
Stands(o) == Shows(o.m) /\ SameCount(screen.c, o.c) /\ ~Sign(o)
StandsBack(t) ==
    /\ Shows(t.m) \/ (Break = "NoDetailBack" /\ screen.m # "none")
    /\ SameCount(screen.c, t.c)
    /\ ~Sign(t) \/ Break = "NoSignBack"
\* The key of the row's claim: the read that found its menu, told by its draw and its place, since a
\* later read may find the same draw with a newer place (the code keys it by the read's time).
KeyOf(try) == <<row.at, try, row.place>>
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
    /\ strays' = IF screen.n # t.at[1] THEN strays \cup {screen.n} ELSE strays
    /\ task' = {[t EXCEPT !.step = "left"]}
    /\ \/ /\ screen' = NoMenu
          /\ confirmed' = confirmed \cup {[n |-> screen.n, label |-> label, by |-> t.by]}
          /\ Runs
       \/ UNCHANGED <<screen, confirmed, ran>>

-----------------------------------------------------------------------------
(* The program and a person at the viewer *)

\* The program posts `k` equal calls, once no menu of an earlier call is left: one alone, whose
\* menu has no count, or several that run side by side, each menu with its count.
Post(m, k) ==
    /\ screen.m = "none" /\ wait = <<>> /\ draws + k <= MaxDraws
    /\ posts' = [posts EXCEPT ![m] = @ + k]
    /\ wait' = [i \in 1..k |-> [m |-> m, c |-> IF k = 1 THEN NoCount ELSE <<i, k>>]]
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, other, ran, look, again, strays, lies, pvars>>

\* An unequal call is posted, at any moment: a subagent works while a menu stands.
Other ==
    /\ Others
    /\ other' = ~other
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, ran, look, again, strays, lies, pvars>>

\* The next posted call's menu is drawn, the marker on its first option.
Draw ==
    /\ screen.m = "none" /\ wait # <<>>
    /\ draws' = draws + 1
    /\ screen' = [m |-> Head(wait).m, c |-> Head(wait).c, sel |-> First, n |-> draws + 1]
    /\ wait' = Tail(wait)
    /\ UNCHANGED <<row, up, restarts, call, task, results, claims, sent, late, confirmed, wrongs>>
    /\ UNCHANGED <<posts, other, ran, look, again, strays, lies, pvars>>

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
                   wrongs, posts, wait, other, look, again, strays, lies, pvars>>

-----------------------------------------------------------------------------
(* Sessions *)

\* A read of the pane begins while no press of the row's menu is under way: the calls posted, and
\* those that ran, are read first.
Look ==
    /\ Races /\ up /\ row.mark # "pressing" /\ look = {}
    /\ look' = {[p |-> posts, r |-> ran, o |-> Break = "EveryCall" /\ other, s |-> NoMenu,
                 seen |-> FALSE, nth |-> 1]}
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, again, strays, lies, pvars>>

\* Then the pane: a call may be posted, or answered, before it and after it.
Pane ==
    /\ up /\ \E l \in look : ~l.seen /\ look' = {[l EXCEPT !.s = screen, !.seen = TRUE]}
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, again, strays, lies, pvars>>

\* Then the calls posted once more: a menu shown becomes the row's, unmarked and keyed by the draw
\* it found, when it is another menu than the row's (by its content, its count, or an equal call
\* posted before this read of the pane and past the row's place) or the row's was sent; a screen
\* with no menu takes the row's away. Under KeepGone a menu gone is left on the row.
Seen(l) ==
    LET s == l.s
        p == IF Break = "PlaceAfter" THEN posts ELSE l.p
    IN row' = IF s.m = "none"
              THEN IF Break = "KeepGone" THEN row ELSE None
              ELSE IF \/ ~Same(row.m, s.m) \/ ~SameCount(row.c, s.c) \/ row.mark = "sent"
                      \/ Break \notin {"NoSign", "NoSignSeen"} /\ Past(row, p[s.m])
                      \/ l.o # row.o
              THEN [None EXCEPT !.m = s.m, !.c = s.c, !.at = s.n, !.place = p[s.m],
                                 !.asked = Asked(l, s.m), !.o = l.o, !.met = l.nth = 2 /\ Meets(l)]
              ELSE row

\* The first read met a call that counts against its card: nothing of it is kept, and the calls and
\* the pane are read once more. The calls read last here and first there are one step: one posted
\* between the two is as one posted before both. Under FirstPane the first read's pane is kept.
Twice(l) ==
    /\ look' = {[p |-> posts, r |-> ran, o |-> Break = "EveryCall" /\ other, nth |-> l.nth + 1,
                 s |-> IF Break = "FirstPane" THEN l.s ELSE NoMenu, seen |-> Break = "FirstPane"]}
    /\ UNCHANGED row

Read ==
    /\ up
    /\ \/ \E l \in look : /\ l.seen
                          /\ IF Meets(l) /\ (l.nth = 1 \/ Break = "Loop") /\ Break # "NoRepeat"
                             THEN Twice(l)
                             ELSE Seen(l) /\ look' = {}
       \/ /\ ~Races /\ row.mark # "pressing"
          /\ Seen([p |-> posts, r |-> ran, o |-> FALSE, s |-> screen, nth |-> 1])
          /\ look' = {}
    /\ UNCHANGED <<screen, draws, up, restarts, call, task, results, claims, sent, late,
                   confirmed, wrongs, posts, wait, other, ran, again, strays, lies, pvars>>

\* An answer may be taken: the row's menu is unmarked.
Open == row # None /\ row.mark = "none"

\* F-681: an answer may be taken again: the row's press is unknown with only the keys that move
\* the marker gone, and the pane, read now, shows that menu with the marker on its first option.
\* Under RetryUnknown an Enter or Escape may have gone too.
Again ==
    /\ row # None /\ row.mark = "unknown" /\ row.try < MaxTries
    /\ row.keys = "marker" \/ Break = "RetryUnknown"
    /\ Stands(row) /\ screen.sel = First

\* A person reads the row's menu in the inbox and answers it by a label or `esc`. With Prompts'
\* steps (F-828) the answer is numbered and goes to Prompts' read first; a person answers again
\* only once the last answer was answered.
Answer(l) ==
    /\ Open \/ Again
    /\ IF Late
       THEN /\ ans = {} /\ asks < MaxAsks
            /\ asks' = asks + 1
            /\ ans' = {[n |-> asks + 1, m |-> row.m, label |-> l, st |-> "read", at |-> row.at]}
            /\ UNCHANGED <<call, aq, aopen, gones, lateClaims>>
       ELSE /\ call = {}
            /\ call' = {[m |-> row.m, label |-> l, n |-> 0, at |-> row.at]}
            /\ UNCHANGED pvars
    /\ UNCHANGED <<screen, draws, row, up, restarts, task, results, claims, sent, late,
                   confirmed, wrongs, mvars>>

\* Marked pressing, its press in a task, which carries the claim's key and the answer's number.
\* A read of the pane under way is dropped.
Mark(m, l, by, try, n) ==
    /\ row' = [row EXCEPT !.mark = "pressing", !.label = l, !.keys = "none", !.try = try]
    /\ task' = {[m |-> m, c |-> row.c, place |-> row.place, asked |-> row.asked, o |-> row.o,
                 met |-> row.met, label |-> l, by |-> by, step |-> "check", at |-> KeyOf(try), n |-> n]}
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
       ELSE IF Open /\ row.m = c.m /\ row.at = c.at /\ Key \notin claims
       THEN /\ Mark(c.m, c.label, "person", row.try, c.n) /\ claims' = claims \cup {Key}
            /\ UNCHANGED pvars
       ELSE IF Again /\ row.m = c.m /\ row.at = c.at
       THEN /\ Mark(c.m, c.label, "person", row.try + 1, c.n)
            /\ claims' = claims \cup {KeyOf(row.try + 1)}
            /\ UNCHANGED pvars
       ELSE UNCHANGED <<row, task, claims, look>> /\ Told(c.n)
    /\ UNCHANGED <<screen, draws, up, restarts, results, sent, late, confirmed, wrongs>>
    /\ UNCHANGED <<posts, wait, other, ran, again, strays, lies>>

\* Under Default, Sessions answers an unmarked menu itself, its first option.
Default ==
    /\ Break = "Default" /\ up /\ task = {} /\ row # None /\ row.mark = "none"
    /\ Mark(row.m, First, "sessions", row.try, 0)
    /\ UNCHANGED <<screen, draws, up, restarts, call, results, claims, sent, late, confirmed,
                   wrongs, posts, wait, other, ran, again, strays, lies, pvars>>

\* The task's first step: the pane must show the menu the answer names, or nothing goes
\* (refused; `sign` when an equal call was posted since the card's read). Escape ends it; for a
\* label the keys that move the marker go, and land or not (a key lost, a person's key between).
\* Under Unchecked the keys go whatever menu the pane shows.
Check(t) ==
    /\ up /\ t \in task /\ t.step = "check"
    /\ IF Stands(t) \/ (Break = "Unchecked" /\ screen.m # "none")
       THEN /\ late' = IF sent[screen.n] > 0 THEN late \cup {screen.n} ELSE late
            /\ wrongs' = IF screen.m # t.m THEN wrongs \cup {screen.n} ELSE wrongs
            /\ IF t.label = "esc"
               THEN Ends(t, "esc") /\ UNCHANGED results
               ELSE /\ screen' \in {screen, [screen EXCEPT !.sel = t.label]}
                    /\ task' = {[t EXCEPT !.step = "back"]}
                    /\ UNCHANGED <<sent, confirmed, results, strays, ran>>
            /\ UNCHANGED again
       ELSE /\ task' = {}
            /\ results' = Result(t, "none", IF Sign(t) THEN "sign" ELSE "none")
            /\ again' = IF screen.n = t.at[1] /\ again[screen.n] < 2
                        THEN [again EXCEPT ![screen.n] = @ + 1] ELSE again
            /\ UNCHANGED <<screen, sent, late, confirmed, wrongs, strays, ran>>
    /\ UNCHANGED <<draws, row, up, restarts, call, claims, posts, wait, other, look, lies, pvars>>

\* The read-back: Enter goes only once the pane shows that menu with the marker on the label
\* answered; else no Enter goes, and the press is unknown, only its marker's keys gone. Under
\* NoReadBack Enter goes on whatever the marker is on.
Back(t) ==
    /\ up /\ t \in task /\ t.step = "back"
    /\ IF (StandsBack(t) /\ screen.sel = t.label) \/ (Break = "NoReadBack" /\ screen.m # "none")
       THEN /\ wrongs' = IF screen.sel # t.label \/ screen.m # t.m THEN wrongs \cup {screen.n}
                         ELSE wrongs
            /\ Ends(t, screen.sel) /\ UNCHANGED results
       ELSE /\ task' = {}
            /\ results' = Result(t, "unknown", "marker")
            /\ UNCHANGED <<screen, sent, confirmed, wrongs, strays, ran>>
    /\ UNCHANGED <<draws, row, up, restarts, call, claims, late, posts, wait, other, look, again,
                   lies, pvars>>

\* After the Enter or Escape: the pane is read, and then the calls posted. A pane that no longer
\* shows that very menu says that it was answered (sent), also when an equal menu stands there:
\* its call was posted before it was drawn. The same menu still there is unknown, and so is a pane
\* that no read could tell. Under NoSignLeft an equal menu counts as the same.
Left(t) ==
    /\ up /\ t \in task /\ t.step = "left"
    /\ task' = {}
    /\ \/ LET there == /\ Shows(t.m) /\ SameCount(screen.c, t.c)
                       /\ ~Sign(t) \/ Break = "NoSignLeft"
              mark == IF there THEN "unknown" ELSE "sent"
          IN /\ results' = Result(t, mark, "end")
             /\ lies' = IF there # (screen.n = t.at[1]) THEN lies \cup {t.at[1]} ELSE lies
       \/ results' = Result(t, "unknown", "end") /\ UNCHANGED lies
    /\ UNCHANGED <<screen, draws, row, up, restarts, call, claims, sent, late, confirmed, wrongs,
                   posts, wait, other, ran, look, again, strays, pvars>>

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

\* A restart: the call under way, the task and its answer are lost (the task ends with
\* Sessions); the row stays, and so does its claim, closed as interrupted.
Restart ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1
    /\ call' = {} /\ task' = {} /\ results' = {} /\ look' = {}
    /\ UNCHANGED <<screen, draws, row, claims, sent, late, confirmed, wrongs, pvars>>
    /\ UNCHANGED <<posts, wait, other, ran, again, strays, lies>>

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
                     /\ call' = call \cup {[m |-> a.m, label |-> a.label, n |-> a.n, at |-> a.at]
                                             : a \in ans}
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

Next ==
    \/ \E m \in Menus, k \in Batches : Post(m, k)
    \/ \E l \in Ls : ViewerMove(l)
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
    /\ ran \in [Menus -> SUBSET Draws]
    /\ Batches \subseteq Draws /\ posts \in [Menus -> 0..MaxDraws] /\ Cardinality(look) <= 1
    /\ draws + Len(wait) <= MaxDraws
    /\ up \in BOOLEAN /\ restarts \in 0..MaxRestarts
    /\ Cardinality(call) <= Max1(MaxAsks) /\ Cardinality(task) <= 1 /\ Cardinality(results) <= 1
    /\ claims \subseteq Draws \X Tries \X (0..MaxDraws)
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
\* that came after it (NoSign, NoSignBack, NoCount, PlaceAfter, OneId, RanAfter).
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

\* F-828: a press goes only for the person's latest answer, never for one its caller was
\* answered about and the person has moved on from (NoPressDeadline).
PressOnlyLatest == \A t \in task : t.by = "person" /\ Late => t.n = asks

\* Acts writes no answer's claim past its caller's deadline (NoClaimDeadline).
NoLateClaim == lateClaims = {}

\* No answer's row stays claimed for good, even when its claim's answer and the read of it were
\* both lost (NoSweep).
ClaimEnds == \A n \in Asks : (n \in aopen) ~> (n \notin aopen)

=============================================================================
