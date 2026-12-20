#!/usr/bin/env bash
# Assert two consecutive full baseline applications succeed and the second
# changes nothing. Diagnostics can supply the first run within this suite.

# shellcheck source=tests/integration/lib.sh
. "$(dirname "$0")/lib.sh"

if [ -n "${BASELINE_TEST_RUN_DIR:-}" ] && [ -f "$BASELINE_TEST_RUN_DIR/diagnostics-recap" ]; then
  first="$(cat "$BASELINE_TEST_RUN_DIR/diagnostics-recap")"
  echo 'Reusing the successful full baseline application from diagnostics.'
else
  first="$(baseline_apply "")" || baseline_fail 'the first full provisioning succeeds'
fi
if valid_recap "$first"; then
  baseline_ok 'the first run reports a successful recap'
else
  baseline_fail 'the first run reports a successful recap' "actual: $first"
fi
second="$(baseline_apply "")" || baseline_fail 'the second full provisioning succeeds'
if valid_recap "$second"; then
  baseline_ok 'the second run reports a successful recap'
else
  baseline_fail 'the second run reports a successful recap' "actual: $second"
fi
second_changed="$(printf '%s\n' "$second" | sed -n 's/.*changed=\([0-9]*\).*/\1/p')"
assert_eq 'the second run changes nothing' '0' "${second_changed:-missing}"
if [ "$baseline_failures" -eq 0 ] && [ -n "${BASELINE_TEST_RUN_DIR:-}" ]; then
  printf '%s\n' "$second" > "$BASELINE_TEST_RUN_DIR/idempotence-recap"
fi
finish
