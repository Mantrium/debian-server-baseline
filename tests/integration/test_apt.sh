#!/usr/bin/env bash
#
# Assert the APT repository and maintenance configuration.

# shellcheck source=tests/integration/lib.sh
. "$(dirname "$0")/lib.sh"

sources_file=/etc/apt/sources.list.d/debian.sources
sources="$(guest "cat $sources_file")"

assert_contains "debian.sources declares the Debian URI" \
  "$sources" "URIs: https://deb.debian.org/debian"
assert_contains "debian.sources declares the security URI" \
  "$sources" "URIs: https://security.debian.org/debian-security"
assert_contains "debian.sources declares the release suites" \
  "$sources" "Suites: trixie trixie-updates"
assert_contains "debian.sources declares the security suite" \
  "$sources" "Suites: trixie-security"
assert_contains "debian.sources declares the backports suite" \
  "$sources" "Suites: trixie-backports"
assert_contains "debian.sources declares the components" \
  "$sources" "Components: main non-free-firmware"
assert_contains "debian.sources pins the signing key" \
  "$sources" "Signed-By: /usr/share/keyrings/debian-archive-keyring.pgp"
assert_not_contains "debian.sources does not use a mirrorlist" "$sources" "mirror+file:"

assert_eq "the superseded security sources file is absent" "" \
  "$(guest 'ls /etc/apt/sources.list.d/debian-security.sources 2>/dev/null')"

pin="$(guest 'cat /etc/apt/preferences.d/openssh-backports')"
assert_contains "backports pin the OpenSSH packages" "$pin" \
  "Package: openssh-client openssh-common openssh-server openssh-sftp-server"
assert_contains "backports pin the suite" "$pin" "Pin: release n=trixie-backports"
assert_contains "backports pin the OpenSSH packages at 500" "$pin" "Pin-Priority: 500"
assert_contains "backports pin other packages at 100" "$pin" "Pin-Priority: 100"

assert_eq "apt-get update succeeds" "0" \
  "$(guest_root 'apt-get update >/dev/null 2>&1; echo $?')"

policy="$(guest 'apt-cache policy')"
assert_contains "the trixie suite is available" "$policy" "trixie/main"
assert_contains "the trixie-updates suite is available" "$policy" "trixie-updates/main"
assert_contains "the trixie-security suite is available" "$policy" "trixie-security/main"
assert_contains "the trixie-backports suite is available" "$policy" "trixie-backports/main"

backports_priority="$(guest "apt-cache policy openssh-server | awk '\$1 == \"***\" && \$2 ~ /~bpo13/ {print \$3; exit}'")"
assert_eq "the OpenSSH backports pin has priority 500" "500" "$backports_priority"

periodic="$(guest 'cat /etc/apt/apt.conf.d/20auto-upgrades')"
assert_contains "the package index is refreshed periodically" \
  "$periodic" 'APT::Periodic::Update-Package-Lists "1";'
assert_contains "upgrades are not downloaded automatically" \
  "$periodic" 'APT::Periodic::Download-Upgradeable-Packages "0";'
assert_contains "upgrades are not applied automatically" \
  "$periodic" 'APT::Periodic::Unattended-Upgrade "0";'
assert_contains "the package cache is cleaned periodically" \
  "$periodic" 'APT::Periodic::AutocleanInterval "7";'

for pkg in apt-listchanges apt-listbugs debian-security-support needrestart; do
  assert_eq "$pkg is installed" "install ok installed" \
    "$(guest "dpkg-query -W -f='\${Status}' $pkg 2>/dev/null")"
done

openssh_version="$(guest "dpkg-query -W -f='\${Version}' openssh-server")"
assert_contains "openssh-server comes from trixie-backports" "$openssh_version" "~bpo13"

backports_packages="$(guest "dpkg-query -W -f='\${Package} \${Version}\n' | awk '/~bpo13/ {print \$1}' | sort | tr '\n' ' ' | sed 's/ $//'")"
assert_eq "only the OpenSSH packages come from trixie-backports" \
  "openssh-client openssh-common openssh-server openssh-sftp-server" \
  "$backports_packages"

# apt_upgrade runs before the configuration roles, so a freshly provisioned
# server has nothing left to upgrade.
assert_eq "no package upgrades are pending" "0" \
  "$(guest 'apt-get -s upgrade 2>/dev/null | grep -c "^Inst "')"

finish
