#!/usr/bin/env bash
#
# Assert the baseline_firewall_block_ipv6 switch.
#
# The role default blocks IPv6, so the test starts from the shipped default,
# turns blocking off to exercise the IPv6 paths, turns it back on to prove the
# drop, and turns it off again to prove the change is reversible without a
# reboot.

# shellcheck source=tests/integration/lib.sh
. "$(dirname "$0")/lib.sh"

table=baseline_filter
block_fixture=tests/fixtures/firewall-block-ipv6.yml
allow_fixture=tests/fixtures/firewall-allow-ipv6.yml
invalid_fixture=tests/fixtures/firewall-block-ipv6-invalid.yml
contradiction_fixture=tests/fixtures/firewall-block-ipv6-disabled-firewall.yml

probe_ns=baseline-probe
probe_host_if=baseline-probe0
probe_ns_if=baseline-probe1
probe_host_addr=2001:db8:1::1
probe_ns_addr=2001:db8:1::2

router_ns=baseline-router
router_host_if=baseline-rtr0
router_ns_if=baseline-rtr1
router_host_addr=2001:db8:2::1
router_ns_addr=2001:db8:2::2

forward_fragment=/etc/nftables.d/forward/90-baseline-probe.nft

# The kernel IPv6 configuration, captured before anything is applied.
sysctl_before="$(guest 'cat /proc/sys/net/ipv6/conf/all/disable_ipv6 /proc/sys/net/ipv6/conf/default/disable_ipv6 /proc/sys/net/ipv6/conf/all/forwarding')"
forwarding_before="$(guest 'cat /proc/sys/net/ipv6/conf/all/forwarding')"
cmdline_before="$(guest 'cat /proc/cmdline')"
sysctl_files_before="$(guest_root 'ls /etc/sysctl.d/')"

if [[ "$forwarding_before" != 0 && "$forwarding_before" != 1 ]]; then
  echo 'FAIL could not read IPv6 forwarding state' >&2
  exit 1
fi
backup_dir=''
backup_saved=no
verify_pid=''
cleanup() {
  local status=0 chain rule ns iface namespaces interfaces
  if [ -n "$verify_pid" ]; then
    wait "$verify_pid" || status=1
    verify_pid=''
  fi
  guest_root "rm -f $forward_fragment" || status=1
  # Removing a namespace can asynchronously remove its veth peer. A delete
  # racing with that removal is harmless only if the device is proven absent.
  for ns in "$probe_ns" "$router_ns"; do
    guest_root "ip netns del $ns" >/dev/null 2>&1 || true
  done
  for iface in "$probe_host_if" "$router_host_if"; do
    guest_root "ip link del dev $iface" >/dev/null 2>&1 || true
  done
  if namespaces="$(guest_root 'ip netns list')" && interfaces="$(guest_root 'ip -o link show')"; then
    for ns in "$probe_ns" "$router_ns"; do
      if grep -Eq "^$ns([[:space:]]|$)" <<< "$namespaces"; then
        printf 'FAIL test namespace remains: %s\n' "$ns" >&2
        status=1
      fi
    done
    for iface in "$probe_host_if" "$router_host_if"; do
      if grep -Eq "^[0-9]+: $iface(@[^:]*)?: " <<< "$interfaces"; then
        printf 'FAIL test interface remains: %s\n' "$iface" >&2
        status=1
      fi
    done
  else
    echo 'FAIL could not verify namespace and interface cleanup' >&2
    status=1
  fi
  guest_root "sysctl -q -w net.ipv6.conf.all.forwarding=$forwarding_before" || status=1
  if [ "$backup_saved" = yes ]; then
    guest_root "cp -p $backup_dir/firewall.nft /etc/nftables.d/10-server-baseline.nft" || status=1
  fi
  guest_root 'nft -f /etc/nftables.conf' || status=1
  if [ "$backup_saved" = yes ]; then
    guest_root "cmp -s $backup_dir/firewall.nft /etc/nftables.d/10-server-baseline.nft" || status=1
    for chain in input forward output; do
      rule="$(first_rule "$chain")"
      if [[ "$rule" != *'meta nfproto ipv6'*drop* ]]; then
        status=1
      fi
    done
  fi
  if [ "$(guest 'cat /proc/sys/net/ipv6/conf/all/forwarding')" != "$forwarding_before" ]; then
    status=1
  fi
  if [ "$status" -eq 0 ] && [ "$backup_saved" = yes ]; then
    if guest_root "rm -f $backup_dir/firewall.nft"; then
      backup_saved=no
      guest_root "rmdir $backup_dir" || status=1
    else
      status=1
    fi
  fi
  return "$status"
}
cleanup_on_exit() {
  local status=$?
  cleanup || { echo "FAIL IPv6 test cleanup failed; recovery copy: $backup_dir" >&2; status=1; }
  exit "$status"
}
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

