#!/usr/bin/env bash
# fm-keep-awake.sh - ensure an owner-named keep-awake hold at session start.
#
# Opt-in and private: with no config/keep-awake in this home the command does
# nothing at all - no launcher call, no power read, no output - so every other
# user of this template is unaffected. docs/configuration.md "Keep awake"
# owns the config schema.
#
# bin/fm-session-start.sh is the only caller. It runs this only when the session
# holds this home's session lock, on a full start and on a context re-emit, and
# passes the lock's anchor pid (state/.lock line 1, the harness process that owns
# the session). A lock-refused read-only session never runs it.
#
# Usage: fm-keep-awake.sh ensure [--session-pid <pid>]
#
# What `ensure` does:
#   1. Read the launcher's `status`. An active hold tied to this session's pid
#      is accepted silently.
#   2. Otherwise read the power source and charge, then:
#        an active hold of any other kind (a timer, or one tied to another pid)
#                           -> on battery accept it silently; on mains start
#                              nothing and print the line naming its kind, since
#                              it can end before the session does;
#        no hold, mains     -> `start-pid <session-pid> -i`, so the hold cannot
#                              run out mid-job and ends with the session;
#        no hold, battery >= BATTERY_FLOOR
#                           -> `start <BATTERY_HOLD_SECONDS> -i`;
#        no hold, battery <  BATTERY_FLOOR -> start nothing.
#   3. After a start, verify it in a separate `verify` call.
# A hold this script did not start is never stopped, replaced, or shortened.
# Every launcher and power call runs under one total deadline of
# FM_KEEP_AWAKE_TIMEOUT seconds (default 6), each in its own process group that
# is killed at the bound, so a hung launcher costs at most that bound. No call
# touches the network.
#
# LAUNCHER INTERFACE (the one statement of what this step expects; the
# launcher is the path named by config/keep-awake, never a hardcoded tool):
#   <launcher> status / <launcher> verify
#       exit 0 and print the lines `STATUS=running` and `ASSERTIONS=active`
#       only when a real power assertion is held; anything else means no hold.
#       With a hold, `MODE=timer` plus `EXPIRES=<when>`, or `MODE=pid` plus
#       `UNTIL_PID=<pid>`, names its kind. `verify` fails when nothing is held.
#   <launcher> start-pid <pid> [flags...]
#       start a hold that ends when <pid> exits.
#   <launcher> start <seconds> [flags...]
#       start a hold that ends after <seconds>.
#   <launcher> stop
#       end the current hold; named only in the printed fix, never called.
#   The hold must outlive the launcher call itself (for example a launchd job,
#   not a child process), because each call's process group is killed at the
#   bound. The launcher holds one hold at a time.
#
# POWER SEAM: the power source and charge are read once from
# `<pmset> -g batt`, where <pmset> is FM_KEEP_AWAKE_PMSET (default
# /usr/bin/pmset). Tests replace it with a fake. An absent reader means the host
# is not macOS.
#
# OUTPUT: silent when a hold is in place or the config is absent. Otherwise
# exactly one actionable line, the single owner of its format:
#   KEEP_AWAKE: not ensured - <reason>; <fix>
# The reasons are: an invalid config/keep-awake, a host that is not macOS, a
# launcher that is missing or not executable, an unreadable power source, a
# battery below the floor, an existing hold on mains that is not tied to this
# session, no live session pid to tie a mains hold to, a call cut off at the
# bound, and a start that did not verify.
# The bootstrap-diagnostics skill owns the response to that line.
#
# Exit: 0 when a hold is verified or the config is absent, 1 when the line was
# printed, 2 on a usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG_FILE="$CONFIG/keep-awake"

FLAGS=(-i)
BATTERY_FLOOR=20
BATTERY_HOLD_SECONDS=10800

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  printf 'usage: fm-keep-awake.sh ensure [--session-pid <pid>]\n' >&2
  exit 2
}

