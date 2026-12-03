#!/usr/bin/env bash
# =============================================================================
# Taranac installer
#
# First run:   generates every secret, asks for your domain + admin details,
#              writes .env, pulls the images and starts the stack.
# Later runs:  detects an existing .env, NEVER regenerates secrets (changing
#              MASTER_KEY would brick all stored secrets), just pulls + restarts
#              — i.e. this same script is also the upgrade command. On a converted
#              HA node it merges the Patroni overlay automatically (never base-only).
# --no-start:  write/refresh .env but do NOT start the stack — use this to prepare a
#              node that will JOIN an HA cluster (then copy the HA block + ha-join.sh).
# --ipv6-own-address-ok:  on an upgrade, go on although inventory entries that matched
#              IPv6 devices through the Docker gateway stop matching them (it names them
#              and refuses without this).
#
# Offline:    unpacked from taranac-offline-<ver>.tar.gz (./taranac offline-prepare), the
#              images lie beside this script in images.tar: they are loaded instead of
#              pulled, checked against IMAGES.lock, and images.tar is removed once they
#              are in Docker. Needs Docker's containerd image store.
#
# Requires: docker (with the compose plugin), openssl.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${SCRIPT_DIR}/lib"
cd "${SCRIPT_DIR}"
# The tools the documents and messages name as ./lib/<x> (and ./taranac itself) run by
# their exec bit, which a copy through zip or scp without modes loses. The code never
# needs it — lib/ is run through its interpreter — so this is for the operator's hand,
# the same as the updater does after its swap.
chmod +x "${SCRIPT_DIR}/taranac" "${SCRIPT_DIR}"/*.sh "${LIB}"/*.sh "${LIB}"/*.py 2>/dev/null || true

ENV_FILE="${SCRIPT_DIR}/.env"
COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
COMPOSE_HA_FILE="${SCRIPT_DIR}/docker-compose.ha.yml"
COMPOSE_ARGS=(-f "${COMPOSE_FILE}")

c_bold=$'\033[1m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'; c_reset=$'\033[0m'
info()  { printf '%s\n' "${c_bold}==>${c_reset} $*"; }
ok()    { printf '%s\n' "${c_green}✓${c_reset} $*"; }
warn()  { printf '%s\n' "${c_yellow}!${c_reset} $*"; }
die()   { printf '%s\n' "${c_red}✗ $*${c_reset}" >&2; exit 1; }

# ── Arguments (parsed BEFORE the prerequisite checks so `--help` works even on a
# box without docker yet) ─────────────────────────────────────────────
# --no-start: write/refresh configuration but do NOT pull or start the stack. Used to
# prepare a node that will JOIN an HA cluster — ha-join.sh needs a configured .env AND
# an EMPTY data volume, so the node must not first come up as a standalone primary
# (which would initialise the volume and trip ha-join's empty-volume guard).
NO_START=0
for arg in "$@"; do
  case "$arg" in
    --no-start)   NO_START=1 ;;
    # On an upgrade: go on although inventory entries that matched IPv6 devices through
    # the Docker gateway stop matching them (host-checks.sh, hc_inventory_gate).
    --ipv6-own-address-ok) export TARANAC_IPV6_OWN_ADDRESS_OK=1 ;;
    -h|--help)    sed -n '2,16p' "$0"; exit 0 ;;
    *)            die "unknown argument: ${arg} (supported: --no-start, --ipv6-own-address-ok)" ;;
  esac
done

# ── Prerequisites ────────────────────────────────────────────────────
command -v docker  >/dev/null 2>&1 || die "docker is not installed. Run:  sudo bash bootstrap.sh"
command -v openssl >/dev/null 2>&1 || die "openssl is not installed. Run:  sudo bash bootstrap.sh"
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is not available. Run:  sudo bash bootstrap.sh"

# `docker` on PATH does NOT prove this shell can reach the daemon. The #1 first-run
# failure: bootstrap.sh added the user to the `docker` group, but group membership only
# applies to a NEW login shell — so in the SAME shell every docker call fails with a
# permission-denied on /var/run/docker.sock. Detect that exact case and give the one
# instruction that fixes it, instead of dying midway with a cryptic socket error.
if ! docker version >/dev/null 2>&1; then
    in_group_db=0    # docker is in the user's groups per the group database (after re-login)
    in_group_now=0   # docker is in THIS shell's active groups (usable right now)
    if id -nG "$(id -un)" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then in_group_db=1; fi
    if id -nG          2>/dev/null | tr ' ' '\n' | grep -qx docker; then in_group_now=1; fi

    if [ "$(id -u)" -ne 0 ] && [ "${in_group_db}" -eq 1 ] && [ "${in_group_now}" -eq 0 ]; then
        printf '%s\n' "${c_red}${c_bold}╔══════════════════════════════════════════════════════════════════╗${c_reset}" >&2
        printf '%s\n' "${c_red}${c_bold}║  STOP — you need to start a new login session first.              ║${c_reset}" >&2
        printf '%s\n' "${c_red}${c_bold}╚══════════════════════════════════════════════════════════════════╝${c_reset}" >&2
        printf '%s\n' "  You ARE in the 'docker' group, but THIS terminal hasn't picked it" >&2
        printf '%s\n' "  up yet — group membership only applies to a NEW login session." >&2
        printf '%s\n' "" >&2
        printf '%s\n' "  Do ONE of these, then run  ./install.sh  again:" >&2
        printf '%s\n' "     ${c_bold}• log out and log back in${c_reset}, or" >&2
        printf '%s\n' "     ${c_bold}• run:   newgrp docker${c_reset}" >&2
        exit 1
    fi
    die "Cannot reach the Docker daemon. Make sure it is installed and running, and that
   your user may access it:  sudo bash bootstrap.sh"
fi

# ── An offline bundle: the images lie beside this script (images.tar) ──────────
# Loaded instead of pulled (pull_images). What the host must be for that is asked here,
# before anything is written: Docker's containerd image store (lib/offline-images.sh
# says why), the release's IMAGE_PREFIX — the name the images were saved under — and
# IMAGES.lock, without which nothing could be checked.
OFFLINE_TAR=""
if [ -f "${SCRIPT_DIR}/images.tar" ]; then
    OFFLINE_TAR="${SCRIPT_DIR}/images.tar"
    [ -f "${LIB}/offline-images.sh" ] || die "lib/offline-images.sh is missing from this bundle — unpack the offline bundle again. Nothing was changed."
    # shellcheck source=lib/offline-images.sh
    . "${LIB}/offline-images.sh"
    offline_require_containerd || exit 1
    [ -f "${SCRIPT_DIR}/IMAGES.lock" ] || die "This offline bundle carries no IMAGES.lock, so its images cannot be checked. Nothing was changed.
   Make it again with  ./taranac offline-prepare --version <ver>."
    if [ -f "${ENV_FILE}" ]; then
        offline_host_prefix="$(sed -n -E 's/^[[:space:]]*(export[[:space:]]+)?IMAGE_PREFIX[[:space:]]*=[[:space:]]*//p' "${ENV_FILE}" | tail -1 | tr -d "\"'[:space:]")"
        offline_require_prefix "${SCRIPT_DIR}" "${offline_host_prefix}" IMAGE_PREFIX "${ENV_FILE}" || exit 1
    else
        # A new host reads its images under the name they were saved with, unless the
        # operator set IMAGE_PREFIX: the bundle's prefix, not the public default below.
        IMAGE_PREFIX="${IMAGE_PREFIX:-$(offline_bundle_prefix "${SCRIPT_DIR}")}"
        offline_require_prefix "${SCRIPT_DIR}" "${IMAGE_PREFIX}" IMAGE_PREFIX "the environment of ./install.sh" || exit 1
    fi
