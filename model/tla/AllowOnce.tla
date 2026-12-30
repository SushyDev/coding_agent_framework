------------------------------ MODULE AllowOnce ------------------------------
(***************************************************************************)
(* An allow once that actually runs the call (F-691), with no second      *)
(* question (F-994).                                                       *)
(*                                                                         *)
(* The classifier's denial is held as a `PermissionDenied` hook, which     *)
(* Claude Code waits on inside the tool call. Its only answer is `retry`,  *)
(* one line that says the agent may retry; the denial stands (F-490's      *)
(* research). Agents are told not to retry a denial, so on its own an     *)
(* allow once's grant expired unspent. So the operator's allow once also  *)
(* sends the agent a message through `Mailbox` that names the call and    *)
(* says to repeat it now. The agent may be mid-turn and read it late, so  *)
(* the grant's window starts when the message is delivered (`Arm`), not   *)
(* at the press.                                                          *)
(*                                                                         *)
(* One call's input, `Allowed`, was allowed once at time 0. `Intake`      *)
(* keeps its grant until its deadline. Until delivery the deadline is a   *)
(* backstop, `DeliveryBound + Window`. `Refusals` arms the grant on the   *)
(* `mailbox` cue that shows the message delivered: the deadline becomes   *)
(* that time plus `Window`. It ends the grant (`Close`) once it was       *)
(* spent and its `allow` ended, once its deadline passed, once the message *)
(* is given up, or at `DeliveryBound` with the message still not           *)
(* delivered. The end is the card's state: `ran`, `expired_unused` or      *)
(* `unknown`.                                                              *)
(*                                                                         *)
(* No message says "repeat it now" once its grant has ended (F-1060). A    *)
(* message waits in `Mailbox` (`queued`), and a transport hands it on      *)
(* (`going`): it goes in, or it is due again (`PutBack`). `Refusals` takes a*)
(* waiting message back (`TakeBack`) before it ends the grant (`Close`), so*)
(* a restart between the two leaves a grant with no message, never a message*)
(* with no grant. A message that is going can't be taken back. Its grant   *)
(* then lives on, one `Window` at a time (`Tick`), until the message went in*)
(* or is due again. A grant that is spent needs its message no more, so it *)
(* is taken back too, and one that is going holds its end: it may be due   *)
(* again, and only an open grant takes it back. One that goes in after the *)
(* spend can't be stopped. Its text says to repeat the call only if it has *)
(* not run since, and a repeat runs nothing on the grant (`SpentIsOver`).  *)
(*                                                                         *)
(* A call runs on the grant in two steps. Its `PreToolUse` finds the      *)
(* grant free and is answered `ask`, which binds the grant to that call   *)
(* (`Make`). Claude Code then draws a menu, which posts a                  *)
(* `PermissionRequest` (`Request`). `Intake` answers it `allow` and        *)
(* spends the grant in one step, so nobody sees the menu. A request need   *)
(* not name its call: 2.1.322 posts none with a `tool_use_id` (F-994's    *)
(* recording). So:                                                         *)
(*   - one with an id spends the grant only when it is the asked call's;  *)
(*   - one with no id spends it when its input is the asked call's.       *)
(* Any call may have a menu, asked by us or not, even one made before the *)
(* press, and any request may be posted twice. Two calls of one input may *)
(* be up at once: a request with no id of either takes the grant, and the *)
(* other call asks the person. What runs is the input the person allowed, *)
(* once.                                                                  *)
(*                                                                         *)
(* The app's rules answer each `PreToolUse` first (F-1001), and what they  *)
(* say of the call's input decides whether the grant may be bound:         *)
(*   - "plain" (pass, allow or ask) and "note", the same with a text for   *)
(*     the agent, leave the input: the grant is bound;                     *)
(*   - "wrap", the framework's own line around a heavy command, runs the   *)
(*     same command once it has its lease: the grant is bound, and from    *)
(*     then on it is looked for by the wrapped input, which the request    *)
(*     carries. That line names its call, so no two calls share one;       *)
(*   - "none", no answer by the hold's deadline or a crash of the rules, is  *)
(*     a pass, as it is with no grant: the grant is bound;                 *)
(*   - "correct", an input of the app's own, is not what the person        *)
(*     allowed: the grant stays free.                                      *)
(* A deny makes no request and leaves the grant, so it is left out.        *)
(*                                                                         *)
(* The call may be a subagent's (F-995). Then two agents get a word: the  *)
(* `retry` goes to the subagent, which waits in its call, and the message *)
(* to the session's main agent, which is asked to pass it on. So the      *)
(* subagent may repeat its call on the `retry`, on the relay, or on both, *)
(* and the main agent may make the call itself. The key holds the caller, *)
(* so the main agent's own call is one of another input here. A repeat on *)
(* the relay is one more call after the delivery. Once the grant is spent *)
(* it is not asked: the classifier checks it, as it did the first.        *)
(*                                                                         *)
(* An answer may not arrive (F-1006). The `ask` of a call waits until the  *)
(* plug writes it, and its grant is bound meanwhile. It ends in one of:    *)
(*   - `DeadlineDrops`: the store was busy, and the hold's deadline dropped *)
(*     the owed `ask` (`owed_end/3`);                                      *)
(*   - `ClosedFirst`: the request ended before the plug wrote the `ask`    *)
(*     (`settle/4` of an owed one, `decided_now/4` for a request that has  *)
(*     ended, or the plug's own word, `Intake.unsent/3`);                  *)
(*   - `AskOut`: the plug wrote it. It may then end `AskUnsure`: the plug   *)
(*     ended before it said so (`settle/4` of one that is deciding).       *)
(* The first two are known: nobody read the `ask`. The grant is free again, *)
(* by the input the person allowed and within the time it had. An `ask`    *)
(* that may have been read keeps the grant: its menu may be up. A client  *)
(* that closed its connection unseen is such a one: the plug's write goes  *)
(* well, and the row says answered.                                        *)
(* The `allow` of a request ends too: marked by the plug, or unsure        *)
(* (`AllowEnds`). The call may have run, so the grant stays spent,         *)
(* whichever it was.                                                       *)
(*                                                                         *)
(* What the card may say (F-1020). `ran` needs the plug's mark of the      *)
(* `allow`, so `Refusals` waits for the `allow`'s end. An `ask` or `allow` *)
(* that is not marked when the grant ends makes it `unknown`. So does a    *)
(* grant that `Intake` no longer has. The wait ends by what is there:      *)
(*   - the `allow`'s end, which `Intake` cues;                             *)
(*   - the grant's deadline, when the plug's process lives on and says      *)
(*     nothing;                                                            *)
(*   - `IntakeRestarts`: its start's cue, or the same deadline.            *)
(* `unknown` alone gives the person a notice, one per grant. It is stored  *)
(* under the grant's key before the end is written (`Write`), so a restart *)
(* of `Refusals` between the two neither loses nor repeats it. That        *)
(* restart (`RefusalsRestarts`) forgets the grants it watches. Its start   *)
(* reads from `Acts` which have no end yet, and watches each to the        *)
(* deadline that `Intake` gives. It no longer knows the message, so it arms *)
(* none: such a grant lives to its backstop. `Intake` keeps the word of a  *)
(* grant it ended (`kept`), so a restart before the end is written reads   *)
(* the same word again.                                                    *)
(* A cut that nobody saw is marked as written (`heard` is "cut"). The card *)
(* says `ran` then, though the call did not run: this is the limit.        *)
(*                                                                         *)
(* The press itself may be cut (F-1020's new-3). `Refusals` claims an act, *)
(* sends `Intake` the answer with the act's id (`Send`), and settles the   *)
(* act (`Answered`). It may restart between any two, or hear nothing in    *)
(* time (`AnswerUnknown`). The answer may then still be under way, and be  *)
(* handled at any later time. So `Refusals` asks `Intake` what became of   *)
(* the act (`Look`). `Intake` answers from the hold:                       *)
(*   - it was answered by this act: the grant is watched like any other.   *)
(*     `Refusals` sends no message for it again;                           *)
(*   - it is still held: `Intake` refuses that act's answer from now on    *)
(*     (`void`), in the same step. No order of the two messages is needed: *)
(*     the answer came first and the hold says so, or it comes later and   *)
(*     is refused. `Refusals` frees the key, and the person may press again *)
(*     (`PressAgain`), which is an act with a higher id;                   *)
(*   - it is over with no answer: nothing was given, and there is no end   *)
(*     to write (`ungiven`).                                               *)
(* The `:end` may get no answer either (`Unheard`). `Refusals` then keeps  *)
(* the grant and asks once more, and reads the word that `Intake` kept.    *)
(* Only a second silence makes it `unknown`.                               *)
(* A grant that ended `expired_unused` may be given once more (F-1078):    *)
(* `Again` claims a new act, and `Intake` gives a new grant for the same    *)
(* hold. The clock starts again with it. Its press may be cut too. The hold *)
(* can't say then whether this act gave the grant, so `Look` only makes     *)
(* `Intake` refuse the act from now on, and watches what is there: the new  *)
(* grant, or the word of the last one. It never asks for the grant again: an*)
(* `Intake` that restarted would give one whose call has run.               *)
(* A grant ends with its session (`SessionEnds`): no call of a new one can  *)
(* use it. A move to another account keeps the session, and so the grant    *)
(* (`Moves`). A `Mailbox` that says nothing any more (`Mute`) moves no      *)
(* deadline on: the grant ends at the one it has.                           *)
(* Rules: a grant runs at most one call, only one of the allowed input,   *)
(* only after a call was asked, and nothing past its window; a call made  *)
(* once the grant was spent runs nothing on it, relayed or not; no input  *)
(* that the app corrected runs on it; a request                           *)
(* with an id takes no other call's grant; a matching call made within    *)
(* `Window` of the delivery is asked; the asked call's request in the     *)
(* window is allowed, so the person gets no second question; the card     *)
(* says `ran` only of a marked `allow`, `expired_unused` only when no call *)
(* ran and no `ask` is in doubt, and `unknown` never of an `allow` that    *)
(* was marked in time, unless `Intake` restarted; `unknown` gives one      *)
(* notice and no other end gives any; a key is freed, and a card says that *)
(* nothing was given, only when no grant was or will be; a press after it  *)
(* counts; the card says the word that `Intake` kept; no message is handed *)
(* on once its grant has ended; and the card always ends.                  *)
(*                                                                         *)
(* Models the grant of CodingAgentFramework.Intake (`answer/4`'s           *)
(* `:retry_once`, `grant/3`, a request's spend), the framework's wrap as   *)
(* CodingAgentFramework.Runs tells it (`wraps?/3`), a request with no id as *)
(* CodingAgentFramework.Intake.Event reads it (`unnamed/1`), its wait in   *)
(* CodingAgentFramework.Refusals (`decide_held/6`'s `:allow_once`), and    *)
(* the `grant` of a closed `denied` prompt in                              *)
(* CodingAgentFramework.Prompts. `BlockedCall.tla` models the claim and    *)
(* the hold in full.                                                       *)
(*                                                                         *)
(* Left abstract: the message's text, how `Mailbox` delivers it           *)
(* (`Delivery.tla`), and a notice or an end that its store did not take.   *)
(* A hand-on whose outcome stays unknown is one that went in, since nothing*)
(* of it comes later. A hand-on ends within one `Window` of `DeliveryBound`*)
(* here; in the code its transport ends it. `Mailbox` always says whether it*)
(* took the message back; in the code no answer counts as going. The word  *)
(* beside `expired_unused` that says the message never went in is left out:*)
(* it is read from the message as it was taken back, and so are the words of*)
(* a session's end and of a silent Mailbox. So is a message of a grant that *)
(* ended with Mailbox silent: it may go in later, and only its text guards. *)
(* No time passes while a press is cut. The second ask for the end comes   *)
(* at once here. In the code it comes on a cue, or shortly before          *)
(* `Intake`'s own timer, after which it keeps no word.                     *)
(* An input stands for the whole key: account, session, subagent,          *)
(* tool and input. A request that spends no grant is left out: one with   *)
(* an id is a permission card (`Hold.tla`), and one with none is a        *)
(* problem row that nobody holds. Time moves in whole steps of `Tick`;    *)
(* `Refusals` acts on a cue or a timer before time moves on.              *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_AllowOnce_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Inputs,         \* the inputs the agent may call with
    Allowed,        \* the input of the call the operator allowed once
    Window,         \* steps a delivered grant may be spent in
    DeliveryBound,  \* steps the message may take to be delivered
    MaxRepeats,     \* how many calls the agent makes with the allowed input, at most
    MaxPosts,       \* how many times one call's request is posted, at most
    Restarts,       \* which of "intake" and "refusals" may restart, once each
    Cuts,           \* "press": the model starts at the claim, and the answer may not be heard;
                    \* "end": the end may not be heard, twice at most;
                    \* "again": a grant that ended unused is given once more;
                    \* "session": the session may move, and end; "mailbox": Mailbox may go silent
    Break           \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "AnyCall",     \* a grant is bound to, and runs, a call of another input
    "SpendTwice",  \* a spend leaves the grant as it was
    "NoExpiry",    \* a grant runs a call past its deadline
    "ArmAtPress",  \* the window starts at the press, not at delivery
    "NoClose",     \* nothing ends an unspent grant
    "DropNoId",    \* a request with no id spends nothing, as before F-994
    "Unasked",     \* a request spends a grant that no call was asked under
    "AskSpent",    \* a call made once the grant was spent is asked again
    "OtherId",     \* a request with an id spends another call's grant
    "NoteDrops",   \* an answer with a note binds no grant, as before F-1001
    "SilenceDrops", \* a call with no answer of the rules binds no grant, as before F-1001
    "CorrectSpends", \* a call whose input the app corrected is asked under the grant
    "KeepInput",   \* a wrapped call's grant is still looked for by the input it was denied with
    "DeadlineKeeps", \* an ask dropped at its deadline keeps its grant, as before F-1006
    "ClosedKeeps", \* an ask whose request closed before it was written keeps it, as before F-1006
    "UnsureAskFrees", \* an ask that may have been read frees its grant
    "UnsureAllowFrees", \* an allow that may have been read frees its grant
    "FreeSpent",   \* a dropped ask frees a grant that another call's request spent meanwhile
    "FreeKeepsWrap", \* a freed grant is still looked for by the wrapped input
    "FreeRearms",  \* a freed grant's time begins again
    "SpentRan",    \* an allow that ended unsure ends as `ran`, as before F-1020
    "AskExpires",  \* an ask that ended unsure ends as `expired_unused`, as before F-1020
    "EndsAtSpend", \* Refusals does not wait for the allow's end
    "WaitsOn",     \* Refusals waits for the allow's end past the deadline
    "EndForgets",  \* Intake keeps no word of a grant it ended
    "LostRan",     \* a spent grant that Intake lost ends as `ran`
    "RestartForgets", \* Refusals watches no grant after its restart, as before F-1020
    "NoticeUnkeyed", \* the notice is stored again after a restart
    "NoticeLast",  \* the notice is stored after the end is written
    "ExpiredTold", \* the end `expired_unused` gives a notice too
    "CutForgotten", \* nobody asks what became of a cut press, as before F-1020's new-3
    "FreesGiven",  \* the key of a cut press is freed though its grant was given
    "FreesUnderWay", \* the key is freed, and Intake still takes the answer under way
    "VoidsAll",    \* Intake refuses the next press too
    "CutIsUnknown", \* a cut press whose grant was given ends `unknown` at once
    "TellsUngiven", \* a cut press that gave nothing gives a notice
    "EndGivesUp",  \* an end that was not heard is `unknown` at once
    "NoTakeBack",  \* a grant ends with its message still waiting, as before F-1060
    "SpentKeeps",  \* a spent grant ends with its message still waiting
    "EndsGoing",   \* a grant ends while its message is going in
    "AgainAny",    \* a grant is given again whatever its end was
    "AgainReasks", \* a cut press of a second grant is asked again
    "AgainUnderWay", \* a cut press of a second grant is watched, and Intake still takes it
    "SessionKeeps", \* a grant outlives its session, as before F-1078
    "MoveLoses",   \* a grant's key names the account, as before F-1078
    "MuteWaits"    \* a grant waits for a Mailbox that says nothing, as before F-1078
}

ASSUME Break \in Breaks
ASSUME Allowed \in Inputs
ASSUME Window \in Nat \ {0} /\ DeliveryBound \in Nat \ {0}
ASSUME MaxRepeats \in Nat \ {0} /\ MaxPosts \in Nat \ {0}
ASSUME Restarts \subseteq {"intake", "refusals"}
ASSUME Cuts \subseteq {"press", "end", "again", "session", "mailbox"}

None == -1
\* A message still going at the delivery bound may arrive one window later.
LastHandOn == DeliveryBound + Window
MaxTime == LastHandOn + Window

\* A call: its input and its number, which stand for its `tool_use_id`.
Calls == Inputs \X (1..MaxRepeats)
NoCall == <<"none", 0>>

\* How many times the person may press.
Presses == 2

\* What the app's rules, and the framework after them, answer a `PreToolUse`.
Answers == {"plain", "note", "none", "wrap", "correct"}

\* The input a call's request carries: the call's own, the framework's line
\* around it, or the app's.
Carried(answer) == IF answer \in {"plain", "note", "none"} THEN "own" ELSE answer

VARIABLES
    now,         \* the clock
    msg,         \* the message: "none", "queued", "going", "delivered", "given_up",
                 \* or "taken", taken back
    deliveredAt, \* when it was delivered, or None
    grant,       \* Intake's grant: "none" before it is given, "free", "asked", "spent", "dropped"
    bound,       \* the call the grant was asked for, or NoCall
    armed,       \* Refusals armed the grant at delivery
    deadline,    \* the grant's deadline: no call runs at or past it
    made,        \* input -> how many calls the agent made with it
    carries,     \* call -> the input its request carries: "own", "wrap" or "correct"
    posts,       \* call -> how many times its request was posted
    ask,         \* the bound call's ask: "none", "waits", "out", "marked", "unsure"; or, in
                 \* two breaks, "dropped"
    allow,       \* the call whose allow is on its way, or NoCall
    heard,       \* the allow's end: "none", "read", "unsure", or "cut", marked but not read
    runs,        \* input -> how many calls ran on the grant
    spends,      \* each spend: its call, whether the post had an id, and the grant before
    ranAt,       \* when the grant last allowed a request, or None
    ranBy,       \* the deadline in force then, or None
    missed,      \* a matching call made in the delivered window was not asked
    again,       \* the asked call's request, in the window, was not allowed
    late,        \* the calls made once the grant was spent: a relay's second repeat
    restarted,   \* who restarted while the card was open
    found,       \* the end Refusals read and has not written, or "none"; "tell" in a break
    kept,        \* the word Intake keeps of the grant it ended, or "none"
    told,        \* how many notices are stored
    card,        \* the closed card's grant: "open", "ran", "expired_unused", "unknown"; or
                 \* "ungiven", with no end written
    unheard,     \* how many times Refusals heard no answer to the end
    press,       \* the press: "claimed", "asked", "look" once cut, "watch", or "freed"
    act,         \* the id of the press's act
    way,         \* the acts whose answer is under way to Intake
    void,        \* Intake refuses the answer of each act up to this id
    hold,        \* the denial's hold: "held", "given", or "over" with no grant
    nth,         \* which grant of the hold this is: 1, or 2 once given again
    gone,        \* when the session ended, or None
    moved,       \* the session moved to another account
    mute         \* Mailbox answers nothing any more

callVars == <<bound, made, carries, posts, ask, allow, heard, runs, spends, ranAt, ranBy,
              missed, again, late>>

lifeVars == <<nth, gone, moved, mute>>

pressVars == <<press, act, way, void, hold, lifeVars>>

endVars == <<restarted, found, kept, told, card, unheard, pressVars>>

vars == <<now, msg, deliveredAt, grant, armed, deadline, endVars, callVars>>

\* The press at time 0: the hold answered `retry`, the grant stored, and the
\* message queued. Until delivery the deadline is the backstop. An identical
\* call may have been made before the press, its menu still up. With "press" in
\* `Cuts` only the act is claimed yet.
Init ==
    /\ now = 0
    /\ msg = IF "press" \in Cuts THEN "none" ELSE "queued"
    /\ deliveredAt = None
    /\ grant = IF "press" \in Cuts THEN "none" ELSE "free"
    /\ bound = NoCall
    /\ armed = FALSE
    /\ deadline = IF Break = "ArmAtPress" THEN Window ELSE DeliveryBound + Window
    /\ made \in {[x \in Inputs |-> IF x = Allowed THEN n ELSE 0] : n \in {0, 1}}
    /\ carries = [c \in Calls |-> "own"]
    /\ posts = [c \in Calls |-> 0]
    /\ ask = "none"
    /\ allow = NoCall
    /\ heard = "none"
    /\ runs = [x \in Inputs |-> 0]
    /\ spends = {}
    /\ ranAt = None
    /\ ranBy = None
    /\ missed = FALSE
    /\ again = FALSE
    /\ late = {}
    /\ restarted = {}
    /\ found = "none"
    /\ kept = "none"
    /\ told = 0
    /\ card = "open"
    /\ unheard = 0
    /\ press = IF "press" \in Cuts THEN "claimed" ELSE "watch"
    /\ act = 1
    /\ way = {}
    /\ void = 0
    /\ hold = IF "press" \in Cuts THEN "held" ELSE "given"
    /\ nth = 1
    /\ gone = None
    /\ moved = FALSE
    /\ mute = FALSE

pressOnly == <<now, deliveredAt, armed, deadline, restarted, kept, unheard, callVars, lifeVars>>

\* Refusals sends Intake the answer, with the act's id.
Send ==
    /\ press = "claimed"
    /\ press' = "asked"
    /\ way' = way \cup {act}
    /\ UNCHANGED <<pressOnly, msg, grant, found, told, card, act, void, hold>>

\* Intake handles the answer of act `a`, perhaps long after it was sent.
IntakeAnswers(a) ==
    /\ a \in way
    /\ way' = way \ {a}
    /\ IF hold = "held" /\ a > void
         THEN hold' = "given" /\ grant' = "free"
         ELSE UNCHANGED <<hold, grant>>
    /\ nth = 1
    /\ UNCHANGED <<pressOnly, msg, found, told, card, press, act, void>>

\* The operator allows the call once more: its grant ended unused, in a session that lives.
\* Nothing of the calls made is forgotten. The clock starts again.
Again ==
    /\ "again" \in Cuts /\ nth = 1 /\ act < Presses
    /\ card = "expired_unused" \/ (Break = "AgainAny" /\ card \in {"ran", "unknown"})
    /\ gone = None
    /\ nth' = 2 /\ act' = act + 1 /\ press' = "claimed" /\ card' = "open"
    /\ now' = 0 /\ msg' = "none" /\ deliveredAt' = None /\ armed' = FALSE
    /\ unheard' = 0 /\ restarted' = {} /\ deadline' = DeliveryBound + Window
    /\ UNCHANGED <<grant, found, kept, told, way, void, hold, gone, moved, mute, callVars>>

\* Intake gives the second grant, unless it refuses the act or has a grant of the hold.
IntakeGivesAgain(a) ==
    /\ nth = 2 /\ a \in way
    /\ way' = way \ {a}
    /\ IF a > void /\ grant = "dropped"
         THEN /\ grant' = "free" /\ bound' = NoCall /\ ask' = "none"
              /\ kept' = "none"
         ELSE UNCHANGED <<grant, bound, ask, kept>>
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, restarted, found, told, card, unheard, press, act,
                   void, hold, lifeVars, made, carries, posts, allow, heard, runs, spends, ranAt,
                   ranBy, missed, again, late>>

\* The key is free. The card ends with its hold.
Frees ==
    /\ press' = "freed"
    /\ card' = IF hold = "held" THEN "open" ELSE "ungiven"

\* Refusals hears Intake's answer: it sends the message and watches the grant, or
\* the hold was over.
Answered ==
    /\ press = "asked" /\ act \notin way
    /\ nth = 2 => grant # "dropped"
    /\ IF hold = "given"
         THEN press' = "watch" /\ msg' = "queued" /\ UNCHANGED card
         ELSE Frees /\ UNCHANGED msg
    /\ UNCHANGED <<pressOnly, grant, found, told, act, way, void, hold>>

\* Refusals hears nothing in time: the answer is under way still, or was handled.
\* Or Intake's store was busy (`busy`), and the answer did nothing.
AnswerUnknown(busy) ==
    /\ press = "asked"
    /\ press' = "look"
    /\ busy => act \in way
    /\ way' = IF busy THEN way \ {act} ELSE way
    /\ UNCHANGED <<pressOnly, msg, grant, found, told, card, act, void, hold>>

\* Refusals asks Intake what became of the cut act, and Intake answers from the
\* hold and refuses the act from now on, in one step.
Look ==
    /\ press = "look"
    /\ Break # "CutForgotten"
    /\ IF hold = "given" /\ Break # "FreesGiven"
         THEN /\ press' = IF nth = 2 /\ Break = "AgainReasks" THEN "claimed" ELSE "watch"
              /\ IF Break = "CutIsUnknown" THEN found' = "unknown" /\ told' = 1
                                           ELSE UNCHANGED <<found, told>>
              /\ void' = IF Break \in {"AgainReasks", "AgainUnderWay"} THEN void ELSE act
              /\ UNCHANGED card
         ELSE /\ Frees
              /\ void' = CASE Break = "FreesUnderWay" -> void
                           [] Break = "VoidsAll" -> act + 1
                           [] OTHER -> act
              /\ told' = IF Break = "TellsUngiven" THEN 1 ELSE told
              /\ UNCHANGED found
    /\ UNCHANGED <<pressOnly, msg, grant, act, way, hold>>

\* The person presses again on the card that is still open.
PressAgain ==
    /\ press = "freed" /\ hold = "held"
    /\ act < Presses
    /\ act' = act + 1
    /\ press' = "claimed"
    /\ UNCHANGED <<pressOnly, msg, grant, found, told, card, way, void, hold>>

\* The hold's deadline passes, or its request ends.
HoldEnds ==
    /\ hold = "held"
    /\ hold' = "over"
    /\ card' = IF press = "freed" THEN "ungiven" ELSE card
    /\ UNCHANGED <<pressOnly, msg, grant, found, told, press, act, way, void>>

\* A transport takes the message. Not fair: it may never come.
HandOn ==
    /\ msg = "queued"
    /\ msg' = "going"
    /\ UNCHANGED <<now, deliveredAt, grant, armed, deadline, endVars, callVars>>

\* Nothing of it went in: it is due again.
PutBack ==
    /\ msg = "going"
    /\ msg' = "queued"
    /\ UNCHANGED <<now, deliveredAt, grant, armed, deadline, endVars, callVars>>

\* Mailbox settles the message delivered: the agent read it, perhaps
\* mid-turn and late.
Deliver ==
    /\ msg = "going"
    /\ msg' = "delivered"
    /\ deliveredAt' = now
    /\ UNCHANGED <<now, grant, armed, deadline, endVars, callVars>>

\* Mailbox gives the message up (the agent ended, or its bound passed).
GiveUp ==
    /\ msg = "queued"
    /\ msg' = "given_up"
    /\ UNCHANGED <<now, deliveredAt, grant, armed, deadline, endVars, callVars>>

\* The session ends, or the agent gets another one.
SessionEnds ==
    /\ "session" \in Cuts /\ gone = None /\ card = "open"
    /\ gone' = now
    /\ UNCHANGED <<now, msg, deliveredAt, grant, armed, deadline, restarted, found, kept, told, card,
                   unheard, press, act, way, void, hold, nth, moved, mute, callVars>>

\* The session goes on, on another account.
Moves ==
    /\ "session" \in Cuts /\ ~moved /\ gone = None /\ card = "open"
    /\ moved' = TRUE
    /\ UNCHANGED <<now, msg, deliveredAt, grant, armed, deadline, restarted, found, kept, told, card,
                   unheard, press, act, way, void, hold, nth, gone, mute, callVars>>

\* From here on Mailbox answers nothing. A transport may still have the message.
Mute ==
    /\ "mailbox" \in Cuts /\ ~mute /\ card = "open"
    /\ mute' = TRUE
    /\ UNCHANGED <<now, msg, deliveredAt, grant, armed, deadline, restarted, found, kept, told, card,
                   unheard, press, act, way, void, hold, nth, gone, moved, callVars>>

\* Refusals was restarted: it knows the grant and its deadline, not the message.
Blind == "refusals" \in restarted

\* Refusals reads the mailbox cue and arms the grant: its window starts now.
\* Intake leaves a spent grant as it is.
Arm ==
    /\ msg = "delivered"
    /\ ~armed
    /\ card = "open"
    /\ grant \in {"free", "asked"}
    /\ press = "watch"
    /\ ~Blind /\ ~mute
    /\ armed' = TRUE
    /\ deadline' = IF Break = "ArmAtPress" THEN deadline ELSE now + Window
    /\ UNCHANGED <<now, msg, deliveredAt, grant, endVars, callVars>>

Matches(x) == x = Allowed \/ Break = "AnyCall"
InTime == now < deadline \/ Break = "NoExpiry"

\* Whether an answer of the rules lets the grant be bound.
Takes(answer) ==
    \/ answer \in {"plain", "wrap"}
    \/ answer = "note" /\ Break # "NoteDrops"
    \/ answer = "none" /\ Break # "SilenceDrops"
    \/ answer = "correct" /\ Break = "CorrectSpends"

\* A call's `PreToolUse` carries the input the agent wrote. A grant freed from
\* a wrapped call is looked for by that input again.
Found == /\ ~ /\ Break = "FreeKeepsWrap"
              /\ bound # NoCall
              /\ carries[bound] = "wrap"
         /\ ~(Break = "MoveLoses" /\ moved)

\* The grant is free, or should be: the ask it was bound to never went out.
Owed == grant = "free" \/ (grant = "asked" /\ ask = "dropped")

\* A call of another input takes no grant, so one of each stands for all.
Most(x) == IF x = Allowed THEN MaxRepeats ELSE 1

\* The agent makes a call with input `x`, and the rules answer it. Its
\* `PreToolUse` is answered `ask` and the grant bound to it when the input
\* matches, the answer leaves the grant a call to run, the grant is free and
\* its deadline has not come; else the classifier checks the call. Once Intake has
\* no grant, a call changes nothing that a rule reads, so none is made.
Make(x, answer) ==
    /\ grant \notin {"none", "dropped"} /\ gone = None
    /\ made[x] < Most(x)
    /\ made' = [made EXCEPT ![x] = @ + 1]
    /\ carries' = [carries EXCEPT ![<<x, made[x] + 1>>] = Carried(answer)]
    /\ late' = IF grant = "spent" THEN late \cup {<<x, made[x] + 1>>} ELSE late
    /\ IF /\ grant = "free" \/ (Break = "AskSpent" /\ grant = "spent")
          /\ Matches(x)
          /\ Takes(answer)
          /\ Found
          /\ InTime
         THEN /\ grant' = "asked"
              /\ bound' = <<x, made[x] + 1>>
              /\ ask' = "waits"
              /\ UNCHANGED missed
         ELSE /\ missed' = (missed \/ (x = Allowed /\ Owed
                                       /\ answer # "correct"
                                       /\ deliveredAt # None
                                       /\ now < deliveredAt + Window
                                       /\ (Blind \/ mute => now < deadline)))
              /\ UNCHANGED <<grant, bound, ask>>
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, endVars, posts, allow, heard, runs,
                   spends, ranAt, ranBy, again>>

askOnly == <<now, msg, deliveredAt, armed, endVars, made, carries, posts, allow, heard, runs,
             spends, ranAt, ranBy, missed, again, late>>

\* The bound call's grant is free again, unless another call's request spent it
\* meanwhile or `Refusals` ended it. Two breaks leave `bound` as it was.
Free ==
    IF grant = "asked" \/ (Break = "FreeSpent" /\ grant = "spent")
      THEN /\ grant' = "free"
           /\ bound' = IF Break \in {"FreeKeepsWrap", "UnsureAskFrees"} THEN bound ELSE NoCall
           /\ deadline' = IF Break = "FreeRearms" THEN now + Window ELSE deadline
      ELSE UNCHANGED <<grant, bound, deadline>>

Keep == UNCHANGED <<grant, bound, deadline>>

\* Nobody read the ask. With its grant free it is as if it was never made.
Unsent(keeps) ==
    IF keeps THEN ask' = "dropped" /\ Keep ELSE ask' = "none" /\ Free

\* The bound call's ask was owed to a busy store, and its hold's deadline
\* dropped it. The classifier judges the call.
DeadlineDrops ==
    /\ ask = "waits"
    /\ Unsent(Break = "DeadlineKeeps")
    /\ UNCHANGED askOnly

\* Its request ended before the plug wrote the ask.
ClosedFirst ==
    /\ ask = "waits"
    /\ Unsent(Break = "ClosedKeeps")
    /\ UNCHANGED askOnly

\* The plug writes the ask.
AskOut ==
    /\ ask = "waits"
    /\ ask' = "out"
    /\ Keep
    /\ UNCHANGED askOnly

\* The plug says that the ask is written. Only a grant that is still asked has a use
\* for the end of its ask.
AskMarked ==
    /\ ask = "out" /\ grant = "asked"
    /\ ask' = "marked"
    /\ Keep
    /\ UNCHANGED askOnly

\* The plug ended before it said that the ask is written. It may be read, so
\* the grant stays bound.
AskUnsure ==
    /\ ask = "out" /\ grant = "asked"
    /\ ask' = "unsure"
    /\ IF Break = "UnsureAskFrees" THEN Free ELSE Keep
    /\ UNCHANGED askOnly

\* Whether the request of call `c` carries the input the grant is looked for
\* by: the asked call's. A wrapped line names its call, so only that call has it.
SameInput(c) ==
    LET asked == IF bound = NoCall \/ Break = "KeepInput" THEN "own" ELSE carries[bound]
    IN  /\ Matches(c[1])
        /\ carries[c] = asked
        /\ asked # "own" => c = bound

\* Whether Intake allows the request of call `c`, posted with its id or not.
Allows(c, named) ==
    /\ grant = "asked" \/ (Break = "Unasked" /\ grant = "free")
    /\ InTime
    /\ SameInput(c)
    /\ IF named THEN c = bound \/ Break = "OtherId" ELSE Break # "DropNoId"

\* A menu of a call made posts its request, once or twice. The grant's allow
\* and its spend are one step of Intake. A request it does not allow changes
\* nothing here, so one that finds the grant spent or gone is left out. A call
\* whose ask waits has no menu yet.
Request(c, named) ==
    /\ grant \in {"free", "asked"}
    /\ c[2] <= made[c[1]]
    /\ ~(c = bound /\ ask = "waits")
    /\ posts[c] < MaxPosts
    /\ posts' = [posts EXCEPT ![c] = @ + 1]
    /\ IF Allows(c, named)
         THEN /\ grant' = IF Break = "SpendTwice" THEN grant ELSE "spent"
              /\ allow' = c
              /\ spends' = spends \cup {[call |-> c, named |-> named, grant |-> grant]}
              /\ ranAt' = now
              /\ ranBy' = deadline
              /\ UNCHANGED again
         ELSE /\ again' = (again \/ (/\ c = bound
                                    /\ \/ grant = "asked"
                                       \/ grant = "free" /\ ask \in {"out", "marked", "unsure"}
                                    /\ now < deadline))
              /\ UNCHANGED <<grant, allow, spends, ranAt, ranBy>>
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, endVars, bound, made, carries,
                   ask, heard, runs, missed, late>>

\* The allow on its way ends. "read": the plug marked it, and its call ran.
\* "cut": the plug marked it, and nobody read it. "unsure": no mark, and its call
\* ran or not; one that never went out is such a one. The grant stays spent.
AllowEnds(how, ran) ==
    /\ allow # NoCall
    /\ how = "unsure" \/ ran = (how = "read")
    /\ allow' = NoCall
    /\ heard' = how
    /\ runs' = IF ran THEN [runs EXCEPT ![allow[1]] = @ + 1] ELSE runs
    /\ grant' = IF Break = "UnsureAllowFrees" /\ how = "unsure" THEN "free" ELSE grant
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, endVars, bound, made, carries, posts,
                   ask, spends, ranAt, ranBy, missed, again, late>>

\* Refusals must end the grant now: on Intake's cue once it was spent and its
\* allow ended, once its session ended, or at its timer once the deadline passed, the
\* message was given up, or the delivery bound passed undelivered. A spent grant needs no
\* message.
Due ==
    \/ now >= deadline /\ (Break = "WaitsOn" => grant # "spent")
    \/ grant = "spent" /\ (allow = NoCall \/ Break = "EndsAtSpend")
    \/ gone # None /\ grant \in {"free", "asked"} /\ ~mute /\ Break # "SessionKeeps"
    \/ /\ grant \in {"free", "asked"} /\ ~Blind /\ ~mute
       /\ \/ msg \in {"given_up", "taken"}
          \/ msg = "queued" /\ now >= DeliveryBound

\* What Intake answers as Refusals ends the grant.
End ==
    CASE grant = "dropped" /\ kept # "none" -> kept
      [] grant = "dropped" /\ kept = "none" ->
           IF Break = "LostRan" /\ spends # {} THEN "ran" ELSE "unknown"
      [] grant = "spent" ->
           IF heard \in {"read", "cut"} \/ Break = "SpentRan" THEN "ran" ELSE "unknown"
      [] grant = "asked" ->
           IF ask = "marked" \/ Break = "AskExpires" THEN "expired_unused" ELSE "unknown"
      [] OTHER -> "expired_unused"

\* The ends that give a notice as Refusals reads them.
Tells == CASE Break = "NoticeLast" -> {}
           [] Break = "ExpiredTold" -> {"unknown", "expired_unused"}
           [] OTHER -> {"unknown"}

Stored == IF Break = "NoticeUnkeyed" THEN told + 1 ELSE 1

Watches ==
    /\ card = "open"
    /\ press = "watch"
    /\ found = "none"
    /\ Break # "NoClose" \/ grant = "spent"
    /\ ~(Break = "RestartForgets" /\ Blind)

\* Refusals takes the waiting message back, before it ends the grant or as soon as
\* the grant is spent. Mailbox knows it by the refusal's key, so a restart loses nothing.
TakeBack ==
    /\ Watches
    /\ Due \/ grant \in {"spent", "dropped"}
    /\ msg = "queued" /\ ~mute
    /\ Break # "NoTakeBack" /\ (Break = "SpentKeeps" => grant # "spent")
    /\ msg' = "taken"
    /\ UNCHANGED <<now, deliveredAt, grant, armed, deadline, endVars, callVars>>

\* The message lets the grant end: it does not wait, and is not going in. A Mailbox that says
\* nothing lets it end at its deadline.
Quiet ==
    IF mute THEN now >= deadline /\ Break # "MuteWaits"
    ELSE /\ msg = "queued" => Break = "NoTakeBack" \/ (Break = "SpentKeeps" /\ grant = "spent")
         /\ msg = "going" => Break = "EndsGoing"

\* Refusals ends the grant in Intake, and stores the notice of an unknown end. A
\* cue may show it at any time that Intake has the grant no more.
Close ==
    /\ Watches
    /\ Due \/ grant = "dropped"
    /\ Quiet
    /\ found' = End
    /\ grant' = "dropped"
    /\ kept' = IF Break = "EndForgets" \/ grant = "dropped" THEN kept ELSE End
    /\ told' = IF End \in Tells THEN Stored ELSE told
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, restarted, card, unheard, pressVars,
                   callVars>>

\* Refusals asks for the end and hears nothing. Intake handled it, or handles it
\* before the next ask, which comes after it. After the second silence Intake's own
\* timer has ended the grant, and its word is gone.
Unheard(handled) ==
    /\ "end" \in Cuts
    /\ unheard < 2
    /\ Watches
    /\ Due \/ grant = "dropped"
    /\ Quiet
    /\ unheard' = unheard + 1
    /\ IF unheard = 1
         THEN grant' = "dropped" /\ kept' = "none"
         ELSE /\ grant' = IF handled THEN "dropped" ELSE grant
              /\ kept' = IF handled /\ grant # "dropped" THEN End ELSE kept
    /\ IF unheard = 1 \/ Break = "EndGivesUp"
         THEN found' = "unknown" /\ told' = Stored
         ELSE UNCHANGED <<found, told>>
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, restarted, card, pressVars, callVars>>

\* Refusals writes the end, which the card shows.
Write ==
    /\ card = "open"
    /\ found # "none"
    /\ card' = found
    /\ found' = IF Break = "NoticeLast" /\ found = "unknown" THEN "tell" ELSE "none"
    /\ UNCHANGED <<now, msg, deliveredAt, grant, armed, deadline, restarted, kept, told, unheard,
                   pressVars, callVars>>

\* Only in the break: the notice after the end.
TellLast ==
    /\ found = "tell"
    /\ told' = Stored
    /\ found' = "none"
    /\ UNCHANGED <<now, msg, deliveredAt, grant, armed, deadline, restarted, kept, card, unheard,
                   pressVars, callVars>>

\* Intake restarts and has no grant any more. What its plugs were told goes on. An
\* answer under way to it is lost, and so is a hold that it had not answered.
IntakeRestarts ==
    /\ "intake" \in Restarts \ restarted
    /\ card = "open"
    /\ grant # "dropped" \/ kept # "none"
    /\ kept' = "none"
    /\ restarted' = restarted \cup {"intake"}
    /\ grant' = IF hold = "given" THEN "dropped" ELSE grant
    /\ way' = {}
    /\ void' = 0
    /\ hold' = IF hold = "held" THEN "over" ELSE hold
    /\ card' = IF press = "freed" THEN "ungiven" ELSE card
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, found, told, unheard, press, act,
                   lifeVars, callVars>>

\* Refusals restarts: what it read and did not write is lost. A press it had not
\* settled is cut. Its message may be sent already.
RefusalsRestarts ==
    /\ "refusals" \in Restarts \ restarted
    /\ card = "open" \/ found # "none"
    /\ restarted' = restarted \cup {"refusals"}
    /\ found' = "none"
    /\ press' = IF press \in {"claimed", "asked"} THEN "look" ELSE press
    /\ \/ UNCHANGED msg
       \/ press = "asked" /\ act \notin way /\ hold = "given" /\ msg' = "queued"
          /\ (nth = 2 => grant # "dropped")
    /\ UNCHANGED <<now, deliveredAt, grant, armed, deadline, kept, told, card, unheard, act, way,
                   void, hold, lifeVars, callVars>>

\* Time moves on once Refusals has nothing to do now. While the message is going past its
\* bound, Refusals moves the grant's deadline on before it comes.
Tick ==
    /\ now < MaxTime
    /\ press = "watch"
    /\ ~ENABLED Arm
    /\ ~(Watches /\ Due /\ (mute => now >= deadline))
    /\ found = "none"
    /\ msg = "going" => now < LastHandOn
    /\ now' = now + 1
    /\ deadline' = IF /\ msg = "going" /\ grant \in {"free", "asked"} /\ Watches /\ ~mute
                       /\ now' >= DeliveryBound /\ Break \notin {"EndsGoing", "ArmAtPress"}
                     THEN now' + Window ELSE deadline
    /\ UNCHANGED <<msg, deliveredAt, grant, armed, endVars, callVars>>

Next ==
    \/ HandOn \/ PutBack \/ Deliver \/ GiveUp \/ Arm \/ TakeBack \/ Close \/ Write \/ TellLast \/ Tick
    \/ IntakeRestarts \/ RefusalsRestarts
    \/ Send \/ Answered \/ Look \/ PressAgain \/ HoldEnds
    \/ Again \/ SessionEnds \/ Moves \/ Mute
    \/ \E a \in 1..Presses : IntakeAnswers(a) \/ IntakeGivesAgain(a)
    \/ \E is \in BOOLEAN : AnswerUnknown(is) \/ Unheard(is)
    \/ \E x \in Inputs, answer \in Answers :
         \* Another input, or a call after the spend, takes no grant whatever the rules say, so
         \* one answer stands for all.
         /\ (x = Allowed /\ grant # "spent") \/ answer = "plain"
         /\ Make(x, answer)
    \/ DeadlineDrops \/ ClosedFirst \/ AskOut \/ AskMarked \/ AskUnsure
    \/ \E c \in Calls, named \in BOOLEAN : Request(c, named)
    \/ \E how \in {"read", "cut", "unsure"}, ran \in BOOLEAN : AllowEnds(how, ran)

\* Refusals' steps and the clock are fair; the agent, its menus and Mailbox
\* are not, and nothing says that an allow ever ends. A press that is asked ends by
\* its bound, a hold by its deadline, and a hand-on by its transport. A message that is
\* handed on and put back for ever is taken back in between, and does not stop the clock.
Spec == /\ Init /\ [][Next]_vars
        /\ WF_vars(Arm) /\ WF_vars(Close) /\ WF_vars(Write) /\ WF_vars(TellLast) /\ SF_vars(Tick)
        /\ WF_vars(Deliver \/ PutBack) /\ SF_vars(TakeBack)
        /\ WF_vars(Send) /\ WF_vars(AnswerUnknown(FALSE)) /\ WF_vars(Look) /\ WF_vars(HoldEnds)

TypeOK ==
    /\ now \in 0..MaxTime
    /\ msg \in {"none", "queued", "going", "delivered", "given_up", "taken"}
    /\ deliveredAt \in {None} \cup (0..MaxTime)
    /\ grant \in {"none", "free", "asked", "spent", "dropped"}
    /\ bound \in Calls \cup {NoCall}
    /\ armed \in BOOLEAN
    /\ deadline \in Nat
    /\ made \in [Inputs -> 0..MaxRepeats]
    /\ carries \in [Calls -> {"own", "wrap", "correct"}]
    /\ posts \in [Calls -> 0..MaxPosts]
    /\ ask \in {"none", "waits", "out", "marked", "unsure", "dropped"}
    /\ allow \in Calls \cup {NoCall}
    /\ heard \in {"none", "read", "cut", "unsure"}
    /\ runs \in [Inputs -> Nat]
    /\ spends \subseteq [call: Calls, named: BOOLEAN, grant: {"free", "asked"}]
    /\ ranAt \in {None} \cup (0..MaxTime)
    /\ ranBy \in {None} \cup Nat
    /\ missed \in BOOLEAN
    /\ again \in BOOLEAN
    /\ late \subseteq Calls
    /\ restarted \subseteq Restarts
    /\ found \in {"none", "ran", "expired_unused", "unknown", "tell"}
    /\ kept \in {"none", "ran", "expired_unused", "unknown"}
    /\ told \in Nat
    /\ card \in {"open", "ran", "expired_unused", "unknown", "ungiven"}
    /\ unheard \in 0..2
    /\ press \in {"claimed", "asked", "look", "watch", "freed"}
    /\ act \in 1..Presses
    /\ way \subseteq 1..Presses
    /\ void \in 0..(Presses + 1)
    /\ hold \in {"held", "given", "over"}
    /\ (grant = "none") = (hold # "given")
    /\ nth \in 1..2
    /\ gone \in {None} \cup (0..MaxTime)
    /\ moved \in BOOLEAN
    /\ mute \in BOOLEAN

Total == LET S[s \in SUBSET Inputs] ==
               IF s = {} THEN 0
               ELSE LET x == CHOOSE x \in s : TRUE IN runs[x] + S[s \ {x}]
         IN S[Inputs]

\* A grant runs at most one call, and only one of the allowed input. A second grant comes only
\* after one that ran none, so both together run at most one.
RunsOne == Total <= 1
OnlyMatching == \A x \in Inputs : runs[x] > 0 => x = Allowed

\* What it runs is the call the person allowed, in the framework's line at
\* most: never an input that the app put in its place.
OnlyAsAllowed == \A s \in spends : carries[s.call] # "correct"

\* It runs one only after a call was asked under it, and a request that names
\* its call takes no other call's grant.
OnlyAsked == \A s \in spends : s.grant = "asked"
OwnId == \A s \in spends : s.named => s.call = bound

\* A spent grant is over: a call made after the spend, as a relay may bring,
\* runs nothing on it.
SpentIsOver == \A s \in spends : s.call \notin late

\* A grant never outlives its window: no call runs at or past the deadline
\* in force (before delivery the backstop, after it `Window` from the
\* arm), and an unspent grant is ended at its deadline before time moves on.
InWindow == ranAt # None => ranAt < ranBy
NotPast == grant \in {"free", "asked"} => now <= deadline

\* Its time begins once: a grant that a dropped ask freed has what was left. Before the
\* delivery only a message that was going past its bound moves the deadline, by the time gone.
OwnTime ==
    IF armed THEN deadline = deliveredAt + Window
             ELSE deadline - Window \in {DeliveryBound} \cup (DeliveryBound..now)

\* The window starts at delivery: a matching call made within `Window` of
\* the delivery, the grant still free, is asked. One is free, too, whose ask
\* never went out: the repeat after it is asked (F-1006).
WindowFromDelivery == ~missed

\* The asked call's request, in the window and the grant not yet spent, is
\* allowed: the person who allowed the call once is not asked again.
NoSecondQuestion == ~again

\* The card tells the truth of a grant that ended with no doubt: `ran` when a
\* request was allowed; `expired_unused` when none was, none can be, and no `ask`
\* of it may be up unseen.
CardTrue ==
    /\ card = "ran" => spends # {}
    /\ card = "expired_unused" => /\ Total = 0 /\ spends = {} /\ grant = "dropped"
                                  /\ ask \in {"none", "marked"}

\* `ran` is said only of a call that ran, or whose connection was cut with nobody
\* to see it: the plug marked that `allow` too.
CardSure == card = "ran" => runs[Allowed] = 1 \/ heard = "cut"

\* An `allow` that was marked says `ran`. Only a restart of Intake, or a mark
\* that came at or past the deadline, or an end asked twice and not heard, makes it
\* `unknown`.
KnownRan ==
    card = "unknown" /\ heard \in {"read", "cut"} =>
        "intake" \in restarted \/ now >= deadline \/ unheard = 2

\* The card says the word that Intake kept.
SaysKept == card \in {"ran", "expired_unused", "unknown"} /\ kept # "none" => card = kept

\* No message is delivered once Refusals ended its grant: none waits, and none is going.
GrantEnded == found # "none" \/ kept # "none" \/ card \in {"ran", "expired_unused", "unknown"}
\* A Mailbox that says nothing takes none back.
NoLateMessage == GrantEnded /\ ~mute => msg \notin {"queued", "going"}

\* No unspent grant outlives its session, once Mailbox lets it end.
EndsWithSession == gone # None /\ ~mute /\ grant \in {"free", "asked"} => now = gone

\* A key is freed, and a card says that nothing was given, only when no grant was
\* given, and none is given later by an answer that was under way.
FreedIsUngiven == press = "freed" \/ card = "ungiven" => hold # "given"

\* Intake takes the answer of the press that is on.
PressCounts == press \in {"claimed", "asked"} => act > void

\* The person gets one notice of an unknown end, and none of another.
OneNotice == told <= 1
NoticeForUnknown == card # "open" /\ found = "none" => (told > 0) = (card = "unknown")

\* Liveness: the card always ends, and so does a second grant's.
Ends == []<>(card # "open")
=============================================================================
