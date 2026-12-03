#!/usr/bin/env bash
# =============================================================================
# offline-images.sh — the release's images checked against IMAGES.lock, and the
# offline bundle's images (images.tar) loaded. Sourced by taranac-update.sh,
# install.sh and offline-prepare.sh, never executed. The caller defines ok / warn /
# info and c_red / c_reset.
#
# The offline bundle (`./taranac offline-prepare`) is the release bundle plus two
# files at its root: images.tar (`docker save` of every image in IMAGES.lock, saved
# by tag) and OFFLINE (the IMAGE_PREFIX those tags carry). install.sh loads
# images.tar when it lies beside it; `./taranac update --from <file>` loads it from
# the file.
#
# WHY ONLY THE CONTAINERD IMAGE STORE
#   An image is checked by the registry digest IMAGES.lock lists. After `docker load`
#   the containerd image store keeps that digest (RepoDigests) and resolves the
#   compose files' pinned references (postgres:16-alpine@sha256:…); Docker's classic
#   store keeps neither, so nothing could be checked and `up -d` would go to the
#   registry for Postgres anyway (measured on a 1.3.4 → 1.4.0 stand). An archive made
#   on a classic store and loaded on a containerd one carries a digest of its own
#   making. So both ends need the containerd store, and a classic one is refused
#   before anything changes.
# =============================================================================
# shellcheck disable=SC2154  # c_red / c_reset: the caller's

# ── The key an image is looked up by in IMAGES.lock ──────────────────────────
# IMAGES.lock ships in the bundle, so SHA256SUMS (checked when the bundle was
# downloaded) covers it. One line per image, `<ref>@sha256:<digest>`; our own images are
# written `${IMAGE_PREFIX}/<svc>:<ver>` with the prefix LITERAL, because the digest does
# not depend on the registry path — a digest-preserving copy (imagetools create,
# skopeo copy --all, crane copy) carries the same manifest to any mirror.
#
# The key: the reference without its digest and tag, with this install's IMAGE_PREFIX
# folded back into the literal the list uses.
image_lock_key() {  # <image ref> <prefix>
    local ref="${1%%@*}" prefix="$2" last
    last="${ref##*/}"
    case "${last}" in *:*) ref="${ref%:*}" ;; esac
    if [ -n "${prefix}" ]; then
        case "${ref}" in "${prefix}/"*) ref="\${IMAGE_PREFIX}/${ref#"${prefix}"/}" ;; esac
    fi
    printf '%s' "${ref}"
}

