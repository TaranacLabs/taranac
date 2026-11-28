#!/usr/bin/env bash
# =============================================================================
# taranac-module — install a Taranac MODULE on this appliance, over SSH.
#
# /usr/local/sbin/taranac-module is a link to this file in the appliance's bundle
# (lib/taranac-module.sh), so it is updated with the bundle. The console
# wizard (firstboot.sh) deliberately does NOT run this: every module is
# configured with material that is miserable to type on a hypervisor console —
# a 32-character enrollment token, an API token, a TLS key — and trivial to
# paste into an SSH session or drop in over SCP. So the wizard configures the
# operating system and points here.
#
#   Collector       — remote-site configuration collection (no inbound ports)
#   Captive Portal  — standalone portal for a Registration VLAN (host network)
#   Witness         — third etcd voting member for a 2-node HA cluster
#   MFA relay       — DMZ relay of the MFA provider Web App: phones → the core (host 443)
#
# NO IMAGE IS EVER DOWNLOADED. The appliance ships every image it can need, baked
# into the golden disk (deploy/ova/preload-images.sh). If an image is missing
# this script says which one and stops — it does not reach for a registry,
# because the sites these modules live in usually cannot.
#
# CONFIGURATION, unlike images, is small and site-specific, so a module fetches
# its own from the core over HTTPS with the token the operator pasted (the portal
# bundle). A site with no route to the core at install time still installs from a
# file that was downloaded elsewhere — see `portal --bundle` below.
#
# The WITNESS is not configured here at all: it is set up by the bundle's own
# deploy/dist/witness-join.sh, which this installer merely hands over to. That
# script is the single implementation of "become this cluster's arbiter" — it
# fetches the cluster's etcd topology from the primary, gets this host's etcd
# certificate by CSR, writes every variable the compose file interpolates, and
# proves the member is live before saying so. This installer asks for the command
# the primary printed, checks the image is on this disk, and gets out of the way.
#
# Collector and Captive Portal may share one appliance: the collector publishes
# no port and the portal takes the host network, so they do not collide. Whether
# they SHOULD share depends on the segment — see the note the menu prints.
# The MFA relay faces the internet, and two modules may not share its appliance: the
# portal (both take 443 on the host network) and the witness (an etcd voter of the
# cluster does not sit on a host the internet reaches). Each refuses the other. The
# collector may, with a warning: it needs a path into the management network, which a
# host in the DMZ should not have.
#
# The MFA RELAY, like the witness, is set up by the bundle's own script
# (deploy/dist/mfa-relay-setup.sh), which this installer hands two answers to: the
# core node's IPv4 address and the name the phones open. That script checks the host,
# the image and the path to the core, installs the host's limit on new connections
# to 443 (nftables) and says what the core needs — on a bundle host and here alike.
#
# Collector and Captive Portal each ask for exactly TWO things — the core's URL
# and the one-time token, both shown together in the core's UI — and then fetch
# whatever else they need (the portal, its deployment bundle) over that channel.
# Neither asks for a file, and neither asks about TLS trust: the core's
# certificate is pinned on first contact, the same bargain the product already
# makes with device SSH host keys.
#
# (The core ALSO prints a ready-to-run join command. That is for installing from
# the bundle on an ordinary host, where the operator is already at a shell — not
# for this wizard, where two short answers beat pasting a multi-line command.)
#
# Usage:  sudo taranac-module            # menu
#         sudo taranac-module collector  # straight to one module
#         sudo taranac-module --list     # what is installed here
#
#         sudo taranac-module collector --status
#             what it is doing, from local state — works with the core unreachable
#         sudo taranac-module collector --uninstall [--force]
#             remove it from THIS appliance (the core keeps its row — delete there too)
#         sudo taranac-module collector --reset-trust
#         sudo taranac-module portal --status
#         sudo taranac-module portal --uninstall
#         sudo taranac-module portal --reset-trust
#             re-pin the core's TLS certificate after it was legitimately
#             replaced (the module refuses to talk to an unexpected one)
#         sudo taranac-module portal --bundle /path/to/captive-portal-<slug>.tar.gz
#             install from a bundle downloaded elsewhere — for a site with no
#             route to the core at install time
#         sudo taranac-module mfa-relay
#         sudo taranac-module mfa-relay --status [--check]
#             --check also sends a phone's request through the relay to the core
#         sudo taranac-module mfa-relay --core <IPv4>
#             pass phones to another core node (HA)
#         sudo taranac-module mfa-relay --update [--from /path/to/edge-<release>.tar]
#             to the release of this appliance's bundle (refresh the bundle first)
#         sudo taranac-module mfa-relay --firewall
#             load the limit on new connections to 443 again, after editing its .env
#         sudo taranac-module mfa-relay --uninstall
#         sudo env COLLECTOR_CA_FILE=/path/ca.crt taranac-module collector
#         sudo env PORTAL_CA_FILE=/path/ca.crt taranac-module portal
#             verify the core against a CA bundle instead of pinning it
#
#             `sudo env VAR=…` and not `VAR=… sudo …`: the env_reset default drops
#             the variable in the first form, silently — the operator asks for
#             strict verification and gets pinning, with no error to notice.
#             (`sudo VAR=… cmd` does work under this appliance's sudoers, measured;
#             but it depends on sudoers, and `env` is an ordinary command that sets
#             what it is told, so this form works everywhere.)
# =============================================================================
set -uo pipefail

MODULES_DIR="${TARANAC_MODULES_DIR:-/opt/taranac/modules}"

# The bundle this installer reads is the one it ships in. /usr/local/sbin/taranac-module
# is a link to <root>/lib/taranac-module.sh (the image makes it; on an appliance issued
# before 1.4.0 its first update does — lib/bundle-layout.sh), so the file, resolved
# through the link, sits in <root>/lib/ and <root> is the bundle: /opt/taranac as
# shipped (flat), or /opt/taranac/dist on an image built from the repository's deploy/.
# A copy anywhere else (the frozen copy of an older image) knows no bundle of its own
# and reads /opt/taranac, as it always did — there, both layouts are legitimate and
# preload-images.sh resolves them the same way: keep the two in step, a module that
# cannot find its compose file is a dead appliance. TARANAC_BUNDLE_DIR names the
# bundle outright (tests, a bundle elsewhere); TARANAC_HOST_ROOT (tests only, as in
# bundle-layout.sh) is put in front of /opt/taranac, so a test host that has one of its
# own still runs the frozen copy's branch.
_module_file="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
_module_root="$(cd "$(dirname "${_module_file}")/.." 2>/dev/null && pwd || true)"
if [ -n "${TARANAC_BUNDLE_DIR:-}" ] || [ "$(basename "$(dirname "${_module_file}")")" != lib ] \
   || [ ! -f "${_module_root}/docker-compose.yml" ]; then
    BUNDLE_DIR="${TARANAC_BUNDLE_DIR:-${TARANAC_HOST_ROOT:-}/opt/taranac}"
    DIST_DIR="${BUNDLE_DIR}/dist"
    [ -f "${DIST_DIR}/docker-compose.yml" ] || DIST_DIR="${BUNDLE_DIR}"
else
    DIST_DIR="${_module_root}"
    BUNDLE_DIR="${DIST_DIR}"
    [ "$(basename "${DIST_DIR}")" != dist ] || BUNDLE_DIR="$(dirname "${DIST_DIR}")"
fi
unset _module_file _module_root

c_bold=$'\033[1m'; c_dim=$'\033[2m'; c_red=$'\033[31m'; c_grn=$'\033[32m'; c_reset=$'\033[0m'

info() { printf '   %s\n' "$*"; }
warn() { printf '   %s%s%s\n' "$c_red" "$*" "$c_reset"; }
ok()   { printf '   %s%s%s\n' "$c_grn" "$*" "$c_reset"; }
die()  { printf '\n   %s%s%s\n\n' "$c_red" "$*" "$c_reset" >&2; exit 1; }

banner() {
    printf '\n   %sTaranac — Module Installer%s\n' "$c_bold" "$c_reset"
    printf '   %s%s%s\n\n' "$c_dim" "offline: every image is already on this disk" "$c_reset"
}

