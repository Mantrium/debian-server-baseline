#!/usr/bin/env bash
# Regression tests for successful recap evidence and suite error reporting.
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$PWD"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/tests/integration" "$fixture/scripts" "$fixture/.vagrant"
cp tests/integration/lib.sh "$fixture/tests/integration/"
cp scripts/vagrant-test.sh "$fixture/scripts/"
cat > "$fixture/.vagrant/vagrant-env.sh" <<'ENV'
BASELINE_VAGRANT_HOST=127.0.0.1
BASELINE_VAGRANT_PORT=22
BASELINE_VAGRANT_USER=fixture
BASELINE_VAGRANT_KEY=/unused
ENV

# Source the same helper using an isolated, synthetic inventory.
# shellcheck source=/dev/null
. "$fixture/tests/integration/lib.sh"
set -euo pipefail
expect_failure() {
  if "$@"; then
    printf 'Unexpected success: %s\n' "$*" >&2
    exit 1
  fi
}
recap='baseline : ok=148 changed=0 unreachable=0 failed=0 skipped=13'
valid_recap "$recap"
expect_failure valid_recap 'baseline : ok=3 changed=0 unreachable=1 failed=0'
expect_failure valid_recap 'baseline : ok=3 changed=0 unreachable=0 failed=1'
expect_failure valid_recap ''
[ "$(play_recap printf '%s\n' "$recap")" = "$recap" ]
# shellcheck disable=SC2016
expect_failure play_recap bash -c 'printf "%s\n" "$1"; exit 4' bash "$recap" >/dev/null 2>&1
expect_failure play_recap printf '%s\n' 'baseline : ok=1 changed=0 unreachable=0 failed=1' >/dev/null 2>&1

# Simulate a complete suite, including failed checks and new test discovery.
for name in access diagnostics firewall_extensions idempotence reboot verify; do
  cat > "$fixture/tests/integration/test_$name.sh" <<'TEST'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >> "$BASELINE_TEST_RUN_DIR/order"
TEST
done
cat >> "$fixture/tests/integration/test_firewall_extensions.sh" <<'TEST'
if [ -n "${BASELINE_TEST_EXTENSION_SYNC:-}" ]; then
  if flock -n "$BASELINE_TEST_EXTENSION_SYNC/extension-convergence.lock" -c true; then exit 8; fi
  touch "$BASELINE_TEST_EXTENSION_SYNC/extension-ready"
  for _ in $(seq 1 100); do
    [ ! -f "$BASELINE_TEST_EXTENSION_SYNC/extension-converged" ] || break
    sleep 0.05
  done
  test -f "$BASELINE_TEST_EXTENSION_SYNC/extension-converged" || exit 4
  flock -w 5 "$BASELINE_TEST_EXTENSION_SYNC/extension-convergence.lock" -c true || exit 9
  grep -Fxq test_diagnostics.sh "$BASELINE_TEST_RUN_DIR/order" || exit 5
  grep -Fxq test_idempotence.sh "$BASELINE_TEST_RUN_DIR/order" || exit 6
fi
TEST
cat >> "$fixture/tests/integration/test_verify.sh" <<'TEST'
echo 'FAIL expected failure detail'
exit 3
TEST
if output=$(BASELINE_TEST_MULTIPLEX=no bash "$fixture/scripts/vagrant-test.sh" 2>&1); then
  echo 'A failed script was accepted by the suite' >&2
  exit 1
fi
[[ "$output" == *'failed: 1'* && "$output" == *'FAIL expected failure detail'* && "$output" == *'exit 3'* ]]
logs=$(printf '%s\n' "$output" | sed -n 's/^Test logs: //p')
expected=$'test_access.sh\ntest_firewall_extensions.sh\ntest_diagnostics.sh\ntest_idempotence.sh\ntest_reboot.sh\ntest_verify.sh'
[ "$(cat "$logs/order")" = "$expected" ]
# Serial mode retains the former independent convergence order.
if output=$(BASELINE_TEST_MULTIPLEX=no BASELINE_TEST_CONCURRENT=no bash "$fixture/scripts/vagrant-test.sh" 2>&1); then
  echo 'A failed script was accepted by the suite' >&2
  exit 1
