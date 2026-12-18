#!/usr/bin/env bash
# =============================================================================
# mfa-relay-setup.sh — the DMZ relay of the MFA provider Web App, on THIS host.
#
# The relay passes the phones' TLS to the core untouched (L4, by the name in the
# ClientHello) and closes everything else; the core trusts it by its address. There is
# no join and no token: what this script needs is where the core is and which name the
# phones open. It then:
#   1. checks this host: not the cluster's witness, 443 free (or this relay's already),
#      the source address towards the core (pinned as MFA_RELAY_BIND — the one the core
#      must list), the core's relay port reachable (closed: a firewall, or a core that
#      lists no relay yet — both named, with that address for the core's list);
#   2. gets the edge image of THIS bundle's release (pulled, or loaded with --from)
#      and checks it is the release's — by its registry digest, or by its image ID
#      (the index digest on Docker's containerd store, the config digest on the
#      classic one: IMAGES.lock and IMAGES.config) — and its files against its layers
#      (image-verify.py), as the core's updater does;
#   3. writes the relay's .env (mode 600) into its own directory, with the compose file;
#   4. installs the host's limit on new connections to 443 — its own nftables table
#      inet taranac_mfa_relay (/etc/taranac/mfa-relay.nft), the unit
#      taranac-mfa-relay-nft.service that loads it early at boot, and a drop-in that
#      loads it again after nftables.service (whose flush ruleset would delete it);
#   5. starts the relay, waits for it to be healthy on the image it was given, and
#      sends a phone's request through it to the core (TLS with the phones' name to
#      127.0.0.1:443, HEAD /mfa-app/). Until the core lists this relay's address, it
#      says what to write there and on which nodes. A host firewall (ufw, firewalld)
#      that closes 443 is named, with the command that opens it.
#
# Usage (as root — it changes the host's firewall and systemd):
#   sudo ./mfa-relay-setup.sh [install] [--core <IPv4>] [--host <phones' name>]
#        [--core-port 8447] [--bind <IPv4>] [--from <image.tar>] [--dir <dir>]
#        [--offline] [--skip-image-verify]
#       Install, or install again — then the installed core, name and source address
#       are the defaults. Asks for what it lacks on a terminal.
#   sudo ./mfa-relay-setup.sh --core <IPv4> [--core-port <port>]
#       On an installed relay: pass phones to ANOTHER core node (HA) — .env and up -d.
#   sudo ./mfa-relay-setup.sh --update [--from <image.tar>] [--offline] [--skip-image-verify]
#       Move the relay to THIS bundle's release. Run it from the NEW bundle. A DMZ host
#       rarely reaches a registry, so the usual way is --from: on a host that does,
#           docker pull ghcr.io/taranaclabs/taranac/edge:<release>
#           docker save ghcr.io/taranaclabs/taranac/edge:<release> -o edge-<release>.tar
#       then copy that file and the new bundle here. Anything that fails on the way —
#       the relay not healthy, not on the new image — puts back the files, the release
#       and the firewall rules it had.
#   sudo ./mfa-relay-setup.sh --status [--check]
#       The container, its health, the last word from the core (the relay's hello), the
#       nftables table, the host firewall. --check also sends a phone's request through.
#   sudo ./mfa-relay-setup.sh --firewall
#       Load the limit on new connections again from the .env (MFA_RELAY_NFT_*).
#   sudo ./mfa-relay-setup.sh --uninstall
#       Remove the relay, its unit and drop-in, its table and its files. Nothing else:
#       a --dir that holds anything it did not write is refused.
#
#   --dir                where the relay lives (default /opt/taranac-mfa-relay)
#   --offline            never reach a network for the image: pull nothing, repair nothing
#   --skip-image-verify  the last resort: run an image NOT compared with the release's
#
# Exit: 0 — done, and a phone's request got through to the core; 2 — the relay runs,
# but the core does not take phones from it yet (said what to do on the core); 1 —
# anything else: refused, failed, or phones cannot reach this relay (said why and what
# was changed).
# Why the relay is what it is — docs/decisions/web-app-mfa.md.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

CONTAINER=taranac-mfa-relay
COMPOSE_NAME=docker-compose.mfa-relay.yml
MARKER=.taranac-mfa-relay
# Where this script's templates and image-verify.py are: the bundle keeps them in lib/;
# the relay's own directory (the marker beside this script) is flat — it has its own
# way back (.prev) and its own list of names, and a 1.3.x relay rolled back to expects
# them beside it.
if [ -f "${HERE}/${MARKER}" ]; then LIB="${HERE}"; else LIB="${HERE}/lib"; fi
DEFAULT_DIR=/opt/taranac-mfa-relay
DEFAULT_PREFIX=ghcr.io/taranaclabs/taranac
NFT_FAMILY=inet
NFT_NAME=taranac_mfa_relay
NFT_TABLE="${NFT_FAMILY} ${NFT_NAME}"   # for the words only
UNIT_NAME=taranac-mfa-relay-nft.service
# Overridable for the tests only: the real ones are system paths.
ETC_DIR="${TARANAC_MFA_RELAY_ETC_DIR:-/etc/taranac}"
SYSTEMD_DIR="${TARANAC_SYSTEMD_DIR:-/etc/systemd/system}"
NFT_FILE="${ETC_DIR}/mfa-relay.nft"
UNIT_FILE="${SYSTEMD_DIR}/${UNIT_NAME}"
DROPIN_FILE="${SYSTEMD_DIR}/nftables.service.d/taranac-mfa-relay.conf"
WAIT_HEALTHY="${TARANAC_MFA_RELAY_WAIT:-120}"
# What the relay's directory holds: these travel from the bundle (the others only when
# the bundle has them — IMAGES.lock and IMAGES.config are in a release, not a local build).
# In the bundle the first of each pair sit at its root, the second in its lib/; in the
# relay's directory all of them sit side by side.
SHIPS_ROOT=(mfa-relay-setup.sh docker-compose.mfa-relay.yml .env.mfa-relay.example VERSION)
SHIPS_LIB=(mfa-relay.nft.template taranac-mfa-relay-nft.service taranac-mfa-relay-nftables.conf)
SHIPS_IF_PRESENT_ROOT=(IMAGES.lock IMAGES.config)
SHIPS_IF_PRESENT_LIB=(image-verify.py)
SHIPS=("${SHIPS_ROOT[@]}" "${SHIPS_LIB[@]}")
SHIPS_IF_PRESENT=("${SHIPS_IF_PRESENT_ROOT[@]}" "${SHIPS_IF_PRESENT_LIB[@]}")
# Everything this script ever writes into the relay's directory — and the only names
# --uninstall removes there.
OWN=("${SHIPS[@]}" "${SHIPS_IF_PRESENT[@]}" .env "$MARKER")

IPV4_RE='^(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}$'
RELEASE_RE='^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}(-[0-9A-Za-z]{1,20}(\.[0-9A-Za-z]{1,20}){0,3})?$'
# A registry path: host[:port]/path, lower case — it becomes an image reference and a
# line of .env, so nothing else is let through.
PREFIX_RE='^[a-z0-9]([a-z0-9._-]*[a-z0-9])?(:[0-9]{1,5})?(/[a-z0-9]([a-z0-9._-]*[a-z0-9])?)*$'