# ── Guards ───────────────────────────────────────────────────────────
[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo taranac-module ${1:-}"
command -v docker >/dev/null 2>&1 || die "docker is not installed on this appliance"

# The one rule this installer exists to keep: never pull.
#
# <var> is the environment variable that overrides the image, and it is OPTIONAL
# on purpose: a module whose compose file pins the image as a LITERAL has no such
# variable, and offering one there would be a lie — the deployment would go on
# using the pinned tag while the gate validated something else. Pass "" for those
# and this says so plainly instead.
require_image() {
    local img="$1" role="$2" var="${3:-}"
    if ! docker image inspect "$img" >/dev/null 2>&1; then
        warn "The ${role} image is not on this appliance:"
        warn "    ${img}"
        printf '\n'
        info "This appliance installs offline and never downloads anything."
        info "Images present here:"
        docker image ls --format '{{.Repository}}:{{.Tag}}' \
            | grep -iE 'taranac|etcd' | sort -u | sed 's/^/       /' | head -20 || true
        printf '\n'
        if [ -n "$var" ]; then
            info "If the version differs, name the image you do have:"
            info "    sudo env ${var}=<image> taranac-module ${role}"
        else
            info "This image is pinned by the deployment itself, so there is nothing to"
            info "override here: naming another one would not change what is started."
            info "Use an appliance built for this release, or load that exact image."
        fi
        die "nothing was installed"
    fi
}

ask() {  # ask <prompt> [default] → echoes the answer
    local prompt="$1" dflt="${2:-}" ans
    if [ -n "$dflt" ]; then read -rp "   ${prompt} [${dflt}]: " ans; echo "${ans:-$dflt}"
    else read -rp "   ${prompt}: " ans; echo "$ans"; fi
}

ask_secret() {  # hidden input — for values an operator TYPES, not pastes
    local prompt="$1" ans
    # The newline must go to stderr: stdout is captured by the caller's $(...),
    # so printing it there swallows the line break and the next prompt lands on
    # the same line as this one.
    read -rsp "   ${prompt}: " ans; printf '\n' >&2; echo "$ans"
}

ask_token() {  # a pasted one-time secret — SHOWN, deliberately
    local prompt="$1" ans
    # Hiding this is the wrong instinct. It is pasted, not typed; it is on screen
    # in the core's UI already; it is single-use and short-lived. Hiding it only
    # removes the operator's ability to see that the paste landed intact — and a
    # truncated or stale paste then surfaces minutes later as an opaque 422 from
    # a container that is already restart-looping.
    read -rp "   ${prompt}: " ans
    echo "$ans"
}

# Refuse an obviously-wrong token HERE, where the operator can still fix it by
# looking at the screen they copied from — rather than after the container is up
# and failing enrollment against the core.
check_token_shape() {  # <token> <what the core calls it>
    local tok="$1" what="$2"
    case "$tok" in
        *[!A-Za-z0-9_-]*) die "that does not look like ${what} — it contains characters a token never has.
   Copy it again from the core; nothing but the token itself should be pasted." ;;
    esac
    [ "${#tok}" -ge 20 ] || die "that looks too short for ${what} (${#tok} characters).
   Copy the whole value from the core — it is about 43 characters long."
}

# Replace a file by RENAME, never in place.
#
# The module containers chown their config mounts to their own runtime user (the
# collector must be able to blank a spent token), and that chown reaches THROUGH
# the bind mount to the file here on the host. A second install then cannot
# truncate a 0600 file it no longer owns, and the operator is told "Permission
# denied" while merely retrying with a fresh token. Renaming needs permission on
# the DIRECTORY — which we have — and never on the file, which we may not own.
replace_file() {  # <destination> <mode> ; content on stdin
    local dst="$1" mode="$2" tmp="$1.tmp.$$"
    ( umask 077; cat > "$tmp" ) || die "cannot write next to ${dst}"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$dst" || { rm -f "$tmp"; die "cannot replace ${dst}"; }
}

taranac_version() {
    [ -f "${DIST_DIR}/VERSION" ] && head -1 "${DIST_DIR}/VERSION" | tr -d '[:space:]' || echo latest
}

# =====================================================================
# Collector
# =====================================================================
# Ask for the two things a module needs to reach the core: where it is, and the
# one-time secret that proves this box may attach.
#
# TWO QUESTIONS, NOT A PASTED COMMAND. The core also prints a ready-to-run join
# command, but that is for installing from the BUNDLE on an ordinary host, where
# the operator is already at a shell and can simply run it. Here they are inside
# a wizard: pasting a multi-line shell command into a prompt is awkward, and the
# natural thing to copy out of the UI is the token, which then answers the wrong
# question. So we ask plainly, in the order the UI presents them.
JOIN_CORE=""; JOIN_TOKEN=""
ask_core_and_token() {   # $1 = where the core shows them, $2 = URL example
    local where="$1" example="$2"
    info "In the core: ${where}"
    JOIN_CORE=$(ask "Core URL (e.g. ${example})")
    [ -n "$JOIN_CORE" ] || die "the core URL is required — it is shown next to the token"
    case "$JOIN_CORE" in
        https://*) ;;
        http://*)  die "the core URL must be https:// — this channel carries device credentials.
   Got: ${JOIN_CORE}" ;;
        *)         die "the core URL must start with https://, got: ${JOIN_CORE}" ;;
    esac
    JOIN_TOKEN=$(ask_token "Token (paste)")
    [ -n "$JOIN_TOKEN" ] || die "the token is required"
    check_token_shape "$JOIN_TOKEN" "a token from the core"
}

install_collector() {
    local dir="${MODULES_DIR}/collector" ver img core token ca_src poll trust
    ver="$(taranac_version)"
    img="${COLLECTOR_IMAGE:-ghcr.io/taranaclabs/taranac/collector:${ver}}"

    printf '\n   %sCollector%s — collects device configurations for one site.\n' "$c_bold" "$c_reset"
    info "It dials home to the core; it opens no port and needs no inbound firewall rule."
    info "It DOES need to reach this site's devices over SSH/SCP."
    printf '\n'
    # The same warning as the relay's beside a collector — whichever came first.
    if [ -f "${MODULES_DIR}/mfa-relay/docker-compose.mfa-relay.yml" ]; then
        warn "The MFA relay runs on this appliance. The collector needs a path into the"
        warn "management network, and the relay puts this appliance where the internet reaches"
        warn "it: in a DMZ, a collector is a way in. Prefer separate appliances."
        printf '\n'
    fi

    require_image "$img" collector COLLECTOR_IMAGE

    # The collector gateway mounts under /api/v1 and the request signature covers
    # the full path, so the base URL must carry that prefix — which is why the UI
    # shows it that way and the example repeats it.
    ask_core_and_token "Settings → System → Collectors → <collector> → Issue enrollment token" "https://taranac.example.com/api/v1"
    core="$JOIN_CORE"; token="$JOIN_TOKEN"

    # Trust needs no answer: the collector pins the core's certificate on first
    # contact. An operator who wants CA verification instead names the file up
    # front (sudo env COLLECTOR_CA_FILE=… taranac-module collector) — a deliberate
    # act, not a question everyone has to answer to get started.
    ca_src="${COLLECTOR_CA_FILE:-}"
    if [ -n "$ca_src" ]; then
        [ -f "$ca_src" ] || die "CA file not found: ${ca_src}"
        openssl x509 -in "$ca_src" -noout >/dev/null 2>&1 || die "not a PEM certificate: ${ca_src}"
        trust="CA bundle ${ca_src}"
    else
        trust="pinned on first contact"
    fi

    poll=$(ask "Poll interval, seconds" "30")
    # Validated here, not by the daemon: a non-numeric or zero answer is rejected
    # by the config model at startup, and the operator would then be shown this
    # installer's generic "the token was probably already used" advice — pointing
    # at the wrong cause entirely.
    case "$poll" in
        ''|*[!0-9]*) die "the poll interval must be a whole number of seconds, got: ${poll}" ;;
    esac
    [ "$poll" -ge 5 ] || die "the poll interval must be at least 5 seconds, got: ${poll}"

    mkdir -p "$dir"
    printf '%s' "$token" | replace_file "${dir}/enrollment-token" 600
    # The DHCP Probe setting, decided before the file is rewritten — the same rule
    # as collector-join.sh: a new collector listens; a re-join keeps the value the
    # file names; a file that does not name it (joined before the probe existed)
    # stays without the line, so the daemon's own default (off) holds.
    local dhcp_probe
    if [ ! -f "${dir}/collector.env" ]; then
        dhcp_probe="true"
    else
        dhcp_probe="$(sed -n 's/^[[:space:]]*COLLECTOR_DHCP_PROBE_ENABLED=//p' "${dir}/collector.env" | tail -n 1 | tr -d '\r')"
    fi
    # LLDP / CDP announcing, the same rule as collector-join.sh: a re-join keeps the
    # value the file names; otherwise true — the image's own default too.
    local lldp_announce cdp_announce
    if [ ! -f "${dir}/collector.env" ]; then
        lldp_announce="true"
        cdp_announce="true"
    else
        lldp_announce="$(sed -n 's/^[[:space:]]*LLDP_ANNOUNCE=//p' "${dir}/collector.env" | tail -n 1 | tr -d '\r')"
        cdp_announce="$(sed -n 's/^[[:space:]]*CDP_ANNOUNCE=//p' "${dir}/collector.env" | tail -n 1 | tr -d '\r')"
    fi
    {
        echo "# Written by taranac-module — Taranac standalone collector."
        echo "COLLECTOR_CORE_BASE_URL=${core}"
        echo "COLLECTOR_POLL_INTERVAL_S=${poll}"
        # The image's healthcheck compares the liveness file's age against
        # COLLECTOR_HEALTH_MAX_AGE_S, which defaults to 130s — and the daemon
        # touches that file once per poll. Widening the interval without widening
        # this leaves a perfectly healthy collector permanently `unhealthy`: it
        # polls, it collects, and every status display calls it broken. Derive it
        # so the two cannot drift, with room for a slow round-trip.
        # Floored at the image default so the common 30s answer keeps exactly
        # today's slack — this widens for slow sites, it never tightens.
        _max_age=$(( poll * 3 + 30 )); [ "$_max_age" -lt 130 ] && _max_age=130
        echo "COLLECTOR_HEALTH_MAX_AGE_S=${_max_age}"
        if [ -n "$ca_src" ]; then
            echo "COLLECTOR_CA_CERT_PATH=/etc/taranac-collector/ca.crt"
        else
            echo "COLLECTOR_TLS_TRUST=pin"
        fi
        # A collector joined now listens for DHCP out of the box (passive, UDP/67),
        # as collector-join.sh writes it; one joined earlier keeps what it had.
        if [ -n "$dhcp_probe" ]; then
            echo "# DHCP Probe listening point (passive, UDP/67). Set to false to switch it off."
            echo "COLLECTOR_DHCP_PROBE_ENABLED=${dhcp_probe}"
        fi
        echo "# LLDP / CDP announcing on the physical interfaces. Set to false to switch one off."
        echo "LLDP_ANNOUNCE=${lldp_announce:-true}"
        echo "CDP_ANNOUNCE=${cdp_announce:-true}"
    } > "${dir}/collector.env"
    chmod 600 "${dir}/collector.env"
    cp "${DIST_DIR}/docker-compose.collector.yml" "${dir}/docker-compose.yml"
    {
        echo "COLLECTOR_IMAGE=${img}"
        echo "TARANAC_VERSION=${ver}"
        # The CA mount is optional; compose falls back to /dev/null when unset.
        [ -n "$ca_src" ] && echo "COLLECTOR_CA_FILE=./ca.crt"
    } > "${dir}/.env"
    [ -n "$ca_src" ] && replace_file "${dir}/ca.crt" 644 < "$ca_src"

    # Timestamp BEFORE starting, so a re-install never reads success out of the
    # previous run's log.
    # The trailing Z matters: `docker logs --since` reads a timestamp without a
    # zone as the DAEMON's local time, so on a box that is not on UTC this would
    # silently widen the window and surface an error from a previous attempt as
    # if it were this one's.
    local since; since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    ( cd "$dir" && docker compose up -d ) || die "the collector did not start — see: docker compose -f ${dir}/docker-compose.yml logs"

    printf '\n'
    info "Files written to ${dir}. Waiting for the collector to attach to the core…"
    if wait_for_collector "$since"; then
        printf '\n'
        ok "Collector attached to ${core}"
        info "Trust:   ${trust}"
        info "Core UI: Settings → System → Collectors — it is there now."
        if [ -z "$ca_src" ]; then
            printf '\n'
            info "If the core's certificate is ever replaced, the collector stops and says so."
            info "Re-pin it with:  sudo taranac-module collector --reset-trust"
        fi
        printf '\n'
        return 0
    fi

    # Reaching here means the container is up but did NOT attach. Saying
    # "installed" now would be the worst outcome of all: the operator walks away,
    # the container quietly restart-loops, and the collector never appears in the
    # core. Report the daemon's own words and fail.
    printf '\n'
    warn "The collector started but did NOT attach to the core."
    if [ -n "$COLLECTOR_FAILURE" ]; then
        info ""
        printf '   %s\n' "$COLLECTOR_FAILURE"
        info ""
    fi
    info "It keeps retrying, so fixing the cause is enough — no need to uninstall."
    info "Most often the token was already used or superseded: issue a FRESH one"
    info "(Settings → System → Collectors → <collector> → Issue enrollment token) and run this again."
    info "Full log:  docker logs -f taranac-collector"
    printf '\n'
    return 1
}

