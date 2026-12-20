#!/usr/bin/env bash
# Run the integration tests against a provisioned Vagrant guest.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
if [ ! -f .vagrant/vagrant-env.sh ]; then
  scripts/vagrant-inventory.sh || exit 1
fi
# shellcheck disable=SC1091
set -a; . .vagrant/vagrant-env.sh; set +a
export ANSIBLE_CONFIG="$PWD/ansible-vagrant.cfg"

# A suite owns shared guest state, including APT, the firewall and reboots.
exec 9>.vagrant/integration-test.lock
flock -n 9 || { echo 'Another integration suite is running.' >&2; exit 1; }

shopt -s nullglob
tests=(tests/integration/test_*.sh)
if [ "$#" -gt 1 ]; then
  echo 'Usage: scripts/vagrant-test.sh [--smoke|test_NAME.sh]' >&2
  exit 2
fi
unset BASELINE_TEST_RUN_DIR BASELINE_TEST_EXTENSION_SYNC
case "${1:-}" in
  '') full_suite=yes ;;
  --smoke)
    full_suite=no
    tests=(tests/integration/test_{access,apt,firewall,identity,logging,packages,post_quantum,ssh}.sh)
    ;;
  test_*.sh)
    full_suite=no
    if [[ "$1" == */* || ! -f "tests/integration/$1" ]]; then
      echo "Unknown integration test: $1" >&2
      exit 2
    fi
    tests=("tests/integration/$1")
    ;;
  *) echo 'Usage: scripts/vagrant-test.sh [--smoke|test_NAME.sh]' >&2; exit 2 ;;
esac

if [ "${#tests[@]}" -eq 0 ]; then
  echo 'No integration tests found.' >&2
  exit 1
fi

logs=$(mktemp -d "$PWD/.vagrant/test-results.XXXXXX") || exit 1
concurrent="${BASELINE_TEST_CONCURRENT:-yes}"
case "$concurrent" in yes|no) ;; *) echo 'BASELINE_TEST_CONCURRENT must be yes or no' >&2; exit 2 ;; esac
export BASELINE_TEST_CONCURRENT="$concurrent"
share_extensions=no
if [ "$full_suite" = yes ]; then
  export BASELINE_TEST_RUN_DIR="$logs"
  if [ "$concurrent" = yes ] && [ -f tests/integration/test_diagnostics.sh ] &&
      [ -f tests/integration/test_idempotence.sh ] && [ -f tests/integration/test_firewall_extensions.sh ]; then
    share_extensions=yes
  fi
  ordered=()
  for test in "${tests[@]}"; do
    case "$test" in
      */test_diagnostics.sh) [ "$share_extensions" = no ] || continue ;;
      */test_idempotence.sh) [ ! -f tests/integration/test_diagnostics.sh ] || continue ;;
      */test_reboot.sh) [ ! -f tests/integration/test_firewall_extensions.sh ] || continue ;;
    esac
    ordered+=("$test")
    case "$test" in
      */test_diagnostics.sh)
        [ ! -f tests/integration/test_idempotence.sh ] || ordered+=(tests/integration/test_idempotence.sh)
        ;;
      */test_firewall_extensions.sh)
        [ ! -f tests/integration/test_reboot.sh ] || ordered+=(tests/integration/test_reboot.sh)
        ;;
    esac
  done
  tests=("${ordered[@]}")
fi

ssh_opts=(
  -i "$BASELINE_VAGRANT_KEY" -o IdentitiesOnly=yes -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$PWD/.vagrant/known_hosts"
  -o LogLevel=ERROR -o ConnectTimeout=10 -p "$BASELINE_VAGRANT_PORT"
)
endpoint="$BASELINE_VAGRANT_USER@$BASELINE_VAGRANT_HOST"

# Private sockets are owned by the individual test, including when another
# test holds the guest's already-installed firewall extension fixture.
run_test() (
  if [ "${BASELINE_TEST_MULTIPLEX:-yes}" = yes ]; then
    ssh_dir=$(mktemp -d /tmp/baseline-test-ssh.XXXXXX) || exit 1
    socket="$ssh_dir/control"
    # shellcheck disable=SC2329 # Invoked by the EXIT trap.
    cleanup_master() {
      if [ -S "$socket" ]; then
        ssh "${ssh_opts[@]}" -o "ControlPath=$socket" -O exit "$endpoint" >/dev/null 2>&1 || true
        rm -f -- "$socket"
      fi
      rm -f "$ssh_dir/master.log"
      rmdir "$ssh_dir"
    }
    trap cleanup_master EXIT
    if ! ssh "${ssh_opts[@]}" -o ControlMaster=yes -o ControlPersist=no \
        -o "ControlPath=$socket" -fN "$endpoint" > "$ssh_dir/master.log" 2>&1 9>&-; then
      cat "$ssh_dir/master.log" >&2
      echo 'FAIL could not establish test SSH connection' >&2
      exit 1
    fi
    export BASELINE_TEST_CONTROL_PATH="$socket"
    export ANSIBLE_SSH_ARGS="-o ControlMaster=no -o ControlPersist=no -o ControlPath=$socket"
  else
    unset BASELINE_TEST_CONTROL_PATH
    export ANSIBLE_SSH_ARGS='-o ControlMaster=no -o ControlPersist=no -o ControlPath=none'
  fi
  bash "$1"
)

extension_pid=''
convergence_fd=''

