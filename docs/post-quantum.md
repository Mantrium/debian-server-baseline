# Post-quantum SSH

The baseline requires hybrid post-quantum algorithms for SSH key exchange,
host authentication and administrator authentication. There is no
classical-only fallback.

## What is protected

| Layer | Algorithm | What it protects |
|---|---|---|
| SSH key exchange | `mlkem768x25519-sha256` (ML-KEM-768 + X25519) | The session key |
| SSH host authentication | `ssh-mldsa44-ed25519` (ML-DSA-44 + Ed25519) | The server's identity |
| SSH administrator authentication | `ssh-mldsa44-ed25519` (ML-DSA-44 + Ed25519) | The administrator's identity |
| OpenSSL | Debian 13's OpenSSL 3.5 | Native ML-KEM-768 and ML-DSA support for software that uses OpenSSL |

The SSH algorithms are hybrid: each combines a post-quantum algorithm with a
classical one. A connection stays secure if either component is unbroken.

## What remains classical

- The hybrid algorithms still include X25519 and Ed25519. They are not pure
  post-quantum algorithms.
- SSH symmetric ciphers and MACs are unchanged. The baseline does not restrict
  them.
- OpenSSL keeps its default provider and still offers RSA, ECDSA and other
  classical algorithms. The baseline does not disable them globally.
- TLS, application protocols, data at rest and other services are outside the
  baseline. The operating system as a whole is not quantum-proof.

## Packages

Debian 13 stable ships OpenSSH 10.0, which provides ML-KEM key exchange but not
the hybrid ML-DSA signature algorithm. The baseline enables `trixie-backports`
and installs only the OpenSSH packages from it:

- `openssh-client`
- `openssh-common`
- `openssh-server`
- `openssh-sftp-server`

`apt_sources` writes `/etc/apt/preferences.d/openssh-backports`, which gives
those four packages priority 500 in `trixie-backports` and every other
backports package priority 100. A normal upgrade therefore never pulls
unrelated packages from backports.

The `ssh` role installs the packages from `trixie-backports` and asserts that
`openssh-server` is 10.6 or newer and carries the `~bpo13` suffix.

## Administrator key

Generate the administrator key on the workstation, not on the server:

```bash
ssh-keygen -t mldsa44-ed25519 -f ~/.ssh/id_mldsa44_ed25519
ssh-keygen -lf ~/.ssh/id_mldsa44_ed25519.pub
```

Point `ssh_public_key_path` in `config/user.yml` at the public key:

```yaml
ssh_public_key_path: /home/user/.ssh/id_mldsa44_ed25519.pub
```

`preflight` rejects any key whose type is not `ssh-mldsa44-ed25519` before the
SSH configuration is applied. The private key never leaves the workstation; the
server stores only the public key in the administrator's `authorized_keys`.

## Host key

The `ssh` role generates `/etc/ssh/ssh_host_mldsa44_ed25519_key` during
provisioning if it does not exist, sets it to `0600 root:root`, and removes the
classical RSA, ECDSA and Ed25519 host keys. `HostKey` lists only the hybrid key.

## Effective configuration

`/etc/ssh/sshd_config.d/00-server-baseline.conf` sets:

```text
KexAlgorithms mlkem768x25519-sha256
HostKeyAlgorithms ssh-mldsa44-ed25519
PubkeyAcceptedAlgorithms ssh-mldsa44-ed25519
HostKey /etc/ssh/ssh_host_mldsa44_ed25519_key
```

A client that does not support these algorithms cannot connect. The initial
Vagrant key is classical and is rejected once the baseline is applied.

## Verification

```bash
make verify
make security-audit
```

`verify.yml` asserts the effective algorithms, the hybrid host key, the hybrid
administrator key, the OpenSSH version and OpenSSL's ML-KEM support.
`security-audit.yml` writes `/var/log/server-baseline/security-audit.txt` with:

- OpenSSH and OpenSSL versions;
- available and effective SSH key-exchange algorithms;
- effective host-key and administrator-authentication algorithms;
- installed host-key types and public fingerprints;
- OpenSSL ML-KEM and ML-DSA support;
- any classical-only SSH algorithm configuration;
- PASS/FAIL lines for the required post-quantum protections.

The report never contains private key material.

To inspect a connection by hand:

```bash
ssh -vv -i ~/.ssh/id_mldsa44_ed25519 admin@server true
```

Look for:

```text
debug1: kex: algorithm: mlkem768x25519-sha256
debug1: kex: host key algorithm: ssh-mldsa44-ed25519
debug1: Offering public key: ... ssh-mldsa44-ed25519
debug1: Server accepts key: ... ssh-mldsa44-ed25519
Authenticated to server ... using "publickey"
```

Classical-only attempts must fail:

```bash
ssh -o KexAlgorithms=curve25519-sha256 admin@server true
ssh -o HostKeyAlgorithms=ssh-ed25519 admin@server true
ssh -i ~/.ssh/id_ed25519 admin@server true
```

## Vagrant

Vagrant's internal net-ssh communicator does not support ML-KEM key exchange or
the hybrid ML-DSA host key. The Vagrantfile sets `config.vm.communicator =
"none"`; Vagrant is used for VM lifecycle only.

`scripts/vagrant-up.sh`:

1. starts the VM with `vagrant up --no-provision`;
2. uses the initial Vagrant credentials only for `bootstrap.yml` and the first
   `baseline.yml`;
3. generates a temporary hybrid test key in `.vagrant/test_mldsa44_ed25519`;
4. runs the first `baseline.yml`, which installs the test key for the
   administrative user;
5. switches the inventory to the administrative user and the hybrid test key.

Every later `make baseline`, `make verify`, `make security-audit` and
integration test uses the host's OpenSSH client. `vagrant ssh` is not used; use
`make vagrant-ssh`. `make vagrant-destroy` removes the temporary test key.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `Bad key types 'ssh-mldsa44-ed25519'` | `sshd` is still OpenSSH 10.0 | Check `dpkg-query -W openssh-server` and `apt-cache policy openssh-server`; re-run `baseline.yml`. |
| `no matching key exchange method found` | The client does not support `mlkem768x25519-sha256` | Upgrade the client to OpenSSH 10.0 or newer. |
| `no matching host key type found` | The client does not support `ssh-mldsa44-ed25519` | Upgrade the client to OpenSSH 10.6 or newer. |
| `Permission denied (publickey)` | The administrator key is not `ssh-mldsa44-ed25519` or is not installed | Check `ssh-keygen -lf` and `authorized_keys`. |
| `trixie-backports` unavailable | Network or mirror problem | Check `apt-get update` and `apt-cache policy`; the pinning file is `/etc/apt/preferences.d/openssh-backports`. |
| `vagrant ssh` fails | Vagrant's net-ssh cannot negotiate the hybrid algorithms | Use `make vagrant-ssh`. |
| Locked out | The strict SSH policy is active and the key is missing | Use the provider console; see [`docs/recovery.md`](recovery.md). |

## Limitations

- The hybrid algorithms still include classical X25519 and Ed25519.
- OpenSSH 10.6 comes from `trixie-backports`, not the stable suite.
- The baseline does not configure TLS, application protocols, data at rest or
  other services.
- The baseline does not disable RSA, ECDSA or classical OpenSSL providers.
- The operating system as a whole is not quantum-proof.
