#!/usr/bin/env bash
# =============================================================================
# offline-prepare.sh — `./taranac offline-prepare [--version <ver>] [--out <dir>]`:
# a release bundle and every image it runs, in one file for a host without internet.
#
# Run on any Linux machine with Docker (28.0+, the containerd image store) and internet
# access; Taranac need not be installed there. The release is chosen here, not by the
# bundle this runs from: --version <ver>, or the latest release when none is named. Its
# bundle is downloaded and checked against the release's SHA256SUMS, every image its
# IMAGES.lock lists is pulled BY DIGEST (the pull is the check) and tagged with the name
# the compose files ask for, saved by those tags into images.tar, and packed as
#
#   taranac-offline-<ver>.tar.gz = taranac/  (the release bundle, as released)
#                                  taranac/images.tar  (docker save)
#                                  taranac/OFFLINE     (the IMAGE_PREFIX of those names)
#
# The bundle sits at taranac/ exactly as in the release tarball, so the updaters of
# 1.3.4 – 1.4.0 read the file as an ordinary bundle (`./taranac update --from`), and
# `tar xzf … && cd taranac && ./install.sh` installs from it.
#
# Saved by TAG, never by digest reference: an archive saved by digest carries no
# name, and `docker load` answers with an image ID compose cannot find (the first
# 1.3.3 ISO; deploy/iso/build-iso.sh does the same for the same reason).
# =============================================================================
set -euo pipefail

LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

c_bold=$'\033[1m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'; c_reset=$'\033[0m'
info() { printf '%s\n' "${c_bold}==>${c_reset} $*"; }
ok()   { printf '%s\n' "${c_green}✓${c_reset} $*"; }
warn() { printf '%s\n' "${c_yellow}!${c_reset} $*"; }
die()  { printf '%s\n' "${c_red}✗ $*${c_reset}" >&2; exit 1; }

usage() {
    cat <<'USAGE'
Usage: ./taranac offline-prepare [--version <ver>] [--out <dir>]

  Downloads the release bundle of <ver> (default: the latest release), pulls every
  image it runs (IMAGES.lock) and writes taranac-offline-<ver>.tar.gz into <dir>
  (default: the current directory).
  Needs Docker 28.0+ with the containerd image store, and internet access.
USAGE
}

# The same release source as the updater (taranac-update.sh), and the same overrides.
GITHUB_REPO="${TARANAC_GITHUB_REPO:-taranaclabs/taranac}"
RELEASE_LATEST_API="${TARANAC_RELEASE_API:-https://api.github.com/repos/${GITHUB_REPO}/releases/latest}"
RELEASE_DL_BASE="${TARANAC_RELEASE_DL_BASE:-https://github.com/${GITHUB_REPO}/releases/download}"
RELEASES_PAGE="https://github.com/${GITHUB_REPO}/releases"

# The archive is about 2 GB and lies twice in the output directory while it is packed
# (images.tar, then the .tar.gz). Measured for 1.4.0: 17 images, 1.94 GiB.
# (TARANAC_OFFLINE_MIN_FREE_KB: the tests' override.)
MIN_FREE_KB="${TARANAC_OFFLINE_MIN_FREE_KB:-$((5 * 1024 * 1024))}"

