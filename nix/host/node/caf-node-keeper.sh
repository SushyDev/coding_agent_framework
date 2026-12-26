#!/bin/sh
# Starts a host's node, and goes back to the release before when a new one does not come up
# (F-891, model/tla/NodeRelease.tla).
#
#   caf-node-keeper <the node's home> <the command, a path in the release> [its arguments]
#
# It is the program of the node's service and the node's parent. It ends when the node ends, with
# the node's status, and the service starts it again. Each start decides once, under the lock that
# a switch and a removal take too:
#
#   1. It reads the links `current` and `previous`, and `began`, the start before.
#   2. That start failed if it was of the same release in the same boot, nobody asked it to stop,
#      and the release is not good. After two failed starts it writes `failed` and names
#      `previous`. With no `previous` it goes on with this one, and waits longer each time.
#   3. It writes `began`, lets go of the lock, and starts the node.
#
# A keeper that is killed alone would leave a node that holds the home, and each start beside it would
# fail. So a watcher kills the node when the keeper is gone, and the next keeper waits for that. The
# watcher reads a pipe that only the keeper holds open, and has a copy of the lock on `running`. A
# command that is a script must `exec` the node, since only the process started here is ended.
#
# In <home>/node: `began` is "<commit> <boot> <failed starts> <start>"; `clean` is the start that
# was asked to stop; `open` is the node's word that its store and its hook socket are open. A file
# has one writer at a time, and each is renamed into its place.
#
# It exits 3 when no release is named, and 4 when it could not take the lock or write.
# It needs coreutils and flock on its PATH. The service runs it with bash from the nix store, as the tests
# do, and never with macOS's own `/bin/sh`: that one is an old bash, whose `exec` may leave the new
# program a copy of a file it was told to close.
set -u

home=$1 command=$2
shift 2
node=$home/node
tries=2
first=${CAF_KEEPER_WAIT:-5}      # the first wait with no release to go back to, in seconds
longest=${CAF_KEEPER_LONGEST:-300} # and the longest
opens=${CAF_KEEPER_OPENS:-60}    # what a node may take to open
stops=${CAF_KEEPER_STOPS:-30}    # what a node may take to stop once it is asked

start=$(date +%s).$$
child='' asked='' marked='' timers='' code=0

say() { echo "caf-node-keeper: $*" >&2; }

die() {
  say "$2"
  exit "$1"
}

# Written beside its place and renamed, so a cut leaves the old text or the new one.
put() {
  printf '%s\n' "$2" >"$node/.$1.new" && sync "$node/.$1.new" &&
    mv -fT "$node/.$1.new" "$node/$1" && sync "$node"
}

point() {
  ln -sfn "releases/$2" "$node/.$1.new" && mv -fT "$node/.$1.new" "$node/$1" && sync "$node"
}

# The commit a link names, if its release is there.
named() {
  to=$(readlink "$node/$1") && [ -d "$node/releases/${to##*/}" ] && echo "${to##*/}"
}

# Linux says which boot this is in a file, macOS in a kernel variable.
boot() {
  if [ -n "${CAF_KEEPER_BOOT:-}" ]; then
    echo "$CAF_KEEPER_BOOT"
  else
    cat /proc/sys/kernel/random/boot_id 2>/dev/null || /usr/sbin/sysctl -n kern.bootsessionuuid
  fi
}

# Kills the child after $1 seconds. With `open` as $2, only if the node has not opened by then.
kill_after() {
  (
    nap=''
    trap '[ -z "$nap" ] || kill "$nap" 2>/dev/null; exit 0' TERM
    # A timer that is ended as it starts can leave its sleep behind, so that has no output to hold open.
    sleep "$1" >/dev/null 2>&1 &
    nap=$!
    wait "$nap"
    [ "${2:-}" = open ] && [ -e "$node/open" ] && exit 0
    # With the keeper gone the child is the watcher's, and its number may be another's by now.
    kill -0 $$ 2>/dev/null || exit 0
    say "the node did not ${2:-stop} in $1 s and is killed"
    kill -KILL "$child" 2>/dev/null
  ) 3<&- 6>&- 8>&- &
  timers="$timers $!"
}

# Kills the node once the keeper is gone, and holds `running` until the node is gone too. It starts
# before the node, which writes its number to the pipe before it is a node: so no node goes unwatched.
watch() {
  (
    exec 6>&-
    pid=''
    while read -r line <&3; do pid=$line; done
    [ -n "$pid" ] || exit 0
    kill -KILL "$pid" 2>/dev/null
    while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
    rm -f "$node/open"
    say "the keeper ended alone, and its node was killed"
  ) &
  timers="$timers $!"
}