require_apply() {
  if ! "$@" >/dev/null; then
    baseline_fail 'firewall policy convergence succeeds' "$*"
    exit 1
  fi
}

# assert_blocked <label> - the IPv6 drop is the first rule of all three chains.
assert_blocked() {
  for chain in input forward output; do
    rule="$(first_rule "$chain")"
    assert_contains "$1: the $chain chain drops IPv6 first" "$rule" "meta nfproto ipv6"
    assert_contains "$1: the $chain IPv6 rule drops" "$rule" "drop"
  done
}

# assert_not_blocked <label> - no chain carries an IPv6 drop rule.
assert_not_blocked() {
  local chain rules
  for chain in input forward output; do
    if rules="$(guest_root "nft -s list chain inet $table $chain")" && [ -n "$rules" ]; then
      assert_not_contains "$1: the $chain chain has no IPv6 drop rule" "$rules" "meta nfproto ipv6"
    else
      baseline_fail "$1: the $chain chain can be read"
    fi
  done
}

# probe_up - create the probe namespace and its veth pair.
probe_up() {
  require_guest_step guest_root "ip netns add $probe_ns"
  require_guest_step guest_root "ip link add $probe_host_if type veth peer name $probe_ns_if"
  require_guest_step guest_root "ip link set $probe_ns_if netns $probe_ns"
  require_guest_step guest_root "ip addr add $probe_host_addr/64 dev $probe_host_if"
  require_guest_step guest_root "ip link set $probe_host_if up"
  require_guest_step guest_root "ip netns exec $probe_ns ip addr add $probe_ns_addr/64 dev $probe_ns_if"
  require_guest_step guest_root "ip netns exec $probe_ns ip link set $probe_ns_if up"
  require_guest_step guest_root "ip netns exec $probe_ns ip link set lo up"
  # Duplicate address detection has to finish before the addresses are usable.
  sleep 2
}

# router_up - create the second namespace and route between the two.
router_up() {
  require_guest_step guest_root "ip netns add $router_ns"
  require_guest_step guest_root "ip link add $router_host_if type veth peer name $router_ns_if"
  require_guest_step guest_root "ip link set $router_ns_if netns $router_ns"
  require_guest_step guest_root "ip addr add $router_host_addr/64 dev $router_host_if"
  require_guest_step guest_root "ip link set $router_host_if up"
  require_guest_step guest_root "ip netns exec $router_ns ip addr add $router_ns_addr/64 dev $router_ns_if"
  require_guest_step guest_root "ip netns exec $router_ns ip link set $router_ns_if up"
  require_guest_step guest_root "ip netns exec $router_ns ip link set lo up"
  require_guest_step guest_root "ip netns exec $probe_ns ip -6 route add 2001:db8:2::/64 via $probe_host_addr"
  require_guest_step guest_root "ip netns exec $router_ns ip -6 route add 2001:db8:1::/64 via $router_host_addr"
  require_guest_step guest_root 'sysctl -q -w net.ipv6.conf.all.forwarding=1'
  # Duplicate address detection has to finish before the addresses are usable.
  sleep 2
}