# Watch the collector's log until it either attaches or names a reason. Returns 0
# on success; on failure leaves the daemon's own error line in COLLECTOR_FAILURE.
#
# An installer that reports success it has not verified is worse than one that is
# slow: the container restart-loops out of sight, and the operator only finds out
# when someone asks why the site never reported a configuration.
COLLECTOR_FAILURE=""
wait_for_collector() {
    local since="$1" waited=0 log
    COLLECTOR_FAILURE=""
    while [ "$waited" -lt 60 ]; do
        log="$(docker logs --since "$since" taranac-collector 2>&1 || true)"
        case "$log" in
            *"collector enrolled;"*|*"collector started ("*) return 0 ;;
        esac
        COLLECTOR_FAILURE="$(printf '%s\n' "$log" | grep -m1 'cannot start:' || true)"
        # Keep watching for a little while even after the first error — a slow
        # core or a brief DNS hiccup resolves itself on the next retry. But a
        # cause that is still there after a couple of attempts (a spent token,
        # the usual one) will not fix itself, and making the operator stare at a
        # spinner for a full minute to be told that is its own small insult.
        if [ -n "$COLLECTOR_FAILURE" ] && [ "$waited" -ge 15 ]; then
            return 1
        fi
        sleep 3
        waited=$((waited + 3))
    done
    return 1
}

# What this collector is doing, answered from LOCAL state only — no network call.
# This is the command an operator runs when the core is unreachable; making it
# depend on the very connection under suspicion would defeat its purpose.
status_collector() {
    local dir="${MODULES_DIR}/collector" last_err
    [ -f "${dir}/docker-compose.yml" ] || die "no collector is installed on this appliance"
    printf '\n   %sCollector%s\n\n' "$c_bold" "$c_reset"
    info "Core:      $(grep -E '^COLLECTOR_CORE_BASE_URL=' "${dir}/collector.env" 2>/dev/null | cut -d= -f2-)"
    info "Container: $(docker inspect taranac-collector --format '{{.State.Status}} (health: {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}})' 2>/dev/null || echo 'not created')"
    ( cd "$dir" && docker compose run --rm --no-deps --entrypoint sh collector -c '
        d=/var/lib/taranac-collector
        [ -f "$d/identity/fingerprint" ] \
          && echo "   Enrolled:  yes (key-id $(cut -c1-16 "$d/identity/fingerprint")…)" \
          || echo "   Enrolled:  NO — it has not attached to the core yet"
        [ -f "$d/identity/core.pem" ] && echo "   Core cert: pinned $(openssl x509 -in "$d/identity/core.pem" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d ":" | tr "A-F" "a-f" | cut -c1-16)…"
        [ -f "$d/alive" ] && echo "   Last poll: $(( $(date +%s) - $(date -r "$d/alive" +%s) ))s ago" || echo "   Last poll: never"
    ' 2>/dev/null ) || warn "could not read the state volume"
    # Only errors since the last successful start: a collector that failed and then
    # attached is HEALTHY, and presenting its last historical failure as the current
    # state is exactly the stale-reporting habit this installer stopped.
    last_err="$( cd "$dir" && docker compose logs --no-color --tail 500 collector 2>/dev/null \
        | awk '/collector started \(/ { err=""; next } /ERROR/ { err=$0 } END { if (err != "") print err }' )"
    if [ -n "$last_err" ]; then
        info "Last error (since it last started):"; printf '   %s\n' "$last_err"
    else
        info "Errors:    none since it last started"
    fi
    printf '\n'
}

# Remove the collector from THIS appliance. Local only, deliberately: it does NOT
# delete the collector on the core, because a box being decommissioned often can
# no longer reach it — and an uninstall that fails exactly then does not work.
# The two halves stay independent, and each names the other.
uninstall_collector() {
    local dir="${MODULES_DIR}/collector" pending force="${1:-}"
    [ -f "${dir}/docker-compose.yml" ] || die "no collector is installed on this appliance"

    # The outbox holds results already COLLECTED but not yet accepted by the core.
    # They exist ONLY here — the devices were read and the configurations are
    # nowhere else. Refuse rather than discard history in silence.
    pending="$( cd "$dir" && docker compose run --rm --no-deps --entrypoint python collector -c "
import sqlite3
try: print(sqlite3.connect('/var/lib/taranac-collector/outbox.sqlite3').execute('select count(*) from outbox').fetchone()[0])
except Exception: print(0)" 2>/dev/null | tr -dc '0-9' )"
    if [ "${pending:-0}" -gt 0 ] && [ "$force" != "--force" ]; then
        die "the outbox still holds ${pending} collected result(s) the core has not accepted.
   They exist only on this appliance — removing the collector discards them. Let it
   drain (it retries on its own), or accept the loss explicitly:
       sudo taranac-module collector --uninstall --force"
    fi

    printf '\n   Removing the collector from this appliance…\n'
    ( cd "$dir" && docker compose down -v ) || die "could not bring the collector down"
    rm -rf "$dir"
    ok "Collector removed — container, state volume (identity, pinned certificate, outbox) and config are gone."
    info "It still EXISTS on the core: delete it there too, or it stays in the list"
    info "for ever as offline —  Settings → System → Collectors → <this one> → Delete."
    printf '\n'
}


# Forget the pinned core certificate and restart — the recovery path after the
# core's certificate was legitimately replaced. Deleting the pin inside the
# volume (rather than setting a flag that stays set) keeps this a one-shot act:
# a pin that re-learns itself on every restart is not a pin.
reset_collector_trust() {
    local dir="${MODULES_DIR}/collector"
    [ -f "${dir}/docker-compose.yml" ] || die "no collector is installed on this appliance"
    printf '\n   %sCollector%s — clearing the pinned core certificate.\n\n' "$c_bold" "$c_reset"
    ( cd "$dir" && docker compose run --rm --no-deps --entrypoint rm collector \
        -f /var/lib/taranac-collector/identity/core.pem ) \
        || die "could not clear the pin — see: docker compose -f ${dir}/docker-compose.yml logs"
    # --force-recreate: the pin is read at start; a plain `up -d` leaves a running
    # collector on the old pin (collector-join.sh --reset-trust, the same cure).
    ( cd "$dir" && docker compose up -d --force-recreate --no-deps collector ) || die "the collector did not restart"
    ok "Pin cleared — the collector will trust whatever the core presents next."
    info "Check:   docker logs -f taranac-collector"
    printf '\n'
}

# =====================================================================
# Captive Portal
# =====================================================================
# Learn the core's TLS certificate — the whole chain it presents, unverified,
# because this IS the act of learning what to trust. The chain rather than the
# leaf: OpenSSL would accept the leaf alone, but carrying the issuers costs
# nothing and does not lean on that. The name in the core URL must appear in the
# certificate's SANs, because nginx on the portal checks it (an appliance reached
# by IP carries an IP SAN for exactly this — commit d06f19e0).
probe_core_chain() {  # <url> → PEM chain on stdout
    local url="$1" hostport host port rest sni=()
    hostport="${url#*://}"; hostport="${hostport%%/*}"
    if [ "${hostport#\[}" != "$hostport" ]; then       # bracketed IPv6 literal
        host="${hostport%%]*}"; host="${host#[}"
        rest="${hostport##*]}"; port="${rest#:}"
    else
        host="${hostport%%:*}"; port="${hostport##*:}"
        [ "$port" = "$host" ] && port=""
    fi
    [ -n "$port" ] || port=443
    # SNI carries host NAMES only — an IP literal there is invalid.
    case "$host" in *[a-zA-Z]*) sni=(-servername "$host") ;; esac
    openssl s_client -showcerts "${sni[@]}" -connect "${host}:${port}" </dev/null 2>/dev/null \
        | awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/'
}

