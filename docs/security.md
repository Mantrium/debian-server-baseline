# Security

## What the baseline enforces

| Area | Setting |
|---|---|
| SSH root login | Disabled |
| SSH password authentication | Disabled |
| SSH keyboard-interactive authentication | Disabled |
| SSH empty passwords | Refused |
| SSH X11 forwarding | Disabled |
| SSH `MaxAuthTries` | 3 |
| SSH `LoginGraceTime` | 30 |
| SSH key exchange | `mlkem768x25519-sha256` only (ML-KEM-768 + X25519) |
| SSH host authentication | `ssh-mldsa44-ed25519` only (ML-DSA-44 + Ed25519) |
| SSH administrator authentication | `ssh-mldsa44-ed25519` only (ML-DSA-44 + Ed25519) |
| SSH host key | `/etc/ssh/ssh_host_mldsa44_ed25519_key` only |
| Firewall input policy | `drop` |
| Firewall forward policy | `drop` |
| Firewall output policy | `accept` |
| IPv6 firewall policy | Blocked unless `baseline_firewall_block_ipv6` is false |
| Unattended upgrades | Disabled; `apt_upgrade` applies them at the start of each run (see [`docs/maintenance.md`](maintenance.md)) |
| Journal | Persistent, bounded |

## SSH

`ssh` writes one drop-in, `/etc/ssh/sshd_config.d/00-server-baseline.conf`. The
`00-` prefix is load-bearing: Debian's `sshd_config` includes
`sshd_config.d/*.conf` first and sshd uses the first value it sees, so this file
wins over any other drop-in, including the cloud image's `50-cloud-init.conf`.

The template is validated with `sshd -t -f` before it is written, and the
baseline validates the whole configuration with `sshd -t` before reloading. A
broken configuration can therefore never be activated.

`PermitRootLogin no` disables root login over SSH entirely. Administrative work
is done through the account named by `admin_username`, which is in the `sudo`
group.

### Post-quantum algorithms

The `ssh` role installs OpenSSH 10.6 or newer from `trixie-backports` and
writes `/etc/ssh/sshd_config.d/00-server-baseline.conf` with:

```text
KexAlgorithms mlkem768x25519-sha256
HostKeyAlgorithms ssh-mldsa44-ed25519
PubkeyAcceptedAlgorithms ssh-mldsa44-ed25519
HostKey /etc/ssh/ssh_host_mldsa44_ed25519_key
```

There is no classical-only fallback. The role generates the hybrid host key
during provisioning and removes the classical RSA, ECDSA and Ed25519 host keys.
`apt_sources` pins only the four OpenSSH packages to `trixie-backports`; every
other package stays on the stable suite. See
[`docs/post-quantum.md`](post-quantum.md) for the full reference, key
generation and limitations.

### Keys

The operator's public key is read from `ssh_public_key_path` on the controller
and must be a hybrid `ssh-mldsa44-ed25519` key; `preflight` rejects any other
key type before the SSH configuration is applied. The key is appended to
`authorized_keys` with `ansible.builtin.lineinfile`, so keys already present on
the server are preserved. The private key never leaves the controller.

To rotate a key, generate a new hybrid key, point `ssh_public_key_path` at its
public half and re-run `baseline.yml`. The old key stays in `authorized_keys`;
remove it by hand if it should no longer be accepted.

### Changing the SSH port

`baseline_ssh_port` (role `ssh`) and `BASELINE_SSH_PORT` (Vagrant) must be
changed together; the Makefile does not derive one from the other. The new port
must be reachable through the firewall — `nftables` opens
`baseline_firewall_ssh_port`, which defaults to `baseline_ssh_port`.

## Firewall

`nftables` writes one table, `inet baseline_filter`, in
`/etc/nftables.d/10-server-baseline.nft`, and reduces `/etc/nftables.conf` to an
include of that directory. Nothing ever flushes the whole ruleset, so tables
created by other tools or providers survive.

The table is destroyed and recreated on every run, which makes the file
idempotent without touching anything else. A unit drop-in replaces Debian's
`ExecStop`, which runs `nft flush ruleset`, with a statement that removes only
the baseline table. When the rendered table changes, the role loads it
immediately with `nft -f`, so a changed policy takes effect without a reboot and
without restarting the unit; the file is loaded as a single transaction, so the
table is never briefly absent.

