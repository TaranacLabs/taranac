# shellcheck shell=bash
# =============================================================================
# bundle-layout.sh — what this bundle's lib/ holds, as the bundle was BUILT.
#
# deploy/build-bundle.sh stamps the two values below into the copy it ships: the
# bundle's VERSION and the names of LIB_FILES. In the source tree they are empty, and
# an empty stamp means "not a built bundle" (a test's raw tree) — every check here
# then says so in one line and does nothing, instead of guessing.
#
# Why a stamp and not a list written here: the set of files lib/ must hold is defined
# in exactly one place, build-bundle.sh's LIB_FILES (#29 — a hand list next to it is
# a second list, and the two drift).
#
# Sourced by taranac-update.sh (cmd_apply, from the extract it runs from), by
# install.sh and by the appliance's taranac-module.sh (the witness it installs).
# =============================================================================

# Stamped by build-bundle.sh — keep each on one line of exactly this form.
BUNDLE_LAYOUT_VERSION="1.4.1"
BUNDLE_LIB_NAMES=(container-names.sh env-secrets.sh host-checks.sh stack-network.sh cluster-versions.sh ha-probe.sh taranac-restore.sh rotate-key.sh diagnose.sh diagnose-ha.sh cluster-wizard.sh cluster-remove.sh portal-join.sh cluster-broker.py cluster-manifest.py ha-convert.sh ha-etcd-ca.sh image-verify.py diagnose-crl.py diagnose-crash.py crl-inventory.sh update-finisher.sh offline-images.sh offline-prepare.sh Dockerfile.nmap mfa-relay.nft.template taranac-mfa-relay-nft.service taranac-mfa-relay-nftables.conf taranac-module.sh bundle-layout.sh)

# The names of BUNDLE_LIB_NAMES that are not a plain file in <lib dir>, one per line.
# Nothing printed = the lib/ is whole. Not to be called on an unstamped bundle (the
# caller asks bundle_layout_stamped first): an empty list proves nothing.
bundle_lib_missing() {  # <lib dir>
    local n
    for n in ${BUNDLE_LIB_NAMES[@]+"${BUNDLE_LIB_NAMES[@]}"}; do
        [ -f "$1/${n}" ] && [ ! -L "$1/${n}" ] || printf '%s\n' "${n}"
    done
}

