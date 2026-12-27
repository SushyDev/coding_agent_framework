------------------------------ MODULE HomeMove ------------------------------
(***************************************************************************)
(* The move of a workstation's framework data to the caf user (F-470):    *)
(* `mix caf.move`, run by the operator as root, moves each tree (the       *)
(* framework home and the other trees it names, such as account homes) to  *)
(* its new place, rewrites every stored path, repairs git's worktrees,     *)
(* gives the trees to caf, verifies, and removes what is left at the old   *)
(* place. Each step is idempotent, and its end is written to a journal in  *)
(* the new home, so a run that dies anywhere is started again and goes on  *)
(* from the first step the journal does not hold.                          *)
(*                                                                         *)
(* Models CodingAgentFramework.HomeMove (run/2's steps and their order,    *)
(* the check and the hold at every start, the remove), and                 *)
(* CodingAgentFramework.HomeMove.Encoded (the declared columns and their   *)
(* decoding), CodingAgentFramework.Transcripts.Table (its fold's owner     *)
(* function), CodingAgentFramework.Mailbox.Table (`from_byte`'s owner      *)
(* function), CodingAgentFramework.Stream (the logs it keeps),             *)
(* CodingAgentFramework.HomeMove.Journal (the end of a step written after  *)
(* the step), CodingAgentFramework.HomeMove.Drain (the hold of each        *)
(* home's `home.lock`) and CodingAgentFramework.HomeMove.Files (a move: a  *)
(* rename within one filesystem, else a copy under a partial name,         *)
(* compared, then renamed).                                                *)
(*                                                                         *)
(* A tree is `old` (at its old place only), `partial` (a copy under way:   *)
(* the old whole, a partial copy beside the new place), `both` (the old    *)
(* and a whole copy at the new place), `new` (at the new place only), or   *)
(* `lost` (neither place holds it whole). A rename is atomic. A run that   *)
(* finds a partial copy removes it and copies again, which the spec folds  *)
(* into the copy's end. The rewrite goes over many files, each written     *)
(* whole, so a run that dies in it leaves it `part` done; a later run does *)
(* it again, and a path already rewritten holds no old prefix to rewrite.  *)
(* The repair and the chown are each one idempotent step.                  *)
(*                                                                         *)
(* The rewrite's files and syncs (F-896): a changed text file is written   *)
(* to a temporary beside it, then renamed over it. One sync of the         *)
(* filesystem costs about what one file's own costs, so the files go in    *)
(* batches of at most MaxBatch (and, in the code, a number of bytes): each *)
(* batch writes its temporaries, syncs, renames them all, and syncs again. *)
(* A power loss (PowerLoss) loses what was not synced: a temporary's bytes *)
(* and a rename. So a name is never given bytes that are not durable (a    *)
(* rename after its sync: RenameBeforeSync breaks it), and a lost rename   *)
(* leaves the old file with its temporary beside it. The next run first    *)
(* removes every temporary (StraysKept: not), then rewrites what is still  *)
(* old: files new and old after a loss, and temporaries, are all taken.    *)
(* A temporary is made new, never opened over one that is there. A first   *)
(* run has no strays to remove: the rewrite writes a durable `begun`       *)
(* record before its first temporary, and only a run that finds it         *)
(* sweeps. The last sync comes after the databases are written and before  *)
(* the rewrite's end is journaled.                                         *)
(*                                                                         *)
(* A copy across filesystems is durable only once synced (F-896): the move *)
(* copies under the partial name, compares, syncs the target filesystem,   *)
(* and only then renames the copy into place (CopyUnsynced: no sync;       *)
(* CopyRenamedFirst: the rename before the sync). A rename can be durable  *)
(* while the bytes are not, so a power loss after an early rename may      *)
(* leave a `torn` tree: the old whole and a copy at the new name that is   *)
(* not. The move refuses a copy that differs, so a run never ends there.   *)
(*                                                                         *)
(* Hard links (F-601): a checkout cloned from a local path shares git's    *)
(* objects by hard links, maybe with a folder outside the trees, and the   *)
(* chown leaves a file another name links to alone. So the repair also     *)
(* repacks each checkout that has them, which gives each object one name.  *)
(* The verify reads every entry's owner: another hard-linked file, which   *)
(* no repack reaches, refuses it until the operator gives it to caf by     *)
(* hand (OwnByHand).                                                       *)
(*                                                                         *)
(* The hold: a run takes both homes' `home.lock` at its check and keeps    *)
(* it to its end; a run that dies gives it back with its process. An app   *)
(* takes the same lock to start, so the tree cannot start (Wake) under a   *)
(* run. The lock is an inode's, and follows it through the move's rename.  *)
(* The check also runs at every start, not once: between two runs, the    *)
(* operator may start the tree again, and a run that skipped the check     *)
(* would then move a home under a live agent.                              *)
(*                                                                         *)
(* A write at the old place (WriteOld) is anything made there after the    *)
(* tree moved: the hold stops apps, not the operator or another program.   *)
(* The remove deletes only what the journal records as copied, and only    *)
(* while it is as it was copied; anything else at the old place refuses   *)
(* the remove, by name, until the operator deals with it (Clear).          *)
(*                                                                         *)
(* The removal's proof (F-910): before a tree's first clone, the move      *)
(* lists its old place (each entry's path, inode, ctime, size and type),   *)
(* syncs the old filesystem, and only then clones. The removal walks       *)
(* the old place again and refuses it if any entry is new, gone or         *)
(* differs. The kernel moves a file's ctime when a write makes a clean     *)
(* page writable, not on every write: a program that keeps a shared        *)
(* writable mapping of a file (`stealth`) writes to a page already         *)
(* dirty without moving it, and that write is `hidden`. A sync writes      *)
(* the page back and protects it, so its next write moves ctime again:     *)
(* the sync between the list and the clone (ListUnsynced: none) leaves     *)
(* no hidden write after the copy. That was measured on btrfs only,        *)
(* so the ctime proof is taken only on a filesystem in an allowed list     *)
(* (btrfs), and any other keeps the digest of the old place against        *)
(* the copy's print (CtimeAnyFs: the ctime proof on any filesystem;        *)
(* tmpfs has no writeback). A changed entry never gets its listed ctime    *)
(* back, so once the operator has dealt with what the removal refused,     *)
(* the next run proves that tree by its digest. The removal trusts the     *)
(* verify the journal holds and does not scan the trees again. The list    *)
(* and its compare are CodingAgentFramework.HomeMove.Listing.              *)
(*                                                                         *)
(* Entries on another device (F-910): the copy skips an entry on another   *)
(* device than its tree (a mount, a btrfs subvolume), and so do the digest *)
(* and the list. Such an entry (`apart`) refuses the remove by name before *)
(* anything is deleted, until the operator deals with it (Clear), and the  *)
(* delete never enters another device (RemoveApart: it is deleted with the *)
(* rest, though it was never copied). The check before a first run refuses *)
(* a tree that holds such an entry, unless the plan names it as left out   *)
(* (F-939, `LeftOut`; MoveApart: the move leaves it behind unnamed).       *)
(*                                                                         *)
(* Encoded values (F-815): a stored value may hold a path inside an        *)
(* encoding a text search cannot read (an Erlang term, its base64). Each   *)
(* such column is declared, with how to decode it. A value that cannot be  *)
(* decoded, or an undeclared table or column holding the old prefix in any *)
(* form, is `opaque`: the check refuses it before anything changes, until  *)
(* it is declared (Declare). The verify decodes the same way.              *)
(*                                                                         *)
(* Checkouts (F-907): the repair runs git in each checkout it finds, and   *)
(* git refuses a `.git` folder that is no repository (`bare`). A first     *)
(* run checks every checkout with git before its first step, so such a     *)
(* folder refuses the move before anything changes, until the operator     *)
(* mends it (Mend). A run that goes on from the journal finds them moved   *)
(* already, and the first run checked them.                                *)
(*                                                                         *)
(* Kept files and offsets (F-815): a log a part reads by byte offset with  *)
(* nothing to tell that its bytes moved (Stream's event logs) is never     *)
(* rewritten: its owner names it, the rewrite skips it and journals it as  *)
(* kept (`listed`), and the verify allows the old prefix only in a kept    *)
(* file the journal records. A file that is rewritten moves its bytes      *)
(* (`shifted`), so a stored offset into it is no longer to be trusted      *)
(* (`trusted`): the rewrite runs the owner's function on each such stored  *)
(* value (a transcript's fold), which makes the next read take the file as *)
(* rewritten, whatever the lengths.                                        *)
(*                                                                         *)
(* The short stop (F-911): the hold ends once what the app reads the       *)
(* moment it starts is proven, not after the verify and the remove, which  *)
(* walk every file. The first call proves (`prove`) the framework's        *)
(* databases, git and the agents' working folders (`unproven`: one of them *)
(* is wrong in a way no step mends, until the operator mends it: Settle),  *)
(* then renames each old place a copy left to `<old>.caf-moved` (`seal`,   *)
(* `sealed`), and ends: it lets go of the hold, and the app may start. A   *)
(* second call, which takes no hold, verifies and removes while agents     *)
(* run. Something that still writes an old path after the seal does not    *)
(* reach the renamed place: it makes the old place again (`remade`). The   *)
(* seal and the remove each refuse it by name, until the operator deals    *)
(* with it (Clear). Breaks: LetGoEarly (the hold ends before the seal),    *)
(* StartUnproven (the seal and the start without a passed prove),          *)
(* RemoveBeforeVerify (the remove while the verify is under way),          *)
(* RemadeOld (a second run's seal takes a renamed place as done though the *)
(* old place was made again) and RemoveRemade (the remove does not look    *)
(* for a remade old place).                                                *)
(*                                                                         *)
(* Fairness: the operator starts the tool again, drains the tree and deals *)
(* with what the remove refused; each step of a run goes on.               *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_HomeMove_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Break,  \* "none", or the guard removed (see Breaks)
    LeftOut, \* the trees whose entry on another device the plan leaves out (F-939)
    Unproven \* TRUE: a value the app reads the moment it starts is wrong at first (F-911)

Breaks == {
    "none",
    "JournalFirst",     \* a step's end is written to the journal before the step is done
    "RemoveUnverified", \* the old place is removed before a verify passed
    "CheckOnce",        \* the check runs only on the first start, not on each resume
    "NoHold",           \* the run checks the lock and lets it go, not holding it to its end
    "RemoveBlind",      \* the remove deletes the old place whole, a later write in it included
    "NoRepack",         \* the repair does not repack: hard-linked objects keep their old owner
    "VerifyBlind",      \* the verify reads that the chown ran, not each entry's owner
    "CheckOpaque",      \* the check lets a value it cannot read or an undeclared column through
    "KeptUnjournaled",  \* a kept file is skipped by the owner's list, never journaled
    "OffsetTrusted",    \* the rewrite leaves a stored offset into a rewritten file trusted
    "RenameBeforeSync", \* a batch renames its temporaries before the sync that makes them durable
    "StraysKept",       \* a run does not remove the temporaries a run before it left
    "CopyUnsynced",     \* a copy across filesystems is journaled without a sync of its bytes
    "CopyRenamedFirst", \* a copy is renamed into place before the sync of its bytes
    "CheckGitLate",     \* the check leaves the checkouts to the repair, after the copy
    "ListUnsynced",     \* the old place is listed and cloned with no sync between
    "CtimeAnyFs",       \* the removal takes the ctime proof on a filesystem not in the allowed list
    "RemoveApart",      \* the remove deletes an old place with an entry the copy never copied
    "MoveApart",        \* the check lets a tree through whose entry on another device the plan
                        \* does not name, so the move leaves it behind
    "LetGoEarly",       \* the run lets go of the hold after the prove, before the seal
    "StartUnproven",    \* the prove passes what the app reads at once without reading it
    "RemoveBeforeVerify", \* the remove runs while the verify is under way
    "RemadeOld",        \* a run's seal takes a renamed place as done, an old place made again
                        \* beside it
    "RemoveRemade"      \* the remove does not look for an old place made again
}

ASSUME Break \in Breaks
ASSUME Unproven \in BOOLEAN

Trees == {"t1", "t2"}
ASSUME LeftOut \subseteq Trees
MaxCrash == 2
MaxWake == 1
MaxWrite == 1

\* The text files the rewrite changes, and how many temporaries one batch may hold.
Files == {"f1", "f2", "f3"}
MaxBatch == 2

\* The steps, in order. "check" is not one: it runs at every start and is never journaled,
\* except under CheckOnce. The first call does the steps up to "seal" under the hold; a second
\* call does the rest while agents run.
Order == <<"move_t1", "move_t2", "rewrite", "repair", "chown", "prove", "seal", "verify",
           "remove">>
Steps == {Order[i] : i \in 1..Len(Order)}
Held == {"move_t1", "move_t2", "rewrite", "repair", "chown", "prove", "seal"}
MoveOf == [t \in Trees |-> IF t = "t1" THEN "move_t1" ELSE "move_t2"]

Places == {"old", "partial", "both", "new", "lost", "torn"}

VARIABLES
    fs,       \* t -> "same" (old and new place on one filesystem) or "cross"
    loc,      \* t -> one of Places
    rw,       \* the rewrite: "no", "part" or "yes"
    fixed,    \* git's worktrees repaired
    linked,   \* the files another name links to: git's "objects", or "other" files
    owned,    \* the chown: "no", "part" (it left a hard-linked file alone) or "yes"
    journal,  \* the steps whose end the journal holds (and "check" under CheckOnce)
    pc,       \* "idle" (no run), "check", or the step the run does
    held,     \* the run holds both homes' `home.lock`
    live,     \* an agent, service or job runs under the trees
    extra,    \* t -> something was written at t's old place after it moved
    lostWrite,\* the remove deleted such a write
    crashes,  \* how many runs died
    wakes,    \* how many times the operator started the tree again
    writes,   \* how many writes at an old place
    opaque,   \* a value the move cannot read, or an undeclared column, holds the old prefix
    listed,   \* the journal records the kept files, which hold the old prefix
    shifted,  \* a rewritten file's bytes moved
    trusted,  \* a stored offset into a rewritten file is taken as good
    bare,     \* a checkout git cannot read: a `.git` folder that is no repository
    at,       \* f -> what f's name holds: "old", "new", "torn" (new bytes not yet durable),
              \* or "lost" (a power loss took a torn file's bytes)
    tmp,      \* f -> f's temporary: "none", "dirty" (not synced) or "durable"
    firm,     \* f -> f's last rename is durable
    batch,    \* the files of the batch under way
    phase,    \* the batch's phase: "idle", "write" or "rename"
    swept,    \* this run removed the temporaries a run before it left
    begun,    \* the journal's durable record that a run began the rewrite
    synced,   \* t -> t's copy's bytes are durable (a tree not under copy: TRUE)
    fstype,   \* t -> the type of t's old filesystem: "btrfs", or "other" (not in the allowed list)
    listing,  \* t -> the list of t's old place: "none", "listed", or "synced" (the sync after it)
    stealth,  \* t -> a program keeps a shared writable mapping of a file at t's old place, its
              \* page dirty: a write through it does not move ctime
    hidden,   \* t -> the write at t's old place went through such a mapping: its ctime did not move
    proof,    \* t -> what the removal proves t's old place unchanged by: "ctime" or "digest"
    apart,    \* t -> t's old place holds an entry on another device (a mount, a btrfs
              \* subvolume), which the copy does not copy
    lostApart, \* the remove deleted such an entry: it was never copied
    movedApart,\* a tree was moved with an entry on another device the plan does not name
    unproven, \* a value the app reads the moment it starts is wrong (F-911)
    sealed,   \* t -> t's old place, which a copy left, is renamed to `<old>.caf-moved`
    remade    \* t -> something made t's old place again after the seal

enc == <<opaque, listed, shifted, trusted, bare>>

files == <<at, tmp, firm, batch, phase, swept, begun, synced>>

\* The removal's proofs, and (F-911) the prove and the seal.
proofs == <<fstype, listing, stealth, hidden, proof, apart, lostApart, movedApart, unproven,
            sealed, remade>>

vars == <<fs, loc, rw, fixed, linked, owned, journal, pc, held, live, extra, lostWrite, crashes,
          wakes, writes, enc, files, proofs>>

Moved(t) == loc[t] \in {"both", "new"}

\* Every tree is whole at its new place, every path rewritten but in the kept files the journal
\* records, git repaired, the trees owned.
Whole ==
    /\ \A t \in Trees : Moved(t)
    /\ rw = "yes"
    /\ listed
    /\ fixed
    /\ owned = "yes"

\* What the verify finds whole. VerifyBlind: it reads that the chown ran, not each owner.
Verified ==
    IF Break = "VerifyBlind"
    THEN /\ \A t \in Trees : Moved(t)
         /\ rw = "yes"
         /\ listed
         /\ fixed
         /\ owned # "no"
    ELSE IF Break = "KeptUnjournaled"
    \* The verify skips the owner's kept files by their names, not by the journal.
    THEN /\ \A t \in Trees : Moved(t)
         /\ rw = "yes"
         /\ fixed
         /\ owned = "yes"
    ELSE Whole

\* What each step's end means, as the files show it.
Holds(s) ==
    CASE s = "rewrite" -> rw = "yes" /\ \A f \in Files : at[f] = "new" /\ tmp[f] = "none"
      [] s = "repair" -> fixed
      [] s = "chown" -> owned # "no"
      [] s = "prove" -> (\A t \in Trees : Moved(t)) /\ rw = "yes" /\ fixed /\ ~unproven
      [] s = "seal" -> \A t \in Trees : loc[t] = "both" => sealed[t]
      [] s = "verify" -> Whole
      [] s = "remove" -> \A t \in Trees : loc[t] = "new" /\ ~extra[t]
      [] OTHER -> \E t \in Trees : s = MoveOf[t] /\ Moved(t)

\* The first step the journal does not hold, or "done".
NextStep(j) ==
    IF \E i \in 1..Len(Order) : Order[i] \notin j
    THEN Order[CHOOSE i \in 1..Len(Order) :
                Order[i] \notin j /\ \A k \in 1..(i - 1) : Order[k] \in j]
    ELSE "done"

Finished == "remove" \in journal

\* What the step's own check finds: the verify's is `Verified`.
Passes(s) ==
    CASE s = "verify" -> Verified
      \* A copy's end needs its sync too: the files show a copy whole before it is durable.
      [] \E t \in Trees : s = MoveOf[t] ->
            Holds(s) /\ (synced[CHOOSE t \in Trees : s = MoveOf[t]] \/ Break = "CopyUnsynced")
      [] s = "prove" ->
            IF Break = "StartUnproven"
            THEN (\A t \in Trees : Moved(t)) /\ rw = "yes" /\ fixed
            ELSE Holds(s)
      \* An old place made again beside a renamed one refuses the seal by name.
      [] s = "seal" -> Holds(s) /\ (Break = "RemadeOld" \/ \A t \in Trees : ~remade[t])
      [] OTHER -> Holds(s)

\* A step that reads, finds what it reads wrong, and refuses: the run ends with the journal as it
\* was. The seal refuses only once its renames are done.
Refused(s) ==
    \/ s \in {"prove", "verify"} /\ ~Passes(s)
    \/ s = "seal" /\ Holds(s) /\ ~Passes(s)

\* The run ends: its process lets go of the locks.
End == /\ pc' = "idle"
       /\ held' = FALSE

-----------------------------------------------------------------------------

Init ==
    /\ fs \in [Trees -> {"same", "cross"}]
    /\ loc = [t \in Trees |-> "old"]
    /\ rw = "no"
    /\ fixed = FALSE
    /\ linked \in SUBSET {"objects", "other"}
    /\ owned = "no"
    /\ journal = {}
    /\ pc = "idle"
    /\ held = FALSE
    /\ live = FALSE
    /\ extra = [t \in Trees |-> FALSE]
    /\ lostWrite = FALSE
    /\ crashes = 0
    /\ wakes = 0
    /\ writes = 0
    /\ opaque \in BOOLEAN
    /\ listed = FALSE
    /\ shifted = FALSE
    /\ trusted = TRUE
    /\ bare \in BOOLEAN
    /\ at = [f \in Files |-> "old"]
    /\ tmp = [f \in Files |-> "none"]
    /\ firm = [f \in Files |-> TRUE]
    /\ batch = {}
    /\ phase = "idle"
    /\ swept = FALSE
    /\ begun = FALSE
    /\ synced = [t \in Trees |-> TRUE]
    \* The filesystem's type and a mapping matter only where the old place stays: across.
    /\ fstype \in [Trees -> {"btrfs", "other"}]
    /\ stealth \in [Trees -> BOOLEAN]
    /\ \A t \in Trees : fs[t] = "same" => fstype[t] = "btrfs" /\ ~stealth[t]
    /\ listing = [t \in Trees |-> "none"]
    /\ hidden = [t \in Trees |-> FALSE]
    /\ proof = [t \in Trees |-> IF fstype[t] = "btrfs" \/ Break = "CtimeAnyFs"
                                THEN "ctime" ELSE "digest"]
    /\ apart \in [Trees -> BOOLEAN]
    /\ \A t \in Trees : fs[t] = "same" => ~apart[t]
    /\ lostApart = FALSE
    /\ \A t \in LeftOut : apart[t]
    /\ movedApart = FALSE
    /\ unproven = Unproven
    /\ sealed = [t \in Trees |-> FALSE]
    /\ remade = [t \in Trees |-> FALSE]

\* The operator runs `mix caf.move --apply`.
Start ==
    /\ pc = "idle"
    /\ pc' = "check"
    /\ UNCHANGED files
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, held, live, extra, lostWrite,
                   crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* The check: the run takes both homes' locks, which a live tree holds, the tree is drained, and
\* every stored value is readable. On a first run, git reads every checkout too. Refused
\* otherwise, having changed nothing. Under CheckOnce, a journal that holds "check" skips it;
\* under NoHold, the locks are given back at once; under CheckOpaque, a value it cannot read goes
\* through; under CheckGitLate, a checkout git cannot read goes through. On a first run, a tree
\* with an entry on another device the plan does not name refuses it too (MoveApart: through).
\* Once the journal holds the seal, the call is the second one: it takes no hold, and agents run.
Check ==
    /\ pc = "check"
    /\ IF "seal" \in journal
       THEN /\ IF NextStep(journal) = "done"
               THEN End
               ELSE pc' = NextStep(journal) /\ held' = FALSE
            /\ UNCHANGED journal
       ELSE IF \/ live /\ ~(Break = "CheckOnce" /\ "check" \in journal)
               \/ opaque /\ Break # "CheckOpaque"
               \/ bare /\ journal \cap Steps = {} /\ Break # "CheckGitLate"
               \/ /\ \E t \in Trees : apart[t] /\ t \notin LeftOut
                  /\ journal \cap Steps = {} /\ Break # "MoveApart"
            THEN /\ End
                 /\ UNCHANGED journal
            ELSE /\ journal' = IF Break = "CheckOnce" THEN journal \cup {"check"} ELSE journal
                 /\ IF NextStep(journal) = "done"
                    THEN End
                    ELSE /\ pc' = NextStep(journal)
                         /\ held' = (Break # "NoHold")
    /\ UNCHANGED files
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, live, extra, lostWrite, crashes, wakes,
                   writes>>
    /\ UNCHANGED proofs

\* A move's work: a rename within one filesystem, else a copy under a partial name, then (once
\* compared with the old and synced on the target filesystem) renamed into place, which the
\* step syncs in the parent folder. CopyUnsynced: no sync of the bytes; CopyRenamedFirst: the
\* sync after the rename. A torn tree enables no move: the move refuses it.
\*
\* Before the first clone, the old place is listed, then its filesystem synced (ListUnsynced:
\* no sync). The sync writes back every dirty page and protects it where writeback does that
\* (btrfs, measured), so no mapping writes without moving ctime after it; tmpfs has no writeback.
\* The list is durable before the clone begins, and a run that copies again keeps it: its
\* sync still came before every clone.
Move(t) ==
    /\ pc = MoveOf[t]
    /\ \/ /\ loc[t] = "old" /\ fs[t] = "same"
          /\ loc' = [loc EXCEPT ![t] = "new"]
          /\ UNCHANGED <<synced, listing, stealth>>
       \/ /\ loc[t] = "old" /\ fs[t] = "cross" /\ listing[t] = "none"
          /\ listing' = [listing EXCEPT ![t] = "listed"]
          /\ UNCHANGED <<loc, synced, stealth>>
       \/ /\ loc[t] = "old" /\ fs[t] = "cross" /\ listing[t] = "listed"
          /\ Break # "ListUnsynced"
          /\ listing' = [listing EXCEPT ![t] = "synced"]
          /\ stealth' = IF fstype[t] = "btrfs" THEN [stealth EXCEPT ![t] = FALSE] ELSE stealth
          /\ UNCHANGED <<loc, synced>>
       \/ /\ loc[t] = "old" /\ fs[t] = "cross"
          /\ listing[t] = IF Break = "ListUnsynced" THEN "listed" ELSE "synced"
          /\ loc' = [loc EXCEPT ![t] = "partial"]
          /\ synced' = [synced EXCEPT ![t] = FALSE]
          /\ UNCHANGED <<listing, stealth>>
       \/ /\ loc[t] = IF Break = "CopyRenamedFirst" THEN "both" ELSE "partial"
          /\ ~synced[t] /\ Break # "CopyUnsynced"
          /\ synced' = [synced EXCEPT ![t] = TRUE]
          /\ UNCHANGED <<loc, listing, stealth>>
       \/ /\ loc[t] = "partial"
          /\ synced[t] \/ Break \in {"CopyUnsynced", "CopyRenamedFirst"}
          /\ loc' = [loc EXCEPT ![t] = "both"]
          /\ UNCHANGED <<synced, listing, stealth>>
    /\ movedApart' = (movedApart \/ (apart[t] /\ t \notin LeftOut))
    /\ UNCHANGED <<at, tmp, firm, batch, phase, swept, begun, fstype, hidden, proof, apart,
                   lostApart, unproven, sealed, remade>>
    /\ UNCHANGED <<enc, fs, rw, fixed, linked, owned, journal, pc, held, live, extra, lostWrite,
                   crashes, wakes, writes>>

\* The rewrite, first in each run: it removes every temporary a run before it left
\* (StraysKept: not), journals the kept files (KeptUnjournaled: not), and syncs once; a first
\* run, which finds no `begun` record, has none to remove and writes the record. The sync
\* makes the removals durable, and any rename a run that died left unsynced: a power loss could
\* otherwise undo that rename, and its temporary would stand beside a later batch's.
Sweep ==
    /\ pc = "rewrite"
    /\ ~swept
    /\ swept' = TRUE
    /\ begun' = TRUE
    /\ IF begun
       THEN /\ tmp' = IF Break = "StraysKept" THEN tmp ELSE [f \in Files |-> "none"]
            /\ at' = [f \in Files |-> IF at[f] = "torn" THEN "new" ELSE at[f]]
            /\ firm' = [f \in Files |-> TRUE]
       ELSE UNCHANGED <<tmp, at, firm>>
    /\ listed' = (listed \/ Break # "KeptUnjournaled")
    /\ UNCHANGED synced
    /\ UNCHANGED <<batch, phase, opaque, shifted, trusted, bare, fs, loc, rw, fixed, linked, owned,
                   journal, pc, held, live, extra, lostWrite, crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* A batch: some files still old, at most MaxBatch.
Begin(b) ==
    /\ pc = "rewrite"
    /\ swept
    /\ phase = "idle"
    /\ b # {}
    /\ Cardinality(b) <= MaxBatch
    /\ \A f \in b : at[f] = "old"
    /\ batch' = b
    /\ phase' = "write"
    /\ rw' = "part"
    /\ UNCHANGED <<begun, synced>>
    /\ UNCHANGED <<at, tmp, firm, swept, enc, fs, loc, fixed, linked, owned, journal, pc, held,
                   live, extra, lostWrite, crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* A temporary is made new: a file whose temporary is there is not written.
Write(f) ==
    /\ pc = "rewrite"
    /\ phase = "write"
    /\ f \in batch
    /\ tmp[f] = "none"
    /\ tmp' = [tmp EXCEPT ![f] = "dirty"]
    /\ UNCHANGED <<begun, synced>>
    /\ UNCHANGED <<at, firm, batch, phase, swept, enc, fs, loc, rw, fixed, linked, owned, journal,
                   pc, held, live, extra, lostWrite, crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* One sync once every temporary of the batch is written (RenameBeforeSync: no sync).
SyncTemps ==
    /\ pc = "rewrite"
    /\ phase = "write"
    /\ \A f \in batch : tmp[f] # "none"
    /\ tmp' = IF Break = "RenameBeforeSync" THEN tmp
              ELSE [f \in Files |-> IF f \in batch THEN "durable" ELSE tmp[f]]
    /\ phase' = "rename"
    /\ UNCHANGED <<begun, synced>>
    /\ UNCHANGED <<at, firm, batch, swept, enc, fs, loc, rw, fixed, linked, owned, journal, pc,
                   held, live, extra, lostWrite, crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* A temporary renamed over its file: the file's bytes moved, and the rename is not yet durable.
Rename(f) ==
    /\ pc = "rewrite"
    /\ phase = "rename"
    /\ f \in batch
    /\ tmp[f] # "none"
    /\ at' = [at EXCEPT ![f] = IF tmp[f] = "durable" THEN "new" ELSE "torn"]
    /\ tmp' = [tmp EXCEPT ![f] = "none"]
    /\ firm' = [firm EXCEPT ![f] = FALSE]
    /\ shifted' = TRUE
    /\ UNCHANGED <<begun, synced>>
    /\ UNCHANGED <<batch, phase, swept, opaque, listed, trusted, bare, fs, loc, rw, fixed, linked,
                   owned, journal, pc, held, live, extra, lostWrite, crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* One sync once every file of the batch is renamed: the renames, and any bytes, are durable.
SyncRenames ==
    /\ pc = "rewrite"
    /\ phase = "rename"
    /\ \A f \in batch : tmp[f] = "none"
    /\ at' = [f \in Files |-> IF at[f] = "torn" THEN "new" ELSE at[f]]
    /\ firm' = [f \in Files |-> TRUE]
    /\ batch' = {}
    /\ phase' = "idle"
    /\ UNCHANGED <<begun, synced>>
    /\ UNCHANGED <<tmp, swept, enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, live,
                   extra, lostWrite, crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* The rewrite ends once no file is old and no batch is under way, with one more sync: a run
\* that died after a batch's renames left them for this one, which renames nothing of them. It
\* has run the owner's function on every stored offset into a rewritten file (OffsetTrusted:
\* not), which a crash before it leaves for the next run.
RewriteEnd ==
    /\ pc = "rewrite"
    /\ swept
    /\ phase = "idle"
    /\ rw # "yes"
    /\ \A f \in Files : at[f] = "new"
    /\ rw' = "yes"
    /\ firm' = [f \in Files |-> TRUE]
    /\ trusted' = IF Break # "OffsetTrusted" THEN FALSE ELSE trusted
    /\ UNCHANGED <<begun, synced>>
    /\ UNCHANGED <<at, tmp, batch, phase, swept, opaque, listed, shifted, bare, fs, loc, fixed,
                   linked, owned, journal, pc, held, live, extra, lostWrite, crashes, wakes,
                   writes>>
    /\ UNCHANGED proofs

Rewrite ==
    \/ Sweep \/ SyncTemps \/ SyncRenames \/ RewriteEnd
    \/ \E b \in SUBSET Files : Begin(b)
    \/ \E f \in Files : Write(f) \/ Rename(f)

\* `git worktree repair`, and a repack of each checkout whose objects are hard-linked (NoRepack:
\* no repack), in one idempotent step. git refuses a checkout that is no repository, and the run
\* ends with the journal as it was.
Repair ==
    /\ pc = "repair"
    /\ ~fixed
    /\ IF bare
       THEN /\ End
            /\ UNCHANGED <<fixed, linked>>
       ELSE /\ fixed' = TRUE
            /\ linked' = IF Break = "NoRepack" THEN linked ELSE linked \ {"objects"}
            /\ UNCHANGED <<pc, held>>
    /\ UNCHANGED files
    /\ UNCHANGED <<enc, fs, loc, rw, owned, journal, live, extra, lostWrite, crashes, wakes,
                   writes>>
    /\ UNCHANGED proofs

\* The seal renames a copied tree's old place to `<old>.caf-moved`, on its own filesystem, and
\* syncs its parent folder. A tree moved by a rename left no old place to rename.
Seal(t) ==
    /\ pc = "seal"
    /\ loc[t] = "both"
    /\ ~sealed[t]
    /\ sealed' = [sealed EXCEPT ![t] = TRUE]
    /\ UNCHANGED files
    /\ UNCHANGED <<fstype, listing, stealth, hidden, proof, apart, lostApart, movedApart, unproven,
                   remade>>
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, live, extra,
                   lostWrite, crashes, wakes, writes>>

\* The chown leaves a file another name links to alone.
Chown ==
    /\ pc = "chown"
    /\ owned = "no"
    /\ owned' = IF linked = {} THEN "yes" ELSE "part"
    /\ UNCHANGED files
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, journal, pc, held, live, extra, lostWrite,
                   crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* The remove, once the journal holds a passed verify: it does not scan the trees again. The old
\* place of a tree copied across filesystems is deleted while it is as it was copied; a write
\* made there since refuses the remove, and the run ends with the journal as it was
\* (RemoveBlind: deleted with the rest). The ctime proof sees a write whose ctime moved, the
\* digest any write. A rename left no old place, but a write may make one again. An entry on
\* another device, which the copy skipped, refuses the remove by name too (RemoveApart: it is
\* deleted with the rest, never copied); the delete itself never enters another device.
\* An old place made again after the seal refuses the remove by name too (RemoveRemade: the
\* renamed place is removed though something still writes the old path); the remove leaves it.
\* RemoveUnverified: at any step; RemoveBeforeVerify: while the verify is under way.
Remove(t) ==
    /\ CASE Break = "RemoveUnverified" -> pc \notin {"idle", "check"}
         [] Break = "RemoveBeforeVerify" -> pc \in {"verify", "remove"}
         [] OTHER -> pc = "remove"
    /\ loc[t] \in {"partial", "both"} \/ extra[t] \/ remade[t]
    /\ IF \/ extra[t] /\ Break # "RemoveBlind" /\ (proof[t] = "digest" \/ ~hidden[t])
          \/ apart[t] /\ Break # "RemoveApart"
          \/ remade[t] /\ Break # "RemoveRemade"
       THEN /\ End
            /\ UNCHANGED files
            /\ UNCHANGED <<enc, loc, extra, lostWrite, hidden, apart, lostApart,
                           movedApart>>
       ELSE /\ loc' = [loc EXCEPT ![t] = CASE loc[t] = "both" -> "new"
                                           [] loc[t] = "partial" -> "lost"
                                           [] OTHER -> loc[t]]
            /\ extra' = [extra EXCEPT ![t] = FALSE]
            /\ hidden' = [hidden EXCEPT ![t] = FALSE]
            /\ lostWrite' = (lostWrite \/ extra[t])
            /\ apart' = [apart EXCEPT ![t] = FALSE]
            /\ lostApart' = (lostApart \/ apart[t])
            /\ UNCHANGED movedApart
            /\ UNCHANGED files
            /\ UNCHANGED <<enc, pc, held>>
    /\ UNCHANGED files
    /\ UNCHANGED <<fstype, listing, stealth, proof, unproven, sealed, remade>>
    /\ UNCHANGED <<enc, fs, rw, fixed, linked, owned, journal, live, crashes, wakes, writes>>

\* A step whose work is done writes its end to the journal, and the run goes on to the next
\* (JournalFirst: written before the work). The prove, the seal and the verify that find what
\* they read wrong are refused, and the run ends with the journal as it was. The seal is the
\* first call's last step: the run ends and lets go of the hold (LetGoEarly: it lets go once the
\* prove passed, before the seal).
Mark ==
    /\ pc \in Steps
    /\ IF Passes(pc) \/ (Break = "JournalFirst" /\ pc \notin {"prove", "verify"})
       THEN /\ journal' = journal \cup {pc}
            /\ IF NextStep(journal') = "done" \/ pc = "seal"
               THEN End
               ELSE /\ pc' = NextStep(journal')
                    /\ held' = (held /\ ~(Break = "LetGoEarly" /\ pc = "prove"))
       ELSE /\ Refused(pc)
            /\ End
            /\ UNCHANGED journal
    /\ UNCHANGED files
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, live, extra, lostWrite, crashes, wakes,
                   writes>>
    /\ UNCHANGED proofs

\* The run dies anywhere: what it wrote stays, a partial copy and a rewrite half done included,
\* in the page cache if not yet synced.
Crash ==
    /\ pc # "idle"
    /\ crashes < MaxCrash
    /\ End
    /\ crashes' = crashes + 1
    /\ batch' = {}
    /\ phase' = "idle"
    /\ swept' = FALSE
    /\ UNCHANGED <<begun, synced>>
    /\ UNCHANGED <<at, tmp, firm, enc, fs, loc, rw, fixed, linked, owned, journal, live, extra,
                   lostWrite, wakes, writes>>
    /\ UNCHANGED proofs

\* The host loses power, in a run or after one: what was not synced is lost. A temporary's bytes
\* become garbage, a stray for the next run; a torn file's bytes are lost; and each rename not
\* yet durable may be undone, which gives the old file back with its temporary beside it. A copy
\* whose bytes are not yet synced stays to be copied again; renamed into place, it goes back to
\* partial or is torn, as the rename is durable or not, and is lost if its old place is gone.
PowerLoss ==
    /\ crashes < MaxCrash
    /\ \E torn \in SUBSET {t \in Trees : loc[t] = "both" /\ ~synced[t]} :
          loc' = [t \in Trees |-> IF synced[t] THEN loc[t]
                                  ELSE CASE t \in torn -> "torn"
                                         [] loc[t] = "both" -> "partial"
                                         [] loc[t] = "new" -> "lost"
                                         [] OTHER -> loc[t]]
    /\ UNCHANGED synced
    /\ \E back \in SUBSET {f \in Files : at[f] \in {"new", "torn"} /\ ~firm[f]} :
          /\ at' = [f \in Files |-> IF f \in back THEN "old"
                                    ELSE IF at[f] = "torn" THEN "lost" ELSE at[f]]
          /\ tmp' = [f \in Files |-> IF f \in back
                                     THEN (IF at[f] = "new" THEN "durable" ELSE "dirty")
                                     ELSE tmp[f]]
    /\ firm' = [f \in Files |-> TRUE]
    /\ crashes' = crashes + 1
    /\ batch' = {}
    /\ phase' = "idle"
    /\ swept' = FALSE
    /\ IF pc # "idle" THEN End ELSE UNCHANGED <<pc, held>>
    /\ UNCHANGED begun
    /\ UNCHANGED <<enc, fs, rw, fixed, linked, owned, journal, live, extra, lostWrite, wakes,
                   writes>>
    /\ UNCHANGED proofs

\* The operator starts the tree again, at any time: the app takes the lock a run holds, and is
\* refused while it does. At any time, the operator stops it.
Wake ==
    /\ ~held
    /\ ~Finished
    /\ wakes < MaxWake
    /\ ~live
    /\ live' = TRUE
    /\ wakes' = wakes + 1
    /\ UNCHANGED files
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, extra, lostWrite,
                   crashes, writes>>
    /\ UNCHANGED proofs

Drain ==
    /\ live
    /\ live' = FALSE
    /\ UNCHANGED files
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, extra, lostWrite,
                   crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* Something is written at a tree's old place after the tree moved. Through a mapping whose page
\* is dirty, into a file the copy left at the old place, the write does not move ctime. Once the
\* seal renamed the old place, a write by the old path no longer reaches it: it makes the old
\* place again.
WriteOld(t) ==
    /\ Moved(t)
    /\ ~Finished
    /\ writes < MaxWrite
    /\ IF sealed[t]
       THEN /\ remade' = [remade EXCEPT ![t] = TRUE]
            /\ UNCHANGED <<extra, hidden>>
       ELSE /\ extra' = [extra EXCEPT ![t] = TRUE]
            /\ hidden' = [hidden EXCEPT ![t] = stealth[t] /\ loc[t] = "both"]
            /\ UNCHANGED remade
    /\ writes' = writes + 1
    /\ UNCHANGED files
    /\ UNCHANGED <<fstype, listing, stealth, proof, apart, lostApart, movedApart, unproven, sealed>>
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, live, lostWrite,
                   crashes, wakes>>

\* The operator deals with what the seal or the remove refused, by hand: moves a write away, or
\* unmounts an entry on another device or copies it to the new place, or stops what makes an old
\* place again and moves that place away. An entry that changed never gets its listed ctime
\* back, so the next run proves this tree by its digest.
Clear(t) ==
    /\ extra[t] \/ apart[t] \/ remade[t]
    /\ pc = "idle"
    /\ extra' = [extra EXCEPT ![t] = FALSE]
    /\ hidden' = [hidden EXCEPT ![t] = FALSE]
    /\ proof' = [proof EXCEPT ![t] = "digest"]
    /\ remade' = [remade EXCEPT ![t] = FALSE]
    /\ UNCHANGED files
    /\ apart' = [apart EXCEPT ![t] = FALSE]
    /\ UNCHANGED <<fstype, listing, stealth, lostApart, movedApart, unproven, sealed>>
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, live, lostWrite,
                   crashes, wakes, writes>>

\* The operator mends what the prove refused: a value of the framework's databases, a checkout
\* git finds prunable, or an agent's working folder that is not there.
Settle ==
    /\ pc = "idle"
    /\ unproven
    /\ unproven' = FALSE
    /\ UNCHANGED files
    /\ UNCHANGED <<fstype, listing, stealth, hidden, proof, apart, lostApart, movedApart, sealed,
                   remade>>
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, live, extra,
                   lostWrite, crashes, wakes, writes>>

\* The operator gives the files the verify named to caf, by hand.
OwnByHand ==
    /\ pc = "idle"
    /\ owned = "part"
    /\ owned' = "yes"
    /\ linked' = {}
    /\ UNCHANGED files
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, journal, pc, held, live, extra, lostWrite, crashes,
                   wakes, writes>>
    /\ UNCHANGED proofs

\* The operator declares the column, or its decoding, that the check refused.
Declare ==
    /\ pc = "idle"
    /\ opaque
    /\ opaque' = FALSE
    /\ UNCHANGED files
    /\ UNCHANGED <<listed, shifted, trusted, bare, fs, loc, rw, fixed, linked, owned, journal, pc,
                   held, live, extra, lostWrite, crashes, wakes, writes>>
    /\ UNCHANGED proofs

\* The operator makes the checkout the check refused a repository again, or moves it away.
Mend ==
    /\ pc = "idle"
    /\ bare
    /\ bare' = FALSE
    /\ UNCHANGED files
    /\ UNCHANGED <<opaque, listed, shifted, trusted, fs, loc, rw, fixed, linked, owned, journal,
                   pc, held, live, extra, lostWrite, crashes, wakes, writes>>
    /\ UNCHANGED proofs

Done ==
    /\ Finished
    /\ pc = "idle"
    /\ UNCHANGED vars

Next ==
    \/ Start \/ Check \/ Rewrite \/ Repair \/ Chown \/ Mark \/ Crash \/ Wake \/ Drain \/ Done
    \/ OwnByHand \/ Declare \/ Mend \/ Settle \/ PowerLoss
    \/ \E t \in Trees : Move(t) \/ Seal(t) \/ Remove(t) \/ WriteOld(t) \/ Clear(t)

\* The operator starts the tool again while the move is not finished; a second apply after it
\* is a no-op, which the spec shows as Start and Check alone. The operator's Clear, OwnByHand and
\* Settle are strong: a run that starts again keeps them from being enabled for good.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(~Finished /\ Start)
    /\ WF_vars(Check)
    /\ WF_vars(Drain)
    /\ WF_vars(Rewrite) /\ WF_vars(Repair) /\ WF_vars(Chown) /\ WF_vars(Mark)
    /\ \A t \in Trees : WF_vars(Move(t)) /\ WF_vars(Seal(t)) /\ WF_vars(Remove(t))
    /\ \A t \in Trees : SF_vars(Clear(t))
    /\ SF_vars(OwnByHand) /\ SF_vars(Declare) /\ SF_vars(Mend) /\ SF_vars(Settle)

-----------------------------------------------------------------------------

TypeOK ==
    /\ fs \in [Trees -> {"same", "cross"}]
    /\ loc \in [Trees -> Places]
    /\ rw \in {"no", "part", "yes"}
    /\ fixed \in BOOLEAN
    /\ linked \subseteq {"objects", "other"}
    /\ owned \in {"no", "part", "yes"}
    /\ journal \subseteq Steps \cup {"check"}
    /\ pc \in Steps \cup {"idle", "check"}
    /\ held \in BOOLEAN
    /\ live \in BOOLEAN
    /\ extra \in [Trees -> BOOLEAN]
    /\ lostWrite \in BOOLEAN
    /\ crashes \in 0..MaxCrash
    /\ wakes \in 0..MaxWake
    /\ writes \in 0..MaxWrite
    /\ opaque \in BOOLEAN
    /\ listed \in BOOLEAN
    /\ shifted \in BOOLEAN
    /\ trusted \in BOOLEAN
    /\ bare \in BOOLEAN
    /\ at \in [Files -> {"old", "new", "torn", "lost"}]
    /\ tmp \in [Files -> {"none", "dirty", "durable"}]
    /\ firm \in [Files -> BOOLEAN]
    /\ batch \subseteq Files
    /\ phase \in {"idle", "write", "rename"}
    /\ swept \in BOOLEAN
    /\ begun \in BOOLEAN
    /\ synced \in [Trees -> BOOLEAN]
    /\ fstype \in [Trees -> {"btrfs", "other"}]
    /\ listing \in [Trees -> {"none", "listed", "synced"}]
    /\ stealth \in [Trees -> BOOLEAN]
    /\ hidden \in [Trees -> BOOLEAN]
    /\ proof \in [Trees -> {"ctime", "digest"}]
    /\ apart \in [Trees -> BOOLEAN]
    /\ lostApart \in BOOLEAN
    /\ movedApart \in BOOLEAN
    /\ unproven \in BOOLEAN
    /\ sealed \in [Trees -> BOOLEAN]
    /\ remade \in [Trees -> BOOLEAN]

\* A copy across filesystems begins only after the old place was listed and then synced.
CopiedAfterList ==
    \A t \in Trees : fs[t] = "cross" /\ loc[t] # "old" => listing[t] = "synced"

\* The ctime proof is taken only on a filesystem in the allowed list.
CtimeOnBtrfs == \A t \in Trees : proof[t] = "ctime" => fstype[t] = "btrfs"

\* No file's name ever holds bytes a power loss took: each rename comes after its sync.
NoTornFile == \A f \in Files : at[f] # "lost"

\* At most one batch's temporaries stand at once, strays from a run before included.
TempsBounded == Cardinality({f \in Files : tmp[f] # "none"}) <= MaxBatch

\* Every tree is whole somewhere at every moment.
NoLoss == \A t \in Trees : loc[t] # "lost"

\* No tree's new name holds a copy that is not whole: a copy is synced before its rename.
NoTornCopy == \A t \in Trees : loc[t] # "torn"

\* The journal never holds the end of a step that is not done.
JournalTrue == \A s \in journal \cap Steps : Holds(s)

\* No step of the first call runs while an agent, service or job runs under the trees. The
\* second call's verify and remove run while agents do (F-911).
ActsDrained == pc \in Held => ~live

\* The app runs on the moved trees only once what it reads the moment it starts was proven.
StartedProven == live /\ "seal" \in journal => ~unproven

\* A copy's old place is removed only once the verify found the new trees whole.
RemovedWhole == \A t \in Trees : fs[t] = "cross" /\ loc[t] = "new" => Whole

\* The seal is journaled only while no old place stands made again beside a renamed one.
SealSeesRemade ==
    [][("seal" \notin journal /\ "seal" \in journal') => \A t \in Trees : ~remade[t]]_vars

\* A renamed old place is removed only while nothing made its old place again.
RemoveSeesRemade ==
    [][\A t \in Trees : (loc[t] = "both" /\ loc'[t] = "new") => ~remade[t]]_vars

\* A rename never meets a copy: a tree is copied only across filesystems.
CopyOnlyAcross == \A t \in Trees : loc[t] \in {"partial", "both"} => fs[t] = "cross"

\* The remove never deletes what was written at an old place after the move.
NoLostWrite == ~lostWrite

\* The remove never deletes an entry the copy did not copy: one on another device.
NoUncopiedRemoved == ~lostApart

\* No tree is moved leaving an entry on another device behind that the plan does not name.
NoUnnamedApartLeft == ~movedApart

\* A verify that passed found every file given to caf, a hard-linked one included.
VerifiedOwned == "verify" \in journal => owned = "yes"

\* The chown never meets a hard-linked git object: the repair repacked it.
ObjectsRepacked == owned # "no" => "objects" \notin linked

\* No step changes a file while a value the move cannot read holds the old prefix.
ActsReadable == pc \in Steps => ~opaque

\* No step changes a file while a checkout git cannot read stands: the repair would refuse it.
ActsRepairable == pc \in Steps => ~bare

\* A verify that passed found the files that keep the old prefix recorded in the journal.
KeptJournaled == "verify" \in journal => listed

\* No kept offset is trusted over a file whose bytes moved, once the rewrite is whole.
NoTrustedShift == rw = "yes" => ~(shifted /\ trusted)

\* Once finished, a run changes nothing.
SecondRunNoOp ==
    [][Finished => UNCHANGED <<loc, rw, fixed, linked, owned, journal>>]_vars

\* The move finishes: every tree at its new place alone, verified and the old removed.
Finishes == <>(Finished /\ \A t \in Trees : loc[t] = "new")

=============================================================================
