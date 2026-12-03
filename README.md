# Taranac — deployment

![tests](https://img.shields.io/badge/tests-16073%20passing-brightgreen) ![coverage](https://img.shields.io/badge/coverage-93%25-green) &nbsp;·&nbsp; [Testing &amp; quality →](TESTING.md)

Network access control (TACACS+ / RADIUS / 802.1X) with a web UI. This directory
is everything you need to run Taranac from published Docker images — no source.

**Full step-by-step runbook: [INSTALL.md](INSTALL.md).** Quick version below.

## Requirements

- A Linux host (Ubuntu 22.04 / 24.04 / 26.04 LTS), ≥4 cores, ≥6 GB RAM, ≥20 GB free disk
- A non-root user with `sudo`
- Docker Engine **28.0 or newer** with ip6tables (bootstrap installs it) and IPv6 in the
  kernel (it may be disabled by sysctl, not by `ipv6.disable=1`)
- Open inbound ports: **443** (UI/API), plus the AAA/NAC service ports you use
  (TACACS `49`, TACACS+ over TLS `6049`, RADIUS `1812/1813`, NAC `1814/1815`,
  EST certificate renewal `8445`; CoA is outbound, to the switch's port)
- Outbound, if you use them: your domain controllers (LDAP/LDAPS, and Kerberos
  `88/tcp` for Active Directory), and HTTPS to `login.microsoftonline.com` and
  `graph.microsoft.com` from every node for Microsoft Entra ID

## Install

> **Prefer a ready-to-run VM?** Taranac also ships as a **virtual appliance** — a
> VMware **OVA** and a QEMU/KVM (Proxmox, libvirt) **qcow2** of the same image, with
> the container images already inside. Import it, power it on, and a wizard on the
> console asks for hostname, network, timezone and a login password, then installs
> Taranac **offline** — no Docker install, no registry access, none of the steps
> below. The appliance images are too large for GitHub release assets, so ask
> TaranacLabs for a download link. See [INSTALL.md](INSTALL.md) → *Option C*.

Copy-paste on a fresh host — download, unpack, install Docker, start Taranac:

```bash
# 1 — download and unpack the latest release
curl -fsSL -O https://github.com/TaranacLabs/taranac/releases/latest/download/taranac-bundle.tar.gz
tar xf taranac-bundle.tar.gz
cd taranac

# 2 — install Docker + compose plugin (skips if already present), then log out and
#     back in so the docker group applies (or run: newgrp docker)
sudo bash bootstrap.sh

# 3 — configure + start Taranac (asks for domain + admin, generates every secret)
./install.sh
```

`install.sh` asks for your domain and admin details, **generates every secret**,
writes `.env`, pulls the images and starts the stack. At the end it prints the
admin login. Later releases are installed with `./taranac update` — not by
unpacking a new bundle over this one and running `./install.sh` again, which keeps
the images of the release you have.

It does not ask for **other addresses this node answers on**: staff may open a
DNS name while a remote collector or a DMZ captive portal dials the IP, and that
can be arranged once the stack is up — `TARANAC_EXTRA_ADDRESSES` in `.env` (names
and IPs, comma-separated), then `./taranac up -d edge api`. It widens the
self-signed certificate's SAN and nginx's `server_name`, and the addresses your own
certificate is checked against. The links Taranac hands out (in emails,
and *Sign in with Microsoft*) are built on **Settings → General → Taranac address**,
which a new installation fills with `https://<primary domain>`.

Services run with `restart: unless-stopped` and Docker is enabled on boot, so the
whole stack comes back automatically after a server reboot.

> Back up `.env` — especially `MASTER_KEY`. Losing it makes every stored secret
> undecryptable. Never change `MASTER_KEY` after the first start.

## Trusted TLS certificate

No Let's Encrypt automation — you bring your own certificate. Install it in
**Settings → General → HTTPS certificates** (the chain and key as PEM, or a PFX — or
create a CSR there and install your CA's answer). Each node of a cluster has its
own, and any node manages all of them. It is checked before it is applied, and the
node serves it with no restart: within seconds on the node you are signed in to,
within about 35 seconds on another node of a cluster. When the browser cannot reach the UI
(HSTS and a refused certificate), from this node's console:

```bash
./taranac tls install console --cert fullchain.pem --key privkey.pem
```

Its SAN must cover every address above, with any IP as an `IP:` SAN rather than
`DNS:` — browsers only warn at that difference, but a standalone collector or
captive portal verifies strictly and refuses to connect. The check names any
address your certificate misses. Replacing it later cuts off collectors and
portals that pinned the old one: re-pin them with `--reset-trust`.

Until then the edge proxy serves a temporary self-signed cert (browsers warn).
Details — [INSTALL.md §6](INSTALL.md#6-install-your-trusted-tls-certificate).

## MFA push (optional)

Without configuration, MFA runs free **poll-only**. To enable instant push, drop
your Firebase service-account JSON into
[`config/firebase/`](config/firebase/README.md) and restart `taranac-mfa`.

## Day-to-day

Use the `taranac` wrapper (short for the full compose invocation):

```bash
./taranac ps            # status
./taranac logs -f api   # logs
./taranac down          # stop (data preserved in volumes)
./taranac up -d         # start
```

**Locked out of the admin UI?** After too many failed logins (e.g. a
brute-force attempt against a public server) an account is locked and the web
UI will keep refusing it. Unlock it from the server console:

```bash
./taranac unlock         # list locked accounts
./taranac unlock admin   # unlock one account
./taranac unlock --all   # unlock every locked account
```

**Forgot the admin password?** Reset it from the server console (prints a new
one-time password; the account is asked to change it at next login):

```bash
./taranac reset-password admin
```

## Backup & recovery

Scheduled backups are **on by default** (daily, last 5 kept) — see
**System → Backup & Recovery**. Archives hold the configuration database (the
HTTPS certificates included), the internal certificates, this host's `.env` and
compose file, and your `config/firebase` files, encrypted with `MASTER_KEY`.

**Keep a copy of `MASTER_KEY` off this host.** The archives are encrypted with it,
so losing the host *and* the key leaves nothing that can open them.

Recovery, on a fresh install of the same version, with the archive anywhere on
this host:

```bash
./taranac restore /path/to/taranac-backup-<UTC>.tar   # --master-key-file <file> if this
                                                      # install runs a different key
```

The key is given in a file holding only the key (`-` reads it from stdin), or as
`TARANAC_MASTER_KEY=<key>` in the environment — never as an argument, where the
shell history and `ps` would show it.

Full detail — including what an archive deliberately does not carry (MFA
enrollments, the AD machine account) — is in `INSTALL.md` §8a.

## Rotating the master key

`MASTER_KEY` encrypts every secret Taranac stores. To replace it:

```bash
./taranac rotate-key --confirm LOCAL-ACCESS-VERIFIED
```

Run it without the confirmation first — it prints exactly what goes down and why
the phrase is required. In short: the whole stack stops for the rotation,
**TACACS+ included**, so during the window nobody can log in to your switches and
the admin UI is down too. Make sure the local fallback accounts on your network
gear work before you start; nothing here can check that for you.

You are asked for the current key (proof you still hold it — if you cannot
produce it, your existing archives are already unreadable). A backup is taken
first, the whole database is re-encrypted in one transaction, and the previous
key is kept in `config/retired-keys/` — **keep it**, every archive taken before
the rotation needs it:

```bash
./taranac restore <archive.tar> --master-key-file config/retired-keys/<that key's file>
```

Under HA the rotation runs on the leader only (it refuses elsewhere); afterwards
copy the new key to each replica out of band. This is the one time you carry
`MASTER_KEY` by hand — a *join* delivers it over the join channel, wrapped, but a
rotation has no such channel. A replica that has not got the new key yet **will not
start** — that is the safety check working, not a fault.

## Activating a Pro license

Pro features are unlocked by an **offline, signed license file** — no phone-home.
Taranac Community runs fully without one.

1. Get this installation's **Installation ID** (shown on **Settings → System →
   Licensing** in the UI, or from the console):

   ```bash
   ./taranac installation-id
   ```

2. Send the Installation ID to TaranacLabs; you receive a `.lic` file bound to it.
3. Upload the `.lic` on **Settings → System → Licensing**. Done — no network call
   leaves the install.

The license is verified locally; an invalid or wrong-installation file is rejected
and never disables the running system.

## Captive portal on its own host

A Registration VLAN in a DMZ or a branch can be served by a portal on its own
host. This bundle is the whole client side — copy it over. Create the portal
under **NAC → Captive Portals**, then **Deployment → Generate Token**; the tab
prints the command with this core's address filled in, and the token beside it:

```bash
./taranac captive-portal join --core https://taranac.example.com
```

It asks for the token — paste it at the prompt; it is not echoed and stays out of
the shell history and `ps`. Without a terminal: `--token-file <path>` (`-` reads
stdin) or `TARANAC_PORTAL_TOKEN` in the environment.

Everything afterwards is the same wrapper: `./taranac captive-portal status`,
`… logs -f portal`, `… datapath`, `… update`, `… uninstall`. It knows where the
portal lives, which matters because the directory it lives beside holds this
product's own compose file — a bare `docker compose` there answers about the
wrong stack rather than failing.

The host pins this core's certificate, fetches its own deployment bundle over
HTTPS and starts — nothing is copied by hand. Detail, plus the offline path for a
host that cannot reach this core: [INSTALL.md](INSTALL.md) §10.

## High Availability (Pro)

Run Taranac as a 2–4 node cluster: one read-write primary plus read-only replicas,
automatic failover, and authentication that keeps serving on every node even
during a failover. HA is a Pro feature, layered on an existing single-node install
with three `./taranac cluster` commands — `init`, `add-witness`, `add-node` (a
witness host is required for a 2-node cluster).

**Full deploy + operate runbook: [HA.md](HA.md).**

## Upgrade to a new version

One command updates **both** the container images and the bundle files (this
wrapper, compose, installer, docs) — an image-only `pull` would leave the bundle
stale:

```bash
./taranac version    # show installed version + check if a newer one exists
./taranac update     # update to the latest STABLE release (no version to type)
```

`update` first records the images your containers run, pulls the new ones
(your stack keeps running, `.env` is not touched yet) and checks each against the
digest list the release ships (`IMAGES.lock`). Only then does it back up and swap the
bundle files, **leave your `.env` and `config/` alone** apart from pinning the new
version (it only lists any new settings you may want to add), and restart. DB
migrations run automatically on api start. An update that stops half-way is finished
by running `./taranac update` again — "Nothing to do" means the running containers are
on that version, not just the files. (Back up first via the in-app Backup & Recovery
tools.) Pin a specific version — or a release candidate, which a plain `update`
never picks — with `./taranac update --version 1.1.0`. Re-running on the version you
already have changes nothing; `-y` only answers the prompt, and re-applying a release
is `--version <it> --repair`. Details, including registry mirrors: [INSTALL.md](INSTALL.md).

**From a release before 1.4.0 the first update takes two runs.** The first refreshes only the
update tool (`taranac-update.sh` and `lib/`), changes nothing else and exits with code 75; run
the command it prints, and the second run updates — on a cluster, on every member
([INSTALL.md §8](INSTALL.md#8-day-to-day-operations)).

**On a witness or a collector host** the same command does the right, smaller thing.
Those hosts unpack this same bundle (that is how they get `witness-join.sh` /
`collector-join.sh`), and `update` recognises them:

* **HA witness** — updated **last**, after every database node has finished. It
  refreshes the bundle files, writes only the `TARANAC_VERSION` line of the witness
  `.env`, starts no product container, and applies a changed witness compose file
  only on a healthy etcd ring. See [HA.md](HA.md#upgrading-the-witness). On an HA
  cluster, `./taranac update` on any member says which one to update next
  ([HA.md §6](HA.md#6-upgrades-under-ha)).
* **Standalone NCM collector** — refreshes the bundle files and leaves the collector
  container alone, because a collector must run the version **its core** runs, not
  the newest release. Move it with its own tool, which asks the core:
  `./collector-join.sh --update` (`--check` reports without changing anything).

**Air-gapped / no internet?** `version` just prints a notice (not an error). On a
machine with internet access, unpack any release bundle and run
`./taranac offline-prepare` (the latest release, or `--version <ver>`): it writes
`taranac-offline-<ver>.tar.gz`, that release's bundle plus every image. Copy it onto the host and:

```bash
./taranac update --from taranac-offline-<ver>.tar.gz
```

The same file installs a new host (`tar xzf` it, then `./install.sh`). It needs Docker's
containerd image store — INSTALL.md §8b.

**First time on an older bundle** (no `update` subcommand yet): copy `taranac`,
`taranac-update.sh` and `lib/` from the new bundle into this directory once, then
`update` is self-maintaining afterward.

## What runs

| Service          | Role                                              |
|------------------|---------------------------------------------------|
| `edge`           | Public TLS reverse proxy (the cert browsers see)  |
| `frontend`       | React admin UI (internal, behind edge)            |
| `api`            | FastAPI control plane + config generator          |
| `taranac-mfa`    | Push/TOTP MFA service                             |
| `tacacs`         | TACACS+ daemon (device administration)            |
| `radius`         | RADIUS daemon (AAA)                               |
| `nac`            | RADIUS daemon for 802.1X (port access control)    |
| `est-gateway`    | EST mutual-TLS gateway: device certificate enrollment and renewal (`EST_GATEWAY_PORT`, 8445); SCEP over plain HTTP (`SCEP_HTTP_PORT`, 8446) |
| `captive-portal` | Guest/onboarding portal                           |
| `taranac-renderer` | Report PDF rendering (HTML→PDF, internal)       |
| `winbind`        | Active Directory machine account (MS-CHAPv2 for domain accounts) |
| `announce`       | Names this server to the switch it is plugged into (LLDP/CDP, host network, no ports, `NET_ADMIN` for lldpd's socket priority on kernels before 5.17). Off: `LLDP_ANNOUNCE=false` / `CDP_ANNOUNCE=false` in `.env`, then `./taranac up -d` |
| `postgres`       | Database                                          |
| `etcd`           | HA/witness only: the cluster's consensus store |
| `etcd-agent`     | HA/witness only: renews this member's etcd certificate, holds and rotates the cluster's etcd CA |

## Reporting a security issue

Please report vulnerabilities privately to **security@taranac.pro**, not in public
issues. What to include and how we handle reports: [SECURITY.md](SECURITY.md).

## License

Taranac is licensed under the **Elastic License 2.0** — see [LICENSE](LICENSE).
You may run it for free, including for commercial and internal production use.
You may **not** offer it to others as a hosted/managed service, circumvent its
license-key functionality, or remove its notices. "Taranac" is a trademark of
TaranacLabs.
