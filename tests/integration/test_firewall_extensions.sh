#!/usr/bin/env bash
#
# Assert the nftables input and forward extension points.

# shellcheck source=tests/integration/lib.sh
. "$(dirname "$0")/lib.sh"

table=baseline_filter
input_dir=/etc/nftables.d/input
forward_dir=/etc/nftables.d/forward
input_fragment="$input_dir/90-baseline-probe.nft"
forward_fragment="$forward_dir/90-baseline-probe.nft"
input_marker=192.0.2.123
forward_marker=192.0.2.124

extension_ready=no
cleanup() {
  local status=0 cleanup_fd
  if [ "$extension_ready" = yes ]; then
    exec {cleanup_fd}> "$BASELINE_TEST_EXTENSION_SYNC/extension-convergence.lock" || return 1
    if ! flock -w 360 "$cleanup_fd"; then
      echo 'FAIL extension cleanup could not obtain exclusive convergence access' >&2
      exec {cleanup_fd}>&-
      return 1
    fi
  fi
  guest_root "rm -f $input_fragment $forward_fragment" || status=1
  guest_root 'nft -f /etc/nftables.conf' || status=1
  if [ -n "${cleanup_fd:-}" ]; then exec {cleanup_fd}>&-; fi
  return "$status"
}
cleanup_on_exit() {
  local status=$?
  cleanup || { echo 'FAIL firewall extension cleanup failed' >&2; status=1; }
  exit "$status"
}
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# line_of <text> <literal> - the first line number containing the literal.
line_of() {
  printf '%s\n' "$1" | grep -nF "$2" | head -n 1 | cut -d: -f1
}

for dir in "$input_dir" "$forward_dir"; do
  assert_eq "$dir exists" "0" "$(guest_root "test -d $dir; echo \$?")"
  assert_eq "$dir is root:root 0755" "root:root 755" \
    "$(guest_root "stat -c '%U:%G %a' $dir")"
done

# The includes must sit inside their chains, not at the top level.
rendered="$(guest_root "cat /etc/nftables.d/10-server-baseline.nft")"
input_chain="$(line_of "$rendered" 'chain input {')"
input_include="$(line_of "$rendered" "include \"$input_dir/*.nft\"")"
forward_chain="$(line_of "$rendered" 'chain forward {')"
forward_include="$(line_of "$rendered" "include \"$forward_dir/*.nft\"")"
output_chain="$(line_of "$rendered" 'chain output {')"

assert_eq "the input include is inside the input chain" "yes" \
  "$([ -n "$input_include" ] && [ "$input_include" -gt "$input_chain" ] \
     && [ "$input_include" -lt "$forward_chain" ] && echo yes || echo no)"
assert_eq "the forward include is inside the forward chain" "yes" \
  "$([ -n "$forward_include" ] && [ "$forward_include" -gt "$forward_chain" ] \
     && [ "$forward_include" -lt "$output_chain" ] && echo yes || echo no)"

# An empty drop-in directory is accepted.
assert_eq "empty extension directories validate" "0" \
  "$(guest_root 'nft -c -f /etc/nftables.conf >/dev/null 2>&1; echo $?')"

# A fragment contributes rules to the enclosing chain.
require_guest_step guest "printf '%s\n' 'ip saddr $input_marker tcp dport 9 accept' | sudo -n tee $input_fragment >/dev/null"
require_guest_step guest "printf '%s\n' 'ip saddr $forward_marker ip daddr 192.0.2.125 accept' | sudo -n tee $forward_fragment >/dev/null"

assert_eq "the fragments validate" "0" \
  "$(guest_root 'nft -c -f /etc/nftables.conf >/dev/null 2>&1; echo $?')"

require_guest_step guest_root 'nft -f /etc/nftables.conf'
assert_contains "the input fragment rule is active in the input chain" \
  "$(guest_root "nft -s list chain inet $table input")" "$input_marker"
assert_contains "the forward fragment rule is active in the forward chain" \
  "$(guest_root "nft -s list chain inet $table forward")" "$forward_marker"