# ping6 <prefix> <target> - 0 when the IPv6 ping succeeds. The first packet can
# be lost while neighbour discovery completes, so the ping is retried; a
# blocked path fails every attempt.
ping6() {
  local attempt output
  for attempt in 1 2 3; do
    # The marker comes from inside the namespace. Failure to enter it or
    # connect over SSH cannot be interpreted as a packet-level denial.
    if ! output="$(guest_root "$1 sh -c 'ping -6 -c 1 -W 2 $2 >/dev/null 2>&1; printf \"ping-exit:%s\\n\" \$?'")"; then
      printf 'probe transport or namespace failed\n'
      return 0
    fi
    case "$output" in
      ping-exit:0) printf '0\n'; return 0 ;;
      ping-exit:1) [ "$attempt" -eq 3 ] || sleep 1 ;;
      *) printf 'unexpected probe result: %s\n' "$output"; return 0 ;;
    esac
  done
  printf '1\n'
}

# --- the shipped default blocks IPv6 -------------------------------------
if [ -n "${BASELINE_TEST_RUN_DIR:-}" ] && [ -f "$BASELINE_TEST_RUN_DIR/idempotence-recap" ] &&
    valid_recap "$(cat "$BASELINE_TEST_RUN_DIR/idempotence-recap")"; then
  echo 'Reusing the successful default baseline application from idempotence.'
else
  require_apply baseline_apply
fi
assert_blocked "default"
assert_contains "the ICMPv6 rule is preserved" \
  "$(guest_root "nft -s list chain inet $table input")" "meta l4proto ipv6-icmp accept"
assert_contains "the IPv6 SSH allowlist is preserved" \
  "$(guest_root "nft -s list chain inet $table input")" "ip6 saddr ::/0 tcp dport 22 accept"
assert_contains "the IPv4 SSH allowlist is preserved" \
  "$(guest_root "nft -s list chain inet $table input")" "ip saddr 0.0.0.0/0 tcp dport 22 accept"
assert_contains "the input IPv6 rule has a counter" \
  "$(guest_root "nft list chain inet $table input")" "meta nfproto ipv6 counter packets"
assert_eq "IPv6 loopback is blocked" "1" "$(guest_root 'ping -6 -c 1 -W 2 ::1 >/dev/null 2>&1; echo $?')"
assert_eq "IPv4 loopback works" "0" "$(guest_root 'ping -4 -c 1 -W 2 127.0.0.1 >/dev/null 2>&1; echo $?')"

if [ "$baseline_failures" -ne 0 ]; then
  finish
  exit 1
fi
backup_dir="$(guest_root 'mktemp -d /tmp/baseline-firewall.XXXXXX')" || exit 1
if [[ "$backup_dir" != /tmp/baseline-firewall.* ]]; then
  echo 'FAIL could not create firewall recovery directory' >&2
  backup_dir=''
  exit 1
fi
guest_root "cp -p /etc/nftables.d/10-server-baseline.nft $backup_dir/firewall.nft" || exit 1
backup_saved=yes

# --- disabled: IPv6 works again ------------------------------------------
# The first alternate policy is exercised through the complete baseline.
require_apply baseline_apply "-e @$allow_fixture"
assert_not_blocked "disabled"
probe_up
assert_eq "input path: the namespace reaches the host over IPv6" "0" \
  "$(ping6 "ip netns exec $probe_ns" "$probe_host_addr")"
assert_eq "output path: the host reaches the namespace over IPv6" "0" \
  "$(ping6 "" "$probe_ns_addr")"

# Establish the forward path before enabling the block policy.
router_up
require_guest_step guest "printf '%s\n' 'ip6 saddr 2001:db8:1::/64 ip6 daddr 2001:db8:2::/64 accept' \
  | sudo -n tee $forward_fragment >/dev/null"