say()  { printf 'mfa-relay-setup: %s\n' "$*"; }
warn() { printf 'mfa-relay-setup: ! %s\n' "$*" >&2; }
fail() { printf 'mfa-relay-setup: ✗ %s\n' "$*" >&2; exit 1; }
usage() { awk '/^# =====/ { if (seen) exit; seen = 1; next } seen { sub(/^# ?/, ""); print }' "$0"; }

MODE=""; CORE=""; CORE_PORT=""; HOST=""; BIND=""; FROM_TAR=""; DIR=""
OFFLINE=0; SKIP_VERIFY=0; CHECK=0
while [ $# -gt 0 ]; do
    case "$1" in
        install)             MODE=install; shift ;;
        --status)            MODE=status; shift ;;
        --update)            MODE=update; shift ;;
        --uninstall)         MODE=uninstall; shift ;;
        --firewall)          MODE=firewall; shift ;;
        --check)             CHECK=1; shift ;;
        --core)              CORE="${2:-}"; shift 2 || fail "--core needs an address" ;;
        --core-port)         CORE_PORT="${2:-}"; shift 2 || fail "--core-port needs a port" ;;
        --host)              HOST="${2:-}"; shift 2 || fail "--host needs a name" ;;
        --bind)              BIND="${2:-}"; shift 2 || fail "--bind needs an address" ;;
        --from)              FROM_TAR="${2:-}"; shift 2 || fail "--from needs a file" ;;
        --dir)               DIR="${2:-}"; shift 2 || fail "--dir needs a directory" ;;
        --offline)           OFFLINE=1; shift ;;
        --skip-image-verify) SKIP_VERIFY=1; shift ;;
        -h|--help)           usage; exit 0 ;;
        *) usage >&2; fail "unknown argument: $1" ;;
    esac
done

# ── Values ────────────────────────────────────────────────────────────────────
# The last uncommented KEY=value of an env file, unquoted.
env_get() {  # <file> <key>
    [ -f "$1" ] || return 0
    sed -nE "s/^[[:space:]]*(export[[:space:]]+)?$2[[:space:]]*=[[:space:]]*[\"']?([^\"'#[:space:]]*)[\"']?.*/\\2/p" "$1" \
        | tail -n 1
}

# KEY=value set in place (every uncommented line of it), or appended. The values this
# script writes are checked before (addresses, a name, a release, a registry path), so
# none of them carries a character sed would read.
env_set() {  # <file> <key> <value>
    local f="$1" k="$2" v="$3" tmp
    tmp="$(mktemp "${f}.XXXXXX")"
    if grep -qE "^[[:space:]]*${k}[[:space:]]*=" "$f"; then
        sed -E "s|^[[:space:]]*${k}[[:space:]]*=.*|${k}=${v}|" "$f" > "$tmp"
    else
        { cat "$f"; printf '%s=%s\n' "$k" "$v"; } > "$tmp"
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$f"
}

check_core() {  # <address> — the core node: one IPv4 address
    local a="$1"
    [ -n "$a" ] || fail "the core's address is empty."
    case "$a" in
        *:*) fail "--core ${a} is IPv6. The relay reaches the core over IPv4 in this version (phones on IPv6 still reach the core: their address travels in the PROXY header). Give the core node's IPv4 address." ;;
        */*) fail "--core ${a} is a network. Give the one IPv4 address of the core node phones are passed to." ;;
    esac
    printf '%s' "$a" | grep -Eq "$IPV4_RE" \
        || fail "--core ${a} is not an IPv4 address (a name is not taken either: the core would see a relay it resolved once, and you would list an address anyway)."
    case "${a%%.*}" in
        0|127) fail "--core ${a} is not a core node's address." ;;
    esac
    [ "${a%%.*}" -lt 224 ] || fail "--core ${a} is not a unicast address."
}

check_host() {  # <name> — the phones' name: the core's TARANAC_MFA_APP_DOMAIN
    local h="$1"
    [ -n "$h" ] || fail "the phones' name is empty — it is the core's TARANAC_MFA_APP_DOMAIN."
    case "$h" in
        *[!a-z0-9.-]*|.*|*.|*..*|-*) fail "--host ${h} is not a DNS name (lower case letters, digits, dots and dashes)." ;;
        *[!0-9.]*) case "$h" in *.*) ;; *) fail "--host ${h} has no dot — a phone outside cannot reach it." ;; esac ;;
        *) fail "--host ${h} is an IP address — phones open a DNS name (a passkey needs one)." ;;
    esac
}

check_port() {  # <value> <what>
    { printf '%s' "$1" | grep -Eq '^[1-9][0-9]{0,4}$' && [ "$1" -le 65535 ]; } \
        || fail "$2 ${1} is not a port (1–65535)."
}

local_ipv4s() { { ip -o -4 addr show 2>/dev/null || true; } | awk '{ sub("/.*", "", $4); print $4 }'; }
is_local_ipv4() { local_ipv4s | grep -qxF "$1"; }

# The source address the kernel picks towards <ip>: what the core sees, unless NAT.
route_src() {  # <ip>
    { ip -o route get "$1" 2>/dev/null || true; } | sed -nE 's/.* src ([0-9.]+).*/\1/p' | head -n 1
}

tcp_reaches() {  # <ip> <port>
    # shellcheck disable=SC2016  # $0 and $1 are the inner shell's
    timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$2" 2>/dev/null
}

# What holds TCP 443 on this host, except this relay's own nginx (installing again).
port443_strangers() {
    local holders own
    holders="$(ss -Hltnp 'sport = :443' 2>/dev/null || true)"
    own="$(docker inspect -f '{{if .State.Running}}{{.State.Pid}}{{end}}' "$CONTAINER" 2>/dev/null || true)"
    if [ -n "$own" ] && [ "$own" != 0 ]; then
        printf '%s\n' "$holders" | grep -v "pid=${own}," | sed '/^[[:space:]]*$/d' || true
    else
        printf '%s\n' "$holders" | sed '/^[[:space:]]*$/d'
    fi
}

# The cluster's witness on this host — an etcd voter of the core. Known the way the
# bundle's wrapper knows it (deploy/dist/taranac): its etcd container, or any container
# of its compose project (docker-compose.witness.yml), running or not.
witness_here() {
    docker inspect taranac-witness-etcd >/dev/null 2>&1 && return 0
    [ -n "$(docker ps -aq --filter label=com.docker.compose.project=taranac-witness 2>/dev/null || true)" ]
}

release_of() {  # <dir> → its VERSION
    [ -f "$1/VERSION" ] || return 0
    head -n 1 "$1/VERSION" | tr -d '[:space:]'
}

# PREFIX: the registry path — the environment, then the relay's .env, then the
# bundle's template. Set here, not echoed: a refusal must stop the script.
PREFIX=""
resolve_prefix() {
    local p="${IMAGE_PREFIX:-}"
    [ -n "$p" ] || p="$(env_get "${DIR}/.env" IMAGE_PREFIX)"
    [ -n "$p" ] || p="$(env_get "${HERE}/.env.mfa-relay.example" IMAGE_PREFIX)"
    p="${p:-${DEFAULT_PREFIX}}"; p="${p%/}"
    printf '%s' "$p" | grep -Eq "$PREFIX_RE" \
        || fail "IMAGE_PREFIX=${p} is not a registry path (like ${DEFAULT_PREFIX}). Nothing was changed."
    PREFIX="$p"
}

compose() { docker compose --project-directory "$DIR" --env-file "${DIR}/.env" -f "${DIR}/${COMPOSE_NAME}" "$@"; }