# A stop that somebody asked for. It counts as no failed start, also when the node must be killed.
# shellcheck disable=SC2329 # The trap calls it.
stop() {
  [ -z "$asked" ] || return 0
  asked=1
  [ -z "$marked" ] || put clean "$start"
  if [ -n "$child" ]; then
    kill -TERM "$child" 2>/dev/null
    kill_after "$stops"
  fi
}

# Waits for the child. A signal cuts `wait` short, so it waits again until the child is gone.
ended() {
  [ -z "$asked" ] || kill -TERM "$child" 2>/dev/null
  while :; do
    wait "$child"
    code=$?
    kill -0 "$child" 2>/dev/null || break
  done
  child=''
}

trap stop TERM INT HUP
trap '[ -z "$timers" ] || kill $timers 2>/dev/null' EXIT

[ -d "$node/releases" ] || die 3 "no release is built"

# An `exec` that cannot open its file ends some shells at once, so each file is tried first.
(: >>"$node/running" && : >>"$node/lock") || die 4 "the locks cannot be opened"
exec 8>"$node/running"
flock -w 60 8 &
child=$!
ended
[ -z "$asked" ] || exit 0
[ "$code" = 0 ] || die 4 "the node of the keeper before did not end in 60 s"

# The pipe has no name once both its ends are open. What runs on when the keeper is gone may hold
# neither its writing end (6) nor `running` (8).
rm -f "$node/.pipe"
mkfifo "$node/.pipe" || die 4 "the pipe cannot be made"
# shellcheck disable=SC2094 # It is a pipe.
exec 7<>"$node/.pipe" 3<"$node/.pipe" 6>"$node/.pipe" 7>&-
rm -f "$node/.pipe"

exec 9>"$node/lock"
flock -w 60 9 3<&- 6>&- 8>&- &
child=$!
ended
[ -z "$asked" ] || exit 0
[ "$code" = 0 ] || die 4 "the lock was not free for 60 s"

current=$(named current) || die 3 "no release is named"
previous=$(named previous) || previous=''
this=$(boot) || die 4 "this boot has no id"

release='' booted='' count=0 before='' clean=''
[ ! -e "$node/began" ] || read -r release booted count before <"$node/began"
[ ! -e "$node/clean" ] || read -r clean <"$node/clean"
# A mark that cannot be read is of no release.
case $count in '' | *[!0-9]*) release='' ;; esac

if [ "$release" != "$current" ] || [ -e "$node/releases/$current/good" ]; then
  count=0
elif [ "$booted" = "$this" ] && [ "$clean" != "$before" ]; then
  count=$((count + 1))
fi

pause=0
if [ "$count" -ge "$tries" ]; then
  put failed "$current" || die 4 "failed cannot be written"
  if [ -n "$previous" ] && [ "$previous" != "$current" ]; then
    say "$current failed $count times: back to $previous"
    point current "$previous" || die 4 "current cannot be written"
    current=$previous count=0
  else
    pause=$first i=$tries
    while [ "$i" -lt "$count" ] && [ "$pause" -lt "$longest" ]; do
      pause=$((pause * 2)) i=$((i + 1))
    done
    [ "$pause" -le "$longest" ] || pause=$longest
    say "$current failed $count times and there is none before it: next start in $pause s"
  fi
fi

[ -z "$asked" ] || exit 0
rm -f "$node/open"
# Before the write, so that a stop that comes during it is marked too.
marked=1
put began "$current $this $count $start" || die 4 "began cannot be written"
# The lock ends when the last copy of this descriptor is closed, so nothing started from here on
# may have one: the node would hold the lock as long as it runs.
exec 9>&-

if [ "$pause" -gt 0 ]; then
  sleep "$pause" 3<&- 6>&- 8>&- &
  child=$!
  ended
fi
[ -z "$asked" ] || exit 0

watch
# Its own path and not the link's: a switch must not change what a running node reads.
#
# This shell itself closes the three and becomes the node. `/bin/sh` only says whose child it is.
(
  # shellcheck disable=SC2016 # It is for the inner shell.
  /bin/sh -c 'echo $PPID' >&6 3<&- 8>&-
  exec "$node/releases/$current/$command" "$@" 3<&- 6>&- 8>&-
) &
child=$!
kill_after "$opens" open
ended
# A switch reads `open` to learn whether a node is up. The timers go first, since one reads it too.
# shellcheck disable=SC2086 # They are several numbers.
kill $timers 2>/dev/null
timers=''
rm -f "$node/open"
exit "$code"