fi

# A bundle unpacked over a flat install (1.4.0-rc4 or before) leaves that release's
# copies of every script that now lives in lib/ at the root, beside lib/. Nothing
# reads them; they are moved into a backup the way `./taranac update` moves them
# (lib/bundle-layout.sh: only when the root and lib/ are this one release, and never
# the script a running finisher container still executes). A fresh install has none.
# After the daemon check: whether a finisher still runs is asked of Docker. Before the
# host checks, on purpose: a refusal below says "Nothing was changed" of the system and
# its configuration, and these are copies nothing reads, kept whole in the backup.
if [ -f "${LIB}/bundle-layout.sh" ]; then
    # shellcheck source=lib/bundle-layout.sh
    . "${LIB}/bundle-layout.sh"
    bundle_retire_moved "${SCRIPT_DIR}" "${LIB}" "${SCRIPT_DIR}/.taranac-backup-$(date +%Y%m%d-%H%M%S 2>/dev/null || echo manual)"
fi

# What the stack needs from this host, asked before anything is written or started
# (host-checks.sh): Docker 28.0 or newer and a kernel with IPv6 are refusals; Docker's
# ip6tables turned off is a warning; an interface that takes its IPv6 address or route from router
# advertisements gets accept_ra=2, which the stack's IPv6 network would otherwise
# silence. Each says what it found and what to do. The refusals here; the warning and
# the accept_ra change (host_prepare) once every refusal has been asked — on an upgrade
# the inventory gate below is one, and its "Nothing was changed" must be true.
if [ -f "${LIB}/host-checks.sh" ]; then
    # shellcheck source=host-checks.sh
    . "${LIB}/host-checks.sh"
    hc_require install || exit 1
    # The DMZ relay's host port: a port, and free (the edge publishes it always).
    if type hc_relay_port >/dev/null 2>&1; then hc_relay_port "${ENV_FILE}" "./install.sh" || exit 1; fi
fi
host_prepare() {
    type hc_prepare >/dev/null 2>&1 || return 0
    hc_prepare || exit 1
    # The checks are silent on success; this one line says what they found and changed.
    type hc_summary >/dev/null 2>&1 && ok "$(hc_summary)"
    return 0
}

# Merge the HA overlay when this node is configured for HA. install.sh is also the
# documented UPGRADE command, so on a converted node it must NOT bring the stack up on
# the base compose alone: that starts a 2nd writable postgres on the Patroni-managed
# PGDATA → split-brain / data loss. Mirrors ./taranac + taranac-update.sh (ha.md §13 A).
# Detection fails TOWARD the overlay: the explicit TARANAC_HA=1 marker (written by
# ha-convert.sh / ha-join.sh) is authoritative; ANY uncommented non-empty DB_HOSTS is
# the defense-in-depth fallback (robust to `export `/spaces/quotes; value not parsed).
ha_is_configured() {  # $1 = path to .env; 0 = HA, 1 = standalone
    local env="$1"
    [ -f "${env}" ] || return 1
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?TARANAC_HA[[:space:]]*=[[:space:]]*"?1"?[[:space:]]*$' "${env}"; then
        return 0
    fi
    if grep -Eiq '^[[:space:]]*(export[[:space:]]+)?DB_HOSTS[[:space:]]*=[[:space:]]*"?[^"[:space:]#]' "${env}"; then
        return 0
    fi
    return 1
}

