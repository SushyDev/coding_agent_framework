#!/bin/sh
# Measures how long a host's hooks have no answer while its node is replaced (F-891, unit 6a).
#
#   caf-hook-gap <pid of the node> <hook's url> <file of the hook's secret> <file of a hook's input>
#
# The host's own user starts it, and then has the node switched. It asks the hook once, to see that
# this node answers, and waits for the node's process to end. From then on it asks every 100 ms, and
# prints the milliseconds from the end to the first answer. It is off by 100 ms at most, and by the
# time of one ask.
#
# The input is a `PreToolUse` as Claude Code sends it, of a session that is nobody's. Every ask has
# the same id, as a hook that repeats its ask does, so the node stores one call.
#
# It never prints the secret, nor gives it to a program as an argument. It needs coreutils and curl.
# CAF_GAP_WAIT is how many seconds it waits for the end, and then for the answer (600).
set -u
LC_ALL=C

say() { printf 'caf-hook-gap: %s\n' "$1" >&2; }

[ $# -eq 4 ] || { say "usage: caf-hook-gap <pid> <url> <secret's file> <input's file>"; exit 2; }
pid=$1 url=$2 file=$3 input=$4
wait_ms=$((${CAF_GAP_WAIT:-600} * 1000))

case $pid in ''|*[!0-9]*) say "the first argument is no process id"; exit 2 ;; esac
case $url in http://127.0.0.1:*) ;; *) say "the url is not of this host"; exit 2 ;; esac
[ -r "$input" ] || { say "the input cannot be read"; exit 2; }

unset caf_secret
caf_secret=''
{ read -r caf_secret < "$file"; } 2>/dev/null
case $caf_secret in
  ''|*[!A-Za-z0-9._~+/=-]*) say "the secret's file cannot be used"; exit 2 ;;
esac

now() { date +%s%3N; }

# As the hook's own program takes it: only a 200 with a JSON object is an answer.
answered() {
  out=$(curl -q -s --noproxy '*' -K /dev/fd/3 -m 2 -H 'content-type: application/json' \
    -w '%{http_code}' --data-binary @- "$url" 3<<CAF_SECRET < "$input"
header = "x-caf-secret: $caf_secret"
CAF_SECRET
  ) || return 1
  case $out in '{'*'}200') return 0 ;; *) return 1 ;; esac
}

kill -0 "$pid" 2>/dev/null || { say "no process $pid of this user"; exit 2; }
answered || { say "the hook gives no answer before the switch, so there is nothing to measure"; exit 1; }
say "the hook answers; switch the node now"

from=$(now)
while kill -0 "$pid" 2>/dev/null; do
  [ $(($(now) - from)) -lt "$wait_ms" ] || { say "the node did not end"; exit 1; }
  sleep 0.1
done

ended=$(now)
until answered; do
  [ $(($(now) - ended)) -lt "$wait_ms" ] || { say "no answer came"; exit 1; }
  sleep 0.1
done
echo $(($(now) - ended))