OUT="${TARANAC_CALLER_PWD:-${PWD}}"
VER=""
while [ $# -gt 0 ]; do
    case "$1" in
        --out) [ -n "${2:-}" ] || die "--out needs a directory"
               case "$2" in /*) OUT="$2" ;; *) OUT="${TARANAC_CALLER_PWD:-${PWD}}/$2" ;; esac
               shift 2 ;;
        --version) [ -n "${2:-}" ] || die "--version needs a version, e.g. --version 1.4.1"
                   VER="${2#v}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

# shellcheck source=offline-images.sh
. "${LIB}/offline-images.sh"

# ── Refusals, before anything is downloaded, pulled or written ───────────────
command -v docker >/dev/null 2>&1 || die "Docker is not installed on this machine. Nothing was changed.
  Install it with this bundle's  sudo bash bootstrap.sh , log in again, then re-run."
docker version >/dev/null 2>&1 || die "Cannot reach the Docker daemon (is it running, may this user use it?). Nothing was changed.
  Just added to the docker group (bootstrap.sh)? Log out and in again, or run  newgrp docker ."
offline_require_containerd || exit 1
command -v curl >/dev/null 2>&1 || die "curl is not installed on this machine. Nothing was changed."
[ -d "${OUT}" ] && [ -w "${OUT}" ] || die "${OUT} is not a writable directory. Nothing was changed."
OUT="$(cd "${OUT}" && pwd)"
free_kb="$(df -Pk "${OUT}" 2>/dev/null | awk 'NR==2 { print $4 }')" || free_kb=""
case "${free_kb}" in
    ''|*[!0-9]*) warn "Could not measure the free space in ${OUT} — not checked." ;;
    *) [ "${free_kb}" -ge "${MIN_FREE_KB}" ] \
           || die "Not enough free space in ${OUT}: $(( free_kb / 1024 )) MiB free, about $(( MIN_FREE_KB / 1024 )) MiB needed (the images twice while they are packed). Nothing was changed.
  Free some, or choose another directory with  --out <dir>." ;;
esac

# fetch <url> <file> → the HTTP status on stdout ("000": no answer at all); curl's own
# message, if any, on stderr.
fetch() {
    curl -sSL --retry 2 --retry-delay 2 --connect-timeout 10 --max-time 300 -o "$2" -w '%{http_code}' "$1" || true
}

# ── 1. The release: named, or the latest; its bundle downloaded and checked ──
# Not in /tmp: ~2 GB, and /tmp is a RAM disk on recent Ubuntu.
STAGE="$(mktemp -d "${OUT}/.taranac-offline.XXXXXX")"
trap 'rm -rf "${STAGE}"' EXIT
if [ -z "${VER}" ]; then
    info "Finding the latest release (${RELEASE_LATEST_API}) ..."
    code="$(fetch "${RELEASE_LATEST_API}" "${STAGE}/latest.json")"
    case "${code}" in
        200) ;;
        000) die "Could not reach ${RELEASE_LATEST_API} (no internet access, DNS or a proxy?). Nothing was written." ;;
        *)   die "${RELEASE_LATEST_API} answered HTTP ${code}. Nothing was written.
  Name the release instead:  --version <ver>  (the releases: ${RELEASES_PAGE})" ;;
    esac
    VER="$(grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' "${STAGE}/latest.json" | head -1 \
           | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v?([^"]+)".*/\1/')"
    [ -n "${VER}" ] || die "The answer of ${RELEASE_LATEST_API} names no release. Nothing was written.
  Name the release instead:  --version <ver>  (the releases: ${RELEASES_PAGE})"
    ok "The latest release is ${VER}."
fi
case "${VER}" in
    *[!A-Za-z0-9._-]*) die "'${VER}' is not a version (e.g. 1.4.1). Nothing was written." ;;
esac

TARBALL="taranac-bundle-${VER}.tar.gz"
info "Downloading ${TARBALL} ..."
code="$(fetch "${RELEASE_DL_BASE}/v${VER}/${TARBALL}" "${STAGE}/${TARBALL}")"
case "${code}" in
    200) ;;
    000) die "Could not reach ${RELEASE_DL_BASE} (no internet access, DNS or a proxy?). Nothing was written." ;;
    404) die "There is no release ${VER}: ${RELEASE_DL_BASE}/v${VER}/${TARBALL} does not exist. Nothing was written.
  The releases: ${RELEASES_PAGE}" ;;
    *)   die "Downloading ${RELEASE_DL_BASE}/v${VER}/${TARBALL} failed: HTTP ${code}. Nothing was written." ;;
esac
code="$(fetch "${RELEASE_DL_BASE}/v${VER}/SHA256SUMS" "${STAGE}/SHA256SUMS")"
[ "${code}" = 200 ] || die "Could not download SHA256SUMS of ${VER} (HTTP ${code}), so the bundle cannot be checked. Nothing was written."
( cd "${STAGE}" && grep " ${TARBALL}\$" SHA256SUMS | sha256sum -c - >/dev/null 2>&1 ) \
    || die "${TARBALL} does not match the release's SHA256SUMS (a damaged or altered download). Nothing was written."
ok "${TARBALL}: checksum verified."
tar -xzf "${STAGE}/${TARBALL}" -C "${STAGE}" || die "Could not unpack ${TARBALL}. Nothing was written."
rm -f "${STAGE}/${TARBALL}" "${STAGE}/SHA256SUMS" "${STAGE}/latest.json"
ROOT="${STAGE}/taranac"
[ -f "${ROOT}/VERSION" ] || die "${TARBALL} holds no taranac/VERSION — not a release bundle. Nothing was written."

# A release before the offline mode would take the file as an ordinary bundle and then
# pull its images from the internet: refused here rather than on the server.
[ -f "${ROOT}/lib/offline-images.sh" ] || die "Taranac ${VER} cannot install or update from an offline bundle: the offline mode came in 1.4.1. Nothing was written.
  Choose a later release:  --version <ver>  (the releases: ${RELEASES_PAGE})"