resolve_compose_files() {
    ha_is_configured "${ENV_FILE}" || return 0    # standalone → base compose only
    [ -f "${COMPOSE_HA_FILE}" ] || die "HA is configured in .env but docker-compose.ha.yml is missing — refusing to (re)start on the base compose alone (under HA that starts a 2nd writable Postgres on the Patroni data dir → split-brain). Restore the overlay from the bundle."
    COMPOSE_ARGS=(-f "${COMPOSE_FILE}" -f "${COMPOSE_HA_FILE}")
    warn "HA node detected — using the Patroni overlay. Upgrade ONE node at a time (replicas first, primary last); back up first. (HA.md §6)"
}

compose() { docker compose --env-file "${ENV_FILE}" "${COMPOSE_ARGS[@]}" "$@"; }

# ── Secret generators ────────────────────────────────────────────────
# URL-safe (hex) — used inside connection strings.
gen_hex()    { openssl rand -hex "${1:-32}"; }
# Fernet key — urlsafe base64 of 32 random bytes (matches Fernet.generate_key()).
gen_fernet() { openssl rand -base64 32 | tr '+/' '-_'; }
# Strong admin password guaranteed to satisfy complexity (upper/lower/digit/symbol).
gen_password() { printf '%sAa1!' "$(openssl rand -base64 12 | tr -d '/+=')"; }

# Declarative registry of auto-generated secrets + an idempotent, forward-only
# reconciler, shared with taranac-update.sh so a new secret is added in exactly
# one place and backfilled on every install/upgrade path. Sourced AFTER the
# generators above so its guarded gen_hex defers to this file's definition.
# shellcheck source=/dev/null
. "${LIB}/env-secrets.sh"

# config/ and config/tls must be searchable by the api (uid/gid 999, "others" to the
# operator's directories): it reads config/ through the ./config mount, and on its first
# 1.4.0 start it imports config/tls once. The bundle ships both as directories, and an
# archive unpacked under umask 027 leaves them 0750 — the import then stays at
# legacy_unreadable on every start. Search only (a+x, the cure the updater's
# hc_legacy_tls_readable prints for config/): listing and the files inside stay as they
# are; secure_host_config grants the files to group 999.
config_traversable() {  # <config dir>
    local d
    for d in "$1" "$1/tls"; do
        [ -d "${d}" ] && chmod a+x "${d}" 2>/dev/null || true
    done
}

# ── Upgrade path: .env already present ───────────────────────────────
# SKIP_PULL=1 — use images already present locally (offline/air-gapped installs,
# or testing freshly-built images before they are published).
pull_images() {
    if [ -n "${OFFLINE_TAR}" ]; then
        load_offline_images
    elif [ "${SKIP_PULL:-0}" = "1" ]; then
        warn "SKIP_PULL=1 — using local images, not pulling."
    else
        info "Pulling images..."
        compose pull
        keep_pinned_tags
    fi
}

# The offline bundle's images: loaded, held to IMAGES.lock (the updater's check,
# lib/offline-images.sh), their files read against their layers (image-verify.py, as
# the updater does), and images.tar removed — left here, a later ./install.sh would
# load these images again over a newer release. Kept on any refusal, for the re-run.
load_offline_images() {
    local wanted rc=0
    offline_load_images "${OFFLINE_TAR}" \
        || die "Could not load the images from ${OFFLINE_TAR} (the docker error is above). It is kept; run ./install.sh again once that is fixed."
    wanted="$(compose config --images 2>/dev/null | awk 'NF { print $1 "\t" $1 }')"
    [ -n "${wanted}" ] || die "Could not list the images of the compose files, so they cannot be checked against IMAGES.lock. Nothing was started."
    verify_pulled_images "${SCRIPT_DIR}/IMAGES.lock" "$(offline_bundle_prefix "${SCRIPT_DIR}")" "${wanted}" \
        || die "Refusing to start images that are not the release's. Nothing was started; ${OFFLINE_TAR} is kept.
   The offline bundle holds other images than its IMAGES.lock lists (made from another bundle, or
   altered). Make it again with  ./taranac offline-prepare --version <ver>."
    if command -v python3 >/dev/null 2>&1 && [ -f "${LIB}/image-verify.py" ]; then
        info "Checking the files of the images against their layers (a few minutes) ..."
        # shellcheck disable=SC2046  # one image per word
        python3 "${LIB}/image-verify.py" --repair $(printf '%s\n' "${wanted}" | cut -f2 | sort -u) >/dev/null || rc=$?
        case "${rc}" in
            0) ok "The files of the images match their layers." ;;
            1) die "An image is damaged on this host and could not be cured (above: which file, and the cure). Nothing was started." ;;
            *) warn "Some images could not be read for the file check (above) — they were NOT checked." ;;
        esac
    else
        warn "The images' files were NOT checked (python3 or lib/image-verify.py is missing here)."
    fi
    keep_pinned_tags
    rm -f -- "${OFFLINE_TAR}" "${SCRIPT_DIR}/OFFLINE"
    ok "Removed images.tar: its images are loaded (a later ./install.sh would otherwise load them again)."
}