leaf_fingerprint() {  # SHA-256 of the FIRST certificate in a PEM file
    awk '/BEGIN CERTIFICATE/{c++} c==1{print} /END CERTIFICATE/{if (c==1) exit}' "$1" \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null \
        | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'
}

core_root() {  # base URL without a trailing /api/v1 (we append the path ourselves)
    local u="${1%/}"
    printf '%s' "${u%/api/v1}"
}

install_portal() {
    local dir="${MODULES_DIR}/captive-portal" ver img bundle token core trust want pinned presented
    local anchor="" core_base="" http="" fetched=""
    ver="$(taranac_version)"
    img="${PORTAL_IMAGE:-ghcr.io/taranaclabs/taranac/captive-portal:${ver}}"
    bundle="${1:-}"   # --bundle <path>: an already-downloaded archive (offline)
    # Is a portal already installed here? portal.conf is a bind-mounted FILE, so a
    # freshly fetched one is not picked up by `up -d` — nothing about the container
    # definition changed — and nginx would keep serving the old config. Checked
    # before anything is written, and acted on after the start below.
    local reinstall=0
    [ -f "${dir}/docker-compose.yml" ] && reinstall=1

    printf '\n   %sCaptive Portal%s — one standalone portal for a Registration VLAN.\n' "$c_bold" "$c_reset"
    info "It takes the HOST network: it binds 80/443 (portal), 53 (DNS) and 67 (DHCP)."
    printf '\n'
    [ -f "${MODULES_DIR}/mfa-relay/docker-compose.mfa-relay.yml" ] && die "the MFA relay is installed on this appliance, and it holds 443 on the host network —
   the portal needs that port too. Use another appliance for the portal, or remove the
   relay first:  sudo taranac-module mfa-relay --uninstall"

    require_image "$img" portal PORTAL_IMAGE

    # Trust needs no answer: the portal pins the core's certificate on first
    # contact. An operator who wants CA verification instead names the file up
    # front (sudo env PORTAL_CA_FILE=… taranac-module portal) — a deliberate act,
    # not a question everyone has to answer to get started. Checked here, before
    # anything is fetched or written, so a typo costs nothing.
    if [ -n "${PORTAL_CA_FILE:-}" ]; then
        [ -f "$PORTAL_CA_FILE" ] || die "CA file not found: ${PORTAL_CA_FILE}"
        openssl x509 -in "$PORTAL_CA_FILE" -noout >/dev/null 2>&1 \
            || die "not a PEM certificate: ${PORTAL_CA_FILE}"
    fi

    if [ -n "$bundle" ]; then
        # OFFLINE PATH. A site may have no route to the core at install time; the
        # operator then downloads the bundle in the UI, copies it here and names it.
        [ -f "$bundle" ] || die "bundle not found: ${bundle}"
        tar tzf "$bundle" >/dev/null 2>&1 || die "not a readable .tar.gz: ${bundle}"
        info "Using the bundle already on this appliance: ${bundle}"
    else
        # ONLINE PATH — one pasted line and the appliance fetches its own bundle.
        # The archive carries this portal's API token, so trust in the core is
        # established BEFORE the first request, not after.
        #
        # The portal reaches the core at its ROOT (its nginx appends
        # /api/v1/captive-portal/ itself), unlike the collector, whose signed
        # paths make the /api/v1 prefix part of the base URL. Hence the differing
        # examples — the same mistake in either direction produces a 404.
        ask_core_and_token "NAC → Captive Portals → <portal> → Deployment → Generate Token" \
                           "https://taranac.example.com"
        core="$JOIN_CORE"; token="$JOIN_TOKEN"

        core_base="$(core_root "$core")"
        bundle="$(mktemp -t portal-bundle.XXXXXX.tar.gz)"; fetched="$bundle"
        anchor="$(mktemp -t core-ca.XXXXXX.pem)"

        if [ -n "${PORTAL_CA_FILE:-}" ]; then
            cp "$PORTAL_CA_FILE" "$anchor"
            trust="ca"
        else
            probe_core_chain "$core_base" > "$anchor"
            [ -s "$anchor" ] || die "could not reach ${core_base} to read its TLS certificate.
   If this site has no route to the core, download the bundle in the UI and install it offline:
       sudo taranac-module portal --bundle /path/to/captive-portal-<slug>.tar.gz"
            trust="pin"
            # Re-installing over an existing portal must not quietly adopt a different
            # certificate. Re-running this is a normal thing to do, and it is the one
            # moment where silently trusting something new would undo every check made
            # since the first install. Clearing a pin stays a deliberate act.
            if [ -f "${dir}/certs/core-ca.pem" ]; then
                pinned="$(leaf_fingerprint "${dir}/certs/core-ca.pem")"
                presented="$(leaf_fingerprint "$anchor")"
                if [ "$pinned" != "$presented" ]; then
                    warn "The core presented a different TLS certificate than the one pinned here."
                    info "   pinned now: ${pinned}"
                    info "   presented:  ${presented}"
                    die "If the core's certificate was legitimately replaced, re-pin deliberately:
       sudo taranac-module portal --reset-trust
   If it was not, someone is answering for the core — do not clear the pin."
                fi
                cp "${dir}/certs/core-ca.pem" "$anchor"
                info "Core certificate still matches the pin: ${pinned}"
            else
                info "Core certificate pinned: $(leaf_fingerprint "$anchor")"
            fi
        fi

        info "Fetching this portal's deployment bundle from the core…"
        # The token header on curl's stdin (-H @-), never in its argv: an argument
        # is readable in `ps` by every user of this host.
        http=$(printf 'X-Portal-Token: %s\n' "$token" | curl -sS --cacert "$anchor" -o "$bundle" -w '%{http_code}' \
            -H @- \
            "${core_base}/api/v1/captive-portal/bootstrap-bundle?trust=${trust}" 2>&1) \
            || die "could not fetch the bundle: ${http}
   If the core's certificate does not cover the address you used, the name must be in its SANs.
   If this site has no route to the core, install a downloaded bundle instead:
       sudo taranac-module portal --bundle /path/to/captive-portal-<slug>.tar.gz"
        case "$http" in
            200) ;;
            401|403) die "the core rejected this token (HTTP ${http}) — generate a fresh one:
   NAC → Captive Portals → <portal> → Deployment → Generate Token" ;;
            404) die "this core has no bootstrap-bundle endpoint (HTTP 404) — it is older than this appliance.
   Download the bundle in the UI and install it offline:
       sudo taranac-module portal --bundle /path/to/captive-portal-<slug>.tar.gz" ;;
            *)   die "the core answered HTTP ${http} for the bundle" ;;
        esac
        tar tzf "$bundle" >/dev/null 2>&1 || die "what the core returned is not a readable .tar.gz"
    fi

    mkdir -p "$dir"
    tar xzf "$bundle" -C "$dir" --strip-components=1 || die "could not unpack ${bundle}"
    # A fetched archive holds the portal's token — do not leave it in /tmp.
    [ -n "$fetched" ] && rm -f "$fetched"
    [ -f "${dir}/docker-compose.yml" ] && [ -f "${dir}/.env" ] \
        || die "this archive is not a portal bundle (no docker-compose.yml/.env inside)"

    # Version skew: the core that generated the bundle may be newer than the
    # images baked into this appliance. Say so and pin to what is actually here,
    # rather than failing on a tag that was never downloaded.
    want=$(grep -E '^PORTAL_IMAGE=' "${dir}/.env" | head -1 | cut -d= -f2-)
    if [ -n "$want" ] && [ "$want" != "$img" ]; then
        warn "The bundle asks for ${want}"
        info "This appliance has  ${img}"
        info "Installing the image that is here."
    fi
    if grep -qE '^PORTAL_IMAGE=' "${dir}/.env"; then
        sed -i "s|^PORTAL_IMAGE=.*|PORTAL_IMAGE=${img}|" "${dir}/.env"
    else
        printf 'PORTAL_IMAGE=%s\n' "$img" >> "${dir}/.env"
    fi

    # The core fills the token into the fetched bundle's .env. A hand-downloaded
    # bundle carries a placeholder instead, so ask — but only then, and never of
    # an operator who already handed the token over in the pasted line.
    if grep -qE '^PORTAL_API_TOKEN=(<YOUR_API_TOKEN>)?$' "${dir}/.env"; then
        [ -n "${token:-}" ] || {
            info "API token — from the core: NAC → Captive Portals → <portal> → Generate Token."
            token=$(ask_token "Portal API token (paste, or empty to edit .env later)")
        }
        if [ -n "${token:-}" ]; then
            sed -i "s|^PORTAL_API_TOKEN=.*|PORTAL_API_TOKEN=${token}|" "${dir}/.env"
        else
            warn "No token set — the portal will not reach the core until you set"
            warn "PORTAL_API_TOKEN in ${dir}/.env and run: docker compose up -d"
        fi
    fi

    # Trust, written where both nginx and the container's startup check look.
    # An offline bundle brings no anchor, so learn it here if the appliance can
    # reach the core; if it cannot, the container learns it on its first start.
    if [ -z "$anchor" ] && [ -z "${PORTAL_CA_FILE:-}" ]; then
        core=$(grep -E '^BACKEND_API_URL=' "${dir}/.env" | head -1 | cut -d= -f2-)
        core_base="$(core_root "$core")"
        trust="pin"
        if [ -n "$core" ]; then
            anchor="$(mktemp -t core-ca.XXXXXX.pem)"
            probe_core_chain "$core_base" > "$anchor"
            if [ -s "$anchor" ]; then
                info "Core certificate pinned: $(leaf_fingerprint "$anchor")"
            else
                rm -f "$anchor"; anchor=""
                warn "${core} did not answer — the portal will pin the core itself on first contact."
            fi
        fi
    elif [ -z "$anchor" ]; then
        anchor="$(mktemp -t core-ca.XXXXXX.pem)"
        cp "$PORTAL_CA_FILE" "$anchor"
        trust="ca"
    fi
    if [ -n "$anchor" ]; then
        mkdir -p "${dir}/certs"
        install -m 0644 "$anchor" "${dir}/certs/core-ca.pem"
        rm -f "$anchor"
    fi
    # In `ca` mode the container REQUIRES PORTAL_CA_FILE and exits 1 without it, so
    # the mode and the path must be written together — writing only the mode sent
    # the portal into a restart loop, and only in the strict mode people choose for
    # production. The path is the container's view of the anchor installed above
    # (./certs is mounted at /etc/nginx/certs).
    if [ "${trust:-pin}" = "ca" ]; then
        if grep -qE '^PORTAL_CA_FILE=' "${dir}/.env"; then
            sed -i "s|^PORTAL_CA_FILE=.*|PORTAL_CA_FILE=/etc/nginx/certs/core-ca.pem|" "${dir}/.env"
        else
            printf 'PORTAL_CA_FILE=/etc/nginx/certs/core-ca.pem\n' >> "${dir}/.env"
        fi
    fi
    if grep -qE '^PORTAL_TLS_TRUST=' "${dir}/.env"; then
        sed -i "s|^PORTAL_TLS_TRUST=.*|PORTAL_TLS_TRUST=${trust:-pin}|" "${dir}/.env"
    else
        printf '\n# Written by taranac-module — how this portal verifies the core.\nPORTAL_TLS_TRUST=%s\n' \
            "${trust:-pin}" >> "${dir}/.env"
    fi
    chmod 600 "${dir}/.env"

    # Timestamped BEFORE starting, and in UTC with an explicit Z — `docker logs
    # --since` reads a zoneless stamp as the daemon's local time, which on a box
    # that is not on UTC would surface a previous attempt's error as this one's.
    # The DHCP listening point's sidecar, when this bundle carries one. Checked
    # here rather than at the top because only the fetched .env says whether this
    # portal listens — a portal that does not has no such key, and this is inert.
    local probe_img
    probe_img="$(grep -E '^DHCP_PROBE_IMAGE=' "${dir}/.env" 2>/dev/null | head -1 | cut -d= -f2-)"
    # An override is applied FIRST so the gate judges the image that will be used
    # — and persisted, so the next `up -d` after a reboot resolves the same one
    # instead of reverting to the tag that was not there. Same contract as
    # PORTAL_IMAGE; offering the operator a variable that is only read once would
    # be worse than offering none.
    if [ -n "$probe_img" ] && [ -n "${DHCP_PROBE_IMAGE:-}" ]; then
        probe_img="$DHCP_PROBE_IMAGE"
        sed -i "s|^DHCP_PROBE_IMAGE=.*|DHCP_PROBE_IMAGE=${probe_img}|" "${dir}/.env"
        info "Using the DHCP listening point image named on the command line: ${probe_img}"
    fi
    if [ -n "$probe_img" ]; then
        info "This portal is a DHCP listening point; it runs the collector image beside nginx."
        require_image "$probe_img" "portal DHCP listening point" DHCP_PROBE_IMAGE
    fi

    local since; since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    PORTAL_DIR="$dir"
    ( cd "$dir" && docker compose up -d ) || die "the portal did not start — see: docker compose -f ${dir}/docker-compose.yml logs"
    # Re-install: the container definition is unchanged, so `up -d` left the running
    # one alone and the freshly fetched portal.conf / anchor / .env would sit unread.
    # Restart so what was just installed is what is actually serving.
    if [ "$reinstall" -eq 1 ]; then
        info "Restarting the portal so the refetched config takes effect…"
        ( cd "$dir" && docker compose restart portal ) || warn "could not restart the portal — run: docker compose -f ${dir}/docker-compose.yml restart portal"
    fi

    printf '\n'
    info "Files written to ${dir}. Waiting for the portal to reach the core…"
    if wait_for_portal "$since"; then
        printf '\n'
        ok "Captive portal is up and reaching ${core_base:-the core}"
        case "${trust:-pin}" in
            ca) info "Trust:   CA bundle ${PORTAL_CA_FILE}" ;;
            *)  info "Trust:   core certificate pinned on first contact" ;;
        esac
        info "Core UI: NAC → Captive Portals → Instances — it is there now."
        if [ "${trust:-pin}" = "pin" ]; then
            printf '\n'
            info "This channel carries guest logins, so the portal verifies the core."
            info "If the core's certificate is ever replaced, the portal stops and says so."
            info "Re-pin it with:  sudo taranac-module portal --reset-trust"
        fi
        printf '\n'
        return 0
    fi

    printf '\n'
    warn "The portal started but is NOT reaching the core."
    if [ -n "$PORTAL_FAILURE" ]; then
        info ""
        printf '   %s\n' "$PORTAL_FAILURE"
        info ""
    fi
    info "Guests may still see the portal page, but registrations will not reach"
    info "the core and it will not appear under Instances."
    info "Full log:  docker compose -f ${dir}/docker-compose.yml logs -f portal"
    printf '\n'
    return 1
}

