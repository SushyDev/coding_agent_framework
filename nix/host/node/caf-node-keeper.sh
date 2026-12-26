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
# In <home>/node: `began` is "<commit> <boot> <failed starts> <start>"; `clean` is the start that
# was asked to stop; `open` is the node's word that its store and its hook socket are open. A file
# has one writer at a time, and each is renamed into its place.
#
# It exits 3 when no release is named, and 4 when it could not take the lock or write.
# It needs coreutils and flock on its PATH.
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
    sleep "$1" &
    nap=$!
    wait "$nap"
    [ "${2:-}" = open ] && [ -e "$node/open" ] && exit 0
    say "the node did not ${2:-stop} in $1 s and is killed"
    kill -KILL "$child" 2>/dev/null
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

exec 9>"$node/lock" || die 4 "the lock cannot be opened"
flock -w 60 9 &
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
  sleep "$pause" &
  child=$!
  ended
fi
[ -z "$asked" ] || exit 0

# Its own path and not the link's: a switch must not change what a running node reads.
"$node/releases/$current/$command" "$@" &
child=$!
kill_after "$opens" open
ended
exit "$code"