# The release pins third-party images by digest (postgres:16-alpine@sha256:…), and an
# image pulled that way is stored WITHOUT its tag. The HA and diagnostic scripts start
# their one-shot probes by the tag (docker run postgres:16-alpine …), so point the tag at
# the pinned content — what the old floating-tag pull used to leave behind. Best-effort.
keep_pinned_tags() {
    local ref name_tag last
    compose config --images 2>/dev/null | while IFS= read -r ref; do
        case "${ref}" in *@sha256:*) ;; *) continue ;; esac
        name_tag="${ref%@*}"; last="${name_tag##*/}"
        case "${last}" in *:*) ;; *) continue ;; esac
        docker tag "${name_tag%:*}@${ref##*@}" "${name_tag}" >/dev/null 2>&1 || true
    done || true
}

# ── Hosts this script must not (re)install ───────────────────────────
# Each refusal below replaced a repair that had to be done by hand afterwards.
env_has() { [ -f "${ENV_FILE}" ] && grep -Eq "^[[:space:]]*(export[[:space:]]+)?($1)[[:space:]]*=[[:space:]]*\"?[^\"[:space:]#]" "${ENV_FILE}"; }
# The witness marker outranks IMAGE_PREFIX (a node's mirror line copied here is not a
# product); only a product secret beside it does not. Same order as taranac-update.sh.
if [ -f "${ENV_FILE}" ] && ! env_has 'SECRET_KEY|MASTER_KEY|MASTER_KEY_FILE|POSTGRES_PASSWORD' \
   && { grep -Eq '^[[:space:]]*TARANAC_ROLE[[:space:]]*=[[:space:]]*"?witness' "${ENV_FILE}" \
        || { ! env_has IMAGE_PREFIX && env_has ETCD_NAME && env_has ETCD_INITIAL_CLUSTER; }; }; then
    die "This host is the cluster's WITNESS (etcd only) — install.sh installs the full product
   and would start it here, next to the arbiter. Nothing was changed.
   To update the witness:   ./taranac update
   To see it:               ./taranac ps"
fi
if [ -f "${ENV_FILE}" ] && [ "${NO_START}" != "1" ] && ha_is_configured "${ENV_FILE}"; then
    die "This node is part of an HA cluster. Re-running install.sh pulls and restarts it outside
   the cluster's update order and its update lock. Nothing was changed.
   To update it:            ./taranac update      (one node at a time — it says which is next)
   To (re)start it:         ./taranac up -d"
fi
# A database left behind by an earlier installation of THIS host. A first run would
# generate a NEW master key, which cannot decrypt a single secret in it; and if it was
# a cluster member's (its etcd state is still here), a plain Postgres would come up
# writable on Patroni's data — a second copy of the cluster's data, diverging.
if [ ! -f "${ENV_FILE}" ] && { docker volume inspect taranac_pg_data >/dev/null 2>&1 \
                               || docker volume inspect taranac_etcd_data >/dev/null 2>&1; }; then
    was_ha=""; docker volume inspect taranac_etcd_data >/dev/null 2>&1 && was_ha=1
    die "This host already holds a Taranac database (docker volume taranac_pg_data)${was_ha:+, and the etcd
   state of an HA cluster member (taranac_etcd_data)}, but this directory has no .env. Nothing was changed.
   A fresh install would generate a NEW master key that cannot read that database's secrets${was_ha:+,
   and would start the Patroni data as a second, writable copy of the cluster}.
   · Put the .env of that installation back here (a copy of it, or .env.bak-* / .taranac-backup-*/.env)
     and start it:   ./taranac up -d
   · With that .env back, a backup archive can be restored on top:   ./taranac restore <archive>
   · Only if that data is truly unwanted: remove the volumes yourself, then run ./install.sh again:
       docker volume rm taranac_pg_data taranac_etcd_data"
fi
# A standalone .env on a host that still holds a cluster member's etcd state: the HA
# lines were removed by hand. Restarting it would put a plain, writable Postgres on
# Patroni's data. (ha-deconvert and detach remove that state, so it is never left by them.)
if [ -f "${ENV_FILE}" ] && ! ha_is_configured "${ENV_FILE}" && docker volume inspect taranac_etcd_data >/dev/null 2>&1; then
    die "This .env is standalone, but this host still holds an HA cluster member's etcd state
   (docker volume taranac_etcd_data): its database is Patroni's. Started standalone it would be a
   second, writable copy of the cluster's data. Nothing was changed.
   · Still a member: put the HA lines back into .env (TARANAC_HA=1 and the cluster keys, from
     .env.bak-* or .taranac-backup-*/.env), then:   ./taranac up -d
   · Leaving the cluster: on a database node   ./taranac cluster remove-node --node <this node>
     — or, if this is the last one, put the HA lines back and run   ./ha-deconvert.sh"
fi