fi
logs=$(printf '%s\n' "$output" | sed -n 's/^Test logs: //p')
expected=$'test_access.sh\ntest_diagnostics.sh\ntest_idempotence.sh\ntest_firewall_extensions.sh\ntest_reboot.sh\ntest_verify.sh'
[ "$(cat "$logs/order")" = "$expected" ]
# A failed setup must be reported and must not prevent unrelated tests from
# running, even when the extension never publishes its ready marker.
cat > "$fixture/tests/integration/test_firewall_extensions.sh" <<'TEST'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >> "$BASELINE_TEST_RUN_DIR/order"
echo 'FAIL extension setup failed'
exit 7
TEST
if output=$(BASELINE_TEST_MULTIPLEX=no bash "$fixture/scripts/vagrant-test.sh" 2>&1); then
  echo 'A failed fixture setup was accepted by the suite' >&2
  exit 1
fi
[[ "$output" == *'failed: 2'* && "$output" == *'FAIL extension setup failed'* ]]
logs=$(printf '%s\n' "$output" | sed -n 's/^Test logs: //p')
[ "$(cat "$logs/order")" = $'test_access.sh\ntest_firewall_extensions.sh\ntest_diagnostics.sh\ntest_idempotence.sh\ntest_reboot.sh\ntest_verify.sh' ]
# A zero exit without publishing readiness is still a protocol failure.
cat > "$fixture/tests/integration/test_firewall_extensions.sh" <<'TEST'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >> "$BASELINE_TEST_RUN_DIR/order"
exit 0
TEST
if output=$(BASELINE_TEST_MULTIPLEX=no bash "$fixture/scripts/vagrant-test.sh" 2>&1); then
  echo 'A fixture that skipped readiness was accepted by the suite' >&2
  exit 1
fi
[[ "$output" == *'failed: 2'* && "$output" == *'FAIL firewall extension fixture stopped before shared convergence'* ]]
# Standalone execution ignores any caller-owned synchronization markers.
cat > "$fixture/tests/integration/test_access.sh" <<'TEST'
#!/usr/bin/env bash
test -z "${BASELINE_TEST_EXTENSION_SYNC:-}"
TEST
BASELINE_TEST_MULTIPLEX=no BASELINE_TEST_EXTENSION_SYNC=/unused bash "$fixture/scripts/vagrant-test.sh" test_access.sh >/dev/null
cat > "$fixture/tests/integration/test_access.sh" <<'TEST'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >> "$BASELINE_TEST_RUN_DIR/order"
TEST
# Removing an anchor must not silently remove its dependent test.
rm "$fixture/tests/integration/test_diagnostics.sh" "$fixture/tests/integration/test_firewall_extensions.sh"
if output=$(BASELINE_TEST_MULTIPLEX=no bash "$fixture/scripts/vagrant-test.sh" 2>&1); then
  echo 'A failed script was accepted by the suite' >&2
  exit 1
fi
logs=$(printf '%s\n' "$output" | sed -n 's/^Test logs: //p')
expected=$'test_access.sh\ntest_idempotence.sh\ntest_reboot.sh\ntest_verify.sh'
[ "$(cat "$logs/order")" = "$expected" ]
expect_failure env BASELINE_TEST_MULTIPLEX=no bash "$fixture/scripts/vagrant-test.sh" test_missing.sh >/dev/null 2>&1
# An interruption to the suite's process group drains the extension worker.
cat > "$fixture/tests/integration/test_firewall_extensions.sh" <<'TEST'
#!/usr/bin/env bash
trap 'printf "cleanup completed\n"; sleep 0.2; touch "$SIGNAL_CLEANED"' EXIT
touch "$BASELINE_TEST_EXTENSION_SYNC/extension-ready" "$SIGNAL_READY"
until [ -f "$BASELINE_TEST_EXTENSION_SYNC/extension-abort" ]; do sleep 0.02; done
TEST
cat > "$fixture/tests/integration/test_diagnostics.sh" <<'TEST'
#!/usr/bin/env bash
sleep 0.4
TEST
cat > "$fixture/tests/integration/test_idempotence.sh" <<'TEST'
#!/usr/bin/env bash
exit 0
TEST
BASELINE_TEST_MULTIPLEX=no SIGNAL_READY="$fixture/signal-ready" SIGNAL_CLEANED="$fixture/signal-cleaned" \
  setsid bash "$fixture/scripts/vagrant-test.sh" > "$fixture/interrupted.log" 2>&1 &
runner_pid=$!
for _ in $(seq 1 100); do
  [ ! -f "$fixture/signal-ready" ] || break
  sleep 0.02
done
[ -f "$fixture/signal-ready" ]
kill -TERM -- "-$runner_pid"
status=0
wait "$runner_pid" || status=$?
[ "$status" -eq 143 ]
[ -f "$fixture/signal-cleaned" ]
cd "$root"
printf 'Runner and recap regression checks passed.\n'
