#!/usr/bin/env bash
#
# Assert the integrated verification, maintenance and audit playbooks.

# shellcheck source=tests/integration/lib.sh
. "$(dirname "$0")/lib.sh"

report_dir=/var/log/server-baseline

if play_recap make verify >/dev/null; then
  baseline_ok "make verify succeeds"
else
  baseline_fail "make verify succeeds"
fi

if play_recap make maintenance >/dev/null; then
  baseline_ok "make maintenance succeeds"
else
  baseline_fail "make maintenance succeeds"
fi

if play_recap make security-audit >/dev/null; then
  baseline_ok "make security-audit succeeds"
else
  baseline_fail "make security-audit succeeds"
fi

for report in maintenance-report security-audit; do
  path="$report_dir/$report.txt"
  assert_eq "$report.txt exists" "0" "$(guest_root "test -f $path; echo \$?")"
  assert_eq "$report.txt is 0640" "640" "$(guest_root "stat -c '%a' $path")"
  assert_nonempty "$report.txt is not empty" "$(guest_root "cat $path")"
done

maintenance="$(guest_root "cat $report_dir/maintenance-report.txt")"
assert_contains "the maintenance report lists pending upgrades" "$maintenance" "## Pending upgrades"
assert_contains "the maintenance report lists critical updates" "$maintenance" "## Critical updates"
assert_contains "the maintenance report lists security support" "$maintenance" "## Security support"
assert_contains "the maintenance report lists pending restarts" "$maintenance" "## Pending service restarts"
assert_contains "the maintenance report states the reboot requirement" "$maintenance" "## Reboot required"

audit="$(guest_root "cat $report_dir/security-audit.txt")"
assert_contains "the audit lists the SSH configuration" "$audit" "## SSH configuration"
assert_contains "the audit lists the firewall ruleset" "$audit" "## Firewall ruleset"
assert_contains "the audit lists enabled units" "$audit" "## Enabled unit files"
assert_contains "the audit lists listening sockets" "$audit" "## Listening sockets"
assert_contains "the audit lists security support" "$audit" "## Security support"
assert_contains "the audit lists the running kernel" "$audit" "## Running kernel"
assert_contains "the audit shows the hardened SSH configuration" "$audit" "PermitRootLogin no"
assert_contains "the audit shows the firewall table" "$audit" "table inet baseline_filter"
assert_contains "the audit lists OpenSSH and OpenSSL versions" "$audit" "## OpenSSH and OpenSSL versions"
assert_contains "the audit lists SSH key exchange algorithms" "$audit" "## SSH key exchange algorithms"
assert_contains "the audit lists available SSH key types" "$audit" "## Available SSH key types"
assert_contains "the audit lists SSH host-key algorithms" "$audit" "## SSH host-key algorithms"
assert_contains "the audit lists administrator authentication algorithms" "$audit" "## SSH administrator authentication algorithms"
assert_contains "the audit lists installed host-key types" "$audit" "## Installed SSH host-key types"
assert_contains "the audit lists OpenSSL ML-KEM support" "$audit" "## OpenSSL ML-KEM support"
assert_contains "the audit lists classical-only configuration" "$audit" "## Classical-only cryptographic configuration"
assert_contains "the audit reports PQ key exchange PASS" "$audit" "Key exchange (mlkem768x25519-sha256): PASS"
assert_contains "the audit reports PQ host authentication PASS" "$audit" "Host authentication (ssh-mldsa44-ed25519): PASS"
assert_contains "the audit reports PQ administrator authentication PASS" "$audit" "Administrator authentication (ssh-mldsa44-ed25519): PASS"
assert_contains "the audit reports PQ host key type PASS" "$audit" "Host key type (ssh-mldsa44-ed25519): PASS"
assert_not_contains "the audit does not expose private keys" "$audit" "PRIVATE KEY"

finish
