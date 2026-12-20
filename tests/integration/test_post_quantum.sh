#!/usr/bin/env bash
#
# Assert post-quantum SSH key exchange, host authentication and administrator
# authentication, and that classical-only alternatives are rejected.

# shellcheck source=tests/integration/lib.sh
. "$(dirname "$0")/lib.sh"

admin="$(user_config admin_username)"
private_key="$BASELINE_VAGRANT_KEY"
ssh_opts=(
  -o StrictHostKeyChecking=accept-new
  -o UserKnownHostsFile="$REPO_ROOT/.vagrant/known_hosts"
  -o BatchMode=yes
  -o ConnectTimeout=10
  -p "$BASELINE_VAGRANT_PORT"
)

kex_line="$(guest_root "sshd -T | tr '[:upper:]' '[:lower:]' | grep '^kexalgorithms '")"
assert_eq "the effective key exchange is hybrid ML-KEM-768 + X25519" \
  "kexalgorithms mlkem768x25519-sha256" "$kex_line"
hostkey_line="$(guest_root "sshd -T | tr '[:upper:]' '[:lower:]' | grep '^hostkeyalgorithms '")"
assert_eq "the effective host key algorithm is hybrid ML-DSA-44 + Ed25519" \
  "hostkeyalgorithms ssh-mldsa44-ed25519" "$hostkey_line"
pubkey_line="$(guest_root "sshd -T | tr '[:upper:]' '[:lower:]' | grep '^pubkeyacceptedalgorithms '")"
assert_eq "the effective administrator authentication is hybrid ML-DSA-44 + Ed25519" \
  "pubkeyacceptedalgorithms ssh-mldsa44-ed25519" "$pubkey_line"

assert_contains "the installed OpenSSH advertises mlkem768x25519-sha256" \
  "$(guest 'ssh -Q kex')" "mlkem768x25519-sha256"
assert_contains "the installed OpenSSH advertises ssh-mldsa44-ed25519" \
  "$(guest 'ssh -Q key')" "ssh-mldsa44-ed25519"

openssh_version="$(guest 'ssh -V 2>&1')"
if printf '%s\n' "$openssh_version" |
    grep -Eq 'OpenSSH_(10\.(6|[7-9]|[1-9][0-9])|1[1-9]\.|[2-9][0-9]\.)'; then
  baseline_ok "OpenSSH is 10.6 or newer ($openssh_version)"
else
  baseline_fail "OpenSSH is 10.6 or newer" "actual: $openssh_version"
fi

assert_contains "OpenSSL provides native ML-KEM-768" \
  "$(guest 'openssl list -kem-algorithms')" "ML-KEM-768"

host_key_type="$(guest_root 'cut -d" " -f1 /etc/ssh/ssh_host_mldsa44_ed25519_key.pub')"
assert_eq "the host key is a hybrid ML-DSA-44 + Ed25519 key" \
  "ssh-mldsa44-ed25519" "$host_key_type"
assert_contains "the host key fingerprint reports the hybrid type" \
  "$(guest_root 'ssh-keygen -lf /etc/ssh/ssh_host_mldsa44_ed25519_key.pub')" \
  "MLDSA44-ED25519"

for f in ssh_host_rsa_key ssh_host_ecdsa_key ssh_host_ed25519_key; do
  assert_eq "the classical host key $f is absent" "1" \
    "$(guest_root "test -e /etc/ssh/$f; echo \$?")"
done

# A fresh connection must negotiate the hybrid algorithms and authenticate
# with the hybrid administrator key.
verbose="$(fresh_ssh -vv -i "$private_key" \
  -o IdentitiesOnly=yes \
  -o PreferredAuthentications=publickey \
  "${ssh_opts[@]}" \
  "$admin@$BASELINE_VAGRANT_HOST" 'echo pq-auth-ok' 2>&1)"
assert_contains "the hybrid administrator login succeeds" "$verbose" "pq-auth-ok"
assert_contains "the connection negotiates mlkem768x25519-sha256" \
  "$verbose" "kex: algorithm: mlkem768x25519-sha256"
assert_contains "the connection negotiates ssh-mldsa44-ed25519 for the host key" \
  "$verbose" "kex: host key algorithm: ssh-mldsa44-ed25519"
assert_contains "the administrator key is offered as ssh-mldsa44-ed25519" \
  "$verbose" "Offering public key:"
assert_contains "the administrator key type is ssh-mldsa44-ed25519" \
  "$verbose" "ssh-mldsa44-ed25519"
assert_contains "the server accepts the hybrid administrator key" \
  "$verbose" "Server accepts key:"
assert_contains "the session is authenticated with publickey" \
  "$verbose" "Authenticated to"

# Classical-only key exchange must be rejected.
classical_kex="$(fresh_ssh -o KexAlgorithms=curve25519-sha256 \
  "${ssh_opts[@]}" \
  "$admin@$BASELINE_VAGRANT_HOST" true 2>&1)"
assert_contains "classical-only key exchange is rejected" \
  "$classical_kex" "no matching key exchange method found"

# Classical-only host authentication must be rejected.
classical_host="$(fresh_ssh -o HostKeyAlgorithms=ssh-ed25519 \
  "${ssh_opts[@]}" \
  "$admin@$BASELINE_VAGRANT_HOST" true 2>&1)"
assert_contains "classical-only host authentication is rejected" \
  "$classical_host" "no matching host key type found"

# A classical administrator key must be rejected.
tmp_dir="$(mktemp -d)"
ssh-keygen -t ed25519 -f "$tmp_dir/id_ed25519" -N '' -q
classical_auth="$(fresh_ssh -i "$tmp_dir/id_ed25519" \
  -o IdentitiesOnly=yes \
  -o PreferredAuthentications=publickey \
  "${ssh_opts[@]}" \
  "$admin@$BASELINE_VAGRANT_HOST" true 2>&1)"
rm -rf "$tmp_dir"
assert_contains "classical-only administrator authentication is rejected" \
  "$classical_auth" "Permission denied"

finish
