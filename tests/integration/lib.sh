#!/usr/bin/env bash
#
# Shared helpers for the integration tests.
#
# Every tests/integration/test_*.sh sources this file. Tests run on the
# controller and inspect the Vagrant guest over SSH, so they exercise the
# machine exactly as an operator would.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT" || exit 1

# The Vagrant targets use ansible-vagrant.cfg, which disables SSH multiplexing.
# Direct test runs and the raw ansible-playbook calls in the tests must use the
# same configuration.
export ANSIBLE_CONFIG="${ANSIBLE_CONFIG:-$REPO_ROOT/ansible-vagrant.cfg}"

# Connection details produced by scripts/vagrant-inventory.sh.
if [ ! -f .vagrant/vagrant-env.sh ]; then
  scripts/vagrant-inventory.sh >/dev/null
fi
# shellcheck disable=SC1091
set -a; . .vagrant/vagrant-env.sh; set +a

: "${BASELINE_VAGRANT_HOST:?BASELINE_VAGRANT_HOST is not set}"
: "${BASELINE_VAGRANT_PORT:?BASELINE_VAGRANT_PORT is not set}"
: "${BASELINE_VAGRANT_USER:?BASELINE_VAGRANT_USER is not set}"
: "${BASELINE_VAGRANT_KEY:?BASELINE_VAGRANT_KEY is not set}"

USER_CONFIG="$REPO_ROOT/config/user.yml"

baseline_failures=0
baseline_checks=0

# guest <command> - run a command on the guest as the Vagrant user.
guest() {
  ssh -n -o ControlMaster=no -o ControlPersist=no \
      -o "ControlPath=${BASELINE_TEST_CONTROL_PATH:-none}" \
      -i "$BASELINE_VAGRANT_KEY" \
      -o StrictHostKeyChecking=accept-new \
      -o UserKnownHostsFile="$REPO_ROOT/.vagrant/known_hosts" \
      -o LogLevel=ERROR \
      -o ConnectTimeout=10 \
      -p "$BASELINE_VAGRANT_PORT" \
      "$BASELINE_VAGRANT_USER@$BASELINE_VAGRANT_HOST" "$@"
}

# Exercise real authentication even if the suite or the operator has a master.
fresh_ssh() {
  ssh -n -o ControlMaster=no -o ControlPersist=no -o ControlPath=none "$@"
}

# guest_root <command> - run a command on the guest with sudo.
guest_root() {
  guest "sudo -n $*"
}

require_guest_step() {
  if ! "$@"; then
    baseline_fail 'guest setup or mutation succeeds' "$*"
    exit 1
  fi
}

# user_config <key> - read a scalar value from config/user.yml.
user_config() {
  sed -n "s/^$1:[[:space:]]*//p" "$USER_CONFIG" | head -n 1 | sed -e 's/^"//' -e 's/"$//'
}

baseline_ok() {
  baseline_checks=$((baseline_checks + 1))
  printf 'ok   %s\n' "$1"
}

baseline_fail() {
  baseline_checks=$((baseline_checks + 1))
  baseline_failures=$((baseline_failures + 1))
  printf 'FAIL %s\n' "$1"
  shift
  for line in "$@"; do
    printf '       %s\n' "$line"
  done
}

# assert_eq <label> <expected> <actual>
assert_eq() {
  if [ "$2" = "$3" ]; then
    baseline_ok "$1"
  else
    baseline_fail "$1" "expected: $2" "actual:   $3"
  fi
}

# assert_contains <label> <haystack> <needle>
assert_contains() {
  case "$2" in
    *"$3"*) baseline_ok "$1" ;;
    *) baseline_fail "$1" "expected to contain: $3" "actual: $2" ;;
  esac
}

# assert_not_contains <label> <haystack> <needle>
assert_not_contains() {
  case "$2" in
    *"$3"*) baseline_fail "$1" "expected not to contain: $3" "actual: $2" ;;
    *) baseline_ok "$1" ;;
  esac
}

# assert_nonempty <label> <value>
assert_nonempty() {
  if [ -n "$2" ]; then
    baseline_ok "$1"
  else
    baseline_fail "$1" "value is empty"
  fi
}

# finish - print the summary and exit non-zero if anything failed.
finish() {
  printf '\n%s: %d checks, %d failed\n' "$(basename "$0")" "$baseline_checks" "$baseline_failures"
  [ "$baseline_failures" -eq 0 ]
}

valid_recap() {
  [[ "$1" =~ ^[a-zA-Z0-9_-]+[[:space:]]+:[[:space:]]+ok=[1-9][0-9]*[[:space:]]+changed=[0-9]+[[:space:]]+unreachable=0[[:space:]]+failed=0([[:space:]]|$) ]]
}

play_recap() {
  local out recap
  out="$("$@" 2>&1)" || {
    printf '%s\n' "$out" >&2
    return 1
  }
  recap="$(printf '%s\n' "$out" | grep -E '^[a-zA-Z0-9_-]+ +: ok=' | tail -n 1)"
  if ! valid_recap "$recap"; then
    printf 'Invalid Ansible recap:\n%s\n' "$out" >&2
    return 1
  fi
  printf '%s\n' "$recap"
}

baseline_apply() {
  play_recap make baseline EXTRA_VARS="$*"
}

firewall_apply() {
  play_recap ansible-playbook -i inventories/vagrant/hosts.yml \
    tests/playbooks/firewall.yml -e "@$1" \
    -e "ssh_public_key_path=$REPO_ROOT/.vagrant/test_mldsa44_ed25519.pub"
}

# Poll a fresh connection until the kernel reports a different boot ID.
# A transient SSH outage alone is insufficient evidence of a reboot.
guest_reboot() {
  baseline_boot_before="$(guest 'cat /proc/sys/kernel/random/boot_id')" || return 1
  [[ "$baseline_boot_before" =~ ^[0-9a-f-]{36}$ ]] || return 1
  guest_root 'systemctl reboot' >/dev/null 2>&1 || true
  for _ in $(seq 1 120); do
    baseline_boot_after="$(fresh_ssh -i "$BASELINE_VAGRANT_KEY" \
      -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$REPO_ROOT/.vagrant/known_hosts" \
      -o BatchMode=yes -o ConnectTimeout=3 -o LogLevel=ERROR -p "$BASELINE_VAGRANT_PORT" \
      "$BASELINE_VAGRANT_USER@$BASELINE_VAGRANT_HOST" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)" || true
    if [[ "$baseline_boot_after" =~ ^[0-9a-f-]{36}$ && "$baseline_boot_before" != "$baseline_boot_after" ]]; then
      return 0
    fi
    sleep 1
  done
  echo 'Guest did not return with a new boot ID.' >&2
  return 1
}

# first_rule <chain> - the first rule of a chain in the baseline table, or the
# chain's closing brace when the chain has no rules.
first_rule() {
  guest_root "nft -s list chain inet baseline_filter $1" | sed -n '/type filter hook/{n;p;q}'
}