assert_not_contains "the input fragment rule is not in the forward chain" \
  "$(guest_root "nft -s list chain inet $table forward")" "$input_marker"

# A re-apply of the baseline preserves the externally managed fragments.
shared_recap=''
if [ -n "${BASELINE_TEST_EXTENSION_SYNC:-}" ]; then
  # Publish readiness only after both actual chains contain the test rules.
  if [ "$baseline_failures" -ne 0 ]; then
    finish
    exit 1
  fi
  extension_ready=yes
  touch "$BASELINE_TEST_EXTENSION_SYNC/extension-ready" || exit 1
  deadline=$((SECONDS + 300))
  until [ -f "$BASELINE_TEST_EXTENSION_SYNC/extension-converged" ]; do
    if [ -f "$BASELINE_TEST_EXTENSION_SYNC/extension-abort" ] || [ "$SECONDS" -ge "$deadline" ]; then
      baseline_fail 'shared baseline convergence completed'
      exit 1
    fi
    sleep 0.1
  done
  for recap_file in diagnostics-recap idempotence-recap; do
    if [ -f "$BASELINE_TEST_EXTENSION_SYNC/$recap_file" ]; then
      candidate="$(cat "$BASELINE_TEST_EXTENSION_SYNC/$recap_file")"
      if valid_recap "$candidate"; then
        shared_recap="$candidate"
        break
      fi
    fi
  done
fi
if valid_recap "$shared_recap"; then
  echo 'Verifying the full baseline applications performed with both extension fragments installed.'
else
  baseline_apply "" >/dev/null || { baseline_fail "the baseline re-apply succeeds"; finish; exit 1; }
fi
assert_eq "the fragment file survives a re-apply" "0" \
  "$(guest_root "test -f $input_fragment; echo \$?")"
assert_contains "the input fragment rule survives a re-apply" \
  "$(guest_root "nft -s list chain inet $table input")" "$input_marker"
assert_eq "the forward fragment file survives a re-apply" "0" \
  "$(guest_root "test -f $forward_fragment; echo \$?")"
assert_contains "the forward fragment rule survives a re-apply" \
  "$(guest_root "nft -s list chain inet $table forward")" "$forward_marker"

# A restart of the nftables service keeps the rule active.
require_guest_step guest_root 'systemctl restart nftables'
assert_contains "the input fragment rule survives a service restart" \
  "$(guest_root "nft -s list chain inet $table input")" "$input_marker"

# A reboot loads it again.
ready=0
guest_reboot && ready=1
assert_eq "the guest is reachable after the reboot" "1" "$ready"
assert_contains "the input fragment rule survives a reboot" \
  "$(guest_root "nft -s list chain inet $table input")" "$input_marker"
assert_contains "the forward fragment rule survives a reboot" \
  "$(guest_root "nft -s list chain inet $table forward")" "$forward_marker"

# Removing the fragments must succeed before reboot evidence is reusable.
if cleanup; then
  trap - EXIT INT TERM
  if input_after="$(guest_root "nft -s list chain inet $table input")" &&
      forward_after="$(guest_root "nft -s list chain inet $table forward")"; then
    assert_nonempty 'the input chain is readable after cleanup' "$input_after"
    assert_nonempty 'the forward chain is readable after cleanup' "$forward_after"
    assert_not_contains "the input fragment rule is removed" "$input_after" "$input_marker"
    assert_not_contains "the forward fragment rule is removed" "$forward_after" "$forward_marker"
  else
    baseline_fail 'both chains can be read after fragment removal'
  fi
else
  baseline_fail 'the fragments are removed and the firewall reloads'
fi

if [ "$baseline_failures" -eq 0 ] && [ -n "${BASELINE_TEST_RUN_DIR:-}" ]; then
  printf '%s\n' "$baseline_boot_before" "$baseline_boot_after" > "$BASELINE_TEST_RUN_DIR/reboot-ids"
fi
finish
