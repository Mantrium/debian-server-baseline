# Vagrant environment

## Host prerequisites

The development host is assumed to be Arch Linux (the maintainers use Omarchy).
Install the packages and add your user to the `libvirt` group:

```bash
sudo pacman -S --needed vagrant libvirt qemu-base qemu-system-x86 qemu-img make git
sudo usermod -aG libvirt "$USER"
# log out and back in so the group membership takes effect
```

Then install the Vagrant provider plugin and the Ansible toolchain:

```bash
vagrant plugin install vagrant-libvirt
make tools        # install the toolchain with uv
make collections  # ansible-galaxy collection install -r requirements.yml
```

`make check-host` reports every requirement and installs nothing.

### Firewall

libvirt NATs guest traffic through the host, so the host firewall must forward
packets coming from the libvirt bridge. A firewall that drops forwarded packets
leaves the guest without internet access, and every `apt` task in the baseline
then fails with `Failed to update apt cache`.

ICMP is usually still allowed, so the signature is a guest that can
`ping 1.1.1.1` but cannot reach an HTTP mirror.

With `ufw`:

```bash
uplink=$(ip route show default | awk '{print $5; exit}')
sudo ufw route allow in on virbr0 out on "$uplink"
sudo ufw route allow in on virbr1 out on "$uplink"
```

Alternatively, set `DEFAULT_FORWARD_POLICY="ACCEPT"` in `/etc/default/ufw` and
run `sudo ufw reload`.

## Box selection

The environment uses `cloud-image/debian-13`, pinned to a specific version.

|Property|Value|
|---|---|
|Box|`cloud-image/debian-13`|
|Version|`20260914.2601.0`|
|Provider|`libvirt`, architecture `amd64`|
|Provenance|Derived from the official Debian cloud image by `alchemy-solutions/vagrant-cloud-images`, which verifies the upstream `sha512` checksum at build time.|
|Upstream image|`debian-13-genericcloud-amd64.qcow2`, virtual size 3.0 GiB, published by the Debian cloud team.|
|Base disk|The box build resizes the disk to 10 GiB, so `machine_virtual_size` grows it to the configured size.|

The box injects a `vagrant` user (password `vagrant`, NOPASSWD sudo, the
standard Vagrant insecure key) through cloud-init with
`datasource_list: [NoCloud, None]`. That is what makes the initial Vagrant SSH
connection work out of the box; the baseline later rejects that classical key,
and `vagrant ssh` is not used after provisioning.

## Virtual machine specification

|Resource|Default|Environment variable|
|---|---|---|
|OS|Debian 13 (Trixie)|`BASELINE_VM_BOX` / `BASELINE_VM_BOX_VERSION`|
|Architecture|amd64|—|
|CPU|2 vCPU|`BASELINE_VM_CPUS`|
|RAM|4096 MiB|`BASELINE_VM_MEMORY`|
|Disk|30 GB|`BASELINE_VM_DISK`|
|Provider|libvirt (KVM/QEMU)|`BASELINE_VM_PROVIDER`|
|Networking|Provider-managed NAT|—|
|SSH|Native OpenSSH client|`BASELINE_SSH_PORT`|
|Provisioning|`scripts/vagrant-up.sh` over native OpenSSH|—|
|Python|Python 3 + `python3-apt`|—|

Copy `.env.example` to `.env` to override any of them; the Makefile sources
`.env` automatically.

No fixed LAN subnet is required: the VM address is assigned by the
provider-managed NAT network and discovered after boot.

## Commands

```bash
make vagrant-up         # create, provision and refresh the inventory
make vagrant-provision  # re-run the baseline over native OpenSSH
make vagrant-ssh        # interactive shell as the administrative user
make vagrant-reload     # reboot and wait for SSH
make vagrant-status     # show status
make vagrant-destroy    # destroy the VM and the temporary test key
make vagrant-test       # all integration tests, including reboots and policy changes
make vagrant-test-fast  # eight smoke-test scripts
make vagrant-test TEST=test_firewall_ipv6.sh  # independent focused test
make test-runner        # test runner failure handling without a VM
```

Vagrant is used for VM lifecycle only. Its internal net-ssh communicator does
not support the post-quantum ML-KEM key exchange or the hybrid ML-DSA host key,
so the Vagrantfile sets `config.vm.communicator = "none"` and defines no
provisioners. The none communicator is an experimental Vagrant feature; the
scripts and Makefile set `VAGRANT_EXPERIMENTAL=none_communicator`. `vagrant ssh`
is not used; use `make vagrant-ssh`.

## Integration testing