require_guest_step guest_root 'nft -f /etc/nftables.conf'
assert_eq "forward path: IPv6 works before blocking" "0" \
  "$(ping6 "ip netns exec $probe_ns" "$router_ns_addr")"

# --- enabled: packet-level filtering -------------------------------------
require_apply firewall_apply "$block_fixture"
assert_blocked "enabled"
assert_contains "the ICMPv6 rule is still rendered" \
  "$(guest_root "nft -s list chain inet $table input")" "meta l4proto ipv6-icmp accept"
assert_contains "the IPv6 SSH allowlist is still rendered" \
  "$(guest_root "nft -s list chain inet $table input")" "ip6 saddr ::/0 tcp dport 22 accept"

counter_before="$(guest_root "nft list chain inet $table input" | sed -n 's/.*meta nfproto ipv6 counter packets \([0-9]*\).*/\1/p')"
# The verification playbook is read-only and needs this same blocked policy.
# Wait for it before the next firewall transition, including interrupted runs.
if [ "${BASELINE_TEST_CONCURRENT:-yes}" = yes ]; then
  play_recap make verify EXTRA_VARS="-e @$block_fixture" >/dev/null &
  verify_pid=$!
fi

# All three probes see the same stable ruleset and have distinct packet paths.
# Collect their results before changing any firewall state.
probe_result() {
  local label="$1"
  shift
  printf '%s\t%s\n' "$label" "$(ping6 "$@")"
}
declare -A denials=()
while IFS=$'\t' read -r path result; do
  denials["$path"]="$result"
done < <(
  probe_result input "ip netns exec $probe_ns" "$probe_host_addr" & input_pid=$!
  probe_result output "" "$probe_ns_addr" & output_pid=$!
  probe_result forward "ip netns exec $probe_ns" "$router_ns_addr" & forward_pid=$!
  wait "$input_pid" "$output_pid" "$forward_pid"
)
assert_eq "input path: the namespace no longer reaches the host" "1" "${denials[input]:-missing}"
assert_eq "output path: the host no longer reaches the namespace" "1" "${denials[output]:-missing}"
counter_after="$(guest_root "nft list chain inet $table input" | sed -n 's/.*meta nfproto ipv6 counter packets \([0-9]*\).*/\1/p')"
if [ -n "$counter_before" ] && [ -n "$counter_after" ] && [ "$counter_after" -gt "$counter_before" ]; then
  baseline_ok "the input IPv6 drop counter increased"
else
  baseline_fail "the input IPv6 drop counter increased" \
    "before: ${counter_before:-none}" "after:  ${counter_after:-none}"
fi

assert_eq "forward path: the IPv6 drop precedes the forward fragment" "1" "${denials[forward]:-missing}"

# --- IPv4 regression while blocking is enabled ---------------------------
assert_eq "IPv4 loopback still works" "0" "$(guest_root 'ping -4 -c 1 -W 2 127.0.0.1 >/dev/null 2>&1; echo $?')"
ipv4_addrs="$(guest 'ip -4 addr show scope global | grep -c inet' || true)"
assert_eq "the guest still has an IPv4 address" "yes" \
  "$([ "${ipv4_addrs:-0}" -gt 0 ] && echo yes || echo no)"
assert_contains "the DHCP client rule is preserved" \
  "$(guest_root "nft -s list chain inet $table input")" "udp sport 67 udp dport 68 accept"
verify_status=0
if [ -n "$verify_pid" ]; then
  wait "$verify_pid" || verify_status=$?
  verify_pid=''
else
  play_recap make verify EXTRA_VARS="-e @$block_fixture" >/dev/null || verify_status=$?
fi
if [ "$verify_status" -eq 0 ]; then
  baseline_ok "make verify succeeds while IPv6 is blocked"
