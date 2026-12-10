#!/usr/bin/env bash
# tests/fm-wake-drain-ack-last.test.sh - `fm-wake-drain.sh --ack-last` must
# acknowledge exactly what the last WAKE_ACK_REQUIRED line named and nothing
# more, refuse when there is nothing recorded to acknowledge, and leave the same
# state as the explicit `--ack-through SEQUENCE --recovery-generation GENERATION`
# form given the same presentation. Every case drives the real drain against a
# real durable queue; the explicit form runs in a byte-identical copy of the
# home so the two outcomes can be compared directly.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
LIB="$ROOT/bin/fm-wake-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-drain-ack-last-tests)

# Set SEQUENCE and GENERATION from a drain's WAKE_ACK_REQUIRED line, parsed the
# way the away daemon and the return path parse it.
read_ack_line() {  # <stderr-file>
  SEQUENCE=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$1")
  GENERATION=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$1")
  [ -n "$SEQUENCE" ] && [ -n "$GENERATION" ] || fail "drain printed no parseable acknowledgement: $(cat "$1")"
  grep -Fq 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-last, ' "$1" \
    || fail "the acknowledgement line did not name --ack-last: $(cat "$1")"
}

queued() {  # <state> <key>
  grep -Fq "$(printf '\t%s\t' "$2")" "$1/.wake-queue"
}

# Run --ack-last in <dir>/state and the explicit form in a copy taken just
# before, then require the same exit status, output, and resulting state.
compare_forms() {  # <dir> <sequence> <generation>
  local dir=$1 copy="$1-explicit" rc_last=0 rc_explicit=0
  mkdir -p "$copy"
  cp -Rp "$dir/state" "$copy/state" || fail "could not copy the presented home"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --ack-last > "$dir/last.out" 2> "$dir/last.err" || rc_last=$?
  FM_STATE_OVERRIDE="$copy/state" "$DRAIN" --ack-through "$2" --recovery-generation "$3" \
    > "$copy/explicit.out" 2> "$copy/explicit.err" || rc_explicit=$?
  [ "$rc_last" -eq 0 ] || fail "--ack-last failed: $(cat "$dir/last.err")"
  [ "$rc_last" -eq "$rc_explicit" ] || fail "--ack-last exited $rc_last but the explicit form exited $rc_explicit"
  cmp -s "$dir/last.out" "$copy/explicit.out" || fail "the two forms printed different output"
  cmp -s "$dir/last.err" "$copy/explicit.err" \
    || fail "the two forms reported differently: $(cat "$dir/last.err") vs $(cat "$copy/explicit.err")"
  diff -r "$dir/state" "$copy/state" > "$dir/state.diff" \
    || fail "the two forms left different state: $(cat "$dir/state.diff")"
}

expect_refusal() {  # <state> <expected-text> <label> [<actor>]
  local rc=0
  FM_STATE_OVERRIDE="$1" FM_SUPERVISION_ACTOR="${4:-main}" "$DRAIN" --ack-last \
    > "$1/../refusal.out" 2> "$1/../refusal.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "$3: --ack-last succeeded instead of refusing"
  grep -Fq "$2" "$1/../refusal.err" || fail "$3: refusal did not say '$2': $(cat "$1/../refusal.err")"
  grep -Fq 'run bin/fm-wake-drain.sh' "$1/../refusal.err" || fail "$3: refusal did not name the fix"
  [ "$(awk 'END { print NR }' "$1/../refusal.err")" -eq 1 ] || fail "$3: refusal was not one line: $(cat "$1/../refusal.err")"
}

test_ack_last_consumes_exactly_the_presented_rows() {
  local dir state
  dir=$(make_case presented)
  state="$dir/state"
  append_wake "$state" check first 'check: first' || fail "first append failed"
  append_wake "$state" check second 'check: second' || fail "second append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  read_ack_line "$dir/drain.err"
  [ "$SEQUENCE" = 2 ] || fail "drain named cutoff $SEQUENCE for two presented rows"
  queued "$state" first || fail "presentation consumed the first row before acknowledgement"
  queued "$state" second || fail "presentation consumed the second row before acknowledgement"

  append_wake "$state" check later 'check: queued after presentation' || fail "later append failed"
  compare_forms "$dir" "$SEQUENCE" "$GENERATION"
  ! queued "$state" first || fail "--ack-last left the first presented row queued"
  ! queued "$state" second || fail "--ack-last left the second presented row queued"
  queued "$state" later || fail "--ack-last consumed a row queued after the presentation"

  expect_refusal "$state" 'already acknowledged' "a repeated --ack-last"
  queued "$state" later || fail "a refused --ack-last consumed the later row"
  expect_refusal "$dir-explicit/state" 'already acknowledged' "--ack-last after the explicit form"
  pass "--ack-last consumes exactly the presented rows, keeps a later row, refuses a repeat, and matches the explicit form"
}