The full suite starts from a provisioned Vagrant VM and runs every discovered
`tests/integration/test_*.sh` script. The firewall extension test first loads
its input and forward fragments and waits while diagnostics and idempotence
run two consecutive full baseline applications. It verifies both fragments
survived, restarts the service and performs a real reboot. Idempotence still
requires the second application to report zero changes. A convergence lock
prevents extension cleanup from modifying the firewall while a full apply is
active. The separate reboot test verifies the same boot using the recorded
before/after kernel boot IDs. Each focused test still performs its own
provisioning or reboot when needed.

The IPv6 test exercises the default, a complete application permitting IPv6,
and subsequent transitions using the existing preflight, nftables and
verification roles through a Vagrant-only playbook. It checks real input,
output and forward traffic before and after enabling the block policy. The
three denied-path probes and the read-only verification play run concurrently
against the stable active ruleset. The phase completes before the next policy
transition. The original firewall file and IPv6 forwarding value are restored and checked
on exit. A recovery copy remains on the guest if restoration fails.

The runner uses a private OpenSSH connection for ordinary guest inspection
and Ansible, which is closed after each script. The actual positive and
negative SSH authentication tests always use fresh connections. Scripts
that modify the same VM run exclusively. The maintenance report refreshes
APT before the verification and security-audit playbooks run concurrently.
A lock prevents concurrent suites within the same checkout. Set
`BASELINE_TEST_CONCURRENT=no` to use independent extension convergence and
sequential report verification, or `BASELINE_TEST_MULTIPLEX=no` to disable SSH
connection reuse for comparison or troubleshooting. The existing bounded
packet probe batches remain active in either mode.

The smoke suite runs access, APT, firewall, identity, logging, packages,
post-quantum and SSH checks. It is suitable for day-to-day iteration; use the
full suite for release acceptance and after infrastructure changes. Individual
script timings, failed assertion details and the directory containing full
logs are printed at the end. The extension test's duration includes waiting
for the shared applications; the sum of overlapping script times is greater
than the suite wall time. The runner tests use synthetic fixtures to
exercise failure handling and scheduling without connecting to a guest.

## Provisioning order

`scripts/vagrant-up.sh` drives the provisioning:

1. `vagrant up --no-provision` starts the VM.
2. The initial Vagrant credentials (the `vagrant` user and the RSA insecure key
   installed by the box's cloud-init) are used only for `bootstrap.yml` and the
   first `baseline.yml`; the first baseline installs the hybrid test key.
3. A temporary hybrid ML-DSA-44 + Ed25519 test key is generated in
   `.vagrant/test_mldsa44_ed25519`.
4. The first `baseline.yml` run installs that key for the administrative user,
   installs OpenSSH 10.6 or newer from `trixie-backports`, and applies the
   strict post-quantum SSH policy. The initial Vagrant key is rejected after
   this run.
5. The inventory is switched to the administrative user and the hybrid test
   key. Every later `make baseline`, `make verify`, `make security-audit` and
   integration test uses the host's OpenSSH client and `ansible-vagrant.cfg`.

`make vagrant-provision` runs `playbooks/baseline.yml` with the administrative
hybrid key. The Makefile overrides `ssh_public_key_path` with
`.vagrant/test_mldsa44_ed25519.pub`, so the local `config/user.yml` does not
need to point at the test key.

## Inventory mechanism

`vagrant-libvirt` connects straight to the VM address on the provider-managed
network, so the address is only known after boot. `scripts/vagrant-inventory.sh`
reads `vagrant ssh-config` and writes `.vagrant/vagrant-env.sh`:

```sh
export BASELINE_VAGRANT_HOST='192.168.121.x'
export BASELINE_VAGRANT_PORT='22'
export BASELINE_VAGRANT_USER='admin'
export BASELINE_VAGRANT_KEY='/abs/path/.vagrant/test_mldsa44_ed25519'
```

`scripts/vagrant-inventory.sh --bootstrap` writes the initial `vagrant` user and
the RSA insecure key instead; it is used only for the initial bootstrap and the
first baseline.

`inventories/vagrant/hosts.yml` reads those variables, so the checked-in
inventory stays static. Every Ansible target that connects to the VM sources
the file and passes `-i inventories/vagrant/hosts.yml`; `syntax-check` only
parses the playbooks. This keeps the production inventory from being selected
by accident.

Every Ansible target that connects to the VM also sets
`ANSIBLE_CONFIG=ansible-vagrant.cfg`. That file mirrors `ansible.cfg` but
disables SSH multiplexing: a `ControlPersist` master left behind after a run
can keep a terminal or pipe open, making `make vagrant-test` appear to hang.
`syntax-check` and `lint` do not connect, so they use the default
`ansible.cfg`.

## Recreating the machine

```bash
make vagrant-destroy
make vagrant-up
make vagrant-test
```

A destroyed and recreated VM is the clean-installation test: the temporary
hybrid test key is regenerated and installed automatically. `make
vagrant-destroy` removes `.vagrant/test_mldsa44_ed25519` and its public key.
