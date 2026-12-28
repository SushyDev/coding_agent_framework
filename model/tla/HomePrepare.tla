------------------------------ MODULE HomePrepare ------------------------------
(***************************************************************************)
(* The prepare of a home's move by clone (F-912): `mix caf.move --prepare` *)
(* runs while agents run. It lists each old tree, clones each file into    *)
(* the early tree (`<new>.caf-move-early`), compares the clone with        *)
(* its source by digest, and rewrites the clone there. Under the hold,     *)
(* the move clones again only what may have changed since T0, the moment   *)
(* the prepare began.  It removes what is gone, clones the databases,      *)
(* and then renames the early tree into place. The steps after it          *)
(* (repair, chown, prove, seal) are HomeMove's.                            *)
(*                                                                         *)
(* Models CodingAgentFramework.HomeMove's prepare and its `move N`         *)
(* under the hold, which F-912 builds after this spec: the listing,        *)
(* the record of each file cloned, digested and rewritten, and the rule    *)
(* a file stays by.                                                        *)
(*                                                                         *)
(* A file is an inode with a version and a flag: it holds an old path,     *)
(* or not. `chg` is "its ctime is at or after T0". Every write, chmod,     *)
(* chown, link, unlink and rename of the file sets it, and nothing         *)
(* clears it. A folder renamed or moved in from outside the trees          *)
(* changes its files' paths and leaves their ctimes. A path is a folder    *)
(* and a name. The move renames folder "r" to "p" in the new tree,         *)
(* as it renames `checkouts` to `projects`. `New` is that one map,         *)
(* used for the clone, the removals and the compare.                       *)
(*                                                                         *)
(* A file stays as cloned early when its record says done (cloned,         *)
(* equal to its source by digest, then rewritten), its path still          *)
(* holds the inode the listing recorded, and its ctime is before           *)
(* T0 (`Keep`). Anything else is cloned again and rewritten under          *)
(* the hold. The listing, the clone, the digest and the rewrite are        *)
(* separate steps, in any order with the agents' acts, as a live walk      *)
(* is. A record is written per file, never per folder. A clone may be      *)
(* bad (`bad`): its digest differs from a source that did not change,      *)
(* and the prepare refuses.                                                *)
(*                                                                         *)
(* A prepare cut and run again starts anew (`Restart`): it removes the     *)
(* early tree that carries its own mark, takes a new T0, and lists again.  *)
(* It never goes on with half of an older record: that record's marks were *)
(* taken against the old T0. A hold may be cut after any of its steps, and *)
(* the agents run again before the next. The record marks what the hold    *)
(* redoes before it redoes any, each run holds the tree again until its    *)
(* first folder is in place, and a run that finds a folder in place, or    *)
(* puts one in that it did not hold, compares the old place with what the  *)
(* hold saw. A folder here is one name of the home in the code             *)
(* (`notes.txt`, `checkouts`), or a whole tree, an account, which goes in  *)
(* by one rename. A folder whose files are all removed between two runs is *)
(* `Same(d)` with none of its files. The code sees that, and a name made   *)
(* or removed at the top of the home, by one compare of the whole old      *)
(* place with the record, once in each run before its first name goes in   *)
(* or is passed over (`Hold.as_held/4`). It holds a tree again only in     *)
(* `move 0`: after it, a run compares the names (`Hold.names/2`).          *)
(*                                                                         *)
(* The databases are never cloned early: an agent writes them through a    *)
(* mapping (`MmapWrite`), which may set no ctime. Each is cloned under     *)
(* the hold, always.                                                       *)
(*                                                                         *)
(* The project folders' names (`names`) map an old folder's encoding to    *)
(* its new one. The prepare reads them once (`ReadNames`) and rewrites     *)
(* every early file with them. A folder made or removed after T0 can       *)
(* change them: a name encoded with loss may map elsewhere, map no more,   *)
(* or be added (`NameChange`). The hold compares the whole set with the    *)
(* record's. When they differ in any way, each kept file the early         *)
(* rewrite changed (its two digests differ) is cloned again and rewritten  *)
(* with the hold's names. A file that names a project folder holds the     *)
(* old path of the folder's tree, and every early rewrite maps the old     *)
(* paths of all moved trees: so the early rewrite changed every file that  *)
(* names a project folder, one added after T0 included, and no scan of     *)
(* the kept files is needed.                                               *)
(*                                                                         *)
(* The last rewrite (`Finish`) takes the names this run read under its     *)
(* hold (`hnames`), not names read again: the stop's check reads them      *)
(* once and the rewrite reuses them. No act runs under the hold, and a     *)
(* run that does not hold again refuses names that differ from the         *)
(* record's, so they are the names now (`HoldNames`). A folder a person    *)
(* makes outside the move under the hold is not an act here: the code      *)
(* lists the project folders again after its renames for that.            *)
(*                                                                         *)
(* Assumptions this spec does not model; the code checks each at run time  *)
(* or names it:                                                            *)
(*   - A rename sets the renamed inode's ctime (Linux's ext4, btrfs, xfs   *)
(*     and tmpfs do; POSIX does not say). The prepare probes it on each    *)
(*     filesystem and refuses one that does not.                           *)
(*   - The clock is not stepped back between T0 and the hold. The hold     *)
(*     refuses a stamp older than T0's, and a prepare from before a boot.  *)
(*   - A page dirtied through a mapping before T0, and written again after *)
(*     it before writeback, takes no new fault, so no new ctime. Only      *)
(*     SQLite writes so here: its `-shm` always, a database only with      *)
(*     `mmap_size` > 0. Every SQLite file and its `-wal`, `-shm` and       *)
(*     `-journal` is cloned under the hold, always.                        *)
(*   - A clone under the hold is compared by digest too, and a bad one     *)
(*     refuses; this spec takes those clones as good.                      *)
(*   - A folder's time proves nothing: under the hold, the compare of the  *)
(*     lists checks every folder's and link's mode, owner and target.      *)
(*   - The record holds each file's digest as cloned and as rewritten, so  *)
(*     the last compare tells a rewritten file from a damaged one.         *)
(*   - The early tree's top folder is 0700 from its first moment, and a    *)
(*     restart or give-up removes only a tree with this prepare's mark.    *)
(*   - T0 is the ctime of a stamp the prepare makes beside each old place, *)
(*     on its filesystem, not the program's clock: a ctime comes from the  *)
(*     kernel's coarse clock, which may lag it. A ctime equal to T0 counts *)
(*     as changed.                                                         *)
(*   - The digest reads the clone, then the source, and only then the      *)
(*     source's inode and ctime, so a change between them is seen as a     *)
(*     change (`again`), never as a bad clone. Here `Digest` is one step.  *)
(*   - A file with several names in the trees is cloned per name, as the   *)
(*     move's copy does: each name is a path here, its inode the same.     *)
(*   - Each project folder's pair begins with the old path of a moved      *)
(*     tree, and each early rewrite maps the old paths of all moved trees, *)
(*     not only its own tree's: a file of the home may name an account's   *)
(*     folder. Here the files are the home's and the names an account's.   *)
(*     The hold refuses by name, before it changes anything, a pair that   *)
(*     begins with no moved tree's old path.                               *)
(*                                                                         *)
(* Breaks, each removing one guard:                                        *)
(*   ByPath         a file stays by its path, whatever inode is there now  *)
(*   SeenAtListing  a file counts as done at its listing, before its clone *)
(*   DoneAtClone    a file counts as done at its clone, before its rewrite *)
(*   NoDigest       a clone is rewritten and counts as done with no digest *)
(*   FolderAtFirst  a folder's files count as done once its first one is   *)
(*   NoRemovals     a name gone from the source stays in the early tree    *)
(*   EarlyDatabase  the database is cloned early and kept                  *)
(*   Resume         a prepare run again lists anew, keeping the old record *)
(*   OldName        a file cloned under the hold goes under its old folder *)
(*   OldNames       the hold keeps a file rewritten under old names        *)
(*   AddedOnly      the hold compares only the names added                 *)
(*   ChangedOnly    the hold compares only the names that changed or went  *)
(*   OwnPrefix      an early rewrite maps only its own tree's old paths    *)
(*   RecordAtEnd    the hold writes its record only at its end             *)
(*   HeldOnce       a tree held whole once is not held again               *)
(*   PlacedNotCompared  a folder in place is not compared with its old one *)
(*   NamesNotCompared   a run that does not hold reads no names            *)
(*   RewriteWithPrepareNames  the last rewrite takes the prepare's names   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,   \* "none", or the guard removed (see Breaks)
    MaxActs, \* how many acts the agents do during the prepare, and again after each cut
    MaxCuts, \* how many holds are cut
    Files    \* how many files a folder may hold

Breaks == {"none", "ByPath", "SeenAtListing", "DoneAtClone", "NoDigest", "FolderAtFirst",
           "NoRemovals", "EarlyDatabase", "Resume", "OldName", "OldNames", "AddedOnly",
           "ChangedOnly", "OwnPrefix", "RecordAtEnd", "HeldOnce", "PlacedNotCompared",
           "NamesNotCompared", "RewriteWithPrepareNames"}

ASSUME Break \in Breaks
ASSUME MaxActs \in Nat
ASSUME MaxCuts \in Nat
ASSUME Files \in {1, 2}

Dirs == {"r", "s"}
Names == 1..Files
Paths == Dirs \X Names

\* Where a path's file goes in the new tree: folder "r" is renamed "p".
New(p) == IF p[1] = "r" THEN <<"p", p[2]>> ELSE p
NewPaths == {New(p) : p \in Paths}
EarlyPaths == Paths \cup NewPaths

Inodes == 1..5
Out == 4       \* a file in a folder outside the trees, untouched since before T0
None == 0      \* no file at the path
Unlisted == 99 \* a path the listing has not reached
MaxV == 1

\* The project folders' names: "c" is one there at T0, "a" one made after it. A name's value
\* is what it maps to: 0 none, 1 and 2 two different new names.
Keys == {"c", "a"}
Unread == [k \in Keys |-> 9]

\* The names each inode's bytes hold: inode 1 names "c", inode 2 names "a", which no folder
\* has at T0. A file written after T0 is cloned again, so only these matter.
Refs(i) == IF i = 1 THEN {"c"} ELSE IF i = 2 THEN {"a"} ELSE {}

\* A file's record: "again" is a clone whose digest differed from a changed source, or one the
\* hold redoes; "fresh" one the hold cloned again.
Stages == {"none", "cloned", "digested", "again", "done", "fresh"}

VARIABLES
    phase,  \* "prepare"; "hold"; "cut": the agents run again after a cut hold; "done": the
            \* tree is in place and rewritten; "refused"; or "stale", an old place changed
    src,    \* each old path's inode, or None
    ver,    \* each inode's version
    old,    \* whether an inode's bytes hold an old path
    chg,    \* whether an inode's ctime is at or after T0
    used,   \* the inodes that exist, in the trees or outside them
    listed, \* what the listing recorded at each path: Unlisted, None or an inode
    stage,  \* the record of each path's file
    early,  \* the early tree: at each of its paths, a clone or Absent
    dbv,    \* the database's version
    edb,    \* the early tree's database
    acts,   \* the agents' acts so far
    runs,   \* the prepares run again
    names,  \* the project folders' names now
    rnames, \* the names the prepare read for its rewrite, or Unread
    hstep,  \* the hold's step: "none", "mark", "clone" or "place"
    todo,   \* what this hold has still to clone again or remove
    redo,   \* what this hold clones again or removes
    ran,    \* whether this run held the tree
    held,   \* whether a hold wrote its record whole
    placed, \* the folders in place
    checked,\* the folders this run put in place or found in place
    seen,   \* each path's inode and version as the last hold saw them
    hnames, \* the names the last hold read
    cuts    \* the holds cut

hvars == <<hstep, todo, redo, ran, held, placed, checked, seen, hnames, cuts>>

vars == <<phase, src, ver, old, chg, used, listed, stage, early, dbv, edb, acts, runs,
          names, rnames, hvars>>

Absent == [there |-> FALSE, ino |-> None, v |-> 0, old |-> FALSE, bad |-> FALSE, nm |-> Unread]

\* The bytes of inode `i` as they are now, rewritten with the names now or not.
Clone(i, rewritten) ==
    [there |-> TRUE, ino |-> i, v |-> ver[i], old |-> old[i] /\ ~rewritten, bad |-> FALSE,
     nm |-> IF rewritten THEN names ELSE Unread]

NoDatabase == [there |-> FALSE, v |-> 0, held |-> FALSE]

TypeOK ==
    /\ phase \in {"prepare", "hold", "cut", "done", "refused", "stale"}
    /\ src \in [Paths -> {None} \cup Inodes]
    /\ ver \in [Inodes -> 0..MaxV]
    /\ old \in [Inodes -> BOOLEAN]
    /\ chg \in [Inodes -> BOOLEAN]
    /\ used \subseteq Inodes
    /\ listed \in [Paths -> {Unlisted, None} \cup Inodes]
    /\ stage \in [Paths -> Stages]
    /\ early \in [EarlyPaths -> [there : BOOLEAN, ino : {None} \cup Inodes, v : 0..MaxV,
                                 old : BOOLEAN, bad : BOOLEAN,
                                 nm : [Keys -> 0..2] \cup {Unread}]]
    /\ dbv \in 0..MaxV
    /\ edb \in [there : BOOLEAN, v : 0..MaxV, held : BOOLEAN]
    /\ acts \in 0..MaxActs
    /\ runs \in 0..1
    /\ names \in [Keys -> 0..2]
    /\ rnames \in [Keys -> 0..2] \cup {Unread}
    /\ hstep \in {"none", "mark", "clone", "place"}
    /\ todo \subseteq Paths /\ redo \subseteq Paths
    /\ ran \in BOOLEAN /\ held \in BOOLEAN
    /\ placed \subseteq Dirs /\ checked \subseteq Dirs
    /\ seen \in [Paths -> [ino : {None} \cup Inodes, v : 0..MaxV]]
    /\ hnames \in [Keys -> 0..2]
    /\ cuts \in 0..MaxCuts

Init ==
    /\ phase = "prepare"
    /\ src = [p \in Paths |-> IF p = <<"r", 1>> THEN 1
                              ELSE IF p = <<"r", 2>> THEN 2
                              ELSE IF p = <<"s", 1>> THEN 3
                              ELSE None]
    /\ ver = [i \in Inodes |-> 0]
    /\ old = [i \in Inodes |-> i \in {1, Out}]
    /\ chg = [i \in Inodes |-> FALSE]
    /\ used = {1, 2, 3, Out}
    /\ listed = [p \in Paths |-> Unlisted]
    /\ stage = [p \in Paths |-> "none"]
    /\ early = [q \in EarlyPaths |-> Absent]
    /\ dbv = 0
    /\ edb = NoDatabase
    /\ acts = 0
    /\ runs = 0
    /\ names = [k \in Keys |-> IF k = "c" THEN 1 ELSE 0]
    /\ rnames = Unread
    /\ hstep = "none"
    /\ todo = {} /\ redo = {}
    /\ ran = FALSE /\ held = FALSE
    /\ placed = {} /\ checked = {}
    /\ seen = [p \in Paths |-> [ino |-> None, v |-> 0]]
    /\ hnames = [k \in Keys |-> 0]
    /\ cuts = 0

InTree(i) == \E p \in Paths : src[p] = i

-----------------------------------------------------------------------------
(* The agents, while the prepare runs, and again after a cut hold. *)

Act ==
    /\ phase \in {"prepare", "cut"}
    /\ acts < MaxActs
    /\ acts' = acts + 1

\* What an act on the files leaves: the prepare's state, and the names.
UnchangedPrepare == UNCHANGED <<phase, listed, stage, early, edb, runs, rnames, names, hvars>>

\* A change of the file's bytes, mode or owner.
Write(i) ==
    /\ Act
    /\ InTree(i)
    /\ ver[i] < MaxV
    /\ ver' = [ver EXCEPT ![i] = @ + 1]
    /\ \E b \in BOOLEAN : old' = [old EXCEPT ![i] = b]
    /\ chg' = [chg EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<src, used, dbv>>
    /\ UnchangedPrepare

Create(p) ==
    /\ Act
    /\ src[p] = None
    /\ \E i \in Inodes \ used :
        /\ src' = [src EXCEPT ![p] = i]
        /\ used' = used \cup {i}
        /\ chg' = [chg EXCEPT ![i] = TRUE]
        /\ \E b \in BOOLEAN : old' = [old EXCEPT ![i] = b]
    /\ UNCHANGED <<ver, dbv>>
    /\ UnchangedPrepare

Delete(p) ==
    /\ Act
    /\ src[p] # None
    /\ src' = [src EXCEPT ![p] = None]
    /\ UNCHANGED <<ver, old, chg, used, dbv>>
    /\ UnchangedPrepare

\* A rename of the file sets its ctime; a file at the target is unlinked.
Rename(p, q) ==
    /\ Act
    /\ p # q
    /\ src[p] # None
    /\ src' = [src EXCEPT ![q] = src[p], ![p] = None]
    /\ chg' = [chg EXCEPT ![src[p]] = TRUE]
    /\ UNCHANGED <<ver, old, used, dbv>>
    /\ UnchangedPrepare

\* A folder renamed onto an empty one: its files change paths and keep their ctimes.
FolderRename(d, e) ==
    /\ Act
    /\ d # e
    /\ \A n \in Names : src[<<e, n>>] = None
    /\ \E n \in Names : src[<<d, n>>] # None
    /\ src' = [p \in Paths |-> IF p[1] = e THEN src[<<d, p[2]>>]
                               ELSE IF p[1] = d THEN None
                               ELSE src[p]]
    /\ UNCHANGED <<ver, old, chg, used, dbv>>
    /\ UnchangedPrepare

\* A folder moved in from outside the trees, onto an empty one: its file keeps its ctime.
FolderIn(d) ==
    /\ Act
    /\ ~InTree(Out)
    /\ \A n \in Names : src[<<d, n>>] = None
    /\ src' = [src EXCEPT ![<<d, 1>>] = Out]
    /\ UNCHANGED <<ver, old, chg, used, dbv>>
    /\ UnchangedPrepare

\* A write of the database through a mapping: no new ctime.
MmapWrite ==
    /\ Act
    /\ dbv < MaxV
    /\ dbv' = dbv + 1
    /\ UNCHANGED <<src, ver, old, chg, used>>
    /\ UnchangedPrepare

\* A project folder made or removed after T0. A name is encoded with loss, so the change may
\* make a name map elsewhere ("c" to 2), unmap it ("c" to 0), or map a new one ("a" to 1). A
\* later act may undo it.
NameChange(k, v) ==
    /\ Act
    /\ names[k] # v
    /\ k = "c" \/ v \in {0, 1}
    /\ names' = [names EXCEPT ![k] = v]
    /\ UNCHANGED <<src, ver, old, chg, used, dbv>>
    /\ UNCHANGED <<phase, listed, stage, early, edb, runs, rnames, hvars>>

-----------------------------------------------------------------------------
(* The prepare. *)

UnchangedAgents == UNCHANGED <<src, ver, old, chg, used, dbv, acts, names>>
UnchangedTrees == UnchangedAgents /\ UNCHANGED hvars

\* The names, read once for every early tree's rewrite.
ReadNames ==
    /\ phase = "prepare"
    /\ rnames = Unread
    /\ rnames' = names
    /\ UNCHANGED <<phase, listed, stage, early, edb, runs>>
    /\ UnchangedTrees

List(p) ==
    /\ phase = "prepare"
    /\ listed[p] = Unlisted
    /\ listed' = [listed EXCEPT ![p] = src[p]]
    /\ stage' = IF Break = "SeenAtListing" /\ src[p] # None
                THEN [stage EXCEPT ![p] = "done"]
                ELSE stage
    /\ UNCHANGED <<phase, early, edb, runs, rnames>>
    /\ UnchangedTrees

\* The clone reads the path as it is now, which may differ from what the listing saw. It may
\* be bad: its bytes differ from what it read.
CloneEarly(p) ==
    /\ phase = "prepare"
    /\ listed[p] \notin {Unlisted, None}
    /\ src[p] # None
    /\ stage[p] = "none"
    /\ \E b \in BOOLEAN :
        early' = [early EXCEPT ![New(p)] = [Clone(src[p], FALSE) EXCEPT !.bad = b]]
    /\ stage' = [stage EXCEPT ![p] = IF Break = "DoneAtClone" THEN "done" ELSE "cloned"]
    /\ UNCHANGED <<phase, listed, edb, runs, rnames>>
    /\ UnchangedTrees

\* The clone and its source, by digest, now. A clone that differs from a source that did not
\* change since T0 is a bad clone, and the prepare refuses. One that differs from a changed
\* source is cloned again under the hold.
Digest(p) ==
    LET e == early[New(p)]
        same == e.ino = src[p] /\ e.v = ver[e.ino] /\ ~e.bad
        bad == e.bad /\ e.ino = src[p] /\ ~chg[e.ino]
    IN /\ phase = "prepare"
       /\ stage[p] = "cloned"
       /\ phase' = IF bad THEN "refused" ELSE phase
       /\ stage' = [stage EXCEPT ![p] = IF same THEN "digested" ELSE IF bad THEN @ ELSE "again"]
       /\ UNCHANGED <<listed, early, edb, runs, rnames>>
       /\ UnchangedTrees

\* A record is per file: "FolderAtFirst" marks the whole folder at its first file.
RewriteEarly(p) ==
    /\ phase = "prepare"
    /\ stage[p] = "digested" \/ (Break = "NoDigest" /\ stage[p] = "cloned")
    /\ rnames # Unread
    /\ early' = [early EXCEPT ![New(p)].old = FALSE, ![New(p)].nm = rnames]
    /\ stage' = [q \in Paths |->
                    IF q = p \/ (Break = "FolderAtFirst" /\ q[1] = p[1] /\ src[q] # None)
                    THEN "done"
                    ELSE stage[q]]
    /\ UNCHANGED <<phase, listed, edb, runs, rnames>>
    /\ UnchangedTrees

DatabaseEarly ==
    /\ phase = "prepare"
    /\ Break = "EarlyDatabase"
    /\ ~edb.there
    /\ edb' = [there |-> TRUE, v |-> dbv, held |-> FALSE]
    /\ UNCHANGED <<phase, listed, stage, early, runs, rnames>>
    /\ UnchangedTrees

\* A prepare run again, after a cut at any step: it removes its own early tree and takes a new
\* T0. "Resume" keeps the old record and the early tree instead.
Restart ==
    /\ phase = "prepare"
    /\ runs = 0
    /\ runs' = 1
    /\ chg' = [i \in Inodes |-> FALSE]
    /\ listed' = [p \in Paths |-> Unlisted]
    /\ IF Break = "Resume"
       THEN UNCHANGED <<stage, early, edb, rnames>>
       ELSE /\ stage' = [p \in Paths |-> "none"]
            /\ early' = [q \in EarlyPaths |-> Absent]
            /\ edb' = NoDatabase
            /\ rnames' = Unread
    /\ UNCHANGED <<phase, src, ver, old, used, dbv, acts, names, hvars>>

-----------------------------------------------------------------------------
(* The hold. The agents are drained while it runs, but a hold may be cut   *)
(* or refused after any of its steps: then a person starts the agents      *)
(* again, the names may change, and a later run holds again. Its steps:    *)
(* the record marks what does not stay, the hold clones it again or        *)
(* removes it, writes the record, then puts each folder in place by        *)
(* rename. The rewrite comes after the last one.                           *)

\* The hold compares the names it reads with the record's, the whole set: a name that maps
\* elsewhere or no more ("changed"), or one added. When they differ, each kept file the early
\* rewrite changed (its two digests differ) is cloned again.
Changed(k) == rnames[k] # 0 /\ rnames[k] # names[k]
Added(k) == rnames[k] = 0 /\ names[k] # 0

Differ ==
    CASE Break = "AddedOnly" -> \E k \in Keys : Added(k)
      [] Break = "ChangedOnly" -> \E k \in Keys : Changed(k)
      [] OTHER -> \E k \in Keys : Changed(k) \/ Added(k)

\* The early rewrite changed a file that held an old path. One that names a project folder
\* holds the old path of the folder's tree, which every early rewrite maps. "OwnPrefix" maps
\* only the file's own tree's paths and the pairs read: a name not read is left.
Rewrote(i) ==
    \/ old[i]
    \/ /\ Refs(i) # {}
       /\ Break # "OwnPrefix" \/ \E k \in Refs(i) : rnames[k] # 0

NamesKeep(p) == Break = "OldNames" \/ ~Differ \/ ~Rewrote(src[p])

Keep(p) ==
    /\ stage[p] = "done"
    /\ src[p] # None
    /\ ~chg[src[p]]
    /\ listed[p] = src[p] \/ Break = "ByPath"
    /\ NamesKeep(p)

\* A file an earlier hold cloned again stays while its inode and ctime are the ones that hold
\* read: here, while the clone holds the inode's bytes as they are now.
FreshKeep(p) ==
    LET e == early[New(p)]
    IN stage[p] = "fresh" /\ e.there /\ e.ino = src[p] /\ e.v = ver[src[p]] /\ ~e.bad

\* Where the hold clones a path's file: under its new folder. "OldName": under its old one.
Target(p) == IF Break = "OldName" THEN p ELSE New(p)

\* What the hold clones again or removes.
Redo ==
    {p \in Paths : \/ src[p] # None /\ ~Keep(p) /\ ~FreshKeep(p)
                   \/ src[p] = None /\ early[New(p)].there /\ Break # "NoRemovals"}

\* A run holds the tree again until its first folder is in place. "HeldOnce": a tree held
\* whole once is never held again. A run that does not hold it reads the names and refuses
\* ("stale") when they are not the last hold's: the files kept as done were rewritten with
\* those. "NamesNotCompared" does not compare them.
HoldStart ==
    LET again == placed = {} /\ ~(Break = "HeldOnce" /\ held)
    IN /\ phase \in {"prepare", "cut"}
       /\ phase' = IF again \/ Break = "NamesNotCompared" \/ names = hnames
                   THEN "hold"
                   ELSE "stale"
       /\ ran' = again
       /\ todo' = IF again THEN Redo ELSE {}
       /\ redo' = todo'
       /\ hstep' = IF again THEN "mark" ELSE "place"
       /\ checked' = {}
       /\ UNCHANGED <<listed, stage, early, edb, runs, rnames, held, placed, seen, hnames,
                      cuts>>
       /\ UnchangedAgents

\* Before its first removal or clone, the hold writes the record with what it redoes marked:
\* a cut then leaves no file counted as done that the hold may have replaced. "RecordAtEnd"
\* writes the record only once the hold is through.
Mark ==
    /\ phase = "hold"
    /\ hstep = "mark"
    /\ hstep' = "clone"
    /\ stage' = IF Break = "RecordAtEnd"
                THEN stage
                ELSE [p \in Paths |-> IF p \notin todo THEN stage[p]
                                      ELSE IF src[p] = None THEN "none" ELSE "again"]
    /\ UNCHANGED <<phase, listed, early, edb, runs, rnames, todo, redo, ran, held, placed,
                   checked, seen, hnames, cuts>>
    /\ UnchangedAgents

\* A clone under the hold is raw: the rewrite step rewrites it once it is in place.
HoldClone(p) ==
    /\ phase = "hold"
    /\ hstep = "clone"
    /\ p \in todo
    /\ early' = IF src[p] = None
                THEN [early EXCEPT ![New(p)] = Absent]
                ELSE [early EXCEPT ![Target(p)] = Clone(src[p], FALSE)]
    /\ todo' = todo \ {p}
    /\ UNCHANGED <<phase, listed, stage, edb, runs, rnames, hstep, redo, ran, held, placed,
                   checked, seen, hnames, cuts>>
    /\ UnchangedAgents

\* A cut, at any step of a hold: the agents run again, with acts of their own.
Cut ==
    /\ phase = "hold"
    /\ cuts < MaxCuts
    /\ cuts' = cuts + 1
    /\ phase' = "cut"
    /\ hstep' = "none"
    /\ acts' = 0
    /\ UNCHANGED <<src, ver, old, chg, used, dbv, names>>
    /\ UNCHANGED <<listed, stage, early, edb, runs, rnames, todo, redo, ran, held, placed,
                   checked, seen, hnames>>

\* A clone cut in half.
HalfClone(p) ==
    /\ phase = "hold"
    /\ hstep = "clone"
    /\ p \in todo
    /\ src[p] # None
    /\ cuts < MaxCuts
    /\ cuts' = cuts + 1
    /\ phase' = "cut"
    /\ hstep' = "none"
    /\ acts' = 0
    /\ early' = [early EXCEPT ![Target(p)] = [Clone(src[p], FALSE) EXCEPT !.bad = TRUE]]
    /\ UNCHANGED <<src, ver, old, chg, used, dbv, names>>
    /\ UNCHANGED <<listed, stage, edb, runs, rnames, todo, redo, ran, held, placed, checked,
                   seen, hnames>>

\* The record written whole, with what the hold saw: each path's inode and version.
Record ==
    /\ phase = "hold"
    /\ hstep = "clone"
    /\ todo = {}
    /\ hstep' = "place"
    /\ stage' = [p \in Paths |-> IF p \notin redo THEN stage[p]
                                 ELSE IF src[p] = None THEN "none" ELSE "fresh"]
    /\ held' = TRUE
    /\ seen' = [p \in Paths |-> [ino |-> src[p], v |-> IF src[p] = None THEN 0 ELSE ver[src[p]]]]
    /\ hnames' = names
    /\ UNCHANGED <<phase, listed, early, edb, runs, rnames, todo, redo, ran, placed, checked,
                   cuts>>
    /\ UnchangedAgents

\* Folder `d`'s old place as the last hold saw it.
Same(d) ==
    \A n \in Names :
        LET p == <<d, n>>
        IN /\ src[p] = seen[p].ino
           /\ src[p] = None \/ ver[src[p]] = seen[p].v

\* Folder `d` goes in by rename, or was in before a cut. A run that did not hold the tree
\* compares the old place with what the hold saw and refuses ("stale") when they differ.
\* "PlacedNotCompared" does not compare.
Place(d) ==
    /\ phase = "hold"
    /\ hstep = "place"
    /\ d \notin checked
    /\ IF ran \/ Break = "PlacedNotCompared" \/ Same(d)
       THEN /\ checked' = checked \cup {d}
            /\ placed' = placed \cup {d}
            /\ UNCHANGED phase
       ELSE /\ phase' = "stale"
            /\ UNCHANGED <<checked, placed>>
    /\ UNCHANGED <<listed, stage, early, edb, runs, rnames, hstep, todo, redo, ran, held, seen,
                   hnames, cuts>>
    /\ UnchangedAgents

\* The source path whose file goes to `q` in the new tree.
Source(q) == CHOOSE p \in Paths : New(p) = q

\* The names the last rewrite takes: those read under the hold. "RewriteWithPrepareNames"
\* takes the prepare's, read at T0.
Rewritten == IF Break = "RewriteWithPrepareNames" /\ rnames # Unread THEN rnames ELSE hnames

\* The rewrite, with the names read under the hold, of each file in place that is not kept as
\* done; and the database, cloned under the hold.
Finish ==
    /\ phase = "hold"
    /\ hstep = "place"
    /\ checked = Dirs
    /\ phase' = "done"
    /\ early' = [q \in EarlyPaths |->
                    IF q \in NewPaths /\ early[q].there /\ stage[Source(q)] # "done"
                    THEN [early[q] EXCEPT !.old = FALSE, !.nm = Rewritten]
                    ELSE early[q]]
    /\ edb' = IF Break = "EarlyDatabase" /\ edb.there
              THEN edb
              ELSE [there |-> TRUE, v |-> dbv, held |-> TRUE]
    /\ UNCHANGED <<listed, stage, runs, rnames, hstep, todo, redo, ran, held, placed, checked,
                   seen, hnames, cuts>>
    /\ UnchangedAgents

Next ==
    \/ \E i \in Inodes : Write(i)
    \/ \E p \in Paths : Create(p) \/ Delete(p) \/ List(p) \/ CloneEarly(p) \/ Digest(p)
                        \/ RewriteEarly(p) \/ HoldClone(p) \/ HalfClone(p)
    \/ \E p, q \in Paths : Rename(p, q)
    \/ \E d, e \in Dirs : FolderRename(d, e)
    \/ \E d \in Dirs : FolderIn(d) \/ Place(d)
    \/ \E k \in Keys, v \in 0..2 : NameChange(k, v)
    \/ MmapWrite \/ DatabaseEarly \/ ReadNames \/ Restart
    \/ HoldStart \/ Mark \/ Record \/ Cut \/ Finish
    \/ (phase \in {"done", "refused", "stale"} /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What the early tree holds once it is renamed into place. *)

\* Each source file is at its new path, with the bytes of the inode there now and no bad clone;
\* no path is left that the source does not have; and the database is the one of the hold.
CopyWhole ==
    phase = "done" =>
        /\ \A p \in Paths :
            IF src[p] = None
            THEN ~early[New(p)].there
            ELSE /\ early[New(p)].there
                 /\ early[New(p)].ino = src[p]
                 /\ early[New(p)].v = ver[src[p]]
                 /\ ~early[New(p)].bad
        /\ \A q \in EarlyPaths \ NewPaths : ~early[q].there
        /\ edb.there /\ edb.v = dbv

\* No file the move placed holds an old path.
RewriteWhole == phase = "done" => \A q \in EarlyPaths : early[q].there => ~early[q].old

NoEarlyDatabase == phase = "done" => edb.held

\* Each name a placed file holds was rewritten as the names are at the hold.
NamesWhole ==
    phase = "done" =>
        \A q \in EarlyPaths :
            early[q].there => \A k \in Refs(early[q].ino) : early[q].nm[k] = names[k]

\* Once a run places, the names read under the hold are the names now: no act runs under it,
\* and a run that did not hold again compared them.
HoldNames == phase = "hold" /\ hstep = "place" => hnames = names

\* A run refuses a stale old place only once a folder of it is in place: before that, every
\* run holds the tree again.
NoNeedlessRefusal == phase = "stale" => placed # {}

=============================================================================