test_ack_last_without_presentation_refuses() {
  local dir state
  dir=$(make_case unpresented)
  state="$dir/state"
  append_wake "$state" check waiting 'check: never presented' || fail "append failed"
  expect_refusal "$state" 'no drain presentation is on record' "--ack-last before any drain"
  queued "$state" waiting || fail "a refused --ack-last consumed an unpresented row"
  [ ! -e "$state/.wake-ack-last-main" ] || fail "a refused --ack-last created a presentation record"
  pass "--ack-last with no recorded presentation refuses and consumes nothing"
}

test_moved_generation_matches_the_explicit_form() {
  local dir state newer
  dir=$(make_case moved-generation)
  state="$dir/state"
  append_wake "$state" check first 'check: first generation' || fail "append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  read_ack_line "$dir/drain.err"
  # Retire the presented generation and open a newer episode through the
  # production marker owner, as a later down stretch would.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_ack "$2" "$3" && fm_recovery_marker_publish "$2" downtime
  ' _ "$LIB" "$state/.watcher-down" "$GENERATION" || fail "could not move the recovery generation"
  newer=$(cat "$state/.watcher-down")
  [ "${newer##*:}" != "$GENERATION" ] || fail "the recovery generation did not move"

  compare_forms "$dir" "$SEQUENCE" "$GENERATION"
  grep -Fq 'newer recovery episode is pending' "$dir/last.err" \
    || fail "--ack-last did not name the newer episode's remedy: $(cat "$dir/last.err")"
  [ "$(cat "$state/.watcher-down")" = "$newer" ] || fail "--ack-last retired the newer recovery episode"
  ! queued "$state" first || fail "--ack-last kept the presented row"
  expect_refusal "$state" 'already acknowledged' "--ack-last after a moved-generation acknowledgement"
  pass "--ack-last under a retired generation does exactly what the explicit form does and never retires the newer episode"
}

test_empty_queue_recovery_acknowledges_through_ack_last() {
  local dir state
  dir=$(make_case recovery-only)
  state="$dir/state"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_publish "$2" downtime' \
    _ "$LIB" "$state/.watcher-down" || fail "could not publish a recovery episode"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  read_ack_line "$dir/drain.err"
  [ "$SEQUENCE" = 0 ] || fail "an empty-queue recovery named cutoff $SEQUENCE"
  compare_forms "$dir" "$SEQUENCE" "$GENERATION"
  [ "$(cat "$state/.watcher-down")" = "acked:handling:$GENERATION" ] \
    || fail "--ack-last did not retire the presented recovery episode: $(cat "$state/.watcher-down")"
  expect_refusal "$state" 'already acknowledged' "a repeated recovery --ack-last"
  pass "--ack-last retires an empty-queue recovery episode exactly once"
}

test_branch_record_cannot_acknowledge_a_republished_grant() {
  local dir state
  dir=$(make_case branch-regrant)
  state="$dir/state"
  append_wake "$state" check main-only 'check: main row' || fail "main append failed"
  append_wake "$state" signal task-a 'signal: task-a' || fail "task-a append failed"
  append_wake "$state" signal task-b 'signal: task-b' || fail "task-b append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" regrant || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish regrant 3 || fail "first grant failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/b1.out" 2> "$dir/b1.err" \
    || fail "first branch drain failed: $(cat "$dir/b1.err")"
  read_ack_line "$dir/b1.err"
  [ "$SEQUENCE" = 3 ] || fail "branch drain named cutoff $SEQUENCE for its granted row 3"

  # The prompt settles without acknowledging; the next prompt is granted a lower
  # row its branch never saw. The explicit values above would consume it.
  FM_STATE_OVERRIDE="$state" "$GRANT" release regrant || fail "grant release failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish regrant 2 || fail "second grant failed"
  expect_refusal "$state" 'changed since' "--ack-last against a republished grant" branch
  queued "$state" task-a || fail "a stale branch record consumed a row its prompt never presented"
  queued "$state" task-b || fail "a refused branch --ack-last consumed a row"

  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/b2.out" 2> "$dir/b2.err" \
    || fail "second branch drain failed: $(cat "$dir/b2.err")"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-last 2> "$dir/b2-ack.err" \
    || fail "branch --ack-last after its own drain failed: $(cat "$dir/b2-ack.err")"
  ! queued "$state" task-a || fail "branch --ack-last kept its presented row"
  queued "$state" main-only || fail "branch --ack-last consumed a main-owned row"
  queued "$state" task-b || fail "branch --ack-last consumed a released row outside its grant"
  pass "a branch record never acknowledges a later grant, and acknowledges exactly its own presented grant"
}

test_ack_last_consumes_exactly_the_presented_rows
test_ack_last_without_presentation_refuses
test_moved_generation_matches_the_explicit_form
test_empty_queue_recovery_acknowledges_through_ack_last
test_branch_record_cannot_acknowledge_a_republished_grant