if [ -f "${ENV_FILE}" ]; then
    warn ".env already exists — treating this as an upgrade/restart."
    warn "Secrets (including MASTER_KEY) are left untouched."
    # Before anything is written, pulled or restarted: inventory entries that match every
    # IPv6 device through the Docker gateway today match none once the stack network
    # carries IPv6 (host-checks.sh) — the same refusal the updater makes.
    if [ "${NO_START}" != "1" ] && type hc_inventory_gate >/dev/null 2>&1; then
        hc_inventory_gate taranac-api taranac_default "./install.sh" "./install.sh --ipv6-own-address-ok" || exit 1
    fi
    # TACACS+ addresses that logged in without an inventory entry: refused from now on
    # (a warning, host-checks.sh — the same one the updater gives).
    if [ "${NO_START}" != "1" ] && type hc_world_logins >/dev/null 2>&1; then
        hc_world_logins taranac-api taranac_default
    fi
    host_prepare
    # Backfill any auto-generated secret a newer bundle introduced (never touches
    # existing keys). Idempotent — a no-op when the .env is already current.
    reconcile_env_secrets "${ENV_FILE}"
    # Repair the mode/group of an .env written by an older bundle (pre-1.2.3 ones
    # left it 0600 operator-owned → the api could not read it for backups).
    secure_env_file "${ENV_FILE}"
    # Same repair one directory over: config/firebase and the HA config/etcd-ca are
    # written 0600 and were never granted to the api's group, so the archive silently
    # skipped them (found on a customer's 1.2.7 HA deployment). config/tls too: no
    # longer archived, but the api imports it once on its first 1.4.0 start.
    config_traversable "${SCRIPT_DIR}/config"
    secure_host_config "${SCRIPT_DIR}/config"
    # On an appliance issued before 1.4.0: its module installer becomes a link to this
    # bundle's lib/taranac-module.sh (lib/bundle-layout.sh) — or the command is printed.
    if type bundle_link_appliance_module >/dev/null 2>&1; then bundle_link_appliance_module "${SCRIPT_DIR}" 0 || true; fi
    resolve_compose_files          # merges the HA overlay on a converted node (or dies if missing)
    if [ "${NO_START}" = "1" ]; then
        ok "--no-start: configuration left in place; stack NOT pulled or restarted."
        exit 0
    fi
    pull_images
    # A network whose address plan the compose files changed (the IPv6 subnet, the /27)
    # is replaced first, or the recreate reattaches the containers without their fixed
    # addresses (stack-network.sh, shared with the updater).
    if [ -f "${LIB}/stack-network.sh" ]; then
        # shellcheck source=stack-network.sh
        . "${LIB}/stack-network.sh"
        stack_network_reconcile "${ENV_FILE}" "" "${COMPOSE_ARGS[@]}" \
            || die "Could not take the stack down to replace its Docker network (its address plan changed).
   The data volumes are untouched. Run  ./taranac down , then  ./install.sh  again."
    fi
    info "Starting stack..."
    # --remove-orphans: a bundle without a service the previous one had (a rollback)
    # must not leave its container running — the same rule as the updater's restart.
    # Safe because COMPOSE_ARGS is the full set here (resolve_compose_files above).
    compose up -d --remove-orphans
    ok "Done. Stack is up."
    exit 0
fi

# ── First run: gather input ──────────────────────────────────────────
host_prepare
info "First-time install. Let's configure Taranac."
echo

# Each value may be pre-seeded via the environment for a NON-INTERACTIVE install
# (the OVA first-boot wizard, CI, automation); when unset it falls back to an
# interactive prompt. Same override pattern as IMAGE_PREFIX / TARANAC_VERSION below.
if [ -z "${TARANAC_DOMAIN:-}" ]; then
    read -rp "Primary domain for the admin UI [taranac.example.com]: " TARANAC_DOMAIN
    TARANAC_DOMAIN="${TARANAC_DOMAIN:-taranac.example.com}"
fi

# Additional certificate addresses are NOT prompted for. A node is often reached
# by more than one address, and both belong in the certificate — but that is a
# thing to arrange once the product is up, not a question to answer before it has
# ever run.
#
# Nothing depends on the answer at install time. The certificate this generates is
# self-signed, so a browser warns whatever addresses it covers, and the two things
# that verify it — a standalone collector and a DMZ portal — pin the certificate
# they are shown rather than matching a name against a list. So the prompt bought
# no working behaviour and cost every installer a question about TLS before they
# had seen the UI.
#
# It also blocked the appliance outright: the first-boot wizard passes its answers
# through the environment, an unanswered one arrives EMPTY, and the guard below
# reads empty as "not set" — so the installer sat waiting on a hidden prompt behind
# the wizard's own dialog while the operator waited for the stack to come up.
#
# To widen it afterwards: set TARANAC_EXTRA_ADDRESSES in .env and `./taranac up -d
# edge api`, or install a real certificate in Settings → General (from the console:
# `./taranac tls install`). Both are documented in INSTALL.md.
TARANAC_EXTRA_ADDRESSES="${TARANAC_EXTRA_ADDRESSES:-}"

if [ -z "${INITIAL_ADMIN_USERNAME:-}" ]; then
    read -rp "Initial admin username [admin]: " INITIAL_ADMIN_USERNAME
    INITIAL_ADMIN_USERNAME="${INITIAL_ADMIN_USERNAME:-admin}"
fi

if [ -z "${INITIAL_ADMIN_EMAIL:-}" ]; then
    read -rp "Initial admin email [admin@${TARANAC_DOMAIN}]: " INITIAL_ADMIN_EMAIL
    INITIAL_ADMIN_EMAIL="${INITIAL_ADMIN_EMAIL:-admin@${TARANAC_DOMAIN}}"
