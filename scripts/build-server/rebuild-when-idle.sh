#!/usr/bin/env bash
# Rebuild this server's OneLens graphs when it is idle — at most once a
# day per graph, only inside the night window. Meant for cron every 30 min:
#
#   */30 * * * * $HOME/onelens-tools/rebuild-when-idle.sh >> $HOME/onelens-build/idle.log 2>&1
#
# A run that is not due, or finds the server busy, exits in milliseconds and
# changes nothing. "Due" = no attempt for this graph in the last
# ONELENS_MIN_INTERVAL_H hours (success OR failure: a broken build is not
# retried every 30 min). "Idle" = no agent process (any user), low load, enough
# free RAM, no `next build`. rebuild-graph.sh itself skips an unchanged branch.
set -euo pipefail

DIR=$(dirname "$(readlink -f "$0")")
# shellcheck disable=SC1090
[[ -r ${ONELENS_SETTINGS:-$DIR/settings.env} ]] && source "${ONELENS_SETTINGS:-$DIR/settings.env}"
COMPONENTS=${ONELENS_COMPONENTS:-$DIR/components.conf}
BUILD_ROOT=${ONELENS_BUILD_ROOT:-$HOME/onelens-build}
WINDOW=${ONELENS_IDLE_WINDOW:-22-7}          # local hours [start, end)
MIN_INTERVAL_H=${ONELENS_MIN_INTERVAL_H:-20}
# Agent processes, matched on the full command line (an npm-installed CLI runs
# as `node …/@anthropic-ai/claude-code/cli.js`, a native one as `…/claude …`).
BUSY_PATTERN=${ONELENS_BUSY_PATTERN:-'(^|/)claude( |$)|@anthropic-ai/claude-code'}
MAX_LOAD_FRAC=${ONELENS_MAX_LOAD_FRAC:-0.5}  # 1-min load / CPUs
MIN_FREE_MB=${ONELENS_MIN_FREE_MB:-10240}    # export runs a 6g heap + gradle
# Components in the order of components.conf (put quick ones first), or
# ONELENS_SIDES to pick some.
KNOWN=$(awk '!/^[[:space:]]*(#|$)/ {printf "%s ", $1}' "$COMPONENTS" 2>/dev/null || true)
SIDES=${ONELENS_SIDES:-$KNOWN}

log() { printf '%s [idle] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
mkdir -p "$BUILD_ROOT"

# One idle-runner at a time, silently: a build takes longer than 30 min.
exec 8>"$BUILD_ROOT/.idle-lock"
flock -n 8 || exit 0

[[ $WINDOW =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] || { log "bad ONELENS_IDLE_WINDOW=$WINDOW"; exit 2; }
W_START=$((10#${BASH_REMATCH[1]})) W_END=$((10#${BASH_REMATCH[2]}))
in_window() {
  local h=$((10#$(date +%H)))
  if (( W_START <= W_END )); then (( h >= W_START && h < W_END )); else (( h >= W_START || h < W_END )); fi
}

# Prints why the server is busy; returns 0 when idle. $1=noload skips the load
# check (right after our own build the load average is still ours).
busy_reason() {
  local pid
  if pid=$(pgrep -f -- "$BUSY_PATTERN" | head -1) && [[ -n $pid ]]; then
    echo "agent process $pid is running"; return 1
  fi
  if pgrep -f 'next build' >/dev/null; then echo "a next build is running"; return 1; fi
  if flock -n "$BUILD_ROOT/.lock" true 2>/dev/null; then :; else echo "another rebuild holds $BUILD_ROOT/.lock"; return 1; fi
  local load cpus free_mb
  read -r load _ < /proc/loadavg
  cpus=$(nproc)
  if [[ ${1:-} != noload ]] && ! python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < float(sys.argv[2])*float(sys.argv[3]) else 1)' \
       "$load" "$cpus" "$MAX_LOAD_FRAC"; then
    echo "load $load on $cpus CPUs"; return 1
  fi
  free_mb=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
  if (( free_mb < MIN_FREE_MB )); then echo "${free_mb} MB free (< ${MIN_FREE_MB})"; return 1; fi
  return 0
}

due() {  # $1 = side; due when the last attempt is older than MIN_INTERVAL_H
  local stamp=$BUILD_ROOT/.last-attempt-$1
  [[ ! -e $stamp ]] || [[ -n $(find "$stamp" -mmin +$((MIN_INTERVAL_H * 60)) 2>/dev/null) ]]
}

in_window || exit 0
ran=0
for side in $SIDES; do
  [[ " $KNOWN " == *" $side "* ]] || { log "no component '$side' in $COMPONENTS"; exit 2; }
  due "$side" || continue
  if ! why=$(busy_reason "$([[ $ran == 1 ]] && echo noload)"); then log "$side due, waiting: $why"; exit 0; fi
  in_window || exit 0   # the first side may have run past the window's end
  touch "$BUILD_ROOT/.last-attempt-$side"
  log "$side: idle, starting rebuild"
  rc=0
  # Lowest best-effort I/O, not the idle class: idle-class I/O can starve
  # behind a backup and hit the export timeout.
  nice -n 19 ionice -c 2 -n 7 "$DIR/rebuild-graph.sh" "$side" || rc=$?
  ran=1
  log "$side: rebuild-graph.sh exited $rc"
done