# Watch the portal until its heartbeat is accepted, or until it names a reason.
#
# The portal has no single "ready" moment the way the collector does — nginx can
# be serving a perfectly good page while the channel to the core is refused — so
# the signal we wait for is the FIRST ACCEPTED HEARTBEAT, which is the only thing
# that proves the whole path works: trust, token and route.
PORTAL_FAILURE=""; PORTAL_DIR=""
wait_for_portal() {   # $1 = log window start; PORTAL_DIR must name the install dir
    local since="$1" waited=0 log
    PORTAL_FAILURE=""
    while [ "$waited" -lt 90 ]; do
        # Through compose, not `docker logs <name>`: the bundle's generated
        # compose sets no container_name, so the actual name depends on the
        # project directory. Asking compose for the service is naming-proof.
        log="$(docker compose --project-directory "$PORTAL_DIR" -f "${PORTAL_DIR}/docker-compose.yml" \
                 logs --since "$since" --no-color portal 2>&1 || true)"
        case "$log" in
            *"Heartbeat accepted by the core"*) return 0 ;;
        esac
        PORTAL_FAILURE="$(printf '%s\n' "$log" \
            | grep -m1 -E 'Heartbeat failed|certificate .*(changed|does not)|\[emerg\]|ERROR' || true)"
        # A heartbeat only fires every HEARTBEAT_INTERVAL (30s by default), so give
        # it two full beats before believing a failure is permanent.
        if [ -n "$PORTAL_FAILURE" ] && [ "$waited" -ge 45 ]; then
            return 1
        fi
        sleep 3
        waited=$((waited + 3))
    done
    return 1
}

