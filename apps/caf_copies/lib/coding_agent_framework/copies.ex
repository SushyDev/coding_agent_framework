defmodule CodingAgentFramework.Copies do
  @moduledoc """
  A host's copy of each worktree, kept in step by rsync before each job or service, and removed
  with the worktree (see "Hosts" in `docs/design.md` and `model/tla/Copy.tla`). One process
  with no name, started by the embedding app, which owns the `copies` table
  (`CodingAgentFramework.Copies.Table`) in its directory.

  A copy is a group of trees at `<dir>/copies/<project>/<name>` on its host, where `dir` is the
  host's framework directory: the workstation has copies too, under the framework home. A sync
  writes one tree of the group, `<group>/<tree>` (`tree/1`, F-615): the worktree's own tree is
  named as the project's checkout folder (`own_tree/2`), and each sibling checkout a run names
  by its own folder (`beside/2`), so a build finds each repository at its checkout's name, as
  on the workstation. The group has one turn and one lock, which every sync of its trees takes.
  A copy is a map: `%{programs: programs, dir: dir, project: project, name: name, tree: tree}`,
  whose `programs` are the host's own (`sh`, `mkdir`, `flock`, `rsync`, `git`, `env`, `rm`) and
  name the host. `tree` is needed only to sync or fetch.
  Every git it starts, here or on the host, runs under `env` with `Shell.git_env/1` (F-339), so
  a `GIT_DIR` or an ssh the VM's environment names for git never reaches it.

  **The turn** is the table's row. A run takes it (`take/3`) before its sync, and gives it back
  (`give_back/3`) once its start is settled, which is the caller's act; `starting/3` marks that
  the start is being sent, once the caller's own row says so (F-746). `await_free/3` waits for
  a held turn to free. A second take is refused, naming the holder. A cut sync keeps the
  turn until its host side can no longer take the lock, then frees it by itself. At start, a
  turn whose sync was under way is taken as cut; one taken or synced is freed (its run's call
  ended with the restart and nothing started); one starting is kept for its caller to settle.

  **The turn's holder** (F-652, `Copy.tla`'s `CallerEnds`): `Copies` monitors the process that
  takes a turn, and then the one that begins each sync or setup step of that run. When that
  process ends, its turn settles as at a restart, for that run alone: `taken` or `synced` is
  free at once, as nothing of the run is on the host; `syncing` is cut and keeps its `until`,
  since the host side may still take the lock until then. `starting` is kept: the start may
  have reached the host, and the run's row is settled by a read of the host (`Jobs`' owed
  settle, `Held.settle_cut/4`), which gives the turn back. A turn `syncing` past its `until`
  is free, as a cut one is: no host side can take the lock after it.

  **The sync** (`sync/5`) leaves the copy a git checkout of the worktree's head (F-329), in
  three commands, each on the host under the copy's lock, while the run holds the turn: a
  `git push` of the head commit into the copy's own `.git` (made by `git init` on its first
  sync), which sends only the objects the copy lacks; a copy with no pushed commit yet is
  first seeded under its own lock by a local `git fetch` of a sibling copy's commit, from
  `<dir>/copies/<project>/*/<tree>` on the same host (F-662), so a new copy's first push sends
  only what that commit lacks; a reset of the copy's HEAD (detached) and
  index to that commit, which leaves its files alone; then the rsync of the files. Every sync
  does all three, so one a drop or a restart cut is repaired by the next. A host whose git
  fails a step refuses the sync, and the run never starts in a copy that is not a checkout.

  **The host's git config** (F-358): a git on another host reads this machine's config, never
  the host user's own. After the reset and before the rsync, a sync to another host writes
  `<dir>/git/config` there from this machine's `:git_config`, flattened (`Copies.GitConfig`),
  and every git, job and service the framework starts there runs with `git_env/1`, the push's
  and the reset's included (they read the version the last sync wrote). A write that fails
  refuses the sync `{:git_config, …}`; it takes no lock, so the turn goes back at once. A sync
  to this machine writes none, and neither does one to a host reached as `caf` (F-380): the pool
  host module gives that user its own git config, a fixed identity, so its gits run with
  `GIT_CONFIG_NOSYSTEM` alone.

  The copy's index is the worktree's (F-343), so what is staged reads the same there. When the
  worktree's index is not its head's tree, the sync writes it as a tree (from a copy of the
  index file, so the worktree's is never written), commits that tree with the head as parent
  and a fixed author and date, pushes the commit in the same push to `caf-sync-index`, and the
  reset reads its tree into the copy's index. An index equal to the head's tree pushes nothing
  more, and the reset removes the ref an earlier sync left.

  The rsync sends every file git does not ignore: `git ls-files --cached --others
  --exclude-standard`, so edits not yet committed and untracked files are in it. The list
  never names `.git`, so the copy's own is neither sent over nor deleted, nor a path in a
  fetch's temporary folder (`fetch/5`), which is never part of the copy.

  **Nothing stale is built** (F-923): a build takes a file as changed by its time. So the rsync
  compares contents, not times, and a file it writes has the time of the sync, whatever its time
  in the worktree. A file with the same content is left as it is. A first pass finds what
  differs and writes nothing. The send starts in a later second than the sync did, so what it
  writes is newer than all an earlier run made, also in whole seconds. It waits for the rest of
  that second, under 1 s; a sync with nothing to send does not wait.

  A link that is new or points elsewhere is the case this does not cover alone: the files behind
  it keep their times, so a build may keep what it read through the link before. With
  `clean_on_link: true` such a sync first removes all that git does not track from the tree, with
  its setup steps' markers, so the tree builds from nothing. Only a caller whose copy holds no
  data may ask for it. A service may keep its data in its copy, and a run of the same worktree
  shares that copy, so by default nothing is removed and a build after such a link may be stale.
  Two more cases are not covered: a host's clock that goes back, and a value a build reads from
  its environment, which is no file.

  **A numbered copy changes worktrees** (F-923, `model/tla/CopyPick.tla`). Its row says which
  worktree each of its trees holds. A sync from another worktree first removes all that git does
  not track there but the project's declared paths (`CodingAgentFramework.Copies.Keep`). The row
  forgets the worktree as a sync begins and names the new one once the check passed, so a cut sync
  leaves a tree the next one cleans. A job that did not end by itself may leave a build half done:
  `mark_cut/2` says so, and the next sync of each tree then keeps nothing. No other copy is ever
  cleaned: one named by a worktree may hold a service's data.

  A path an earlier sync sent that is gone from the worktree goes with `--delete-missing-args`; a
  file the copy has that no sync sent, such as a build output, stays. When that path's folder is gone from
  the worktree too, the rsync names the topmost folder that is gone, never the path, and
  `--force` removes that folder whole, build outputs in it included: rsync fails a named path
  whose folder is missing, and the next sync would name it again. Before it sends, it records each
  path named in `:fetch` (size, time and hash) and answers the record, which `fetch/5` checks
  each path against when it brings it back.

  **The check** (F-740, `model/tla/CopyVerify.tla`): rsync takes a file of the same size and time
  as sent, and a process on the host may change the copy, so after the rsync the sync compares
  the copy's tracked files with the worktree's. The workstation writes the worktree's tracked
  files as they are now as a tree, from a copy of its index; one host side under the copy's lock
  writes the copy's as a tree, from an index of the check's own (`.git/caf-check-index`), whose
  stat data spares a hash of each file unchanged since the last check. Equal trees answer the
  sync ok. Trees that differ refuse it `{:copy_differs, paths}`, at most 50 paths in order, and
  the turn goes back at once. A file edited after the rsync read it differs too. Untracked
  files are sent, not checked.

  **The compare after a run** (F-894, `CopyVerify.tla`'s `Compare`): nothing a job writes comes
  back but the paths its fetch names, and the next sync writes over the rest. So a check that
  passes also keeps the copy as it is, its new files included, as a tree in the copy's own git
  (named in `.git/caf-start`). Once the job is read dead, `changed/3` compares the copy with it.

  **The host's lock**: rsync's server runs under `flock` of `<copy>.lock` on the host, as its
  `--rsync-path`, so it holds the lock for its whole life, and the next sync takes it within
  `:lock_wait`. The workstation's rsync reaches it through a local stand-in for ssh, so both go
  through the same host side.

  **An awake host** (F-663, `CodingAgentFramework.Host.awake_argv/3`): each host side of a sync
  (the push's receive-pack, the reset, the git config's write, the rsync's server), of a fetch
  and of a setup step runs beside `caffeinate -i -s -w` on its own pid, so the host stays awake
  while it runs. A sync or a setup on such a host whose programs name no `caffeinate` is
  refused `{:no_program, [:caffeinate]}` before anything is sent.

      {:ok, copies} = Copies.start_link(dir: dir, programs: programs)
      copy = %{programs: host_programs, dir: "/srv/caf", project: "web", name: "fix-login", tree: "web"}
      {:ok, :taken} = Copies.take(copies, copy, "job-7")
      {:ok, %{record: _}} = Copies.sync(copies, copy, "job-7", worktree, timeout: 60_000, lock_wait: 30_000)
      {:ok, :given} = Copies.give_back(copies, copy, "job-7")
  """

  use GenServer

  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.{Host, PhysicalPath, Programs, Shell}
  alias CodingAgentFramework.Copies.{Ends, GitConfig, Keep, Pick, Setup, Steps, Table}

  require Logger

  @call 5_000
  # How soon the rows a restart ended are written after a busy store (F-810).
  @settle 5_000
  # The longest one read of a worktree by this machine's git takes in a sync.
  @read 30_000
  @fetch_prefix ".caf-fetch-"
  @removal "copies:remove"
  # $1..$6: mkdir, flock, rsync, the copy, its lock, the wait in seconds; then rsync's server
  # arguments. The lock is taken before the server starts, since it deletes before data comes.
  @host_side "m=$1 f=$2 r=$3 d=$4 l=$5 w=$6; shift 6; \"$m\" -p \"$d\" || exit 1; " <>
               "\"$f\" -E 75 -w \"$w\" \"$l\" \"$r\" \"$@\"; s=$?; " <>
               "[ \"$s\" = 75 ] && echo caf-copies: lock not taken >&2; exit \"$s\""
  # The sync's rsync runs in a later second than `caf-second`, which the sync's first git step
  # wrote (F-923): so each file it writes is newer than all that ran in the copy before, for a
  # tool that compares whole seconds. By then that second is mostly over; the wait is its rest.
  # Under the lock, since the wait must not outlast the bound for taking it. $1..$9: as above,
  # then sh, the script below, git; then sleep, the send's token, then rsync's server arguments.
  @send_side "m=$1 f=$2 r=$3 d=$4 l=$5 w=$6 s=$7 x=$8 g=$9; shift 9; p=$1 t=$2; shift 2; " <>
               "\"$m\" -p \"$d\" || exit 1; \"$f\" -E 75 -w \"$w\" \"$l\" \"$s\" -c \"$x\" " <>
               "caf-copies \"$g\" \"$d\" \"$p\" \"$r\" \"$t\" \"$l\" $$ \"$@\"; s=$?; " <>
               "[ \"$s\" = 75 ] && echo caf-copies: lock not taken >&2; exit \"$s\""
  # The host's second, in j, read by git: `date` is not one of the programs a host must have.
  @second "n() { j=$(GIT_COMMITTER_NAME=c GIT_COMMITTER_EMAIL=c GIT_COMMITTER_DATE= " <>
            "\"$g\" var GIT_COMMITTER_IDENT) && j=${j#*> } && j=${j% *}; }; "
  @keep_second "n && echo \"$j\" > \"$d/.git/caf-second\" || exit 1; "
  # The lock's file gets a text, only here and only under the lock: the send's token and the pids
  # of this script and of the one that waits on it. By them a look finds the send's processes when
  # it is about to pass its bound (F-1038, `Copies.Ends`). flock itself never reads the file, and
  # a text that can't be written stops no send.
  @send "g=$1 d=$2 p=$3 r=$4 t=$5 l=$6 o=$7; shift 7; " <>
          "{ echo \"$t $$ $o\" > \"$l\"; } 2>/dev/null; " <>
          @second <>
          "read -r k < \"$d/.git/caf-second\" || exit 1; " <>
          "while n || exit 1; [ \"$j\" = \"$k\" ]; do \"$p\" 0.05 || exit 1; done; exec \"$r\" \"$@\""
  # What git does not track goes from the tree, but what the last arguments except, and its setup
  # steps' markers first, so a cut leaves no marker of a step whose output is gone (F-923). $3:
  # rm, $4: the markers' folder; then the arguments of `git clean`.
  @clean "g=$1 d=$2 r=$3 k=$4; shift 4; \"$r\" -rf -- \"$k\" && " <>
           "exec \"$g\" -C \"$d\" clean -ffdxq \"$@\""
  # A git step of the sync under the same lock (F-329). $1..$8: mkdir, flock, sh, git, the
  # copy, its lock, the wait, the step's own script; then the step's arguments. The step's
  # script gets git, the copy and those arguments. `git init` on a copy that is one already
  # only rereads its templates.
  @git_side "m=$1 f=$2 s=$3 g=$4 d=$5 l=$6 w=$7 x=$8; shift 8; \"$m\" -p \"$d\" || exit 1; " <>
              "\"$f\" -E 75 -w \"$w\" \"$l\" \"$s\" -c \"$x\" caf-copies \"$g\" \"$d\" \"$@\"; " <>
              "s=$?; [ \"$s\" = 75 ] && echo caf-copies: lock not taken >&2; exit \"$s\""
  # A cut upkeep leaves a temporary pack, up to the size of what it packs, and a cut transfer a
  # folder. Git 2.56 removes neither (F-1012). The push lists those it sees, with the host's
  # second, and once the list is a day old removes what is still there of it. The lock keeps
  # every push and upkeep of `Copies` out; the day is for a job's own git, which takes no lock.
  # A host need not have `find`, so the list is what tells a leftover's age. A failure here stops
  # no push. $r: rm.
  @drop_left "( cd \"$d/.git\" || exit; k=; [ ! -e caf-left ] || read -r k < caf-left; " <>
               "if [ -n \"$k\" ]; then [ $((j - k)) -gt 86400 ] || exit; " <>
               "while read -r e; do case $e in " <>
               "objects/pack/tmp_pack_*|objects/tmp_objdir-incoming-*) \"$r\" -rf -- \"$e\" ;; " <>
               "esac; done < caf-left; fi; set --; " <>
               "for e in objects/pack/tmp_pack_* objects/tmp_objdir-incoming-*; do " <>
               "[ ! -e \"$e\" ] || set -- \"$@\" \"$e\"; done; " <>
               "if [ $# = 0 ]; then \"$r\" -f caf-left; " <>
               "else printf '%s\\n' \"$j\" \"$@\" > caf-left; fi ) >&2; "
  # The push's host side: git push appends the copy's path, which the step does not read. Its
  # stdout is the push's protocol, so init and the seed write to stderr. $3 is the project's
  # folder of groups, $4 the tree's name, $5 rm.
  # The seed (F-662): a copy with no caf-sync yet fetches
  # one from a sibling copy of the same tree on this host, so the push sends only what that
  # commit lacks, not the whole history over a slow link. The fetch copies the objects, never
  # names the sibling as an alternate, since the sibling may be removed. A seed that fails, or
  # finds no sibling, leaves the copy as it was and the push sends everything, as before.
  # Git's upkeep of the copy runs inside the push (F-1012): one in the background would inherit
  # the lock's file and keep the lock after the push has answered. It leaves each pack over
  # 256 MB as it is, since a rewrite of a large copy could pass the sync's bound, and a cut one
  # begins again at the next push. The seed's fetch starts none, as the push follows it.
  @receive "g=$1 d=$2 p=$3 t=$4 r=$5; \"$g\" init -q \"$d\" >&2 || exit 1; " <>
             @second <>
             @keep_second <>
             @drop_left <>
             "if ! \"$g\" -C \"$d\" rev-parse -q --verify refs/heads/caf-sync >/dev/null; then " <>
             "for s in \"$p\"/*/\"$t\"; do [ \"$s\" = \"$d\" ] && continue; " <>
             "\"$g\" -C \"$d\" fetch -q --no-tags --no-auto-maintenance " <>
             "--no-recurse-submodules \"$s\" " <>
             "refs/heads/caf-sync:refs/heads/caf-sync >/dev/null 2>&1 && break; done; fi; " <>
             "exec \"$g\" -c gc.autoDetach=false -c gc.bigPackThreshold=256m receive-pack \"$d\""
  # The reset: HEAD detached at the commit and the index at its tree, the files left alone;
  # with no commit (a worktree's unborn head), HEAD unborn and the index empty. Then, given the
  # index's commit (F-343), the index at that commit's tree; without one, the index ref an
  # earlier sync pushed goes. It prints the head it set and the index's tree, which the sync
  # checks, so a reset cut between its commands is never taken as done. With neither commit no
  # push came before it, so it keeps the second.
  @reset "g=$1 d=$2 c=$3 i=$4; \"$g\" init -q \"$d\" >&2 || exit 1; " <>
           @second <>
           "if [ -z \"$c$i\" ]; then " <>
           @keep_second <>
           "fi; if [ -n \"$c\" ]; then " <>
           "\"$g\" -C \"$d\" update-ref --no-deref HEAD \"$c\" >&2 && " <>
           "\"$g\" -C \"$d\" reset -q --mixed >&2 && h=$(\"$g\" -C \"$d\" rev-parse HEAD) " <>
           "|| exit 1; else \"$g\" -C \"$d\" symbolic-ref HEAD refs/heads/caf-none >&2 && " <>
           "\"$g\" -C \"$d\" read-tree --empty >&2 || exit 1; h=none; fi; " <>
           "if [ -n \"$i\" ]; then \"$g\" -C \"$d\" read-tree \"$i\" >&2 || exit 1; " <>
           "else \"$g\" -C \"$d\" update-ref -d refs/heads/caf-sync-index >&2 || exit 1; fi; " <>
           "echo \"$h\"; exec \"$g\" -C \"$d\" write-tree"
  # The check (F-740, CopyVerify.tla): the copy's tracked files as a tree, written from an index
  # of the check's own, so the copy's index stays the worktree's. `read-tree -m -i` keeps the stat
  # data of each entry whose blob is the index tree's, without asking that the files match it, so
  # `add -u` hashes only the files whose stat changed since the last check. A lock file a killed check left goes first: the copy's
  # lock is held, so no other git uses that index. $3..$5: the index tree, the tree expected,
  # rm. It prints the tree; when it is not the one expected, each entry that differs from the
  # index tree follows.
  @check "g=$1 d=$2 i=$3 w=$4 r=$5; x=\"$d/.git/caf-check-index\"; " <>
           "\"$r\" -f -- \"$x.lock\" || exit 1; export GIT_INDEX_FILE=\"$x\"; " <>
           "\"$g\" -C \"$d\" read-tree -m -i \"$i\" >&2 && \"$g\" -C \"$d\" add -u >&2 && " <>
           "t=$(\"$g\" -C \"$d\" write-tree) || exit 1; echo \"caf-check: $t\"; " <>
           "[ \"$t\" = \"$w\" ] || exec \"$g\" -C \"$d\" diff-index --cached --raw -z " <>
           "--no-abbrev \"$i\"; y=\"$d/.git/caf-start\"; " <>
           "{ \"$g\" -C \"$d\" add -A && \"$g\" -C \"$d\" write-tree > \"$y\"; } 2>/dev/null " <>
           "|| \"$r\" -f -- \"$y\""
  # The compare after a run (F-894): the copy's files git does not ignore, against the tree the
  # check kept. It uses the check's index, so it hashes only the files whose stat changed. With no
  # tree kept it exits 3. $3: rm. It prints each path that differs.
  @changed "g=$1 d=$2 r=$3; x=\"$d/.git/caf-check-index\"; " <>
             "read -r s 2>/dev/null < \"$d/.git/caf-start\" || exit 3; " <>
             "\"$r\" -f -- \"$x.lock\" || exit 1; export GIT_INDEX_FILE=\"$x\"; " <>
             "\"$g\" -C \"$d\" add -A 2>/dev/null || exit 1; echo caf-changed:; " <>
             "exec \"$g\" -C \"$d\" diff-index --cached --name-only --no-renames -z \"$s\""
  # The most differing paths a refusal names.
  @differs_max 50
  # The branch of the copy's own .git the push writes. HEAD is detached, so no push to it is
  # refused as a push to the branch checked out.
  @ref "refs/heads/caf-sync"
  # The branch the push writes the commit of the worktree's index to, when it is not the head's
  # tree (F-343).
  @index_ref "refs/heads/caf-sync-index"
  # The index's commit is the same for the same index and head: its author, committer and date
  # are fixed, and it is never signed.
  @index_commit [
    {"GIT_AUTHOR_NAME", "caf-copies"},
    {"GIT_AUTHOR_EMAIL", "caf-copies@invalid"},
    {"GIT_AUTHOR_DATE", "@0 +0000"},
    {"GIT_COMMITTER_NAME", "caf-copies"},
    {"GIT_COMMITTER_EMAIL", "caf-copies@invalid"},
    {"GIT_COMMITTER_DATE", "@0 +0000"}
  ]
  # The host's git config (F-358). $1..$5: mkdir, head, mv, its directory, its length. The file
  # comes on stdin, goes whole under a temporary name, and is renamed into place.
  @put_config "m=$1 h=$2 v=$3 d=$4 n=$5; \"$m\" -p \"$d\" || exit 1; t=\"$d/config.$$\"; " <>
                "\"$h\" -c \"$n\" > \"$t\" && \"$v\" -f \"$t\" \"$d/config\""
  # $1 and $2 are the host side's git and tree; then rm and the folders to remove.
  @trees "shift 2; r=$1; shift; exec \"$r\" -rf -- \"$@\""
  @host_needs [:sh, :mkdir, :flock, :rsync, :git, :env, :rm, :sleep]
  # A removal's host step (F-667, Evict.tla). $1..$3: sh, flock, the step under the lock; then
  # mv, rm, the copy, its lock, the name it goes to. With nothing there it is done. The lock is
  # taken at once or not at all, so the step begins by its call's deadline or never.
  @remove_side "s=$1 f=$2 x=$3; shift 3; [ -e \"$3\" ] || [ -e \"$4\" ] || exit 0; " <>
                 "\"$f\" -n -E 75 \"$4\" \"$s\" -c \"$x\" caf-copies \"$@\"; " <>
                 "s=$?; [ \"$s\" = 75 ] && echo caf-copies: lock held >&2; exit \"$s\""
  # Under the lock: one rename takes the copy out of every run's reach, a seed's glob
  # `<project>/*/<tree>` included (F-662), and the lock file goes after it, so a later sync
  # makes both anew.
  @rename "v=$1 r=$2 d=$3 l=$4 g=$5; if [ -e \"$d\" ]; then \"$v\" -- \"$d\" \"$g\" || exit 1; " <>
            "fi; exec \"$r\" -f -- \"$l\""
  @lock_held "caf-copies: lock held"
  # What the removals of a project renamed out goes, then `df` reads the free space, if given.
  # $1..$4: rm, the project's folder, df or empty, the directory df reads.
  @clear "r=$1 p=$2 k=$3 d=$4; \"$r\" -rf -- \"$p\"/.gone-* || exit 1; " <>
           "[ -n \"$k\" ] || exit 0; exec \"$k\" -P -k \"$d\""
  @remove_needs [:sh, :flock, :mv, :rm]
  # The copies one eviction pass tries at most, so a host far over its bounds slows no run's
  # sync for long; each later new copy's pass goes on.
  @evict_batch 16
  # A tree's name in its group (F-611, F-615): one folder, never a nested checkout's `+…` name,
  # and one word, since a refusal names it in the run's one-line answer.
  @tree ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,249}\z/

  @type copy :: %{
          required(:programs) => Programs.t(),
          required(:dir) => String.t(),
          required(:project) => String.t(),
          required(:name) => String.t(),
          optional(:tree) => String.t()
        }
  @type run :: String.t()

  @doc """
  Starts the part. Options: `:dir`, a directory of this machine of its own (the table and the
  file lists); `:programs`, this machine's `Programs` with `git`, `rsync`, `sh` and `env`; and
  optionally `:notify`, a function of one cue: after each write of a row it gets `%{topic:
  "copies"}`, with no ids, since a copy is keyed by three columns (`Copies.Table.meta/0`);
  `:git_config`, the global git config file this machine's jobs read, which each sync to
  another host copies there (F-358; without it, the host's file names no keys); `:homes`,
  the directories of this machine a copied value may not name (`Copies.GitConfig`);
  `:checkouts`, each project's checkout path, whose last folder names the project's own tree in
  each of its groups (`own_tree/2`; without it, no project has one); `:setups`, each
  project's setup steps (F-617, `Copies.Setup`'s shape, already checked; `setup_of/2`);
  `:keeps`, what stays in each project's numbered copies (F-923, `Copies.Keep`'s shape, already
  checked; without it, nothing stays); `:numbers`, the numbered copies each project declares, which
  orders an eviction (F-923, `evict/4`); and `:in_use`, a function of a host's name answering
  `{:ok, [{project, copy}]}`, the copies a job or service may still run in, or `{:unknown,
  reason}` (F-667, `evict/4`; without it, no copy is evicted).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `copies`, a cue with no ids.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(copies)

  @doc """
  The copy's group folder and its lock's path on its host, the group's whole. Pure.

      iex> CodingAgentFramework.Copies.place(%{dir: "/srv/caf", project: "app_alpha", name: "fix-1"})
      {:ok, {"/srv/caf/copies/app_alpha/fix-1", "/srv/caf/copies/app_alpha/fix-1.lock"}}
  """
  @spec place(map) :: {:ok, {String.t(), String.t()}} | {:refused, term}
  def place(%{dir: dir, project: project, name: name}) do
    if Enum.all?([project, name], &(&1 not in ["", ".", ".."] and not (&1 =~ "/"))) do
      path = Path.join([dir, "copies", project, name])
      {:ok, {path, path <> ".lock"}}
    else
      {:refused, {:bad_name, project, name}}
    end
  end

  @doc """
  The folder of the copy's tree in its group, `<group>/<tree>`, and the group's lock (F-615,
  `model/tla/Beside.tla`'s `Place`). A job or service runs in the own tree; a sync or a fetch
  writes the tree it names, under the group's lock. Pure.

      iex> CodingAgentFramework.Copies.tree(
      ...>   %{dir: "/srv/caf", project: "app_alpha", name: "fix-1", tree: "app_alpha"})
      {:ok, {"/srv/caf/copies/app_alpha/fix-1/app_alpha", "/srv/caf/copies/app_alpha/fix-1.lock"}}
      iex> CodingAgentFramework.Copies.tree(
      ...>   %{dir: "/srv/caf", project: "app_alpha", name: "fix-1", tree: ".."})
      {:refused, {:bad_tree, ".."}}
  """
  @spec tree(copy) :: {:ok, {String.t(), String.t()}} | {:refused, term}
  def tree(%{tree: tree} = copy) do
    with {:ok, {group, lock}} <- place(copy) do
      if is_binary(tree) and tree =~ @tree,
        do: {:ok, {Path.join(group, tree), lock}},
        else: {:refused, {:bad_tree, tree}}
    end
  end

  def tree(_copy), do: {:refused, {:bad_tree, nil}}

  @doc """
  The name of `project`'s own tree in each of its groups: the last folder of the project's
  checkout path, as `:checkouts` names it (F-615). Answers `{:ok, name}`, or `{:refused,
  {:no_checkout, project}}` for a project with none, or `{:refused, {:bad_checkout, project}}`
  for a checkout whose last folder is not a tree's name (`beside/2`'s `:name`).
  """
  @spec own_tree(GenServer.server(), String.t()) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def own_tree(copies, project), do: call(copies, {:own_tree, project})

  @doc """
  The setup steps `:setups` declares for `project` (F-617, `Copies.Setup`): `{:ok, setup}`, or
  `{:ok, nil}` for a project with none.
  """
  @spec setup_of(GenServer.server(), String.t()) :: {:ok, map | nil} | {:unknown, term}
  def setup_of(copies, project), do: call(copies, {:setup_of, project})

  @doc """
  Runs one setup step (`Copies.Setup.plan/3`'s) in the copy's tree, for `run`, which holds the
  group's turn after its trees are synced (F-617, `model/tla/CopySetup.tla`). The step's host
  side runs under the group's lock, as a sync's does, and the turn's row reads `syncing` while
  it is under way. Options: `:timeout` (ms), the step's bound; `:lock_wait` (ms); `:env`, the
  host's variables (`Held.context/4`'s `env`); `:reaper`.

  Answers `{:ok, :ran}` or `{:ok, :skipped}` (its marker held the digest), the turn still the
  run's, also when the side's verdict came with a lost status (`Setup.outcome/2`). Otherwise `{:refused, {:setup, tree, reason}}`, the turn settled as after a sync: a
  side that has exited (`{:exit, status, tail}`, `{:no_key, path}`, `{:lock, ms}`, `{:marker,
  tail}`) gives it back, and one that may still run (`{:timeout, _}` or another cut) keeps it
  until it can no longer take the lock. A copy with no tree, or a host that lacks a program
  (`{:no_program, names}`), is refused before anything is sent, the turn left as it was.

      {:ok, :ran} = Copies.setup(copies, %{copy | tree: "lib_beta"}, "job-7", step,
        timeout: 600_000, lock_wait: 30_000, env: [])
  """
  @spec setup(GenServer.server(), copy, run, Setup.planned(), keyword) ::
          {:ok, :ran | :skipped} | {:refused, term} | {:unknown, term}
  def setup(copies, copy, run, step, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    wait = Keyword.fetch!(opts, :lock_wait)
    # As a sync's: the side is sent now and waits at most `wait` for the lock.
    until = System.os_time(:millisecond) + timeout + wait

    with {:ok, {path, lock}} <- tree(copy),
         {:ok, {group, _lock}} <- place(copy),
         needs = Setup.needs() ++ Host.awake_needs(copy.programs.host),
         {:ok, paths} <- Programs.take(copy.programs, needs),
         {:ok, _} <- call(copies, {:begin, key(copy), run, until, copy.tree, :keep}) do
      at = %{tree: path, group: group, lock: lock}
      env = Keyword.get(opts, :env, [])
      words = Setup.words(paths, step, at, wait, env, awake(copy.programs))
      run_opts = [timeout: timeout] ++ Keyword.take(opts, [:reaper])

      {how, answer} =
        case copy.programs.host |> Shell.run(paths.env, words, run_opts) |> Setup.outcome(wait) do
          {:ok, done} -> {:synced, {:ok, done}}
          {how, reason} -> {cut(how, :setup, reason), {:refused, {:setup, copy.tree, reason}}}
        end

      with :ok <- call(copies, {:finish, key(copy), run, how, copy.tree, :keep}), do: answer
    end
  end

  @doc """
  The sibling trees a run names (F-611, F-615, `model/tla/Beside.tla`), checked before
  anything runs. Each of `paths` is the absolute path of a checkout on this machine, and its
  tree is named by the path's last folder, so it lands at `<group>/<name>`, beside the run's
  own tree `own` (`own_tree/2`). Pure. Answers `{:ok, [%{name: name, path: path}]}` in the
  order given, or `{:refused, {:bad_beside, path, why}}` for the first that is not one:
  `:path`, a path that is not absolute or has a `.` or `..` part; `:name`, a last folder that
  is not letters, digits, `_`, `.` and `-` starting with a letter, digit or `_` (a `+` names a
  nested checkout's copy); `:own`, the name of the run's own tree; `:duplicate`, a name given
  twice.

      iex> CodingAgentFramework.Copies.beside(["/src/lib_beta", "/src/lib_gamma"], "app_alpha")
      {:ok, [%{name: "lib_beta", path: "/src/lib_beta"}, %{name: "lib_gamma", path: "/src/lib_gamma"}]}
      iex> CodingAgentFramework.Copies.beside(["/elsewhere/app_alpha"], "app_alpha")
      {:refused, {:bad_beside, "/elsewhere/app_alpha", :own}}
      iex> CodingAgentFramework.Copies.beside(["/a/lib_beta", "/b/lib_beta"], "app_alpha")
      {:refused, {:bad_beside, "/b/lib_beta", :duplicate}}
  """
  @spec beside([String.t()], String.t() | nil) ::
          {:ok, [%{name: String.t(), path: String.t()}]} | {:refused, term}
  def beside(paths, own) when is_list(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, siblings} ->
      name = if is_binary(path), do: Path.basename(path)

      why =
        cond do
          not plain_absolute?(path) -> :path
          not (name =~ @tree) -> :name
          name == own -> :own
          Enum.any?(siblings, &(&1.name == name)) -> :duplicate
          true -> nil
        end

      if why,
        do: {:halt, {:refused, {:bad_beside, path, why}}},
        else: {:cont, {:ok, [%{name: name, path: path} | siblings]}}
    end)
    |> case do
      {:ok, siblings} -> {:ok, Enum.reverse(siblings)}
      refused -> refused
    end
  end

  def beside(_paths, _own), do: {:refused, {:bad_beside, nil, :path}}

  defp plain_absolute?(path) when is_binary(path),
    do: Path.type(path) == :absolute and Enum.all?(Path.split(path), &(&1 not in [".", ".."]))

  defp plain_absolute?(_), do: false

  @doc """
  Takes the copy's turn for `run`: `{:ok, :taken}` or `{:refused, {:turn_held, holder, until}}`.
  `until` (ms, OS time) is when a sync or setup side holding the turn, or cut there, can no
  longer take the group's lock, so the turn is free by then. It is `nil` when `holder` holds the
  turn between its steps: the turn frees when that run gives it back, or when the process that
  took it ends.
  """
  @spec take(GenServer.server(), copy, run) :: {:ok, :taken} | {:refused, term} | {:unknown, term}
  def take(copies, copy, run), do: call(copies, {:take, key(copy), run})

  @doc """
  Waits up to `ms` for the turn of the copy `where` names (`%{host: host, project: project,
  name: name}`, the host by its name) to be free for a take (F-746): `{:ok, :free}` at once when
  it is, or as soon as it frees, by its holder's give-back or end or by its `until`. Once `ms`
  has passed it answers as `take/3` would: `{:refused, {:turn_held, holder, until}}`. Nothing
  is taken, so another run may take the turn first.

      {:ok, :free} = Copies.await_free(copies, %{host: "box", project: "web", name: "fix-login"}, 90_000)
  """
  @spec await_free(GenServer.server(), map, pos_integer) ::
          {:ok, :free} | {:refused, term} | {:unknown, term}
  def await_free(copies, %{host: host, project: project, name: name}, ms)
      when is_integer(ms) and ms > 0 do
    GenServer.call(copies, {:await_free, {host, project, name}, ms}, ms + @call)
  catch
    :exit, reason -> {:unknown, {:copies, reason}}
  end

  @doc "Marks that `run`, whose sync completed, is sending its start."
  @spec starting(GenServer.server(), copy, run) :: :ok | {:refused, term} | {:unknown, term}
  def starting(copies, copy, run), do: call(copies, {:starting, key(copy), run})

  @doc """
  Gives the turn back once `run`'s start is settled. A cut sync's turn is not given back here:
  `{:refused, {:cut, until}}`, and it frees itself at `until`. `copy` may also be a turn's row
  as `turns/1` reads it.
  """
  @spec give_back(GenServer.server(), copy, run) ::
          {:ok, :given} | {:refused, term} | {:unknown, term}
  def give_back(copies, copy, run), do: call(copies, {:give_back, key(copy), run})

  @doc """
  Whether `copy`'s group has no completed sync on its host (F-711): it has no row, or its row
  has no last use (`used`), which a sync that completes sets. A cut sync sets none, and a
  removal deletes the row, so either leaves the next sync first. A row kept from before `used`
  was kept reads as first once.
  """
  @spec first?(GenServer.server(), copy) :: {:ok, boolean} | {:unknown, term}
  def first?(copies, copy), do: call(copies, {:first?, key(copy)})

  @doc "Every copy's row, for a view or a test."
  @spec turns(GenServer.server()) :: [map] | {:unknown, term}
  def turns(copies), do: call(copies, :turns)

  @doc """
  Brings the copy's tree (`tree/1`) in step with `worktree`, for `run`, which holds the group's
  turn. A run that holds the turn may sync several trees of its group, one after another
  (F-615): a sync begins on a turn `taken` or `synced`. Options: `:timeout`
  (ms) of the whole sync (push, reset and rsync share it), `:lock_wait` (ms) each host side
  waits for the lock, `:fetch` the paths to record, `:reaper` a `Shell.Reaper`,
  `:read_timeout` (ms, 30 000 by default) of each read by this machine's git, apart from `:timeout`,
  `:clean_on_link` (false by default) whether a changed link removes all that git does not track
  from the tree; asked for a copy with no number it is refused `{:clean, {:not_numbered, name}}`
  before anything is sent. Answers
  `{:ok, %{record: %{path => %{size, mtime, hash} | :absent}, files: n}}`, or `{:refused,
  {:sync, reason}}` when the sync was cut: `{:lock, ms}` when a host side did not get the lock
  in time; `{:git, :push | :reset | :clean, status, output}` when the host's git failed a step, as a
  git missing a command or too old does; `{:status, status, output}` for the rsync;
  `{:copy_differs, paths}` when the check after the rsync finds tracked files of the copy that
  are not the worktree's (at most 50 paths), and `{:check, reason}` when the workstation's git
  could not write the tree the check expects. At the bound the reason is `{:timeout, %{ms: ms, step:
  step, took: took}}` (F-1009): the step that ran then, the `ms` it had, and how long each step
  before it took, in order. A step on the host that has no time left is not sent: its `ms` is 0,
  and the turn goes back at once (F-1012). The steps are `config`, `head`, `index`, `list`, `begin`, `push`,
  `reset`, `git_config`, `clean`, `compare`, `send`, `expect`, `check` and `differ`. A timeout in
  `send` also has `ends`, what both its ends were doing shortly before (F-1038, `Copies.Ends`);
  `:look` is how long before the bound that is read (ms, 4 000 by default). A host
  whose programs lack `git` is refused `{:no_program, [:git]}` before anything is sent. A
  worktree whose index git cannot write as a tree, as during a merge with conflicts, is refused
  `{:index, status, output}` before anything is sent.
  """
  @spec sync(GenServer.server(), copy, run, String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def sync(copies, copy, run, worktree, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    wait = Keyword.fetch!(opts, :lock_wait)
    # The steps share the one timeout, and `Steps.host/3` sends none once it has passed. So every
    # host side is sent before `until` less the wait, and none can take the lock after `until`
    # (Copy.tla's LockSettled).
    until = System.os_time(:millisecond) + timeout + wait
    steps = Steps.start(timeout, opts)
    read = Keyword.get(opts, :read_timeout, @read)

    with {:ok, {path, lock}} <- tree(copy),
         :ok <- may_clean(copy, Keyword.get(opts, :clean_on_link, false)),
         {:ok, _} <- Programs.take(copy.programs, host_needs(copy.programs.host)),
         {:ok, %{local: local, dir: dir, shim: shim} = config} <- call(copies, :config),
         {:ok, git_config, steps} <-
           Steps.run(steps, :config, fn _ -> git_config(copy, config, read) end),
         {:ok, head, steps} <- Steps.run(steps, :head, fn _ -> head(local, worktree, read) end),
         {:ok, index, steps} <-
           Steps.run(steps, :index, fn _ -> index(local, worktree, head, dir, read) end),
         {:ok, current, steps} <- Steps.run(steps, :list, fn _ -> list(local, worktree, read) end),
         record = record(worktree, Keyword.get(opts, :fetch, [])),
         ask = {:begin, key(copy), run, until, copy.tree, {current, worktree}},
         {:ok, {previous, cleans}, steps} <-
           Steps.run(steps, :begin, fn _ -> call(copies, ask) end) do
      gone = gone(worktree, previous -- current)
      reach = reach(copy.programs.host, shim)

      at =
        %{path: path, lock: lock, wait: wait, reach: reach, git: git_env(copy)}
        |> Map.merge(%{read: read, look: Keyword.take(opts, [:look])})

      clean? = Keyword.get(opts, :clean_on_link, false)
      reset = &reset(copy.programs, head, index, at, &1)

      outcome =
        with {:ok, _, steps} <-
               Steps.host(
                 steps,
                 :push,
                 &push(local, copy.programs, worktree, head, index, at, &1)
               ),
             {:ok, _, steps} <- Steps.host(steps, :reset, reset),
             {:ok, _, steps} <-
               Steps.host(steps, :git_config, &put_git_config(copy, git_config, &1)),
             {:ok, _, steps} <- clean(copy.programs, at, steps, cleans || []),
             list = {dir, current, gone},
             {:ok, paths, steps} <-
               differing(local, copy.programs, worktree, list, at, steps, clean?),
             list = {dir, paths},
             {:ok, _, steps} <- send_paths(local, copy.programs, worktree, list, at, steps),
             do: check(local, copy.programs, worktree, {dir, index.tree}, at, steps)

      finish(copies, copy, run, {current, worktree, head}, record, outcome)
    end
  end

  defp may_clean(%{name: name}, true),
    do: if(Keep.numbered?(name), do: :ok, else: {:refused, {:clean, {:not_numbered, name}}})

  defp may_clean(_copy, false), do: :ok

  @doc """
  Removes from the numbered `copy`, whose turn `run` took, each sibling tree that is not in
  `names`, whole and before the run's first sync (F-923): a build that looks for `../<sibling>`
  would else find another worktree's. Options: `sync/5`'s `:timeout`, `:lock_wait` and `:reaper`.
  Answers `{:ok, removed}`, the turn as it was, or `{:refused, {:sync, reason}}`, the turn
  settled as after a cut sync; the step a timeout names is `trees`. A tree whose removal was cut
  is marked, so a later run that names it builds it from nothing, and one that does not removes it
  again. A copy with no number is left alone.

      {:ok, ["lib_beta"]} = Copies.only_trees(copies, copy, "job-7", ["app_alpha"],
        timeout: 60_000, lock_wait: 30_000)
  """
  @spec only_trees(GenServer.server(), copy, run, [String.t()], keyword) ::
          {:ok, [String.t()]} | {:refused, term} | {:unknown, term}
  def only_trees(copies, copy, run, names, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    wait = Keyword.fetch!(opts, :lock_wait)
    until = System.os_time(:millisecond) + timeout + wait
    steps = Steps.start(timeout, opts)

    with true <- Keep.numbered?(copy.name) or {:ok, []},
         {:ok, {path, lock}} <- tree(copy),
         {:ok, %{rm: rm}} <- Programs.take(copy.programs, host_needs(copy.programs.host)),
         {:ok, [_ | _] = gone} <- call(copies, {:begin_trees, key(copy), run, until, names}) do
      group = Path.dirname(path)
      paths = Enum.flat_map(gone, &[Path.join(group, &1), Path.join([group, ".caf-setup", &1])])
      at = %{path: path, lock: lock, wait: wait, git: []}
      [env | words] = git_side_words(copy.programs, at, @trees, [rm | paths])
      side = &(copy.programs.host |> Shell.run(env, words, &1) |> step(:trees, wait))

      {how, answer} =
        case Steps.host(steps, :trees, side) do
          {:ok, _, _steps} -> {:synced, {:ok, gone}}
          {how, reason} -> {cut(how, :sync, reason), {:refused, {:sync, reason}}}
        end

      with :ok <- call(copies, {:finish, key(copy), run, how, nil, {:gone, gone}}), do: answer
    end
  end

  @doc """
  The numbered copies of `project` on `host`, each with its `name`, the `worktree` and the
  `commit` its own tree holds, nil when not known, and whether its turn is `free` (F-923).
  `Copies.Pick.order/4` orders them.
  """
  @spec numbered(GenServer.server(), String.t(), String.t()) :: {:ok, [map]} | {:unknown, term}
  def numbered(copies, host, project), do: call(copies, {:numbered, host, project})

  @doc """
  What a run from `worktree` picks its numbered copy of `project` on `host` by (F-923): `order`,
  the names of the copies whose turn is free, the best first (`Copies.Pick.order/4`), and `busy`,
  the names of the others, as one whose sync was cut and may still run. `:timeout` (ms) bounds the
  local git's reads.
  """
  @spec nearest(GenServer.server(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, %{order: [String.t()], busy: [String.t()]}} | {:unknown, term}
  def nearest(copies, host, project, worktree, opts) do
    with {:ok, rows} <- numbered(copies, host, project),
         {:ok, %{local: local}} <- call(copies, :config) do
      {free, busy} = Enum.split_with(rows, & &1.free)
      {:ok, %{order: Pick.order(free, worktree, local, opts), busy: Enum.map(busy, & &1.name)}}
    end
  end

  @doc """
  Says that a job which did not end by itself (stopped, timed out or lost) ran in the numbered
  `copy`: its build may be half done, so the next sync of each of its trees keeps nothing. A copy
  with no number is refused, as it is never cleaned, and so is one no sync ever filled.

      iex> copy = %{host: "laptop", project: "p", name: "fix-1"}
      iex> CodingAgentFramework.Copies.mark_cut(self(), copy)
      {:refused, {:not_numbered, "fix-1"}}
  """
  @spec mark_cut(GenServer.server(), copy | map) ::
          {:ok, :marked} | {:refused, term} | {:unknown, term}
  def mark_cut(copies, %{name: name} = copy) do
    if Keep.numbered?(name),
      do: call(copies, {:mark_cut, key(copy)}),
      else: {:refused, {:not_numbered, name}}
  end

  @doc """
  Takes the removed worktree at `path`, and each git worktree in it, off the row of every numbered
  copy that names it, on every host, held or not (F-923, `CopyPick.tla`'s `Swept`). Another worktree
  made at that path is then a new one for the copy, and its first sync cleans. It writes rows alone:
  a run that holds the copy keeps it, and nothing is reached on a host. A sync of the removed worktree
  that still runs writes no name at its end. Call it only once the worktree is known to be gone.
  Answers how many copies named it.

      {:ok, 1} = Copies.forget(copies, "/w/fix-1")
  """
  @spec forget(GenServer.server(), String.t()) :: {:ok, non_neg_integer} | {:unknown, term}
  def forget(copies, path), do: call(copies, {:forget, path})

  defp host_needs(%Host{reach: :local} = host), do: @host_needs ++ Host.awake_needs(host)
  defp host_needs(%Host{} = host), do: @host_needs ++ [:head, :mv] ++ Host.awake_needs(host)

  @doc """
  The variables every job, service and copy-side git on `copy`'s host runs with (F-358): on a
  host reached over ssh, `GIT_CONFIG_GLOBAL` names the framework's file `<dir>/git/config` there,
  which each sync writes from this machine's config, and `GIT_CONFIG_NOSYSTEM` keeps the host's
  system file out, so the host user's own config never applies. On a host reached as `caf`
  (`Host.caf?/1`, F-380), only `GIT_CONFIG_NOSYSTEM`: caf's own config is the module's identity.
  None on this machine, whose jobs already read its config.

      iex> host = CodingAgentFramework.Host.ssh("box", "/bin/ssh", "box", "/bin/kill")
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, %{})
      iex> CodingAgentFramework.Copies.git_env(%{programs: programs, dir: "/srv/caf"})
      [{"GIT_CONFIG_GLOBAL", "/srv/caf/git/config"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(%{host | reach: {:ssh, "/bin/ssh", "caf@box"}}, %{})
      iex> CodingAgentFramework.Copies.git_env(%{programs: programs, dir: "/srv/caf"})
      [{"GIT_CONFIG_NOSYSTEM", "1"}]
  """
  @spec git_env(%{programs: Programs.t(), dir: String.t()}) :: [{String.t(), String.t()}]
  def git_env(%{programs: %{host: %Host{reach: :local}}}), do: []

  def git_env(%{programs: %{host: %Host{} = host}, dir: dir}) do
    if Host.caf?(host),
      do: [{"GIT_CONFIG_NOSYSTEM", "1"}],
      else: [{"GIT_CONFIG_GLOBAL", git_config_path(dir)}, {"GIT_CONFIG_NOSYSTEM", "1"}]
  end

  defp git_config_path(dir), do: Path.join([dir, "git", "config"])

  # This machine's config as the host's file, read before anything is sent: under `env` with
  # `Shell.git_env/1`, from Copies' own directory so no repository's conditional include
  # applies. Without a `:git_config` the file names no keys. None for this machine, and none for
  # a host reached as `caf`, whose gits read caf's own config (F-380).
  defp git_config(%{programs: %{host: host}} = copy, config, read) do
    if host.reach == :local or Host.caf?(host),
      do: {:ok, nil},
      else: host_git_config(copy, config, read)
  end

  defp host_git_config(_copy, %{git_config: nil}, _read), do: GitConfig.flatten("", []) |> text()

  defp host_git_config(_copy, %{local: local, dir: dir, git_config: file, homes: homes}, read) do
    set = [{"GIT_CONFIG_GLOBAL", file}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    args = ["-C", dir, "config", "--global", "--list", "--includes", "-z"]
    words = Shell.git_env(set) ++ [local.paths.git | args]

    case Shell.run(local.host, local.paths.env, words, timeout: read) do
      {:ok, %{status: 0, output: out}} ->
        out |> GitConfig.flatten(homes) |> text()

      {:ok, %{status: s, output: out}} ->
        {:refused, {:git_config, s, String.slice(out, -400, 400)}}

      other ->
        {:refused, {:git_config, other}}
    end
  end

  # The file goes to the host as `Shell.run/4`'s input, so it is at most `Shell.input_max/0`.
  defp text({iodata, _left}) do
    text = IO.iodata_to_binary(iodata)
    max = Shell.input_max()

    if byte_size(text) <= max,
      do: {:ok, text},
      else: {:refused, {:git_config, :too_long, byte_size(text), max}}
  end

  # The file goes under a temporary name and is renamed into place, so a git reading it on the
  # host reads one version whole. It is not the copy's, so it takes no lock.
  defp put_git_config(_copy, nil, _opts), do: :ok

  defp put_git_config(copy, text, opts) do
    %{sh: sh, mkdir: mkdir, head: head, mv: mv} = copy.programs.paths
    dir = Path.dirname(git_config_path(copy.dir))
    words = [sh, "-c", @put_config, "caf-copies", mkdir, head, mv, dir, "#{byte_size(text)}"]
    [program | args] = awake(copy.programs) ++ words

    case Shell.run(copy.programs.host, program, args, Keyword.put(opts, :input, text)) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{status: s, output: out}} -> {:free, {:git_config, s, String.slice(out, -400, 400)}}
      other -> {:free, {:git_config, other}}
    end
  end

  # The push of the worktree's head into the copy's own .git, which its host side makes with
  # git init on the copy's first sync, then seeds from a sibling copy (`@receive`). Only the
  # objects the copy lacks go. The worktree's hooks
  # and signing settings are not the copy's business, so neither runs. The ssh is the rsync's,
  # set in git's environment, in place of an ssh this VM's environment names for git
  # (`GIT_SSH_COMMAND`); "simple" makes git pass it only the host and the command. The index's
  # commit, when there is one, goes in the same push.
  defp push(_local, _programs, _worktree, :none, %{commit: nil}, _at, _opts), do: :ok

  defp push(local, programs, worktree, head, index, at, opts) do
    {rsh, dest} = at.reach
    seed = [Path.dirname(Path.dirname(at.path)), Path.basename(at.path)]
    side = git_side(programs, at, @receive, seed ++ [programs.paths.rm])
    ssh = [{"GIT_SSH_COMMAND", rsh}, {"GIT_SSH_VARIANT", "simple"}]
    refs = if head == :none, do: [], else: [head <> ":" <> @ref]
    refs = if index.commit, do: refs ++ [index.commit <> ":" <> @index_ref], else: refs

    args =
      Shell.git_env(ssh) ++
        [local.paths.git] ++
        ["-c", "push.gpgSign=false", "-C", worktree, "push", "--quiet", "--force"] ++
        ["--no-verify", "--recurse-submodules=no", "--receive-pack=" <> side] ++
        [dest <> ":" <> at.path | refs]

    case local.host |> Shell.run(local.paths.env, args, opts) |> step(:push, at.wait) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  # HEAD at the pushed commit and the index at the worktree's index tree, under the lock; the
  # files stay as they are, for the rsync to lay the worktree's over them. It answers the head
  # and the tree it set, which must be the sync's.
  defp reset(programs, head, index, at, opts) do
    sha = if head == :none, do: "", else: head
    [env | args] = git_side_words(programs, at, @reset, [sha, index.commit || ""])
    want = [if(head == :none, do: "none", else: sha), index.tree]

    case programs.host |> Shell.run(env, args, opts) |> step(:reset, at.wait) do
      {:ok, out} ->
        if last_lines(out, 2) == want,
          do: :ok,
          else: {:cut, {:git, :reset, :head, String.slice(out, -400, 400)}}

      other ->
        other
    end
  end

  # The paths that differ, by a first pass that writes nothing (F-923). The send then names only
  # those, and a sync with none sends nothing and waits for no second. A removal for a link
  # comes before the link is written, so a cut between the two leaves the difference for the
  # next sync.
  defp differing(local, programs, worktree, {dir, current, gone}, at, steps, clean?) do
    all = current ++ gone
    compare = &rsync(local, programs, worktree, {dir, all}, at, &1, :compare)

    with {:ok, out, steps} <- Steps.host(steps, :compare, compare) do
      lines = for l <- String.split(out, "\n", trim: true), do: String.split(l, " ", parts: 2)

      if clean? and Enum.any?(lines, &match?(["cL" <> _, _], &1)) do
        with {:ok, _, steps} <- clean(programs, at, steps, [[]]), do: {:ok, all, steps}
      else
        {:ok, named(lines, current, gone), steps}
      end
    end
  end

  # rsync writes a name with a byte it cannot print in another form, so a line that names no
  # path of the list sends the whole list. A folder that is no path of the list needs none.
  defp named(lines, current, gone) do
    known = MapSet.new(current)

    names =
      for [flags, name] <- lines,
          flags != "*deleting",
          path = String.trim_trailing(name, "/"),
          path == name or path in known,
          do: path

    if Enum.all?(names, &(&1 in known)), do: names ++ gone, else: current ++ gone
  end

  # Each `git clean` of `Keep.cleans/2` in turn. The setup steps' markers go first: nothing says
  # whether what a step installed is among the kept paths.
  defp clean(programs, at, steps, cleans) do
    markers = Path.join([Path.dirname(at.path), ".caf-setup", Path.basename(at.path)])

    Enum.reduce_while(cleans, {:ok, nil, steps}, fn args, {:ok, _, steps} ->
      [env | args] = git_side_words(programs, at, @clean, [programs.paths.rm, markers | args])

      side = &(programs.host |> Shell.run(env, args, &1) |> step(:clean, at.wait))

      case Steps.host(steps, :clean, side) do
        {:ok, _, _} = cleaned -> {:cont, cleaned}
        cut -> {:halt, cut}
      end
    end)
  end

  defp send_paths(_local, _programs, _worktree, {_dir, []}, _at, steps), do: {:ok, nil, steps}

  defp send_paths(local, programs, worktree, list, at, steps),
    do: Steps.host(steps, :send, &send_told(local, programs, worktree, list, at, &1))

  # The send, with a look at both its ends shortly before its bound (F-1038).
  defp send_told(local, programs, worktree, list, at, opts) do
    token = Ends.token()

    looks = %{
      here: &Ends.look(local, &1, &2),
      host: fn _group, opts -> Ends.look(programs, {at.lock, token}, opts) end
    }

    send = &rsync(local, programs, worktree, list, Map.put(at, :token, token), &1, :send)
    Ends.told(at.look ++ opts, looks, send)
  end

  # `mode` is `:send`, or `:compare`, which writes nothing and answers a line per difference.
  defp rsync(local, programs, worktree, {dir, paths}, at, opts, mode) do
    {rsh, dest} = at.reach

    side =
      if mode == :send,
        do: send_side(programs, at),
        else: host_side(programs, at.path, at.lock, at.wait)

    files = Path.join(dir, "list-#{System.unique_integer([:positive])}")
    File.write!(files, Enum.join(paths, <<0>>))

    # `-c` compares contents, and with no `-t` a file it writes has the time of the sync (F-923).
    # A build takes a file as changed by its time, and another worktree's, or an earlier text's,
    # can be older than the build. A file with the same content is left as it is. The list
    # names only what git lists, so the copy's .git is never sent over, nor deleted. `--force`
    # removes a named folder that holds files, as a folder gone from the worktree or replaced
    # there by a file or a link; without it rsync keeps the folder and answers 0 or 23 (F-657).
    args =
      if(mode == :compare, do: ["-n", "--out-format=%i %n"], else: []) ++
        ["-lpc", "--files-from=" <> files, "--from0"] ++
        ["--delete-missing-args", "--force", "-e", rsh] ++
        ["--rsync-path=" <> side, worktree <> "/", dest <> ":" <> at.path <> "/"]

    answer = local.host |> Shell.run(local.paths.rsync, args, opts) |> step(:rsync, at.wait)
    File.rm(files)
    answer
  end

  # The check after the rsync (F-740): the worktree's tracked files as they are now, written as a
  # tree from a copy of its index, against the same in the copy, under the copy's lock. The
  # worktree's index stat data stays valid in its copy, so only edited files are hashed here. A
  # file edited after the rsync read it differs, and refuses the run as any other difference.
  defp check(local, programs, worktree, {dir, base}, at, steps) do
    temp = Path.join(dir, "check-#{System.unique_integer([:positive])}")
    expect = fn _ -> local |> expected(worktree, base, temp, at.read) |> free() end

    try do
      with {:ok, want, steps} <- Steps.run(steps, :expect, expect),
           [env | args] = git_side_words(programs, at, @check, [base, want, programs.paths.rm]),
           side = &(programs.host |> Shell.run(env, args, &1) |> step(:check, at.wait)),
           {:ok, out, steps} <- Steps.host(steps, :check, side),
           do:
             Steps.run(steps, :differ, fn _ ->
               compare(local, worktree, base, temp, want, out, at.read)
             end)
    after
      File.rm(temp)
    end
  end

  # The worktree's tracked files as a tree: its index's entries for the index tree, each updated
  # from its file. An entry only in the index, as `git add -N` makes, is no tracked file of the
  # copy's either, which reads the same tree into its own.
  defp expected(local, worktree, base, temp, read) do
    set = [{"GIT_INDEX_FILE", temp}]

    with {:ok, file} <- git_line(local, worktree, ["rev-parse", "--git-path", "index"], read),
         :ok <- copy_index(Path.expand(file, worktree), temp),
         {:ok, _} <- git_line(local, worktree, ["read-tree", "-m", "-i", base], read, set),
         {:ok, _} <- git_line(local, worktree, ["add", "-u"], read, set),
         do: git_line(local, worktree, ["write-tree"], read, set)
  end

  defp free({:refused, reason}), do: {:free, {:check, reason}}
  defp free(ok), do: ok

  defp compare(local, worktree, base, temp, want, out, read) do
    case Regex.run(~r/caf-check: ([0-9a-f]+)\n(.*)\z/s, out) do
      [_, ^want, _] ->
        :synced

      [_, _tree, theirs] ->
        args = ["diff-index", "--cached", "--raw", "-z", "--no-abbrev", base]
        words = Shell.git_env([{"GIT_INDEX_FILE", temp}]) ++ [local.paths.git, "-C", worktree]

        case Shell.run(local.host, local.paths.env, words ++ args, timeout: read) do
          {:ok, %{status: 0, output: ours}} -> {:free, {:copy_differs, differs(ours, theirs)}}
          other -> {:free, {:check, other}}
        end

      nil ->
        {:cut, {:git, :check, :tree, String.slice(out, -400, 400)}}
    end
  end

  # The paths whose entries, each against the index tree, are not the same on both sides.
  defp differs(ours, theirs) do
    {ours, theirs} = {entries(ours), entries(theirs)}

    Map.keys(ours)
    |> Enum.concat(Map.keys(theirs))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(ours, &1) != Map.get(theirs, &1)))
    |> Enum.sort()
    |> Enum.take(@differs_max)
  end

  # `diff-index --raw -z`: each entry is its modes, blobs and status, then its path.
  defp entries(raw) do
    raw
    |> String.split(<<0>>)
    |> Enum.chunk_every(2, 2, :discard)
    |> Map.new(fn [meta, path] -> {path, meta} end)
  end

  # One command's outcome: done; a host side that has exited (`:free`); or one that may still
  # run on the host (`:cut`).
  defp step({:ok, %{status: 0, output: out}}, _step, _wait), do: {:ok, out}

  defp step({:ok, %{status: status, output: out}}, step, wait) do
    cond do
      out =~ "caf-copies: lock not taken" -> {:free, {:lock, wait}}
      step == :rsync -> {:cut, {:status, status, String.slice(out, -400, 400)}}
      own_exit?(step, status) -> {:free, {:git, step, status, String.slice(out, -400, 400)}}
      true -> {:cut, {:git, step, status, String.slice(out, -400, 400)}}
    end
  end

  defp step({:unknown, reason}, _step, _wait), do: {:cut, reason}
  defp step({:refused, reason}, _step, _wait), do: {:free, reason}

  # A cut's word for its kept turn's log line (F-1000).
  defp cut(:cut, stage, why), do: {:cut, "#{stage}:" <> cut_word(why)}
  defp cut(how, _stage, _why), do: how

  defp cut_word({:status, status, _out}), do: "status #{status}"
  defp cut_word({:git, step, status, _out}), do: "git_#{step} #{status}"
  defp cut_word({:timeout, %{step: _} = named}), do: Steps.words(named)
  defp cut_word(why) when is_tuple(why) and is_atom(elem(why, 0)), do: "#{elem(why, 0)}"
  defp cut_word(why) when is_atom(why), do: "#{why}"
  defp cut_word(_why), do: "other"

  # F-1000, `Copy.tla`'s `sideExit`: a step that ran on the host over ssh ended with its side's
  # own status, so the side has exited and let go of the lock. ssh's 255 says nothing of the
  # side, and 129 to 159 may be a signal's, whose child may still hold the lock's file. A push's
  # status is the local git's, as an rsync's is the local rsync's: neither says the side ended.
  defp own_exit?(step, status),
    do:
      step in [:trees, :reset, :clean, :check, :changed] and status != 255 and
        status not in 129..159

  defp last_lines(out, n), do: out |> String.split("\n", trim: true) |> Enum.take(-n)

  @doc """
  The files of the copy's tree that are not as the run's sync left them (F-894, "The compare after
  a run" above): changed, new or removed, but none git ignores. The caller's job was read dead and
  no other run has the copy yet. Options: `:timeout` and `:lock_wait` (ms), `:except`, the paths
  the run fetches, which are not named, nor is anything under them.

  Answers `{:ok, %{count: n, paths: paths}}`, at most 50 paths in order, or `{:unknown, reason}`:
  the host did not answer, or the sync kept no tree to compare with.

      Copies.changed(copies, copy, timeout: 60_000, lock_wait: 30_000, except: ["report.json"])
      #=> {:ok, %{count: 1, paths: ["lib/a.ex"]}}
  """
  @spec changed(GenServer.server(), copy, keyword) ::
          {:ok, %{count: non_neg_integer, paths: [String.t()]}} | {:unknown, term}
  def changed(copies, copy, opts) do
    wait = Keyword.fetch!(opts, :lock_wait)

    with {:ok, {path, lock}} <- tree(copy),
         {:ok, %{git: _, rm: rm}} <- Programs.take(copy.programs, host_needs(copy.programs.host)),
         {:ok, %{shim: shim}} <- call(copies, :config) do
      at = %{path: path, lock: lock, wait: wait, reach: reach(copy.programs.host, shim)}

      [env | args] =
        git_side_words(copy.programs, Map.put(at, :git, git_env(copy)), @changed, [rm])

      run = Keyword.take(opts, [:timeout, :reaper])

      with {:ok, out} <- copy.programs.host |> Shell.run(env, args, run) |> step(:changed, wait),
           [_, names] <- Regex.run(~r/caf-changed:\n(.*)\z/s, out) do
        paths =
          names |> String.split(<<0>>, trim: true) |> Enum.reject(&under?(&1, opts[:except]))

        # A name may be any bytes, and the row keeps these as JSON.
        {:ok,
         %{
           count: length(paths),
           paths: paths |> Enum.take(@differs_max) |> Enum.map(&String.replace_invalid(&1, "?"))
         }}
      else
        {_cut_or_free, reason} -> {:unknown, {:changed, reason}}
        nil -> {:unknown, {:changed, :no_answer}}
      end
    else
      {_refused_or_unknown, reason} -> {:unknown, {:changed, reason}}
    end
  end

  defp under?(path, except),
    do: Enum.any?(except || [], &(path == &1 or String.starts_with?(path, &1 <> "/")))

  @doc """
  Brings each path of `record` (a sync's record) back from the copy into `worktree`, after a
  job's end. One rsync, under the host's lock of the copy, brings the paths into a temporary
  directory in the worktree; then, path by path, the worktree's file is compared with the
  record, and the path is renamed into place only if it still matches. Otherwise the path is a
  conflict: the worktree keeps its edit, and the copy keeps its version. A path the copy does
  not have is left as it is. The temporary directory is removed whether the rsync completed or
  was cut.

  Only files and links come back (F-891). When one of the paths is a folder in the copy, nothing
  comes in. A path that a linked folder leads out of the worktree (`outside/2`) is not written;
  that is asked again right before its rename, and the paths before it have come in. Options:
  `:timeout` (ms) of the rsync, `:lock_wait` (ms), `:reaper`.

  Answers `:done`, `{:conflict, paths}`, or `{:unknown, {:fetch, why}}`: `{:folder, path}`,
  `{:outside, path}`, `{:rename, to, reason}`, or the answer of an rsync that was cut, and then
  nothing came in.
  """
  @spec fetch(GenServer.server(), copy, String.t(), map, keyword) ::
          :done | {:conflict, [String.t()]} | {:unknown, term}
  def fetch(copies, copy, worktree, record, opts) do
    with {:ok, {path, lock}} <- tree(copy),
         {:ok, %{local: local, dir: dir, shim: shim}} <- call(copies, :config) do
      n = System.unique_integer([:positive])
      temp = Path.join(worktree, "#{@fetch_prefix}#{n}")
      files = Path.join(dir, "fetch-#{n}")
      File.write!(files, Enum.join(Map.keys(record), <<0>>))
      side = host_side(copy.programs, path, lock, Keyword.fetch!(opts, :lock_wait))
      {rsh, dest} = reach(copy.programs.host, shim)

      args =
        ["-lpt", "--files-from=" <> files, "--from0", "--ignore-missing-args", "-e", rsh] ++
          ["--rsync-path=" <> side, dest <> ":" <> path <> "/", temp <> "/"]

      outcome =
        Shell.run(local.host, local.paths.rsync, args, Keyword.take(opts, [:reaper, :timeout]))

      File.rm(files)

      result =
        case outcome do
          {:ok, %{status: 0}} -> into_place(record, temp, worktree)
          other -> {:unknown, {:fetch, other}}
        end

      # A cut rsync may leave part of a file, or its own temporary files, in there.
      File.rm_rf(temp)
      result
    end
  end

  @doc """
  Removes the temporary folders a cut fetch left directly under `worktree` (a restart ends the
  fetch before it removes its own). Only a folder named as `fetch/5` names its own is removed,
  and only directly under `worktree`. Answers the names removed.

  The listing bypasses the VM's one file server (F-868), so it does not wait behind other
  processes' file calls.
  """
  @spec sweep_fetch(String.t()) :: [String.t()]
  def sweep_fetch(worktree) do
    case :prim_file.list_dir(worktree) do
      {:ok, names} ->
        for name <- Enum.map(names, &IO.chardata_to_string/1),
            fetch_name?(name),
            match?({:ok, _}, File.rm_rf(Path.join(worktree, name))),
            do: name

      {:error, _} ->
        []
    end
  end

  defp fetch_name?(@fetch_prefix <> n), do: n != "" and String.match?(n, ~r/\A\d+\z/)
  defp fetch_name?(_), do: false

  # A path in a fetch's temporary folder. `fetch/5` makes it only directly under the worktree.
  defp fetch_path?(path), do: path |> String.split("/", parts: 2) |> hd() |> fetch_name?()

  @doc """
  The ones of `paths`, relative to `worktree`, whose folder is not in it once each link on the
  way is followed. The last part may be a link itself: a fetch replaces it, and never follows it.

      [] = Copies.outside("/w", ["out/report.json"])
  """
  @spec outside(String.t(), [String.t()]) :: [String.t()]
  def outside(worktree, paths) do
    root = PhysicalPath.resolve(worktree)

    Enum.reject(
      paths,
      &under_root?(root, PhysicalPath.resolve(Path.dirname(Path.join(worktree, &1))))
    )
  end

  defp under_root?({:ok, root}, {:ok, folder}),
    do: folder == root or String.starts_with?(folder, root <> "/")

  defp under_root?(_, _), do: false

  # rsync brings a named folder with nothing in it, which would read as a fetch that is done.
  defp into_place(record, temp, worktree) do
    folder? = &match?({:ok, %{type: :directory}}, File.lstat(Path.join(temp, &1)))

    case record |> Map.keys() |> Enum.sort() |> Enum.find(folder?) do
      nil -> each_into_place(record, temp, worktree)
      path -> {:unknown, {:fetch, {:folder, path}}}
    end
  end

  defp each_into_place(record, temp, worktree) do
    record
    |> Enum.sort()
    |> Enum.reduce_while([], fn {p, recorded}, conflicts ->
      cond do
        not exists?(Path.join(temp, p)) -> {:cont, conflicts}
        outside(worktree, [p]) != [] -> {:halt, {:unknown, {:fetch, {:outside, p}}}}
        record(worktree, [p]) != %{p => recorded} -> {:cont, [p | conflicts]}
        true -> rename(Path.join(temp, p), Path.join(worktree, p), conflicts)
      end
    end)
    |> case do
      [] -> :done
      [_ | _] = conflicts -> {:conflict, Enum.reverse(conflicts)}
      unknown -> unknown
    end
  end

  defp rename(from, to, conflicts) do
    with :ok <- File.mkdir_p(Path.dirname(to)), :ok <- File.rename(from, to) do
      {:cont, conflicts}
    else
      {:error, reason} -> {:halt, {:unknown, {:fetch, {:rename, to, reason}}}}
    end
  end

  @doc """
  Removes the copy from its host, with its lock (F-323, F-667, `model/tla/Evict.tla`). It
  takes the copy's turn as a removal first, so it is refused `{:turn_held, holder, until}`
  while a run holds it, and `{:project_busy, name}` while a run holds another copy of its
  project on the host, whose push may seed from this one (F-662). The removal is one host step
  under the copy's own lock, taken at once or not at all: the folder is renamed out of every
  run's reach, `<project>/.gone-…`, and the lock file removed; then the renamed folder is
  deleted, with any a cut removal of the project left. A lock held is refused `:locked`. A
  `mv` that ran and failed is refused `{:rm, status, output}` and the copy stays; a host that
  did not answer (ssh's 255, or no exit) is `{:unknown, {:rm, answer}}`, and the turn is kept
  until the step can no longer begin. Options: `:timeout` (ms).
  """
  @spec remove(GenServer.server(), copy, keyword) ::
          {:ok, :removed} | {:refused, term} | {:unknown, term}
  def remove(copies, copy, opts) do
    timeout = Keyword.fetch!(opts, :timeout)

    with {:ok, _} <- place(copy),
         {:ok, _} <- Programs.take(copy.programs, @remove_needs),
         {:ok, :taken} <- call(copies, {:take_removal, key(copy), nil}) do
      case remove_taken(copies, copy, timeout) do
        {:ok, :removed} = removed ->
          clear(copy, nil, timeout)
          removed

        {kind, why, _until} ->
          {kind, why}

        not_begun ->
          not_begun
      end
    end
  end

  @doc """
  Removes one numbered copy, so the next run that takes its number builds it from nothing (F-923): for
  a person or an app that does not trust an old build. `copy`'s `name` says which; `nil` is the one of
  the project used last on the host. It goes by an eviction's own step (`evict/4`, `Evict.tla`), so it is
  refused by the same names while something may run in it: `{:turn_held, holder, until}`,
  `{:project_busy, name}`, `:in_use` (a job, or a run that holds it) and `:locked`. A copy with no number
  is refused, `{:not_numbered, name}`: a stopped service may keep its data there. `:no_copy` when the
  project has none by that name there. Options: `:timeout` (ms) of each host step. Answers the name.

      {:ok, "+copy-2"} = Copies.fresh(copies, %{copy | name: nil}, timeout: 30_000)
  """
  @spec fresh(GenServer.server(), map, keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def fresh(copies, %{name: name} = copy, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    {host, project, _} = key(copy)

    with true <- (name == nil or Keep.numbered?(name)) || {:refused, {:not_numbered, name}},
         {:ok, _} <- Programs.take(copy.programs, @remove_needs),
         {:ok, %{in_use: in_use}} <- call(copies, :config),
         rows when is_list(rows) <- call(copies, :turns),
         mine = for(%{host: ^host, project: ^project} = r <- rows, Keep.numbered?(r.name), do: r),
         mine = Enum.filter(mine, &(name in [nil, &1.name])),
         %{name: found} <- Enum.max_by(mine, &(&1.used || 0), fn -> {:refused, :no_copy} end),
         copy = %{copy | name: found},
         {:ok, _} <- place(copy) do
      case evict_one(copies, copy, nil, %{in_use: in_use, timeout: timeout}) do
        {:ok, :removed} ->
          clear(copy, nil, timeout)
          {:ok, found}

        {:kept, why} ->
          {:refused, why}

        {:stop, why} ->
          {:unknown, why}

        {:unknown, why, _until} ->
          {:unknown, why}

        other ->
          other
      end
    end
  end

  @doc """
  Evicts copies of `copy`'s host for the run that holds `copy`'s turn and has not synced it yet
  (F-667, `model/tla/Evict.tla`): the numbered copies above their project's declared number first
  (`:numbers`, F-923), then all others, each of the two by oldest last use. Only a new copy evicts, one with no
  last use: `{:ok, :not_new}` otherwise. `limits` is the host's `%{max: count, floor: bytes}`:
  copies go while the host has more than `max` copies (`copy` counted) or less than `floor`
  bytes free in its directory, read by the host's `df` after each removal. At most
  16 copies are tried in one pass. Each goes as `remove/3` removes one, and is kept when:
  its turn is held, a run holds another copy of its project (`{:project_busy, name}`), a job
  or service may run in it (`:in_use`, read once its turn is taken), or its lock is held
  (`:locked`). Options: `:timeout` (ms) of each host step.

  Answers `{:ok, %{count: n, free: bytes, evicted: [{project, name}], kept: [%{project:,
  name:, why:}], stop: why}}`, `stop` being `:within` (the bounds hold), `:none_left`,
  `:batch`, or why the pass stopped early (`{:in_use, reason}`, `{:cut, name}`). `free` is
  `{:unknown, reason}` when the host has no `df` or did not answer; the count still applies.
  A removal of a copy of `copy`'s own project cut by a drop refuses the run `{:turn_held,
  "copies:remove", until}`, a wait: its push may seed from that copy until then.

      {:ok, %{evicted: [{"web", "old-fix"}], stop: :within}} =
        Copies.evict(copies, copy, %{max: 20, floor: 10_737_418_240}, timeout: 60_000)
  """
  @spec evict(GenServer.server(), copy, %{max: pos_integer, floor: non_neg_integer}, keyword) ::
          {:ok, map | :not_new} | {:refused, term} | {:unknown, term}
  def evict(copies, copy, limits, opts) do
    timeout = Keyword.fetch!(opts, :timeout)

    with {:ok, _} <- place(copy),
         {:ok, %{in_use: in_use, numbers: numbers}} <- call(copies, :config),
         {:ok, rows} when is_list(rows) <- call(copies, {:host_rows, key(copy)}) do
      own = key(copy)
      free = clear(copy, copy.project, timeout)
      st = %{count: length(rows), free: free, evicted: [], kept: []}

      # A copy named by hand is not told from a worktree's: it may be a deploy build's or a stopped
      # service's. So its last use alone orders it.
      candidates =
        rows
        |> Enum.reject(&(row_key(&1) == own))
        |> Enum.sort_by(&{not Keep.above?(&1.name, numbers[&1.project]), &1.used || 0, &1.name})

      pass(
        copies,
        %{copy: copy, limits: limits, in_use: in_use, timeout: timeout},
        candidates,
        st,
        0
      )
    end
  end

  # Each candidate in turn while the host is over a bound; the run's own copy is never one.
  defp pass(copies, p, candidates, st, tried) do
    cond do
      not over?(st, p.limits) -> {:ok, Map.put(st, :stop, :within)}
      tried >= @evict_batch -> {:ok, Map.put(st, :stop, :batch)}
      candidates == [] -> {:ok, Map.put(st, :stop, :none_left)}
      true -> try_one(copies, p, candidates, st, tried)
    end
  end

  defp try_one(copies, p, [row | rest], st, tried) do
    target = %{programs: p.copy.programs, dir: p.copy.dir, project: row.project, name: row.name}

    named =
      &Map.update!(st, :kept, fn kept ->
        kept ++ [%{project: row.project, name: row.name, why: &1}]
      end)

    case evict_one(copies, target, key(p.copy), p) do
      {:ok, :removed} ->
        free = clear(target, row.project, p.timeout)

        st = %{
          st
          | count: st.count - 1,
            free: free,
            evicted: st.evicted ++ [{row.project, row.name}]
        }

        pass(copies, p, rest, st, tried + 1)

      {:kept, why} ->
        pass(copies, p, rest, named.(why), tried + 1)

      {:stop, why} ->
        {:ok, Map.put(named.(why), :stop, why)}

      {:unknown, _why, until} when row.project == p.copy.project ->
        {:refused, {:turn_held, @removal, until}}

      {:unknown, why, _until} ->
        {:ok, Map.put(named.(why), :stop, {:cut, row.name})}

      {:refused, why} ->
        pass(copies, p, rest, named.(why), tried + 1)

      {:unknown, why} ->
        {:ok, Map.put(named.(why), :stop, why)}
    end
  end

  defp over?(%{count: count, free: free}, %{max: max, floor: floor}),
    do: count > max or (is_integer(free) and free < floor)

  # The turn first, then whether a job or service may run there: a run starts only under the
  # turn, and its row is written before it takes it (Evict.tla's EvictCheck).
  defp evict_one(_copies, _target, _own, %{in_use: nil}), do: {:stop, {:in_use, :none}}

  defp evict_one(copies, target, own, p) do
    with {:ok, :taken} <- call(copies, {:take_removal, key(target), own}) do
      case p.in_use.(target.programs.host.name) do
        {:ok, used} ->
          if {target.project, target.name} in used,
            do: give_back_kept(copies, target, :in_use),
            else: remove_taken(copies, target, p.timeout) |> kept_on_refusal()

        {:unknown, why} ->
          give_back(copies, target, @removal)
          {:stop, {:in_use, why}}
      end
    else
      {:refused, why} -> {:kept, why}
      {:unknown, why} -> {:stop, why}
    end
  end

  defp give_back_kept(copies, copy, why) do
    give_back(copies, copy, @removal)
    {:kept, why}
  end

  defp kept_on_refusal({:refused, why, _until}), do: {:kept, why}
  defp kept_on_refusal(other), do: other

  # The removal holds the turn: its row reads `syncing` until `until`, by when its host step
  # has run or can no longer begin (it takes the lock at once or not at all). Removed deletes
  # the row; refused frees the turn; a cut keeps it, `cut`, until `until`.
  defp remove_taken(copies, copy, timeout) do
    until = System.os_time(:millisecond) + timeout

    with {:ok, _} <- call(copies, {:begin_removal, key(copy), until}) do
      case rename_out(copy, timeout) do
        :removed ->
          with {:ok, :removed} <- call(copies, {:delete, key(copy)}), do: {:ok, :removed}

        {kind, why} ->
          how = if kind == :refused, do: :free, else: {:cut, "removal"}
          # Not `:keep`, a setup step's: a refused removal takes no mark off (F-923).
          call(copies, {:finish, key(copy), @removal, how, nil, :removal})
          {kind, why, until}
      end
    end
  end

  defp rename_out(copy, timeout) do
    {:ok, {path, lock}} = place(copy)
    %{sh: sh, flock: flock, mv: mv, rm: rm} = copy.programs.paths
    unique = "#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"
    gone = Path.join(Path.dirname(path), ".gone-#{copy.name}-#{unique}")
    args = ["-c", @remove_side, "caf-copies", sh, flock, @rename, mv, rm, path, lock, gone]

    case Shell.run(copy.programs.host, sh, args, timeout: timeout) do
      {:ok, %{status: 0}} ->
        :removed

      {:ok, %{status: 75, output: out}} ->
        if out =~ @lock_held, do: {:refused, :locked}, else: {:refused, {:rm, 75, out}}

      {:ok, %{status: s, output: out}} when s != 255 ->
        {:refused, {:rm, s, String.slice(out, -400, 400)}}

      other ->
        {:unknown, {:rm, other}}
    end
  end

  # Deletes what removals of `project` renamed out, then reads the host's free bytes with `df`,
  # when it has one. With `project` nil, only the copy's own project folder is cleared.
  defp clear(copy, project, timeout) do
    {:ok, {path, _lock}} = place(%{copy | project: project || copy.project})
    df = Map.get(copy.programs.paths, :df, "")
    args = ["-c", @clear, "caf-copies", copy.programs.paths.rm, Path.dirname(path), df, copy.dir]

    case Shell.run(copy.programs.host, copy.programs.paths.sh, args, timeout: timeout) do
      {:ok, %{status: 0}} when df == "" -> {:unknown, {:no_program, :df}}
      {:ok, %{status: 0, output: out}} -> df_free(out)
      other -> {:unknown, {:df, other}}
    end
  end

  # POSIX `df -P -k`'s last line: the device, its 1024-byte blocks, used, available, ...
  defp df_free(out) do
    with [line | _] <- out |> String.split("\n", trim: true) |> Enum.reverse(),
         [_dev, _blocks, _used, avail | _] <- String.split(line),
         {n, ""} <- Integer.parse(avail) do
      n * 1024
    else
      _ -> {:unknown, {:df, String.slice(out, -400, 400)}}
    end
  end

  defp row_key(row), do: {row.host, row.project, row.name}

  # A cut sync's turn waits for its host side; a free one (nothing of it is left on the host,
  # such as a host side that said it never took the lock) goes back at once.
  defp finish(copies, copy, run, {current, _worktree, _head} = synced, record, outcome) do
    {how, answer} =
      case outcome do
        :synced -> {:synced, {:ok, %{record: record, files: length(current)}}}
        {how, reason} -> {cut(how, :sync, reason), {:refused, {:sync, reason}}}
      end

    with :ok <- call(copies, {:finish, key(copy), run, how, copy.tree, synced}), do: answer
  end

  # The worktree's head commit, or `:none` for a head with no commit yet.
  defp head(local, worktree, read) do
    args = ["-C", worktree, "rev-parse", "--verify", "-q", "HEAD"]

    case Shell.run(local.host, local.paths.env, git(local, args), timeout: read) do
      {:ok, %{status: 0, output: out}} -> {:ok, String.trim(out)}
      {:ok, %{status: 1, output: ""}} -> {:ok, :none}
      other -> {:refused, {:git, other}}
    end
  end

  # The worktree's index as a tree, and a commit of it when it is not the head's tree (F-343).
  # `write-tree` writes its cache into the index file it reads, so it reads a copy of the
  # worktree's, named by the call's own `GIT_INDEX_FILE`: the worktree's index is never written,
  # nor locked under the agent's own git. git renames a new index into place whole, so the copy
  # is one version or the other. A worktree with no index file yet has an empty one.
  defp index(local, worktree, head, dir, read) do
    temp = Path.join(dir, "index-#{System.unique_integer([:positive])}")

    try do
      with {:ok, file} <- git_line(local, worktree, ["rev-parse", "--git-path", "index"], read),
           :ok <- copy_index(Path.expand(file, worktree), temp),
           {:ok, tree} <-
             git_line(local, worktree, ["write-tree"], read, [{"GIT_INDEX_FILE", temp}]),
           {:ok, base} <- base_tree(local, worktree, head, read) do
        if tree == base,
          do: {:ok, %{tree: tree, commit: nil}},
          else: index_commit(local, worktree, head, tree, read)
      end
    after
      File.rm(temp)
    end
  end

  # The copy keeps the index file's time. git hashes an entry again when its file's time is not
  # before the index's, so a copy with a later time hides an edit of the same size made in the
  # second the entry was written (F-740). The time is read first: an index renamed into place
  # between the two only looks older, and then more is hashed.
  defp copy_index(file, temp) do
    with {:ok, %{mtime: time}} <- File.stat(file, time: :posix),
         :ok <- File.cp(file, temp),
         :ok <- File.touch(temp, time) do
      :ok
    else
      {:error, :enoent} -> :ok
      {:error, reason} -> {:refused, {:index, {:copy, file, reason}}}
    end
  end

  # The head's tree, or for a head with no commit the empty tree, as this repository hashes it.
  defp base_tree(local, worktree, :none, read),
    do: git_line(local, worktree, ["hash-object", "-t", "tree", "/dev/null"], read)

  defp base_tree(local, worktree, head, read),
    do: git_line(local, worktree, ["rev-parse", "--verify", "-q", head <> "^{tree}"], read)

  defp index_commit(local, worktree, head, tree, read) do
    parent = if head == :none, do: [], else: ["-p", head]
    args = ["commit-tree", "--no-gpg-sign", "-m", "caf-sync-index" | parent] ++ [tree]

    with {:ok, commit} <- git_line(local, worktree, args, read, @index_commit),
         do: {:ok, %{tree: tree, commit: commit}}
  end

  # One git command in the worktree whose answer is one line. One that fails, as `write-tree`
  # does on an index with conflicts, refuses the sync.
  defp git_line(local, worktree, args, read, set \\ []) do
    words = Shell.git_env(set) ++ [local.paths.git, "-C", worktree | args]

    case Shell.run(local.host, local.paths.env, words, timeout: read) do
      {:ok, %{status: 0, output: out}} -> {:ok, String.trim(out)}
      {:ok, %{status: status, output: out}} -> {:refused, {:index, status, out}}
      other -> {:refused, {:index, other}}
    end
  end

  # A fetch's temporary folder is untracked and not ignored, so git lists it, but it is never
  # part of the copy, and its rename into place can remove its files while the rsync reads them.
  # Only the paths the worktree has: `--cached` also lists a file removed and not staged, which
  # rsync would answer 24 for once its folder is gone too. Such a path goes as gone (`gone/2`).
  # git's `--deleted` names them, in a fraction of the time a stat of each path here takes.
  defp list(local, worktree, read) do
    with {:ok, listed} <-
           ls_files(local, worktree, ["--cached", "--others", "--exclude-standard"], read),
         {:ok, deleted} <- ls_files(local, worktree, ["--deleted"], read) do
      left_out = MapSet.new(deleted)
      keep? = &(not fetch_path?(&1) and not MapSet.member?(left_out, &1))
      {:ok, listed |> Enum.uniq() |> Enum.filter(keep?)}
    end
  end

  defp ls_files(local, worktree, flags, read) do
    args = ["-C", worktree, "ls-files", "-z" | flags]

    case Shell.run(local.host, local.paths.env, git(local, args), timeout: read) do
      {:ok, %{status: 0, output: out}} -> {:ok, String.split(out, <<0>>, trim: true)}
      other -> {:refused, {:git, other}}
    end
  end

  # `env`'s words for this machine's git with `args`, none of git's variables of the VM kept.
  defp git(local, args), do: Shell.git_env() ++ [local.paths.git | args]

  defp record(worktree, paths) do
    Map.new(paths, fn p ->
      file = Path.join(worktree, p)

      case File.stat(file, time: :posix) do
        {:ok, %{type: :regular, size: size, mtime: mtime}} ->
          hash = :crypto.hash(:sha256, File.read!(file)) |> Base.encode16(case: :lower)
          {p, %{size: size, mtime: mtime, hash: hash}}

        _ ->
          {p, :absent}
      end
    end)
  end

  # What the rsync names for the paths an earlier sync sent that this sync's list does not name.
  # rsync answers 24, "vanished", for a named path whose folder is missing, and a cut
  # keeps those paths in `sent`, so naming one would cut every later sync (F-657). So each path
  # is named by its topmost folder that is missing, which `--force` removes whole; a path under
  # a folder now a file or a link is not named, as the list names that file, which `--force`
  # puts in the folder's place; a path that is still there is not named either.
  defp gone(worktree, paths) do
    paths |> Enum.flat_map(&gone_name(worktree, [], String.split(&1, "/"))) |> Enum.uniq()
  end

  defp gone_name(worktree, above, [last]) do
    path = Enum.join(above ++ [last], "/")
    if exists?(Path.join(worktree, path)), do: [], else: [path]
  end

  defp gone_name(worktree, above, [folder | rest]) do
    path = Enum.join(above ++ [folder], "/")

    case File.lstat(Path.join(worktree, path)) do
      {:ok, %{type: :directory}} -> gone_name(worktree, above ++ [folder], rest)
      {:error, :enoent} -> [path]
      _ -> []
    end
  end

  defp exists?(path), do: match?({:ok, _}, File.lstat(path))

  # rsync's and git's own ssh starts these lines on the host, not `Shell`, so each is built by
  # `Shell.remote_line/2`, which sets the host's locale as every command `Shell` sends does.
  defp host_side(programs, path, lock, wait) do
    %{sh: sh, mkdir: mkdir, flock: flock, rsync: rsync} = programs.paths
    secs = :erlang.float_to_binary(wait / 1000, decimals: 3)
    words = [sh, "-c", @host_side, "caf-copies", mkdir, flock, rsync, path, lock, secs]
    Shell.remote_line(programs.host, awake(programs) ++ words)
  end

  defp send_side(programs, at) do
    %{sh: sh, mkdir: mkdir, flock: flock, rsync: rsync, git: git, sleep: sleep} = programs.paths
    secs = :erlang.float_to_binary(at.wait / 1000, decimals: 3)
    side = [mkdir, flock, rsync, at.path, at.lock, secs, sh, @send, git, sleep, at.token]
    words = [sh, "-c", @send_side, "caf-copies" | side]
    Shell.remote_line(programs.host, awake(programs) ++ words)
  end

  # A git step's host side as one line for a remote shell (git push's `--receive-pack`).
  defp git_side(programs, at, script, args),
    do: Shell.remote_line(programs.host, git_side_words(programs, at, script, args))

  # The host's env clears git's variables there too: the host's environment, or this VM's that
  # the local stand-in for ssh passes on, never names the repository the step acts on.
  defp git_side_words(programs, at, script, args) do
    %{sh: sh, mkdir: mkdir, flock: flock, git: git, env: env} = programs.paths
    secs = :erlang.float_to_binary(at.wait / 1000, decimals: 3)
    side = [mkdir, flock, sh, git, at.path, at.lock, secs, script | args]
    [env | Shell.git_env(at.git)] ++ awake(programs) ++ [sh, "-c", @git_side, "caf-copies" | side]
  end

  # F-663: on an `awake` host each host side runs beside caffeinate, which waits on its pid, so
  # the host stays awake for the side's whole life, its lock's wait included.
  defp awake(programs),
    do: Host.awake_argv(programs.host, programs.paths.sh, Map.get(programs.paths, :caffeinate))

  # rsync splits `-e` on whitespace, so a home with a space (F-169) needs the shim quoted.
  defp reach(%Host{reach: :local}, shim), do: {Shell.shell_quote(shim), "localhost"}
  # rsync splits `-e` on whitespace and honors quotes, so each word goes quoted.
  defp reach(%Host{reach: {:ssh, ssh, dest}} = host, _) do
    words = [ssh | Host.ssh_options(host)] ++ ["-o", "BatchMode=yes"]
    {Enum.map_join(words, " ", &Shell.shell_quote/1), dest}
  end

  defp key(%{programs: programs} = copy), do: {programs.host.name, copy.project, copy.name}
  # A turn's own row, as `turns/1` reads it (F-760).
  defp key(%{host: host} = turn) when is_binary(host), do: {host, turn.project, turn.name}

  defp call(copies, request) do
    GenServer.call(copies, request, @call)
  catch
    :exit, reason -> {:unknown, {:copies, reason}}
  end

  @impl true
  def init(opts) do
    dir = Keyword.fetch!(opts, :dir)
    local = Keyword.fetch!(opts, :programs)

    with {:ok, %{sh: sh}} <- Programs.take(local, [:git, :rsync, :sh, :env]),
         :ok <- File.mkdir_p(dir),
         {:ok, db} <- Table.open(Path.join(dir, "copies.db")) do
      # The workstation's stand-in for ssh: it drops the host name and runs the command, so
      # the host side is the same on every host. Written whole, then renamed into place.
      shim = Path.join(dir, "local-rsh")
      File.write!(shim <> ".new", "#!#{sh}\nshift\nexec #{sh} -c \"$*\"\n")
      File.chmod!(shim <> ".new", 0o755)
      File.rename!(shim <> ".new", shim)
      notify = Keyword.get(opts, :notify, fn _ -> :ok end)
      git = %{git_config: Keyword.get(opts, :git_config), homes: Keyword.get(opts, :homes, [])}
      checkouts = Keyword.get(opts, :checkouts, %{})
      state = %{db: db, local: local, dir: dir, shim: shim, notify: notify, checkouts: checkouts}
      state = Map.merge(state, %{setups: Keyword.get(opts, :setups, %{}), in_use: opts[:in_use]})

      declared = %{
        keeps: Keyword.get(opts, :keeps, %{}),
        numbers: Keyword.get(opts, :numbers, %{})
      }

      state = Map.merge(state, declared)
      # `watched`: each held turn's key to the monitor of its holder's process and its run;
      # `ended`: a holder's end whose write met a busy store, settled at the copy's next take.
      state = Map.merge(state, %{watched: %{}, ended: %{}})
      # `waiters`: each key's callers of `await_free/3` and their timers; `checks`: the `until`
      # each such key's turn frees by, with a check due then.
      state = Map.merge(state, %{waiters: %{}, checks: %{}})
      # `settles`: the rows a restart ended, as `settle/1` writes them after the start (F-810).
      state = Map.put(state, :settles, settles(db))
      {:ok, Map.merge(state, git), {:continue, :settle}}
    else
      {:error, reason} -> {:stop, {:dir, reason}}
      refused -> {:stop, refused}
    end
  end

  # A restart ended every call: a turn taken or synced started nothing and goes back; a sync
  # under way is cut, its host side may still take the lock until its `until`; a start being
  # sent is its caller's to settle by reading the host.
  defp settles(db) do
    for %{state: state} = row <- Table.all(db), state in ~w(taken synced syncing) do
      key = {row.host, row.project, row.name}

      if state == "syncing",
        do: {key, tap(%{row | state: "cut"}, &log_kept(&1, "restart"))},
        else: {key, %{row | state: "free", holder: nil, until: nil}}
    end
  end

  # The rows `init` read are written after the start (F-810), so a busy store fails no start.
  # Each call writes them first, so no call of this start writes a row before they are, and each
  # is still the row as the earlier start left it. Until then a call answers
  # `{:unknown, :store_busy}`, as a busy store does, and a reader of the file sees the earlier
  # start's turns still held. A busy store leaves them to the `:settle` timer too.
  @impl true
  def handle_continue(:settle, s), do: {:noreply, settling(s)}

  # A guarded step of its own, kept before the call's work runs: a later write in the same guard
  # that met the busy store would give back `settles`, and the next call would write them again
  # over a turn this start took since.
  defp settled(s), do: Skip.write(__MODULE__, s, fn -> settle(s) end)

  defp settling(s) do
    case settled(s) do
      {:ok, s} -> s
      {:busy, s} -> tap(s, fn _ -> Process.send_after(self(), :settle, @settle) end)
    end
  end

  # `nil` once written. A start that ended no row still cues, as `init` did before it wrote here:
  # a reader of `Copies` hears that the start is done.
  defp settle(%{settles: nil} = s), do: s

  defp settle(s) do
    for {key, row} <- s.settles, do: Table.put(s.db, key, row)
    cue(s.notify)
    %{s | settles: nil}
  end

  @impl true
  def handle_call(request, from, state) do
    answer =
      case settled(state) do
        {:ok, s} -> Skip.call(s, fn -> handle_request(request, from, s) end)
        {:busy, s} -> {:reply, {:unknown, :store_busy}, s}
      end

    case answer do
      {:reply, answer, s} -> {:reply, answer, wake(s)}
      {:noreply, s} -> {:noreply, wake(s)}
    end
  end

  defp handle_request(:config, _from, s),
    do:
      {:reply, {:ok, Map.take(s, [:local, :dir, :shim, :git_config, :homes, :in_use, :numbers])},
       s}

  defp handle_request(:turns, _from, s), do: {:reply, Table.all(s.db), s}

  defp handle_request({:first?, key}, _from, s) do
    first = match?(%{used: used} when used != nil, Table.get(s.db, key)) == false
    {:reply, {:ok, first}, s}
  end

  # F-667 (Evict.tla's TakeGuard): a run's push may seed from any copy of its project on the
  # host (F-662), so no copy of the project is taken while a removal holds one; it waits.
  defp handle_request({:take, key, run}, {pid, _}, s) do
    s = settle_ended(s, key)

    case blocker(s, key) do
      nil ->
        row = Table.get(s.db, key)
        put(s, key, Map.merge(kept(row), %{holder: run, state: "taken"}))
        {:reply, {:ok, :taken}, watch(s, key, run, pid)}

      row ->
        {:reply, {:refused, {:turn_held, row.holder, held_until(row)}}, s}
    end
  end

  # F-746: a caller waits for the turn to free; `wake/1` answers it, or its timer does.
  defp handle_request({:await_free, key, ms}, from, s) do
    s = settle_ended(s, key)

    if blocker(s, key) == nil do
      {:reply, {:ok, :free}, s}
    else
      timer = Process.send_after(self(), {:await_end, key, from}, ms)

      {:noreply,
       %{s | waiters: Map.update(s.waiters, key, [{from, timer}], &[{from, timer} | &1])}}
    end
  end

  # A removal's take (Evict.tla's EvictGuard): the copy is free, and no run holds another copy
  # of its project on the host, but `evictor`'s, which syncs only once its eviction ends.
  defp handle_request({:take_removal, key, evictor}, {pid, _}, s) do
    s = settle_ended(s, key)
    row = Table.get(s.db, key)

    busy =
      Enum.find(
        siblings(s.db, key),
        &(row_key(&1) != evictor and &1.holder != @removal and not free?(&1))
      )

    cond do
      not free?(row) ->
        {:reply, {:refused, {:turn_held, row.holder, held_until(row)}}, s}

      busy ->
        {:reply, {:refused, {:project_busy, busy.name}}, s}

      true ->
        put(s, key, Map.merge(kept(row), %{holder: @removal, state: "taken"}))

        {:reply, {:ok, :taken}, watch(s, key, @removal, pid)}
    end
  end

  # The removal's host step is sent: its turn reads `syncing` until `until`, and a cut keeps it.
  defp handle_request({:begin_removal, key, until}, {pid, _}, s) do
    s
    |> with_turn(key, @removal, ["taken"], fn row ->
      put(s, key, %{row | state: "syncing", until: until})
      {:ok, :begun}
    end)
    |> watch_on_ok(key, @removal, pid)
  end

  # Every copy of the host, for an eviction, unless `key`'s copy has a last use: only a new
  # copy evicts.
  defp handle_request({:host_rows, {host, _, _} = key}, _from, s) do
    case Table.get(s.db, key) do
      %{used: used} when is_integer(used) -> {:reply, {:ok, :not_new}, s}
      _ -> {:reply, {:ok, Table.of_host(s.db, host)}, s}
    end
  end

  defp handle_request({:own_tree, project}, _from, s) do
    answer =
      case Map.fetch(s.checkouts, project) do
        {:ok, path} when is_binary(path) ->
          name = Path.basename(path)
          if name =~ @tree, do: {:ok, name}, else: {:refused, {:bad_checkout, project}}

        _ ->
          {:refused, {:no_checkout, project}}
      end

    {:reply, answer, s}
  end

  # A setup step (F-617) begins only once the trees are synced, and changes no sent paths.
  defp handle_request({:setup_of, project}, _from, s),
    do: {:reply, {:ok, Map.get(s.setups, project)}, s}

  # The process that begins a step holds the turn from now on: it is the one a cut follows.
  defp handle_request({:begin, key, run, until, _tree, :keep}, {pid, _}, s) do
    s
    |> with_turn(key, run, ["synced"], fn row ->
      # A step cut in the middle may leave a build half done, and its caller may be gone by then
      # (F-923, CopyPick.tla's `SyncCut`), so the mark is there before it starts.
      put(s, key, %{row | state: "syncing", until: until, trees: cut_trees(row, true)})
      {:ok, []}
    end)
    |> watch_on_ok(key, run, pid)
  end

  # The trees go from the row once they are gone from the host. Till then each reads cut.
  defp handle_request({:begin_trees, key, run, until, names}, {pid, _}, s) do
    s
    |> with_turn(key, run, ["taken"], fn row ->
      trees = Table.trees(row)

      case Map.keys(trees) -- names do
        [] ->
          {:ok, []}

        gone ->
          trees = JSON.encode!(Map.merge(trees, Map.new(gone, &{&1, %{cut: true}})))
          put(s, key, %{row | state: "syncing", until: until, trees: trees})
          {:ok, gone}
      end
    end)
    |> watch_on_ok(key, run, pid)
  end

  defp handle_request({:numbered, host, project}, _from, s) do
    own = if path = s.checkouts[project], do: Path.basename(path)

    rows =
      for %{project: ^project} = row <- Table.of_host(s.db, host), Keep.numbered?(row.name) do
        entry = Map.get(Table.trees(row), own, %{})
        # What a cut left is built from nothing, so it is near no worktree.
        whole = if entry["cut"], do: %{}, else: entry
        %{name: row.name, worktree: whole["worktree"], commit: whole["commit"], free: free?(row)}
      end

    {:reply, {:ok, rows}, s}
  end

  defp handle_request({:begin, key, run, until, tree, {current, worktree}}, {pid, _}, s) do
    s
    |> with_turn(key, run, ["taken", "synced"], fn row ->
      {previous, others} = sent(row.sent, tree)
      sent = Enum.join(others ++ in_tree(tree, Enum.uniq(previous ++ current)), <<0>>)
      {cleans, trees} = begun(s, row, tree, worktree)
      put(s, key, %{row | state: "syncing", until: until, sent: sent, trees: trees})
      {:ok, {previous, cleans}}
    end)
    |> watch_on_ok(key, run, pid)
  end

  # A cut or freed turn no longer follows its holder's process.
  defp handle_request({:finish, key, run, how, tree, current}, _from, s) do
    s
    |> with_turn(key, run, ["syncing"], fn row ->
      case how do
        # Every tree is synced before the first step (`Held.ready/4`), so the only marks here are
        # the steps' own, and all of them go. A step before a tree's sync would take off the mark
        # of a killed job.
        :synced when current == :keep ->
          put(s, key, %{row | state: "synced", used: now(), trees: cut_trees(row, false)})

        # Nothing is synced yet: the turn is as the run took it.
        :synced when elem(current, 0) == :gone ->
          {:gone, gone} = current
          trees = row |> Table.trees() |> Map.drop(gone) |> JSON.encode!()

          sent =
            Enum.reduce(gone, row.sent, fn tree, sent ->
              {_gone, others} = sent(sent, tree)
              Enum.join(others, <<0>>)
            end)

          put(s, key, %{row | state: "taken", until: nil, sent: sent, trees: trees})

        :synced ->
          {current, worktree, head} = current
          {_previous, others} = sent(row.sent, tree)
          sent = Enum.join(others ++ in_tree(tree, current), <<0>>)
          # The sweep may have removed the worktree since the sync began (`forget/2`).
          named = if Table.trees(row)[tree]["from"] == worktree, do: worktree
          entry = %{worktree: named, commit: if(head != :none, do: head)}
          trees = if row.trees, do: row |> Table.trees() |> Map.put(tree, entry) |> JSON.encode!()
          put(s, key, %{row | state: "synced", sent: sent, used: now(), trees: trees})

        {:cut, word} ->
          s |> put(key, %{row | state: "cut"}) |> tap(fn _ -> log_kept(row, word) end)

        # A step that ended by itself left no build cut, whatever its status.
        :free when current == :keep ->
          trees = cut_trees(row, false)
          put(s, key, %{row | state: "free", holder: nil, until: nil, trees: trees})

        :free ->
          put(s, key, %{row | state: "free", holder: nil, until: nil})
      end
    end)
    |> unwatch_on(:ok, key, how == :free or match?({:cut, _}, how))
  end

  # A start being sent is kept at its holder's end, so its holder's end changes nothing: the
  # watch from the take or the last step stays, and finds the row `starting`.
  defp handle_request({:starting, key, run}, _from, s),
    do: with_turn(s, key, run, ["synced"], &put(s, key, %{&1 | state: "starting", used: now()}))

  defp handle_request({:forget, path}, _from, s) do
    of = &(is_binary(&1) and (&1 == path or String.starts_with?(&1, path <> "/")))

    named =
      for %{name: name} = row <- Table.all(s.db),
          Keep.numbered?(name),
          trees = Table.trees(row),
          left = Map.new(trees, fn {tree, e} -> {tree, Map.reject(e, &of.(elem(&1, 1)))} end),
          left != trees,
          do: put(s, row_key(row), %{row | trees: JSON.encode!(left)})

    {:reply, {:ok, length(named)}, s}
  end

  defp handle_request({:mark_cut, key}, _from, s) do
    row = Table.get(s.db, key)

    if Table.trees(row) == %{} do
      {:reply, {:refused, :never_synced}, s}
    else
      put(s, key, %{row | trees: cut_trees(row, true)})
      {:reply, {:ok, :marked}, s}
    end
  end

  defp handle_request({:give_back, key, run}, _from, s) do
    s
    |> with_turn(key, run, ~w(taken synced starting), fn row ->
      put(s, key, %{row | state: "free", holder: nil, until: nil})
      {:ok, :given}
    end)
    |> unwatch_on({:ok, :given}, key, true)
  end

  defp handle_request({:delete, key}, _from, s) do
    s
    |> with_turn(key, @removal, ["taken", "syncing"], fn _ ->
      delete(s, key)
      {:ok, :removed}
    end)
    |> unwatch_on({:ok, :removed}, key, true)
  end

  # F-652: the process that ended held `key`'s turn for `run`. Its end is kept in `ended` until
  # its row is written, so a busy store leaves it for the copy's next take, never lost.
  @impl true
  def handle_info(:settle, s), do: {:noreply, settling(s)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, s) do
    case Enum.find(s.watched, fn {_key, {watch, _run}} -> watch == ref end) do
      {key, {_ref, run}} ->
        s = %{s | watched: Map.delete(s.watched, key), ended: Map.put(s.ended, key, run)}

        case Skip.write(__MODULE__, s, fn -> holder_ended(s, key, run) end) do
          {:ok, :ok} -> {:noreply, wake(%{s | ended: Map.delete(s.ended, key)})}
          {:busy, s} -> {:noreply, s}
        end

      nil ->
        {:noreply, s}
    end
  end

  # A turn that frees by its `until` frees with no write: its waiters are woken then.
  def handle_info({:await_check, key}, s),
    do: {:noreply, wake(%{s | checks: Map.delete(s.checks, key)})}

  # A waiter's bound passed with the turn still held: it is told who holds it, and until when.
  def handle_info({:await_end, key, from}, s) do
    case Enum.split_with(Map.get(s.waiters, key, []), fn {f, _} -> f == from end) do
      {[], _} ->
        {:noreply, s}

      {[_], rest} ->
        answer =
          case blocker(s, key) do
            nil -> {:ok, :free}
            row -> {:refused, {:turn_held, row.holder, held_until(row)}}
          end

        GenServer.reply(from, answer)
        waiters = if rest == [], do: Map.delete(s.waiters, key), else: %{s.waiters | key => rest}
        {:noreply, %{s | waiters: waiters}}
    end
  end

  # Each waiter on a turn free now is answered. A turn that frees by its `until`, which no
  # write marks, gets one check at that time.
  defp wake(%{waiters: waiters} = s) when map_size(waiters) == 0, do: s

  defp wake(s) do
    Enum.reduce(s.waiters, s, fn {key, waiting}, s ->
      case blocker(s, key) do
        nil ->
          for {from, timer} <- waiting do
            Process.cancel_timer(timer)
            GenServer.reply(from, {:ok, :free})
          end

          %{s | waiters: Map.delete(s.waiters, key), checks: Map.delete(s.checks, key)}

        row ->
          check_at(s, key, held_until(row))
      end
    end)
  end

  defp check_at(s, key, until) do
    if is_integer(until) and Map.get(s.checks, key) != until do
      Process.send_after(self(), {:await_check, key}, max(until - now(), 0) + 1)
      %{s | checks: Map.put(s.checks, key, until)}
    else
      s
    end
  end

  # What keeps `key`'s turn from a take, or nil: its own row held, or a removal of a copy of its
  # project on the host (F-667, Evict.tla's TakeGuard), whose push may seed from that copy.
  defp blocker(s, key) do
    row = Table.get(s.db, key)

    if free?(row),
      do: Enum.find(siblings(s.db, key), &(&1.holder == @removal and not free?(&1))),
      else: row
  end

  # As at a restart, for this run alone: nothing of a turn taken or synced is on the host; a
  # sync under way is cut, its host side may still take the lock until its `until`; a start
  # being sent is its row's to settle by reading the host.
  defp holder_ended(s, key, run) do
    case Table.get(s.db, key) do
      %{holder: ^run, state: state} = row when state in ~w(taken synced) ->
        put(s, key, %{row | state: "free", holder: nil, until: nil})

      %{holder: ^run, state: "syncing"} = row ->
        put(s, key, %{row | state: "cut"})
        log_kept(row, "caller_ended")

      _other ->
        :ok
    end
  end

  # A holder's end whose write met a busy store is written before the copy's next take reads
  # its row. A busy store again answers that take `{:unknown, :store_busy}`, the end still kept.
  defp settle_ended(s, key) do
    case Map.pop(s.ended, key) do
      {nil, _} ->
        s

      {run, ended} ->
        holder_ended(s, key, run)
        %{s | ended: ended}
    end
  end

  # One watch per turn, on the process of its take or of its latest step.
  defp watch(s, key, run, pid) do
    s = unwatch(s, key)
    %{s | watched: Map.put(s.watched, key, {Process.monitor(pid), run})}
  end

  defp watch_on_ok({:reply, {:ok, _} = answer, s}, key, run, pid),
    do: {:reply, answer, watch(s, key, run, pid)}

  defp watch_on_ok(reply, _key, _run, _pid), do: reply

  defp unwatch_on({:reply, answer, s}, answer, key, true), do: {:reply, answer, unwatch(s, key)}
  defp unwatch_on(reply, _answer, _key, _settled), do: reply

  defp unwatch(s, key) do
    case Map.pop(s.watched, key) do
      {{ref, _run}, watched} ->
        Process.demonitor(ref, [:flush])
        %{s | watched: watched}

      {nil, _} ->
        s
    end
  end

  # What a take keeps of a copy's row.
  defp kept(nil), do: %{}
  defp kept(row), do: Map.take(row, [:sent, :used, :trees])

  # What a sync from `worktree` removes first, and the row's trees while it runs (F-923,
  # CopyPick.tla's SyncBegin). A tree that holds another worktree's files, or nobody knows what,
  # is cleaned. Its name goes from the row now, so a cut sync leaves none. A tree with a build
  # that may be half done keeps nothing, and says so until the sync is whole. `from` is the sync's own
  # mark: at its end it writes the name only while that is there.
  defp begun(s, %{project: project, name: name} = row, tree, worktree) do
    trees = Table.trees(row)
    entry = Map.get(trees, tree, %{})
    own = if path = s.checkouts[project], do: Path.basename(path)
    {kept, drop} = Keep.of(s.keeps[project], tree, own)

    cond do
      not Keep.numbered?(name) ->
        {nil, nil}

      entry["cut"] ->
        {[[]], JSON.encode!(Map.put(trees, tree, %{cut: true, from: worktree}))}

      true ->
        cleans = if entry["worktree"] != worktree, do: Keep.cleans(kept, drop)
        {cleans, JSON.encode!(Map.put(trees, tree, %{from: worktree}))}
    end
  end

  # The row's trees, each marked as one whose build may be half done, or none of them. A copy
  # with no number has none.
  defp cut_trees(%{trees: nil}, _cut), do: nil

  defp cut_trees(row, cut) do
    mark = if cut, do: &Map.put(&1, "cut", true), else: &Map.delete(&1, "cut")
    row |> Table.trees() |> Map.new(fn {tree, e} -> {tree, mark.(e)} end) |> JSON.encode!()
  end

  # `sent` names each path relative to the group, `<tree>/<path>`, so each tree's sync reads and
  # writes its own and leaves the others' (F-615). A row an earlier flat copy wrote named its
  # files relative to the same folder, so its paths keep their meaning.
  defp sent(sent, tree) do
    prefix = tree <> "/"
    paths = String.split(sent, <<0>>, trim: true)
    {own, others} = Enum.split_with(paths, &String.starts_with?(&1, prefix))
    {Enum.map(own, &String.replace_prefix(&1, prefix, "")), others}
  end

  defp in_tree(tree, paths), do: Enum.map(paths, &(tree <> "/" <> &1))

  # Each write of a row, then its cue. A copy's key is three columns, so the cue names no ids.
  defp put(s, key, fields) do
    :ok = Table.put(s.db, key, fields)
    cue(s.notify)
  end

  defp delete(s, key) do
    :ok = Table.delete(s.db, key)
    cue(s.notify)
  end

  defp cue(notify) do
    notify.(%{topic: "copies"})
    :ok
  end

  defp with_turn(s, key, run, states, fun) do
    row = Table.get(s.db, key)

    cond do
      row && row.holder == run && row.state in states -> {:reply, fun.(row), s}
      row && row.holder == run && row.state == "cut" -> {:reply, {:refused, {:cut, row.until}}, s}
      true -> {:reply, {:refused, {:turn, row && row.holder, row && row.state}}, s}
    end
  end

  # F-1000: one line for each turn kept past its job's end, naming what kept it, so the log tells
  # how often a step's side may still run. Never a command's text or output.
  # `Copies` starts through here, so a row with no time must not raise.
  defp log_kept(row, word) do
    at =
      if is_integer(row.until),
        do: row.until |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
        else: "an unknown time"

    where = "#{row.host}/#{row.project}/#{row.name}"
    Logger.info("copies: turn of #{where} kept for #{row.holder} until #{at} (#{word})")
  end

  # F-647: a turn under a sync or setup side, or cut there, frees by `until` at the latest; one a
  # run holds between its steps frees when that run gives it back, at no time known here.
  defp held_until(%{state: state, until: until}) when state in ~w(syncing cut), do: until
  defp held_until(_row), do: nil

  # The other copies of `key`'s project on its host.
  defp siblings(db, {host, project, _name} = key),
    do: for(r <- Table.of_host(db, host), r.project == project, row_key(r) != key, do: r)

  defp now, do: System.os_time(:millisecond)

  # A cut sync's turn is free once its host side can no longer take the lock. So is one still
  # `syncing` past its `until` (F-652): every side was sent before `until` less its lock wait.
  defp free?(nil), do: true
  defp free?(%{state: "free"}), do: true

  defp free?(%{state: state, until: until}) when state in ~w(syncing cut) and is_integer(until),
    do: until <= System.os_time(:millisecond)

  defp free?(_), do: false
end