else
  baseline_fail "make verify succeeds while IPv6 is blocked"
fi

# --- reversibility, no reboot --------------------------------------------
require_apply firewall_apply "$allow_fixture"
assert_not_blocked "disabled again"
assert_contains "the forward fragment rule survives the toggle" \
  "$(guest_root "nft -s list chain inet $table forward")" "2001:db8:1::/64"
assert_eq "input path: IPv6 works again" "0" \
  "$(ping6 "ip netns exec $probe_ns" "$probe_host_addr")"
assert_eq "output path: IPv6 works again" "0" \
  "$(ping6 "" "$probe_ns_addr")"
assert_eq "forward path: IPv6 works again" "0" \
  "$(ping6 "ip netns exec $probe_ns" "$router_ns_addr")"

# The forward-path probe enabled IPv6 forwarding; put the guest back the way
# it was, so the 9.7 snapshot comparison below is meaningful.
require_guest_step guest_root "sysctl -q -w net.ipv6.conf.all.forwarding=$forwarding_before"

# --- 9.7 kernel and Vagrant preservation ---------------------------------
assert_eq "the kernel IPv6 sysctls are unchanged" "$sysctl_before" \
  "$(guest 'cat /proc/sys/net/ipv6/conf/all/disable_ipv6 /proc/sys/net/ipv6/conf/default/disable_ipv6 /proc/sys/net/ipv6/conf/all/forwarding')"
assert_eq "the kernel command line is unchanged" "$cmdline_before" "$(guest 'cat /proc/cmdline')"
assert_eq "no IPv6-disablement sysctl file was added" "$sysctl_files_before" \
  "$(guest_root 'ls /etc/sysctl.d/')"
assert_eq "the kernel IPv6 stack is enabled" "0" \
  "$(guest 'cat /proc/sys/net/ipv6/conf/all/disable_ipv6')"
assert_eq "the kernel IPv6 interface table is present" "0" \
  "$(guest 'test -f /proc/net/if_inet6; echo $?')"
assert_contains "the loopback IPv6 address is intact" \
  "$(guest 'ip -6 addr show dev lo')" "inet6 ::1/128"
assert_contains "the link-local IPv6 address is intact" \
  "$(guest 'ip -6 addr show')" "inet6 fe80::"
assert_not_contains "the kernel command line has no ipv6.disable" "$cmdline_before" "ipv6.disable"
assert_eq "no GRUB file disables IPv6" "" \
  "$(guest_root "grep -rls 'ipv6.disable' /etc/default/grub /etc/default/grub.d /boot/grub/grub.cfg 2>/dev/null")"
if grep -q 'ipv6.disable' Vagrantfile; then
  baseline_fail "the Vagrantfile does not disable IPv6"
else
  baseline_ok "the Vagrantfile does not disable IPv6"
fi

# --- configuration validation --------------------------------------------
if invalid_out="$(ansible-playbook -i inventories/vagrant/hosts.yml \
    playbooks/baseline.yml -e "@$invalid_fixture" 2>&1)"; then
  baseline_fail "a non-boolean baseline_firewall_block_ipv6 is rejected"
else
  assert_contains "the rejection names the variable" "$invalid_out" \
    "baseline_firewall_block_ipv6"
fi

if contradiction_out="$(ansible-playbook -i inventories/vagrant/hosts.yml \
    playbooks/baseline.yml -e "@$contradiction_fixture" 2>&1)"; then
  baseline_fail "blocking with the firewall disabled is rejected"
else
  assert_contains "the rejection explains the contradiction" "$contradiction_out" \
    "baseline_firewall_enabled"
fi

if cleanup; then
  baseline_ok 'the default firewall policy and IPv6 forwarding are restored'
  trap - EXIT INT TERM
else
  baseline_fail 'the default firewall policy and IPv6 forwarding are restored' "recovery copy: $backup_dir"
fi
finish
