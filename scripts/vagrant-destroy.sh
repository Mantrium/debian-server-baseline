#!/usr/bin/env bash
#
# Destroy the Vagrant VM, the generated inventory variables and the temporary
# hybrid test key.

set -euo pipefail

cd "$(dirname "$0")/.."

vagrant destroy -f
rm -f .vagrant/vagrant-env.sh .vagrant/known_hosts
rm -f .vagrant/test_mldsa44_ed25519 .vagrant/test_mldsa44_ed25519.pub
