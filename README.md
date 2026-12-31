# Debian Server Baseline — Quantum-Secure SSH

A generic, secure server baseline for Debian 13 (Trixie), automated with Ansible, enforcing quantum-secure hybrid SSH for key exchange, server authentication, and administrator authentication.

Combines NIST-standardized ML-KEM-768 with X25519 and ML-DSA-44 with Ed25519. Classical-only SSH negotiation is disabled.

Operator-specific values, including the hostname, user, timezone, and SSH key path, are defined in a Git-ignored config/user.yml file that each operator creates from the tracked example.

## What it does

|Area|Behaviour|
|---|---|
|Identity|Hostname, timezone, locale and `/etc/hosts` entry.|
|Updates|The package index is refreshed and pending upgrades are applied before anything else is configured.|
|APT|Debian 13 `deb822` sources, periodic update policy, review packages.|
|Packages|A curated base, security, maintenance, network and monitoring set.|
|Access|Administrative account in `sudo` with the operator's public key installed.|
|SSH|Post-quantum hybrid SSH: ML-KEM-768 + X25519 key exchange, ML-DSA-44 + Ed25519 host and administrator authentication, no classical fallback.|
|Firewall|nftables default-deny inbound, preserving unrelated tables.|
|Firewall extensions|Input and forward drop-in directories for layers on top.|
|IPv6 firewall|Blocked by default; set `baseline_firewall_block_ipv6: false` to permit it.|
|Logging|Persistent journald storage and log rotation.|
|Diagnostics|Read-only service, kernel and storage reports under `/var/log/server-baseline/`.|
|Verification|An assertion role that fails the run when the baseline is not in place.|

## Requirements

On the controller:

- `ansible-core` >= 2.16, `ansible-lint`, `yamllint` (see `requirements-dev.txt`)
- OpenSSH 10.6 or newer on the controller, for hybrid ML-DSA key generation and
  for the post-quantum SSH tests
- `vagrant` with `vagrant-libvirt`, QEMU/KVM and libvirt for the test VM
- a hybrid ML-DSA-44 + Ed25519 SSH key pair; the public key is installed on the
  target (see [`docs/post-quantum.md`](docs/post-quantum.md))

On the target: Debian 13 (Trixie).

## Quick start (local test VM)

```bash
# 1. Install the toolchain and the required collection
make tools
make collections

# 2. Generate the hybrid administrator key and create your configuration
ssh-keygen -t mldsa44-ed25519 -f ~/.ssh/id_mldsa44_ed25519 -C "YOUR ALIAS/EMAIL"
cp -n config/user.example.yml config/user.yml
$EDITOR config/user.yml

# 3. Check the host, then build and provision the test VM
make check-host
make vagrant-up

# 4. Run the integration tests
make vagrant-test

# Note: Vagrant does not natively support the hybrid ML-DSA-44/Ed25519 SSH key type.
# Use make vagrant-ssh to connect to the VM instead.
make vagrant-ssh
```

`make vagrant-ssh` connects as the administrative user with the temporary
hybrid test key in `.vagrant/test_mldsa44_ed25519`. `vagrant ssh` is not used
because the strict post-quantum policy rejects the initial Vagrant key.

## Production

Production is a direct `ansible-playbook` run against a Debian 13 server. The
full walkthrough is [`docs/production.md`](docs/production.md). First, prepare
the controller:

```bash
# On the controller, once
make tools
make collections
ssh-keygen -t mldsa44-ed25519 -f ~/.ssh/id_mldsa44_ed25519 -C "YOUR ALIAS/EMAIL"
cp -n config/user.example.yml config/user.yml
$EDITOR config/user.yml
```

