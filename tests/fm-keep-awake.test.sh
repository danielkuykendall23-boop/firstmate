#!/usr/bin/env bash
# tests/fm-keep-awake.test.sh - behavior tests for bin/fm-keep-awake.sh, the
# opt-in session-start step that ensures a keep-awake hold.
#
# Every case drives the real script with a fake launcher that records each call
# and a fake power reader through the script's FM_KEEP_AWAKE_PMSET seam, so the
# suite runs on any host and never starts a real hold. The session-start wiring
# (locked-only, re-emit, read-only skip, line in the BOOTSTRAP section) is
# covered in tests/fm-session-start.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KEEP_AWAKE="$ROOT/bin/fm-keep-awake.sh"
TMP_ROOT=$(fm_test_tmproot fm-keep-awake-tests)

# new_case <name>: a home with config/, a fake launcher, and a fake pmset.
# Echoes the case dir. The launcher's behavior is chosen per call by
# FAKE_LAUNCHER_MODE:
#   off         nothing is held until a start succeeds; the start records its
#               kind (MODE=pid with UNTIL_PID, or MODE=timer), which status and
#               verify then report
#   running     status and verify report a real hold whose kind lines are
#               FAKE_HOLD (default a timer)
#   status-only every call prints only STATUS=running and exits 0
#   markers-rc1 status and verify print both markers but exit 1
#   start-fails start exits 1 with an ERROR= line; verify always fails
#   hang        every call sleeps far past any bound
# The fake pmset prints FAKE_PMSET_OUT.
new_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/config" "$dir/bin"
  cat > "$dir/bin/launcher" <<'SH'
#!/usr/bin/env bash
dir=$(cd "$(dirname "$0")/.." && pwd)
printf '%s\n' "$*" >> "$dir/calls"
mode=${FAKE_LAUNCHER_MODE:-off}
case "$mode" in
  hang) sleep 30; exit 0 ;;
  status-only) printf 'STATUS=running\n'; exit 0 ;;
esac
held() {
  printf 'STATUS=running\nPID=1\nASSERTIONS=active\n%s\n' "$1"
}
case "${1:-}" in
  status|verify)
    case "$mode" in
      running) held "${FAKE_HOLD:-MODE=timer
EXPIRES=2026-12-10 18:00:00}"; exit 0 ;;
      markers-rc1) printf 'STATUS=running\nASSERTIONS=active\n'; exit 1 ;;
      off)
        if [ -e "$dir/held" ]; then
          held "$(cat "$dir/held")"
          exit 0
        fi
        ;;
    esac
    if [ "$1" = status ]; then
      printf 'STATUS=stopped\n'
      exit 0
    fi
    printf 'ERROR=anti-sleep is not running with active power assertions\n' >&2
    exit 1
    ;;
  start|start-pid)
    if [ "$mode" = start-fails ]; then
      printf 'ERROR=launchctl could not start the one-shot LaunchAgent\n' >&2
      exit 1
    fi
    if [ "$1" = start-pid ]; then
      printf 'MODE=pid\nUNTIL_PID=%s\n' "$2" > "$dir/held"
    else
      printf 'MODE=timer\nEXPIRES=later\n' > "$dir/held"
    fi
    exit 0
    ;;
  stop) rm -f "$dir/held"; exit 0 ;;
esac
exit 2
SH
  cat > "$dir/bin/pmset" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$FAKE_PMSET_OUT"
SH
  chmod +x "$dir/bin/launcher" "$dir/bin/pmset"
  printf 'launcher=%s\n' "$dir/bin/launcher" > "$dir/home/config/keep-awake"
  printf '%s\n' "$dir"
}

AC_POWER="Now drawing from 'AC Power'
 -InternalBattery-0 (id=1234)	100%; charged; 0:00 remaining present: true"
BATTERY_HIGH="Now drawing from 'Battery Power'
 -InternalBattery-0 (id=1234)	55%; discharging; 4:12 remaining present: true"
BATTERY_LOW="Now drawing from 'Battery Power'
 -InternalBattery-0 (id=1234)	12%; discharging; 0:41 remaining present: true"

# run_ensure <case-dir> <launcher-mode> <pmset-output> [extra args...]: sets OUT
# and RC from one real `ensure` run tied to this test shell's live pid.
run_ensure() {
  local dir=$1 mode=$2 power=$3
  shift 3
  RC=0
  OUT=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$dir/home" FM_KEEP_AWAKE_PMSET="$dir/bin/pmset" \
    FAKE_LAUNCHER_MODE="$mode" FAKE_PMSET_OUT="$power" \
    "$KEEP_AWAKE" ensure --session-pid $$ "$@" 2>&1) || RC=$?
}

calls_of() { cat "$1/calls" 2>/dev/null; }

