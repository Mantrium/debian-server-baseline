#!/usr/bin/env bash
#
# Create the Vagrant VM and provision it over the host's native OpenSSH client.
#
# Vagrant is used for VM lifecycle only: its net-ssh communicator cannot
# negotiate the post-quantum ML-KEM key exchange or the hybrid ML-DSA host key.
# The initial Vagrant credentials are used only for the initial bootstrap and
# the first baseline; the baseline installs a temporary hybrid test key stored
# in .vagrant/ and every later run and test connects as the administrative user
# with it.

set -euo pipefail

cd "$(dirname "$0")/.."

PROVIDER="${BASELINE_VM_PROVIDER:-libvirt}"

# The none communicator is an experimental Vagrant feature. It is required
# because Vagrant's net-ssh communicator cannot negotiate the post-quantum
# SSH algorithms.
export VAGRANT_EXPERIMENTAL="${VAGRANT_EXPERIMENTAL:-none_communicator}"
TEST_KEY="$PWD/.vagrant/test_mldsa44_ed25519"

vagrant up --provider="$PROVIDER" --no-provision

# Generate the temporary hybrid test keypair if it does not exist.
if [ ! -f "$TEST_KEY" ]; then
  mkdir -p .vagrant
  ssh-keygen -t mldsa44-ed25519 -f "$TEST_KEY" -N '' \
    -C 'debian-server-baseline test key' >/dev/null
fi

# An already baselined VM accepts the administrative hybrid key.
scripts/vagrant-inventory.sh
if scripts/vagrant-wait.sh 3 >/dev/null 2>&1; then
  make baseline
  exit 0
fi

# A fresh VM still accepts the initial Vagrant key. Use it only for the
# bootstrap and the first baseline, which installs the hybrid test key.
scripts/vagrant-inventory.sh --bootstrap
scripts/vagrant-wait.sh
make bootstrap
make baseline

# The first baseline replaces the classical host key with the hybrid one. Drop
# the pre-baseline host key so the administrative connection accepts the new
# key instead of reporting a changed host key.
if [ -f .vagrant/known_hosts ]; then
  host=$(sed -n "s/.*HOST='\(.*\)'/\1/p" .vagrant/vagrant-env.sh)
  ssh-keygen -R "$host" -f .vagrant/known_hosts >/dev/null 2>&1 || true
  rm -f .vagrant/known_hosts.old
fi

# The strict SSH policy now rejects the initial Vagrant key. Switch the
# inventory to the administrative account and the hybrid test key.
scripts/vagrant-inventory.sh