# Forget the pinned core certificate and restart — the recovery path after the
# core's certificate was legitimately replaced. The pin lives in two places: the
# container's state volume (what the portal compares against) and ./certs/core-ca.pem
# (what nginx verifies with). Both go, and the anchor is re-learned HERE, because a
# bundle carrying its own portal certificate mounts ./certs read-only and the
# container could not write it even if it wanted to.
# What this portal is doing, from LOCAL state only — no network call, for the same
# reason as the collector's: this is what you run when the core is unreachable.
# A portal has no liveness file, so the signal is its own heartbeat transitions —
# acceptance is the only proof the whole path works: trust, token and route.
status_portal() {
    local dir="${MODULES_DIR}/captive-portal" last_hb
    [ -f "${dir}/docker-compose.yml" ] || die "no captive portal is installed on this appliance"
    printf '\n   %sCaptive Portal%s\n\n' "$c_bold" "$c_reset"
    info "Core:      $(grep -E '^BACKEND_API_URL=' "${dir}/.env" 2>/dev/null | cut -d= -f2-)"
    info "Portal:    $(grep -E '^PORTAL_SLUG=' "${dir}/.env" 2>/dev/null | cut -d= -f2-)"
    info "Trust:     $(grep -E '^PORTAL_TLS_TRUST=' "${dir}/.env" 2>/dev/null | cut -d= -f2-)"
    [ -f "${dir}/certs/core-ca.pem" ] && info "Core cert: pinned $(leaf_fingerprint "${dir}/certs/core-ca.pem" | cut -c1-16)…"
    info "Container: $( cd "$dir" && docker compose ps --format '{{.State}} ({{.Health}})' portal 2>/dev/null | head -1 || echo 'not created' )"
    last_hb="$( cd "$dir" && docker compose logs --no-color --tail 500 portal 2>/dev/null \
        | grep -E 'Heartbeat (accepted|failed|stopped)' | tail -1 )"
    [ -n "$last_hb" ] && info "Heartbeat: ${last_hb##*] }" || info "Heartbeat: nothing in the recent log"
    printf '\n'
}

# Remove the portal from THIS appliance. Local only, like the collector's. Unlike
# the collector there is nothing here to lose: a portal holds no collected data of
# its own — everything it runs on came from the core and can be fetched again — so
# there is no --force guard, because there is no history to discard.
uninstall_portal() {
    local dir="${MODULES_DIR}/captive-portal"
    [ -f "${dir}/docker-compose.yml" ] || die "no captive portal is installed on this appliance"
    printf '\n   Removing the captive portal from this appliance…\n'
    ( cd "$dir" && docker compose down -v ) || die "could not bring the portal down"
    rm -rf "$dir"
    ok "Captive portal removed — container, data volume and the unpacked bundle are gone."
    info "It still EXISTS on the core, with its instance row: delete or re-deploy it"
    info "there —  NAC → Captive Portals → <this one>."
    printf '\n'
}


reset_portal_trust() {
    local dir="${MODULES_DIR}/captive-portal" core chain
    [ -f "${dir}/docker-compose.yml" ] || die "no captive portal is installed on this appliance"
    printf '\n   %sCaptive Portal%s — clearing the pinned core certificate.\n\n' "$c_bold" "$c_reset"

    ( cd "$dir" && docker compose run --rm --no-deps --entrypoint rm portal \
        -f /app/data/core-ca.pem ) \
        || die "could not clear the pin — see: docker compose -f ${dir}/docker-compose.yml logs"
    rm -f "${dir}/certs/core-ca.pem"

    # The core URL is not re-asked: it is already in the bundle's .env.
    core=$(grep -E '^BACKEND_API_URL=' "${dir}/.env" | head -1 | cut -d= -f2-)
    if [ -n "$core" ]; then
        chain="$(mktemp -t core-ca.XXXXXX.pem)"
        probe_core_chain "$(core_root "$core")" > "$chain"
        if [ -s "$chain" ]; then
            mkdir -p "${dir}/certs"
            install -m 0644 "$chain" "${dir}/certs/core-ca.pem"
            ok "Re-pinned ${core}: $(leaf_fingerprint "${dir}/certs/core-ca.pem")"
        else
            warn "${core} did not answer — the portal will pin it itself once it can reach the core."
        fi
        rm -f "$chain"
    fi

    # --force-recreate: the entrypoint resolves the anchor at start; a plain `up -d`
    # leaves a running portal on the old one.
    ( cd "$dir" && docker compose up -d --force-recreate --no-deps portal ) || die "the portal did not restart"
    ok "Pin cleared — the portal will trust whatever the core presents next."
    info "Check:   docker compose -f ${dir}/docker-compose.yml logs -f portal"
    printf '\n'
}

# =====================================================================
# Witness
# =====================================================================
# This installer does NOT configure a witness. deploy/dist/witness-join.sh does,
# and it is the only thing that may: a witness's .env has to agree with the rest
# of the etcd ring in twelve variables at once (the member list, the cluster
# token, the peer scheme, this member's name), and every one of them is a fact
# about the CLUSTER, not an answer an operator can give here. The earlier version
# of this function asked four questions and wrote seven variables by hand; five of
# the twelve were missing, one was misnamed, and it printed "Witness prepared"
# without starting anything. That is what a second implementation costs.
#
# So the appliance's whole job is: the bundle's script is here, the image the
# compose file pins is on this disk, and the operator has the command the primary
# printed. Then hand over, and report exactly what witness-join.sh reports.

# The image the witness deployment ACTUALLY starts, read out of the compose file
# that starts it. docker-compose.witness.yml pins it as a literal, so there is no
# variable to consult and no override to offer — but a literal that is checked by
# grepping the same file cannot drift from it either. If the pin ever becomes an
# interpolation, this stops and says so rather than gating on a guess.
#
# It sets a global rather than echoing: `img=$(...)` would run it in a SUBSHELL,
# where die()'s exit ends the subshell only and the caller sails on with an empty
# image name — a gate that fails open is worse than no gate.
WITNESS_ETCD_IMAGE=""
witness_etcd_image() {
    local f="${DIST_DIR}/docker-compose.witness.yml" img
    img="$(grep -m1 -E '^[[:space:]]*image:[[:space:]]*[^[:space:]]' "$f" 2>/dev/null \
           | sed -E 's/^[[:space:]]*image:[[:space:]]*//; s/[[:space:]]*(#.*)?$//' \
           | tr -d '"'\''')"
    [ -n "$img" ] || die "cannot tell which etcd image ${f} starts — it names no image.
   This appliance checks the image the deployment will actually use, and it will not
   guess. Refresh the bundle on this appliance and try again."
    case "$img" in
        *'${'*) die "${f} no longer pins its image literally (it interpolates: ${img}).
   The offline check in this installer must be taught the new variable before the
   witness can be installed here — otherwise it would validate an image the
   deployment does not use, which is the exact bug it exists to prevent." ;;
    esac
    WITNESS_ETCD_IMAGE="$img"
}

# The etcd-agent image the witness also runs (1.3.3+: it renews the witness's etcd
# certificate). The compose file names it ${ETCD_AGENT_IMAGE_PREFIX:-<registry>}/etcd-agent:
# ${TARANAC_VERSION}; witness-join.sh writes TARANAC_VERSION from the bundle's VERSION and
# this installer sets no prefix. So the image that will start is the default registry's
# at this bundle's version, and that is what must already be on this disk.
WITNESS_AGENT_IMAGE=""
witness_agent_image() {
    local f="${DIST_DIR}/docker-compose.witness.yml" reg
    reg="$(sed -n 's/^[[:space:]]*image:[[:space:]]*\${ETCD_AGENT_IMAGE_PREFIX:-\([^}]*\)}\/etcd-agent:\${TARANAC_VERSION}[[:space:]]*$/\1/p' "$f" 2>/dev/null | head -1)"
    [ -n "$reg" ] || die "cannot tell which etcd-agent image ${f} starts.
   This appliance checks the images the deployment will actually use, and it will not
   guess. Refresh the bundle on this appliance and try again."
    WITNESS_AGENT_IMAGE="${reg}/etcd-agent:$(taranac_version)"
}

