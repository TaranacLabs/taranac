# Installing Taranac

This is the full, step-by-step install runbook. For a one-page overview see
[README.md](README.md). Every step below was verified on a clean Ubuntu 24.04 host,
and re-verified end to end on a clean Ubuntu 26.04 LTS host.

---

## 1. Prepare a host

| Requirement | Minimum |
|-------------|---------|
| OS          | Ubuntu 22.04 / 24.04 / 26.04 LTS (any modern Linux with systemd works) |
| CPU         | 4 cores |
| RAM         | 6 GB |
| Disk        | 20 GB free |
| Access      | a non-root user with `sudo` |
| Docker      | Docker Engine **28.0 or newer**, with its ip6tables on (the default). Podman answering the `docker` command (`podman-docker`) is not supported |
| Kernel      | IPv6 support on (not booted with `ipv6.disable=1`). The host itself needs no IPv6 address |
| Network     | inbound **443** (UI), plus the AAA/NAC ports you use — TACACS `49`, RADIUS `1812/1813`, NAC `1814/1815`, and EST `8445` if devices enroll certificates over EST (renewal over mutual TLS goes only there); outbound HTTPS to pull images, and UDP to the switches' CoA port (`3799` or the vendor's) for CoA/Disconnect. If you use them: LDAP/LDAPS to your domain controllers (and Kerberos `88/tcp` for Active Directory — Kerberos SSO, accounts in Protected Users), and HTTPS from every node to `login.microsoftonline.com` and `graph.microsoft.com` for Microsoft Entra ID. IPv4 and IPv6 alike: an IPv6 device reaches the same ports and is seen with its own address |

`install.sh` and `./taranac update` check Docker and the kernel before they change anything,
and refuse with what to do; `bootstrap.sh` checks the same. Docker 27 is refused because a container kept off
IPv6 still gets an IPv6 address there, and connections inside the stack would stall on it.

### IPv6 on the host

The stack's Docker network carries IPv6 for the services devices and browsers dial, so an IPv6
client reaches them with its own address. Two things change on the host because of it:

- **Router advertisements.** Docker's first IPv6 network turns on IPv6 forwarding, and the kernel
  then ignores router advertisements on interfaces with `accept_ra=1`. A host that takes its IPv6
  address or its default route from them would lose that route when the current one expires —
  hours later, with nothing pointing at the cause. So `install.sh` and `./taranac update` set
  `accept_ra=2` on exactly those interfaces, keep it in
  `/etc/sysctl.d/99-taranac-accept-ra.conf`, and say so. This needs root: they run as root, use
  `sudo` without a password, or — at a terminal — let `sudo` ask for yours. Run without any of
  these (a non-root user from a script, say), they stop with nothing changed and print the
  commands; run those once, then the same command again.
- **The firewall.** IPv6 to the client-facing ports (80/443, MFA, TACACS+, RADIUS, NAC, EST/SCEP,
  the captive portal) is forwarded by Docker into the container, as IPv4 always was: ufw rules
  in INPUT do not see it. Filter it in the `DOCKER-USER` chain instead (Docker's guide: *Packet
  filtering and firewalls*), for example:

  ```bash
  sudo ip6tables -I DOCKER-USER -p udp -m conntrack --ctorigdstport 1812 ! -s 2001:db8:10::/48 -j DROP
  ```

  Rules added this way are not kept across a reboot unless your host saves ip6tables rules. The
  HA ports (5432, 8008, 2379) are not affected: IPv6 to them still passes INPUT.

When the host passes, `install.sh` and `./taranac update` say it in one line — the update also
in `.taranac-update.log` — for example
`Host: Docker 29.1.2 ✓, kernel IPv6 ✓, dual-stack network test ✓, accept_ra: nothing changed`.

Pick the hostname or IP that clients will use to reach Taranac — you'll enter it
during install and it should match your TLS certificate later. (Examples below
use `taranac.example.com`.)

---

## 2. Get the bundle

Pick either way and enter the bundle directory.