# ── The relay's directory: its own, or refused ────────────────────────────────
# --uninstall removes what this script wrote and nothing else, and --dir can name any
# directory: one that holds something without the marker this script leaves is not
# the relay's — /opt, a bundle, another product's — and is refused whole.
dir_guard() {
    [ -e "$DIR" ] || return 0
    [ -d "$DIR" ] || fail "${DIR} is not a directory."
    [ ! -f "${DIR}/${MARKER}" ] || return 0
    if [ -f "${DIR}/.env" ]; then
        fail "${DIR} holds a .env that is not the relay's (no ${MARKER} beside it). Nothing was changed.
  Name the relay's own directory with --dir (default ${DEFAULT_DIR})."
    fi
    if [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
        fail "${DIR} is not empty and is not the relay's (no ${MARKER} in it). Nothing was changed.
  Name the relay's own directory with --dir (default ${DEFAULT_DIR}), or an empty one."
    fi
}

# ── The image ─────────────────────────────────────────────────────────────────
obtain_image() {  # <image>
    local img="$1"
    if [ -n "$FROM_TAR" ]; then
        [ -r "$FROM_TAR" ] || fail "--from ${FROM_TAR} is not a readable file."
        say "loading ${FROM_TAR} …"
        docker load -i "$FROM_TAR" || fail "docker could not load ${FROM_TAR}."
        docker image inspect "$img" >/dev/null 2>&1 \
            || fail "${FROM_TAR} does not hold ${img} — the image of this bundle's release. Save that one:  docker save ${img} -o edge-${img##*:}.tar"
        return 0
    fi
    docker image inspect "$img" >/dev/null 2>&1 && return 0
    if [ "$OFFLINE" -eq 1 ]; then
        fail "${img} is not on this host, and --offline forbids pulling it. Bring it over:  docker save ${img} -o edge.tar  (on a host that has it), then run this again with  --from edge.tar"
    fi
    say "pulling ${img} …"
    docker pull "$img" >/dev/null || fail "could not pull ${img}. A DMZ host usually cannot: on a host that can,
    docker pull ${img} && docker save ${img} -o edge-${img##*:}.tar
  copy the file here and run this again with  --from edge-${img##*:}.tar"
}

# The image is the release's. Three ways to know, any one is enough — each is the same
# content named differently by how the image reached this host:
#   · its registry digest (RepoDigests) is IMAGES.lock's: pulled, on either image store;
#   · its ID is IMAGES.lock's index digest: Docker's containerd store names an image by
#     it, and keeps it through docker save / docker load;
#   · its ID is a config digest of IMAGES.config: Docker's classic store names an image
#     by its config, and that is all that survives a docker load there.
# Then its files against its layers, as the core's updater does (taranac-update.sh).
verify_image() {  # <image> <release>
    local img="$1" ver="$2" lock="${HERE}/IMAGES.lock" cfgs="${HERE}/IMAGES.config" want have id cfg rc=0
    local -a verify_args=(--repair)
    if [ "$SKIP_VERIFY" -eq 1 ]; then
        warn "${img} was NOT compared with the release's images (--skip-image-verify) — the last resort, on your word."
    elif [ ! -f "$lock" ]; then
        warn "this bundle carries no IMAGES.lock (a local build, not a release) — ${img} was NOT verified."
    else
        # shellcheck disable=SC2016  # the lists write the prefix literally
        want="$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$lock" | grep -F '${IMAGE_PREFIX}/edge:' | head -n 1)"
        want="${want##*@}"
        printf '%s' "$want" | grep -Eq '^sha256:[0-9a-f]{64}$' \
            || fail "${lock} lists no edge image — this bundle cannot vouch for the relay's image."
        have="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$img" 2>/dev/null || true)"
        id="$(docker image inspect --format '{{.Id}}' "$img" 2>/dev/null || true)"
        cfg=""
        if [ -f "$cfgs" ]; then
            # shellcheck disable=SC2016
            cfg="$(sed 's/#.*//' "$cfgs" | awk -v r='${IMAGE_PREFIX}/edge:'"${ver}" -v id="$id" '$1 == r && $3 == id { print $2 }' | head -n 1)"
        fi
        if printf '%s\n' "$have" | grep -qF "@${want}"; then
            say "${img} is the release's: its registry digest is ${want:0:19}…"
        elif [ "$id" = "$want" ]; then
            say "${img} is the release's: its ID is the release's index digest ${want:0:19}… (Docker's containerd image store)"
        elif [ -n "$cfg" ]; then
            say "${img} is the release's: its ID is the release's config digest for ${cfg}, ${id:0:19}… (Docker's classic image store)"
        elif [ ! -f "$cfgs" ] && [ -z "$(printf '%s' "$have" | tr -d '[:space:]')" ]; then
            fail "${img} carries no registry digest, and this bundle has no IMAGES.config to compare its ID (${id:-?}) with.
  Use the bundle of a release that ships IMAGES.config, or pull the image here. Only if you
  trust the file you loaded: run this again with --skip-image-verify."
        else
            fail "${img} is not the release's image.
    here:    ID ${id:-?}${have:+, registry digest $(printf '%s\n' "$have" | head -n 1 | sed 's/.*@//')}
    release: index ${want}$( [ -f "$cfgs" ] && sed 's/#.*//' "$cfgs" | awk -v r='${IMAGE_PREFIX}/edge:'"${ver}" '$1 == r { printf ", config %s %s", $2, $3 }')
  A mirror that re-pushed it (docker tag + push) changes the digests — copy it with a
  digest-preserving tool (docker buildx imagetools create, skopeo copy --all, crane copy),
  or save it from the release's own registry. Nothing was changed."
        fi
    fi
    # The files: a digest lives in metadata, and an image cut short on disk keeps it.
    # --offline: read only — a repair may ask the registry for the image again.
    [ "$OFFLINE" -eq 0 ] || verify_args=()
    if command -v python3 >/dev/null 2>&1 && [ -f "${LIB}/image-verify.py" ]; then
        say "reading ${img}'s files against its layers …"
        python3 "${LIB}/image-verify.py" "${verify_args[@]}" "$img" >/dev/null || rc=$?
        case "$rc" in
            0) ;;
            1) fail "${img} is damaged on this host (above). Load it again (--from) and run this again. Nothing was changed." ;;
            *) warn "${img}'s files could not be read for the check (above) — NOT checked." ;;
        esac
    else
        warn "${img}'s files were NOT checked against its layers (python3 or image-verify.py is missing here)."
    fi
}

# The container runs the image it was given — not a stale one compose kept.
check_running_image() {  # <image>
    local want run
    want="$(docker image inspect --format '{{.Id}}' "$1" 2>/dev/null || true)"
    run="$(docker inspect -f '{{.Image}}' "$CONTAINER" 2>/dev/null || true)"
    if [ -z "$want" ] || [ "$want" != "$run" ]; then
        fail "the relay runs ${run:-no image}, not ${1} (${want:-?})."
    fi
}

# ── The host's limit on new connections to 443 ────────────────────────────────
NFT_BIN=""
require_nft() {
    NFT_BIN="$(command -v nft || true)"
    [ -n "$NFT_BIN" ] || fail "nftables is not installed on this host. The relay limits new connections to 443
  per client and in all with it — without that, a flood of handshakes reaches the core.
  Install it (Debian/Ubuntu:  sudo apt install nftables) and run this again. Nothing was changed."
    command -v systemctl >/dev/null 2>&1 || fail "this host has no systemd — the limit's unit cannot be installed. Nothing was changed."
}

