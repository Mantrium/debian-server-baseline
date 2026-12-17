#!/usr/bin/env bash
#
# Destroy the Vagrant VM, the generated inventory variables and the temporary
# hybrid test key.

set -euo pipefail

cd "$(dirname "$0")/.."

# The none communicator is an experimental Vagrant feature. It is required
# because Vagrant's net-ssh communicator cannot negotiate the post-quantum
# SSH algorithms.
export VAGRANT_EXPERIMENTAL="${VAGRANT_EXPERIMENTAL:-none_communicator}"

vagrant destroy -f
rm -f .vagrant/vagrant-env.sh .vagrant/known_hosts .vagrant/known_hosts.old
rm -f .vagrant/test_mldsa44_ed25519 .vagrant/test_mldsa44_ed25519.pub