bundle_layout_stamped() { [ -n "${BUNDLE_LAYOUT_VERSION}" ] && [ ${#BUNDLE_LIB_NAMES[@]} -gt 0 ]; }

# ── The root's copies of what now lives in lib/ ──────────────────────────────
# Up to 1.4.0-rc4 the bundle was flat: every script at the root. An update (or a
# `tar xf` over the install) puts lib/ beside those root copies, and nothing reads
# them any more — but an operator who finds two cluster-wizard.sh cannot tell which
# one runs. So each plain file <root>/<name> whose <name> is a plain file of <lib dir>
# — the set derived from the bundle itself, no list of "retired names" beside it — is
# MOVED into <backup dir> (made on the first move): moved, not deleted, so "restore
# files from <backup>" stays true. Nothing else is touched: no directory, no link, no
# name lib/ does not hold, nothing of the operator's. Nothing to move: not a word.
#
# Only when the root and this lib/ are ONE bundle: <root>/VERSION must be the stamp.
# "A root file named like a lib/ file is stale" is true of a single bundle only. After
# a rollback the root is 1.3.x again beside an orphaned lib/ of this release, and the
# root's ha-probe.sh is the one 1.3.x runs; after an update stopped at its first run
# (the update tool refreshed, the rest still the old release) the same. Unstamped (a
# test's raw tree) is not a bundle either. Either way: one line, nothing moved.
#
# One file waits: update-finisher.sh while a finisher container still runs it from the
# root (`sh <root>/update-finisher.sh`, an update of the flat layout that has not
# finished yet — restart: unless-stopped, so it outlives a reboot). Moved, it would
# restart forever on a missing script. The finisher of this release runs
# lib/update-finisher.sh and holds nothing back; the next update moves the file.
#
# Advisory: says one line, never fails its caller (an update is half-done by now).
bundle_retire_moved() {  # <root> <lib dir> <backup dir>
    local root="$1" lib="$2" backup="$3" ver f n
    local -a cand=() moved=() failed=()
    for f in "${lib}"/* "${lib}"/.[!.]*; do
        [ -f "${f}" ] && [ ! -L "${f}" ] || continue
        n="${f##*/}"
        if [ -f "${root}/${n}" ] && [ ! -L "${root}/${n}" ]; then cand+=("${n}"); fi
    done
    # Nothing at the root that lib/ holds (a fresh install, a finished update): silent.
    [ ${#cand[@]} -gt 0 ] || return 0
    ver="$(head -1 "${root}/VERSION" 2>/dev/null | tr -d '[:space:]' || true)"
    if ! bundle_layout_stamped; then
        printf '%s\n' "  lib/bundle-layout.sh carries no stamp (not a built bundle) — the root's copies of lib/ files are left as they are."
        return 0
    fi
    if [ "${ver}" != "${BUNDLE_LAYOUT_VERSION}" ]; then
        printf '%s\n' "  lib/ is ${BUNDLE_LAYOUT_VERSION} and this install is ${ver:-of no known version} — the root's copies of lib/ files are left as they are (they are the install's own)."
        return 0
    fi
    for n in "${cand[@]}"; do
        if [ "${n}" = update-finisher.sh ] && _bundle_finisher_runs_from "${root}"; then
            printf '%s\n' "  ${root}/update-finisher.sh stays for now: the taranac-update-finisher container runs it from there. The next update moves it."
            continue
        fi
        if mkdir -p "${backup}" 2>/dev/null && mv -f "${root}/${n}" "${backup}/${n}" 2>/dev/null; then
            moved+=("${n}")
        else
            failed+=("${n}")
        fi
    done
    [ ${#moved[@]} -eq 0 ] \
        || printf '%s\n' "  The root's copies of what now lives in lib/ moved to ${backup}: ${moved[*]}"
    [ ${#failed[@]} -eq 0 ] \
        || printf '%s\n' "  ! Could not move to ${backup} (nothing reads them any more; remove them by hand): ${failed[*]}"
    return 0
}

# 0 = a container taranac-update-finisher exists whose entrypoint is <root>/update-finisher.sh.
# Its arguments are [<script>, <bundle dir>, <version>]; the script is matched whole,
# quotes included, so <root>/lib/update-finisher.sh (this release's) is not a match.
_bundle_finisher_runs_from() {  # <root>
    command -v docker >/dev/null 2>&1 || return 1
    local args r
    args="$(docker inspect -f '{{json .Args}}' taranac-update-finisher 2>/dev/null)" || return 1
    for r in "$1" "$(readlink -f "$1" 2>/dev/null)"; do
        [ -n "${r}" ] || continue
        case "${args}" in *"\"${r}/update-finisher.sh\""*) return 0 ;; esac
    done
    return 1
}

# ── The appliance's module installer follows the bundle ──────────────────────
# The appliance image installs `sudo taranac-module` at /usr/local/sbin. Up to 1.4.0-rc4
# that was a COPY, frozen at the image's release, of a script that reads the bundle
# beside it — and once the bundle moved its scripts into lib/, the frozen copy's
# witness looks for them at the root and stops. From 1.4.0 the image installs a LINK to
# <root>/lib/taranac-module.sh, so the installer is always the bundle's own; this puts
# the same link on an appliance issued before, the first time its bundle is updated
# (the updater's second run, or install.sh after a `tar xf`).
#
# Only on an appliance: the file exists (link or copy), and <root> is the appliance's
# bundle — /opt/taranac (flat, as shipped) or /opt/taranac/dist (an image built from
# the repository's deploy/). TARANAC_HOST_ROOT prefixes both, for tests. Nothing to do
# when the link is already right. /usr/local/sbin is root's, the updater is not root:
# the ladder of env-secrets.sh (as_root_once — root, `sudo -n`, one prompt at a
# terminal and never with --yes). Failing that, the one command is printed and the
# caller goes on: every other module still works, and the update it sits in is not
# this step's to fail.
bundle_link_appliance_module() {  # <root> <assume_yes 0|1>
    local host="${TARANAC_HOST_ROOT:-}" root bin target
    bin="${host}/usr/local/sbin/taranac-module"
    [ -e "${bin}" ] || [ -L "${bin}" ] || return 0
    root="$(readlink -f "$1" 2>/dev/null)" || return 0
    [ -n "${root}" ] || return 0
    case "${root}" in
        "$(readlink -m "${host}/opt/taranac")"|"$(readlink -m "${host}/opt/taranac/dist")") ;;
        *) return 0 ;;
    esac
    target="${root}/lib/taranac-module.sh"
    [ -f "${target}" ] || return 0
    if [ -L "${bin}" ] && [ "$(readlink -f "${bin}" 2>/dev/null)" = "$(readlink -f "${target}")" ]; then
        return 0
    fi
    chmod +x "${target}" 2>/dev/null || true
    if type as_root_once >/dev/null 2>&1 \
       && as_root_once "${2:-0}" "The appliance's module installer (${bin}) becomes a link to this bundle's lib/taranac-module.sh, so that it follows every update — sudo is needed once." \
              ln -sfn "${target}" "${bin}" \
       && [ "$(readlink -f "${bin}" 2>/dev/null)" = "$(readlink -f "${target}")" ]; then
        printf '%s\n' "  ${bin} now runs this bundle's lib/taranac-module.sh (it follows every update from here on)."
        return 0
    fi
    printf '%s\n' "  ! ${bin} is still the copy this appliance's image shipped: it cannot set up a witness with this release (the other modules work)." \
                  "    Make it follow the bundle — once, as root:" \
                  "      sudo ln -sfn '${target}' '${bin}'"
    return 0
}