# Into <var>, not echoed: a refusal must stop the script, and $(…) would only end a subshell.
nft_value() {  # <var> <env> <key> <default> <min> <max>
    local v
    v="$(env_get "$2" "$3")"
    v="${v:-$4}"
    { printf '%s' "$v" | grep -Eq '^[1-9][0-9]{0,8}$' && [ "$v" -ge "$5" ] && [ "$v" -le "$6" ]; } \
        || fail "$3=${v} in $2 is not a whole number from $5 to $6. Nothing was changed."
    printf -v "$1" '%s' "$v"
}

render_nft() {  # <env> → the rules on stdout
    local env="$1" rate burst trate tburst size tmo
    nft_value rate   "$env" MFA_RELAY_NFT_RATE 20 1 100000
    nft_value burst  "$env" MFA_RELAY_NFT_BURST 200 1 1000000
    nft_value trate  "$env" MFA_RELAY_NFT_TOTAL_RATE 300 1 1000000
    nft_value tburst "$env" MFA_RELAY_NFT_TOTAL_BURST 600 1 10000000
    nft_value size   "$env" MFA_RELAY_NFT_SET_SIZE 65536 1024 4194304
    nft_value tmo    "$env" MFA_RELAY_NFT_SET_TIMEOUT 60 1 86400
    sed -e "s/@RATE@/${rate}/g" -e "s/@BURST@/${burst}/g" \
        -e "s/@TOTAL_RATE@/${trate}/g" -e "s/@TOTAL_BURST@/${tburst}/g" \
        -e "s/@SET_SIZE@/${size}/g" -e "s/@SET_TIMEOUT@/${tmo}/g" \
        "${LIB}/mfa-relay.nft.template"
}

# Rendered and checked by nft (-c: the kernel is asked, nothing is applied) into a file
# of its own — before anything on this host changes. STAGED_NFT names it.
STAGED_NFT=""
stage_firewall() {  # <env>
    require_nft
    render_nft "$1" >/dev/null       # the values first: a refusal leaves nothing behind
    STAGED_NFT="$(mktemp)"
    # Gone with this run, whichever way it ends (the update's rollback says so too).
    trap 'rm -f "${STAGED_NFT:-/nonexistent}"' EXIT
    render_nft "$1" > "$STAGED_NFT"
    if ! "$NFT_BIN" -c -f "$STAGED_NFT"; then
        rm -f "$STAGED_NFT"; STAGED_NFT=""
        fail "nft refuses the rules rendered from $1 (above). Nothing was changed."
    fi
}

# The staged rules installed with the unit and the drop-in, and loaded by the unit —
# `reload` when it runs, which replaces the table in one transaction; a restart would
# leave a moment without it.
install_firewall() {
    local f
    [ -n "$STAGED_NFT" ] || fail "internal: no rules were staged."
    mkdir -p "$ETC_DIR" "$(dirname "$DROPIN_FILE")"
    install -m 644 "$STAGED_NFT" "${NFT_FILE}.tmp" && mv -f "${NFT_FILE}.tmp" "$NFT_FILE"
    rm -f "$STAGED_NFT"; STAGED_NFT=""
    for f in "${LIB}/taranac-mfa-relay-nft.service:${UNIT_FILE}" "${LIB}/taranac-mfa-relay-nftables.conf:${DROPIN_FILE}"; do
        sed -e "s|@NFT@|${NFT_BIN}|g" -e "s|@NFT_FILE@|${NFT_FILE}|g" "${f%%:*}" > "${f#*:}.tmp"
        chmod 644 "${f#*:}.tmp"
        mv -f "${f#*:}.tmp" "${f#*:}"
    done
    load_firewall
}

load_firewall() {
    systemctl daemon-reload
    systemctl enable "$UNIT_NAME" >/dev/null 2>&1 || fail "systemctl could not enable ${UNIT_NAME}."
    if systemctl is-active --quiet "$UNIT_NAME"; then
        systemctl reload "$UNIT_NAME" || fail "${UNIT_NAME} could not load ${NFT_FILE}:  journalctl -u ${UNIT_NAME}"
    else
        systemctl start "$UNIT_NAME" || fail "${UNIT_NAME} could not load ${NFT_FILE}:  journalctl -u ${UNIT_NAME}"
    fi
    "$NFT_BIN" list table "$NFT_FAMILY" "$NFT_NAME" >/dev/null 2>&1 \
        || fail "${UNIT_NAME} ran, but the table ${NFT_TABLE} is not there:  journalctl -u ${UNIT_NAME}"
    say "limit on new connections to 443 loaded: table ${NFT_TABLE} (${NFT_FILE}), at boot by ${UNIT_NAME}, again after nftables.service."
}

# ── The host firewall in front of 443 ─────────────────────────────────────────
# ufw and firewalld drop what they do not allow, and the path check runs over loopback
# — which they let through — so a relay whose 443 they close would pass every check
# here while no phone reaches it. HOSTFW_SAID: what closes it and the command that
# opens it; empty — nothing found that closes it.
HOSTFW_SAID=""
host_firewall_check() {
    local st z zones
    HOSTFW_SAID=""
    if command -v ufw >/dev/null 2>&1 && st="$(ufw status verbose 2>/dev/null)" && printf '%s\n' "$st" | grep -q '^Status: active'; then
        if ! printf '%s\n' "$st" | grep -qE '^Default: allow \(incoming\)' \
           && ! printf '%s\n' "$st" | grep -qE '^(443|443/tcp|[0-9,:/a-z]*[,:]443([,:][0-9,:]*)?(/tcp)?)( \(v6\))?[[:space:]]+ALLOW'; then
            HOSTFW_SAID="ufw is active here and does not allow 443/tcp — no phone reaches this relay. Open it:  sudo ufw allow 443/tcp"
            return 0
        fi
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && [ "$(firewall-cmd --state 2>/dev/null || true)" = running ]; then
        zones="$(firewall-cmd --get-active-zones 2>/dev/null | awk '/^[^[:space:]]/ { print $1 }' || true)"
        for z in $zones; do
            [ "$(firewall-cmd --zone="$z" --get-target 2>/dev/null || true)" = ACCEPT ] && continue
            firewall-cmd --zone="$z" --query-port=443/tcp >/dev/null 2>&1 && continue
            firewall-cmd --zone="$z" --query-service=https >/dev/null 2>&1 && continue
            HOSTFW_SAID="firewalld's zone ${z} does not allow 443/tcp — no phone reaches this relay through it. Open it:  sudo firewall-cmd --zone=${z} --permanent --add-port=443/tcp && sudo firewall-cmd --reload"
            return 0
        done
    fi
    return 0
}

# ── Health and the path through the core ──────────────────────────────────────
# Healthy = this relay's nginx takes connections on 443 (its own healthcheck, local on
# purpose). A container that stops or restarts is the entrypoint refusing a value: its
# words are in its log.
wait_healthy() {
    local waited=0 st
    while [ "$waited" -lt "$WAIT_HEALTHY" ]; do
        st="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} ' "$CONTAINER" 2>/dev/null || echo "missing none ")"
        case "$st" in
            "running healthy "*) return 0 ;;
            "running unhealthy "*) break ;;
            restarting*|exited*|dead*|missing*) break ;;
        esac
        sleep 3; waited=$((waited + 3))
    done
    warn "the relay is not healthy (${st:-?}). Its last words:"
    docker logs --tail 15 "$CONTAINER" 2>&1 | sed 's/^/      /' >&2 || true
    return 1
}

