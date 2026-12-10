#!/usr/bin/env bash
# Portable structural validation for the harness-adapters routing artifact, and
# for `fm-harness.sh plan`, which must print exactly what that artifact selects.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROUTER="$ROOT/.agents/skills/harness-adapters/SKILL.md"
TMP_ROOT=$(fm_test_tmproot fm-harness-adapter-references)
ROUTING_JSON="$TMP_ROOT/routing.json"

awk '
  /^```json harness-adapter-routing-v1$/ { capture = 1; next }
  capture && /^```$/ { exit }
  capture { print }
' "$ROUTER" > "$ROUTING_JSON"

jq -e '
  (.operations | type == "object") and
  (.harnesses | type == "object") and
  ([.operations[][] | select(type != "array")] | length == 0) and
  ([.operations[][][] | select(type != "string")] | length == 0) and
  ([.harnesses[] | select(type != "string")] | length == 0)
' "$ROUTING_JSON" >/dev/null || fail "harness adapter routing artifact is not a normalized operation and harness map"

jq -r '.operations[][][], .harnesses[]' "$ROUTING_JSON" | sort -u | while IFS= read -r path; do
  [ -r "$ROOT/.agents/skills/harness-adapters/$path" ] \
    || fail "harness adapter routing target is unreadable: $path"
done
pass "harness adapter routing artifact is normalized and every target is readable"

HARNESS_CMD="$ROOT/bin/fm-harness.sh"
SKILL_DIR="$ROOT/.agents/skills/harness-adapters"

# Print how many operation, scenario, and harness combinations in the routing
# object a plan command gets wrong: output that differs from the object's
# common references followed by its harness reference, or names an unreadable
# path. The default scenario is exercised by omitting it.
plan_mismatches() {  # <plan-command>
  local cmd=$1 operation scenario harness expected actual path bad=0
  while IFS=$'\t' read -r operation scenario; do
    while IFS= read -r harness; do
      expected=$(jq -r --arg op "$operation" --arg sc "$scenario" --arg h "$harness" --arg dir "$SKILL_DIR" \
        '(.operations[$op][$sc][], .harnesses[$h]) | $dir + "/" + .' "$ROUTING_JSON")
      if [ "$scenario" = default ]; then
        actual=$("$cmd" plan "$operation" --harness "$harness" 2>/dev/null) || actual="exit $?"
      else
        actual=$("$cmd" plan "$operation" "$scenario" --harness "$harness" 2>/dev/null) || actual="exit $?"
      fi
      if [ "$actual" != "$expected" ]; then
        bad=$((bad + 1))
        continue
      fi
      while IFS= read -r path; do
        [ -r "$path" ] || bad=$((bad + 1))
      done <<EOF
$actual
EOF
    done < <(jq -r '.harnesses | keys_unsorted[]' "$ROUTING_JSON")
  done < <(jq -r '.operations | to_entries[] | .key as $op | .value | keys_unsorted[] | [$op, .] | @tsv' "$ROUTING_JSON")
  printf '%s\n' "$bad"
}

[ "$(plan_mismatches "$HARNESS_CMD")" -eq 0 ] \
  || fail "fm-harness.sh plan disagrees with the routing object for $(plan_mismatches "$HARNESS_CMD") combination(s)"

# Negative control: a stand-in that prints one fixed plan, taken from the
# object's first row, for every request must not pass the same comparison.
STANDIN="$TMP_ROOT/fixed-plan"
{
  printf '#!/usr/bin/env bash\ncat <<'"'"'PLAN'"'"'\n'
  jq -r --arg dir "$SKILL_DIR" \
    '((.operations | to_entries[0].value | to_entries[0].value[]), (.harnesses | to_entries[0].value)) | $dir + "/" + .' \
    "$ROUTING_JSON"
  printf 'PLAN\n'
} > "$STANDIN"
chmod +x "$STANDIN"
[ "$(plan_mismatches "$STANDIN")" -gt 0 ] || fail "the plan comparison cannot tell a fixed list from the routing object"
pass "fm-harness.sh plan prints exactly the routing object's pages, all readable, for every operation, scenario, and harness"

expect_plan_refusal() {  # <expected-exit> <label> <args...>
  local want=$1 label=$2 rc=0
  shift 2
  "$HARNESS_CMD" plan "$@" > "$TMP_ROOT/refusal.out" 2> "$TMP_ROOT/refusal.err" || rc=$?
  [ "$rc" -eq "$want" ] || fail "$label: exited $rc, expected $want: $(cat "$TMP_ROOT/refusal.err")"
  [ ! -s "$TMP_ROOT/refusal.out" ] || fail "$label: printed a plan while refusing: $(cat "$TMP_ROOT/refusal.out")"
}

expect_plan_refusal 2 "unknown operation" no-such-operation --harness claude
while IFS= read -r operation; do
  grep -Fq " $operation" "$TMP_ROOT/refusal.err" || fail "unknown-operation refusal omitted '$operation': $(cat "$TMP_ROOT/refusal.err")"
done < <(jq -r '.operations | keys_unsorted[]' "$ROUTING_JSON")
expect_plan_refusal 2 "unknown scenario" start no-such-scenario --harness claude
while IFS= read -r scenario; do
  grep -Fq " $scenario" "$TMP_ROOT/refusal.err" || fail "unknown-scenario refusal omitted '$scenario': $(cat "$TMP_ROOT/refusal.err")"
done < <(jq -r '.operations.start | keys_unsorted[]' "$ROUTING_JSON")
expect_plan_refusal 2 "missing harness" start
for unverified in no-such-harness unknown; do
  expect_plan_refusal 1 "unverified harness $unverified" start --harness "$unverified"
  grep -Fq "unknown harness '$unverified'" "$TMP_ROOT/refusal.err" \
    || fail "unverified harness $unverified was not refused as dispatch refuses it: $(cat "$TMP_ROOT/refusal.err")"
  while IFS= read -r harness; do
    grep -Fq " $harness" "$TMP_ROOT/refusal.err" || fail "unverified-harness refusal omitted '$harness'"
  done < <(jq -r '.harnesses | keys_unsorted[]' "$ROUTING_JSON")
done
pass "fm-harness.sh plan refuses unknown operations, scenarios, and unverified harnesses, naming the valid ones"
