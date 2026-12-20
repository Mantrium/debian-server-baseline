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
unset BASELINE_TEST_RUN_DIR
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
if [ "$full_suite" = yes ]; then
  # Diagnostics supplies the first full convergence for idempotence. The
  # extension test supplies the actual reboot for the reboot test. Keep all
  # other discovered scripts, including newly added ones.
  export BASELINE_TEST_RUN_DIR="$logs"
  ordered=()
  for test in "${tests[@]}"; do
    case "$test" in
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

# Each test gets a private SSH socket and its own log. Closing the socket
# also prevents unrelated direct SSH probes from using the connection.
ssh_dir=$(mktemp -d /tmp/baseline-test-ssh.XXXXXX) || exit 1
socket="$ssh_dir/control"
ssh_opts=(
  -i "$BASELINE_VAGRANT_KEY" -o IdentitiesOnly=yes -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$PWD/.vagrant/known_hosts"
  -o LogLevel=ERROR -o ConnectTimeout=10 -p "$BASELINE_VAGRANT_PORT"
)
endpoint="$BASELINE_VAGRANT_USER@$BASELINE_VAGRANT_HOST"
stop_master() {
  if [ -S "$socket" ]; then
    ssh "${ssh_opts[@]}" -o "ControlPath=$socket" -O exit "$endpoint" >/dev/null 2>&1 || true
    rm -f -- "$socket"
  fi
}
cleanup() {
  stop_master
  rm -f "$ssh_dir/master.log"
  rmdir "$ssh_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run_test() (
  if [ "${BASELINE_TEST_MULTIPLEX:-yes}" = yes ]; then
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

passed=0
failed=0
failed_names=()
suite_start=$SECONDS
for test in "${tests[@]}"; do
  printf '\n===== %s =====\n' "$test"
  log="$logs/$(basename "$test").log"
  start=$SECONDS
  run_test "$test" 2>&1 | tee "$log"
  statuses=("${PIPESTATUS[@]}")
  status=${statuses[0]}
  if [ "${statuses[1]}" -ne 0 ]; then status=1; fi
  stop_master
  elapsed=$((SECONDS - start))
  printf '===== %s (%ss, exit %s) =====\n' "$test" "$elapsed" "$status"
  if [ "$status" -eq 0 ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    failed_names+=("$test ($elapsed s, exit $status)")
    printf '%s\n' "$test" >> "$logs/failed-tests"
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