[ "${1:-}" = ensure ] || usage
shift
SESSION_PID=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --session-pid)
      [ "$#" -ge 2 ] || usage
      SESSION_PID=$2
      shift 2
      ;;
    *) usage ;;
  esac
done

# Opt-in gate: nothing below runs without the file.
[ -e "$CONFIG_FILE" ] || exit 0

not_ensured() {  # <reason> <fix>
  printf 'KEEP_AWAKE: not ensured - %s; %s\n' "$1" "$2"
  exit 1
}

# --- config ------------------------------------------------------------------
LAUNCHER=
CONFIG_FIX="fix config/keep-awake (docs/configuration.md \"Keep awake\") or remove it to opt out"

[ -f "$CONFIG_FILE" ] && [ -r "$CONFIG_FILE" ] \
  || not_ensured "config/keep-awake is not a readable file" "$CONFIG_FIX"
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in ''|'#'*) continue ;; esac
  case "$line" in
    *=*) ;;
    *) not_ensured "config/keep-awake line '$line' is not key=value" "$CONFIG_FIX" ;;
  esac
  key=${line%%=*}
  value=${line#*=}
  case "$key" in
    launcher) LAUNCHER=$value ;;
    *) not_ensured "config/keep-awake has unknown key '$key'" "$CONFIG_FIX" ;;
  esac
done < "$CONFIG_FILE"

[ -n "$LAUNCHER" ] || not_ensured "config/keep-awake names no launcher= path" "$CONFIG_FIX"
# shellcheck disable=SC2088 # A literal leading ~/ in the config is matched, then expanded here.
case "$LAUNCHER" in "~/"*) LAUNCHER="$HOME/${LAUNCHER#\~/}" ;; esac

# --- bounded calls -----------------------------------------------------------
BUDGET=${FM_KEEP_AWAKE_TIMEOUT:-6}
case "$BUDGET" in ''|*[!0-9]*|0) BUDGET=6 ;; esac
DEADLINE=$((SECONDS + BUDGET))
CALL_OUT=
CALL_RC=0
RERUN="$SCRIPT_DIR/fm-keep-awake.sh ensure"
[ -n "$SESSION_PID" ] && RERUN="$RERUN --session-pid $SESSION_PID"
BOUND_FIX="rerun $RERUN, and if it repeats run $LAUNCHER status to inspect"

# bounded <label> <command...>: run under what is left of the deadline, leaving
# the combined output in CALL_OUT and the status in CALL_RC. Hitting the bound
# prints the line and exits.
bounded() {
  local label=$1 remaining
  shift
  remaining=$((DEADLINE - SECONDS))
  if [ "$remaining" -lt 1 ]; then
    not_ensured "$label was not reached inside the ${BUDGET}s bound" "$BOUND_FIX"
  fi
  CALL_RC=0
  CALL_OUT=$(fm_run_timed "$remaining" "$@" 2>&1 </dev/null) || CALL_RC=$?
  if [ "$CALL_RC" -eq 124 ]; then
    not_ensured "$label did not finish inside the ${BUDGET}s bound" "$BOUND_FIX"
  fi
}

# last_line: the launcher's last non-empty output line, kept short, so the
# diagnostic carries its own reason (for example its ERROR= line).
last_line() {
  printf '%s\n' "$CALL_OUT" | awk 'NF { l = $0 } END { print substr(l, 1, 160) }'
}

# call_holds: true only when the last launcher call exited 0 with both markers.
call_holds() {
  [ "$CALL_RC" -eq 0 ] || return 1
  printf '%s\n' "$CALL_OUT" | grep -qx 'STATUS=running' || return 1
  printf '%s\n' "$CALL_OUT" | grep -qx 'ASSERTIONS=active'
}

PMSET=${FM_KEEP_AWAKE_PMSET:-/usr/bin/pmset}
[ -x "$PMSET" ] \
  || not_ensured "no macOS power reader at $PMSET, so this host is not macOS" "remove config/keep-awake on this host"
