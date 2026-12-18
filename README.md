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
full walkthrough is [`docs/production.md`](docs/production.md); in short:

```bash
# On the controller, once
make tools
make collections
ssh-keygen -t mldsa44-ed25519 -f ~/.ssh/id_mldsa44_ed25519 -C "YOUR ALIAS/EMAIL"
cp -n config/user.example.yml config/user.yml
$EDITOR config/user.yml

# Point the production inventory at the server
cp -n inventories/production/hosts.example.yml inventories/production/hosts.yml
cp -n inventories/production/group_vars/all.example.yml inventories/production/group_vars/all.yml
$EDITOR inventories/production/hosts.yml

# Bootstrap, apply, verify
ansible-playbook -i inventories/production/hosts.yml playbooks/bootstrap.yml
ansible-playbook -i inventories/production/hosts.yml playbooks/baseline.yml
ansible-playbook -i inventories/production/hosts.yml playbooks/verify.yml
```

The first run installs your key for `admin_username` and then disables password
authentication and root login, so confirm a new SSH session works before you
close the current one. [`docs/production.md`](docs/production.md) covers the
account Ansible connects as, the provider firewall, multiple servers and
ongoing operation.

## Deploy times

Measured on a fresh Debian Trixie Vagrant VM and a fresh production server.

|Target|First baseline|
|---|---|
|Local Vagrant VM|237.21s|
|Cloud production server|316s|

The local fresh install took 300.52s with ControlPersist disabled and 305.26s with SSH multiplexing only. Removing the duplicate APT index refresh cut it to 237.21s.

## Common commands

|Command|Purpose|
|---|---|
|`make help`|List every target.|
|`make vagrant-up`|Create and provision the Vagrant VM.|
|`make vagrant-provision`|Re-run the baseline against the VM.|
|`make vagrant-ssh`|Open an SSH session to the VM.|
|`make vagrant-test`|Run the integration test suite.|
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