If your VPS only accepts a root SSH password, follow
[Root password only](docs/production.md#root-password-only). With a working
privileged SSH login, use the production inventory:

```bash
# Point the production inventory at the server
cp -n inventories/production/hosts.example.yml inventories/production/hosts.yml
cp -n inventories/production/group_vars/all.example.yml inventories/production/group_vars/all.yml
$EDITOR inventories/production/hosts.yml

# Bootstrap and apply
ansible-playbook -i inventories/production/hosts.yml playbooks/bootstrap.yml
ansible-playbook -i inventories/production/hosts.yml playbooks/baseline.yml
```

The first run installs your key for `admin_username` and then disables password
authentication and root login. Follow the walkthrough to pin the new host key
and confirm a fresh administrator login before closing the current session.
Then verify:

```bash
ansible-playbook -i inventories/production/hosts.yml playbooks/verify.yml
```

## Deploy times

Measured on a fresh Debian Trixie Vagrant VM and a fresh production server.

|Target|First baseline|
|---|---|
|Local Vagrant VM|237.21s|
|Cloud production server|316s|

The local fresh install took 300.52s with ControlPersist disabled and 305.26s with SSH multiplexing only. Removing the duplicate APT index refresh cut it to 237.21s.

## Integration test times

Measured on the same already-provisioned Debian Trixie Vagrant/libvirt VM
with 2 vCPU and 4 GiB RAM on 2026-12-20. These are test times, separate
from the first deployment figures above.

| Test | Before | After |
|---|---:|---:|
| Full integration suite | 451.876 s | 186.903 s |
| IPv6 policy switching | 226 s | 74 s |
| Idempotence | 83 s | 26 s |
| Firewall extensions and reboot | 61 s | 34 s |
| Diagnostics | 44 s | 27 s |
| Verification and reports | 25 s | 21 s |
| Fast smoke suite | — | 4.534 s |

The original full run executed 323 checks, with one security-audit command
failure. The optimized run completed all 14 scripts and 327 checks with zero
failures, reducing elapsed time by 58.6%. It uses four full baseline
applications instead of eight, one actual reboot for both persistence tests,
scoped SSH connections and concurrent IPv6 denial probes. The focused IPv6
test also passed 54 checks independently in 103.635 s, including restoration
of the original firewall policy. All deployment roles and production settings
are unchanged. See [`docs/vagrant.md`](docs/vagrant.md#integration-testing)
for the test workflow.

The concurrency follow-up completed the full suite in **150.646 s**
(2 min 30.646 s) with all 14 scripts and 330 checks passing, a further 19.4%
reduction. The firewall-extension test now shares the two full applications
used for diagnostics and idempotence, leaving three full applications across
the suite. The forward and input fragment rules are checked after the
shared reapply and reboot. The blocked IPv6 verification overlaps the three
denial probes. The maintenance report refreshes APT first, then the read-only
verification and security-audit playbooks run concurrently.

| Follow-up measurement | Previous | Concurrent |
|---|---:|---:|
| Full suite | 186.903 s | 150.646 s |
| Focused verification and reports (serial opt-out versus concurrent) | 21.924 s | 13.555 s |

The standalone and composed tests use already-provisioned Vagrant guests.
Full applies, policy transitions and reboots remain ordered; only stable-state
checks and coordinated fixture work overlap. Set `BASELINE_TEST_CONCURRENT=no`
for the earlier scheduling strategy.

## Common commands

|Command|Purpose|
|---|---|
|`make help`|List every target.|
|`make vagrant-up`|Create and provision the Vagrant VM.|
|`make vagrant-provision`|Re-run the baseline against the VM.|
|`make vagrant-ssh`|Open an SSH session to the VM.|
|`make vagrant-test`|Run the complete integration test suite.|
|`make vagrant-test TEST=test_firewall_ipv6.sh`|Run one integration test independently.|
|`make vagrant-test-fast`|Run the eight baseline smoke-test scripts.|
|`make test-runner`|Run test-runner regression checks without a VM.|
|`make baseline`|Run `playbooks/baseline.yml`; `EXTRA_VARS=...` passes extra variables, for example `EXTRA_VARS='-e @tests/fixtures/firewall-block-ipv6.yml'`.|
|`make verify`|Run `playbooks/verify.yml`; `EXTRA_VARS=...` passes extra variables.|
|`make maintenance`|Generate the maintenance report.|
|`make security-audit`|Generate the security audit report.|
|`make lint`|`ansible-lint` and `yamllint`.|
|`make syntax-check`|`--syntax-check` on every playbook.|
|`make vagrant-destroy`|Destroy the VM.|

## Documentation

|Document|Contents|
|---|---|
|[`docs/architecture.md`](docs/architecture.md)|Component responsibilities and role separation.|
|[`docs/installation.md`](docs/installation.md)|Prerequisites, bootstrap and first run.|
|[`docs/production.md`](docs/production.md)|Deploying to a real server: VPS setup, inventory, first run, ongoing operation.|
|[`docs/vagrant.md`](docs/vagrant.md)|The test environment, box provenance and environment variables.|
|[`docs/configuration.md`](docs/configuration.md)|The user configuration file and preflight validation.|
|[`docs/security.md`](docs/security.md)|SSH, firewall and audit posture.|
|[`docs/post-quantum.md`](docs/post-quantum.md)|Post-quantum SSH algorithms, key generation, verification and limitations.|
|[`docs/firewall-extensions.md`](docs/firewall-extensions.md)|Firewall extension points and the IPv6 blocking policy.|
|[`docs/maintenance.md`](docs/maintenance.md)|Update workflow, kernel updates and reboots.|
|[`docs/recovery.md`](docs/recovery.md)|Recovering access to a locked-out host.|
|[`docs/troubleshooting.md`](docs/troubleshooting.md)|Common failures and their resolutions.|

## Licence

MIT. See `LICENSE`.
