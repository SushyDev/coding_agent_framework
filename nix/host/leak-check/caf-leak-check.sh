#!/bin/sh
# caf-leak-check: shows that joining the pool, and a run there, leave the user who runs it as
# they were. Run it as one of the host's own users, unprivileged, around an apply of the flake:
#
#   caf-leak-check snapshot <file>                  records what this user sees now
#   caf-leak-check compare <before> <after>         prints each difference; 0 when none, 1 when any
#   caf-leak-check after-run <before> <after> <since>
#                                                   compare, plus files in the home newer than
#                                                   <since> and this user's processes that a
#                                                   framework program started
#
# Exit 2 is a usage error. A snapshot holds no time and no pid, so two of an unchanged user are
# the same file. Every line is "[section] value", so compare is a sorted line diff.
#
# CAF_LEAK_USER names the framework's user (default caf): after-run counts a process as the
# framework's when its command names that user's profile or home.
set -u
# A snapshot holds the user's environment and git config, which may name a token.
umask 077

# Values that change by themselves between two logins, left out of the environment.
UNSTABLE='PWD OLDPWD SHLVL _ RANDOM SECONDS EPOCHSECONDS EPOCHREALTIME'

# What Hosts.needs/1 lists, what the module adds to the framework's profile, and the programs of
# its database and network: none may start to resolve, or resolve elsewhere, for this user.
PROGRAMS='sh mkdir rm flock rsync git dtach env ps kill sleep tail head wc nc locale mv
systemd-run systemctl tmux curl bash psql postgres initdb pg_ctl wg wg-quick'

# Files a user's shell, git, ssh and editor read, in the home and the system's own.
HOME_FILES='.profile .bashrc .bash_profile .bash_login .bash_logout .inputrc .zshenv .zprofile
.zshrc .zlogin .zlogout .kshrc .cshrc .tcshrc .login .config/fish .gitconfig .config/git
.ssh/authorized_keys .ssh/config .vimrc .config/nvim .emacs .emacs.d/init.el .config/helix
.nix-profile .config/environment.d'
SYSTEM_FILES='/etc/profile /etc/bashrc /etc/bash.bashrc /etc/zshenv /etc/zprofile /etc/zshrc
/etc/zlogin /etc/environment /etc/pam/environment /etc/gitconfig /etc/paths /etc/paths.d
/etc/set-environment'

usage() {
  echo "usage: caf-leak-check snapshot <file> | compare <before> <after> | after-run <before> <after> <since>" >&2
  exit 2
}

# The user's login shell, from the account itself rather than the caller's $SHELL.
login_shell() {
  s=''
  if command -v getent >/dev/null 2>&1; then
    s=$(getent passwd "$(id -un)" | cut -d: -f7)
  elif command -v dscl >/dev/null 2>&1; then
    s=$(dscl . -read "/Users/$(id -un)" UserShell 2>/dev/null | sed 's/^UserShell: *//')
  fi
  [ -n "$s" ] || s=${SHELL:-/bin/sh}
  printf '%s\n' "$s"
}

# The environment of a fresh login: nothing of the caller's own environment goes in.
login_env() {
  env -i HOME="$HOME" USER="$(id -un)" LOGNAME="$(id -un)" SHELL="$1" TERM=dumb \
    "$1" -lc 'env' </dev/null 2>/dev/null
}

# The first executable called $1 in the colon list $2, or nothing.
resolve() {
  r=''
  oldifs=$IFS
  IFS=:
  for d in $2; do
    [ -n "$d" ] || d=.
    if [ -f "$d/$1" ] && [ -x "$d/$1" ]; then
      r="$d/$1"
      break
    fi
  done
  IFS=$oldifs
  printf '%s' "$r"
}

# One line per regular file at or under $2 (a file, a link or a directory), tagged $1.
hash_tree() {
  if [ -e "$2" ] || [ -L "$2" ]; then
    if [ -L "$2" ]; then
      echo "[$1] $2 -> $(readlink "$2")"
    fi
    if [ -d "$2" ]; then
      find "$2/" -type f 2>/dev/null | sort | while IFS= read -r f; do
        echo "[$1] $f $(sha256sum <"$f" 2>/dev/null | cut -d' ' -f1)"
      done
    elif [ -f "$2" ]; then
      echo "[$1] $2 $(sha256sum <"$2" 2>/dev/null | cut -d' ' -f1)"
    fi
  else
    echo "[$1] $2 absent"
  fi
}

# A command's output, each line tagged, and its exit status, so "no crontab" is a state too.
tagged() {
  tag=$1
  shift
  out=$("$@" 2>/dev/null)
  st=$?
  printf '%s\n' "$out" | sed '/^$/d' | sed "s|^|[$tag] |"
  echo "[$tag] exit $st"
}