# The command `./taranac cluster add-witness` prints on the primary carries the
# three things this machine needs. It arrives as four backslash-continued lines,
# so a paste is accepted WHOLE — and the same three values can be answered one by
# one for an operator who is reading them off another screen.
#
# Nothing here judges the values beyond "present". witness-join.sh validates the
# broker address, the token and the fingerprint itself, with the better message
# and — for the fingerprint — the only one that matters, so re-checking them here
# would just be a second opinion that can go stale.
W_BROKER=""; W_TOKEN=""; W_PIN=""
ask_witness_join_command() {
    local line more i=0 self
    local -a parts=()
    W_BROKER=""; W_TOKEN=""; W_PIN=""
    self="$(hostname -I 2>/dev/null | awk '{print $1}')"

    info "On the PRIMARY node of the cluster, run:"
    info "    ./taranac cluster add-witness --address ${self:-<the address of this appliance>}"
    info "It prints ONE command for this machine, holding a broker address, a one-time"
    info "token and the broker's certificate fingerprint."
    printf '\n'
    info "Paste that whole command here (all of its lines), or press Enter to answer"
    info "its three parts one at a time."
    printf '\n'
    read -rp "   Paste the command: " line

    if [ -n "$line" ]; then
        # A pasted multi-line command: keep taking lines while the paste says the
        # command continues. Without this the token and the fingerprint — lines 3
        # and 4 — would be silently dropped and then blamed on the primary.
        while [ "${line%\\}" != "$line" ]; do
            line="${line%\\}"
            read -r more || break
            line="${line} ${more}"
        done
        read -ra parts <<<"$line"
        while [ "$i" -lt "${#parts[@]}" ]; do
            case "${parts[$i]}" in
                --broker) i=$((i + 1)); W_BROKER="${parts[$i]:-}" ;;
                --token)  i=$((i + 1)); W_TOKEN="${parts[$i]:-}" ;;
                --token=*) W_TOKEN="${parts[$i]#--token=}" ;;   # the form the broker prints
                --pin)    i=$((i + 1)); W_PIN="${parts[$i]:-}" ;;
            esac
            i=$((i + 1))
        done
        [ -n "${W_BROKER}${W_TOKEN}${W_PIN}" ] || die "that is not the command the primary printed — it names no --broker, --token or --pin.
   Copy the whole block './taranac cluster add-witness' prints, backslashes and all,
   or run this again and press Enter at the prompt to answer the three parts."
    else
        W_BROKER=$(ask "Broker address from that command (--broker), e.g. 10.20.0.40:9443")
        W_TOKEN=$(ask_token "One-time token (--token, paste)")
        W_PIN=$(ask "Certificate fingerprint (--pin), e.g. sha256:1a2b…")
    fi

    [ -n "$W_BROKER" ] || die "the broker address (--broker <host:port>) is missing from what you gave."
    [ -n "$W_TOKEN" ]  || die "the one-time token (--token <secret>) is missing from what you gave."
    [ -n "$W_PIN" ]    || die "the certificate fingerprint (--pin sha256:<64 hex>) is missing from what you gave.
   It is what makes this channel safe — witness-join.sh will not run without it."
}

