---------------------------- MODULE LiveSettings ----------------------------
(***************************************************************************)
(* Declared settings reach running sessions (F-895). An app declares one   *)
(* live key. The framework writes it into the account's `settings.json`,   *)
(* which running sessions read again, and takes it out of the launch       *)
(* files, which win over it. Claude Code writes the same file, with no     *)
(* lock both sides take: each reads it, merges and replaces it whole.      *)
(*                                                                         *)
(* A write of the framework: read the file, store the key's row (`fresh`, *)
(* with what was there `before`), make the new file ready, read the file   *)
(* again, rename only if it is as first read, mark the row `written`, and  *)
(* only then take the key out of the launch files. A file that keeps       *)
(* changing ends `busy`: the key goes back into the launch files, and the  *)
(* next event tries again. The framework compares the file with its row at *)
(* events, never by a poll: a session's `ConfigChange` post, the end of a  *)
(* turn of a session that wrote the file, a tree start. A changed key is   *)
(* set back, `MaxBacks` times at most; then the row is `contested` and the *)
(* framework writes no more. A key no longer declared gets `before` back,  *)
(* unless something else changed it.                                       *)
(*                                                                         *)
(* A session is told `applied` only by evidence: its post came after our   *)
(* write, or its launch began after it, the file still holds our value,    *)
(* and neither its launch file nor its project's file sets the key. A      *)
(* session whose own launch file has the declared value is applied by its  *)
(* start: that file wins. An answer is not for ever: a set-back or a       *)
(* contested key takes `applied` back in the same step, and the session is *)
(* judged again. The set-back count belongs to one declaration (`rev`), so *)
(* declaring again, the same value too, starts it anew.                    *)
(*                                                                         *)
(* An import (`MayImport`) is a third writer, with no session on the       *)
(* account: the person's own file takes the place of ours. It keeps our    *)
(* value of the key, and stores the person's value as the row's `before`   *)
(* first, so a removal gives it back. It may be cut between the two.       *)
(*                                                                         *)
(* Models CodingAgentFramework.Accounts.LiveKeys (the row and what a       *)
(* compare decides), CodingAgentFramework.Accounts.UserFile (the reads and *)
(* the rename), `Accounts.prepare/3` (the tree start) and the settings of  *)
(* CodingAgentFramework.Mains.Import. The events, the act and the answers  *)
(* are the part `caf_settings`, not built yet (F-895's unit 4). It will    *)
(* read the `ConfigChange` rows CodingAgentFramework.Intake keeps.         *)
(*                                                                         *)
(* Left abstract: time (`ver` counts the file's writes, and stands for the *)
(* write's and the post's times); the hour in which set-backs are counted; *)
(* the deadline after which a session not judged reads `unknown`; other    *)
(* hooks that may block a reload. A post and the apply after it are one    *)
(* step, as in Allow.tla. A post made while the framework is down is lost, *)
(* and the session applies the file all the same. A session's own write    *)
(* posts nothing in that session.                                          *)
(*                                                                         *)
(* Two losses stay, and no guard here closes them: a write between the     *)
(* second read and the rename is lost; and a session that read the file    *)
(* before a removal may write our old value back after it.                 *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_LiveSettings_<value>.cfg that TLC must fail.                *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    Sessions,    \* the account's sessions
    Decls,       \* what the app declares, in turn: a value, or 0 for no longer
    MaxWrites,   \* how many times Claude Code writes the file
    MaxCrashes,  \* how many times the framework restarts
    MaxBacks,    \* set-backs of the key before it is contested
    MaxTries,    \* merges of one write before the file is busy
    Links,       \* whether the file may be a link: a subset of BOOLEAN
    Shadows,     \* whether a project's file may set the key: a subset of BOOLEAN
    MayImport,   \* whether a person's own file may be imported over ours
    Break

Breaks == {
    "none",
    "AppliedOnWrite",  \* a write alone makes a session applied
    "StalePost",       \* a post from before the write counts
    "ShadowApplied",   \* the launch file and the project's file are not read
    "StartCounts",     \* any start counts, also one begun before the write
    "BlindRename",     \* no second read before the rename
    "RowAfterFile",    \* the row is stored after the rename
    "BeforeAgain",     \* a resumed write stores `before` again
    "RemoveChanged",   \* a key something else changed is put back too
    "NoHeal",          \* no compare at a post or a turn's end
    "DropFirst",       \* the key leaves the launch files before it is written
    "NoContest",       \* set-backs have no bound
    "WaitsAnyway",     \* a launch file with the declared value still waits
    "ByValue",         \* a contested key is compared by value, not by declaration
    "KeepBefore",      \* a removal cut short keeps `before` when declared again
    "KeepAnswer",      \* applied stays when the key is set back or contested
    "ImportKeeps"      \* an import leaves the row's `before` as it was
}

ASSUME Break \in Breaks
ASSUME MayImport \in BOOLEAN
ASSUME Links \subseteq BOOLEAN /\ Links # {}
ASSUME Shadows \subseteq BOOLEAN /\ Shadows # {}
ASSUME \A n \in {MaxWrites, MaxCrashes} : n \in Nat
ASSUME MaxBacks \in Nat \ {0} /\ MaxTries \in Nat \ {0}

\* What the configurations name for Decls.
OneValue == <<1>>
ChangeThenDrop == <<1, 2, 0>>
SameTwice == <<1, 1>>
DropThenDeclare == <<1, 0, 2>>

Other == 9                                   \* a person's value of the key
Ours == {Decls[i] : i \in 1..Len(Decls)} \ {0}
ASSUME Other \notin Ours

NoRow == [st |-> "none", value |-> 0, before |-> 0, at |-> 0, backs |-> 0, theirs |-> 0,
          last |-> 0, rev |-> 0]
Idle == [pc |-> "idle", k |-> 0, p |-> 0, new |-> 0, ready |-> 0, tries |-> 0]

VARIABLES
    file,    \* [k: the key's value or 0, p: a person's other key, ver: writes so far,
             \*  pver: the write that last changed p]
    link,    \* the file is a link
    launch,  \* the key's value in the launch files, 0 when it is not there
    n,       \* declarations made so far
    row,     \* the stored row of the key: its state, our value, what was there before, the
             \* write that put it in force, its set-backs, the other value, the last set-back
             \* and the declaration (n) it answers
    fw,      \* the framework's write in memory: its step, its copy, its new value
    up,      \* the framework runs
    due,     \* an event asks for a compare
    crashes,
    ses,     \* s -> its state, below
    cw,      \* another writer's write under way: [s, k, p, what], or NoWrite; Claude
             \* Code's, or an import's
    writes,
    ans,     \* s -> its answer now to the newest declaration, which its agent's row shows:
             \* "none", "applied", "waits", "overridden"
    lie,     \* ghost: a session was told applied and ran another value
    lost,    \* ghost: a rename lost a write made before the file was ready
    marks    \* ghosts: "robbed", a removal replaced a person's value seen in the file;
             \* "stale", a new row's `before` is not what the file held, or an imported
             \* file's value of the key is not the row's `before`; "echo", a session
             \* wrote our old value back with no row in force, the second loss above

vars == <<file, link, launch, n, row, fw, up, due, crashes, ses, cw, writes, ans, lie, lost,
          marks>>

NoWrite == [s |-> "none", k |-> 0, p |-> 0, what |-> "none"]
Decl == IF n = 0 THEN 0 ELSE Decls[n]
Live(s) == ses[s].st = "up"
\* What a session runs: its launch file, then its project's file, then the account's.
Runs(s, k) == IF ses[s].had # 0 THEN ses[s].had ELSE IF ses[s].shadow THEN Other ELSE k

Init ==
    /\ file \in [k : {0, Other}, p : {0}, ver : {0}, pver : {0}]
    /\ link \in Links
    /\ launch = 0
    /\ n = 0
    /\ row = NoRow
    /\ fw = Idle
    /\ up = TRUE
    /\ due = FALSE
    /\ crashes = 0
    /\ ses \in [Sessions -> [st : {"off"}, had : {0}, shadow : Shadows, runs : {0},
                             seen : {0}, sk : {0}, sp : {0}, post : {-1}, begun : {-1},
                             wrote : {FALSE}]]
    /\ cw = NoWrite
    /\ writes = 0
    /\ ans = [s \in Sessions |-> "none"]
    /\ lie = FALSE
    /\ lost = FALSE
    /\ marks = {}

(* The app and the framework ------------------------------------------------*)

\* The declaration is stored and the call answers at once.
Declare ==
    /\ up /\ n < Len(Decls)
    /\ n' = n + 1
    /\ due' = TRUE
    /\ ans' = [s \in Sessions |-> "none"]
    /\ UNCHANGED <<file, link, launch, row, fw, up, crashes, ses, cw, writes, lie, lost, marks>>

\* An event: the file is read and compared with the row and the declaration.
\* `before` is what the first read found; a resumed first write takes it
\* again only when the file does not hold our value.
Row(v) ==
    IF row.st = "none" \/ (row.st = "removing" /\ file.k # row.value /\ Break # "KeepBefore")
    THEN [NoRow EXCEPT !.st = "fresh", !.value = v, !.before = file.k]
    ELSE IF Break = "BeforeAgain" \/ (row.st = "fresh" /\ file.k # row.value)
    THEN [row EXCEPT !.value = v, !.before = file.k]
    ELSE [row EXCEPT !.value = v,
                     !.st = IF row.st = "fresh" /\ file.k # row.value THEN "fresh" ELSE "writing"]

Read(new, tries) ==
    fw' = [pc |-> "merge", k |-> file.k, p |-> file.p, new |-> new, ready |-> 0,
           tries |-> tries]

Written == [row EXCEPT !.st = "written", !.at = file.ver]
Same == IF Break = "ByValue" THEN row.value = Decl ELSE row.rev = n
SetBack == row.st = "written" /\ Same /\ row.value = Decl /\ file.k # Decl
\* The row under a new declaration: its set-backs start anew.
Anew(r) == [r EXCEPT !.rev = n, !.backs = 0, !.theirs = 0, !.last = 0]
Mark(name, holds) == marks' = IF holds THEN marks \cup {name} ELSE marks
\* Applied by the account's file is judged again once that file differs.
Again ==
    ans' = [s \in Sessions |-> IF ans[s] = "applied" /\ ses[s].had = 0 /\ Break # "KeepAnswer"
                               THEN "none" ELSE ans[s]]

Compare ==
    /\ up /\ due /\ fw.pc = "idle"
    /\ due' = FALSE
    /\ \/ /\ link                                    \* never written: the launch files keep it
          /\ launch' = Decl
          /\ UNCHANGED <<row, fw, marks, ans>>
       \/ /\ ~link /\ Decl # 0
          /\ IF row.st = "contested" /\ Same
             THEN UNCHANGED <<row, fw, launch, marks, ans>>
             ELSE IF /\ row.value = Decl /\ file.k = Decl
                     /\ row.st \in {"written", "writing", "fresh", "contested"}
             THEN /\ row' = LET r == IF row.st = "written" THEN row ELSE Written
                            IN IF row.rev = n THEN r ELSE Anew(r)
                  /\ launch' = 0
                  /\ UNCHANGED <<fw, marks, ans>>
             ELSE IF SetBack /\ row.backs = MaxBacks /\ Break # "NoContest"
             THEN /\ row' = [row EXCEPT !.st = "contested", !.theirs = file.k]
                  /\ Again
                  /\ UNCHANGED <<fw, launch, marks>>
             ELSE /\ row' = IF Break = "RowAfterFile" /\ row.st = "none" THEN row
                            ELSE IF SetBack
                            THEN [Row(Decl) EXCEPT !.theirs = file.k, !.last = file.ver,
                                    !.backs = @ + (IF Break = "NoContest" THEN 0 ELSE 1)]
                            ELSE IF row.rev = n THEN Row(Decl) ELSE Anew(Row(Decl))
                  /\ IF SetBack THEN Again ELSE UNCHANGED ans
                  /\ Mark("stale", /\ row.st \in {"none", "removing"} /\ row'.st # "none"
                                   /\ file.k \notin Ours /\ row'.before # file.k)
                  \* The launch files hold the declared value until the file does.
                  /\ launch' = IF Break = "DropFirst" THEN 0
                               ELSE IF row.st \in {"none", "fresh", "removing"} \/ launch # 0
                               THEN Decl ELSE launch
                  /\ Read(Decl, 1)
       \/ /\ ~link /\ Decl = 0
          /\ launch' = 0
          /\ IF row.st = "none" THEN UNCHANGED <<row, fw, marks>>
             ELSE IF file.k = row.value \/ Break = "RemoveChanged"
             THEN /\ Read(row.before, 1)
                  /\ row' = [row EXCEPT !.st = "removing"]
                  /\ Mark("robbed", file.k # row.value)
             ELSE /\ row' = NoRow
                  /\ UNCHANGED <<fw, marks>>
          /\ UNCHANGED ans
    /\ UNCHANGED <<file, link, n, up, crashes, ses, cw, writes, lie, lost>>

\* The new file is ready beside the old one.
Merge ==
    /\ up /\ fw.pc = "merge"
    /\ fw' = [fw EXCEPT !.pc = IF Break = "BlindRename" THEN "rename" ELSE "check",
                        !.ready = file.ver]
    /\ UNCHANGED <<file, link, launch, n, row, up, due, crashes, ses, cw, writes, ans, lie, lost,
                   marks>>

\* The second read. A changed file is merged again, at most MaxTries times;
\* then it is busy, and the launch files carry the value.
Check ==
    /\ up /\ fw.pc = "check"
    /\ IF file.k = fw.k /\ file.p = fw.p
       THEN /\ fw' = [fw EXCEPT !.pc = "rename"]
            /\ UNCHANGED <<row, launch, due>>
       ELSE IF row.st = "removing"
       THEN /\ fw' = Idle /\ due' = TRUE             \* judged again from the file
            /\ UNCHANGED <<row, launch>>
       ELSE IF file.k = fw.new                       \* another writer put our value there
       THEN /\ fw' = [fw EXCEPT !.pc = "settle"]
            /\ UNCHANGED <<row, launch, due>>
       ELSE IF fw.tries < MaxTries
       THEN /\ Read(fw.new, fw.tries + 1)
            /\ row' = IF row.st = "fresh" THEN [row EXCEPT !.before = file.k] ELSE row
            /\ UNCHANGED <<launch, due>>
       ELSE /\ fw' = Idle
            /\ launch' = fw.new
            /\ UNCHANGED <<row, due>>
    /\ UNCHANGED <<file, link, n, up, crashes, ses, cw, writes, ans, lie, lost, marks>>

Rename ==
    /\ up /\ fw.pc = "rename"
    /\ file' = [file EXCEPT !.k = fw.new, !.p = fw.p, !.ver = @ + 1,
                             !.pver = IF file.p = fw.p THEN @ ELSE file.ver + 1]
    /\ lost' = (lost \/ (file.p # fw.p /\ file.pver <= fw.ready))
    /\ fw' = [fw EXCEPT !.pc = "settle"]
    /\ UNCHANGED <<link, launch, n, row, up, due, crashes, ses, cw, writes, ans, lie, marks>>

Settle ==
    /\ up /\ fw.pc = "settle"
    /\ fw' = Idle
    /\ IF row.st = "removing"
       THEN row' = NoRow /\ UNCHANGED launch
       ELSE /\ row' = [row EXCEPT !.st = "written", !.at = file.ver, !.value = fw.new,
                                  !.before = IF row.st = "none" THEN fw.k ELSE @]
            /\ launch' = 0
    /\ due' = TRUE                                   \* a declaration may have come meanwhile
    /\ UNCHANGED <<file, link, n, up, crashes, ses, cw, writes, ans, lie, lost, marks>>

Crash ==
    /\ up /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ up' = FALSE
    /\ fw' = Idle
    /\ due' = FALSE
    /\ UNCHANGED <<file, link, launch, n, row, ses, cw, writes, ans, lie, lost, marks>>

TreeStart ==
    /\ ~up
    /\ up' = TRUE
    /\ due' = TRUE
    /\ UNCHANGED <<file, link, launch, n, row, fw, crashes, ses, cw, writes, ans, lie, lost,
                   marks>>

(* The sessions -------------------------------------------------------------*)

\* A launch writes the session's launch file; the process reads the files after.
Launch(s) ==
    /\ up /\ ses[s].st = "off"
    /\ ses' = [ses EXCEPT ![s].st = "starting", ![s].had = launch, ![s].begun = file.ver]
    /\ UNCHANGED <<file, link, launch, n, row, fw, up, due, crashes, cw, writes, ans, lie, lost,
                   marks>>

Reads(s) ==
    /\ ses[s].st = "starting"
    /\ ses' = [ses EXCEPT ![s].st = "up", ![s].runs = Runs(s, file.k), ![s].seen = file.ver,
                          ![s].sk = file.k, ![s].sp = file.p]
    /\ UNCHANGED <<file, link, launch, n, row, fw, up, due, crashes, cw, writes, ans, lie, lost,
                   marks>>

\* The watcher sees a change that is not the session's own: it posts, then applies.
Post(s) ==
    /\ Live(s) /\ ses[s].seen # file.ver
    /\ ses' = [ses EXCEPT ![s].seen = file.ver, ![s].runs = Runs(s, file.k),
                          ![s].sk = file.k, ![s].sp = file.p,
                          ![s].post = IF up THEN file.ver ELSE @]
    /\ due' = (due \/ (up /\ Break # "NoHeal"))
    /\ UNCHANGED <<file, link, launch, n, row, fw, up, crashes, cw, writes, ans, lie, lost, marks>>

\* The file was written, and holds again what the session last saw: perhaps no post.
Quiet(s) ==
    /\ Live(s) /\ ses[s].seen # file.ver /\ ses[s].sk = file.k /\ ses[s].sp = file.p
    /\ ses' = [ses EXCEPT ![s].seen = file.ver]
    /\ UNCHANGED <<file, link, launch, n, row, fw, up, due, crashes, cw, writes, ans, lie, lost,
                   marks>>

\* Claude Code's own write, from session `s`: a person's value of the key (a
\* `/config` change), or another key.
WriteReads(s, what) ==
    /\ Live(s) /\ cw = NoWrite /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ cw' = [s |-> s, k |-> file.k, p |-> file.p, what |-> what]
    /\ UNCHANGED <<file, link, launch, n, row, fw, up, due, crashes, ses, ans, lie, lost, marks>>

WriteEnds ==
    /\ cw # NoWrite /\ cw.what # "import"
    /\ LET k == IF cw.what = "key" THEN Other ELSE cw.k
           p == IF cw.what = "key" THEN cw.p ELSE cw.p + 1
           v == file.ver + 1
       IN /\ file' = [k |-> k, p |-> p, ver |-> v,
                      pver |-> IF p = file.p THEN file.pver ELSE v]
          /\ ses' = [ses EXCEPT ![cw.s].seen = v, ![cw.s].runs = Runs(cw.s, k),
                                ![cw.s].sk = k, ![cw.s].sp = p, ![cw.s].wrote = TRUE]
          /\ Mark("echo", /\ k \in Ours /\ file.k # k
                          /\ row.st \in {"none", "fresh", "removing"})
    /\ cw' = NoWrite
    /\ UNCHANGED <<link, launch, n, row, fw, up, due, crashes, writes, ans, lie, lost>>

\* The turn of a session that wrote the file ends: its `Stop` post is the event.
TurnEnds(s) ==
    /\ up /\ Live(s) /\ ses[s].wrote
    /\ ses' = [ses EXCEPT ![s].wrote = FALSE]
    /\ due' = (due \/ Break # "NoHeal")
    /\ UNCHANGED <<file, link, launch, n, row, fw, up, crashes, cw, writes, ans, lie, lost, marks>>

\* An import begins: no session runs on the account, and the file is ours by the
\* row. The person's value goes into the row before their file is put there.
ImportReads ==
    /\ MayImport /\ cw = NoWrite /\ writes < MaxWrites
    /\ \A s \in Sessions : ses[s].st = "off"
    /\ row.st = "written" /\ file.k = row.value
    /\ writes' = writes + 1
    /\ cw' = [s |-> "import", k |-> file.k, p |-> file.p, what |-> "import"]
    /\ row' = IF Break = "ImportKeeps" THEN row ELSE [row EXCEPT !.before = Other]
    /\ UNCHANGED <<file, link, launch, n, fw, up, due, crashes, ses, ans, lie, lost, marks>>

\* Their file replaces ours, with our value of the key, unless the file changed since.
ImportEnds ==
    /\ cw # NoWrite /\ cw.what = "import"
    /\ cw' = NoWrite
    /\ IF file.k = cw.k /\ file.p = cw.p
       THEN /\ file' = [file EXCEPT !.p = @ + 1, !.ver = @ + 1, !.pver = file.ver + 1]
            /\ Mark("stale", row.st # "none" /\ row.before # Other)
       ELSE UNCHANGED <<file, marks>>
    /\ UNCHANGED <<link, launch, n, row, fw, up, due, crashes, ses, writes, ans, lie, lost>>

\* The import dies between the row and the file.
ImportCut ==
    /\ cw # NoWrite /\ cw.what = "import"
    /\ cw' = NoWrite
    /\ UNCHANGED <<file, link, launch, n, row, fw, up, due, crashes, ses, writes, ans, lie, lost,
                   marks>>

(* The answers --------------------------------------------------------------*)

Evidence(s) ==
    \/ Break = "AppliedOnWrite"
    \/ ses[s].post >= row.at
    \/ Break = "StalePost" /\ ses[s].post >= 0
    \/ ses[s].begun >= row.at
    \/ Break = "StartCounts" /\ ses[s].begun >= 0

Judge(s) ==
    /\ up /\ Live(s) /\ ans[s] = "none" /\ Decl # 0
    /\ LET blind == Break = "ShadowApplied"
           own == ses[s].had = Decl /\ Break # "WaitsAnyway"
           inFile == row.st = "written" /\ row.value = Decl /\ file.k = Decl
       IN \/ /\ ~blind /\ own
             /\ ans' = [ans EXCEPT ![s] = "applied"]
             /\ lie' = (lie \/ ses[s].runs # Decl)
          \/ /\ ~blind /\ ~own /\ (ses[s].had # 0 \/ link)
             /\ ans' = [ans EXCEPT ![s] = "waits"]
             /\ UNCHANGED lie
          \/ /\ ~blind /\ ses[s].had = 0 /\ ~link /\ (ses[s].shadow \/ row.st = "contested")
             /\ ans' = [ans EXCEPT ![s] = "overridden"]
             /\ UNCHANGED lie
          \/ /\ blind \/ (ses[s].had = 0 /\ ~ses[s].shadow)
             /\ inFile /\ Evidence(s)
             /\ ans' = [ans EXCEPT ![s] = "applied"]
             /\ lie' = (lie \/ ses[s].runs # Decl)
    /\ UNCHANGED <<file, link, launch, n, row, fw, up, due, crashes, ses, cw, writes, lost, marks>>

Framework == Compare \/ Merge \/ Check \/ Rename \/ Settle \/ TreeStart
Next ==
    \/ Declare \/ Framework \/ Crash \/ WriteEnds
    \/ ImportReads \/ ImportEnds \/ ImportCut
    \/ \E s \in Sessions :
         \/ Launch(s) \/ Reads(s) \/ Post(s) \/ Quiet(s) \/ TurnEnds(s) \/ Judge(s)
         \/ WriteReads(s, "key") \/ WriteReads(s, "other")

\* The framework's steps, the watcher and a write once begun go on. No person
\* has to write, declare or start anything.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Framework) /\ WF_vars(WriteEnds) /\ WF_vars(ImportEnds)
    /\ \A s \in Sessions : WF_vars(Reads(s)) /\ WF_vars(Post(s)) /\ WF_vars(TurnEnds(s))

(* The rules ----------------------------------------------------------------*)

TypeOK ==
    /\ file.k \in Ours \cup {0, Other}
    /\ launch \in Ours \cup {0}
    /\ row.st \in {"none", "fresh", "writing", "written", "contested", "removing"}
    /\ fw.pc \in {"idle", "merge", "check", "rename", "settle"}
    /\ ans \in [Sessions -> {"none", "applied", "waits", "overridden"}]

\* A session told applied ran the declared value then.
AppliedIsTrue == ~lie
\* No session waits for a start that would change nothing: its launch file has the value.
WaitsIsTrue == \A s \in Sessions : ans[s] = "waits" => ses[s].had # Decl
\* While the key is contested, none reads applied but by its own launch file.
AnswerIsNow ==
    row.st = "contested" => \A s \in Sessions : ans[s] = "applied" => ses[s].had = Decl
\* `before` is never a value of ours, but for the second loss.
BeforeIsTheirs == row.st # "none" => row.before \notin Ours \/ "echo" \in marks
\* A key declared again after a removal keeps what the file held then, and an
\* imported key what the person's file held.
BeforeIsNewest == "stale" \notin marks
\* Another key's write is lost only between the second read and the rename.
NoneLost == ~lost
\* A removal never replaces a value something else set.
NoneRobbed == "robbed" \notin marks
\* Once its declaration was compared, a key is in the launch files, or was seen in the file.
NeverNowhere ==
    Decl # 0 /\ row.rev = n /\ row.st # "none" /\ launch = 0 => row.at # 0 \/ row.st = "contested"
\* Each set-back answers one write of Claude Code, and they are bounded.
Bounded == file.ver <= writes + Len(Decls) * (1 + MaxBacks) + MaxCrashes

\* What the app shows of a set-back and of a contested key: the other value, how
\* many times ours was put back, and when last.
Shown ==
    /\ row.backs > 0 => row.last > 0 /\ row.theirs # row.value
    /\ row.st = "contested" => row.backs = MaxBacks

\* Once everything rests, the file holds the declared value, or the row says
\* contested under this declaration, or the launch files carry it; and a removed
\* key is gone from both.
Rests ==
    IF Decl = 0 THEN launch = 0 /\ row.st = "none"
    ELSE \/ row.st = "contested" /\ row.rev = n
         \/ launch = Decl
         \/ row.st = "written" /\ row.value = Decl /\ file.k = Decl
Heals == <>[]Rests
=============================================================================