# A phone's request, from inside the relay: TLS with the phones' name to its own 443,
# through to the core, HEAD /mfa-app/. 0 — through; 1 — the core does not take phones
# from this relay (it refused it, or answered other than 200); 2 — something on this
# side or on the way. E2E_SAID says which; E2E_LIST=1 when the core's list is the cause.
E2E_SAID=""; E2E_LIST=0
e2e_check() {
    local host core port bind code rc=0
    host="$(env_get "${DIR}/.env" MFA_RELAY_PUBLIC_HOST)"
    core="$(env_get "${DIR}/.env" MFA_RELAY_CORE)"
    port="$(env_get "${DIR}/.env" MFA_RELAY_CORE_PORT)"; port="${port:-8447}"
    bind="$(env_get "${DIR}/.env" MFA_RELAY_BIND)"
    E2E_LIST=0
    code="$(docker exec "$CONTAINER" curl -sk --http1.1 --max-time 8 -o /dev/null -w '%{http_code}' -I \
              --resolve "${host}:443:127.0.0.1" "https://${host}/mfa-app/" 2>/dev/null)" || rc=$?
    case "${rc}:${code}" in
        0:200) E2E_SAID="a phone's request went through this relay to the core (${core}:${port}) and the app answered"; return 0 ;;
        0:*)   E2E_SAID="the core answered HTTP ${code} for /mfa-app/ — the path works, the app does not (is the core's MFA provider Web App enabled, is ${host} its TARANAC_MFA_APP_DOMAIN?)"; return 1 ;;
        52:*|56:*) E2E_LIST=1; E2E_SAID="the core closed the connection without an answer: it does not list this relay's address (${bind:-chosen by the kernel}) in TARANAC_MFA_APP_RELAYS"; return 1 ;;
        35:*)  E2E_LIST=1; E2E_SAID="no TLS from the core: its relay port ${core}:${port} does not take this relay (TARANAC_MFA_APP_RELAYS empty there, or TARANAC_MFA_APP_DOMAIN there is not ${host})"; return 1 ;;
        28:*)  E2E_SAID="no answer from the core within 8s (${core}:${port}) — a firewall on the way drops it?"; return 2 ;;
        7:*)   E2E_SAID="nothing takes connections on this relay's 443"; return 2 ;;
        *)     E2E_SAID="the check failed (exit ${rc}${code:+, HTTP ${code}})"; return 2 ;;
    esac
}

# What the core needs, said with this relay's values. Recreate, not restart: a restarted
# container keeps the environment it was created with, and the list is in it.
core_instructions() {
    local bind="$1" port="$2"
    cat <<EOF

  On EVERY node of the core (HA: all of them — then moving the relay is one command here):
    1. In the bundle's .env, add this relay's address to the list, comma separated with
       any address already in it:
           TARANAC_MFA_APP_RELAYS=${bind}
    2. Apply it:
           ./taranac up -d edge api
       (docker compose up -d edge api — not restart: a restart keeps the old environment.)
       It recreates the edge and the api: open connections drop, the console and the
       phones reconnect within seconds.
  Firewalls: this relay → every core node TCP ${port}; the core → this relay TCP 443 (the
  core checks the relay every minute); the internet → this relay TCP 443.
  DNS: outside, the phones' name resolves to this relay (its public address); inside it may
  keep pointing at the core — both ways in work at once (split DNS).

  A NAT between this relay and the core shows the core another address than ${bind}. The
  core's edge then refuses the relay and logs the address it saw — the address just before
  " relay client=" in the lines of
      ./taranac logs edge
  List THAT address instead, and set where the core reaches this relay for its check:
      TARANAC_MFA_APP_RELAY_PROBE=<this relay's address as the core reaches it>   (or off)
  Everything behind that NAT can then speak for phones: route this leg without NAT
  where you can.
EOF
}

# The core's relay port does not take a TCP connection. Two causes look the same from
# here: a firewall on the way, or a core that does not know this relay yet — its edge
# opens that port only while TARANAC_MFA_APP_RELAYS lists an address, so with the list
# empty nothing listens there. Both are named, with what the core needs; nothing was
# changed, so the way out is exit 1.
core_port_silent() {  # <core> <port> <bind>
    warn "TCP ${1}:${2} does not answer from this host. One of two:"
    {
        cat <<EOF
  · a firewall on the way closes it: open this host → ${1} TCP ${2} (the core's
    TARANAC_MFA_APP_RELAY_PORT);
  · the core does not know this relay yet: its edge opens ${2} only while
    TARANAC_MFA_APP_RELAYS lists an address (and TARANAC_MFA_APP_DOMAIN is set) —
    with the list empty, nothing listens there.
EOF
        core_instructions "$3" "$2"
    } >&2
    fail "the core's relay port is closed — do the above, then run this again. Nothing was changed."
}

# The end of every run that started the relay: the path, then the host firewall.
# 0 — phones get through; 2 — the core does not take them yet; 1 — anything else.
finish() {  # <what was done>
    local e2e=0 bind port
    bind="$(env_get "${DIR}/.env" MFA_RELAY_BIND)"
    port="$(env_get "${DIR}/.env" MFA_RELAY_CORE_PORT)"; port="${port:-8447}"
    e2e_check || e2e=$?
    host_firewall_check
    printf '\n'
    say "$1"
    if [ "$e2e" -eq 0 ]; then
        say "✓ ${E2E_SAID}."
    else
        warn "phones do NOT get through: ${E2E_SAID}."
        [ "$E2E_LIST" -eq 0 ] || core_instructions "${bind:-<the address of this relay>}" "$port"
    fi
    if [ -n "$HOSTFW_SAID" ]; then
        warn "$HOSTFW_SAID"
    fi
    printf '\n'
    say "Check again:  sudo $0 --status --check --dir ${DIR}"
    if [ -n "$HOSTFW_SAID" ] || [ "$e2e" -eq 2 ]; then exit 1; fi
    [ "$e2e" -eq 0 ] || exit 2
    return 0
}