# The witness directory is a whole bundle, laid out exactly like a witness installed
# from the bundle: witness-join.sh beside its compose file, and also the wrapper
# (./taranac logs, update, diagnose --ha), the updater, diagnose-ha.sh and the
# ha-probe.sh both read. A module directory holding only the join files left an
# appliance's witness with no diagnose and no update (1.3.2, in the field). What is
# the operator's here is never overwritten by a reinstall — the same rule the updater
# applies (OPERATOR_OWNED in taranac-update.sh): .env, and the contents of config/
# (this witness's etcd key and certificate; config/'s directories are created empty,
# as the bundle ships them). Runtime output (backups/, diagnostics/, the updater's
# own backups and trail) is not bundle content, and modules/ is skipped in case the
# bundle directory is the flat one that holds it.
install_witness_bundle() {  # <dir>
    local dir="$1" entry name d
    mkdir -p "$dir"
    for entry in "${DIST_DIR}"/* "${DIST_DIR}"/.[!.]*; do
        [ -e "$entry" ] || continue
        name="$(basename "$entry")"
        case "$name" in
            # Operator-owned and runtime paths, then what deploy/build-bundle.sh lists as
            # NOT_SHIPPED (a checkout used as the bundle carries them; a bundle does not).
            .env|config|backups|diagnostics|modules|.taranac-backup-*|.taranac-update*) continue ;;
            tests|__pycache__) continue ;;
            .env.*) case "$name" in *.example) ;; *) continue ;; esac ;;
        esac
        rm -rf "${dir:?}/${name}"
        cp -a "$entry" "${dir}/${name}"
    done
    if [ -d "${DIST_DIR}/config" ]; then
        while IFS= read -r d; do
            mkdir -p "${dir}/config/${d#./}"
        done < <(cd "${DIST_DIR}/config" && find . -type d)
    fi
    chmod +x "${dir}/taranac" 2>/dev/null || true
    chmod +x "${dir}"/*.sh "${dir}"/lib/*.sh "${dir}"/lib/*.py 2>/dev/null || true
    # A reinstall over a witness of a flat release (1.4.0-rc4 or before) leaves that
    # release's root copies of every script now in lib/ — moved into a backup the way
    # `./taranac update` moves them, and only when the root and lib/ just copied are
    # one release (the stamp: after a rollback of the appliance its lib/ is an orphan
    # of a newer release, and the root's scripts are the ones that run).
    if [ -f "${dir}/lib/bundle-layout.sh" ]; then
        ( # shellcheck source=bundle-layout.sh
          . "${dir}/lib/bundle-layout.sh" \
          && bundle_retire_moved "${dir}" "${dir}/lib" "${dir}/.taranac-backup-$(date +%Y%m%d-%H%M%S 2>/dev/null || echo manual)" ) || true
    fi
}

install_witness() {
    local dir="${MODULES_DIR}/witness" f rc=0 self
    local -a need=(witness-join.sh lib/ha-etcd-ca.sh lib/ha-probe.sh docker-compose.witness.yml VERSION)
    self="$(hostname -I 2>/dev/null | awk '{print $1}')"

    printf '\n   %sWitness%s — the third etcd voting member of a 2-node HA cluster.\n' "$c_bold" "$c_reset"
    info "It runs etcd (and the agent that renews its certificate) only: no database,"
    info "no Taranac services, no admin UI."
    info "It MUST be a separate failure domain from both database nodes."
    printf '\n'
    [ -f "${MODULES_DIR}/mfa-relay/docker-compose.mfa-relay.yml" ] && die "the MFA relay is installed on this appliance, and it faces the internet — the
   cluster's quorum must not sit on such a host. Use another appliance for the witness,
   or remove the relay first:  sudo taranac-module mfa-relay --uninstall"

    # witness-join.sh resolves everything relative to ITS OWN directory: the compose
    # file beside it, ./lib/ha-etcd-ca.sh for the key it generates here, ./config/etcd-tls
    # for the certificate, ./.env for what compose reads. So the whole bundle travels
    # into the module directory and it runs there (install_witness_bundle) — the
    # module keeps the layout the rest of this installer uses, and the bundle's copy
    # is never written into.
    for f in "${need[@]}"; do
        [ -f "${DIST_DIR}/${f}" ] || die "this appliance's bundle has no ${f} (looked in ${DIST_DIR}).
   The witness is set up by ${DIST_DIR}/witness-join.sh — this installer does not
   configure one itself, so without that script there is nothing to run.
   Cure: refresh the bundle on this appliance (re-deploy the OVA for this release,
   or unpack the release bundle into ${BUNDLE_DIR}) and run this again."
    done

    witness_etcd_image
    require_image "$WITNESS_ETCD_IMAGE" witness ""
    witness_agent_image
    require_image "$WITNESS_AGENT_IMAGE" witness ""

    # An etcd volume left by a PREVIOUS cluster carries that cluster's id, and etcd
    # refuses to start against a new one. witness-join.sh clears it — with busybox,
    # which this appliance does not ship and cannot pull, and a failed `docker run`
    # there reads as "the volume is empty" and skips the clearing silently. So the
    # one case that would wedge is caught HERE, where the cure is one command.
    if docker volume inspect taranac-witness_etcd_data >/dev/null 2>&1 \
       && ! docker image inspect busybox >/dev/null 2>&1; then
        warn "This appliance has been a witness before: the etcd volume from that cluster"
        warn "is still here, and it holds the OLD cluster's identity."
        printf '\n'
        info "A witness stores nothing but Raft state for the ring it belongs to — there is"
        info "no data in it worth keeping, and etcd will refuse to start against a different"
        info "cluster while it is there. Remove it and run this again:"
        info "    docker rm -f taranac-witness-etcd"
        info "    docker volume rm taranac-witness_etcd_data"
        die "nothing was installed"
    fi

    ask_witness_join_command

    # VERSION travels with it: witness-join.sh writes it into .env, and the agent
    # image is tagged with it.
    install_witness_bundle "$dir"

    printf '\n'
    info "Handing over to witness-join.sh in ${dir}."
    info "It takes the cluster's etcd topology from the primary, gets this host's etcd"
    info "certificate by CSR (the private key never leaves here), starts etcd and then"
    info "PROVES the result — nothing below is printed by this installer."
    printf '\n'
    ( cd "$dir" && ./witness-join.sh --broker "$W_BROKER" --token="$W_TOKEN" --pin "$W_PIN" ) || rc=$?

    # This installer runs as root, so everything witness-join.sh just wrote — .env
    # (0600), the etcd key — is root's, and the wrapper, the updater and diagnose
    # then fail for the appliance user. A witness installed from the bundle is owned
    # by the operator who ran it; so is this one, given to the appliance user the way
    # build-golden-image.sh gives it the bundle (TARANAC_USER, default taranac). The
    # containers are unaffected: etcd runs as root, and the agent works the same on a
    # bundle-installed witness, whose files are the operator's. Done whatever the
    # outcome, so a retry by that user can read what the failed run left.
    local owner="${TARANAC_USER:-taranac}" as=""
    if id -u "$owner" >/dev/null 2>&1 && chown -R "${owner}:${owner}" "$dir" 2>/dev/null; then
        as=" (as ${owner})"
    else
        warn "Could not give ${dir} to the user '${owner}' — it stays root's; use sudo there."
        as=""; owner=""
    fi
    local run="./taranac"; [ -n "$owner" ] || run="sudo ./taranac"

    if [ "$rc" -eq 0 ]; then
        printf '\n'
        ok "Witness installed in ${dir}${as}"
        info "State:   cd ${dir} && ${run} ps"
        info "Log:     cd ${dir} && ${run} logs -f etcd"
        info "Support: cd ${dir} && ${run} diagnose --ha"
        info "Update:  cd ${dir} && ${run} update"
        printf '\n'
        return 0
    fi

    # witness-join.sh has already said what failed and what to do about it, and it
    # told the primary's broker too. Adding a success line here — which is what the
    # old installer did unconditionally — is how a cluster reaches production with
    # an arbiter that never joined anything.
    printf '\n'
    warn "The witness was NOT set up (witness-join.sh exited ${rc}) — its message is above."
    info "Nothing here reports a success it did not observe."
    info "The join channel is one-shot and its token dies with it, so fix the cause, then"
    info "issue a FRESH command on the primary and run this again:"
    info "    ./taranac cluster add-witness --address ${self:-<the address of this appliance>}"
    printf '\n'
    return 1
}

# =====================================================================
# MFA relay
# =====================================================================
# This installer does not configure the relay either: deploy/dist/mfa-relay-setup.sh
# does, on a bundle host and here alike — one implementation of the checks (443 free,
# the core's relay port reachable, the source address the core must list, the image
# against the release's IMAGES.lock and its layers), the host's limit on new
# connections to 443 and the path through to the core. Here it runs --offline: the
# image is on this disk, and nothing is pulled.
MFA_RELAY_DIR="${MODULES_DIR}/mfa-relay"

mfa_relay_setup() {  # <arguments for mfa-relay-setup.sh…> → its exit code
    local script="${DIST_DIR}/mfa-relay-setup.sh"
    [ -f "$script" ] || script="${MFA_RELAY_DIR}/mfa-relay-setup.sh"
    [ -f "$script" ] || die "this appliance's bundle has no mfa-relay-setup.sh (looked in ${DIST_DIR}).
   Cure: refresh the bundle on this appliance (re-deploy the OVA for this release, or
   unpack the release bundle into ${BUNDLE_DIR}) and run this again."
    bash "$script" --dir "$MFA_RELAY_DIR" "$@"
}

install_mfa_relay() {
    local ver img core host rc=0
    ver="$(taranac_version)"
    img="ghcr.io/taranaclabs/taranac/edge:${ver}"

    printf '\n   %sMFA relay%s — the DMZ relay of the MFA provider Web App.\n' "$c_bold" "$c_reset"
    info "Phones open the app by its name on THIS appliance's 443; their TLS is passed,"
    info "untouched, to a core node's relay port (8447). It holds no certificate and no"
    info "secret: the core trusts it by its address. It takes 443 on the host network."
    printf '\n'

    [ -f "${MODULES_DIR}/captive-portal/docker-compose.yml" ] && die "a captive portal is installed on this appliance, and it holds 80/443 on the host
   network — the relay needs 443. Use another appliance for the relay, or remove the
   portal first:  sudo taranac-module portal --uninstall"
    [ -d "${MODULES_DIR}/witness" ] && die "this appliance is the cluster's witness — an etcd voter of the core. The relay
   faces the internet, and the cluster's quorum must not sit on a host the internet
   reaches. Use another appliance for the relay."
    if [ -f "${MODULES_DIR}/collector/docker-compose.yml" ]; then
        warn "A collector runs on this appliance. It needs a path into the management network,"
        warn "and the relay puts this appliance where the internet reaches it: in a DMZ, a"
        warn "collector is a way in. Prefer separate appliances."
        printf '\n'
    fi
    require_image "$img" mfa-relay ""

    info "Both answers are on the core: its node's address, and TARANAC_MFA_APP_DOMAIN in its .env."
    core=$(ask "Core node — its IPv4 address")
    [ -n "$core" ] || die "the core node's address is required"
    host=$(ask "The name phones open (the core's TARANAC_MFA_APP_DOMAIN)")
    [ -n "$host" ] || die "the phones' name is required"
    printf '\n'

    mfa_relay_setup install --offline --core "$core" --host "$host" || rc=$?
    printf '\n'
    case "$rc" in
        0) ok "MFA relay installed in ${MFA_RELAY_DIR} — phones get through to the core."
           info "State:   sudo taranac-module mfa-relay --status --check" ;;
        2) ok "MFA relay installed in ${MFA_RELAY_DIR}."
           warn "The core does not take phones from it yet — what the core needs is above."
           info "Then:    sudo taranac-module mfa-relay --status --check" ;;
        *) warn "The MFA relay is NOT working — mfa-relay-setup.sh said why, above"
           warn "(it may be installed and running, with something in its way)."
           info "State:   sudo taranac-module mfa-relay --status --check" ;;
    esac
    printf '\n'
    return "$rc"
}

# =====================================================================
# Menu
# =====================================================================
list_installed() {
    printf '\n'
    local any=0
    for m in collector captive-portal witness mfa-relay; do
        if [ -d "${MODULES_DIR}/${m}" ]; then any=1; printf '   %-16s %s\n' "$m" "${MODULES_DIR}/${m}"; fi
    done
    [ "$any" -eq 0 ] && info "No modules installed on this appliance."
    printf '\n'
}

menu() {
    banner
    info "Collector and Captive Portal can share this appliance — the collector"
    info "publishes no port. Weigh it once: the portal usually sits in a DMZ, and a"
    info "collector there needs a path into the management network."
    info "The MFA relay faces the internet: it shares an appliance with neither the portal"
    info "(both take 443) nor the witness (the cluster's quorum)."
    printf '\n'
    printf '   1) Collector       — remote-site configuration collection\n'
    printf '   2) Captive Portal  — standalone portal for a Registration VLAN\n'
    printf '   3) Witness         — third etcd voting member (2-node HA)\n'
    printf '   4) MFA relay       — DMZ relay of the MFA Web App (phones → the core)\n'
    printf '   5) What is installed here\n'
    printf '   q) Quit\n\n'
    local c; read -rp "   Choose: " c
    case "$c" in
        1) install_collector ;;
        2) install_portal ;;
        3) install_witness ;;
        4) install_mfa_relay ;;
        5) list_installed ;;
        q|Q|"") printf '\n' ;;
        *) warn "Unknown choice: ${c}" ;;
    esac
}

case "${1:-}" in
    collector)
        case "${2:-}" in
            --reset-trust) reset_collector_trust ;;
            --status)      status_collector ;;
            --uninstall)   uninstall_collector "${3:-}" ;;
            "")            install_collector ;;
            *)             die "unknown collector option: ${2} (--status | --reset-trust | --uninstall [--force])" ;;
        esac ;;
    portal|captive-portal)
        case "${2:-}" in
            --reset-trust) reset_portal_trust ;;
            --status)      status_portal ;;
            --uninstall)   uninstall_portal ;;
            --bundle)      [ -n "${3:-}" ] || die "usage: taranac-module portal --bundle <path to .tar.gz>"
                           install_portal "$3" ;;
            "")            install_portal ;;
            *)             die "unknown portal option: ${2} (--status | --reset-trust | --uninstall | --bundle <path>)" ;;
        esac ;;
    witness)
        case "${2:-}" in
            "") install_witness ;;
            *)  die "unknown witness option: ${2} — the witness path takes none.
   Everything it needs is in the command './taranac cluster add-witness --address <this
   appliance>' prints on the primary, and it asks for that command." ;;
        esac ;;
    mfa-relay)
        case "${2:-}" in
            "")          install_mfa_relay ;;
            --status)    case "${3:-}" in
                             "")      mfa_relay_setup --status ;;
                             --check) mfa_relay_setup --status --check ;;
                             *)       die "unknown option: ${3} (mfa-relay --status [--check])" ;;
                         esac ;;
            --core)      [ -n "${3:-}" ] || die "usage: taranac-module mfa-relay --core <IPv4 of another core node>"
                         mfa_relay_setup --core "$3" ;;
            --update)    case "${3:-}" in
                             "")     mfa_relay_setup --update --offline ;;
                             --from) [ -n "${4:-}" ] || die "usage: taranac-module mfa-relay --update --from <image.tar>"
                                     mfa_relay_setup --update --offline --from "$4" ;;
                             *)      die "unknown option: ${3} (mfa-relay --update [--from <image.tar>])" ;;
                         esac ;;
            --firewall)  mfa_relay_setup --firewall ;;
            --uninstall) mfa_relay_setup --uninstall ;;
            *)           die "unknown mfa-relay option: ${2} (--status [--check] | --core <IPv4> | --update [--from <tar>] | --firewall | --uninstall)" ;;
        esac ;;
    --list|-l)       list_installed ;;
    # The whole header block, between its two ==== fences. A hard-coded line range
    # is one edit away from truncating the help silently — as it already had: the
    # range stopped two lines before the CA-file options, so `--help` never showed
    # them.
    -h|--help)       awk '/^# ==========/ { if (seen) exit; seen = 1; next } seen { print }' "$0" ;;
    "")              menu ;;
    *)               die "unknown module: ${1} (collector | portal | witness | mfa-relay)" ;;
esac
