#!/usr/bin/env bash
#
# Wait until the VM accepts SSH with the credentials in .vagrant/vagrant-env.sh.

set -euo pipefail

cd "$(dirname "$0")/.."

if [ ! -f .vagrant/vagrant-env.sh ]; then
  scripts/vagrant-inventory.sh
fi

# shellcheck disable=SC1091
set -a; . .vagrant/vagrant-env.sh; set +a

TRIES="${1:-90}"

for _ in $(seq 1 "$TRIES"); do
  if ssh -i "$BASELINE_VAGRANT_KEY" \
      -o StrictHostKeyChecking=accept-new \
      -o UserKnownHostsFile=.vagrant/known_hosts \
      -o LogLevel=ERROR \
      -o BatchMode=yes \
      -o ConnectTimeout=5 \
      -p "$BASELINE_VAGRANT_PORT" \
      "$BASELINE_VAGRANT_USER@$BASELINE_VAGRANT_HOST" true 2>/dev/null; then
    exit 0
  fi
  sleep 2
done

echo "The VM did not accept SSH with the current credentials." >&2
exit 1