snapshot() {
  shell=$(login_shell)
  envs=$(login_env "$shell")
  login=$?
  echo "# caf-leak-check snapshot of $(id -un) (uid $(id -u)) on $(uname -s)"
  echo "# left out of the environment: $UNSTABLE"
  echo "[shell] $shell"
  echo "[login] exit $login"
  echo "[uid] $(id)"

  # The login environment, with the values that change by themselves left out.
  printf '%s\n' "$envs" | sort | while IFS= read -r line; do
    name=${line%%=*}
    case " $UNSTABLE " in *" $name "*) continue ;; esac
    echo "[env] $line"
  done

  path=$(printf '%s\n' "$envs" | sed -n 's/^PATH=//p' | head -n 1)
  i=0
  oldifs=$IFS
  IFS=:
  for d in $path; do
    i=$((i + 1))
    echo "[path] $i $d"
  done
  IFS=$oldifs

  # Every program name on that PATH and where it resolves (the link, not its target), and the
  # framework's own names, resolved or absent.
  IFS=:
  for d in $path; do
    [ -d "$d" ] || continue
    for f in "$d"/* "$d"/.[!.]*; do
      [ -f "$f" ] && [ -x "$f" ] && printf '%s\n' "${f##*/}"
    done
  done | sort -u >"$tmp/names"
  IFS=$oldifs
  while IFS= read -r n; do
    echo "[bin] $n=$(resolve "$n" "$path")"
  done <"$tmp/names"
  for n in $PROGRAMS; do
    r=$(resolve "$n" "$path")
    echo "[which] $n=${r:-absent}"
  done

  for f in $HOME_FILES; do hash_tree file "$HOME/$f"; done
  for f in $SYSTEM_FILES; do hash_tree system-file "$f"; done

  tagged git-global git config --global --list
  tagged crontab crontab -l

  case $(uname -s) in
    Linux)
      if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
        XDG_RUNTIME_DIR="/run/user/$(id -u)"
        export XDG_RUNTIME_DIR
      fi
      tagged user-unit-file systemctl --user list-unit-files --no-legend --no-pager
      # A user's manager also lists every device, mount and swap of the system (another
      # user's /run/user mount, a new interface): those are the host's, not this user's units.
      tagged user-unit systemctl --user list-units --no-legend --no-pager --plain \
        --type=service,socket,target,timer,path,slice,scope
      ;;
    Darwin)
      # The labels alone: a running agent's pid and last status change by themselves.
      out=$(launchctl print "gui/$(id -u)" 2>/dev/null)
      printf '%s\n' "$out" | awk '
        /^\tservices = \{/ { on = 1; next }
        on && /^\t\}/ { on = 0 }
        on && NF >= 3 { print "[launchd] " $NF }' | sort -u
      hash_tree launch-agent "$HOME/Library/LaunchAgents"
      ;;
  esac

  # The local addresses that listen on TCP. On Linux ss sees every socket of the network
  # namespace; on macOS lsof sees only this user's own.
  if command -v ss >/dev/null 2>&1; then
    ss -Hltn 2>/dev/null | awk '{ print "[listen] " $4 }' | sort -u
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { print "[listen] " $9 }' | sort -u
  else
    echo "[listen] unavailable"
  fi
}

# The lines only in $1 ("-") and only in $2 ("+"). Exit 1 when there is any.
compare() {
  [ -r "$1" ] && [ -r "$2" ] || { echo "caf-leak-check: cannot read $1 or $2" >&2; exit 2; }
  grep -v '^#' "$1" | sort >"$tmp/a"
  grep -v '^#' "$2" | sort >"$tmp/b"
  comm -23 "$tmp/a" "$tmp/b" | sed 's/^/- /' >"$tmp/d"
  comm -13 "$tmp/a" "$tmp/b" | sed 's/^/+ /' >>"$tmp/d"
  if [ -s "$tmp/d" ]; then
    cat "$tmp/d"
    return 1
  fi
  return 0
}

# Files in the home newer than $3 (the snapshots and the mark left out), and this user's
# processes whose command names the framework user's profile or home, with their descendants.
after_run() {
  st=0
  compare "$1" "$2" || st=1
  for f in "$1" "$2" "$3"; do
    case $f in /*) ;; *) f="$(pwd)/$f" ;; esac
    printf '%s\n' "$f"
  done >"$tmp/skip"
  find "$HOME" -newer "$3" \( -type f -o -type l \) 2>/dev/null | sort | while IFS= read -r f; do
    grep -qxF "$f" "$tmp/skip" || echo "+ [new-file] $f"
  done >"$tmp/new"
  if [ -s "$tmp/new" ]; then cat "$tmp/new"; st=1; fi

  user=${CAF_LEAK_USER:-caf}
  home=$(eval "echo ~$user" 2>/dev/null)
  case $home in "~"*) home='' ;; esac
  ps -U "$(id -u)" -o pid= -o ppid= -o args= 2>/dev/null >"$tmp/ps"
  awk -v profile="/etc/profiles/per-user/$user/" -v home="${home:+$home/}" -v self="$$" '
    { pid = $1; ppid = $2; $1 = ""; $2 = ""; args[pid] = substr($0, 3); parent[pid] = ppid }
    END {
      for (p in args) if (index(args[p], profile) || (home != "" && index(args[p], home))) mark[p] = 1
      do {
        grew = 0
        for (p in args) if (!(p in mark) && (parent[p] in mark)) { mark[p] = 1; grew = 1 }
      } while (grew)
      for (p in mark) if (p != self) print "+ [process] " args[p]
    }' "$tmp/ps" | sort >"$tmp/procs"
  if [ -s "$tmp/procs" ]; then cat "$tmp/procs"; st=1; fi
  return $st
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/caf-leak-check.XXXXXX") || exit 2
trap 'rm -rf "$tmp"' EXIT

case ${1:-} in
  snapshot)
    [ $# -eq 2 ] || usage
    snapshot >"$tmp/snapshot" || exit 2
    mv "$tmp/snapshot" "$2"
    ;;
  compare)
    [ $# -eq 3 ] || usage
    compare "$2" "$3"
    ;;
  after-run)
    [ $# -eq 4 ] || usage
    [ -e "$4" ] || { echo "caf-leak-check: no such file $4" >&2; exit 2; }
    after_run "$2" "$3" "$4"
    ;;
  *) usage ;;
esac