fi

# Registry, image tag and the optional MFA-push domain are NOT prompted — they are
# bundle properties, not operator choices, and prompting for them is how the tag
# drifted from the shipped images. The version is read from the bundle's VERSION
# file (the single source of truth, stamped at release time); the registry defaults
# to the public one. All three remain overridable via the environment for mirrors /
# air-gapped installs (e.g. IMAGE_PREFIX=registry.local/taranac ./install.sh).
IMAGE_PREFIX="${IMAGE_PREFIX:-ghcr.io/taranaclabs/taranac}"
TARANAC_MFA_DOMAIN="${TARANAC_MFA_DOMAIN:-}"
if [ -z "${TARANAC_VERSION:-}" ]; then
    [ -f "${SCRIPT_DIR}/VERSION" ] || die "VERSION file is missing from the bundle — cannot determine which image tag to install. Re-extract a complete bundle."
    TARANAC_VERSION="$(head -1 "${SCRIPT_DIR}/VERSION" | tr -d '[:space:]')"
    [ -n "${TARANAC_VERSION}" ] || die "VERSION file is empty — cannot determine which image tag to install."
fi
info "Installing Taranac ${c_bold}${TARANAC_VERSION}${c_reset} from ${IMAGE_PREFIX}"

# ── Generate secrets ─────────────────────────────────────────────────
info "Generating secrets..."
POSTGRES_PASSWORD="$(gen_hex 24)"
# Generated even on a single node so a later convert-to-HA already has a strong
# replicator password (the replicator role is created on first init; ha.md §6.7).
POSTGRES_REPLICATION_PASSWORD="$(gen_hex 24)"
# Patroni's REST API credential. Generated even on a single node (which runs no Patroni
# at all) for the same reason as the replicator password above: a later convert-to-HA
# then already has it, and the HA node refuses to start without one. It must be IDENTICAL
# cluster-wide — ha-join.sh fetches the seed's value with the rest of the cluster config,
# so this generated value only ever survives on the FIRST node.
PATRONI_REST_PASSWORD="$(gen_hex 24)"
SECRET_KEY="$(gen_hex 48)"
MASTER_KEY="$(gen_fernet)"
INTERNAL_API_KEY="$(gen_hex 32)"
TARANAC_MFA_API_KEY="$(gen_hex 32)"
INITIAL_ADMIN_PASSWORD="$(gen_password)"
ok "Secrets generated."

# ── Derive addressing ────────────────────────────────────────────────
CORS_ORIGINS="[\"https://${TARANAC_DOMAIN}\"]"
if [ -n "${TARANAC_MFA_DOMAIN}" ]; then
    MFA_PUSH_URL="https://${TARANAC_MFA_DOMAIN}/ttype/push"
else
    MFA_PUSH_URL="https://${TARANAC_DOMAIN}:8443/ttype/push"
fi

# ── Write .env ───────────────────────────────────────────────────────
info "Writing ${ENV_FILE}..."
umask 077
cat > "${ENV_FILE}" <<EOF
# Generated by install.sh — do not commit. Back up MASTER_KEY.
IMAGE_PREFIX=${IMAGE_PREFIX}
TARANAC_VERSION=${TARANAC_VERSION}

TARANAC_DOMAIN=${TARANAC_DOMAIN}
# The address people open Taranac by. Read once, at the first start, into Settings →
# General → Taranac address (links in emails, Sign in with Microsoft); changed there after.
PUBLIC_BASE_URL=https://${TARANAC_DOMAIN}
TARANAC_EXTRA_ADDRESSES=${TARANAC_EXTRA_ADDRESSES}
TARANAC_MFA_DOMAIN=${TARANAC_MFA_DOMAIN}
EDGE_HTTP_PORT=80
EDGE_HTTPS_PORT=443

POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
DATABASE_URL=postgresql+asyncpg://taranac:${POSTGRES_PASSWORD}@postgres:5432/taranac
POSTGRES_REPLICATION_PASSWORD=${POSTGRES_REPLICATION_PASSWORD}
# Patroni REST API auth (used only under HA; the HA node refuses to start without it).
# CLUSTER-WIDE — every node must carry the same value.
PATRONI_REST_USERNAME=patroni
PATRONI_REST_PASSWORD=${PATRONI_REST_PASSWORD}

# Stable node identity (the container hostname churns on recreate). Under HA make it
# unique per node = the node's Patroni member name. See docs/ops/ha.md.
TARANAC_NODE_NAME=taranac-node-1

# LLDP / CDP: this node names itself (as TARANAC_NODE_NAME) to the switch it is plugged
# into, on its physical interfaces. Set one to false to keep it off the wire, then
# './taranac up -d'.
LLDP_ANNOUNCE=true
CDP_ANNOUNCE=true