test_not_running_on_mains_starts_tied_to_session_then_verifies() {
  local dir
  dir=$(new_case mains-start)
  run_ensure "$dir" off "$AC_POWER"
  expect_code 0 "$RC" "a verified start must succeed"
  assert_equals "" "$OUT" "a verified hold must stay silent"
  assert_equals "status
start-pid $$ -i
verify" "$(calls_of "$dir")" "mains must read status, start a hold tied to the session pid with -i, then verify in a separate call"
  pass "no hold on mains power gives status, start-pid tied to the session, then a separate verify"
}

test_hold_tied_to_this_session_on_mains_is_silent() {
  local dir
  dir=$(new_case session-held)
  FAKE_HOLD="MODE=pid
UNTIL_PID=$$" run_ensure "$dir" running "$AC_POWER"
  expect_code 0 "$RC" "a hold tied to this session must succeed"
  assert_equals "" "$OUT" "a hold tied to this session must stay silent"
  assert_equals "status" "$(calls_of "$dir")" "a hold tied to this session must not be started again"
  pass "a hold tied to this session's pid on mains is silent and starts nothing"
}

test_timer_hold_on_mains_prints_line_and_leaves_it() {
  local dir
  dir=$(new_case timer-mains)
  run_ensure "$dir" running "$AC_POWER"
  expect_code 1 "$RC" "a timer hold on mains must report not ensured"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - an existing timer hold that ends 2026-12-10 18:00:00 is active on mains" \
    "a timer hold on mains must be named with when it ends"
  assert_contains "$OUT" "stop it by hand with $dir/bin/launcher stop and rerun" "a timer hold on mains must name the fix"
  [ "$(printf '%s\n' "$OUT" | grep -c '^KEEP_AWAKE:')" -eq 1 ] || fail "expected exactly one line: $OUT"
  assert_equals "status" "$(calls_of "$dir")" "a timer hold on mains must call neither start nor stop"
  pass "a timer hold on mains prints the line and calls neither start nor stop"
}

test_hold_tied_to_another_pid_on_mains_prints_line() {
  local dir
  dir=$(new_case other-pid-mains)
  FAKE_HOLD="MODE=pid
UNTIL_PID=1" run_ensure "$dir" running "$AC_POWER"
  expect_code 1 "$RC" "a hold tied to another pid on mains must report not ensured"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - an existing hold tied to pid 1 rather than this session is active on mains" \
    "a hold tied to another pid must be named"
  assert_equals "status" "$(calls_of "$dir")" "a hold tied to another pid must call neither start nor stop"
  pass "a hold tied to another pid on mains prints the line"
}

test_existing_timer_on_battery_is_silent() {
  local dir
  dir=$(new_case timer-battery)
  run_ensure "$dir" running "$BATTERY_HIGH"
  expect_code 0 "$RC" "an existing timer on battery must be accepted"
  assert_equals "" "$OUT" "an existing timer on battery must stay silent"
  assert_equals "status" "$(calls_of "$dir")" "an existing timer on battery must not be started again"
  pass "an existing timer hold on battery is accepted silently"
}

test_battery_above_floor_starts_timed_hold() {
  local dir
  dir=$(new_case battery-high)
  run_ensure "$dir" off "$BATTERY_HIGH"
  expect_code 0 "$RC" "a timed hold on battery above the floor must succeed"
  assert_equals "" "$OUT" "a verified timed hold must stay silent"
  assert_equals "status
start 10800 -i
verify" "$(calls_of "$dir")" "battery above the floor must start the 3 hour timed hold"
  pass "battery above the floor starts a timed hold and verifies it"
}

test_battery_below_floor_starts_nothing() {
  local dir
  dir=$(new_case battery-low)
  run_ensure "$dir" off "$BATTERY_LOW"
  expect_code 1 "$RC" "battery below the floor must report not ensured"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - on battery at 12%, below the 20% floor; plug in to mains power" \
    "battery below the floor must print the reason and the fix"
  assert_equals "status" "$(calls_of "$dir")" "battery below the floor must not start a hold"
  pass "battery below the floor starts nothing and prints the line"
}

test_launcher_missing_prints_line() {
  local dir
  dir=$(new_case launcher-missing)
  rm -f "$dir/bin/launcher"
  run_ensure "$dir" off "$AC_POWER"
  expect_code 1 "$RC" "a missing launcher must report not ensured"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - launcher $dir/bin/launcher is missing or not executable; fix launcher= in config/keep-awake" \
    "a missing launcher must name the path and the fix"
  pass "a missing launcher prints the line"
}

test_config_absent_makes_no_call() {
  local dir
  dir=$(new_case config-absent)
  rm -f "$dir/home/config/keep-awake"
  # The power reader would record a call too, so neither may run.
  printf '#!/usr/bin/env bash\nprintf pmset >> %q\n' "$dir/calls" > "$dir/bin/pmset"
  run_ensure "$dir" off "$AC_POWER"
  expect_code 0 "$RC" "an absent config must be a no-op"
  assert_equals "" "$OUT" "an absent config must print nothing"
  assert_absent "$dir/calls" "an absent config must not call the launcher or read power"
  pass "an absent config makes no call and prints nothing"
}