# ── The relay's directory ─────────────────────────────────────────────────────
[ -n "$DIR" ] || { if [ -f "${HERE}/${MARKER}" ]; then DIR="$HERE"; else DIR="$DEFAULT_DIR"; fi; }
case "$DIR" in /*) ;; *) DIR="$(pwd)/${DIR}" ;; esac
DIR="${DIR%/}"; [ -n "$DIR" ] || DIR=/
INSTALLED=0
[ -f "${DIR}/${MARKER}" ] && [ -f "${DIR}/.env" ] && [ -f "${DIR}/${COMPOSE_NAME}" ] && INSTALLED=1

if [ -z "$MODE" ]; then
    if [ "$INSTALLED" -eq 1 ] && [ -n "$CORE" ] && [ -z "$HOST" ]; then MODE=move; else MODE=install; fi
fi

[ "$(id -u)" -eq 0 ] || fail "run it with sudo: it changes this host's firewall (nftables) and systemd."
command -v docker >/dev/null 2>&1 || fail "docker is not installed on this host."
docker info >/dev/null 2>&1 || fail "docker does not answer here (is it running?)."

copy_bundle_files() {
    local f
    mkdir -p "$DIR"
    [ "$HERE" = "$DIR" ] && return 0
    for f in "${SHIPS_ROOT[@]}"; do
        [ -f "${HERE}/${f}" ] || fail "this bundle has no ${f} beside mfa-relay-setup.sh — unpack the whole bundle."
        cp -f "${HERE}/${f}" "${DIR}/${f}"
    done
    for f in "${SHIPS_LIB[@]}"; do
        [ -f "${LIB}/${f}" ] || fail "this bundle has no ${f} in ${LIB} — unpack the whole bundle."
        cp -f "${LIB}/${f}" "${DIR}/${f}"
    done
    for f in "${SHIPS_IF_PRESENT_ROOT[@]}"; do
        if [ -f "${HERE}/${f}" ]; then cp -f "${HERE}/${f}" "${DIR}/${f}"; else rm -f "${DIR:?}/${f}"; fi
    done
    for f in "${SHIPS_IF_PRESENT_LIB[@]}"; do
        if [ -f "${LIB}/${f}" ]; then cp -f "${LIB}/${f}" "${DIR}/${f}"; else rm -f "${DIR:?}/${f}"; fi
    done
    chmod 755 "${DIR}/mfa-relay-setup.sh"
    : > "${DIR}/${MARKER}"
}

need_installed() {
    [ "$INSTALLED" -eq 1 ] || fail "no relay is installed in ${DIR} (--dir names another place)."
}

# ── install ───────────────────────────────────────────────────────────────────
do_install() {
    local ver img src holders was_bind=""
    dir_guard
    # The relay faces the internet; the cluster's quorum does not sit on such a host
    # (taranac-module refuses the same pair on an appliance).
    if witness_here; then
        fail "this host is the cluster's witness (taranac-witness-etcd) — an etcd voter of the core.
  The relay faces the internet, and the cluster's quorum must not sit on a host the internet
  reaches. Install the relay on another host. Nothing was changed."
    fi
    require_nft
    resolve_prefix
    ver="$(release_of "$HERE")"
    printf '%s' "$ver" | grep -Eq "$RELEASE_RE" || fail "this bundle's VERSION (${ver:-empty}) is not a release number."

    # Installing again: what is installed is the default, so a plain re-run (the advice
    # this script gives after a failure) needs no answers and no terminal.
    if [ "$INSTALLED" -eq 1 ]; then
        CORE="${CORE:-$(env_get "${DIR}/.env" MFA_RELAY_CORE)}"
        HOST="${HOST:-$(env_get "${DIR}/.env" MFA_RELAY_PUBLIC_HOST)}"
        was_bind="$(env_get "${DIR}/.env" MFA_RELAY_BIND)"
    fi
    if [ -z "$CORE" ] && [ -t 0 ]; then
        read -rp "The core node phones are passed to — its IPv4 address: " CORE
    fi
    [ -n "$CORE" ] || fail "missing --core <IPv4 address of the core node>."
    CORE="$(printf '%s' "$CORE" | tr -d '[:space:]')"
    check_core "$CORE"
    if [ -z "$HOST" ] && [ -t 0 ]; then
        read -rp "The name phones open (the core's TARANAC_MFA_APP_DOMAIN): " HOST
    fi
    [ -n "$HOST" ] || fail "missing --host <the phones' name — the core's TARANAC_MFA_APP_DOMAIN>."
    HOST="$(printf '%s' "$HOST" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    check_host "$HOST"
    if [ -z "$CORE_PORT" ] && [ "$INSTALLED" -eq 1 ]; then CORE_PORT="$(env_get "${DIR}/.env" MFA_RELAY_CORE_PORT)"; fi
    CORE_PORT="${CORE_PORT:-8447}"
    check_port "$CORE_PORT" "--core-port"

    # 443 is the relay's; a portal, a web server, a core's edge here — the relay cannot start.
    holders="$(port443_strangers)"
    if [ -n "$holders" ]; then
        printf '%s\n' "$holders" | sed 's/^/      /' >&2
        fail "TCP 443 on this host is taken (above) — the relay listens there for the phones.
  A captive portal or a Taranac core cannot share a host with the relay. Stop that program,
  or install the relay on another host. Nothing was changed."
    fi

    # The address the core must list comes first: a core that lists nothing does not
    # listen on its relay port, and the refusal below has to name that address.
    src="$(route_src "$CORE")"
    if [ -n "$BIND" ]; then
        printf '%s' "$BIND" | grep -Eq "$IPV4_RE" || fail "--bind ${BIND} is not an IPv4 address."
        is_local_ipv4 "$BIND" || fail "--bind ${BIND} is not an address of this host ($(local_ipv4s | paste -sd, -))."
        [ "$BIND" = "$src" ] || warn "the kernel would reach ${CORE} from ${src:-?}; the relay will use ${BIND}, as you asked."
    elif [ -n "$was_bind" ] && is_local_ipv4 "$was_bind"; then
        BIND="$was_bind"   # the address the core lists already
    else
        [ -z "$was_bind" ] || warn "the address pinned before (${was_bind}) is no longer this host's — taking the route's."
        [ -n "$src" ] || fail "cannot tell which address this host reaches ${CORE} from (ip route get ${CORE}). Name it:  --bind <IPv4 of this host>"
        BIND="$src"
    fi
    say "this relay reaches the core from ${BIND} — pinned (MFA_RELAY_BIND): it is the address the core lists."

    say "checking that this host reaches the core's relay port ${CORE}:${CORE_PORT} …"
    tcp_reaches "$CORE" "$CORE_PORT" || core_port_silent "$CORE" "$CORE_PORT" "$BIND"

    img="${PREFIX}/edge:${ver}"
    obtain_image "$img"
    verify_image "$img" "$ver"

    # The rules: rendered from the .env they will be loaded from (the template's
    # defaults on a first install), checked before a file is written.
    if [ -f "${DIR}/.env" ]; then stage_firewall "${DIR}/.env"; else stage_firewall "${HERE}/.env.mfa-relay.example"; fi

    copy_bundle_files
    if [ ! -f "${DIR}/.env" ]; then
        ( umask 077; cp "${HERE}/.env.mfa-relay.example" "${DIR}/.env" )
    fi
    chmod 600 "${DIR}/.env"
    env_set "${DIR}/.env" TARANAC_VERSION "$ver"
    env_set "${DIR}/.env" IMAGE_PREFIX "$PREFIX"
    env_set "${DIR}/.env" MFA_RELAY_CORE "$CORE"
    env_set "${DIR}/.env" MFA_RELAY_PUBLIC_HOST "$HOST"
    env_set "${DIR}/.env" MFA_RELAY_BIND "$BIND"
    if [ "$CORE_PORT" != 8447 ] || [ -n "$(env_get "${DIR}/.env" MFA_RELAY_CORE_PORT)" ]; then
        env_set "${DIR}/.env" MFA_RELAY_CORE_PORT "$CORE_PORT"
    fi
    INSTALLED=1
    say "wrote ${DIR}/.env (mode 600)."

    install_firewall

    compose up -d || fail "docker compose could not start the relay (above). Files are in ${DIR}; fix the cause and run this again:  sudo $0 --dir ${DIR}"
    say "waiting for the relay to be healthy …"
    wait_healthy || fail "the relay does not come up (above). Fix the value it names in ${DIR}/.env, then:  sudo $0 --dir ${DIR}"
    check_running_image "$img"

    finish "the relay runs: ${HOST} on 443 → ${CORE}:${CORE_PORT}, from ${BIND} (release ${ver})."
    say "HA: list ${BIND} in TARANAC_MFA_APP_RELAYS on EVERY core node, so that moving the relay"
    say "is one command here:  sudo $0 --core <another node> --dir ${DIR}"
    say "On each node, after the change:  ./taranac up -d edge api"
}

# ── move to another core node (HA) ────────────────────────────────────────────
do_move() {
    local port bind src
    need_installed
    CORE="$(printf '%s' "$CORE" | tr -d '[:space:]')"
    check_core "$CORE"
    port="${CORE_PORT:-$(env_get "${DIR}/.env" MFA_RELAY_CORE_PORT)}"; port="${port:-8447}"
    check_port "$port" "--core-port"
    bind="$(env_get "${DIR}/.env" MFA_RELAY_BIND)"
    tcp_reaches "$CORE" "$port" || core_port_silent "$CORE" "$port" "${bind:-<the address of this relay>}"
    src="$(route_src "$CORE")"
    if [ -n "$bind" ] && [ -n "$src" ] && [ "$bind" != "$src" ]; then
        warn "the kernel would reach ${CORE} from ${src}; the relay keeps ${bind} — the address the core nodes list."
    fi
    env_set "${DIR}/.env" MFA_RELAY_CORE "$CORE"
    [ -z "$CORE_PORT" ] || env_set "${DIR}/.env" MFA_RELAY_CORE_PORT "$CORE_PORT"
    compose up -d || fail "docker compose could not recreate the relay (above)."
    wait_healthy || fail "the relay does not come up after the move (above). ${DIR}/.env names ${CORE} now."
    finish "phones are passed to ${CORE}:${port} now."
}

# ── update ────────────────────────────────────────────────────────────────────
# The way back is armed before the first change and fired by the EXIT trap on ANY way
# out but success — a refusal (fail), docker failing, the relay not healthy or not on
# the new image: the relay's files, its release in .env, and its firewall rules (the
# file, the unit, the drop-in and the loaded table) go back to what they were, and the
# relay is started on them.
UPD_ARMED=0; UPD_PREV=""; UPD_HAVE=""
rollback_update() {
    local rc=$? f
    [ "$UPD_ARMED" -eq 1 ] || return 0
    UPD_ARMED=0
    set +e
    [ -z "$STAGED_NFT" ] || rm -f "$STAGED_NFT"
    warn "rolling the relay back to ${UPD_HAVE} …"
    for f in "${SHIPS[@]}" "${SHIPS_IF_PRESENT[@]}"; do
        if [ -f "${UPD_PREV}/${f}" ]; then cp -f "${UPD_PREV}/${f}" "${DIR}/${f}"; else rm -f "${DIR:?}/${f}"; fi
    done
    env_set "${DIR}/.env" TARANAC_VERSION "$UPD_HAVE"
    for f in "nft:${NFT_FILE}" "unit:${UNIT_FILE}" "dropin:${DROPIN_FILE}"; do
        if [ -f "${UPD_PREV}/.${f%%:*}" ]; then cp -f "${UPD_PREV}/.${f%%:*}" "${f#*:}"; else rm -f "${f#*:}"; fi
    done
    systemctl daemon-reload
    if [ -f "$NFT_FILE" ]; then
        systemctl reload "$UNIT_NAME" 2>/dev/null || systemctl start "$UNIT_NAME" \
            || warn "the previous firewall rules did not load:  sudo $0 --firewall --dir ${DIR}"
    fi
    for f in "${SHIPS[@]}" "${SHIPS_IF_PRESENT[@]}" .nft .unit .dropin; do rm -f "${UPD_PREV:?}/${f}"; done
    rmdir "$UPD_PREV" 2>/dev/null
    if compose up -d >/dev/null 2>&1 && wait_healthy; then
        warn "the update was rolled back: the relay runs ${UPD_HAVE} again."
    else
        warn "the update was rolled back to ${UPD_HAVE}, and that does not come up either (above)."
    fi
    exit "$(( rc == 0 ? 1 : rc ))"
}

do_update() {
    local have new img f
    need_installed
    resolve_prefix
    have="$(env_get "${DIR}/.env" TARANAC_VERSION)"
    new="$(release_of "$HERE")"
    printf '%s' "$new" | grep -Eq "$RELEASE_RE" || fail "this bundle's VERSION (${new:-empty}) is not a release number."
    if [ "$new" = "$have" ]; then
        if [ "$HERE" = "$DIR" ]; then
            fail "this is the installed copy (release ${have}). Run --update from the NEW release's bundle:
  unpack taranac-bundle-<release>.tar.gz here and run its  sudo ./mfa-relay-setup.sh --update --from <image.tar>"
        fi
        say "the relay runs ${have} already — the release of this bundle. Nothing to do."
        return 0
    fi
    printf '%s' "$have" | grep -Eq "$RELEASE_RE" || fail "${DIR}/.env names no release to come back to (TARANAC_VERSION=${have:-empty}). Install again instead:  sudo $0 --dir ${DIR}"
    say "the relay runs ${have}; this bundle is ${new}."
    img="${PREFIX}/edge:${new}"
    obtain_image "$img"
    verify_image "$img" "$new"
    # The new release's rules from this relay's values — refused before anything changes.
    stage_firewall "${DIR}/.env"

    # The way back, kept before the first change.
    UPD_PREV="${DIR}/.prev"; UPD_HAVE="$have"
    rm -f "${UPD_PREV}"/* "${UPD_PREV}"/.nft "${UPD_PREV}"/.unit "${UPD_PREV}"/.dropin 2>/dev/null || true
    mkdir -p "$UPD_PREV"
    for f in "${SHIPS[@]}" "${SHIPS_IF_PRESENT[@]}"; do
        [ ! -f "${DIR}/${f}" ] || cp -f "${DIR}/${f}" "${UPD_PREV}/${f}"
    done
    [ ! -f "$NFT_FILE" ] || cp -f "$NFT_FILE" "${UPD_PREV}/.nft"
    [ ! -f "$UNIT_FILE" ] || cp -f "$UNIT_FILE" "${UPD_PREV}/.unit"
    [ ! -f "$DROPIN_FILE" ] || cp -f "$DROPIN_FILE" "${UPD_PREV}/.dropin"
    UPD_ARMED=1
    trap rollback_update EXIT

    copy_bundle_files
    env_set "${DIR}/.env" TARANAC_VERSION "$new"
    install_firewall
    compose up -d || fail "docker compose could not start the relay on ${new} (above)."
    wait_healthy || fail "the relay does not come up on ${new} (above)."
    check_running_image "$img"

    UPD_ARMED=0
    trap - EXIT
    for f in "${SHIPS[@]}" "${SHIPS_IF_PRESENT[@]}" .nft .unit .dropin; do rm -f "${UPD_PREV:?}/${f}"; done
    rmdir "$UPD_PREV" 2>/dev/null || true
    finish "updated to ${new}."
}

# ── status ────────────────────────────────────────────────────────────────────
counter_sum() {  # <comment> — the packets of the rules with that comment, from `nft list`
    awk -v c="comment \"$1\"" 'index($0, c) && match($0, /counter packets [0-9]+/) {
        split(substr($0, RSTART, RLENGTH), a, " "); s += a[3] } END { print s + 0 }'
}

do_status() {
    local st health hello table unit_active unit_enabled drops_client drops_all port bind problems=0 e2e=0
    need_installed
    port="$(env_get "${DIR}/.env" MFA_RELAY_CORE_PORT)"; port="${port:-8447}"
    bind="$(env_get "${DIR}/.env" MFA_RELAY_BIND)"
    printf '\nMFA relay — %s\n' "$DIR"
    printf '  Release:    %s\n' "$(env_get "${DIR}/.env" TARANAC_VERSION)"
    printf '  Phones:     %s on 443\n' "$(env_get "${DIR}/.env" MFA_RELAY_PUBLIC_HOST)"
    printf '  Core:       %s:%s, from %s\n' "$(env_get "${DIR}/.env" MFA_RELAY_CORE)" "$port" "${bind:-(the kernel chooses)}"
    st="$(docker inspect -f '{{.State.Status}} (health: {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}})' "$CONTAINER" 2>/dev/null || echo "not created")"
    printf '  Container:  %s\n' "$st"
    case "$st" in "running (health: healthy)") ;; *) problems=1 ;; esac
    health="$(docker inspect -f '{{if .State.Health}}{{range .State.Health.Log}}{{.Output}}{{end}}{{end}}' "$CONTAINER" 2>/dev/null \
              | awk 'NF { l = $0 } END { print l }' || true)"
    [ -z "$health" ] || printf '  Health:     %s\n' "$health"
    # The relay's hello: its release, told to the core through its own 443 — the last
    # outcome, kept in the container's tmpfs by its healthcheck.
    hello="$(docker exec "$CONTAINER" cat /run/mfa-relay/hello.last 2>/dev/null || true)"
    printf '  Hello:      %s\n' "${hello:-nothing yet (the healthcheck says it every few minutes)}"

    if command -v nft >/dev/null 2>&1 && table="$(nft list table "$NFT_FAMILY" "$NFT_NAME" 2>/dev/null)"; then
        drops_client="$(printf '%s\n' "$table" | counter_sum "per client")"
        drops_all="$(printf '%s\n' "$table" | counter_sum "in all")"
        printf '  Firewall:   table %s loaded; dropped new connections — %s over the per-client limit, %s over the total\n' \
            "$NFT_TABLE" "$drops_client" "$drops_all"
    else
        printf '  Firewall:   table %s NOT loaded — no limit on new connections to 443.  Load it:  sudo %s --firewall --dir %s\n' \
            "$NFT_TABLE" "$0" "$DIR"
        problems=1
    fi
    unit_active="$(systemctl is-active "$UNIT_NAME" 2>/dev/null || true)"
    unit_enabled="$(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || true)"
    printf '  Unit:       %s — %s, %s at boot; %s\n' "$UNIT_NAME" "${unit_active:-unknown}" "${unit_enabled:-not enabled}" \
        "$( [ -f "$DROPIN_FILE" ] && echo "loaded again after nftables.service" || echo "NOT loaded again after nftables.service (no drop-in)")"
    if [ "$unit_enabled" != enabled ] || [ ! -f "$DROPIN_FILE" ]; then problems=1; fi
    host_firewall_check
    if [ -n "$HOSTFW_SAID" ]; then printf '  Host:       ✗ %s\n' "$HOSTFW_SAID"; problems=1
    else printf '  Host:       no ufw or firewalld rule found closing 443\n'
    fi

    if [ "$CHECK" -eq 1 ]; then
        e2e_check || e2e=$?
        if [ "$e2e" -eq 0 ]; then printf '  Path:       ✓ %s\n' "$E2E_SAID"
        else printf '  Path:       ✗ %s\n' "$E2E_SAID"; problems=1
        fi
    else
        printf '  Path:       not checked (--check sends a phone'"'"'s request through to the core)\n'
    fi
    printf '\n'
    [ "$E2E_LIST" -eq 0 ] || core_instructions "${bind:-<the address of this relay>}" "$port"
    return "$problems"
}

# ── uninstall ─────────────────────────────────────────────────────────────────
do_uninstall() {
    local img="" f left
    dir_guard
    if [ "$INSTALLED" -eq 0 ] && [ ! -f "$UNIT_FILE" ] && [ ! -f "$NFT_FILE" ] && [ ! -f "$DROPIN_FILE" ] \
       && ! docker inspect "$CONTAINER" >/dev/null 2>&1; then
        say "no relay is installed here (${DIR}, ${UNIT_FILE}, ${NFT_FILE}) — nothing to remove."
        return 0
    fi
    if [ "$INSTALLED" -eq 1 ]; then
        resolve_prefix
        img="${PREFIX}/edge:$(env_get "${DIR}/.env" TARANAC_VERSION)"
        say "stopping and removing the relay …"
        compose down || fail "docker compose could not remove the relay (above). Nothing else was removed."
    elif docker inspect "$CONTAINER" >/dev/null 2>&1; then
        fail "a container ${CONTAINER} runs, but ${DIR} holds no relay installed by this script — name its directory:  --dir <dir>"
    fi
    if [ -f "$UNIT_FILE" ]; then
        systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
        rm -f "$UNIT_FILE"
    fi
    rm -f "$DROPIN_FILE"
    rmdir "$(dirname "$DROPIN_FILE")" 2>/dev/null || true
    systemctl daemon-reload || true
    if command -v nft >/dev/null 2>&1 && nft list table "$NFT_FAMILY" "$NFT_NAME" >/dev/null 2>&1; then
        nft delete table "$NFT_FAMILY" "$NFT_NAME" || warn "could not delete the table ${NFT_TABLE}:  sudo nft delete table ${NFT_TABLE}"
    fi
    rm -f "$NFT_FILE"
    rmdir "$ETC_DIR" 2>/dev/null || true
    # Only the names this script writes, then the directory if that emptied it. Never a
    # recursive delete: whatever else is in there is somebody's and stays.
    if [ -d "$DIR" ] && [ -f "${DIR}/${MARKER}" ]; then
        for f in "${SHIPS[@]}" "${SHIPS_IF_PRESENT[@]}" .nft .unit .dropin; do rm -f "${DIR:?}/.prev/${f}"; done
        rmdir "${DIR}/.prev" 2>/dev/null || true
        for f in "${OWN[@]}"; do rm -f "${DIR:?}/${f}"; done
        if ! rmdir "$DIR" 2>/dev/null; then
            left="$(find "$DIR" -mindepth 1 -maxdepth 1 -printf '%f ' 2>/dev/null)"
            [ -z "$left" ] || warn "${DIR} stays: it holds what this script did not write (${left})."
        fi
    fi
    say "removed: the relay's container, ${UNIT_NAME} and its nftables.service drop-in, the table ${NFT_TABLE} and their files."
    [ -z "$img" ] || say "its image stays on this host:  docker image rm ${img}"
    cat <<EOF
  On every node of the core, take this relay's address out of TARANAC_MFA_APP_RELAYS, or the
  core keeps checking it and raises an alert. Then, on each node:
      ./taranac up -d edge api
EOF
}

do_firewall() {
    need_installed
    stage_firewall "${DIR}/.env"
    install_firewall
}

case "$MODE" in
    install)   do_install ;;
    move)      do_move ;;
    update)    do_update ;;
    status)    do_status ;;
    firewall)  do_firewall ;;
    uninstall) do_uninstall ;;
esac