The input chain drops by default, drops packets in the `invalid` conntrack
state, and accepts:

- loopback traffic;
- established and related connections;
- ICMP and ICMPv6;
- the DHCP client exchange;
- the configured SSH port, from the CIDRs in
  `baseline_firewall_ssh_ipv4_cidrs` and `baseline_firewall_ssh_ipv6_cidrs`.

With IPv6 blocked (the default), the ICMPv6 and IPv6 SSH rules are still
rendered but unreachable: the IPv6 drop rule precedes them. See the IPv6 policy
below.

The input and forward chains end with an include of an extension directory:

|Chain|Include|Placement|
|---|---|---|
|input|`/etc/nftables.d/input/*.nft`|Last statement of the chain, after the baseline's own accept rules, so a fragment can never bypass the default-drop policy.|
|forward|`/etc/nftables.d/forward/*.nft`|Last statement of the chain, after its conntrack rules.|

The forward chain drops invalid and accepts established/related connections
before the include, so a fragment only has to accept the initiating direction of
the traffic it forwards. A fragment contains rule statements only; a table or
chain declaration in it is a syntax error, because the fragment is parsed as
part of the enclosing chain body. The role creates both directories as
`root:root 0755` and never removes files from them, so externally managed
fragments survive a re-apply. See
[`docs/firewall-extensions.md`](firewall-extensions.md).

### IPv6 policy

`baseline_firewall_block_ipv6` (default `true`) makes the host firewall drop
IPv6 at the input, forward and output hooks. The drop rule is the first rule of
each of the three chains — ahead of loopback, conntrack, invalid-state,
ICMP/ICMPv6, DHCP, the SSH allowlist, the port allowances and the input include
— and it carries a `counter`, so drops are observable with
`nft list chain inet baseline_filter input`. No `log` statement is added, so
blocked IPv6 cannot fill the journal. IPv6 is blocked by default; set the
variable to `false` to keep the dual-stack firewall behaviour.

IPv6 loopback is blocked too, so host applications must use `127.0.0.1` rather
than `::1` while blocking is enabled.

To open more ports, set `baseline_firewall_tcp_ports` or
`baseline_firewall_udp_ports`. To restrict SSH to a management network, narrow
`baseline_firewall_ssh_ipv4_cidrs`.

To disable the firewall entirely, set `baseline_firewall_enabled: false`; the
role then only warns and leaves the target's ruleset alone. Because
`baseline_firewall_block_ipv6` defaults to `true`, that also requires setting
`baseline_firewall_block_ipv6: false`: blocking cannot be enforced when the
firewall is not configured, so preflight rejects the combination.

## Auditing

`make security-audit` writes `/var/log/server-baseline/security-audit.txt`:

| Section | Contents |
|---|---|
| OpenSSH and OpenSSL versions | `ssh -V`, the OpenSSH package versions and `openssl version` |
| SSH key exchange algorithms | Available `ssh -Q kex` and effective `sshd -T` |
| SSH host-key algorithms | Effective `HostKeyAlgorithms` |
| SSH administrator authentication algorithms | Effective `PubkeyAcceptedAlgorithms` |
| Installed SSH host-key types | Host key files and public fingerprints |
| OpenSSL ML-KEM support | `openssl list -kem-algorithms` |
| OpenSSL ML-DSA support | ML-DSA entries from `openssl list -signature-algorithms` |
| Classical-only cryptographic configuration | Any classical-only SSH algorithm still configured |
| Post-quantum SSH status | PASS/FAIL for key exchange, host authentication, administrator authentication and host key type |
| SSH configuration | The effective `sshd -T` output |
| Firewall ruleset | The complete `nft list ruleset` output |
| Enabled unit files | Every enabled systemd unit |
| Listening sockets | `ss -tulpn` |
| Security support | `debian-security-support --check` |
| Running kernel | `uname -r` |

The report never contains private key material.

`baseline.yml` also writes `service-audit.txt`, which lists running and failed
units and listening sockets, and `kernel-status.txt`, which lists the running
and installed kernels, pending kernel upgrades and pending service restarts.

## What the baseline does not do

- It does not apply upgrades unattended. `apt_upgrade` applies them at the start
  of each `baseline.yml` run, which is a deliberate, observable moment.