test_hanging_launcher_is_cut_off_inside_the_bound() {
  local dir start elapsed
  dir=$(new_case hang)
  start=$(date +%s)
  FM_KEEP_AWAKE_TIMEOUT=2 run_ensure "$dir" hang "$AC_POWER"
  elapsed=$(( $(date +%s) - start ))
  expect_code 1 "$RC" "a hanging launcher must report not ensured"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - launcher status did not finish inside the 2s bound" \
    "a hanging launcher must name the bound"
  [ "$elapsed" -le 6 ] || fail "a hanging launcher held ensure for ${elapsed}s against a 2s bound"
  assert_equals "status" "$(calls_of "$dir")" "a cut-off status must not be followed by a start"
  pass "a hanging launcher is cut off inside the bound"
}

test_status_only_launcher_is_not_a_hold() {
  local dir
  dir=$(new_case status-only)
  run_ensure "$dir" status-only "$AC_POWER"
  expect_code 1 "$RC" "STATUS=running without ASSERTIONS=active must not count as a hold"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - launcher start-pid $$ exited 0 (STATUS=running) and verify found no active hold" \
    "a launcher that only claims running must not pass"
  assert_equals "status
start-pid $$ -i
verify" "$(calls_of "$dir")" "an unproven running claim must be re-verified after the start"

  dir=$(new_case markers-rc1)
  run_ensure "$dir" markers-rc1 "$AC_POWER"
  expect_code 1 "$RC" "both markers with a failing verify must not count as a hold"
  assert_contains "$OUT" "verify found no active hold" "a failing verify must not pass on its markers alone"
  pass "a launcher that only says running passes nothing"
}

test_failed_start_carries_launcher_reason() {
  local dir
  dir=$(new_case start-fails)
  run_ensure "$dir" start-fails "$AC_POWER"
  expect_code 1 "$RC" "a failed start must report not ensured"
  assert_contains "$OUT" "launcher start-pid $$ exited 1 (ERROR=launchctl could not start the one-shot LaunchAgent) and verify found no active hold; run $dir/bin/launcher status to inspect" \
    "a failed start must carry the launcher's own reason and the fix"
  pass "a failed start carries the launcher's reason"
}

test_not_macos_prints_skip_line() {
  local dir
  dir=$(new_case not-macos)
  rm -f "$dir/bin/pmset"
  run_ensure "$dir" off "$AC_POWER"
  expect_code 1 "$RC" "a host without the power reader must report not ensured"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - no macOS power reader at $dir/bin/pmset, so this host is not macOS; remove config/keep-awake on this host" \
    "a non-macOS host must print the one skip line"
  assert_absent "$dir/calls" "a non-macOS host must not call the launcher"
  pass "a host that is not macOS prints the one skip line"
}

test_invalid_config_prints_line() {
  local dir
  dir=$(new_case invalid-config)
  printf 'launcher=%s\nbattery-floor=10\n' "$dir/bin/launcher" > "$dir/home/config/keep-awake"
  run_ensure "$dir" off "$AC_POWER"
  expect_code 1 "$RC" "an invalid config must report not ensured"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - config/keep-awake has unknown key 'battery-floor'" "a key other than launcher must be named as unknown"
  assert_absent "$dir/calls" "an invalid config must not call the launcher"
  pass "an invalid config prints the line without calling the launcher"
}

test_dead_session_pid_on_mains_starts_nothing() {
  local dir dead
  dir=$(new_case dead-pid)
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  RC=0
  OUT=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$dir/home" FM_KEEP_AWAKE_PMSET="$dir/bin/pmset" \
    FAKE_LAUNCHER_MODE=off FAKE_PMSET_OUT="$AC_POWER" \
    "$KEEP_AWAKE" ensure --session-pid "$dead" 2>&1) || RC=$?
  expect_code 1 "$RC" "a dead session pid must report not ensured"
  assert_contains "$OUT" "KEEP_AWAKE: not ensured - no live session pid to tie the hold to" "a dead session pid must be named"
  assert_equals "status" "$(calls_of "$dir")" "a dead session pid must not start a hold"
  pass "a dead session pid on mains starts nothing"
}

test_not_running_on_mains_starts_tied_to_session_then_verifies
test_hold_tied_to_this_session_on_mains_is_silent
test_timer_hold_on_mains_prints_line_and_leaves_it
test_hold_tied_to_another_pid_on_mains_prints_line
test_existing_timer_on_battery_is_silent
test_battery_above_floor_starts_timed_hold
test_battery_below_floor_starts_nothing
test_launcher_missing_prints_line
test_config_absent_makes_no_call
test_hanging_launcher_is_cut_off_inside_the_bound
test_status_only_launcher_is_not_a_hold
test_failed_start_carries_launcher_reason
test_not_macos_prints_skip_line
test_invalid_config_prints_line
test_dead_session_pid_on_mains_starts_nothing

echo "# fm-keep-awake.test.sh: all assertions passed"