# ─── HA / clustering (Pro) — leave commented on a single node ───
# To go HA: uncomment + fill these (the SAME on every node except the per-node ones),
# bring up a witness on a 3rd host, then run ha-convert.sh (seed) / ha-join.sh (nodes).
# Full guidance: docs/ops/ha.md and the .env.example HA block.
#DB_HOSTS=10.0.0.1:5432,10.0.0.2:5432
#DB_CONNECT_TIMEOUT=3
#TARANAC_CLUSTER_NAME=taranac
# The etcd cluster token — the ring's identity, not its name. Generated by
# './taranac cluster init'; never set by hand. (Single quotes, not backticks:
# this block is an UNQUOTED heredoc, so a backtick here would be run as a command
# while the .env is being written, and its output would land inside the file.)
#TARANAC_CLUSTER_ID=<generated>
# When the ring was formed (ISO-8601 UTC). Stamped by './taranac cluster init' /
# 'ha-convert --prepare', cleared by 'ha-deconvert', and adopted verbatim by joining
# nodes. The failover rehearsal dates the cluster from it; never set by hand.
#TARANAC_CLUSTER_FORMED_AT=<generated>
#NODE_ADDRESS=10.0.0.1
#PG_ALLOW_CIDR=10.0.0.0/24
#ETCD_NAME=taranac-node-1
#ETCD_INITIAL_CLUSTER=taranac-node-1=https://10.0.0.1:2380,taranac-node-2=https://10.0.0.2:2380,witness=https://10.0.0.3:2380
#ETCD_INITIAL_CLUSTER_STATE=new
#ETCD_HOSTS=10.0.0.1:2379,10.0.0.2:2379,10.0.0.3:2379
# Secure etcd (peer auto-TLS + one-way client TLS) is the DEFAULT (#30). You do NOT hand-set
# the TLS knobs — 'ha-convert.sh --prepare'/'--continue' (seed) generates the CA + per-node
# certs, enables peer auto-TLS, and rewrites the member URLs above to https://; 'ha-join.sh
# --primary' makes each node follow. The etcd CA + mfa key travel OOB in the "cluster secret
# set" (ha.md §7.3/§12). To opt DOWN to plaintext, run 'ha-convert.sh --plaintext'.
# ⚠️ FIREWALL 2379/2380 to the private interconnect either way. Live migration: ha.md §7.2/§7.3.
#ETCD_PEER_SCHEME=https
#ETCD_PEER_AUTO_TLS=true
#ETCD_CLIENT_SCHEME=https

APP_HOST=0.0.0.0
APP_PORT=8000
APP_NAME=taranac
APP_ENV=production
DOCS_ENABLED=false

SECRET_KEY=${SECRET_KEY}
ACCESS_TOKEN_EXPIRE_MINUTES=15
REFRESH_TOKEN_EXPIRE_DAYS=7
MFA_TOKEN_EXPIRE_MINUTES=5
BCRYPT_ROUNDS=12
MAX_LOGIN_ATTEMPTS=5
LOCKOUT_DURATION_MINUTES=15
TRUSTED_PROXY_HOPS=2

MASTER_KEY_SOURCE=env
MASTER_KEY=${MASTER_KEY}
MASTER_KEY_FILE=/run/secrets/master_key

CORS_ORIGINS=${CORS_ORIGINS}
INTERNAL_TLS_VERIFY=true

LOG_LEVEL=INFO
LOG_OUTPUT=stdout
SUPPORTED_LOCALES=en,de,es,fr,pt

TACACS_PORT=49
TACACS_TLS_PORT=6049
RADIUS_AUTH_PORT=1812
RADIUS_ACCT_PORT=1813
NAC_AUTH_PORT=1814
NAC_ACCT_PORT=1815
FRONTEND_PORT=3000
MFA_PORT=8443
CAPTIVE_PORTAL_HTTP_PORT=8080
CAPTIVE_PORTAL_HTTPS_PORT=8444
EST_GATEWAY_PORT=8445
SCEP_HTTP_PORT=8446

# ─── Domain membership (MS-CHAPv2) ───
# Needed ONLY if domain accounts will authenticate over MS-CHAPv2 (MikroTik
# RouterOS administrator login sends nothing else). Leave this UNSET unless the
# host itself cannot resolve the Active Directory zone: the sidecar then resolves
# through Docker's embedded resolver like every other service, which forwards to
# the host's upstreams and returns the SRV records a join needs. Set it only when
# the host's own DNS cannot answer for the domain, and point it at a resolver
# that can — usually a domain controller. A resolver honours at most three
# entries, so listing every DC is not how redundancy is obtained; SRV discovery
# already provides it.
#WINBIND_DNS=10.0.0.10

RATE_LIMIT_ENABLED=true
RATE_LIMIT_STORAGE=memory

INITIAL_ADMIN_USERNAME=${INITIAL_ADMIN_USERNAME}
INITIAL_ADMIN_EMAIL=${INITIAL_ADMIN_EMAIL}
INITIAL_ADMIN_PASSWORD=${INITIAL_ADMIN_PASSWORD}
INITIAL_ADMIN_GROUP_NAME=Administrators

MONITORING_HOST_ROOT=/host

TARANAC_MFA_API_KEY=${TARANAC_MFA_API_KEY}
TARANAC_MFA_PUSH_REGISTRATION_URL=${MFA_PUSH_URL}

INTERNAL_API_KEY=${INTERNAL_API_KEY}
EOF
umask 022
ok ".env written."

# Append the auto-generated managed secrets (REPORTS_RENDERER_API_KEY, …) from the
# shared registry — the same pass that backfills them on upgrade, so fresh and
# upgraded installs converge to an identical key set.
reconcile_env_secrets "${ENV_FILE}"
# Widen 0600 → 0640 for the api container's group. Deliberately AFTER the append
# above: reconcile_env_secrets writes in place, so it inherits whatever mode the
# file ends up with here, and doing it last means one rule decides the final mode.
secure_env_file "${ENV_FILE}"