**Option A — release tarball** (pinned to a specific version; works offline once
downloaded). Grab `taranac-bundle-<ver>.tar.gz` from the
[Releases page](https://github.com/TaranacLabs/taranac/releases/latest), then:

```bash
tar xf taranac-bundle-<ver>.tar.gz   # unpacks into its own folder ./taranac/ (version-neutral)
cd taranac
```

No internet access on the host? Make the **offline bundle** (the bundle plus every image)
on a machine that has it — §8b.

**Option B — git clone** (always the latest bundle scripts):

```bash
git clone https://github.com/TaranacLabs/taranac.git
cd taranac
```

**Option C — ready-to-run virtual appliance** (no host to prepare, no internet
needed). Taranac also ships as a VMware **OVA** and, for QEMU/KVM, Proxmox and
libvirt, a **qcow2** of the same image, with the container images already baked
in. The appliance images are far larger than a GitHub release asset may be, so
they are not attached to the Releases page — ask TaranacLabs for a download link.

Import the image, give it the CPU/RAM/disk from step 1, and power it on. On the
console a setup wizard walks through:

1. **Hostname**
2. **Network** — DHCP or a static address (address / prefix / gateway / DNS)
3. **Timezone**
4. **A new password for the `taranac` login user** — set one, it is the SSH login
5. **Install Taranac** (or *Manual installation*, which just drops you into a
   shell in `/opt/taranac`)

Choosing *Install Taranac* asks for the admin UI address (defaults to this
appliance's IP), the admin username and email, and then installs the whole stack
**offline from the images already in the appliance** — no registry access. When it
finishes, the screen shows the admin URL, username and generated password: **copy
the password now.**

Everything from step 5 onward applies unchanged — the appliance simply carries
this same bundle in `/opt/taranac`, so `./taranac …`, TLS certificates and
`./taranac update` work exactly as documented below. Steps 3 and 4 are already
done for you.

Useful on the appliance:

```bash
sudo taranac-setup          # re-run the setup wizard at any time
cd /opt/taranac && ./taranac ps
cd /opt/taranac && ./taranac reset-password admin
```

The bundle contains only configuration — no product source. The application
ships as Docker images that the steps below pull automatically; their version is
read from the bundle's `VERSION` file, so `install.sh` never asks for a tag.

---

## 3. Install prerequisites (Docker)

If the host already has Docker Engine + the compose plugin, skip this. Otherwise:

```bash
sudo bash bootstrap.sh
```

This installs Docker, the compose plugin, and adds your user to the `docker`
group. A Docker that is already on the host is kept — unless it is older than 28.0 or is
Podman: then it stops and prints the command that updates or replaces it on this host.
When it installs Docker itself and there is no `/etc/docker/daemon.json` yet, it creates
one that puts Docker's default bridge (`docker0`) on `10.255.255.193/28` instead of
`172.17.0.0/16`, so devices in that range get their answers. Taranac's stack does not use
`docker0` (only short-lived helper containers of the HA commands do), so move it rather
than remove it. If your devices are in `172.17.0.0/16` and Docker was already installed,
`./taranac diagnose` shows how to move it.
**Log out and back in** (or run `newgrp docker`) so the group takes
effect, then verify:

```bash
docker ps        # should run without sudo and without error
```

---

## 4. Install Taranac

```bash
./install.sh
```

The installer will:

1. Ask a few questions (press Enter for the default):
   - **Primary domain** — the hostname/IP for the admin UI (e.g. `taranac.example.com`)
   - **Admin username / email** — defaults `admin` / `admin@<domain>`

   Other addresses, the MFA push domain, the registry and the version are not
   asked: the first is set once the stack is up (the note below), the rest are
   properties of the bundle.
2. **Generate every secret** (database password, JWT key, encryption master key,
   internal API keys, and the admin password).
3. Pull the images and start the whole stack.

> **The primary domain is not always the only address — and the installer does not
> ask.** Staff open a DNS name while a remote collector or a DMZ captive portal
> dials this node's IP. Nothing about that has to be decided before the product
> runs: the certificate the installer generates is self-signed, so a browser warns
> whatever addresses it covers, and the two things that verify it — a standalone
> collector and a DMZ portal — pin the certificate they are shown rather than
> matching a name against a list.
>
> To widen it once you are up: set `TARANAC_EXTRA_ADDRESSES` in `.env` (names and
> IPs, comma-separated) and run `./taranac up -d edge api` (`restart` does not
> re-read `.env`; the api needs the new list too, to check your certificate against
> it). It widens both the self-signed certificate's SAN and nginx's `server_name`;
> the primary stays the printed URL. The links Taranac hands out (in emails, and *Sign in with Microsoft*)
> are built on **Settings → General → Taranac address**, which a new installation
> fills with `https://<primary domain>`; change it there. An IP is written as an `IP:` SAN, never
> `DNS:` — browsers merely warn at that distinction while a strict client refuses
> the connection outright, a failure that shows up at the remote site with nothing
> pointing back here. Installing a real certificate in Settings → General ([§6](#6-install-your-trusted-tls-certificate))
> is the other way, and the better one for anything permanent.

When it finishes it prints the **admin login** (URL, username, generated
password). Copy that password now.

> **Store a copy of `MASTER_KEY` off this host.** It holds `MASTER_KEY`; if you lose
> it, every stored secret becomes permanently undecryptable — **including the backup
> archives, which are encrypted with it**. A copy that lives only on the machine you
> are protecting is not a copy. Never edit `MASTER_KEY` after first start.
> Later releases are installed with `./taranac update` ([§8](#8-day-to-day-operations)), not by
> re-running `./install.sh`: on an existing installation it keeps the images of the
> release you have.

---

## 5. First login

Open `https://<your-domain>/` and sign in with the printed admin credentials.

Until you install a trusted certificate (next step) the site uses a temporary
self-signed certificate, so your browser shows a security warning — that's
expected. Change the admin password right after logging in.

---

## 6. Install your trusted TLS certificate

Taranac does **not** automate Let's Encrypt — bring your own certificate (a
commercial CA, your organization's internal CA, or a manually-issued one).

Open **Settings → General → HTTPS certificates**, choose the node (on a cluster
each node has its own certificates; any node manages all of them) and, in the
**console** slot, either:

- **Install** a certificate you have: the full chain and its private key as PEM
  (a key under a passphrase is fine — give the passphrase), or one PFX file with
  its password; or
- **Create a CSR**: the key is generated on the server and never leaves it.
  Download the request, have your CA sign it, then install the signed certificate
  in the same slot — without a key.

**Check** shows the certificate, its chain, which of this node's addresses it
covers, and what is wrong with it: errors block the install, warnings do not.
**Apply**, and the node serves it — no restart; the card says when it does. The
node you are signed in to serves it within seconds; another node of a cluster picks
it up on its own schedule, within about 35 seconds. Reload the page — the warning is gone.

The certificate's SAN should cover `TARANAC_DOMAIN`, every address in
`TARANAC_EXTRA_ADDRESSES`, `TARANAC_MFA_DOMAIN` if you set one, and the host of
**Settings → General → Taranac address** — with any IP address present as an `IP:`
SAN rather than `DNS:` (most public CAs will not issue for an IP at all, which is
what an internal CA is for). The check lists every address the certificate does
not cover, and where that address comes from.

> **Replacing the console certificate cuts off pinned modules.** A standalone
> collector or DMZ captive portal in its default trust mode pins the certificate
> it was shown first, and refuses any other — a renewal included. Re-pin each one
> after the replacement (`--reset-trust`; the preview says so before you apply).
> A module given your CA (`--ca-file`) keeps working when the new certificate comes
> from the same CA. Nothing re-pins them automatically.

A filled slot is only ever replaced — there is no "delete" and no way back to the
self-signed certificate: under HSTS a browser that has seen this site would refuse
it with no way past. Thirty days before a certificate expires, an alert is raised
for that node and slot.

**From the server console.** When the browser refuses the certificate this node
serves and HSTS gives no way past, Settings cannot be reached. Install from this
node's console instead:

```bash
./taranac tls show                                                     # what this node has and serves
./taranac tls install console --cert fullchain.pem --key privkey.pem   # or: --pfx console.pfx
```

It runs the same check, shows it, asks, installs into **this** node's slot and
waits up to 15 seconds for the edge to serve it (`--yes` skips the question; it is
needed without a terminal). Left out, `--key` means the key of the slot's pending
CSR. `./taranac tls --help` lists the rest.

**Updating from a release before 1.4.0.** A certificate in `config/tls/` (and
`config/tls/mfa-app/`) is imported on each node once, on that node's first start of
1.4.0, so the node keeps serving the same certificate. The files stay where they
are, but nothing reads them afterwards — changing them changes nothing — and
`TARANAC_TLS_CERT` / `TARANAC_TLS_KEY` in `.env` are ignored. Rolling back to the
previous release reads them again.

### A name for the phones (MFA provider Web App)

The Web App provider runs on the phones' browser, and a browser runs it — its
notifications and its passkey — only on a **DNS name** with a certificate the
**phone** trusts. A self-signed certificate does not work, and neither does an IP
address. So the phones get a name of their own, separate from the console's,
with a certificate of its own:

1. Point a DNS name at this node (the one phones resolve, often a public one) and
   set it in `.env` as `TARANAC_MFA_APP_DOMAIN`. It must not be `TARANAC_DOMAIN`,
   one of `TARANAC_EXTRA_ADDRESSES`, or `TARANAC_MFA_DOMAIN` — the edge refuses
   such a name and says so in its log.
2. Apply the name: `./taranac up -d` (the edge and the api both read it).
3. Install a certificate for that name in the **phone** slot of **Settings →
   General → HTTPS certificates**, on every node phones reach — a publicly trusted
   certificate, or one from a CA your phones were given. Or switch on **Use the
   console certificate** when the console's certificate is one the phones trust and
   covers that name. Until then the edge serves a self-signed one, and the
   provider's status in **Settings → MFA** says the phones will refuse it.
   Replacing it later works the same way, with no restart.

On that name the edge serves the phone app and its API and nothing else; the
console no longer serves the phone app on its own address. Set the provider's
public address in **Settings → MFA → Web App** to `https://<that name>`.

> **The phones' name is not a network boundary.** It is a name on the same port
> 443 as the console: forward 443 from the internet to this node and the whole
> console is exposed — anyone who dials the IP, or sends another name, gets the
> console. Let in from outside only TLS whose SNI
> is the phones' name (a firewall or load balancer that filters on SNI). The
> console refuses with 421 a request whose handshake named the phones' name, so
> such a filter cannot be walked around by changing the Host header.

**Optional: a relay in the DMZ.** Instead of forwarding 443 to this node, phones
from the internet can reach it through a small relay on a host in your DMZ. The
relay takes TLS for the phones' name on its own 443 and passes it, untouched, to
this node's port 8447 (`TARANAC_MFA_APP_RELAY_PORT`), where only the phone app
answers. It holds no certificate and no secret. On the DMZ host, from this same
bundle:

```bash
sudo ./mfa-relay-setup.sh --core <this node's IPv4> --host <the phones' name>
```

On an appliance: `sudo taranac-module mfa-relay`. The script prints the line to
add on every core node, `TARANAC_MFA_APP_RELAYS=<the relay's address>`, and the
command that applies it. Outside, the phones' name then resolves to the relay;
inside, it may keep pointing at this node. Every check and option:
`./mfa-relay-setup.sh --help`.

---

## 7. (Optional) Enable MFA push

Out of the box, MFA works in **free poll-only mode** (the app checks for pending
approvals periodically). To enable instant push, drop your Firebase
service-account JSON at `config/firebase/firebase-credentials.json`, then:

```bash
./taranac up -d taranac-mfa
```

---

## 8. Day-to-day operations

Use the `taranac` wrapper from the bundle directory:

```bash
./taranac ps                # service status
./taranac logs -f api       # follow logs for a service
./taranac restart edge      # restart one service
./taranac down              # stop everything (data is preserved in volumes)
./taranac up -d             # start again
./taranac unlock            # list locked admin accounts (see below)
```

**Locked out of the admin UI.** Wrong passwords of a local account lock it — by
default 5 within 5 minutes lock it for 15 minutes (Settings → Authentication →
Account lockout) — common on a public server once someone starts guessing
passwords. The lock lifts by itself when its time is up; until then, or when the
duration is set to 0, unlock from the server console:

```bash
./taranac unlock            # list locked accounts
./taranac unlock admin      # unlock one account
./taranac unlock --all      # unlock every locked account
./taranac reset-password admin   # reset a forgotten admin password (prints a new one)
```

**Upgrade** to a new version — one command refreshes both images and bundle files:

```bash
./taranac version           # installed version + check for a newer one
./taranac update            # update to the latest stable release (no version to type)
```

**The first update from a release before 1.4.0 — 1.3.x and the 1.4.0 release candidates
included — takes two runs.** The first run is the updater already installed: after its
"Proceed?" it replaces only the update tool — `taranac-update.sh` and `lib/`, the previous
updater kept in `.taranac-backup-<time>/` — prints the command to run again and exits with code **75**. Nothing in the running system
changes: the stack, `.env`, `config/` and every other file stay on the old release. The second
run is the new release's updater: it checks the host first, asks "Proceed?" again and updates.
Run the printed command as it is — add `--yes` if you used it; `--allow-out-of-order` comes back
without `--confirm`, so the word is asked again — and keep a bundle given with `--from` (under
`/tmp` it does not survive a reboot) until then. For automation, 75 means "run the same command
again", neither "updated" nor "failed"; any update command printed on this first hop — a cure, a
cluster table's next step — can return 75 the same way. To put the old update tool back after
the first run without updating: `./taranac update --repair --version <current> --no-restart`
(offline: `--from` that release's bundle in place of `--version`) — the files only, no container
is recreated; the `lib/` it leaves is not used by that release and can be deleted, except on an
appliance once its `/usr/local/sbin/taranac-module` links into it.

**Factory reset** (demo stands only) — wipe all data and restore the fresh-install
state: every table is truncated (schema stays at the migration head), the default
seeds are re-applied (settings, RBAC roles, AAA templates + profiles, default
policy), the daemon configs are regenerated, and the admin is recreated from the
`INITIAL_ADMIN_*` values in `.env`. Disabled on production: set `APP_ENV=demo` in
`.env`, then `./taranac up -d` to recreate the api container, before resetting.

```bash
./taranac reset                  # dry run — print the plan, change nothing
./taranac reset --confirm RESET  # perform the factory reset (demo/development only)
```

Options:

| Flag | Effect |
|---|---|
| `--confirm RESET` | Required to actually wipe. Without it, `reset` only prints the plan. |
| `--no-backup` | Skip the automatic pre-reset backup. |
| `--force-prod` | Override the environment guard so reset runs outside `demo`/`development` (e.g. on `production`). Use with extreme care. |

By default a configuration backup is taken **before** the wipe, and the reset is
**aborted** if that backup fails — so you are never left without a safety net.
`--no-backup` removes both the backup and that abort-on-failure guard:

```bash
./taranac reset --confirm RESET --no-backup   # wipe without taking a backup first
```

After a reset, log in as the `INITIAL_ADMIN_USERNAME` from `.env` (you will be asked
to change the password on first login). If `INITIAL_ADMIN_PASSWORD` is unset, a
random password is printed in the api logs (`./taranac logs api`).

`update` works in this order, and the order is what makes a failure safe to re-run:

1. records which image every running container uses (with its digest) into the
   backup directory `.taranac-backup-<time>/images-before.txt`;
2. checks there is room on the disk for the images that are not on the host yet;
3. pulls the new version's images — **without touching `.env`**: the new tag is
   handed to `docker compose` for that one command, and your stack keeps running;
4. compares every pulled image with the list of digests the release ships
   (`IMAGES.lock`, inside the checksum-verified bundle) and stops on any mismatch;
5. only then backs up and swaps the bundle files, leaves your `.env` and `config/`
   untouched (only listing any new settings worth adding) and pins
   `TARANAC_VERSION` in `.env`;
6. restarts the stack (DB migrations run automatically) and reports the update
   complete only when every container runs the new images.

On an HA cluster member the same steps run inside the cluster's order and its
one-member-at-a-time lock, and step 6 is different — see [HA.md §6](HA.md#6-upgrades-under-ha).

If a step fails, the message says what did and did not change. A failure in 1–4
changes nothing but downloaded image layers. Either way, `./taranac update` again
finishes the job: it answers "Already on <version> — nothing to do" only when the
bundle, the pin **and the running containers** all agree, and then it makes no
backup and swaps no files (a container that is stopped is started, nothing is
recreated). Specific version: `./taranac update --version 1.1.0`. Re-apply the
version you already run (new backup, files swapped, stack recreated):
`./taranac update --version <current> --repair`. A damaged or missing `lib/` — or any file a
command finds missing from its bundle — needs the files only:
`./taranac update --repair --version <current> --no-restart` (offline: `--from` this release's
bundle in place of `--version`), which is what such a command prints; no container is
recreated, so it is safe on any member of a cluster (the leader included) and on a collector. An update that finds
the new bundle incomplete changes nothing and prints its own command with `--repair` and the
bundle you gave. `-y` (`--yes`) only answers the "Proceed?" prompt — it never re-applies anything.

TACACS+ accepts only devices in the inventory; a device without an entry of its own is
refused whatever key it uses (the global key is a fallback for inventoried devices). Before
"Proceed?" the updater lists the addresses that logged
in to TACACS+ in the last 30 days without an inventory entry — on an update from a release
that still let them in, these are the devices it locks out: add them to the inventory. It is
a warning, not a stop; the updater also keeps the list in `.taranac-update.log`.

**The first update to a release whose stack network carries IPv6** (from any earlier release)
does three things more, each before anything else is changed, and before its "Proceed?" — on
the first update from a release before 1.4.0, in the second run. A command the update prints
for running it again has the form you ran it in: `--from <the same file>` for an update from a
bundle.

- It checks the host (Docker 28 or newer, IPv6 in the kernel, Docker able to create a network
  with IPv6) and sets `accept_ra=2` where needed — [§1](#ipv6-on-the-host).
- **It looks for inventory entries IPv6 devices match only through the Docker gateway.** Until
  now every IPv6 device reached Taranac from the gateway's address (`10.255.255.225`), so an
  entry covering it — the Docker subnet, a `/8`, `0.0.0.0/0` — matched every IPv6 device, with
  its key. After the update each device arrives with its own address, matches none of those,
  and is refused as unknown. If such entries exist **and the inventory has no IPv6 entry at all**
  (no IPv6 address, prefix or range with TACACS+, RADIUS or NAC on), the update names them and
  stops. Add next to each an IPv6 entry with the same key — the devices' IPv6 addresses or
  prefix, or `::/0` for all of them — and run the update again: with an IPv6 entry in the
  inventory it names those entries once more and goes on. To go on now and add them afterwards
  (IPv6 devices are refused until then): type `CONTINUE` at the prompt, or, without a terminal, run
  `TARANAC_IPV6_OWN_ADDRESS_OK=1 ./taranac update` — the form the refusal prints, which an older
  updater in the first of the two runs passes on too (`--ipv6-own-address-ok` is the same flag).
  `./taranac diagnose` names such entries too: as a finding while IPv6 devices still arrive from
  the gateway (before the update, or with Docker's ip6tables off), afterwards only in `ipv6.txt`.
- **It recreates the stack's Docker network**, which gains its IPv6 subnet: the stack goes down
  and comes up once.

**The first update to 1.4.0 reads your `config/tls` once** ([§6](#6-install-your-trusted-tls-certificate)).
The api (group 999) must be able to read the key files there. When it cannot and the update
does not run as root, the update stops before its "Proceed?", changes nothing, names the files and
prints the one command that fixes them, of the form
`sudo chgrp -R 999 <install dir>/config/tls && sudo chmod -R g+rX <install dir>/config/tls`;
run it, then the update again. Run as root, the update sets the permissions itself, before
it changes anything else, and stops with the same command if they did not take (a network
mount that maps root to nobody does this). Without
this, the node would come up on a temporary self-signed certificate.

**Release candidates** are published as GitHub pre-releases. A plain `./taranac
update` never picks one — it means "the latest stable release". To test a candidate,
name it: `./taranac update --version X.Y.Z-rcN`. A node already on a candidate is
told it is ahead of the latest stable release, not offered a downgrade. A candidate
is for a test installation: it does not update to the final release — install the
final one fresh.

Third-party images (Postgres, and etcd under HA) are pinned by digest in the shipped
compose files, so an update never picks up an upstream tag that moved. If you pull
through a registry mirror, copy the images with a digest-preserving tool
(`docker buildx imagetools create`, `skopeo copy --all`, `crane copy`); a mirror that
re-pushed them has other digests, and `update` refuses them unless you pass
`--skip-image-verify`. `--skip-space-check` overrides the disk check. When updating
FROM a release whose updater does not know these flags yet, set them as
`TARANAC_UPDATE_SKIP_IMAGE_VERIFY=1` / `TARANAC_UPDATE_SKIP_SPACE_CHECK=1` instead.

Once the stack is back up on the new images, `update` removes the image versions it superseded —
otherwise every release would leave a full image set (~4.5 GB) on the disk
forever. It keeps the version you just installed **and the one before it**, so a
rollback never depends on the registry being reachable, and it only ever
considers images under this install's `IMAGE_PREFIX` — anything else running on
the host is left strictly alone. Keep the old versions with
`./taranac update --keep-images`.

The restart also removes the container of any service the version you move to does not have
(`--remove-orphans` — only this stack's containers; volumes stay). That includes a container you
added to the `taranac` compose project yourself — keep your own services in a project of their
own. Going back is carried out by the older release's own updater, and one from 1.3.5 or before
does not do this: if `docker compose` then warns about orphan containers, remove them with
`./taranac up -d --remove-orphans` — after the update has finished on all nodes.

Air-gapped hosts: `version` prints a notice instead of failing. A host with no
internet access is updated from the **offline bundle**, which carries the images too —
§8b. `./taranac update --from taranac-bundle-<ver>.tar.gz` (the plain bundle) still pulls
the images, from `IMAGE_PREFIX` — a registry mirror the host can reach. Either way the
version installed is the one in the bundle's own `VERSION` file, whatever the file is
called — renaming the tarball does not change what it installs.
On an older bundle that has no `update` yet, copy `taranac`, `taranac-update.sh` and
`lib/` from the new bundle once, then it is self-maintaining.

(Take a backup from the in-app Backup & Recovery tools before upgrading.)

---

## 8a. Backup & recovery

Scheduled backups are **on by default** (daily, last 5 archives kept) — tune them
under **System → Backup & Recovery**. An archive is a *configuration* backup: the
database (logs excluded) — the HTTPS certificates of every node included — the
internal CA and certificates, this host's `.env` and compose file, and your
`config/firebase` files. It is encrypted with
`MASTER_KEY`, so a copied archive is useless to anyone without that key — **and to
you as well**, which is why the key belongs somewhere other than this host.

Archives live in the `backups` Docker volume, mounted into the api container at
`/app/backups`, and are downloadable from the UI. To take them off the box with your
own tooling:

```bash
docker run --rm -v taranac_backups:/b -v "$PWD:/out" busybox \
  sh -c 'cp /b/taranac-backup-*.tar /out/'
```

**Copies on a remote storage.** Taranac can copy every archive off the host itself:
create an SFTP, FTP/FTPS, S3 or SMB storage under **Integrations → Remote Storages**
(its Test must pass), then attach it in the **Remote storages** card of
**System → Backup & Recovery** and Save. After every archive — scheduled or *Create
now* — each node puts its archives into
`<storage base path>/backups/<installation id>/<node name>/`, catching up any it
missed while the storage was unreachable, and keeps there the newest *Keep* archives
(empty = the general retention, `0` = never delete there — for a bucket with Object
Lock or its own lifecycle rules). The card shows each node's last upload; a failed one
raises an alert, never fails the backup itself. An attached storage cannot be deleted
until it is detached. The copies are encrypted with `MASTER_KEY` like the archive on
the host — without a copy of the key elsewhere they cannot be restored either.

**Recovery** — from the install directory, giving the archive's path on this host
(it is copied into the `backups` volume), or just its name if it is already there:

```bash
./taranac restore /path/to/taranac-backup-<UTC>.tar   # add --master-key-file <file> if this
                                                      # install runs a different key
```

The key you give is written into `.env`, because the recreated containers take the
key from there. It is given in a file holding only the key (`-` reads it from stdin),
or as `TARANAC_MASTER_KEY` in the environment — never as an argument: the shell
history and `ps` would show it to every user of the host, so `--master-key <key>` is
refused. It verifies the master key against the archive *before* touching anything, overlays
the five values that must survive a rebuild (`MASTER_KEY`, `SECRET_KEY`,
`TARANAC_MFA_API_KEY`, `INTERNAL_API_KEY`, `REPORTS_RENDERER_API_KEY`) onto this
install's `.env`, restores the certificates, loads the database and only then
recreates the stack on the restored key (the api will not start on a database
encrypted with another key). It deliberately does **not** copy the archived `.env` back — the rest of
that file describes the old host.

The HTTPS certificates come back with the database: a node with the same
`TARANAC_NODE_NAME` as in the archive serves its own again once it starts. The restore
says when the archive holds certificates of nodes this install does not have (they are
listed in Settings → General, where they can be deleted) and which restored
certificates have expired since the archive was taken.

**An archive that is only on a remote storage**: copy it from
`<storage base path>/backups/<installation id>/<node name>/` to the new host with your
own client first (Taranac does not download backup archives from storages), then run the
restore above with its path.

**After a restore every attached remote storage is paused.** The restore names them right
after loading the database, and the api raises a *Backup uploads to remote storages are paused*
alert. The archive cannot tell a real recovery from a **restore drill on a second
machine**: both have the original's installation id and its storages, so a drill that
kept uploading would write into the production folder and delete production archives
by retention.
- **Real recovery** (this machine replaces the original): open System → Backup &
  Recovery → Remote storages, switch each storage to *Active*, Save. The next backup
  uploads again — check its status line in the card.
- **Drill** (the original is still running): leave them paused, or detach them. Do
  not switch them on here.

Deploy the same version first: recovery refuses a version or schema mismatch.
**Archives from 1.3.1 and earlier:** deploy the archive's version, copy this release's
whole `lib/` directory into that install directory (beside its `taranac`), and run from
there `bash lib/taranac-restore.sh /path/to/taranac-backup-<UTC>.tar` with the archive's
absolute path (and `--master-key-file <file>` as above) — the script those versions shipped
does not restore the keys. It takes the directory above `lib/` as the install, so it works
on that release's `.env` and stack and runs none of its files. The copied `lib/` can be
deleted afterwards.

Two things an archive does not carry, by design: **MFA enrollments** (the MFA service
has its own database and its own key) and the **Active Directory machine account**
(Samba rotates its password, so a restored one would be a broken trust — re-join the
domain after recovery).

**A restore empties the TACACS+, RADIUS and NAC logs** of the install it runs on. On a
fresh install there is nothing to lose; restoring over a running install, the logs come
back only from the log archive below.

### Log archive

The backup carries no logs. Their off-host copy is the **log archive**: attach one or more
remote storages in the **Archive storages** card of **System → Log Rotation** and Save.
Every closed month of the TACACS+, RADIUS and NAC logs (from the 2nd of the next month)
is then put onto each of them at 02:30, all past months at once right after attaching, into
`<storage base path>/log-archive/<installation id>/`. Nothing is ever deleted there — remove
old archives with your own tooling or the bucket's lifecycle rules, if you want to. While
storages are attached, retention drops a month from the database only once its archive is
verified on **every** attached storage; until then the month stays and the card says why.
Detach all storages and retention works as before.

The archives are encrypted with `MASTER_KEY`, like the backups: **without a copy of the
key they cannot be loaded back**, and only the key this install runs now can load them.

**To load a month back** (you need the *settings edit* right and the *test* right on
remote storages, and the storage account must be allowed to **read** — the storage's Test
does not check that):

1. **System → Log Rotation → Load back…**, pick the storage. Any storage can be read, not
   only an attached one.
2. Pick the archive of the table and month. A month that still has rows in the database
   cannot be loaded; the list says so.
3. Read the check: what blocks the load (another key, a column the table now requires,
   not enough disk space) or what it will change (columns skipped or defaulted, references
   to deleted devices and users set to empty — their names stay in the text columns).
4. Set how many days to keep the month (default 7) and **Load**. The card shows the load
   step by step. The logs stay writable meanwhile.

When the days are over, retention drops the month again at its next run, without
uploading it again.

An archive from **another installation** is loaded by copying its two files
(`<name>.csv.gz.enc` and `<name>.manifest.json`) into this installation's folder on the
storage first — and only if it was written under this install's `MASTER_KEY`.

---

## 8b. Offline installation and update

For a host with no internet access: one file, `taranac-offline-<ver>.tar.gz`, carries the
release bundle and every image the release runs. It is made on another machine that has
internet access, copied over, and installs or updates the host without any download. The
images are checked against the release's `IMAGES.lock` before anything is started, exactly
as pulled ones are.

Both machines need Docker's **containerd image store** (below). On the classic store
the file is refused before anything changes.

### Prepare the offline bundle

On any Linux machine with **Docker 28.0 or newer, the containerd image store and
internet access** — Taranac need not be installed there. The command comes with any release
bundle from 1.4.1 on; unpack one and run:

```bash
tar xzf taranac-bundle.tar.gz && cd taranac
sudo bash bootstrap.sh                        # Docker, when the machine has none; then log in again
./taranac offline-prepare                     # the latest release
./taranac offline-prepare --version <ver>     # a named release; either takes --out <dir>
```

It downloads the bundle of that release (checked against its `SHA256SUMS`), pulls every
image the release runs (by digest), saves them, and writes `taranac-offline-<ver>.tar.gz`
(about 2 GB) into the current directory, or `--out <dir>`. It needs about 5 GB free there
while it packs. The images it pulled leave Docker again once they are in the file; those
that were on the machine before stay. Releases before 1.4.1 have no offline mode and are
refused.

The images are named under the bundle's `IMAGE_PREFIX` (`ghcr.io/taranaclabs/taranac`). A
host that reads its images from another prefix (a registry mirror) refuses the file —
set `IMAGE_PREFIX` back in its `.env`, or keep updating it from the mirror.

### Install from it

Copy the file to the new host, then:

```bash
tar xzf taranac-offline-<ver>.tar.gz && cd taranac
./install.sh
```

`install.sh` finds `images.tar` beside itself: it loads the images instead of pulling them,
checks them, and removes `images.tar` once they are loaded (so a later `./install.sh` does
not load these images again over a newer release). Everything else is §4.

### Update from it

Copy the file to the host and run, in the installed directory:

```bash
./taranac update --from <path>/taranac-offline-<ver>.tar.gz
```

The images are loaded from the file instead of pulled; nothing is downloaded.

- **From 1.3.x or 1.4.0** the first run is made by the installed, older updater: it unpacks
  the whole file into `/tmp`, so it needs about **2.5 GB free in `/tmp`** — on Ubuntu 25.10
  and later `/tmp` is in RAM. Short of that it stops with "Could not unpack … not a gzip
  tarball, or a damaged one" (the file is fine); point it elsewhere:
  `TMPDIR=/var/tmp ./taranac update --from …`.
- **From 1.3.x** the update takes two runs of the same command (§8: the first one refreshes
  only the update tool and stops with exit code 75).
- **A cluster:** the same file goes to every node; run the same command on each, in the
  order HA.md §6 gives (replicas, the leader, the witness last). Each node checks its image
  store before it changes anything.
- **A standalone collector or captive portal** takes the same file, after its core is
  updated. First refresh the host's bundle files with the same `./taranac update --from …`
  (it leaves the collector's and the portal's containers alone and prints the next command),
  then:

  ```bash
  ./collector-join.sh --update --from <path>/taranac-offline-<ver>.tar.gz
  ./taranac captive-portal update --from <path>/taranac-offline-<ver>.tar.gz
  ```

  Only its own images are kept (a witness, too, keeps only its etcd and etcd agent),
  checked against the release's `IMAGES.lock`; the file must
  be of the version the core runs. `docker load` takes every image of the release first, so
  the host needs about four times the file's size free while it loads.

### The containerd image store

On the classic image store (`overlay2`), images loaded with `docker load` lose the registry
digests they are checked by, and Postgres, pinned by digest, would still be fetched from the
registry. So the offline bundle needs the containerd image store, on the machine that
prepares it and on the server.

Docker 29.0 and later use it on fresh installations (`bootstrap.sh` and the appliance
install such a Docker). A Docker installed before 29.0 and upgraded keeps the classic
store. Check:

```bash
docker info -f '{{ .DriverStatus }}'        # [[driver-type io.containerd.snapshotter.v1]] = containerd
```

To switch it on, put this into `/etc/docker/daemon.json` (merged with what is there
already) and restart Docker:

```json
{
  "features": {
    "containerd-snapshotter": true
  }
}
```

```bash
sudo systemctl restart docker
```

Switching hides every image and container made on the classic store; they stay on disk
and come back if the feature is switched off again. On an installed node the stack
therefore stops with the switch: make it right before that node's offline update (above),
which loads the images and starts the stack again. Under HA, one node at a time, in the
cluster's order.

---

## 9. High Availability (Pro)

Run Taranac as a 2–4 node cluster — one read-write primary plus read-only
replicas, with automatic failover, where authentication keeps serving on every
node even while a failover happens. HA is a Pro feature (it needs an HA license)
and is layered on top of an existing single-node install with three
`./taranac cluster` commands — `init`, `add-witness`, `add-node`.

**The full deploy + operate runbook is [HA.md](HA.md).** Start there before
touching any HA setting.

---

## 10. (Optional) A captive portal on its own host

Guest / BYOD onboarding for a Registration VLAN can run on a separate host — a
DMZ box or a branch server — instead of the portal container on this node. That
host holds no database; it serves the portal and reaches this core for the guest
API and a heartbeat.

This bundle is the whole client side: copy it to the portal host. On this core,
create the portal under **NAC → Captive Portals**, then **Deployment → Generate
Token** — the tab prints the command with this core's address already filled
in, and the token beside it:

```bash
./taranac captive-portal join --core https://taranac.example.com
```

The command asks for the token at a prompt that does not echo. It is never an
argument: an argument sits in the shell history and is readable in `ps` by every
user of the host, and this token is the portal's standing credential. Without a
terminal, pass `--token-file <path>` (`-` reads stdin) or set
`TARANAC_PORTAL_TOKEN` in the environment.

`lib/portal-join.sh` is what actually runs, and can still be called directly
(`bash lib/portal-join.sh …`); the wrapper exists so that one name covers the install and
everything after it, and so the portal's directory never has to be typed. That
last part is not cosmetic: the directory the installer sits in also holds this
product's own `docker-compose.yml`, so a bare `docker compose ps` there reports
on the wrong stack instead of saying anything is wrong.

Nothing else moves by hand. The host establishes trust in this core (by default
it pins the certificate presented on first contact and accepts only that one
afterwards), fetches **its own** deployment bundle over HTTPS with the token,
unpacks it and starts the container — then waits for the first accepted heartbeat
before reporting success. The **Download Bundle** button on the same tab is the
offline path, for a host with no route here at install time.

The address you give `--core` must appear in this node's certificate SAN — the
portal's nginx verifies the upstream name (step 6). If this core's certificate is
ever legitimately replaced, the portal refuses the new one and names both
fingerprints; re-pin with `./taranac captive-portal reset-trust`.

---

## Troubleshooting

- **A service shows `unhealthy` in `./taranac ps`** — check its logs:
  `./taranac logs --tail=100 <service>`.
- **Browser keeps warning after step 6** — open **Settings → General → HTTPS
  certificates** (or `./taranac tls show`): the slot says whether the node serves the
  certificate you installed, and the check names every address it does not cover. Served
  but still warned about: the chain is incomplete, or the browser does not trust its CA.
  Not served: `./taranac logs edge` on that node.
- **`docker ps` needs sudo** — you didn't start a new login shell after
  `bootstrap.sh`; log out/in or run `newgrp docker`.
- **IPv6 devices are logged or refused with the Docker gateway's address** — run
  `./taranac diagnose`; its `ipv6.txt` shows Docker's version, whether its ip6tables is on, the
  daemons' IPv6 listeners and IPv6 DNAT per published port (the DNAT part needs root or `sudo`),
  and `accept_ra`.