[ -f "$LAUNCHER" ] && [ -x "$LAUNCHER" ] \
  || not_ensured "launcher $LAUNCHER is missing or not executable" "fix launcher= in config/keep-awake"

bounded "launcher status" "$LAUNCHER" status
HELD=0
HOLD_MODE=
HOLD_UNTIL_PID=
HOLD_EXPIRES=
if call_holds; then
  HELD=1
  HOLD_MODE=$(printf '%s\n' "$CALL_OUT" | sed -n 's/^MODE=//p' | head -n 1)
  HOLD_UNTIL_PID=$(printf '%s\n' "$CALL_OUT" | sed -n 's/^UNTIL_PID=//p' | head -n 1)
  HOLD_EXPIRES=$(printf '%s\n' "$CALL_OUT" | sed -n 's/^EXPIRES=//p' | head -n 1)
  if [ "$HOLD_MODE" = pid ] && [ -n "$SESSION_PID" ] && [ "$HOLD_UNTIL_PID" = "$SESSION_PID" ]; then
    exit 0
  fi
fi

# --- power -------------------------------------------------------------------
bounded "power read ($PMSET -g batt)" "$PMSET" -g batt
POWER_OUT=$CALL_OUT
SOURCE=$(printf '%s\n' "$POWER_OUT" | sed -n "s/^Now drawing from '\\([^']*\\)'.*/\\1/p" | head -n 1)
[ "$CALL_RC" -eq 0 ] && [ -n "$SOURCE" ] \
  || not_ensured "could not read the power source from $PMSET -g batt" "run $PMSET -g batt to inspect, or start a hold by hand with $LAUNCHER"

if [ "$HELD" -eq 1 ]; then
  [ "$SOURCE" = "AC Power" ] || exit 0
  case "$HOLD_MODE" in
    timer) KIND="timer hold that ends ${HOLD_EXPIRES:-at an unknown time}" ;;
    pid) KIND="hold tied to pid ${HOLD_UNTIL_PID:-unknown} rather than this session" ;;
    *) KIND="hold of unknown mode '${HOLD_MODE}'" ;;
  esac
  not_ensured "an existing $KIND is active on mains and can end before the session does" \
    "rerun $RERUN after it ends, or stop it by hand with $LAUNCHER stop and rerun"
fi

if [ "$SOURCE" = "AC Power" ]; then
  case "$SESSION_PID" in
    ''|*[!0-9]*) SESSION_PID= ;;
  esac
  if [ -z "$SESSION_PID" ] || ! kill -0 "$SESSION_PID" 2>/dev/null; then
    not_ensured "no live session pid to tie the hold to" "rerun bin/fm-session-start.sh from a session that holds the lock"
  fi
  bounded "launcher start-pid" "$LAUNCHER" start-pid "$SESSION_PID" "${FLAGS[@]}"
  STARTED="start-pid $SESSION_PID"
else
  CHARGE=$(printf '%s\n' "$POWER_OUT" | grep -o '[0-9][0-9]*%' | head -n 1 | tr -d '%')
  [ -n "$CHARGE" ] \
    || not_ensured "on $SOURCE but could not read the battery charge from $PMSET -g batt" "plug in to mains power, then rerun $RERUN"
  if [ "$CHARGE" -lt "$BATTERY_FLOOR" ]; then
    not_ensured "on battery at ${CHARGE}%, below the ${BATTERY_FLOOR}% floor" "plug in to mains power, then rerun $RERUN"
  fi
  bounded "launcher start" "$LAUNCHER" start "$BATTERY_HOLD_SECONDS" "${FLAGS[@]}"
  STARTED="start $BATTERY_HOLD_SECONDS"
fi
START_RC=$CALL_RC
START_LAST=$(last_line)

bounded "launcher verify" "$LAUNCHER" verify
call_holds && exit 0
not_ensured "launcher $STARTED exited $START_RC${START_LAST:+ ($START_LAST)} and verify found no active hold" \
  "run $LAUNCHER status to inspect"