verify_pulled_images() {  # <lock file> <prefix> <wanted service\timage lines> → 1 on any mismatch
    local lock="$1" prefix="$2" wanted="$3" line key dg svc img want have
    local -A expected=()
    while IFS= read -r line; do
        line="${line%%#*}"; line="$(printf '%s' "${line}" | tr -d '[:space:]')"
        case "${line}" in *@sha256:*) ;; *) continue ;; esac
        key="$(image_lock_key "${line%@*}" "")"
        dg="${line##*@}"
        expected["${key}"]="${dg}"
    done < "${lock}"

    local -a bad=(); local checked=0
    while IFS=$'\t' read -r svc img; do
        [ -n "${svc}" ] || continue
        key="$(image_lock_key "${img}" "${prefix}")"
        want="${expected[${key}]:-}"
        if [ -z "${want}" ]; then
            bad+=("${svc}: ${img} — not in this release's IMAGES.lock")
            continue
        fi
        have="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "${img}" 2>/dev/null || true)"
        if printf '%s\n' "${have}" | grep -qF "@${want}"; then
            checked=$((checked + 1))
        elif [ -z "$(printf '%s' "${have}" | tr -d '[:space:]')" ]; then
            bad+=("${svc}: ${img} — has no registry digest (built or loaded locally?), release lists ${want}")
        else
            bad+=("${svc}: ${img} — pulled $(printf '%s' "${have}" | head -1 | sed 's/.*@//'), release lists ${want}")
        fi
    done <<<"${wanted}"

    if [ ${#bad[@]} -gt 0 ]; then
        printf '%s\n' "${c_red}✗ These images do not match the digests this release was built with:${c_reset}" >&2
        printf '      %s\n' "${bad[@]}" >&2
        return 1
    fi
    ok "Verified ${checked} image(s) against the release's IMAGES.lock."
    return 0
}

# ── The image store ──────────────────────────────────────────────────────────
# 0 = Docker runs the containerd image store. Docker reports it as the driver-type of
# its storage driver ("overlayfs" with io.containerd.snapshotter.v1 on Docker 29; the
# classic store says "overlay2" and its backing filesystem).
offline_store_is_containerd() {
    docker info --format '{{.Driver}} {{json .DriverStatus}}' 2>/dev/null | grep -q 'io\.containerd\.snapshotter\.v1'
}

# The refusal, said the same way on the preparing machine and on the server.
offline_require_containerd() {  # → 0, or 1 with the refusal printed
    offline_store_is_containerd && return 0
    local drv; drv="$(docker info --format '{{.Driver}}' 2>/dev/null || true)"
    printf '%s\n' "${c_red}✗ The offline bundle needs Docker's containerd image store, and this Docker uses the classic one${drv:+ (storage driver ${drv})}. Nothing was changed.${c_reset}" \
        "  After 'docker load' the classic store loses the registry digests the release's images are" \
        "  checked by (IMAGES.lock), so the images could not be verified and Postgres would still be" \
        "  fetched from the registry. How to switch the store on: INSTALL.md, section" \
        "  \"Offline installation and update\" → \"The containerd image store\"." >&2
    return 1
}

# ── The offline bundle ───────────────────────────────────────────────────────
# The IMAGE_PREFIX the tags in images.tar carry: OFFLINE says, the bundle's
# .env.example otherwise (what offline-prepare.sh reads it from).
offline_bundle_prefix() {  # <bundle dir>
    local p=""
    [ -f "$1/OFFLINE" ] && p="$(sed -n 's/^IMAGE_PREFIX=//p' "$1/OFFLINE" | head -1 | tr -d '[:space:]"')"
    [ -n "${p}" ] || p="$(sed -n 's/^IMAGE_PREFIX=//p' "$1/.env.example" 2>/dev/null | head -1 | tr -d '[:space:]"')"
    printf '%s' "${p%/}"
}

# The loaded images are found under the prefix they were saved with; a host that
# reads its images under another one (a node pointed at a mirror) would not find them,
# and they are not renamed here.
offline_require_prefix() {  # <bundle dir> <host prefix> <setting name> <file to fix it in> → 0, or 1 said
    local want; want="$(offline_bundle_prefix "$1")"
    local have="${2%/}"
    [ -z "${want}" ] || [ "${want}" = "${have}" ] && return 0
    printf '%s\n' "${c_red}✗ The offline bundle's images are named ${want}/…, and this host reads its images from ${have}/… (${3} in ${4}). Nothing was changed.${c_reset}" \
        "  The loaded images would not be found. Either set ${3}=${want} in ${4} and run this again," \
        "  or prepare the offline bundle on a machine that pulls from ${have} (IMAGE_PREFIX in its .env.example)." >&2
    return 1
}

# `docker load` of images.tar, from the file itself (install.sh: it lies beside the
# bundle) or streamed out of the offline bundle's tarball (the updater: never
# unpacked to disk — /tmp is a RAM disk on recent Ubuntu, and the archive is ~2 GB).
offline_load_images() {  # <images.tar> | <offline bundle tarball> stream
    info "Loading the images from the offline bundle (a few minutes; nothing is downloaded) ..."
    if [ "${2:-}" = stream ]; then
        tar -xzOf "$1" taranac/images.tar | docker load
    else
        docker load -i "$1"
    fi
}

# ── One component's images out of the offline bundle ─────────────────────────
# A standalone collector or captive portal runs one or two of the release's images, and
# its own tool (collector-join.sh --update, portal-join.sh --update) takes the same
# taranac-offline-<ver>.tar.gz the core's nodes do. `docker load` takes images.tar only
# whole, so every image of the release is loaded; the ones this host does not run are
# removed right after, unless they were here before. The archive's OFFLINE, VERSION
# and IMAGES.lock are read first (one pass over the file, nothing loaded yet).
offline_bundle_read() {  # <file> <dir> → 0 = an offline bundle, its files in <dir>/taranac; 1 = not one
    tar -xzf "$1" -C "$2" taranac/OFFLINE taranac/VERSION taranac/IMAGES.lock >/dev/null 2>&1 || true
    [ -f "$2/taranac/OFFLINE" ] && [ -f "$2/taranac/VERSION" ] && [ -f "$2/taranac/IMAGES.lock" ]
}

# Room for the whole images.tar: what was loaded from a 1.9 GB archive took about
# 6 GB (1.4.1-rc2), so four times the file is asked for, where the images are stored.
offline_room_for() {  # <file> → 0, or 1 with the refusal printed
    local need_kb free_kb=0 f p
    need_kb=$(( $(stat -c %s "$1") / 1024 * 4 ))
    for p in /var/lib/containerd "$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)"; do
        [ -d "${p}" ] || continue
        f="$(df -Pk "${p}" 2>/dev/null | awk 'NR==2 {print $4}')"
        [ -n "${f}" ] || continue
        if [ "${free_kb}" = 0 ] || [ "${f}" -lt "${free_kb}" ]; then free_kb="${f}"; fi
    done
    [ "${free_kb}" = 0 ] || [ "${free_kb}" -ge "${need_kb}" ] && return 0
    printf '%s\n' "${c_red}✗ Not enough free disk to load the offline bundle: about $(( need_kb / 1024 )) MiB needed, $(( free_kb / 1024 )) MiB free. Nothing was changed.${c_reset}" \
        "  docker load takes every image of the release; the ones this host does not run are removed again right after." >&2
    return 1
}

# What a load of the whole images.tar brought that this host does not run goes again,
# unless it was here before — said, so the operator knows where the 2 GB went.
offline_drop_unwanted() {  # <docker load output file> <refs here before, one per line> <image ref this host runs>...
    local out="$1" before="$2" ref n=0 keep
    shift 2
    [ $# -gt 0 ] || return 0    # what this host runs is not known: nothing is removed
    keep="$(printf '%s\n' "$@")"
    while IFS= read -r ref; do
        [ -n "${ref}" ] || continue
        grep -qxF -- "${ref}" <<<"${keep}" && continue
        grep -qxF -- "${ref}" <<<"${before}" && continue
        docker rmi "${ref}" >/dev/null 2>&1 && n=$((n + 1))
    done < <(sed -n 's/^Loaded image: //p' "${out}")
    [ "${n}" = 0 ] || info "Removed ${n} image(s) of the bundle this host does not run."
    return 0
}

offline_load_only() {  # <file> <dir offline_bundle_read filled> <image ref>... → 0 = loaded and verified; 1 = refused (said)
    local file="$1" meta="$2"; shift 2
    local prefix ver before img wanted="" missing=""
    ver="$(tr -d '[:space:]' < "${meta}/taranac/VERSION")"
    prefix="$(offline_bundle_prefix "${meta}/taranac")"
    offline_require_containerd || return 1
    offline_room_for "${file}" || return 1
    before="$(docker image ls --format '{{.Repository}}:{{.Tag}}' 2>/dev/null || true)"
    offline_load_images "${file}" stream | tee "${meta}/load.out" || {
        printf '%s\n' "${c_red}✗ Could not load the images from ${file} (the docker error is above).${c_reset}" >&2
        return 1
    }
    for img in "$@"; do
        if docker image inspect "${img}" >/dev/null 2>&1; then
            wanted+="${img##*/}"$'\t'"${img}"$'\n'
        else
            missing+="      ${img}"$'\n'
        fi
    done
    # What this host does not run goes again, whatever the verdict below.
    offline_drop_unwanted "${meta}/load.out" "${before}" "$@"
    if [ -n "${missing}" ]; then
        printf '%s\n' "${c_red}✗ The offline bundle (Taranac ${ver}, images ${prefix:-?}/…) does not carry:${c_reset}" >&2
        printf '%s' "${missing}" >&2
        printf '%s\n' "  Prepare one for the version this host needs:  ./taranac offline-prepare --version <ver>" >&2
        return 1
    fi
    verify_pulled_images "${meta}/taranac/IMAGES.lock" "${prefix}" "${wanted}"
}