release_convergence() {
  if [ -n "$convergence_fd" ]; then
    exec {convergence_fd}>&-
    convergence_fd=''
  fi
}

interrupt_suite() {
  trap '' INT TERM
  if [ -n "$extension_pid" ]; then
    touch "$logs/extension-abort"
    release_convergence
    printf '\nInterrupted. Waiting for firewall fixture cleanup.\n' >&2
    wait "$extension_pid" || true
  fi
  exit "$1"
}
trap 'interrupt_suite 130' INT
trap 'interrupt_suite 143' TERM

passed=0
failed=0
failed_names=()
suite_start=$SECONDS

record_result() {
  local test="$1" elapsed="$2" status="$3"
  printf '===== %s (%ss, exit %s) =====\n' "$test" "$elapsed" "$status"
  if [ "$status" -eq 0 ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    failed_names+=("$test ($elapsed s, exit $status)")
    printf '%s\n' "$test" >> "$logs/failed-tests"
  fi
}

run_step() {
  local test="$1" log start status
  local -a statuses
  printf '\n===== %s =====\n' "$test"
  log="$logs/$(basename "$test").log"
  start=$SECONDS
  run_test "$test" 2>&1 | tee "$log"
  statuses=("${PIPESTATUS[@]}")
  status=${statuses[0]}
  if [ "${statuses[1]}" -ne 0 ]; then status=1; fi
  record_result "$test" "$((SECONDS - start))" "$status"
}

run_shared_extensions() {
  local test="$1" log start status=0 deadline duration worker_status restore_monitor=no protocol_failure=''
  log="$logs/$(basename "$test").log"
  start=$SECONDS
  printf '\n===== preparing %s (shared convergence) =====\n' "$test"
  if ! exec {convergence_fd}> "$logs/extension-convergence.lock" || ! flock -x "$convergence_fd"; then
    printf 'FAIL could not acquire the extension convergence lock\n' | tee "$log" >&2
    release_convergence
    record_result "$test" 0 1
    run_step tests/integration/test_diagnostics.sh
    run_step tests/integration/test_idempotence.sh
    return
  fi
  # An interrupt directed at the suite must leave the fixture worker alive
  # long enough to observe the abort marker and restore the guest.
  if [[ $- != *m* ]]; then set -m; restore_monitor=yes; fi
  (
    exec {convergence_fd}>&-
    worker_start=$SECONDS
    BASELINE_TEST_EXTENSION_SYNC="$logs" run_test "$test" > "$log" 2>&1
    status=$?
    printf '%s %s\n' "$((SECONDS - worker_start))" "$status" > "$logs/extension-finished" || status=1
    exit "$status"
  ) </dev/null &
  extension_pid=$!
  if [ "$restore_monitor" = yes ]; then set +m; fi
  deadline=$((SECONDS + 120))
  while [ ! -f "$logs/extension-ready" ] && [ ! -f "$logs/extension-finished" ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      protocol_failure='FAIL firewall extension fixture did not become ready'
      touch "$logs/extension-abort"
      status=1
      break
    fi
    sleep 0.1
  done
  if [ "$status" -ne 0 ] || [ -f "$logs/extension-finished" ]; then
    if [ -z "$protocol_failure" ]; then protocol_failure='FAIL firewall extension fixture stopped before shared convergence'; fi
    status=1
    touch "$logs/extension-abort"
    release_convergence
    wait "$extension_pid" || status=$?
    extension_pid=''
  fi
  # The extension fixture cannot clean up while either full apply is active.
  run_step tests/integration/test_diagnostics.sh
  run_step tests/integration/test_idempotence.sh
  if [ -n "$extension_pid" ]; then
    if ! touch "$logs/extension-converged"; then
      protocol_failure='FAIL could not publish shared convergence completion'
      touch "$logs/extension-abort" || true
      status=1
    fi
    release_convergence
    wait "$extension_pid" || status=$?
    extension_pid=''
  fi
  if [ -n "$protocol_failure" ]; then printf '%s\n' "$protocol_failure" >> "$log" || status=1; fi
  printf '\n===== %s =====\n' "$test"
  cat "$log" || status=1
  duration=$((SECONDS - start))
  if read -r duration worker_status < "$logs/extension-finished" &&
      [[ "$duration" =~ ^[0-9]+$ && "$worker_status" =~ ^[0-9]+$ ]]; then
    [ "$worker_status" -eq 0 ] || status="$worker_status"
  else
    duration=$((SECONDS - start))
    status=1
  fi
  record_result "$test" "$duration" "$status"
}

for test in "${tests[@]}"; do
  if [ "$share_extensions" = yes ] && [[ "$test" == */test_firewall_extensions.sh ]]; then
    run_shared_extensions "$test"
  else
    run_step "$test"
  fi
done

printf '\n===== summary =====\n'
printf 'passed: %d\nfailed: %d\nelapsed: %ss\n' "$passed" "$failed" "$((SECONDS - suite_start))"
if [ "$failed" -ne 0 ]; then
  for name in "${failed_names[@]}"; do printf 'FAILED %s\n' "$name"; done
  while IFS= read -r test; do
    log="$logs/$(basename "$test").log"
    printf '\n--- %s ---\n' "$test"
    if ! grep -A 3 -E '^(FAIL|fatal:|\[ERROR\])' "$log"; then
      tail -n 12 "$log"
    fi
  done < "$logs/failed-tests"
fi
printf 'Test logs: %s\n' "$logs"
[ "$failed" -eq 0 ]