LOCK="${ROOT}/IMAGES.lock"
[ -f "${LOCK}" ] || die "The ${VER} bundle carries no IMAGES.lock — it was built without image digests, so its images cannot be named or checked. Nothing was written."
PREFIX="$(sed -n 's/^IMAGE_PREFIX=//p' "${ROOT}/.env.example" 2>/dev/null | head -1 | tr -d '[:space:]"')"
PREFIX="${PREFIX%/}"
[ -n "${PREFIX}" ] || die "IMAGE_PREFIX is missing in the ${VER} bundle's .env.example — not a release bundle. Nothing was written."

# ── 2. Every image of the release, pulled by digest and named by its tag ─────
info "Taranac ${VER}: pulling every image of the release (IMAGES.lock) ..."
tags=(); wanted=""
# What this run pulls is removed from Docker once it is in the file (~6 GB for a
# release); an image that was here before — by tag or by digest — stays.
pulled=()
while IFS= read -r line; do
    line="${line%%#*}"; line="$(printf '%s' "${line}" | tr -d '[:space:]')"
    case "${line}" in *@sha256:*) ;; *) continue ;; esac
    ref="${line%@*}"; dg="${line##*@}"
    # shellcheck disable=SC2016  # the literal ${IMAGE_PREFIX} IMAGES.lock is written with
    case "${ref}" in '${IMAGE_PREFIX}/'*) ref="${PREFIX}/${ref#'${IMAGE_PREFIX}/'}" ;; esac
    case "${ref##*/}" in *:*) ;; *) die "IMAGES.lock names ${ref} without a tag — not a release bundle's list." ;; esac
    repo="${ref%:*}"
    info "  ${ref}"
    docker image inspect "${ref}" >/dev/null 2>&1 || docker image inspect "${repo}@${dg}" >/dev/null 2>&1 \
        || pulled+=("${ref}" "${repo}@${dg}")
    docker pull -q "${repo}@${dg}" >/dev/null \
        || die "Could not pull ${repo}@${dg} (above: why). Nothing was written; the images pulled so far stay in Docker."
    docker tag "${repo}@${dg}" "${ref}" || die "Could not tag ${repo}@${dg} as ${ref}."
    tags+=("${ref}")
    wanted="${wanted}${ref}"$'\t'"${ref}"$'\n'
done < "${LOCK}"
[ ${#tags[@]} -gt 0 ] || die "IMAGES.lock lists no images. Nothing was written."
verify_pulled_images "${LOCK}" "${PREFIX}" "${wanted}" || die "Nothing was written."

# ── 3. The bundle and images.tar, packed beside the output ───────────────────
printf '%s\n' "# Taranac offline bundle: images.tar holds every image of IMAGES.lock, saved under this prefix." \
              "IMAGE_PREFIX=${PREFIX}" > "${STAGE}/taranac/OFFLINE"
info "Saving ${#tags[@]} images into images.tar ..."
docker save -o "${STAGE}/taranac/images.tar" "${tags[@]}"

size_kb="$(du -k "${STAGE}/taranac/images.tar" | cut -f1)"
free_kb="$(df -Pk "${OUT}" 2>/dev/null | awk 'NR==2 { print $4 }')" || free_kb=""
case "${free_kb}" in
    ''|*[!0-9]*) ;;
    *) [ "${free_kb}" -ge $(( size_kb + 102400 )) ] \
           || die "Not enough free space in ${OUT} to pack the images: $(( free_kb / 1024 )) MiB free, $(( size_kb / 1024 + 100 )) MiB needed. Nothing was written." ;;
esac

NAME="taranac-offline-${VER}.tar.gz"
info "Packing ${NAME} ..."
# gzip -1: the image layers are compressed already; the old updaters read gzip.
tar -C "${STAGE}" --owner=0 --group=0 -cf - taranac | gzip -1 > "${STAGE}/${NAME}"
mv -f "${STAGE}/${NAME}" "${OUT}/${NAME}"
if [ ${#pulled[@]} -gt 0 ]; then
    docker rmi "${pulled[@]}" >/dev/null 2>&1 || true
    info "Removed the $(( ${#pulled[@]} / 2 )) image(s) this run pulled from Docker: they are in the file."
fi

echo
ok "Wrote ${OUT}/${NAME} ($(du -h "${OUT}/${NAME}" | cut -f1); ${#tags[@]} images, Taranac ${VER})."
printf '%s\n' "  Copy it to the server, then:" \
    "    install (a new host):     tar xzf ${NAME} && cd taranac && ./install.sh" \
    "    update (installed host):  ./taranac update --from <path>/${NAME}   (every node of a cluster, in the order HA.md gives)"