# ── Prepare operator config directories ──────────────────────────────
# config/etcd-tls is the RO bind-mount source for the HA etcd client-TLS material
# (ca.crt + this node's etcd server leaf). Created empty + inert; ha-convert/ha-join
# populate it only when client-TLS is enabled (ha.md §7.3). Present-but-empty keeps the
# HA overlay's bind mount valid on an http (default) cluster.
# No config/tls: the HTTPS certificates live in the database (Settings → General),
# and the edge reads them from its volume, not from a host directory.
mkdir -p "${SCRIPT_DIR}/config/firebase" "${SCRIPT_DIR}/config/etcd-tls"
ok "Created config/firebase/ and config/etcd-tls/."
# A no-op on a fresh install (the dirs are empty), and deliberately called anyway:
# the same pass runs on every install.sh re-run and update, and is what makes a
# Firebase key dropped here later reachable for backups.
config_traversable "${SCRIPT_DIR}/config"
secure_host_config "${SCRIPT_DIR}/config"
# The appliance's module installer, as on an upgrade above.
if type bundle_link_appliance_module >/dev/null 2>&1; then bundle_link_appliance_module "${SCRIPT_DIR}" 0 || true; fi

# ── Pull and start ───────────────────────────────────────────────────
resolve_compose_files          # standalone here (DB_HOSTS commented) → base compose only
if [ "${NO_START}" = "1" ]; then
    echo
    ok ".env written; the stack was NOT started (--no-start)."
    info "This node is ready to JOIN an HA cluster:"
    info "  1. copy the cluster-wide HA block from the primary's .env into ${ENV_FILE}"
    info "     (TARANAC_CLUSTER_NAME, TARANAC_CLUSTER_ID, DB_HOSTS, ETCD_*, POSTGRES_PASSWORD, POSTGRES_REPLICATION_PASSWORD, PG_ALLOW_CIDR, PATRONI_REST_PASSWORD)"
    info "  2. on the primary, issue a join token: ./taranac cluster join-token --name <node> --address <addr>"
    info "  3. on this node:  MASTER_KEY=<key> ./ha-join.sh --node-name <node> --node-address <addr> --join-token <secret>"
    exit 0
fi
pull_images
info "Starting the stack..."
compose up -d

# ── Summary ──────────────────────────────────────────────────────────
# Where devices reach this node: the detected address, else the domain.
DEVICE_ADDR="$(_env_secret_value "${ENV_FILE}" TARANAC_NODE_IPS | tr ',' ' ' | awk '{print $1}')"
DEVICE_ADDR="${DEVICE_ADDR:-${TARANAC_DOMAIN}}"
case "${DEVICE_ADDR}" in *:*) DEVICE_ADDR="[${DEVICE_ADDR}]" ;; esac
echo
ok "Taranac is starting."
cat <<EOF

${c_yellow}${c_bold}╔════════════════════════════════════════════════════════════╗${c_reset}
${c_yellow}${c_bold}║  SAVE YOUR ADMIN CREDENTIALS NOW                             ║${c_reset}
${c_yellow}${c_bold}╚════════════════════════════════════════════════════════════╝${c_reset}
  URL:      https://${TARANAC_DOMAIN}
  Username: ${INITIAL_ADMIN_USERNAME}
  Password: ${c_yellow}${c_bold}${INITIAL_ADMIN_PASSWORD}${c_reset}

  Change the password right after your first login.
  (Also stored in ${ENV_FILE} as INITIAL_ADMIN_PASSWORD if you miss it.)

${c_bold}Trusted TLS certificate${c_reset}
  Install your CA-signed certificate in Settings → General (upload the pair,
  or create a CSR there and upload what your CA signs). From this console:
    ./taranac tls install console --cert FILE --key FILE
  Until then the edge serves a self-signed cert and browsers will warn.

${c_bold}Network devices${c_reset}
  TACACS+ over TLS:  ${DEVICE_ADDR}:$(_env_secret_value "${ENV_FILE}" TACACS_TLS_PORT)
  EST gateway:       https://${DEVICE_ADDR}:$(_env_secret_value "${ENV_FILE}" EST_GATEWAY_PORT)
  SCEP (plain HTTP): http://${DEVICE_ADDR}:$(_env_secret_value "${ENV_FILE}" SCEP_HTTP_PORT)/scep
  Both present certificates signed by the Infrastructure CA that name this
  node's address (TARANAC_NODE_IPS in ${ENV_FILE}; after changing it: ./taranac up -d).

${c_bold}MFA push (optional, paid tier)${c_reset}
  Without a Firebase key MFA runs in free poll-only mode.
  To enable push, drop your service-account JSON at:
    ${SCRIPT_DIR}/config/firebase/firebase-credentials.json
  then:  ./taranac up -d taranac-mfa

${c_bold}Back up now${c_reset}
  Scheduled backups are ON (daily, last 5 kept) — System → Backup & Recovery.
  ${c_bold}Store a copy of MASTER_KEY somewhere other than this host.${c_reset} Backup archives
  are encrypted with it, so losing the host AND the key leaves nothing that can
  open them. Recover with:  ./taranac restore <archive>.tar
    MASTER_KEY is line "MASTER_KEY=" in ${ENV_FILE}. Never edit it after first start.
EOF
