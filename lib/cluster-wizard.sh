#!/usr/bin/env bash
# =============================================================================
# cluster-wizard.sh — the PRIMARY-side commands of the HA setup wizard.
#   ./taranac cluster init
#   ./taranac cluster add-witness --address 10.0.0.3
#   ./taranac cluster add-node    --address 10.0.0.2
#   ./taranac cluster remove-witness
#   ./taranac cluster reinit <member>      (any database node: rebuild one member's data)
#
# Design: docs/spec/backend/infra/cluster.md. This file is orchestration only —
# every mechanism it drives already exists and is owned elsewhere:
#   cluster-manifest.py   the manifest (config/cluster.yml) — read/write
#   ha-convert.sh         standalone → seed conversion (TWO-PHASE by default)
#   cluster-broker.py     the one-shot host-side join channel
#   ./taranac cluster …   join tokens + status, inside the api container
#
# WHY THE ORDER OF THE THREE COMMANDS IS FIXED
# --------------------------------------------
# It is physics, not preference, and it comes from two refusals that already
# exist in the shipped HA feature:
#   * `ha-convert.sh --continue` refuses to prune the etcd ring unless the
#     WITNESS is already a live member (ha-convert.sh, the "witness-presence
#     guard") — pruning without it strands the seed as a 1-member cluster the
#     witness could never join;
#   * `ha-join.sh` refuses a cluster whose ETCD_INITIAL_CLUSTER lists fewer than
#     three etcd members — a 2-node ring has no quorum on a partition.
# So: init prepares, add-witness completes the conversion, add-node grows it.
# The wizard turns those refusals into a guided sequence; it does not route
# around them, and it never invents a third way to do the same thing.
#
# WHY `init` CANNOT FINISH THE CONVERSION BY ITSELF
# -------------------------------------------------
# Securing etcd is a chicken-and-egg: the witness must be up BEFORE the convert
# (or the convert prunes it), but the witness needs a server leaf signed by a CA
# that only the convert's PREPARE phase generates. Hence `--prepare` … witness …
# `--continue`. `init` therefore runs --prepare and STOPS, and says plainly what
# comes next and why. There is no flag here that fuses the two phases, because
# there is no way to fuse them that is not a lie about what was observed.
#
# THE STEP CONTRACT (the house rule this file exists to honour)
# ------------------------------------------------------------
# Every step announces itself BEFORE it runs, asserts an OBSERVABLE outcome, and
# on failure names the step and carries its own cure:
#     step 4/9: node-2 did not publish its config fingerprint within 30s
# "the command returned 0" is never an outcome. An installer may not report a
# success it has not observed — under HA the difference is invisible until the
# failover that needs it.
# =============================================================================
set -uo pipefail   # NOT -e: every failure here is reported by a named step, and
                   # a bare `set -e` abort would print nothing an operator can act on.
# A pre-edit copy of the manifest left by a step that failed before publishing is
# not the operator's file and must not pile up next to it.
trap '[ -z "${MANIFEST_SNAPSHOT:-}" ] || rm -f "${MANIFEST_SNAPSHOT}"; topology_unlock' EXIT

LIB="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HERE="$(dirname "${LIB}")"                                              # install root
cd "${HERE}"
# The cure for a file missing from this bundle: this release once more, every file put back.
# A plain `./taranac update` is a no-op on a node already on its version. Only the files:
# without --no-restart the stack is recreated, and an HA DB member rewrites its bootstrap
# lists first (a Patroni restart; on the leader, a failover) — for one missing file.
REPAIR_VER="$(head -1 "${HERE}/VERSION" 2>/dev/null | tr -d '[:space:]' || true)"
REPAIR_CMD="./taranac update --repair --version ${REPAIR_VER:-<this release>} --no-restart"

ENV_FILE="${HERE}/.env"
MANIFEST="${HERE}/config/cluster.yml"
CM="${LIB}/cluster-manifest.py"
BROKER="${LIB}/cluster-broker.py"
CONVERT="${LIB}/ha-convert.sh"
WRAPPER="${HERE}/taranac"
CA_DIR="${HERE}/config/etcd-ca"
TLS_DIR="${HERE}/config/etcd-tls"
SECRETS_DIR="${HERE}/config/cluster-secrets"

# The freshness window for a member's heartbeat. There must be exactly ONE notion
# of "recent" in the product, and it lives in the backend
# (service_health.STALE_AFTER_SECONDS = 3 missed 30s beats). We READ it from the
# running api rather than restate it; this literal is only the fallback for when
# the api cannot be reached, and it is deliberately the same number so the
# fallback can never silently widen the window.
STALE_AFTER_SECONDS=90

# ── Output: the step contract ────────────────────────────────────────────────
STEP_NO=0; STEP_TOTAL=0; STEP_NAME=""

steps()  { STEP_TOTAL="$1"; STEP_NO=0; }
step()   { STEP_NO=$((STEP_NO + 1)); STEP_NAME="$1"
           printf '\n\033[1mstep %d/%d:\033[0m %s\n' "${STEP_NO}" "${STEP_TOTAL}" "$1"; }
ok()     { printf '   \033[32m✓\033[0m %s\n' "$1"; }
info()   { printf '     %s\n' "$1"; }
warn()   { printf '   \033[33m!\033[0m %s\n' "$1"; }
hdr()    { printf '\n\033[1m%s\033[0m\n' "$1"; }
note()   { info "$1"; }

# A plain failure (argument validation, a guard outside any step). The first line
# is what went wrong; every following line is the cure. A message with no cure is
# a defect — an operator must never have to guess the next command.
fail() {
  printf '\n\033[31m✗ cluster-wizard: %s\033[0m\n' "$1" >&2
  shift
  local line; for line in "$@"; do printf '  %s\n' "${line}" >&2; done
  evicted_state >&2
  exit 1
}

# A failure INSIDE a step: names the step, so the operator knows exactly which
# observable outcome did not happen — not that "it failed".
step_fail() {
  printf '\n\033[31m✗ step %d/%d: %s — %s\033[0m\n' \
    "${STEP_NO}" "${STEP_TOTAL}" "${STEP_NAME}" "$1" >&2
  shift
  local line; for line in "$@"; do printf '  %s\n' "${line}" >&2; done
  evicted_state >&2
  exit 1
}

# ── What this run has already done that a failure does not undo ─────────────
# `add-node --reinstall` / `add-witness --reinstall` EVICT the member first and only
# then try to bring it back. A failure after the eviction used to end with "Nothing
# was changed on this cluster" — in the field (1.3.3) the ring was already down to
# two members while both consoles said so. So the eviction is recorded the moment it
# succeeds, and every failure from then on (step_fail, fail) states it, with the one
# command that brings the member back. Cleared once the member has rejoined.
EVICTED_NAME=""; EVICTED_ADDR=""; EVICTED_VERB=""
evicted_state() {
  [ -n "${EVICTED_ADDR}" ] || return 0
  printf '\n  This run has already taken %s (%s) out of the cluster (--reinstall), and that\n' \
    "${EVICTED_NAME:-the member}" "${EVICTED_ADDR}"
  printf '  is not undone: it is in neither the etcd ring nor the node roster now, and the\n'
  printf '  cluster runs without it. Once the cause above is fixed, add it back — it is not a\n'
  printf '  member any more, so without --reinstall:\n'
  printf '%s\n' "    ./taranac cluster ${EVICTED_VERB:-add-node} --address ${EVICTED_ADDR}"
}

# ── .env access — the same idiom as ha-convert.sh/ha-join.sh, deliberately ────
# One parser for the host's .env across the bundle. `getenv` takes the LAST
# assignment (install.sh ships the HA keys commented out, so the wizard's own
# appended line is the live one).
# An ABSENT key is an empty value, not an error. Without `|| true` this pipeline exits 1
# when grep matches nothing, and under `set -euo pipefail` a bare assignment —
# VAR="$(getenv MISSING)" — kills the script SILENTLY, mid-step, with no message at
# all. Fixed in the sibling scripts after it cost an afternoon; missed here until the
# wrong-terminal guard read a key a fresh node does not have and the join just died.
getenv() { grep -E "^$1=" "${ENV_FILE}" 2>/dev/null | tail -1 | cut -d= -f2- || true ; }
setenv() {
  local k="$1" v="$2" esc
  if grep -qE "^${k}=" "${ENV_FILE}"; then
    esc=$(printf '%s' "${v}" | sed -e 's/[&|]/\\&/g')
    sed -i "s|^${k}=.*|${k}=${esc}|" "${ENV_FILE}"
  else
    printf '%s=%s\n' "${k}" "${v}" >> "${ENV_FILE}"
  fi
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail \
    "$1 is not installed on this host, and the wizard needs it." \
    "Install it and re-run:  sudo bash bootstrap.sh"
}

# How long the post-join verification steps wait for their observable outcome.
# A knob rather than a constant because the honest answer depends on the cluster:
# Patroni has finished cloning by the time the broker returns, but promotion and
# the first streaming report still take a moment, and a very large database on a
# slow link stretches that. Overridable with --wait-seconds; never silently
# widened, because a longer wait must be the operator's decision, not ours.
WAIT_SECONDS=120

# Poll <command…> until it succeeds or the budget runs out. Returns the
# command's verdict — never "we waited, so assume it worked".
wait_until() {  # <seconds> <command...>
  local budget="$1"; shift
  local deadline=$((SECONDS + budget))
  while :; do
    "$@" && return 0
    [ "${SECONDS}" -lt "${deadline}" ] || return 1
    sleep 1
  done
}

# This node's Postgres says it is the primary. `not pg_is_in_recovery()` is the
# only answer that proves it — a running container proves nothing.
is_local_primary() {
  docker exec taranac-db psql -U taranac -d taranac -tAc "select not pg_is_in_recovery()" 2>/dev/null \
    | grep -qi '^t'
}

# <address> is an etcd member that VOTES. A learner is present and does not count
# toward quorum, so it must never satisfy this.
is_voting_member() {
  etcd_members | grep -F -- "//$1:2380" | grep -qv "$(printf '\ttrue')$"
}

# What THIS primary sees on the wire for a replica. Not "is the container up" and
# not "is there a roster row": a cluster that looks healthy while one node cannot
# follow a failover is worse than one that failed loudly, because nobody finds out
# until the failover.
replication_state() {  # <address> <node-name>
  psql_q "SELECT state FROM pg_stat_replication
          WHERE client_addr = '$1'::inet OR application_name = '$2'"
}
is_streaming() { case "$(replication_state "$1" "$2")" in *streaming*) return 0 ;; *) return 1 ;; esac; }

# ── The manifest helper ──────────────────────────────────────────────────────
# bash never edits config/cluster.yml itself: the operator's hand-written `skip:`
# section lives in that file, and a sed-edited source of truth is a source of
# drift. Everything goes through cluster-manifest.py, whose exit codes we branch on.
cm() { python3 "${CM}" "$@" --file "${MANIFEST}"; }

# ── The manifest's cluster-wide copy ─────────────────────────────────────────
# WHY THIS EXISTS
# ---------------
# config/cluster.yml used to live ONLY on the machine that ran `init`. Lose that
# machine and the cluster could never be grown or repaired again: every command
# that touches the topology dies at "no cluster manifest at config/cluster.yml",
# and the remedy that message prints — `cluster init` — is the one command that
# must NEVER be run against a live cluster. The etcd CA was distributed to every
# node for exactly this reason; the manifest is the other half of the same fix.
# The rule it serves is the owner's: anything the original primary can do must
# work on any node that takes the primary role.
#
# HOW
# ---
# The manifest TEXT is published into the replicated settings store, so it
# travels the way every other cluster-wide fact already does. bash never touches
# the database — it goes through the api container, exactly like the
# `cluster join-token` call in add-node:
#     ./taranac cluster manifest-publish  < config/cluster.yml
#     ./taranac cluster manifest-fetch    > <a temp file>
#     ./taranac cluster manifest-info     -> eval-able MP_* metadata
#
# `manifest-fetch` exits 5 when nothing has ever been published — a code no other
# failure uses. That distinction is load-bearing: "the cluster holds no copy"
# means publish ours, "the cluster could not be asked" means stop and say so, and
# collapsing the two would let a node overwrite a manifest it never managed to read.
MANIFEST_ABSENT_RC=5

# Indent a captured block under the step contract's output, so a multi-line
# message from the api does not land at column 0 in the middle of a step.
indent_block() { printf '%s\n' "$1" | sed 's/^/     /'; }

# Publish the LOCAL manifest to the cluster. Returns 1 (and says why) when the
# cluster's copy could not be updated; publish_or_stop is the fatal form every
# topology command uses BEFORE it acts.
publish_manifest() {
  [ -f "${MANIFEST}" ] || return 0
  local out rc
  if [ ! -x "${WRAPPER}" ]; then
    warn "./taranac is missing from the bundle, so config/cluster.yml was NOT published"
    info "Cure: refresh the bundle once, then retry:  bash taranac-update.sh ${REPAIR_CMD#./taranac }"
    return 1
  fi
  out="$("${WRAPPER}" cluster manifest-publish < "${MANIFEST}" 2>&1)"; rc=$?
  if [ ${rc} -ne 0 ]; then
    warn "the cluster's copy of config/cluster.yml was NOT updated"
    indent_block "${out}"
    return 1
  fi
  ok "config/cluster.yml published to the cluster — every node can read it"
  return 0
}

# ── Publication comes BEFORE the action, and it is fatal ─────────────────────
# Every topology command (init, add-witness, add-node, remove-node, remove-witness)
# writes its change into config/cluster.yml, PUBLISHES it, and only then touches the
# ring, the roster or another machine. A publication that fails stops the command
# with the local file put back as it was — nothing changed anywhere.
#
# WHY NOT "publish best-effort, after": that is what this used to do, and it is what
# made the rule "the published copy wins" unsafe. add-node on node A could not
# publish, carried on, joined node D; the next command on node B took the cluster's
# copy — which had never heard of D — and D vanished from the cluster's own
# description of itself. With publication first and fatal, the published copy is
# always at least as new as any action taken, so every node may take it WHOLE.
#
# <snapshot> is the copy taken before the edit (manifest_snapshot), restored on a
# failure; empty = this run created the file, which is then removed.
MANIFEST_SNAPSHOT=""
manifest_snapshot() {
  MANIFEST_SNAPSHOT=""
  [ -f "${MANIFEST}" ] || return 0
  MANIFEST_SNAPSHOT="$(mktemp "${MANIFEST}.pre.XXXXXX")" && cp -p "${MANIFEST}" "${MANIFEST_SNAPSHOT}"
}
manifest_rollback() {
  if [ -n "${MANIFEST_SNAPSHOT}" ] && [ -f "${MANIFEST_SNAPSHOT}" ]; then
    mv -f "${MANIFEST_SNAPSHOT}" "${MANIFEST}"
  elif [ -z "${MANIFEST_SNAPSHOT}" ]; then
    rm -f "${MANIFEST}"
  fi
  MANIFEST_SNAPSHOT=""
}
manifest_commit() { [ -z "${MANIFEST_SNAPSHOT}" ] || rm -f "${MANIFEST_SNAPSHOT}"; MANIFEST_SNAPSHOT=""; }

# The publication record_in_manifest kept back before the conversion (there was no
# other node, and the api may have been down): made now, by the converted node. Not
# fatal — every node is still this one — but said, with the command that makes it.
publish_deferred_manifest() {
  [ -n "${MANIFEST_PUBLISH_DEFERRED}" ] || return 0
  MANIFEST_PUBLISH_DEFERRED=""
  publish_manifest && return 0
  warn "config/cluster.yml is complete on this node, but the cluster's copy is not updated yet;"
  info "the next node added would not find it. Publish it once the api answers:"
  info "  ./taranac cluster manifest-publish < config/cluster.yml"
  return 0
}

publish_or_stop() {  # <what is about to happen, for the message>
  if publish_manifest; then
    manifest_commit
    return 0
  fi
  manifest_rollback
  # A node mid-update (its api waits for the leader's schema; the update finisher
  # holds the rest of its stack) cannot bring its api back — that happens when the
  # LEADER is updated. The cure there is another machine, so it is named.
  if [ "$(docker inspect --format '{{.State.Running}}' taranac-update-finisher 2>/dev/null)" = "true" ]; then
    local leader; leader="$(patroni_leader_name)"
    if [ -n "${leader}" ] && [ "${leader}" = "$(getenv TARANAC_NODE_NAME)" ]; then
      step_fail "the cluster's copy of config/cluster.yml could not be updated, so ${1} was NOT done" \
        "Nothing was changed: this node's file is back as it was, and the ring, the roster and" \
        "every other machine are untouched." \
        "This node is the leader, part-way through an update: its api is migrating the schema." \
        "Cure: wait for the update to finish here, then run the same command again. Watch it:" \
        "  docker logs -f taranac-update-finisher"
    fi
    step_fail "the cluster's copy of config/cluster.yml could not be updated, so ${1} was NOT done" \
      "Nothing was changed: this node's file is back as it was, and the ring, the roster and" \
      "every other machine are untouched." \
      "This node is part-way through an update: its api waits for the leader's schema and" \
      "cannot write the copy until the leader is updated. Cure: run the same command on the" \
      "leader${leader:+ (${leader})} instead — or finish the update first, on the leader:" \
      "  ./taranac update"
  fi
  step_fail "the cluster's copy of config/cluster.yml could not be updated, so ${1} was NOT done" \
    "Nothing was changed: this node's file is back as it was, and the ring, the roster and" \
    "every other machine are untouched. The change is published BEFORE it is made, so the" \
    "copy every node takes is never older than the cluster it describes." \
    "Cure: bring the api back on this node (it writes the copy into the replicated" \
    "database), then run the same command again:" \
    "  ./taranac ps" \
    "  ./taranac logs --tail 50 api"
}

# Fetch the published manifest into <destination>.
#   0  fetched                    · the file is written and non-empty
#   5  nothing has been published · MANIFEST_ABSENT_RC, an ANSWER, not a failure
#   1  the cluster could not be asked (api down, no wrapper, empty reply)
# The reason for a 1 is left in <destination>.err for the caller to print.
fetch_published_manifest() {  # <destination file>
  local dest="$1" rc
  [ -x "${WRAPPER}" ] || { printf './taranac is missing from the bundle\n' > "${dest}.err"; return 1; }
  "${WRAPPER}" cluster manifest-fetch > "${dest}" 2> "${dest}.err"; rc=$?
  [ ${rc} -eq 0 ] || return ${rc}
  # A zero exit with no bytes would be a contract violation upstream; treat it as
  # "could not be asked" rather than as an empty manifest, which would then be
  # written over a perfectly good local file.
  [ -s "${dest}" ] || { printf 'the api returned an empty manifest\n' > "${dest}.err"; return 1; }
  return 0
}

# When the published copy was last written, in epoch seconds (empty if unknown).
manifest_published_epoch() {
  local meta
  meta="$("${WRAPPER}" cluster manifest-info 2>/dev/null | grep '^MP_' || true)"
  [ -n "${meta}" ] || return 1
  MP_PUBLISHED_AT_EPOCH=""
  # shellcheck disable=SC1090
  eval "${meta}"
  [ -n "${MP_PUBLISHED_AT_EPOCH:-}" ] || return 1
  printf '%s\n' "${MP_PUBLISHED_AT_EPOCH}"
}

# Print HOW the two copies differ, and set CM_SAME_TOPOLOGY / CM_SKIPS_ONLY_THERE
# for the caller's decision. Comparing YAML is cluster-manifest.py's job — a
# grep-based diff would call two identical documents different over a comment.
# Returns non-zero only if the comparison itself could not be made.
describe_manifest_difference() {  # <the published copy>
  local published="$1" out rc kind text
  CM_IDENTICAL=""; CM_SAME_TOPOLOGY=""; CM_SKIPS_ONLY_HERE=""; CM_SKIPS_ONLY_THERE=""
  out="$(cm compare --other "${published}" 2>&1)"; rc=$?
  local machine; machine="$(printf '%s\n' "${out}" | grep '^CM_' || true)"
  # shellcheck disable=SC1090
  [ -n "${machine}" ] && eval "${machine}"
  if [ ${rc} -ne 0 ] || [ -z "${CM_SAME_TOPOLOGY}" ]; then
    warn "the two copies of the manifest could not be compared"
    indent_block "$(printf '%s\n' "${out}" | grep -v '^CM_')"
    return 1
  fi

  # Only printf inside the loop — nothing here reads stdin, so nothing can eat the
  # heredoc that feeds `read` (the trap that once silently truncated a sweep to its
  # first entry).
  while IFS="$(printf '\t')" read -r kind text; do
    [ -n "${kind}" ] || continue
    case "${kind}" in
      only-here)       printf "     · only in THIS node's file:    %s\n" "${text}" ;;
      only-there)      printf "     · only in the cluster's copy:  %s\n" "${text}" ;;
      skip-only-here)  printf "     · skip: entry only here:       %s\n" "${text}" ;;
      skip-only-there) printf "     · skip: entry only in the cluster's copy: %s\n" "${text}" ;;
      *)               printf '     · %s: %s\n' "${kind}" "${text}" ;;
    esac
  done <<EOF
$(printf '%s\n' "${out}" | grep -v '^CM_')
EOF

  # Which is newer — a HINT, said as one. The two timestamps come off two
  # different clocks (this host's filesystem and the primary's database), so it
  # orders them; it does not prove anything.
  local pub_epoch local_epoch
  pub_epoch="$(manifest_published_epoch 2>/dev/null || true)"
  local_epoch="$(stat -c %Y "${MANIFEST}" 2>/dev/null || true)"
  if [ -n "${pub_epoch}" ] && [ -n "${local_epoch}" ]; then
    local newer_here="" newer_there="" verdict="(two different clocks — treat 'newer' as a hint, not as proof)"
    if [ "${pub_epoch}" -gt "${local_epoch}" ] 2>/dev/null; then
      newer_there="  <- newer"
    elif [ "${local_epoch}" -gt "${pub_epoch}" ] 2>/dev/null; then
      newer_here="  <- newer"
    else
      # Same second on two different clocks proves nothing at all — claiming one
      # is newer here would be inventing an ordering out of rounding.
      verdict="(the same second on two different clocks — which is newer cannot be told)"
    fi
    info ""
    info "this node's file:     $(date -d "@${local_epoch}" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || echo "${local_epoch}")${newer_here}"
    info "the cluster's copy:   $(date -d "@${pub_epoch}" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || echo "${pub_epoch}")${newer_there}"
    info "${verdict}"
  fi
  return 0
}

# Make sure THIS node holds the cluster's config/cluster.yml before anything is
# recorded in it. The rule, since publication became fatal and first (above):
#
#   the published copy WINS, WHOLE.
#
#   no local file, a published copy   -> take it (the late-joined node's case: it
#                                        never ran init and never held one).
#   no local file, nothing published  -> stop: there is no source of truth.
#   a local file, nothing published   -> publish ours (first run after an upgrade).
#   identical                         -> nothing to do.
#   they differ, in ANY way           -> take the published copy whole; this node's
#                                        file is kept beside it as a dated .bak, and
#                                        the difference is printed.
#   the cluster cannot be asked       -> stop: this command must publish before it
#                                        acts, which it could not do either.
#
# WHY WHOLE, and no merging of skip: entries: a merge cannot tell an entry added here
# from one an operator deliberately deleted from the cluster's copy, so it resurrects
# what was removed on purpose. Every topology change is published before it is made,
# so the published copy is the newest description by construction; an entry that only
# this node's file carried was never part of the cluster's description, and the .bak
# keeps it for the operator to publish deliberately.
#
# Idempotent within one run: a command may need the manifest in place EARLIER than
# the step that records into it (add-node sweeps leftovers first, and a sweep that
# reads an absent manifest sees "nothing is declared" and would strip every
# declaration out of .env). Ensuring twice would ask the api twice and print the
# same two lines twice, so the first call wins and the second is a no-op.
MANIFEST_ENSURED=""

ensure_manifest() {
  [ -z "${MANIFEST_ENSURED}" ] || return 0
  MANIFEST_ENSURED=1
  # Before the conversion the seed's own file is the cluster's only copy — init wrote
  # it, and no other node exists to hold another. The api that would be asked may be
  # down by then (a conversion that stopped part-way), and asking it is what stopped
  # the one command that finishes the conversion. So it is not asked.
  if [ "$(getenv TARANAC_HA)" != "1" ] && [ -f "${MANIFEST}" ]; then
    ok "not converted yet — config/cluster.yml here is the cluster's only copy"
    return 0
  fi
  local work published rc
  work="$(mktemp -d)"; published="${work}/published.yml"
  fetch_published_manifest "${published}"; rc=$?

  if [ ! -f "${MANIFEST}" ]; then
    case ${rc} in
      0)
        local vout
        vout="$(python3 "${CM}" validate --file "${published}" 2>&1)" || step_fail \
          "the manifest published by this cluster does not parse" \
          "$(indent_block "${vout}")" \
          "Nothing was written here. The cluster's copy is what every node would restore" \
          "from, so it is not installed unread." \
          "Cure: fix it on the node that holds a good config/cluster.yml and re-publish:" \
          "  ./taranac cluster manifest-publish < config/cluster.yml"
        mkdir -p "${HERE}/config"
        mv -f "${published}" "${MANIFEST}" || step_fail \
          "the cluster's manifest could not be written to ${MANIFEST}" \
          "Cure: the bundle directory must be writable by you:" \
          "  sudo chown -R \$(id -u):\$(id -g) ${HERE}/config"
        ok "config/cluster.yml was missing here — restored it from the cluster's published copy"
        # Say WHAT was restored, not where the temp copy sat: the validator names
        # the cluster and every node, which is exactly the confirmation an operator
        # needs before this node starts recording into it.
        info "it declares $(printf '%s' "${vout}" | sed 's/^.*is valid — //')"
        ;;
      "${MANIFEST_ABSENT_RC}")
        rm -rf "${work}"
        step_fail "there is no config/cluster.yml on this node, and no node has published one" \
          "The manifest is the cluster's declared source of truth — which nodes exist, and" \
          "which divergences the operator has already accepted. Without it this command has" \
          "nothing to record into and nothing to check against." \
          "Cure — on the node that DOES hold config/cluster.yml (the one you ran init on)," \
          "publish it once; every node then has it, including this one:" \
          "  ./taranac cluster manifest-publish < config/cluster.yml" \
          "If no node holds one at all, this cluster predates the manifest — recreate it" \
          "there to match the cluster you actually have, then publish it."
        ;;
      *)
        local why; why="$(cat "${published}.err" 2>/dev/null)"
        rm -rf "${work}"
        step_fail "this node has no config/cluster.yml, and the cluster could not be asked for its copy" \
          "$(indent_block "${why:-the api container did not answer}")" \
          "Guessing is not an option here: an empty manifest would look exactly like a" \
          "cluster with no nodes, and the next command would build on it." \
          "Cure: bring the api back on this node and retry, or run this command on a node" \
          "that already holds the file:" \
          "  ./taranac ps" \
          "  ./taranac logs --tail 50 api"
        ;;
    esac
    rm -rf "${work}"
    return 0
  fi

  case ${rc} in
    "${MANIFEST_ABSENT_RC}")
      info "this cluster has never published its manifest — publishing this node's copy"
      manifest_snapshot
      publish_or_stop "this command"
      ;;
    0)
      if cmp -s "${MANIFEST}" "${published}"; then
        ok "config/cluster.yml already matches the copy published by the cluster"
      else
        adopt_published_manifest "${published}"
      fi
      ;;
    *)
      local why; why="$(cat "${published}.err" 2>/dev/null)"
      rm -rf "${work}"
      step_fail "the cluster's published copy of config/cluster.yml could not be read" \
        "$(indent_block "${why:-the api container did not answer}")" \
        "This command publishes its change BEFORE it makes it, and the same api would refuse" \
        "that too — so nothing was changed." \
        "Cure: bring the api back on this node, then run the same command again:" \
        "  ./taranac ps" \
        "  ./taranac logs --tail 50 api"
      ;;
  esac
  rm -rf "${work}"
  return 0
}

# Replace this node's config/cluster.yml with the cluster's copy, WHOLE, keeping
# this node's file beside it. Says what differed and where the old file is — the
# one thing an operator who did hand-edit this file needs to know.
adopt_published_manifest() {  # <the published copy>
  local published="$1" vout backup
  vout="$(python3 "${CM}" validate --file "${published}" 2>&1)" || step_fail \
    "the manifest published by this cluster does not parse" \
    "$(indent_block "${vout}")" \
    "Nothing was written here; this node's file is untouched." \
    "Cure: on a node whose config/cluster.yml is right, publish it again:" \
    "  ./taranac cluster manifest-publish < config/cluster.yml"
  printf '\n'
  warn "this node's config/cluster.yml differs from the copy published by the cluster:"
  describe_manifest_difference "${published}" || true
  backup="${MANIFEST}.$(date +%Y%m%d-%H%M%S).bak"
  cp -p "${MANIFEST}" "${backup}" || step_fail "could not back up ${MANIFEST}" \
    "Nothing was replaced. Cure: the bundle directory must be writable by you:" \
    "  sudo chown -R \$(id -u):\$(id -g) ${HERE}/config"
  cp -f "${published}" "${MANIFEST}" || step_fail "could not write ${MANIFEST}" \
    "This node's file is unchanged; a copy is at $(basename "${backup}")." \
    "Cure: the bundle directory must be writable by you:" \
    "  sudo chown -R \$(id -u):\$(id -g) ${HERE}/config"
  ok "took the cluster's copy — every topology change is published before it is made, so it is the newest"
  info "this node's previous file is kept as config/$(basename "${backup}")"
  info "(if an entry that only that file had is one you want, put it in config/cluster.yml"
  info " and publish it:  ./taranac cluster manifest-publish < config/cluster.yml)"
}

# ── Cluster observation (docker) ─────────────────────────────────────────────
# Read-only probes. Each one is a single, canonical docker invocation so the
# failure mode is greppable and the test harness can stub it on PATH.

etcd_running() { docker inspect -f '{{.State.Running}}' taranac-etcd 2>/dev/null | grep -qi true; }

# name<TAB>peerURLs<TAB>clientURLs<TAB>isLearner, one row per etcd member.
# Parsed from `-w json`, NOT the simple table: a member may carry several peer
# URLs, and in the table those extra commas shift every following column — a bug
# that would silently mis-read the ring exactly when it matters.
etcd_members() {
  docker exec taranac-etcd etcdctl member list -w json 2>/dev/null | python3 -c '
import json, sys
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for m in doc.get("members", []):
    print("\t".join([
        m.get("name", ""),
        ",".join(m.get("peerURLs", []) or []),
        ",".join(m.get("clientURLs", []) or []),
        "true" if m.get("isLearner") else "false",
    ]))
'
}

# endpoint<TAB>healthy(true|false) for every member of the ring.
etcd_health() {
  docker exec taranac-etcd etcdctl endpoint health --cluster -w json 2>/dev/null | python3 -c '
import json, sys
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for e in doc if isinstance(doc, list) else []:
    print("%s\t%s" % (e.get("endpoint", ""), "true" if e.get("health") else "false"))
'
}

# A read against the cluster database. Under HA `taranac-db` is the Patroni
# container; the wizard runs on the primary, so this is the leader's own copy.
psql_q() {
  docker exec -i taranac-db psql -U taranac -d taranac -tAqX -F"$(printf '\t')" -c "$1" 2>/dev/null
}

# Is this address a member of the ACTUAL cluster? Two independent sources, because
# they answer for different kinds of member: etcd knows the witness (which has no
# Taranac roster row at all), the roster knows a Taranac node whose etcd entry an
# operator may have removed by hand. Either is enough to say "yes".
#
# Prints yes | no | unknown. **`unknown` is not `no`.** If the cluster exists but
# cannot be interrogated, guessing "no" would let add-node record a duplicate or
# miss a drift — so the caller stops instead.
address_in_cluster() {
  local address="$1"
  # TARANAC_HA is the ONLY discriminator here, and DB_HOSTS deliberately is not:
  # init writes the whole declared node list into .env before the conversion, so
  # between init and add-witness a non-empty DB_HOSTS means "declared", not
  # "exists". Reading declared intent as an existing cluster would make the
  # normal two-phase pause look like an uninterrogable cluster and stop the very
  # command that is supposed to end it. ha-convert sets TARANAC_HA=1 the moment it
  # hands the data to Patroni (before the overlay starts): from then on there is a
  # ring to ask, even when the rest of the conversion failed.
  if [ "$(getenv TARANAC_HA)" != "1" ]; then
    printf 'no\n'; return 0
  fi
  if ! etcd_running; then
    printf 'unknown\n'; return 0
  fi
  local members; members="$(etcd_members)"
  if [ -z "${members}" ]; then
    printf 'unknown\n'; return 0
  fi
  if printf '%s\n' "${members}" | grep -qF -- "//${address}:"; then
    printf 'yes\n'; return 0
  fi
  local roster
  roster="$(psql_q "SELECT address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL")"
  if printf '%s\n' "${roster}" | grep -qxF -- "${address}"; then
    printf 'yes\n'; return 0
  fi
  printf 'no\n'
}

# ── Address / CIDR arithmetic ────────────────────────────────────────────────
# In python because bash cannot do it correctly, and correctness here decides
# whether a joining node's replication connection is accepted by pg_hba.

# True when <address> falls inside <cidr-list>. An EMPTY list means the key is
# unset on that node, and postgres-ha/entrypoint.sh then defaults PG_ALLOW_CIDR to
# 0.0.0.0/0 — so "unset" covers everything, and reporting it as "not covered"
# would be a false alarm.
cidr_covers() {
  local address="$1" cidrs="$2"
  [ -n "${cidrs}" ] || return 0
  python3 - "${address}" "${cidrs}" <<'PY'
import ipaddress, sys
addr_s, cidrs = sys.argv[1], sys.argv[2]
try:
    addr = ipaddress.ip_address(addr_s)
except ValueError:
    # A DNS name — we cannot decide containment without resolving, and resolving
    # HERE would answer for THIS host's resolver, not the member's. Treat as
    # "cannot disprove" and let the report say so.
    sys.exit(0)
for part in (p.strip() for p in cidrs.split(",")):
    if not part:
        continue
    try:
        if addr in ipaddress.ip_network(part, strict=False):
            sys.exit(0)
    except ValueError:
        continue
sys.exit(1)
PY
}

# The narrowest sensible PG_ALLOW_CIDR default covering every declared address:
# the /24 of each (deduplicated). Only a DEFAULT — the operator overrides it with
# --pg-allow-cidr, and a name-based address contributes nothing.
derive_pg_allow_cidr() {
  python3 - "$@" <<'PY'
import ipaddress, sys
nets = []
for value in sys.argv[1:]:
    try:
        addr = ipaddress.ip_address(value)
    except ValueError:
        continue
    net = ipaddress.ip_network(f"{value}/{24 if addr.version == 4 else 64}", strict=False)
    if net not in nets:
        nets.append(net)
print(",".join(str(n) for n in nets))
PY
}

valid_address() {
  # Reuses the manifest helper's own validator by asking it to validate a throwaway
  # file, so there is exactly one definition of "a usable address" in the bundle.
  local tmp; tmp="$(mktemp -d)"
  python3 "${CM}" init --file "${tmp}/probe.yml" --address "$1" >/dev/null 2>&1
  local rc=$?
  rm -rf "${tmp}"
  return ${rc}
}

valid_node_name() {
  # Same trick as valid_address, and for the same reason: the rule for a usable
  # node name lives in cluster-manifest.py (it becomes ETCD_NAME and the Patroni
  # member name, which accept a narrow character set), so it is ASKED rather than
  # restated here.
  local tmp; tmp="$(mktemp -d)"
  python3 "${CM}" init --file "${tmp}/probe.yml" --address 10.0.0.1 --name "$1" >/dev/null 2>&1
  local rc=$?
  rm -rf "${tmp}"
  return ${rc}
}

# ── `<address>=<name>` — one argument, because two would drift ───────────────
# A node's name is chosen at `init` and never again: renaming is deliberately not
# built (the name lives in the manifest, .env, ETCD_NAME, the etcd ring, the
# certificate SANs, the roster row, Patroni, the daemons' markers and every
# diagnostic), so a wrong one costs a rebuild of that machine.
#
# The name is therefore glued to its address in a SINGLE argument. A separate
# `--node-name` would make the association positional, and one omitted name would
# shift every later name silently onto the next machine — a fresh way to
# desynchronise, invented in the middle of curing one. `=` occurs in no IPv4
# address, no hostname and no `host:port`, so the split is never ambiguous;
# anything malformed is refused rather than guessed at.
SPEC_ADDR=""; SPEC_NAME=""
split_addr_name() {  # <spec> <option, for the message>
  local spec="$1" opt="$2"
  SPEC_ADDR="${spec}"; SPEC_NAME=""
  case "${spec}" in
    *=*=*)
      fail "'${spec}' has more than one '=' after ${opt}." \
        "The form is  ${opt} <address>=<name>  — one address, one name." ;;
    *=*)
      SPEC_ADDR="${spec%%=*}"; SPEC_NAME="${spec#*=}"
      [ -n "${SPEC_ADDR}" ] || fail "'${spec}' gives a name but no address after ${opt}." \
        "The form is  ${opt} <address>=<name>  — the address comes first."
      [ -n "${SPEC_NAME}" ] || fail "'${spec}' ends at '=' with no name after ${opt}." \
        "The form is  ${opt} <address>=<name>  — or drop the '=' to have one derived." ;;
    "")
      fail "${opt} was given no value." "The form is  ${opt} <address>[=<name>]." ;;
  esac
}

# ── Prompting ────────────────────────────────────────────────────────────────
ASSUME_YES=""

ask() {  # <varname> <prompt> <default>
  local __var="$1" prompt="$2" default="$3" reply=""
  if [ -n "${ASSUME_YES}" ] || [ ! -t 0 ]; then
    # Non-interactive: take the default, or leave the value EMPTY. It is not this
    # helper's place to refuse — every caller already validates its own value and
    # can say what that particular value is for, which a generic "you did not
    # answer a prompt" never could.
    [ -z "${default}" ] || printf '%s [%s]\n' "${prompt}" "${default}"
    printf -v "${__var}" '%s' "${default}"
    return 0
  fi
  if [ -n "${default}" ]; then
    read -r -p "${prompt} [${default}]: " reply
  else
    read -r -p "${prompt}: " reply
  fi
  printf -v "${__var}" '%s' "${reply:-${default}}"
}

confirm() {  # <question>
  [ -z "${ASSUME_YES}" ] || return 0
  [ -t 0 ] || fail \
    "refusing to proceed without confirmation on a non-interactive terminal." \
    "Re-run with --yes once you have read the plan above."
  local reply=""
  read -r -p "$1 [y/N]: " reply
  case "${reply}" in [yY]|[yY][eE][sS]) return 0 ;; *) fail "aborted — nothing was changed." ;; esac
}

# ── One topology change at a time, cluster-wide ─────────────────────────────
# The update's lock in etcd (cluster-versions.sh), taken for the whole command. Two
# operators adding and removing nodes at once — or a node added in the middle of a
# rolling update — each published the manifest "last writer wins" and changed the
# ring under the other's arithmetic. A command this one runs (the eviction of a
# --reinstall, remove-witness) inherits the lock through the environment.
TOPOLOGY_LOCKED=""
topology_lock() {  # <op>
  [ -z "${TARANAC_TOPOLOGY_LOCK_HELD:-}" ] || return 0
  [ -f "${LIB}/cluster-versions.sh" ] || return 0
  # shellcheck source=cluster-versions.sh
  . "${LIB}/cluster-versions.sh"
  cv_init "${HERE}" "${ENV_FILE}" db
  if ! cv_topology_lock "$1"; then
    fail "another command is changing this cluster right now: ${CV_LOCK_HOLDER}." \
      "Nothing was changed. Two changes at once would each publish their own picture of the" \
      "cluster, and the ring would change under the other's checks." \
      "Run this again once it has finished (if that command died, the lock frees itself" \
      "within ${CV_LOCK_TTL_S}s):" \
      "  ./taranac cluster $1 …"
  fi
  [ -z "${CV_TOPOLOGY_NOTE}" ] || warn "${CV_TOPOLOGY_NOTE}"
  TOPOLOGY_LOCKED=1
  export TARANAC_TOPOLOGY_LOCK_HELD=1
}
# A CA rotation that stopped part way (cluster-versions.sh: cv_rotation_pending) — the
# members may still disagree about the cluster's CA, and the broker hands a joining node
# exactly one of them (config/etcd-ca/ca.*): it could not verify the members on the
# other. So a node is added only once every member is on one CA again. Removals are not
# held back by it: a dead member that a rotation needs out of the way must be removable.
rotation_guard() {  # <op>
  [ -f "${LIB}/cluster-versions.sh" ] || return 0
  if ! type cv_rotation_pending >/dev/null 2>&1; then
    # shellcheck source=cluster-versions.sh
    . "${LIB}/cluster-versions.sh"
    cv_init "${HERE}" "${ENV_FILE}" db
  fi
  local rc=0
  cv_rotation_pending || rc=$?
  [ "${rc}" = 0 ] || return 0   # none, or etcd did not answer (the command's own checks of the ring say so)
  fail "an etcd CA rotation started by ${CV_ROTATION_BY} at ${CV_ROTATION_AT} has not finished." \
    "Until it has, the members may not agree on one CA: a node joined now would be handed" \
    "one of the two and could not verify the members on the other. Nothing was changed." \
    "Finish it first — on a database node (it either completes the rotation or puts every" \
    "member back on the old CA, and says which):" \
    "  ./taranac cluster rotate-ca" \
    "then run this again:" \
    "  ./taranac cluster $1 …"
}

topology_unlock() {
  [ -n "${TOPOLOGY_LOCKED}" ] || return 0
  TOPOLOGY_LOCKED=""
  cv_lock_release >/dev/null 2>&1 || true
}

# Every member holds the cluster's etcd CA key (config/etcd-ca/ca.key) — that is what
# lets any of them admit a node. A machine that leaves takes its copy along, and only a
# new CA makes that copy worthless.
ca_key_left_hint() {  # <line>… — what the departed machine holds, and when that matters
  [ -s "${CA_DIR}/ca.key" ] || return 0   # a plaintext ring has no CA to replace
  local line; for line in "$@"; do printf '  %s\n' "${line}"; done
  printf '%s\n' "      ./taranac cluster rotate-ca" ""
}

# ── Shared guards ────────────────────────────────────────────────────────────
require_bundle() {
  [ -f "${ENV_FILE}" ] || fail \
    "no .env in ${HERE} — the wizard runs from the bundle directory of an installed node." \
    "cd into it (usually /opt/taranac) and re-run, or install first:  ./install.sh"
  [ -f "${CM}" ] || fail \
    "cluster-manifest.py is missing from the bundle." \
    "Refresh the bundle once and retry:  ${REPAIR_CMD}"
  need_cmd python3
  need_cmd docker
}

# The images this step runs must hold their files, not only their digest: a damaged
# etcd image passed every check and died as `exec format error` (ha-probe.sh,
# ha_images_intact). A damaged copy is pulled again here; what cannot be cured stops
# the step before anything changes.
require_intact_images() {  # <the command, for the re-run line>
  local rc=0; local -a imgs=()
  type ha_images_intact >/dev/null 2>&1 || . "${LIB}/ha-probe.sh"
  mapfile -t imgs < <(ha_images_here "${ENV_FILE}")
  ha_images_intact "${imgs[@]+"${imgs[@]}"}" || rc=$?
  [ "${rc}" -ne 1 ] || fail "an image this step runs is damaged on this host (above: which file, and the cure)." \
    "Nothing was changed. Once the image is cured, run the same command again, with the options you gave it:" "  $1"
}

require_seed() {
  # The broker signs a joining node's CSR with the cluster's etcd CA, so a node
  # without it cannot admit anyone. Every node RECEIVES the CA when it joins, so
  # this normally passes anywhere — it fails on the two cases that matter: a node
  # that joined before the CA was distributed, and a seed where init never finished.
  [ -s "${CA_DIR}/ca.key" ] || fail \
    "this node holds no etcd CA (${CA_DIR}/ca.key is missing), so it cannot sign a joining node's certificate." \
    "Every node receives the CA when it joins, so one without it either joined before" \
    "that was the case, or is a seed where init did not finish." \
    "Cure — run this on a node that HAS it (check with: ls config/etcd-ca/ca.key), or" \
    "if this IS the seed and init never completed:" \
    "  ./taranac cluster init"
}


# Who leads RIGHT NOW, from Patroni — the authority. Not the roster (that records
# what we intend) and not the printed status table (that is written for a person and
# may be re-worded, which would silently disable any guard that greps it). GET
# /cluster is JSON and, by Patroni's own design, needs no credentials — only its
# unsafe methods do. One definition, used by every caller here.
patroni_leader_name() {
  curl -fsS --max-time 10 http://127.0.0.1:8008/cluster 2>/dev/null \
    | python3 -c 'import json,sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(0)
for m in d.get("members", []):
    if m.get("role") in ("leader","standby_leader"):
        print(m.get("name","")); break' 2>/dev/null || true
}

# What the CLUSTER says a member is doing, from Patroni. `pg_stat_replication` is
# the PRIMARY's view of its own wire and is EMPTY on every replica — so reading it
# locally only answers when the command happens to run on the leader. Leadership
# moves (a failover is the feature), and after one it made a successful join report
# "not streaming from this primary" while the node was demonstrably streaming.
# Patroni's /cluster is DCS-derived and answers the same from any member.
patroni_member_state() {  # <member-name> -> running|streaming|creating replica|…|""
  curl -fsS --max-time 10 http://127.0.0.1:8008/cluster 2>/dev/null \
    | MEMBER="$1" python3 -c 'import json,os,sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(0)
want = os.environ["MEMBER"]
for m in d.get("members", []):
    if m.get("name") == want:
        print(m.get("state","")); break' 2>/dev/null || true
}

# A member counts as replicating when Patroni reports it running as a replica and
# it is not still cloning. Patroni normalises "streaming" into state=running +
# role=replica, so both are read.
patroni_member_replicating() {  # <member-name>
  local view
  view="$(curl -fsS --max-time 10 http://127.0.0.1:8008/cluster 2>/dev/null \
    | MEMBER="$1" python3 -c 'import json,os,sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(1)
want = os.environ["MEMBER"]
for m in d.get("members", []):
    if m.get("name") == want:
        role, state = m.get("role",""), m.get("state","")
        ok = role in ("replica","sync_standby") and state in ("running","streaming")
        print("yes" if ok else "no")
        raise SystemExit(0)
raise SystemExit(1)' 2>/dev/null)" || return 1
  [ "$view" = yes ]
}

# A database node that streams but has no roster row: ha-join.sh got it into the ring
# and Patroni cloned it, and the run stopped before its api registered it. What is
# left is ha-probe.sh's one finish text (ha_finish_join: `up -d` there, whose api
# registers it with the still-pending token, then `update --version V`) — or taking it
# out again. Said only of a node Patroni reports replicating: `up -d` is never said to
# a node that is still cloning.
finish_join_lines() {  # <node-name> <address>
  type ha_finish_join >/dev/null 2>&1 || . "${LIB}/ha-probe.sh"
  ha_finish_join "$1" "$2" "$(getenv TARANAC_VERSION)" "$2" "here"
  printf '%s\n' \
    "Or take it out again — on $2 first, then here, then turn $2 standalone:" \
    "  ./taranac down" \
    "  ./taranac cluster remove-node --address $2" \
    "  on $2:  ./taranac cluster detach --confirm FORK-MY-DATA"
}

require_converted() {
  [ "$(getenv TARANAC_HA)" = "1" ] || fail \
    "this node is not converted to HA yet, so there is no cluster to add to." \
    "Run the wizard in order — the order is enforced by the mechanism, not by us:" \
    "  1) ./taranac cluster init" \
    "  2) ./taranac cluster add-witness --address <witness>" \
    "  3) ./taranac cluster add-node    --address <node>"
}

# Read the backend's own freshness constant so this script cannot drift into a
# second definition of "recent". Falls back to the literal above, and says so.
load_stale_window() {
  local value
  value="$(docker compose --env-file "${ENV_FILE}" -f docker-compose.yml exec -T api \
      python -c 'from app.modules.infra.cluster.service_health import STALE_AFTER_SECONDS; print(STALE_AFTER_SECONDS)' \
      2>/dev/null | tr -dc '0-9')"
  if [ -n "${value}" ] && [ "${value}" -gt 0 ] 2>/dev/null; then
    STALE_AFTER_SECONDS="${value}"
    return 0
  fi
  return 1
}


# Where an address stands, as three facts — "declared=yes|no|unknown
# ring=yes|no|unknown roster=yes|no|unknown". Asked before and after an eviction, so
# what a failed one changed is reported from the cluster, never assumed.
# "declared" is the CLUSTER's copy of config/cluster.yml — the one every node takes
# whole, and the one cluster-remove.sh publishes and puts back. This node's file can
# say otherwise: an undo whose publish failed restores the local file and leaves the
# cluster's copy without the node, and reading the local one then reported "left as
# it was" right under cluster-remove saying the opposite. Nothing published (rc 5):
# this node's file is what the eviction publishes, so it is the copy that counts.
member_standing() {  # <address>
  local d=no r=unknown o=unknown ring rows pub frc=0
  pub="$(mktemp)"
  fetch_published_manifest "${pub}" || frc=$?
  case "${frc}" in
    0) python3 "${CM}" get --address "$1" --file "${pub}" >/dev/null 2>&1 && d=yes ;;
    "${MANIFEST_ABSENT_RC}") cm get --address "$1" >/dev/null 2>&1 && d=yes ;;
    *) d=unknown ;;
  esac
  rm -f "${pub}" "${pub}.err"
  if ring="$(etcd_members 2>/dev/null)"; then
    r=no; printf '%s\n' "${ring}" | grep -qF -- "//$1:2380" && r=yes
  fi
  if rows="$(psql_q "SELECT name FROM cluster_nodes WHERE status = 'active' AND address = '$1'")"; then
    o=no; [ -n "${rows}" ] && o=yes
  fi
  printf 'declared=%s ring=%s roster=%s\n' "${d}" "${r}" "${o}"
}
standing_of() { printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p"; }

# ── Already a member: reinstall, refuse, or stop ─────────────────────────────
# Called only when the manifest AND the cluster both already know this address.
# Returns 0 to continue the add (after evicting), non-zero never — it either
# continues or ends the command through step_fail.
# The eviction is cluster-remove's job — one implementation, one set of guards — but
# its REASON is the operator's to read. It used to run with all output discarded, so
# a refusal arrived as "could not evict" and nothing else, and the cure it offered
# was to run the same eviction by hand just to see why. On the witness branch the
# result was not even checked: a failed eviction was reported as done.
#
# "Left as it was" is a claim about the cluster, so the cluster is asked before it is
# made: the eviction publishes the manifest without the node BEFORE it touches the
# ring, and one that stopped in between once left exactly that behind under this
# very sentence (cluster-remove.sh now puts it back; a failure to do so is said here).
evict_for_reinstall() {  # <node-name> <address>
  local out rc before after
  before="$(member_standing "$2")"
  out="$(bash "${LIB}/cluster-remove.sh" --node "$1" --yes 2>&1)"; rc=$?
  if [ ${rc} -ne 0 ]; then
    local -a why=() lost=()
    mapfile -t why < <(printf '%s\n' "${out}" | sed '/^[[:space:]]*$/d' | tail -n 16 | sed 's/^/    /')
    after="$(member_standing "$2")"
    # Only what held before and does not now: a fact the eviction changed.
    local what b a
    for what in declared ring roster; do
      b="$(standing_of "${before}" "${what}")"; a="$(standing_of "${after}" "${what}")"
      [ "${b}" = yes ] || continue
      case "${what}:${a}" in
        declared:no) lost+=("    · config/cluster.yml (and the cluster's copy of it) no longer declares it") ;;
        ring:no)     lost+=("    · it is no longer a member of the etcd ring") ;;
        roster:no)   lost+=("    · it has no active roster row any more") ;;
        declared:unknown) lost+=("    · whether the cluster's copy of config/cluster.yml still declares it cannot be read here now") ;;
        ring:unknown)   lost+=("    · whether it is still in the etcd ring cannot be read here now") ;;
        roster:unknown) lost+=("    · whether it still has its roster row cannot be read here now") ;;
      esac
    done
    if [ ${#lost[@]} -eq 0 ]; then
      step_fail "could not evict $1" \
        "The cluster was left as it was; nothing has been added. The eviction said:" \
        "${why[@]}" \
        "Cure: fix what it names, then run the same command again:" \
        "  ./taranac cluster add-node --address $2 --reinstall"
    fi
    local -a retry=()
    if [ "$(standing_of "${after}" declared)" = no ] \
       && { [ "$(standing_of "${after}" ring)" = yes ] || [ "$(standing_of "${after}" roster)" = yes ]; }; then
      # Still a member, no longer declared: the next add-node would refuse it as drift.
      if cm get --address "$2" >/dev/null 2>&1; then
        # This node's file declares it (cluster-remove put it back, but could not
        # publish it): publishing it is the whole cure.
        retry=("Cure: publish this node's config/cluster.yml (it declares it), then run the same command again:"
              "  ./taranac cluster manifest-publish < config/cluster.yml"
              "  ./taranac cluster add-node --address $2 --reinstall")
      else
        retry=("Cure: declare it again and publish, then run the same command again:"
              "  ./lib/cluster-manifest.py add-node --name $1 --address $2"
              "  ./taranac cluster manifest-publish < config/cluster.yml"
              "  ./taranac cluster add-node --address $2 --reinstall")
      fi
    else
      retry=("Cure: fix what it names, then run the same command again:"
            "  ./taranac cluster add-node --address $2 --reinstall")
    fi
    step_fail "could not evict $1 — it stopped part-way" \
      "Nothing has been added, but the eviction had already changed this:" \
      "${lost[@]}" \
      "It said:" \
      "${why[@]}" \
      "${retry[@]}"
  fi
  ok "$1 evicted — continuing as a fresh add"
}

handle_already_member() {  # <address> <node-name> [role]
  local address="$1" node_name="$2" want_role="${3:-replica}" leader state

  # A reinstall keeps the member's name. --name naming someone else used to be
  # dropped without a word, so the node came back under the old name the operator
  # had just asked to replace. Renaming is not something a reinstall can do on the
  # side: the name is in that node's .env, its Patroni member and its etcd member.
  # What CAN be done is a fresh add under the new name — so say exactly that.
  # Only on --reinstall: without it, the refusals below — "a healthy replica, there
  # is nothing to add" — are the right answer, and a cure suggesting --reinstall
  # here would hand an operator who mistyped a name a destructive re-clone.
  if [ "${REINSTALL:-0}" -eq 1 ] && [ -n "${REQUESTED_NAME:-}" ] && [ -n "${node_name}" ] \
     && [ "${REQUESTED_NAME}" != "${node_name}" ]; then
    local verb=add-node; [ "${want_role}" = witness ] && verb=add-witness
    step_fail "${address} is already a member, as '${node_name}' — not '${REQUESTED_NAME}'" \
      "--reinstall rebuilds a member under the name it already has; it cannot rename it." \
      "To bring the machine back under a NEW name, remove it, then add it as new:" \
      "  ./taranac cluster remove-node --node ${node_name}" \
      "  ./taranac cluster ${verb} --address ${address} --name ${REQUESTED_NAME}" \
      "To keep the name, drop --name:" \
      "  ./taranac cluster ${verb} --address ${address} --reinstall"
  fi

  # 🔑 A WITNESS is not a database node and never appears in Patroni at all. Asking
  # "is it replicating?" about one always answers no, so the reinstall path used to
  # declare a perfectly healthy arbiter dead and offer to evict it — and the eviction
  # then re-recorded it as a REPLICA, because the re-add did not carry its role. Seen
  # on the stand: one keystroke turned the cluster's witness into a phantom replica
  # and left the ring with a single voter. For a witness the only meaningful question
  # is the one the ring can answer.
  if [ "${want_role}" = witness ]; then
    if etcd_running && etcd_members | grep -qF -- "//${address}:2380"; then
      note "${node_name} (${address}) is already a member of the etcd ring"
      # A VOTING witness, and no --reinstall: a re-run after an interruption (the
      # conversion, or the run itself, stopped after the witness had joined). Nothing
      # is evicted; the rest of the command verifies the leader and the ring and
      # fills in what the interrupted run left out.
      if [ "${REINSTALL:-0}" -ne 1 ] && etcd_members | awk -F'\t' -v p="//${address}:2380" 'index($2, p) && $3 != "" && $4 == "false" { f = 1 } END { exit !f }'; then
        WITNESS_ALREADY=1
        NODE_NAME="${node_name}"; NODE_ROLE="witness"
        return 0
      fi
      if [ "${REINSTALL:-0}" -ne 1 ]; then
        step_fail "${node_name} (${address}) is already this cluster's witness" \
          "It is in the ring; there is nothing to add." \
          "Cure — if it is broken and you want it rebuilt from scratch:" \
          "  ./taranac cluster add-witness --address ${address} --reinstall" \
          "Otherwise nothing needs doing:" \
          "  ./taranac cluster status"
      fi
    else
      note "${node_name} (${address}) is declared but is NOT in the etcd ring — re-adding it"
    fi
    step "evicting ${node_name} so it can be added again"
    # remove-witness, not the node eviction: a witness has no roster row and no
    # Patroni member, and the ring's own rule is what decides it is the witness.
    # --for-reinstall: it comes straight back, so "the cluster still needs it" is not
    # a reason to refuse, and no departure is recorded for the leader to watch.
    local wout wrc
    wout="$(bash "${LIB}/cluster-wizard.sh" remove-witness --address "${address}" --yes --for-reinstall 2>&1)"; wrc=$?
    if [ ${wrc} -ne 0 ]; then
      local -a wwhy=()
      mapfile -t wwhy < <(printf '%s\n' "${wout}" | sed $'s/\033\\[[0-9;]*m//g' | sed '/^[[:space:]]*$/d' | tail -n 12 | sed 's/^/    /')
      step_fail "could not take ${node_name} out of the ring" \
        "The cluster was left as it was; nothing has been added. It said:" \
        "${wwhy[@]}" \
        "Cure: fix what it names, then retry the add."
    fi
    ok "${node_name} is out of the ring — continuing as a fresh add"
    EVICTED_NAME="${node_name}"; EVICTED_ADDR="${address}"; EVICTED_VERB=add-witness
    # 🔑 Re-record with the ROLE it had. Without --role this lands as a replica and
    # the cluster silently loses its arbiter.
    cm add-witness --address "${address}" --name "${node_name}" >/dev/null 2>&1 || true
    NODE_NAME="${node_name}"; NODE_ROLE="witness"
    return 0
  fi
  node_name="${node_name:-$(psql_q "SELECT name FROM cluster_nodes WHERE address = '${address}' AND status='active'" | head -1)}"
  [ -n "${node_name}" ] || node_name="that node"

  # The leader is read from Patroni, the authority on who leads — not from a roster
  # row, which is what we INTEND rather than what is true right now.
  leader="$(patroni_leader_name)"

  if [ -n "${leader}" ] && [ "${leader}" = "${node_name}" ]; then
    step_fail "${node_name} (${address}) is the cluster's CURRENT LEADER" \
      "Reinstalling it would take the cluster's write path away mid-flight, and the" \
      "database it would be re-cloned from is the one it is currently serving." \
      "Cure: hand leadership to another node first, then reinstall this one:" \
      "  ./taranac cluster switchover --to <another node>" \
      "  ./taranac cluster add-node --address ${address} --reinstall"
  fi

  # 🔑 Asked of PATRONI, not of the local pg_stat_replication — and here the stakes
  # are higher than a wrong message. That table is empty on every replica, so after a
  # failover this command, run on a node that is no longer the leader, would find
  # EVERY healthy peer "not streaming" and offer to evict it. An operator trusting the
  # question would tear down a working node. Patroni answers the same from any member.
  state="$(patroni_member_state "${node_name}")"
  if patroni_member_replicating "${node_name}" && [ "${REINSTALL:-0}" -ne 1 ] \
     && [ -z "$(psql_q "SELECT name FROM cluster_nodes WHERE status = 'active' AND address = '${address}'")" ]; then
    # Streaming, but no roster row: not "nothing to add" — its join stopped before
    # its api registered it, and the cluster does not count it as a node yet.
    local -a fin=(); mapfile -t fin < <(finish_join_lines "${node_name}" "${address}")
    step_fail "${node_name} (${address}) streams from this cluster but has no roster row — its join did not finish" \
      "${fin[@]}"
  fi
  if patroni_member_replicating "${node_name}"; then
    # A healthy replica. Re-adding is almost never what was meant, so it is refused
    # by DEFAULT — but it is a legitimate thing to want (a node being rebuilt on new
    # hardware while it still runs), so the exact command is printed rather than the
    # operator being told to go away.
    if [ "${REINSTALL:-0}" -ne 1 ]; then
      step_fail "${node_name} (${address}) is already a member AND is streaming right now" \
        "It is a healthy replica of this cluster — there is nothing to add." \
        "" \
        "Reinstalling it is possible but destructive on that node: it is evicted from" \
        "the cluster, its local database is discarded, and Patroni clones it again from" \
        "the primary. The cluster runs with one less replica until it finishes." \
        "Cure — if that is genuinely what you want:" \
        "  ./taranac cluster add-node --address ${address} --reinstall" \
        "Otherwise nothing needs doing:" \
        "  ./taranac cluster status"
    fi
    info "${node_name} is streaming, and --reinstall was given — evicting it first"
  else
    # Not streaming: dead, rebuilt, or half-joined. THIS is the reinstall case the
    # command exists for, so ask rather than refuse.
    info "${node_name} (${address}) is already a member but is NOT streaming${state:+ (state: ${state})}"
    info "that is what a node looks like after it died, was rebuilt, or half-joined"
    if [ "${REINSTALL:-0}" -ne 1 ]; then
      confirm "Remove ${node_name} from the cluster and add it again from scratch?" || step_fail \
        "left the cluster as it is" \
        "Nothing was changed." \
        "Cure: inspect it before deciding, then re-run with --reinstall to skip this question:" \
        "  ./taranac cluster status" \
        "  ./taranac cluster connectivity"
    fi
  fi

  # The eviction itself is cluster-remove's job — one implementation, one set of
  # guards (quorum, leadership), used by both commands.
  step "evicting ${node_name} so it can be added again"
  [ -f "${LIB}/cluster-remove.sh" ] || step_fail "cluster-remove.sh is missing from the bundle" \
    "Cure: refresh the bundle once, then retry:  ${REPAIR_CMD}"
  evict_for_reinstall "${node_name}" "${address}"
  EVICTED_NAME="${node_name}"; EVICTED_ADDR="${address}"; EVICTED_VERB=add-node

  # Re-record it: the eviction removed it from the manifest too.
  # Re-record with the role it had, never the default — see the witness branch above
  # for what losing it costs.
  cm add-node --address "${address}" --name "${node_name}" --role "${want_role}" >/dev/null 2>&1 || true
  NODE_NAME="${node_name}"; NODE_ROLE="${want_role}"
  return 0
}


# ── Clear out adds that were started and never finished ──────────────────────
# A manifest entry marked `pending` is an add that began and was never confirmed:
# the operator hit Ctrl-C, the joining machine failed, the network dropped. Its
# address is ALSO in this node's ETCD_INITIAL_CLUSTER / ETCD_HOSTS / DB_HOSTS,
# because step 5 declares it there so the broker can serve the joiner a list that
# includes itself. Left behind, that entry is handed to the NEXT joining node as a
# real member: its etcd tries to form a ring with a machine that does not exist and
# never becomes healthy — the join then fails with `container taranac-etcd is
# unhealthy`, which names nothing that would lead anyone here. Observed exactly so.
#
# 🔑 The `pending` mark is what makes this safe. By state alone, a half-finished add
# is INDISTINGUISHABLE from a node the operator declared at init and has not added
# yet: both are in the manifest, both are in .env, neither is in the ring or the
# roster. Cleaning by state would silently delete the declarations that
# `init --node ...` exists to make. Only an entry whose add was actually STARTED is
# touched here.
prune_unfinished_adds() {  # <address-being-added-now>
  local keep="$1" line name addr pruned=0
  local list; list="$(cm pending 2>/dev/null || true)"
  [ -n "${list}" ] || return 0
  while IFS="$(printf '\t')" read -r name addr _role; do
    [ -n "${addr}" ] || continue
    [ "${addr}" = "${keep}" ] && continue          # the one we are adding right now
    # Never touch something that actually made it: a live ring member or a roster row
    # means the add DID finish and the mark is merely stale — clear the mark, keep it.
    # </dev/null on every command in this loop: without it they inherit the loop's
    # stdin and consume the heredoc feeding `read`, so the second iteration sees EOF
    # and only the FIRST entry is ever cleaned. Observed exactly that way — one of
    # three leftovers removed, silently.
    if [ "$(address_in_cluster "${addr}" </dev/null)" = yes ]; then
      cm mark-joined --address "${addr}" >/dev/null 2>&1 </dev/null || true
      continue
    fi
    warn "removing '${name}' (${addr}) — an earlier add was started and never finished"
    cm remove-node --address "${addr}" >/dev/null 2>&1 </dev/null || true
    setenv ETCD_INITIAL_CLUSTER "$(csv_drop "$(getenv ETCD_INITIAL_CLUSTER)" "=https://${addr}:2380")"
    setenv ETCD_HOSTS           "$(csv_drop "$(getenv ETCD_HOSTS)"           "^${addr}:2379$")"
    setenv DB_HOSTS             "$(csv_drop "$(getenv DB_HOSTS)"             "^${addr}:5432$")"
    pruned=$((pruned + 1))
  done <<EOF
${list}
EOF
  [ "${pruned}" -gt 0 ] && info "removed ${pruned} unfinished entr$([ "${pruned}" -eq 1 ] && echo y || echo ies) from the manifest and this node's .env"
  return 0
}

# ── …and entries that are in .env but in NOTHING else ────────────────────────
# The sweep above works from the manifest's `pending` marks, so it cannot see an
# address that is in this node's topology lists and in NO manifest entry at all —
# left by a manifest-only removal, or by someone editing .env. Such an address is
# still served to the next joining node as a member of the ring, with the same
# result: its etcd waits for a machine that does not exist.
#
# The manifest is the declared source of truth and the live ring is the realised
# one, so an address in neither is a leftover by definition. An address in the ring
# but NOT in the manifest is a different thing entirely — real drift — and is left
# alone here; record_in_manifest stops on it (case DRIFT) with a proper explanation.
prune_orphan_declarations() {  # <address-being-added-now>
  local keep="$1" addr dropped=0 declared
  declared="$(cm list 2>/dev/null | cut -f2 || true)"
  for addr in $(getenv ETCD_INITIAL_CLUSTER | tr ',' '\n' | sed -n 's|.*=https\?://\([^:]*\):2380.*|\1|p'); do
    [ -n "${addr}" ] || continue
    [ "${addr}" = "${keep}" ] && continue
    printf '%s\n' "${declared}" | grep -qxF "${addr}" && continue
    [ "$(address_in_cluster "${addr}" </dev/null)" = yes ] && continue
    warn "removing ${addr} from this node's .env — it is in neither the manifest nor the ring"
    setenv ETCD_INITIAL_CLUSTER "$(csv_drop "$(getenv ETCD_INITIAL_CLUSTER)" "=https?://${addr}:2380$")"
    setenv ETCD_HOSTS           "$(csv_drop "$(getenv ETCD_HOSTS)"           "^${addr}:2379$")"
    setenv DB_HOSTS             "$(csv_drop "$(getenv DB_HOSTS)"             "^${addr}:5432$")"
    dropped=$((dropped + 1))
  done
  [ "${dropped}" -gt 0 ] && info "removed ${dropped} orphaned declaration(s)"
  return 0
}

# Drop every comma-separated element matching a regex. Rebuilding the list this way
# (rather than sed-ing the whole string) cannot corrupt a neighbouring entry whose
# text happens to contain the one being removed.
csv_drop() {  # <csv> <regex>
  printf '%s' "$1" | tr ',' '\n' | grep -vE "$2" | paste -sd, - || true
}

# ── The manifest's four cases ────────────────────────────────────────────────
# The caller owns the "is it in the cluster?" half (only it can look at etcd and
# the roster); cluster-manifest.py owns the manifest half and returns the verdict.
# Exit 0 + RECORDED/RESUME → proceed · 3 ALREADY_ADDED → error · 4 DRIFT → stop.
record_in_manifest() {  # <add-node|add-witness> <address> [--name X] ; sets NODE_NAME/NODE_ROLE
  local verb="$1" address="$2"; shift 2
  local in_cluster flag="" out rc

  # FIRST: make sure there is a manifest here at all, and that it is not a
  # different document from the one the rest of the cluster holds. Recording into
  # a file that only this node has — or that disagrees with everyone else's — is
  # how the source of truth stopped describing reality in the first place.
  ensure_manifest

  in_cluster="$(address_in_cluster "${address}")"
  case "${in_cluster}" in
    yes) flag="--in-cluster" ;;
    no)  flag="" ;;
    unknown)
      step_fail "cannot tell whether ${address} is already a member of this cluster" \
        "etcd is unreachable on this node, so the wizard cannot answer the one question" \
        "the manifest needs — and guessing would either record a duplicate node or hide a" \
        "drifted manifest." \
        "Cure: bring the local etcd back, confirm the ring, then retry:" \
        "  ./taranac up -d etcd" \
        "  ./taranac cluster status"
      ;;
  esac

  manifest_snapshot
  out="$(cm "${verb}" --address "${address}" ${flag} "$@" 2>&1)"; rc=$?
  # stdout carries eval-able CM_* lines; stderr carries the human sentence. We
  # printed them together, so pick the machine lines back out before eval.
  local machine; machine="$(printf '%s\n' "${out}" | grep '^CM_')"
  # shellcheck disable=SC1090
  [ -n "${machine}" ] && eval "${machine}"

  case ${rc} in
    0)
      NODE_NAME="${CM_NAME:-}"; NODE_ROLE="${CM_ROLE:-}"
      case "${CM_CASE:-}" in
        RECORDED) ok "recorded '${NODE_NAME}' (${address}) as ${NODE_ROLE} in config/cluster.yml" ;;
        RESUME)   ok "'${NODE_NAME}' (${address}) was already declared and is not in the cluster — continuing the add" ;;
        *)        ok "manifest updated for ${address}" ;;
      esac
      ;;
    3)
      # ── Already a member: REINSTALL, refuse, or stop — decided by what the node
      #    is actually DOING, never by the roster row alone.
      #
      # "Already in the cluster" covers two situations that must not share an answer:
      # a healthy replica that is streaming right now, and a member that is dead,
      # rebuilt or being reinstalled. Offering a blanket "remove and re-add?" would
      # invite an operator to evict a working node — the cluster loses its redundancy
      # and re-clones a database for no reason. So the wizard looks first.
      # 🔑 The address is already a member IN A ROLE, and the role decides. add-node
      # given the witness's address (a typo) used to go down the replica branch, find
      # it "not streaming" — a witness never streams — and offer to evict and re-add
      # it: on a cluster of three database nodes that turned the arbiter into a phantom
      # replica. A role is never changed on the side of an add.
      if [ "${verb}" = add-node ] && [ "${CM_ROLE:-}" = witness ]; then
        step_fail "${address} is this cluster's WITNESS ('${CM_NAME:-witness}'), not a database node" \
          "add-node adds a database node; nothing was changed. Check the address you meant:" \
          "  ./taranac cluster status" \
          "If the witness is broken and should be rebuilt:" \
          "  ./taranac cluster add-witness --address ${address} --reinstall"
      fi
      if [ "${verb}" = add-witness ] && [ -n "${CM_ROLE:-}" ] && [ "${CM_ROLE}" != witness ]; then
        step_fail "${address} is a DATABASE node of this cluster ('${CM_NAME:-}', ${CM_ROLE}), not the witness" \
          "add-witness adds the etcd arbiter; nothing was changed. Check the address you meant:" \
          "  ./taranac cluster status"
      fi
      handle_already_member "${address}" "${CM_NAME:-}" "$([ "${verb}" = add-witness ] && echo witness || echo replica)" || return 1
      ;;
    4)
      # Adopted under the name the cluster already knows it by (the roster's, else the
      # ring's) — a derived one would declare a node that does not exist — and
      # PUBLISHED: cluster-manifest.py edits only this node's file, and the next
      # command here takes the cluster's copy whole, so an adoption left unpublished
      # was undone by the very re-run it was meant to unblock (the same refusal again).
      local known
      known="$(psql_q "SELECT name FROM cluster_nodes WHERE status = 'active' AND address = '${address}'" | head -1)"
      [ -n "${known}" ] || known="$(etcd_members 2>/dev/null | awk -F'\t' -v p="//${address}:2380" '!f && index($2, p) && $1 != "" { print $1; f = 1 }' || true)"
      step_fail "the manifest has drifted — ${address} is in the cluster but not in config/cluster.yml" \
        "config/cluster.yml is the primary's declared source of truth. A member it does not" \
        "name is a hand-rolled join or an edited file, and growing the cluster now would" \
        "build on a description that has already stopped matching reality." \
        "Cure — pick one, then re-run this command:" \
        "  · adopt it into the manifest (if the node is legitimate), and publish that:" \
        "      ./lib/cluster-manifest.py add-node ${known:+--name ${known} }--address ${address}" \
        "      ./taranac cluster manifest-publish < config/cluster.yml" \
        "  · or take it out of the cluster (if it is not):" \
        "      ./taranac cluster remove-node --address ${address}" \
        "" \
        "$(printf '%s\n' "${out}" | grep -v '^CM_')"
      ;;
    *)
      step_fail "the manifest refused the entry for ${address}" \
        "$(printf '%s\n' "${out}" | grep -v '^CM_')"
      ;;
  esac

  # Reaching here means the manifest was accepted (cases 4 and * both exit), so
  # this node's file has just become the newest description of the cluster —
  # publish it BEFORE the join, and stop if that fails. Cases 0 and 3 both land
  # here: 3 goes through handle_already_member, which evicts and RE-RECORDS, so its
  # write needs publishing just as much as a plain add does.
  #
  # Not before the conversion: there is no other node to read the cluster's copy, and
  # the api that writes it may be down (ensure_manifest). The file is kept here and
  # published at the end of add-witness, when the converted node's api is up.
  if [ "$(getenv TARANAC_HA)" != "1" ]; then
    manifest_commit
    MANIFEST_PUBLISH_DEFERRED=1
    info "kept in this node's config/cluster.yml — published once the conversion is done"
    return 0
  fi
  publish_or_stop "the join"
}
MANIFEST_PUBLISH_DEFERRED=""

# =============================================================================
# PREFLIGHT — consult EVERY existing member before the cluster grows
# =============================================================================
# Its inputs come from the REPLICATED DATABASE, never from peer requests. Every
# node already publishes its own topology into the heartbeat
# (service_health.py::_record_config_report → node_config_reports), the write
# routes to the primary and replicates. The mechanism's own docstring gives the
# reason and it is the whole point: "no peer request that could hang exactly when
# a node is in trouble" — which is precisely the moment a preflight must produce
# an answer.
#
# It asserts:
#   1. every member has reported within the freshness window — a SILENT member
#      STOPS the add; it is never assumed healthy;
#   2. every member's topology matches this node's, except where `skip:` covers it;
#   3. the new node's address falls inside every member's PG_ALLOW_CIDR;
#   4. etcd has quorum and the ring stays at >= 3 voting members.
#
# On divergence it STOPS AND SHOWS — it never fixes anything. Rewriting a live
# member's configuration at the moment of a join is a surprise write at the worst
# possible time. A `skip:` entry marks a divergence *expected*: the line is still
# printed, with the recorded reason, because a silent skip is an invisible landmine.
PREFLIGHT_WAIT_S="${TARANAC_PREFLIGHT_WAIT_S:-180}"
PREFLIGHT_POLL_S="${TARANAC_PREFLIGHT_POLL_S:-10}"
preflight() {  # <new-address>
  local new_address="$1"
  local reference; reference="$(getenv TARANAC_NODE_NAME)"
  local work; work="$(mktemp -d)"

  if load_stale_window; then
    info "freshness window: ${STALE_AFTER_SECONDS}s (read from the api — the backend's own STALE_AFTER_SECONDS)"
  else
    info "freshness window: ${STALE_AFTER_SECONDS}s (the api could not be asked; using the same built-in value)"
  fi

  # Every active node's last published topology, with its age computed IN SQL
  # against the same session's now() — the primary's clock on both sides, so the
  # age is immune to cross-node skew. Exactly the comparison
  # ServiceHealthService.list_cluster_topology makes.
  read_reports() {
    psql_q "SELECT n.name,
                   coalesce(round(extract(epoch from now() - r.updated_at))::text, ''),
                   coalesce(r.fingerprint, ''),
                   coalesce(r.config_values::text, '')
            FROM cluster_nodes n
            LEFT JOIN node_config_reports r ON r.node_id = n.id
            WHERE n.status = 'active' AND n.name <> '${PREFLIGHT_EXCLUDE:-}'
            ORDER BY n.name" > "${work}/reports.tsv"
  }
  read_reports
  # A member that is only RESTARTING is waited for, not judged silent. The case is
  # the documented order itself: add-witness converts the seed and restarts its api,
  # and the add-node it then prints, typed straight away, met "taranac-node-1 has not
  # reported for 165s … SILENT" about the seed itself, passing only on a retry
  # minutes later. Waited for, bounded, with a line every poll: THIS node (its api
  # restarts with every convert), and any member whose Postgres Patroni reports
  # running — that machine is up, its api just has not heartbeated yet. A member
  # Patroni does not report running is judged at once: waiting would only delay the
  # refusal that is coming anyway.
  local waited=0 pending
  while :; do
    # No rows at all: this node's database is itself still starting after the convert
    # (psql answered nothing) — wait for it the same way, never "nobody reported".
    if [ ! -s "${work}/reports.tsv" ]; then
      pending="${reference:-this node} (its database)"
    else
    pending="$(awk -F'\t' -v s="${STALE_AFTER_SECONDS}" '$2 == "" || $2 + 0 > s + 0 { print $1 }' "${work}/reports.tsv" \
      | while IFS= read -r n; do
          [ -n "${n}" ] || continue
          if [ "${n}" = "${reference}" ]; then echo "${n}"; continue; fi
          case "$(patroni_member_state "${n}")" in running|streaming) echo "${n}" ;; esac
        done | paste -sd' ' -)"
    fi
    [ -n "${pending}" ] && [ "${waited}" -lt "${PREFLIGHT_WAIT_S}" ] || break
    info "waiting for ${pending} to report (starting after a restart — ${waited}s of at most ${PREFLIGHT_WAIT_S}s)"
    sleep "${PREFLIGHT_POLL_S}"; waited=$((waited + PREFLIGHT_POLL_S))
    read_reports
  done

  if [ ! -s "${work}/reports.tsv" ]; then
    rm -rf "${work}"
    step_fail "no member published a topology report — the preflight has nothing to consult" \
      "Either this node's database is unreachable, or no node has completed a heartbeat yet" \
      "(each node publishes one every 30s)." \
      "Cure: confirm the cluster answers, wait one heartbeat, and retry:" \
      "  ./taranac cluster status" \
      "  ./taranac logs --tail 50 api"
  fi

  # The roster: who has ACTUALLY completed a join. This, not any node's .env, is
  # what every member's DB_HOSTS has to cover — see the check that uses it.
  psql_q "SELECT address FROM cluster_nodes
           WHERE status = 'active' AND address IS NOT NULL
           ORDER BY address" > "${work}/roster.tsv"

  cm skips > "${work}/skips.tsv" 2>/dev/null || : > "${work}/skips.tsv"
  etcd_members > "${work}/members.tsv" 2>/dev/null || : > "${work}/members.tsv"
  etcd_health  > "${work}/health.tsv"  2>/dev/null || : > "${work}/health.tsv"

  python3 - "${new_address}" "${reference}" "${STALE_AFTER_SECONDS}" "${work}" "$(getenv ETCD_INITIAL_CLUSTER)" <<'PY'
"""Render the preflight report and decide whether the cluster may grow.

Formatting and the verdict live here rather than in bash because the report has
to NAME things — the node, the key, both values and the cure — and bash cannot
diff two JSON maps without inventing a parser.

Exit 0 = every assertion held (skip-covered divergences still printed).
Exit 1 = at least one assertion failed; the caller stops.
"""
import ipaddress
import json
import os
import sys

new_address, reference, stale_after, work = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
# THIS node's declared ring, read from the .env FILE rather than from its own
# heartbeat. The two can differ, and when they do it is the file that matters:
# the heartbeat is what the api published when it last started, while the file is
# what cluster-broker.py serves to the joining node minutes from now. A check
# against the heartbeat alone passes on a node whose .env was edited since — and
# then hands the joiner the edited value.
local_declared_ring = sys.argv[5] if len(sys.argv) > 5 else ""

GREEN, RED, YELLOW, DIM, RESET = "\033[32m", "\033[31m", "\033[33m", "\033[2m", "\033[0m"


def read_tsv(name):
    path = os.path.join(work, name)
    if not os.path.exists(path):
        return []
    rows = []
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if line.strip():
                rows.append(line.split("\t"))
    return rows


def covered(address, cidrs):
    """(verdict, explanation). An UNSET PG_ALLOW_CIDR is 0.0.0.0/0 by the
    postgres-ha entrypoint's own default, so it covers everything — reporting it
    as "not covered" would be a false alarm that stops a legitimate add."""
    if not cidrs.strip():
        return True, "unset -> 0.0.0.0/0 (the postgres-ha default)"
    try:
        addr = ipaddress.ip_address(address)
    except ValueError:
        return True, "not checked: %s is a name, and resolving it here would answer for THIS host" % address
    for part in (p.strip() for p in cidrs.split(",")):
        if not part:
            continue
        try:
            if addr in ipaddress.ip_network(part, strict=False):
                return True, part
        except ValueError:
            continue
    return False, cidrs


reports = []
for row in read_tsv("reports.tsv"):
    row = (row + ["", "", "", ""])[:4]
    name, age_s, fingerprint, values_json = row
    try:
        values = json.loads(values_json) if values_json else {}
    except ValueError:
        values = {}
    age = int(age_s) if age_s.strip().lstrip("-").isdigit() else None
    reports.append({
        "name": name,
        "age": age,
        "fingerprint": fingerprint,
        "values": values,
        "silent": age is None or age > stale_after,
    })

skips = {}
for row in read_tsv("skips.tsv"):
    row = (row + ["", "", ""])[:3]
    skips[(row[0], row[1])] = row[2]

members = [dict(zip(("name", "peer", "client", "learner"), (r + ["", "", "", ""])[:4]))
           for r in read_tsv("members.tsv")]
health = [dict(zip(("endpoint", "healthy"), (r + ["", ""])[:2])) for r in read_tsv("health.tsv")]

problems = []   # each entry: (headline, [cure lines...])  — these STOP the add
expected = []   # skip-covered divergences: printed, never a stop
stale    = []   # real drift that breaks nothing right now: printed, never a stop

# ── Which drift actually stops a join, and which is only worth knowing ────────
# Drift between members is INEVITABLE: the moment this node declares a new member,
# every node that joined earlier is out of date. Treating all of it as blocking
# would refuse every add after the first until the operator hand-edited each peer —
# exactly the toil this wizard exists to remove. So classify by consequence:
#
#   ETCD_HOSTS            one fewer DCS endpoint for that member's Patroni to try.
#                         It has the others; degraded, not broken.
#   DB_HOSTS              the write-routing list. If the node being added ever
#                         becomes the leader, a peer that does not list it cannot
#                         route writes to it — the cluster looks healthy and fails
#                         at the next failover. Blocking.
#   everything else       schemes, versions and the HA marker must match or the
#                         member is misconfigured now, not later. Blocking.
#
# ETCD_INITIAL_CLUSTER used to be in this set, described as "bootstrap-only: a
# RUNNING etcd takes the ring from Raft, so a stale value changes nothing until
# that member is recreated from scratch". Every clause of that is true, and the
# conclusion drawn from it was wrong twice over:
#
#   · "until that member is recreated from scratch" is not a distant hypothetical.
#     It is a rebuilt disk, a `--reinstall`, a wiped volume — the ordinary repair
#     operations. A member whose list is stale does not come back from any of
#     them: its etcd compares the list with the live ring and exits with
#     "member count is unequal".
#   · and the value is read at ONE more moment nobody had counted: `ha-join.sh`
#     hands the JOINING node this node's list (ha-join.sh:703). So the list on
#     whichever node someone runs `add-node` from is load-bearing at exactly the
#     moment this preflight is running, and this is the only place that holds
#     both it and the live ring.
#
# cluster-remove.sh:165 says outright that this preflight is what catches this
# key drifting. It now does. Section 2c below compares it against the ring.
NON_BLOCKING_KEYS = {"ETCD_HOSTS"}

# What a member publishes for these keys is what its containers were STARTED with,
# and since write routing follows the replicated roster they are bootstrap values:
# DB_HOSTS and EFFECTIVE_DB_HOSTS are judged by coverage (2b), and a peer's declared
# ring by section 2c. None of them is compared for byte-equality between members —
# after every add-node the older members legitimately still carry the shorter value
# until their next planned restart, and the updater rewrites it right before that.
COVERAGE_KEYS = {"DB_HOSTS", "EFFECTIVE_DB_HOSTS", "ETCD_INITIAL_CLUSTER"}

# ── 1. Freshness ──────────────────────────────────────────────────────────────
print()
print("  Every member of this cluster, as IT reported itself (replicated heartbeat):")
print()
print("    %-24s %-12s %-11s %s" % ("NODE", "REPORTED", "TOPOLOGY", "PG_ALLOW_CIDR covers " + new_address))

ref = next((r for r in reports if r["name"] == reference and not r["silent"]), None)

for report in reports:
    age = "never" if report["age"] is None else "%ds ago" % report["age"]
    if report["silent"]:
        verdict, colour = "SILENT", RED
        coverage = "-"
    elif ref is not None and report["name"] == ref["name"]:
        verdict, colour = "reference", DIM
        yes, why = covered(new_address, report["values"].get("PG_ALLOW_CIDR", ""))
        coverage = ("yes (%s)" % why) if yes else ("NO (%s)" % why)
    else:
        same = ref is not None and report["fingerprint"] == ref["fingerprint"]
        verdict, colour = ("matches", GREEN) if same else ("DIFFERS", RED)
        yes, why = covered(new_address, report["values"].get("PG_ALLOW_CIDR", ""))
        coverage = ("yes (%s)" % why) if yes else ("NO (%s)" % why)
    print("    %-24s %-12s %s%-11s%s %s" % (report["name"], age, colour, verdict, RESET, coverage))

print()
print("    (the witness publishes nothing here — it runs etcd only, no Taranac node;")
print("     it is checked against the etcd ring below.)")

for report in reports:
    if not report["silent"]:
        continue
    seen = "has never reported" if report["age"] is None else "has not reported for %ds" % report["age"]
    problems.append((
        "%s %s (the freshness window is %ds)" % (report["name"], seen, stale_after),
        ["A silent member is NOT assumed healthy — it stops the add: its configuration is",
         "unknown, so 'every member agrees' cannot be observed.",
         "Cure: bring it back, or take it out of the cluster:",
         "  ./taranac cluster status",
         "  ./taranac cluster remove-node --node %s" % report["name"]],
    ))

# ── 2. Topology agreement ─────────────────────────────────────────────────────
if ref is None:
    problems.append((
        "this node ('%s') has published no fresh topology of its own" % reference,
        ["The preflight diffs every member against THIS node, and there is nothing",
         "authoritative to diff against. Inventing a reference would report an agreement",
         "that was never observed.",
         "Cure: make sure the local api is up and has completed a heartbeat, then retry:",
         "  ./taranac ps api",
         "  ./taranac logs --tail 50 api"],
    ))
else:
    for report in reports:
        if report["silent"] or report["name"] == ref["name"]:
            continue
        for key in sorted(set(ref["values"]) | set(report["values"])):
            mine, theirs = ref["values"].get(key), report["values"].get(key)
            if mine == theirs:
                continue
            # 🔑 Checked for COVERAGE, not for equality — handled below.
            if key in COVERAGE_KEYS:
                continue
            headline = "%s disagrees with %s on %s" % (report["name"], ref["name"], key)
            detail = [
                "  %-28s %s" % (ref["name"] + " (reference):", mine if mine is not None else "(key absent)"),
                "  %-28s %s" % (report["name"] + ":", theirs if theirs is not None else "(key absent)"),
                "Cure: ON THAT NODE, pull the primary's values and apply them (the wizard",
                "      never rewrites a live member's config from here — a surprise write at",
                "      the moment of a join is the worst possible time):",
                "  ./taranac cluster sync",
            ]
            reason = skips.get((report["name"], key))
            if reason is not None:
                expected.append((headline, detail, reason))
            elif key in NON_BLOCKING_KEYS:
                # Bootstrap value its containers were started with; `sync` would only
                # change the file, not this report. The updater rewrites it before
                # that node's next planned restart.
                stale.append((headline, detail[:2] + [
                    "Nothing to do now: that node's next update rewrites it from the live ring",
                    "before restarting anything.",
                ]))
            else:
                problems.append((headline, detail))

# ── 2b. DB_HOSTS covers every node that actually exists ──────────────────────
# 🔑 Compared against the ROSTER, never against this node's .env. Byte-equality with
# the local file is the wrong test twice over:
#   · this node legitimately lists the node being added, and no peer does yet — an
#     add would always "find" that as drift and refuse itself;
#   · this node's own file can be the WRONG one. A previous half-finished add leaves
#     an address in it that never became a member, and comparing peers against that
#     tells a correctly-configured peer to change. Seen exactly so: `cluster sync` on
#     the peer reported "already matches what the cluster reports" while the preflight
#     insisted it disagreed — because they were measuring against different things,
#     and the peer was right.
# What actually matters is narrower and checkable: every member must know every node
# that HAS joined, or it cannot route writes there when that node leads. Extra
# entries cost a connection attempt on failover, nothing more, so they do not block.
# 🔑 What a member ROUTES to is EFFECTIVE_DB_HOSTS — derived by its api from the
# replicated roster, so a node added after it started is in it within seconds. Only a
# member on an older version publishes no such key; for it, DB_HOSTS is what it routes
# by. Hosts are compared, not ports.
roster = [r[0].strip() for r in read_tsv("roster.tsv") if r and r[0].strip()]
for report in reports:
    if report["silent"]:
        continue
    effective = "EFFECTIVE_DB_HOSTS" in report["values"]
    key = "EFFECTIVE_DB_HOSTS" if effective else "DB_HOSTS"
    listed = {h.strip() for h in (report["values"].get(key) or "").split(",") if h.strip()}
    hosts = {h.rsplit(":", 1)[0] for h in listed}
    missing = [a for a in roster if a not in hosts]
    if not missing:
        continue
    headline = "%s does not route writes to %s" % (report["name"], ", ".join(missing))
    detail = [
        "  the cluster's roster:  %s" % ", ".join(roster),
        "  %-22s %s" % (report["name"] + " routes to:", ", ".join(sorted(listed)) or "(nothing)"),
        "That is how the member finds the node to send WRITES to. A node it does not",
        "route to cannot be followed when it becomes the leader — the cluster looks",
        "healthy until the failover that needs it.",
    ]
    if effective:
        detail += [
            "Its api re-reads the roster every few seconds, so this persisting means ITS",
            "copy of the roster is behind — replication to it is broken. See why, on it:",
            "  ./taranac cluster status",
            "  ./taranac logs --tail 80 postgres",
        ]
    else:
        detail += [
            "It runs an older version, which routes by its DB_HOSTS. Update it — the",
            "updater rewrites the list from the roster before it restarts anything:",
            "  ./taranac update",
        ]
    reason = skips.get((report["name"], "DB_HOSTS")) or skips.get((report["name"], key))
    if reason is not None:
        expected.append((headline, detail, reason))
    else:
        problems.append((headline, detail))

# ── 2c. The declared etcd ring against the LIVE one ──────────────────────────
# The check the section above explains. A member's ETCD_INITIAL_CLUSTER must name
# exactly the live ring — no more, no fewer — because that is the comparison etcd
# itself makes, byte for byte, the next time that member's etcd starts on an empty
# data directory, and because `add-node` serves this list to the node it is
# adding. The node being added is excluded from both sides: it is legitimately
# already declared here and legitimately not yet a member.
def peers(value):
    """`n1=https://host:2380,n2=…` → {"host:2380", …}. Scheme-insensitive: the
    scheme is checked as its own key (ETCD_CLIENT_SCHEME) and mixing it in here
    would report one fault twice."""
    out = set()
    for part in (value or "").split(","):
        part = part.strip()
        if "=" not in part:
            continue
        url = part.split("=", 1)[1].strip()
        if "//" in url:
            url = url.split("//", 1)[1]
        if url:
            out.add(url)
    return out


live_ring = set()
for member in members:
    for url in (member.get("peer") or "").split(","):
        url = url.strip()
        if "//" in url:
            url = url.split("//", 1)[1]
        if url:
            live_ring.add(url)

new_peer = "%s:2380" % new_address

# Who is checked, and with which copy of the value:
#   · THIS node, from its .env file — the copy that is about to be SERVED to the
#     joining node. This is the one that decides whether the join can work at all.
#   · every other member, from its heartbeat — the only copy of theirs this node
#     can see without asking them, which is deliberate (the preflight never makes
#     a peer request that could hang exactly when a node is in trouble).
checked = []
if local_declared_ring:
    checked.append((reference + " (this node, from .env)", peers(local_declared_ring)))
for report in reports:
    if report["silent"] or report["name"] == reference:
        continue
    declared = peers(report["values"].get("ETCD_INITIAL_CLUSTER", ""))
    if declared:
        checked.append((report["name"], declared))

if live_ring:
    for member_name, declared in checked:
        node_name = member_name.split(" (")[0]
        # Two shapes, and only one of them is a fault.
        #
        #   MISSING — the declaration does not name a member that IS in the ring.
        #     Unambiguous, silent, and exactly what `add-node` leaves behind on
        #     every peer by design. That member cannot come back from an empty
        #     data directory, and if the next `add-node` is run FROM it the node
        #     it adds receives the short list and dies with "member count is
        #     unequal". Blocking.
        #
        #   EXTRA — the declaration names a member that is not in the ring yet.
        #     That is the ORDINARY state of a topology declared up front and built
        #     one node at a time: `init` declares every node, `add-witness` trims
        #     the ring to three, and each remaining node is still declared while
        #     it waits its turn. Reported, never blocking — refusing it would
        #     refuse the documented flow.
        extra = sorted(declared - live_ring - {new_peer})
        missing = sorted(live_ring - declared - {new_peer})
        if not missing:
            if extra:
                stale.append((
                    "%s declares %s, which the ring does not hold yet"
                    % (member_name, ", ".join(extra)),
                    ["  the live ring:   %s" % ", ".join(sorted(live_ring)),
                     "  a node declared at init is listed until it joins — expected while the"],
                ))
            continue
        headline = "%s's declared etcd ring is not the ring that is running" % member_name
        detail = [
            "  the live ring:   %s" % ", ".join(sorted(live_ring)),
            "  %-16s %s" % (node_name + " declares:", ", ".join(sorted(declared)) or "(nothing)"),
        ]
        detail.append("  does not name a member that IS in the ring:  %s" % ", ".join(missing))
        if extra:
            detail.append("  (it also names %s, not in the ring yet — that part is expected)"
                          % ", ".join(extra))
        detail += [
            "ETCD_INITIAL_CLUSTER is not advisory. etcd compares it with the live ring the",
            "next time that member starts on an empty data directory — a rebuilt disk, a",
            "--reinstall, a restored node — and refuses to start on any difference",
            "(\"member count is unequal\"). And 'cluster add-node' hands THIS list to the",
            "node it is adding, so a short list here is a join that cannot succeed.",
            "Cure: ON THAT NODE, pull what the live ring reports:",
            "  ./taranac cluster sync",
        ]
        reason = skips.get((node_name, "ETCD_INITIAL_CLUSTER"))
        if reason is not None:
            expected.append((headline, detail, reason))
        elif node_name != reference:
            # A PEER's value is what its etcd was started with; it is read again only
            # when that etcd starts on an empty data directory — which happens through
            # `add-node --reinstall` (served from THIS node's list) or after the updater
            # has rewritten it from the live ring. Reported, never blocking: refusing
            # would send the operator to restart a member — the leader's Patroni
            # included — to fix a value nothing is about to read.
            stale.append((headline, detail[:-2] + [
                "Nothing to do now: that node's next update rewrites it from the live ring",
                "before restarting anything, and a rebuild goes through add-node --reinstall.",
            ]))
        else:
            problems.append((headline, detail))

# ── 3. PG_ALLOW_CIDR admits the new node ──────────────────────────────────────
# A comparison of addresses, not a network test: no packet leaves here. Whether
# the new node can actually REACH each member (and its own etcd from the Docker
# network) is tested by ha-join.sh on that node, by doing it, before anything
# there changes — the only place the test is honest (ha-probe.sh).
for report in reports:
    if report["silent"]:
        continue
    yes, why = covered(new_address, report["values"].get("PG_ALLOW_CIDR", ""))
    if yes:
        continue
    headline = "%s would refuse %s: its PG_ALLOW_CIDR does not cover that address" % (report["name"], new_address)
    detail = [
        "  %s's PG_ALLOW_CIDR: %s" % (report["name"], why),
        "PG_ALLOW_CIDR is rendered into that node's pg_hba at container start. Outside it,",
        "the new node's replication login is refused AFTER the TCP handshake — the port",
        "answers, so nothing looks broken until the failover that needs it.",
        "Cure: widen it on that node and restart ONLY its database there (on the",
        "leader, hand leadership away first — restarting its database is a failover):",
        "  PG_ALLOW_CIDR=%s,<the new node's subnet>   in its .env" % why,
        "  ./taranac up -d --no-deps postgres",
    ]
    reason = skips.get((report["name"], "PG_ALLOW_CIDR"))
    if reason is not None:
        expected.append((headline, detail, reason))
    else:
        problems.append((headline, detail))

# ── 4. etcd quorum and the size of the ring ───────────────────────────────────
voting = [m for m in members if m.get("learner") != "true"]
healthy = [h for h in health if h.get("healthy") == "true"]

print()
if not members:
    problems.append((
        "the etcd ring could not be read on this node",
        ["Without it, neither quorum nor the voting count can be observed, and both decide",
         "whether the cluster survives losing a node.",
         "Cure: check the local etcd, then retry:",
         "  ./taranac ps etcd",
         "  ./taranac logs --tail 50 etcd"],
    ))
else:
    already = any(("//%s:" % new_address) in m.get("peer", "") + "," + m.get("client", "") for m in members)
    after = len(voting) + (0 if already else 1)
    print("  etcd: %d voting member(s) now, %d after this add; %d of %d endpoint(s) healthy." %
          (len(voting), after, len(healthy), len(health)))
    if health and len(healthy) * 2 <= len(health):
        problems.append((
            "etcd has no quorum: only %d of %d endpoints are healthy" % (len(healthy), len(health)),
            ["A ring without quorum cannot elect a leader, so the node you are about to add",
             "could not be admitted to the DCS anyway.",
             "Cure: restore the unhealthy member(s) first:",
             "  docker exec taranac-etcd etcdctl endpoint health --cluster"],
        ))
    if after < 3:
        problems.append((
            "the ring would hold %d voting etcd member(s) after this add; HA requires at least 3" % after,
            ["With fewer than three voters a partition has no majority and failover is unsafe.",
             "Cure: add the witness arbiter first — on a SEPARATE failure domain:",
             "  ./taranac cluster add-witness --address <witness address>"],
        ))

# ── The report ────────────────────────────────────────────────────────────────
for headline, detail, reason in expected:
    print()
    print("  %s! %s%s" % (YELLOW, headline, RESET))
    for line in detail:
        print("    %s" % line)
    print("    %sexpected: skip: in config/cluster.yml — \"%s\"%s" % (DIM, reason, RESET))
    print("    (printed anyway: a silent skip is an invisible landmine.)")

# Drift that breaks nothing today is still worth SAYING — silence would let a
# cluster drift indefinitely with nobody ever told. It just does not stop the add.
if stale:
    print()
    print("  %s! %d value(s) are out of date on a peer, which breaks nothing right now:%s" % (YELLOW, len(stale), RESET))
    for headline, detail in stale:
        print()
        print("   · %s" % headline)
        for line in detail[:2]:
            print("     %s" % line)
    print()
    print("     These are BOOTSTRAP values — what that member's containers were started with.")
    print("     Write routing follows the replicated roster, and a running etcd takes its ring")
    print("     from Raft, so nothing reads them until that member restarts. Nothing to do now:")
    print("     that node's next update rewrites them from the roster and the live ring before")
    print("     restarting anything (restarting by hand would restart Patroni — on the leader,")
    print("     a failover).")

if problems:
    print()
    print("  %s✗ preflight refuses to grow the cluster — %d finding(s):%s" % (RED, len(problems), RESET))
    for headline, detail in problems:
        print()
        print("   · %s" % headline)
        for line in detail:
            print("     %s" % line)
    print()
    print("  Nothing was changed. Nothing is fixed for you on purpose: rewriting a live")
    print("  member's configuration during a join is a surprise write at the worst")
    print("  possible time. Cure each finding above on the node it names, then retry.")
    sys.exit(1)

print()
print("  %s✓ every member agrees, is fresh, and admits %s in its PG_ALLOW_CIDR%s" % (GREEN, new_address, RESET))
print("    (%s tests reachability itself before anything changes there.)" % new_address)
if expected:
    print("    (%d expected divergence(s) above are covered by skip: entries.)" % len(expected))
sys.exit(0)
PY
  local rc=$?
  rm -rf "${work}"
  return ${rc}
}

# =============================================================================
# The declared topology → this node's .env
# =============================================================================
# ha-convert.sh REQUIRES the cluster-wide block to already be in .env (it checks
# TARANAC_CLUSTER_NAME, DB_HOSTS, ETCD_HOSTS, ETCD_INITIAL_CLUSTER and
# POSTGRES_REPLICATION_PASSWORD and refuses without them), and its PREPARE phase
# issues an etcd leaf for every member named in ETCD_INITIAL_CLUSTER. That is the
# concrete reason the operator declares ALL the nodes up front: the witness only
# gets a pre-issued leaf if it is in that list when --prepare runs.
#
# Declaring the whole ring now also means every node's DB_HOSTS is the same from
# the first day. The alternative — growing DB_HOSTS as nodes arrive — would mean
# rewriting every existing member's .env at join time, which is exactly the
# surprise write the preflight refuses to do.
# ── The topology as the cluster itself states it ─────────────────────────────
# 🔑 DERIVED, never copied from a peer's .env (see cmd_sync for the stand case that
# taught this): DB_HOSTS from the replicated roster of nodes that completed a join,
# ETCD_HOSTS and ETCD_INITIAL_CLUSTER from the LIVE etcd ring (which also knows the
# witness). Every member reads the same two sources, so there is no reference node
# to pick and no direction to get backwards.
#
# Sets DERIVED_DB, DERIVED_ETCD, DERIVED_RING; each is "" when its source did not
# answer in full — a partial answer would write a SHORTER list than the truth,
# which is the very fault these values exist to repair. DERIVED_ROSTER_COUNT and
# DERIVED_RING_COUNT are for the caller's own report; DERIVED_ROWS is the ring as
# etcd_members printed it, for reconcile_etcd_hosts.
derive_topology() {
  DERIVED_DB=""; DERIVED_ETCD=""; DERIVED_RING=""; DERIVED_ROSTER_COUNT=0; DERIVED_RING_COUNT=0; DERIVED_ROWS=""
  local roster rows
  roster="$(psql_q "SELECT address FROM cluster_nodes
                     WHERE status = 'active' AND address IS NOT NULL
                     ORDER BY address" || true)"
  if [ -n "${roster}" ]; then
    DERIVED_DB="$(printf '%s\n' "${roster}" | sed 's/$/:5432/' | paste -sd, -)"
    DERIVED_ROSTER_COUNT="$(printf '%s\n' "${roster}" | grep -c .)"
  fi
  rows="$(etcd_members 2>/dev/null || true)"
  [ -n "${rows}" ] || return 0
  DERIVED_ROWS="${rows}"
  # Field 3 is clientURLs (name<TAB>peerURLs<TAB>clientURLs<TAB>isLearner), and a
  # member can advertise several — take them all, strip the scheme, keep host:port.
  local ring; ring="$(printf '%s\n' "${rows}" | cut -f3 | tr ',' '\n' \
                       | sed -e 's|.*//||' -e 's/[[:space:]]//g' | grep -E '^[^:]+:[0-9]+$' | sort -u || true)"
  if [ -n "${ring}" ]; then
    DERIVED_ETCD="$(printf '%s\n' "${ring}" | paste -sd, -)"
    DERIVED_RING_COUNT="$(printf '%s\n' "${ring}" | grep -c .)"
  fi
  # Name + first peerURL is exactly the form etcd validates ETCD_INITIAL_CLUSTER
  # against — and only when every member has both (a member added but not yet
  # started has no name).
  if ! printf '%s\n' "${rows}" | awk -F'\t' '{ if ($1 == "" || $2 == "") exit 0 } END { exit 1 }'; then
    DERIVED_RING="$(printf '%s\n' "${rows}" | awk -F'\t' '{split($2, u, ","); print $1 "=" u[1]}' | paste -sd, -)"
  fi
}

# Union of two comma lists, the first one's order kept, duplicates dropped.
csv_union() {  # <csv> <csv>
  printf '%s\n%s\n' "$1" "$2" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
    | awk 'NF && !seen[$0]++' | paste -sd, -
}

# ETCD_INITIAL_CLUSTER union keyed by PEER URL, not by the whole entry: the same
# member under two names must not be declared twice. The first list wins a tie.
ring_union() {  # <ring> <ring>
  printf '%s\n%s\n' "$1" "$2" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
    | awk -F= 'NF >= 2 { url = $2; sub(/^[a-z]+:\/\//, "", url); if (!seen[url]++) print }' | paste -sd, -
}

# ── ETCD_HOSTS against the live ring ─────────────────────────────────────────
# `member list` is answered by the LOCAL member from its own view, so a member cut
# off from the others can serve a list that lacks a member added since. A
# linearizable read goes through the leader and fails without a quorum, and it
# returns only once this member has applied everything committed up to it —
# membership changes included. So it is made FIRST, and only a member list read
# AFTER it counts as the committed membership; only then may an endpoint be removed
# (cluster sync, remove-witness).
etcd_quorum_read() {
  docker exec taranac-etcd etcdctl get --consistency=l --keys-only --limit=1 /taranac/ >/dev/null 2>&1
}

# <ETCD_HOSTS as it is> <ring rows (etcd_members)> [declared addresses] → the list the
# ring proves. Every entry is first read as host:port (a scheme in front is dropped).
# Keeps, in their order, the entries that are a member's advertised client endpoint;
# keeps an entry on the host of a member that advertises none yet (added, not
# started: the ring proves the member, not its port), or on an address the cluster's
# manifest declares (a node between add-node and its `member add`, a witness between
# init and add-witness) — kept, never invented; drops the rest; appends an advertised
# client endpoint the list lacks. A removed witness is dropped: remove-witness takes
# it out of the manifest before it leaves the ring. Prints nothing when the ring
# advertises no client endpoint at all.
reconcile_etcd_hosts() {  # <csv> <rows> [<addresses, one per line>]
  python3 - "$1" "$2" "${3:-}" <<'PY'
import sys
from urllib.parse import urlsplit

def split(url):
    u = urlsplit(url.strip() if "//" in url else "//" + url.strip())
    try:
        port = u.port
    except ValueError:
        port = None
    return u.netloc.rsplit("@", 1)[-1], (u.hostname or ""), port

have = [split(e)[0] for e in sys.argv[1].split(",") if e.strip()]
declared = {split(a)[1] for a in sys.argv[3].split() if a.strip()} - {""}
clients, pending = [], set()
for line in sys.argv[2].splitlines():
    _name, peers, urls, _learner = (line.split("\t") + ["", "", "", ""])[:4]
    eps = [split(u)[0] for u in urls.split(",") if u.strip() and split(u)[2]]
    if eps:
        clients += [e for e in eps if e not in clients]
    else:
        pending |= {split(u)[1] for u in peers.split(",") if u.strip()} - {""}
want = []
for e in have:
    if e and e not in want and (e in clients or split(e)[1] in pending | declared):
        want.append(e)
want += [e for e in clients if e not in want]
if clients:
    print(",".join(want))
PY
}

# The entries of <csv> that only the manifest vouches for (no ring member on that
# host): "host<TAB>role" per line, role as config/cluster.yml declares it.
declared_only_hosts() {  # <csv> <rows> <cm list output>
  python3 - "$1" "$2" "$3" <<'PY'
import sys
from urllib.parse import urlsplit
def host(url):
    return urlsplit(url.strip() if "//" in url else "//" + url.strip()).hostname or ""
ring = set()
for line in sys.argv[2].splitlines():
    f = (line.split("\t") + ["", "", ""])[:3]
    ring |= {host(u) for u in (f[1] + "," + f[2]).split(",") if u.strip()}
role = {}
for line in sys.argv[3].splitlines():
    f = (line.split("\t") + ["", "", ""])[:3]
    if f[1]:
        role[host(f[1])] = f[2]
for e in sys.argv[1].split(","):
    h = host(e) if e.strip() else ""
    if h and h not in ring and h in role:
        print("%s\t%s" % (h, role[h]))
PY
}

# What reconciling a comma list did, as one phrase ("" = nothing).
csv_change_line() {  # <old csv> <new csv>
  python3 - "$1" "$2" <<'PY'
import sys
old = [e for e in sys.argv[1].split(",") if e]
new = [e for e in sys.argv[2].split(",") if e]
parts = []
gone = [e for e in old if e not in new]
came = [e for e in new if e not in old]
if gone:
    parts.append("dropped " + ", ".join(gone) + " (no longer an etcd ring member)")
if came:
    parts.append("added " + ", ".join(came) + " (a ring member)")
print("; ".join(parts))
PY
}

# ── The same list in the Patroni running on this node ────────────────────────
# The image's entrypoint renders /tmp/patroni.yml from the CONTAINER's ETCD_HOSTS each
# time the container starts, and that environment is fixed when the container is
# created: .env reaches it only through a recreate. Patroni (4.1.3) builds its etcd
# client once, at start, and keeps etcd3.hosts in memory: a reload or SIGHUP re-reads
# the file but takes only the etcd credentials from it — and Patroni is the
# container's PID 1, so restarting it is restarting Postgres (on the leader, a
# failover). While it runs it dials the ring's own member list, refreshed every
# ttl×10 = 300 s, so a removed member drops out of what it dials within ~300 s by
# itself; the in-memory seed it falls back to after losing every member keeps the old
# list until its next start.
#
# So, with nothing restarted, reloaded or signalled, two writes in the container:
#   · /tmp/patroni.yml, one line, checked, atomically — what every `patronictl`
#     started in the container (the operator's, diagnose's) reads, at once;
#   · /etc/taranac-etcd-hosts, the override the entrypoint takes over the environment
#     — so every future start of Patroni, a restart of this same container included,
#     starts from the new list. It lives in the container's own filesystem, so the
#     recreate that brings .env's list in through the environment discards it.
# An image whose entrypoint predates the override ignores it; the run says so.
PATRONI_CONF_IN_DB=/tmp/patroni.yml
PATRONI_OVERRIDE_IN_DB=/etc/taranac-etcd-hosts
PATRONI_ENTRYPOINT_IN_DB=/usr/local/bin/ha-entrypoint.sh
# get → line 1: etcd3.hosts in the file; line 2: the list the next start takes (the
#       override when this image's entrypoint reads it, else the container's
#       ETCD_HOSTS); line 3: reads | ignores (the entrypoint and the override);
#       line 4: redundant (an override equal to the environment) | -.
# set <csv> → the file brought to <csv>; the override written when the environment
#       differs and the entrypoint reads it, removed when it is redundant or unread;
#       prints "durable" or "until-restart".
# exit 3: the hosts line is not plain (quoted, a trailing comment, or not what YAML
#       reads) — never rewritten; 4: the rewrite did not read back; 5: the file was
#       rewritten, the override could not be written or removed.
PATRONI_ETCD_HOSTS_PY="$(cat <<'PY'
import os, re, sys
conf, override, entry, mode = sys.argv[1:5]
try:
    import yaml
except ImportError:
    yaml = None
def parsed(text):
    doc = yaml.safe_load(text) or {}
    return (doc.get("etcd3") or {}).get("hosts")
def write(path, data, like):
    tmp = path + ".taranac-sync"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(data)
    os.chmod(tmp, os.stat(like).st_mode & 0o7777 if os.path.exists(like) else 0o644)
    os.replace(tmp, path)
for left in (conf, override):
    if os.path.exists(left + ".taranac-sync"):
        os.remove(left + ".taranac-sync")
text = open(conf, encoding="utf-8").read()
lines = text.split("\n")
idx, block = None, False
for i, line in enumerate(lines):
    if line and not line[0].isspace() and not line.startswith("#"):
        block = line.rstrip() == "etcd3:"
    elif block and re.match(r"^  hosts:", line):
        idx = i
        break
if idx is None:
    sys.exit(3)
have = lines[idx].split(":", 1)[1].strip()
if not have or have[0] in "\"'" or "#" in have or (yaml is not None and parsed(text) != have):
    sys.exit(3)
# Whether this image's entrypoint reads the override at all: when it does not, a
# restart starts from the environment, whatever the file says.
try:
    reads = os.path.basename(override) in open(entry, encoding="utf-8").read()
except OSError:
    reads = False
env = os.environ.get("ETCD_HOSTS", "")
held = open(override, encoding="utf-8").read().strip() if os.path.isfile(override) else ""
nxt = (held or env) if reads else env
if mode == "get":
    print(have)
    print(nxt)
    print("reads" if reads else "ignores")
    print("redundant" if held and held == env else "-")
    sys.exit(0)
want = sys.argv[5]
if have != want:
    lines[idx] = "  hosts: " + want
    new = "\n".join(lines)
    if yaml is not None and parsed(new) != want:
        sys.exit(4)
    write(conf, new, conf)
try:
    if held and (env == want or not reads):
        os.remove(override)
    elif reads and env != want and held != want:
        write(override, want + "\n", conf)
except OSError:
    sys.exit(5)
print("durable" if reads else "until-restart")
PY
)"
patroni_etcd_hosts() {  # get | set <csv>
  docker exec -u 0 taranac-db python3 -c "${PATRONI_ETCD_HOSTS_PY}" \
    "${PATRONI_CONF_IN_DB}" "${PATRONI_OVERRIDE_IN_DB}" "${PATRONI_ENTRYPOINT_IN_DB}" "$@" 2>/dev/null
}
# PATRONI_HAVE (the file's list), PATRONI_NEXT (what the next start takes),
# PATRONI_READS (1 = this image's entrypoint reads the override), PATRONI_REDUNDANT
# (1 = an override equal to the environment is left), or a one-line reason in
# PATRONI_UNREAD. Returns 1 when it could not be read.
read_patroni_etcd_hosts() {
  local out rc
  PATRONI_HAVE=""; PATRONI_NEXT=""; PATRONI_UNREAD=""; PATRONI_READS=""; PATRONI_REDUNDANT=""
  out="$(patroni_etcd_hosts get)"; rc=$?
  if [ "${rc}" = 3 ]; then
    PATRONI_UNREAD="etcd3.hosts in ${PATRONI_CONF_IN_DB} is not a plain list (quoted, or a comment after it) — left as it is; the container takes .env's list when it is next created"
    return 1
  fi
  PATRONI_HAVE="$(printf '%s\n' "${out}" | sed -n 1p)"
  PATRONI_NEXT="$(printf '%s\n' "${out}" | sed -n 2p)"
  [ "$(printf '%s\n' "${out}" | sed -n 3p)" != reads ] || PATRONI_READS=1
  [ "$(printf '%s\n' "${out}" | sed -n 4p)" != redundant ] || PATRONI_REDUNDANT=1
  if [ "${rc}" != 0 ] || [ -z "${PATRONI_HAVE}" ]; then
    PATRONI_UNREAD="its config could not be read (taranac-db not running?) — it takes .env's list when the container is next created"
    return 1
  fi
}

# Whether bringing this node's Patroni to <csv> would change anything (after a read).
# The next-start list only counts on an image that reads the override: on an older
# one nothing here can change it, and asking again on every run would never end.
patroni_needs() {  # <csv>
  [ "${PATRONI_HAVE}" != "$1" ] || [ -n "${PATRONI_REDUNDANT}" ] \
    || { [ -n "${PATRONI_READS}" ] && [ "${PATRONI_NEXT}" != "$1" ]; }
}

# Bring this node's Patroni to <csv>, saying so in one line. Never fails the caller:
# .env (already written) is what the container is next created from.
apply_patroni_etcd_hosts() {  # <csv>
  local want="$1" out rc
  [ -n "${want}" ] || return 0
  read_patroni_etcd_hosts || { info "Patroni here: ${PATRONI_UNREAD}"; return 0; }
  patroni_needs "${want}" || return 0
  out="$(patroni_etcd_hosts set "${want}")"; rc=$?
  if [ "${rc}" = 0 ] && read_patroni_etcd_hosts && [ "${PATRONI_HAVE}" = "${want}" ]; then
    if [ "${out}" = durable ]; then
      ok "Patroni here: etcd3.hosts is the new list for patronictl now and for every start of this container (nothing restarted; the running Patroni drops a removed address within ~300 s)"
    else
      ok "Patroni here: etcd3.hosts is the new list for patronictl now (nothing restarted); this image re-renders the old one on a container restart, until the update recreates the container from .env"
    fi
  elif [ "${rc}" = 5 ]; then
    warn "Patroni here: etcd3.hosts in ${PATRONI_CONF_IN_DB} is the new list for patronictl, but ${PATRONI_OVERRIDE_IN_DB} could not be written — a restart of this container starts from its old list until the update recreates it from .env"
  elif [ "${rc}" = 3 ]; then
    warn "Patroni here: etcd3.hosts in ${PATRONI_CONF_IN_DB} is not a plain list (quoted, or a comment after it) — left as it is; the container takes .env's list when it is next created"
  else
    warn "Patroni here: could not rewrite etcd3.hosts in ${PATRONI_CONF_IN_DB} — the running Patroni follows the live ring anyway; the container takes .env's list when it is next created"
  fi
}

# Only drop: the addresses a caller has just proven gone from the ring (remove-witness).
drop_from_patroni_etcd_hosts() {  # <address>…
  [ $# -gt 0 ] || return 0
  local want a
  read_patroni_etcd_hosts || { info "Patroni here: ${PATRONI_UNREAD}"; return 0; }
  want="${PATRONI_HAVE}"
  for a in "$@"; do [ -z "${a}" ] || want="$(csv_drop_host "${want}" "${a}")"; done
  [ -n "${want}" ] || return 0
  apply_patroni_etcd_hosts "${want}"
}

# Make THIS node's .env name every member the cluster has — without recreating a
# single container. After a failover `add-node` is run on whichever node now leads,
# and that is often a former replica whose .env predates nodes added since; the
# broker would serve the joiner that shorter ring and etcd would refuse it ("member
# count is unequal"). Only ever ADDS what the roster and the live ring prove exists:
# an entry declared at init and not joined yet is kept, which is the documented flow.
#
# No recreate, and that is load-bearing: ETCD_HOSTS and PG_ALLOW_CIDR are in the
# environment of the postgres (Patroni) container, so recreating it on the leader is
# a failover nobody asked for. The values here are BOOTSTRAP lists — write routing
# follows the replicated roster at runtime — so nothing running needs to re-read them;
# the updater rewrites them again right before its own planned restart.
refresh_own_topology() {
  derive_topology
  local changed="" key have want
  for key in DB_HOSTS ETCD_HOSTS ETCD_INITIAL_CLUSTER; do
    have="$(getenv "${key}")"
    case "${key}" in
      DB_HOSTS)             want="$(csv_union "${have}" "${DERIVED_DB}")" ;;
      ETCD_HOSTS)           want="$(csv_union "${have}" "${DERIVED_ETCD}")" ;;
      ETCD_INITIAL_CLUSTER) want="$(ring_union "${have}" "${DERIVED_RING}")" ;;
    esac
    [ -n "${want}" ] && [ "${want}" != "${have}" ] || continue
    setenv "${key}" "${want}"
    changed="${changed:+${changed}, }${key}"
  done
  REFRESHED_KEYS="${changed}"
}

write_env_topology() {  # <cluster> <primary-name> <primary-addr> <cidr> <etcd_initial> <etcd_hosts> <db_hosts>
  local cluster="$1" pname="$2" paddr="$3" cidr="$4" initial="$5" ehosts="$6" dhosts="$7"
  # An identity with no cluster beside it is a leftover, not this cluster's: a .env with
  # no DB_HOSTS declares no cluster (init writes it below, in this same function), so a
  # TARANAC_CLUSTER_ID / TARANAC_CLUSTER_FORMED_AT found then belonged to one this node
  # left — `cluster detach` before 1.3.3 kept both. Kept, the old id would hand the new
  # ring the old one's identity, and the old FORMED_AT would date Patroni's leftover file
  # as this cluster's (patroni_has_run) and refuse add-witness. A re-run of init has
  # DB_HOSTS already, and keeps both.
  if [ -z "$(getenv DB_HOSTS)" ]; then
    local stale
    for stale in TARANAC_CLUSTER_ID TARANAC_CLUSTER_FORMED_AT; do
      [ -n "$(getenv "${stale}")" ] || continue
      setenv "${stale}" ""
      info "${stale} in .env belonged to a cluster this node left (no DB_HOSTS beside it) — drawn anew"
    done
  fi
  setenv TARANAC_CLUSTER_NAME       "${cluster}"
  # This INCARNATION of the cluster, as distinct from its name. etcd derives the
  # ring's ClusterID from it, so two clusters that share a name are still two
  # clusters and a leftover member of the old one cannot rejoin the new. Drawn
  # only when absent, so re-running init on a half-built cluster keeps the ring
  # it already declared; ha-deconvert clears it, which is what makes a genuine
  # rebuild a genuinely new cluster.
  [ -n "$(getenv TARANAC_CLUSTER_ID)" ] || setenv TARANAC_CLUSTER_ID "$(openssl rand -hex 16)"
  # When this ring was FORMED — the companion fact to the id above, and drawn at the
  # same moment for the same reason. The failover rehearsal refuses on a cluster that
  # looks like it is in service, and the only age it could measure before this was the
  # oldest ROSTER row: a surviving node keeps that row across a deconvert-and-rebuild,
  # so a stand rebuilt in the morning reported 12.9 days and refused its own rehearsal.
  # Minted only when absent (--continue / a re-run of init must not restamp a ring that
  # already exists), cleared by ha-deconvert, and adopted verbatim by joining nodes.
  [ -n "$(getenv TARANAC_CLUSTER_FORMED_AT)" ] || setenv TARANAC_CLUSTER_FORMED_AT "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  setenv TARANAC_NODE_NAME          "${pname}"
  setenv NODE_ADDRESS               "${paddr}"
  # NAT: the address the cluster reaches this node at is not one of its own. Written
  # down now, or `./taranac up` would later take this .env for a copy from another
  # machine and refuse to start it.
  local _al=0
  if [ -f "${LIB}/cluster-versions.sh" ]; then
    # shellcheck source=cluster-versions.sh
    . "${LIB}/cluster-versions.sh"
    cv_address_is_local "${paddr}" || _al=$?
  fi
  if [ "${_al}" = 1 ]; then
    setenv ADDRESS_NOT_LOCAL_OK 1
    info "${paddr} is not an address of this host (NAT?) — recorded ADDRESS_NOT_LOCAL_OK=1 in .env"
  fi
  setenv ETCD_NAME                  "${pname}"
  setenv ETCD_INITIAL_CLUSTER       "${initial}"
  setenv ETCD_INITIAL_CLUSTER_STATE new
  setenv ETCD_HOSTS                 "${ehosts}"
  setenv DB_HOSTS                   "${dhosts}"
  [ -n "${cidr}" ] && setenv PG_ALLOW_CIDR "${cidr}"
  [ -n "$(getenv DB_CONNECT_TIMEOUT)" ] || setenv DB_CONNECT_TIMEOUT 3
}

# =============================================================================
# init
# =============================================================================
# =============================================================================
# The seed's replicator credential — proved by logging in with it
# =============================================================================
# Every replica clones with POSTGRES_REPLICATION_PASSWORD from THIS .env, and the
# role it logs in as was created once, when this node's database was initialised
# (postgres-initdb/05-replication.sh). Nothing has kept the two in step since:
# Patroni adopts the data directory as it is. A mismatch used to surface on the
# joining node, AFTER its database had been discarded, as a clone looping on
# "password authentication failed for user replicator". So it is checked here,
# before anything is written, by doing what the replica will do — a login from the
# Docker network the database is on (ha-probe.sh: why a check is an action).
seed_login_probe() {
  [ -f "${LIB}/ha-probe.sh" ] || step_fail "ha-probe.sh is missing from this bundle" \
    "It makes every network check the wizard runs; without it nothing is checked." \
    "Cure: refresh the bundle once and retry:  ${REPAIR_CMD}"
  # shellcheck source=ha-probe.sh
  . "${LIB}/ha-probe.sh"
  docker inspect -f '{{.State.Running}}' taranac-db 2>/dev/null | grep -qi true || step_fail \
    "this node's database (taranac-db) is not running" \
    "The replication credential is proved by logging in with it as replicator, to the" \
    "\`postgres\` service on the Docker network — which needs it up. Nothing was converted," \
    "and no other machine was contacted." \
    "Cure: start this node first, then re-run this command:" \
    "  ./taranac up -d"
  HA_PROBE_PASSWORD="$(getenv POSTGRES_REPLICATION_PASSWORD)"
  if ha_probe_login postgres 5432; then
    ok "replicator logs in to this node's database with POSTGRES_REPLICATION_PASSWORD and may replicate"
    return 0
  fi
  local -a lines=() cure=()
  local line
  while IFS= read -r line; do lines+=("  | ${line}"); done <<<"${PROBE_DETAIL}"
  if [ "${PROBE_CLASS}" = auth ]; then
    while IFS= read -r line; do cure+=("  ${line}"); done < <(ha_probe_auth_cure)
  else
    while IFS= read -r line; do cure+=("  ${line}"); done \
      < <(ha_probe_cure postgres 5432 "$(ha_probe_docker_subnet)")
  fi
  step_fail "replicator could not log in to this node's database (${PROBE_CLASS})" \
    "${lines[@]}" \
    "Every replica clones with this credential, so no join could succeed. Nothing was" \
    "converted, and no other machine was contacted." \
    "Cure:" "${cure[@]}" \
    "then re-run this command."
}

cmd_init() {
  local cluster="" address="" name="" witness="" witness_name="" cidr="" force="" derived_any=""
  local -a extra_nodes=() extra_names=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --cluster)        cluster="${2:-}"; shift 2 ;;
      --address)        address="${2:-}"; shift 2 ;;
      # --name is, and stays, the name of THIS node — wherever it appears on the
      # line. That is exactly why a per-node name is not spelled --name: a command
      # written today has to mean tomorrow what it means today.
      --name)           name="${2:-}"; shift 2 ;;
      --witness)        split_addr_name "${2:-}" --witness
                        witness="${SPEC_ADDR}"; witness_name="${SPEC_NAME}"; shift 2 ;;
      --node)           split_addr_name "${2:-}" --node
                        extra_nodes+=("${SPEC_ADDR}"); extra_names+=("${SPEC_NAME}"); shift 2 ;;
      --pg-allow-cidr)  cidr="${2:-}"; shift 2 ;;
      --force)          force=1; shift ;;
      --yes|-y)         ASSUME_YES=1; shift ;;
      -h|--help)        usage; exit 0 ;;
      *) fail "unknown option '$1' for 'cluster init'." "Run  ./taranac cluster init --help  for the supported options." ;;
    esac
  done

  require_bundle
  require_intact_images "./taranac cluster init"
  steps 8

  # ── 1 ──────────────────────────────────────────────────────────────────────
  step "checking that this node can still become the seed of a new cluster"
  if [ "$(getenv TARANAC_HA)" = "1" ]; then
    step_fail "this node is already an HA node (TARANAC_HA=1 in .env)" \
      "init converts a STANDALONE node into the seed; it is a one-time operation, and" \
      "re-running it on a live cluster would restart the stack and can force a failover." \
      "Cure: inspect what you have, and grow it with the other two commands:" \
      "  ./taranac cluster status" \
      "  ./taranac cluster add-node --address <addr>"
  fi
  if ! docker volume inspect taranac_pg_data >/dev/null 2>&1; then
    step_fail "the Postgres volume 'taranac_pg_data' does not exist on this host" \
      "init converts an INSTALLED, populated standalone node into the seed — Patroni adopts" \
      "its data directory in place. A host with no data has nothing to seed from." \
      "Cure: install and start this node first, then re-run init:" \
      "  ./install.sh"
  fi
  local replpw; replpw="$(getenv POSTGRES_REPLICATION_PASSWORD)"
  if [ -z "${replpw}" ] || [ "${replpw}" = "__GENERATE__" ]; then
    step_fail "POSTGRES_REPLICATION_PASSWORD is not set in .env" \
      "The 'replicator' role was created with this value when this node's database was" \
      "initialised, and it is the credential every replica logs in with." \
      "The wizard will not mint a new one: the role's password in the database would not" \
      "change with it, and every join would then fail authentication for a reason that" \
      "nothing reports." \
      "Cure: restore the value from your install record into .env — or choose a new one," \
      "put it in .env as POSTGRES_REPLICATION_PASSWORD, and give the role the same value" \
      "(it prompts; the password goes on no command line):" \
      "  docker exec -it taranac-db psql -U taranac -c '\\password replicator'"
  fi
  # …and that it is the RIGHT value: logged in with, not compared with anything.
  seed_login_probe
  # 🔑 A leftover etcd volume is a ring this node used to belong to. Starting a NEW
  # cluster on top of it produces one that comes up already believing in members that
  # do not exist — 1 live of 2 declared is not a majority, so the ring never becomes
  # usable and the failure surfaces much later, when a witness is refused with
  # "unhealthy cluster" and the blame lands on the machine being added. `detach` now
  # clears this, but init cannot assume every predecessor was a clean detach: a node
  # may have been half-torn-down, restored from a backup, or converted before this
  # version existed.
  if docker volume inspect taranac_etcd_data >/dev/null 2>&1; then
    warn "this node still holds etcd state from a previous cluster"
    info "a new ring built on it would inherit that cluster's members and never reach"
    info "quorum. etcd here stores only Raft membership — no application data."
    confirm "Remove the previous etcd state and start a clean ring?" || step_fail \
      "left the previous etcd state in place" \
      "init cannot build a healthy ring on top of it. Remove it yourself and re-run:" \
      "  docker rm -f taranac-etcd && docker volume rm taranac_etcd_data"
    docker rm -f taranac-etcd >/dev/null 2>&1 || true
    docker volume rm taranac_etcd_data >/dev/null 2>&1 || step_fail \
      "could not remove taranac_etcd_data" \
      "Something still uses it. Find it, stop it, and re-run:" \
      "  docker ps -a --filter volume=taranac_etcd_data"
    ok "previous etcd state removed"
  fi
  ok "standalone, populated, and carrying a replication credential — this node can seed a cluster"

  # ── 2 ──────────────────────────────────────────────────────────────────────
  step "collecting the cluster's declared topology"

  # Names are checked HERE, before either branch, because both of them write:
  # the merge path records into an existing manifest and the declaration path
  # builds a new one. Checked against cluster-manifest.py's own rule, so there is
  # one definition of a usable name in the bundle.
  local _n
  if [ -n "${witness_name}" ] && ! valid_node_name "${witness_name}"; then
    step_fail "'${witness_name}' is not a usable node name" \
      "It becomes ETCD_NAME and the Patroni member name: letters, digits, dot, dash" \
      "or underscore, starting with a letter or digit, at most 63 characters." \
      "The form is  --witness <address>=<name>."
  fi
  for _n in ${extra_names[@]+"${extra_names[@]}"}; do
    [ -n "${_n}" ] || continue
    valid_node_name "${_n}" || step_fail "'${_n}' is not a usable node name" \
      "It becomes ETCD_NAME and the Patroni member name: letters, digits, dot, dash" \
      "or underscore, starting with a letter or digit, at most 63 characters." \
      "The form is  --node <address>=<name>."
  done

  local manifest_exists=""
  # Taken before anything below writes the file, so a publication that fails at
  # step 4 can put it back exactly as it was (or remove it, if this run made it).
  manifest_snapshot
  if [ -f "${MANIFEST}" ] && [ -z "${force}" ]; then
    manifest_exists=1
    info "config/cluster.yml already exists — reading the topology from it instead of asking again"
    info "(this is what makes init retryable after an interrupted run; --force starts over)"
    # 🔑 …but a value the operator TYPED beats a file they did not. Reusing the manifest
    # is what makes an interrupted init retryable; silently discarding the arguments of
    # THIS invocation is a different thing entirely. It produced a run that accepted
    # `--witness X --node Y`, declared a one-member ring from a stale file, and then
    # refused itself for having too few members — while both addresses sat unused in
    # the command line above. Seen on the stand after a detach left a one-node manifest.
    # So: merge them in. Addresses already declared are a no-op; new ones are recorded.
    if [ -n "${witness}" ] || [ ${#extra_nodes[@]} -gt 0 ]; then
      local _added=0 _i
      if [ -n "${witness}" ] && ! cm get --address "${witness}" >/dev/null 2>&1; then
        cm add-witness --address "${witness}" ${witness_name:+--name "${witness_name}"} \
          >/dev/null 2>&1 && _added=$((_added + 1))
      fi
      # An index loop, not a value loop: the name given for an address travels
      # with it, and only the index ties the two arrays together.
      for (( _i = 0; _i < ${#extra_nodes[@]}; _i++ )); do
        [ -n "${extra_nodes[$_i]}" ] || continue
        cm get --address "${extra_nodes[$_i]}" >/dev/null 2>&1 && continue
        cm add-node --address "${extra_nodes[$_i]}" ${extra_names[$_i]:+--name "${extra_names[$_i]}"} \
          >/dev/null 2>&1 && _added=$((_added + 1))
      done
      if [ "${_added}" -gt 0 ]; then
        info "…and merging the ${_added} address(es) you gave on THIS command line into it"
      fi
    fi
  elif [ -f "${MANIFEST}" ]; then
    warn "--force: config/cluster.yml will be recreated, DISCARDING any 'skip:' entries you wrote"
  fi

  local -a node_names=() node_addrs=() node_roles=()
  if [ -n "${manifest_exists}" ]; then
    local mout; mout="$(cm show 2>/dev/null)" || step_fail \
      "config/cluster.yml exists but could not be read" \
      "$(cm validate 2>&1)"
    # shellcheck disable=SC1090
    eval "${mout}"
    cluster="${CM_CLUSTER}"; cidr="${CM_PG_ALLOW_CIDR}"
    local n a r
    while IFS=$'\t' read -r n a r; do
      [ -n "${n}" ] || continue
      node_names+=("${n}"); node_addrs+=("${a}"); node_roles+=("${r}")
      [ "${r}" = "primary" ] && { name="${n}"; address="${a}"; }
      [ "${r}" = "witness" ] && witness="${a}"
    done < <(cm list)
    [ -n "${address}" ] || step_fail \
      "config/cluster.yml declares no node with role 'primary'" \
      "The seed must be named in the manifest before it can be converted." \
      "Cure: record this node, then re-run init:" \
      "  ./lib/cluster-manifest.py add-node --address <this host's IP> --role primary"
  else
    hdr "Declaring the cluster"
    printf '%s\n' \
      "  Answer for the WHOLE cluster now, not just this node. Two things depend on it:" \
      "  the etcd ring must be declared complete before the conversion (a member missing" \
      "  from it gets no certificate and can never join), and every node then carries the" \
      "  same node list from day one — nothing has to be rewritten later on a live member." \
      ""
    [ -n "${cluster}" ] || ask cluster "Cluster name (identical on every node)" "$(getenv TARANAC_CLUSTER_NAME || true)"
    cluster="${cluster:-taranac}"
    [ -n "${address}" ] || ask address "This node's address, as the OTHER nodes route to it" "$(getenv NODE_ADDRESS || true)"
    [ -n "${address}" ] || step_fail "no address was given for this node" \
      "Every other node and the witness reach this one by it, and it goes into DB_HOSTS," \
      "the etcd member URL and this node's TLS certificate." \
      "Cure:  ./taranac cluster init --address <this host's IP>"
    valid_address "${address}" || step_fail "'${address}' is not a usable node address" \
      "Give a bare IP or DNS name — no scheme, no port, no path (the tooling appends 5432," \
      "2379 and 2380 itself).  e.g. --address 10.0.0.1"
    [ -n "${witness}" ] || ask witness "Witness address (the 3rd etcd arbiter, a SEPARATE host)" ""
    [ -n "${witness}" ] || step_fail "no witness address was given" \
      "HA needs three etcd voters: both DB nodes plus an arbiter in a separate failure" \
      "domain. With two, a partition has no majority and failover is unsafe — which is why" \
      "ha-join.sh refuses a ring smaller than three." \
      "Cure: pick a third host (it needs ~100MB and docker, nothing else) and re-run:" \
      "  ./taranac cluster init --witness <its address>"
    valid_address "${witness}" || step_fail "'${witness}' is not a usable witness address" \
      "Give a bare IP or DNS name — no scheme and no port."
    if [ ${#extra_nodes[@]} -eq 0 ] && [ -z "${ASSUME_YES}" ] && [ -t 0 ]; then
      local more=""
      while :; do
        ask more "Another node — <address>, or <address>=<name> to choose its name (blank when done)" ""
        [ -n "${more}" ] || break
        split_addr_name "${more}" --node
        [ -z "${SPEC_NAME}" ] || valid_node_name "${SPEC_NAME}" || step_fail \
          "'${SPEC_NAME}' is not a usable node name" \
          "Letters, digits, dot, dash or underscore, starting with a letter or digit."
        extra_nodes+=("${SPEC_ADDR}"); extra_names+=("${SPEC_NAME}")
        more=""
      done
    fi

    name="${name:-${cluster}-node-1}"
    node_names+=("${name}");    node_addrs+=("${address}"); node_roles+=("primary")
    node_names+=("${witness_name:-witness}"); node_addrs+=("${witness}"); node_roles+=("witness")

    # Derived names are handed out from the first FREE {cluster}-node-N, not from
    # the position in the argument list. Positional numbering would hand a name
    # to an unnamed node that an explicit `--node X=taranac-node-2` had already
    # taken — two members answering to one name, which is a ring that cannot
    # form. HAL_DERIVED_ANY records whether we invented any name at all, because
    # an operator who did not choose one is entitled to know that the choice is
    # effectively permanent.
    local extra _i _cand _taken _x
    for (( _i = 0; _i < ${#extra_nodes[@]}; _i++ )); do
      extra="${extra_nodes[$_i]}"
      valid_address "${extra}" || step_fail "'${extra}' is not a usable node address" \
        "Give a bare IP or DNS name — no scheme and no port; add =<name> to choose its name."
      if [ -n "${extra_names[$_i]}" ]; then
        node_names+=("${extra_names[$_i]}")
      else
        local _n=2
        while :; do
          _cand="${cluster}-node-${_n}"; _taken=""
          for _x in ${node_names[@]+"${node_names[@]}"} ${extra_names[@]+"${extra_names[@]}"}; do
            [ "${_x}" = "${_cand}" ] && { _taken=1; break; }
          done
          [ -z "${_taken}" ] && break
          _n=$((_n + 1))
        done
        node_names+=("${_cand}"); derived_any=1
      fi
      node_addrs+=("${extra}"); node_roles+=("replica")
    done

    # Two members answering to one name is not a naming problem, it is a cluster
    # that never forms — etcd rejects the duplicate and Patroni cannot tell the
    # two apart. Caught here, while it is still one edit to the command line.
    local _a _b
    for _a in "${!node_names[@]}"; do
      for _b in "${!node_names[@]}"; do
        [ "${_a}" -lt "${_b}" ] || continue
        [ "${node_names[$_a]}" = "${node_names[$_b]}" ] && step_fail \
          "two nodes are given the same name '${node_names[$_a]}'" \
          "${node_addrs[$_a]} and ${node_addrs[$_b]} would both answer to it. A node's name" \
          "becomes its ETCD_NAME and its Patroni member name, and both must be unique in the" \
          "ring — a duplicate is refused by etcd and the cluster never forms." \
          "Cure: give each machine its own name:" \
          "  --node ${node_addrs[$_b]}=<name>"
      done
    done

    if [ -z "${cidr}" ]; then
      cidr="$(derive_pg_allow_cidr ${node_addrs[@]+"${node_addrs[@]}"})"
      [ -z "${cidr}" ] || info "PG_ALLOW_CIDR derived from the declared addresses: ${cidr}"
    fi
  fi
  ok "${#node_names[@]} node(s) declared for cluster '${cluster}'"

  # Every declared address must be inside PG_ALLOW_CIDR, or that node's
  # replication login is refused by pg_hba after the TCP handshake — i.e. it looks
  # fine until the failover that needs it. Catch it here, while it is one edit.
  local i
  for i in "${!node_addrs[@]}"; do
    [ "${node_roles[$i]}" = "witness" ] && continue   # the witness runs no Postgres
    cidr_covers "${node_addrs[$i]}" "${cidr}" || step_fail \
      "PG_ALLOW_CIDR (${cidr}) does not cover ${node_names[$i]} (${node_addrs[$i]})" \
      "PG_ALLOW_CIDR becomes this cluster's pg_hba scope. A node outside it can open a TCP" \
      "connection to 5432 and still be refused at authentication — nothing looks broken" \
      "until replication is needed." \
      "Cure: widen it to cover every declared node, e.g." \
      "  ./taranac cluster init --pg-allow-cidr ${cidr},$(derive_pg_allow_cidr "${node_addrs[$i]}")"
  done

  # ── 3 ──────────────────────────────────────────────────────────────────────
  step "showing the plan before anything is written"
  local etcd_initial="" etcd_hosts="" db_hosts=""
  for i in "${!node_names[@]}"; do
    etcd_initial="${etcd_initial:+${etcd_initial},}${node_names[$i]}=https://${node_addrs[$i]}:2380"
    etcd_hosts="${etcd_hosts:+${etcd_hosts},}${node_addrs[$i]}:2379"
    [ "${node_roles[$i]}" = "witness" ] || db_hosts="${db_hosts:+${db_hosts},}${node_addrs[$i]}:5432"
  done
  printf '\n'
  printf '  cluster:         %s\n' "${cluster}"
  printf '  this node:       %s (%s) — becomes the primary\n' "${name}" "${address}"
  for i in "${!node_names[@]}"; do
    [ "${node_roles[$i]}" = "primary" ] && continue
    printf '  declared:        %s (%s) — %s\n' "${node_names[$i]}" "${node_addrs[$i]}" "${node_roles[$i]}"
  done
  printf '  pg_allow_cidr:   %s\n' "${cidr:-(unset -> 0.0.0.0/0, the postgres-ha default)}"
  printf '  etcd ring:       %s\n' "${etcd_initial}"
  printf '\n'
  printf '  This will: write config/cluster.yml, write the cluster block into .env, and run\n'
  printf '  ha-convert.sh --prepare (which generates the etcd CA and every member'\''s leaf).\n'
  printf '  It does NOT convert the database — that happens in add-witness, once the witness\n'
  printf '  is a live etcd member. The stack keeps running standalone until then.\n\n'
  # Said only when we invented a name, and said plainly: there is no rename. The
  # name reaches the manifest, .env, ETCD_NAME, the ring, the certificate SANs,
  # the roster row, Patroni and every diagnostic, and the supported way to change
  # it is to rebuild that machine. An operator who is about to accept a name they
  # did not choose should know that now, not the first time a bundle calls their
  # host something they do not recognise.
  if [ -n "${derived_any}" ]; then
    printf '  A node cannot be renamed afterwards — the name is written into the etcd ring, the\n'
    printf '  certificates and every node'"'"'s .env, so changing it means rebuilding that machine.\n'
    printf '  The names above that you did not choose were derived. To choose them instead, re-run\n'
    printf '  with  --node <address>=<name>  (and  --witness <address>=<name>).\n\n'
  fi
  confirm "Proceed?"
  ok "confirmed"

  # ── 4 ──────────────────────────────────────────────────────────────────────
  step "writing the manifest config/cluster.yml"
  if [ -n "${manifest_exists}" ]; then
    ok "already written by an earlier run — left exactly as it is (including your skip: entries)"
  else
    # Built in a temp file and moved into place only once every entry validated:
    # a half-written source of truth is worse than none, and cluster-manifest.py's
    # own validators are the single definition of a usable name/address.
    local tmp; tmp="$(mktemp -d)"
    local out rc
    # An ARRAY, not ${cidr:+--pg-allow-cidr "$cidr"}: quotes produced by a
    # parameter expansion are not removed afterwards, so that idiom would hand
    # the helper a value with literal double quotes around it.
    local -a cidr_opt=(); [ -n "${cidr}" ] && cidr_opt=(--pg-allow-cidr "${cidr}")
    out="$(python3 "${CM}" init --file "${tmp}/cluster.yml" --cluster "${cluster}" \
            --address "${address}" --name "${name}" ${cidr_opt[@]+"${cidr_opt[@]}"} 2>&1)"; rc=$?
    [ ${rc} -eq 0 ] || { rm -rf "${tmp}"; step_fail "the manifest could not be created" "${out}"; }
    for i in "${!node_names[@]}"; do
      [ "${node_roles[$i]}" = "primary" ] && continue
      local verb="add-node"; [ "${node_roles[$i]}" = "witness" ] && verb="add-witness"
      out="$(python3 "${CM}" "${verb}" --file "${tmp}/cluster.yml" \
              --address "${node_addrs[$i]}" --name "${node_names[$i]}" 2>&1)"; rc=$?
      [ ${rc} -eq 0 ] || { rm -rf "${tmp}"; step_fail \
        "the manifest refused ${node_names[$i]} (${node_addrs[$i]})" "${out}"; }
    done
    out="$(python3 "${CM}" validate --file "${tmp}/cluster.yml" 2>&1)"; rc=$?
    [ ${rc} -eq 0 ] || { rm -rf "${tmp}"; step_fail "the manifest we generated does not validate" "${out}"; }
    mkdir -p "${HERE}/config"
    mv -f "${tmp}/cluster.yml" "${MANIFEST}" || { rm -rf "${tmp}"; step_fail \
      "config/cluster.yml could not be written" \
      "Cure: the bundle directory must be writable by you:" \
      "  sudo chown -R \$(id -u):\$(id -g) ${HERE}/config"; }
    rm -rf "${tmp}"
    ok "$(cm validate 2>&1)"
  fi
  # Both branches publish, including the "already written" one: a previous run may
  # have created the file and failed to publish it (the api was down, the operator
  # hit Ctrl-C), and init is the retryable command. Publishing is idempotent — the
  # api answers "already matches" and writes nothing. Fatal, and before .env or the
  # convert: a cluster whose description never reached the replicated store is one
  # every later node would rebuild without.
  publish_or_stop "the conversion"

  # ── 5 ──────────────────────────────────────────────────────────────────────
  step "writing the cluster-wide block into .env"
  write_env_topology "${cluster}" "${name}" "${address}" "${cidr}" "${etcd_initial}" "${etcd_hosts}" "${db_hosts}"
  ok "DB_HOSTS, ETCD_HOSTS, ETCD_INITIAL_CLUSTER, TARANAC_CLUSTER_NAME and this node's identity are set"

  # ── 6 ──────────────────────────────────────────────────────────────────────
  step "reading the .env block back and checking it is what the convert requires"
  local k
  for k in TARANAC_CLUSTER_NAME DB_HOSTS ETCD_HOSTS ETCD_INITIAL_CLUSTER POSTGRES_REPLICATION_PASSWORD; do
    [ -n "$(getenv "${k}")" ] || step_fail "${k} did not survive the write to .env" \
      "ha-convert refuses without it, so the next step would stop anyway." \
      "Cure: check the file for a stray duplicate of that key:" \
      "  grep -n '^${k}=' .env"
  done
  local mcount; mcount="$(getenv ETCD_INITIAL_CLUSTER | tr ',' '\n' | grep -c '=')"
  [ "${mcount}" -ge 3 ] || step_fail "the declared etcd ring has ${mcount} member(s); HA requires at least 3" \
    "A cluster needs its database nodes plus an arbiter in a separate failure domain —" \
    "with fewer, a partition has no majority and failover is unsafe." \
    "Cure: name the missing members. They are MERGED into the existing manifest, so your" \
    "'skip:' entries survive and --force is not needed:" \
    "  ./taranac cluster init --witness <addr> --node <addr>" \
    "(--force starts the declaration over and DISCARDS the skip: section — only for that.)"
  ok "the ring declares ${mcount} etcd members; every value the convert reads is present"

  # ── 7 ──────────────────────────────────────────────────────────────────────
  step "running ha-convert.sh --prepare (etcd CA + a leaf for every member)"
  [ -f "${CONVERT}" ] || step_fail "ha-convert.sh is missing from the bundle" \
    "Cure: refresh the bundle once and retry:  ${REPAIR_CMD}"
  TARANAC_WIZARD=1 bash "${CONVERT}" --prepare --node-name "${name}" --node-address "${address}" || step_fail \
    "ha-convert.sh --prepare did not complete" \
    "Nothing was converted — the stack is still standalone and this is retryable." \
    "Read the message above, fix the cause, then run the same command again:" \
    "  ./taranac cluster init"

  # ── 8 ──────────────────────────────────────────────────────────────────────
  step "verifying what --prepare was supposed to produce"
  [ -s "${CA_DIR}/ca.crt" ] || step_fail "no etcd CA at config/etcd-ca/ca.crt" \
    "Cure: re-run  ./taranac cluster init  and read ha-convert's output."
  [ -s "${TLS_DIR}/etcd-server.crt" ] || step_fail "this node got no etcd leaf (config/etcd-tls/etcd-server.crt)" \
    "Cure: re-run  ./taranac cluster init  and read ha-convert's output."
  [ "$(getenv ETCD_CLIENT_SCHEME)" = "https" ] || step_fail "ETCD_CLIENT_SCHEME is not https in .env" \
    "--prepare sets it; without it the ring would form plaintext and no member would match." \
    "Cure: re-run  ./taranac cluster init."
  local witness_name="" leaf=""
  for i in "${!node_roles[@]}"; do
    [ "${node_roles[$i]}" = "witness" ] && witness_name="${node_names[$i]}"
  done
  leaf="${SECRETS_DIR}/etcd/${witness_name}"
  [ -s "${leaf}/etcd-server.crt" ] || step_fail \
    "no pre-issued etcd leaf for the witness '${witness_name}' (${leaf}/etcd-server.crt)" \
    "--prepare issues one leaf per member of ETCD_INITIAL_CLUSTER. A witness with no leaf" \
    "cannot join an https ring, and the convert would then have nothing to reach quorum with." \
    "Cure: confirm the witness is named in the ring, then re-run init:" \
    "  grep '^ETCD_INITIAL_CLUSTER=' .env"
  ok "CA, this node's leaf, and a leaf for every declared member are in place"

  hdr "init is complete — and the conversion is deliberately NOT."
  printf '%s\n' \
    "" \
    "  The database is still standalone and still serving. Nothing failed: securing etcd" \
    "  is a chicken-and-egg, and this is the half that can be done alone." \
    "" \
    "  The witness must be a LIVE etcd member before the conversion can prune the ring —" \
    "  otherwise this node would strand as a 1-member cluster the witness could never" \
    "  join. But the witness needs a certificate signed by the CA that was created only" \
    "  a moment ago. So the next command carries the witness its identity, brings it up," \
    "  and only then converts this node:" \
    "" \
    "      ./taranac cluster add-witness --address ${witness:-<witness address>}" \
    "" \
    "  Until then, do NOT run './taranac up -d' on this node: .env now declares the" \
    "  cluster, so the tooling would start the HA overlay on a node that has not been" \
    "  converted yet." \
    ""
}

# =============================================================================
# add-witness
# =============================================================================
cmd_add_witness() {
  local address="" name="" port=9443 timeout=1800
  REINSTALL=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --address)  address="${2:-}"; shift 2 ;;
      --name)     name="${2:-}"; shift 2 ;;
      --port)     port="${2:-}"; shift 2 ;;
      --timeout)  timeout="${2:-}"; shift 2 ;;
      --reinstall) REINSTALL=1; shift ;;
      --wait-seconds) WAIT_SECONDS="${2:-}"; shift 2 ;;
      --yes|-y)   ASSUME_YES=1; shift ;;
      -h|--help)  usage; exit 0 ;;
      *) fail "unknown option '$1' for 'cluster add-witness'." "Run  ./taranac cluster add-witness --help." ;;
    esac
  done
  [ -n "${address}" ] || fail \
    "missing --address for 'cluster add-witness'." \
    "Give the witness host's routable address — a SEPARATE failure domain from the DB nodes:" \
    "  ./taranac cluster add-witness --address 10.0.0.3"

  require_bundle
  require_intact_images "./taranac cluster add-witness --address ${address}"
  require_seed
  steps 7

  local converted=""; [ "$(getenv TARANAC_HA)" = "1" ] && converted=1
  # Only on a cluster that exists: before the conversion there is no ring to hold it.
  [ -z "${converted}" ] || { topology_lock add-witness; rotation_guard add-witness; }
  WITNESS_ALREADY=""

  # ── Not converted: is this data still the standalone's? ─────────────────────
  # TARANAC_HA=1 is written the moment Patroni is handed the data. A conversion by an
  # EARLIER version died after that and before the marker, and running the convert
  # again over Patroni's data would be a second adoption. Asked of the data itself
  # (cluster-versions.sh: patroni_has_run) — never of "is taranac-db running": the
  # Patroni container has the same name.
  if [ -z "${converted}" ]; then
    [ -f "${LIB}/cluster-versions.sh" ] || fail \
      "cluster-versions.sh is missing from this bundle — it answers whether Patroni has run on this data." \
      "Nothing was changed. Put it back from the bundle this node was installed from, then run the same command again."
    # shellcheck source=cluster-versions.sh
    type patroni_has_run >/dev/null 2>&1 || . "${LIB}/cluster-versions.sh"
    patroni_has_run "${ENV_FILE}" >/dev/null
    local -a ev=() ways=()
    mapfile -t ev < <(patroni_has_run_evidence)
    # The marker is printed with a leading newline: a .env whose last line has none
    # would otherwise glue it to that line.
    ways=("Forward — finish the conversion:" \
          "  printf '\\nTARANAC_HA=1\\n' >> .env" \
          "  ./taranac up -d" \
          "  ./taranac cluster add-witness --address ${address}" \
          "Back — to a standalone server (this node keeps its data):" \
          "  printf '\\nTARANAC_HA=1\\n' >> .env" \
          "  ./ha-deconvert.sh --force --confirm NO-OTHER-NODES" \
          "  then on the witness host:  ./witness-join.sh --leave --confirm NOT-A-MEMBER")
    case "${PHR_VERDICT}" in
      unknown)
        fail "cannot tell whether Patroni has already run on this node's data" \
          "${ev[@]}" \
          "Nothing was changed. Once it can be looked at, run the same command again:" \
          "  ./taranac cluster add-witness --address ${address}" ;;
      undated)
        fail "this node's data carries a file Patroni writes, and it cannot be dated against this cluster" \
          "Nothing was changed." \
          "${ev[@]}" "${ways[@]}" ;;
      yes)
        fail "Patroni has already run on this node's data, but TARANAC_HA=1 is missing from .env" \
          "An earlier version's conversion failed after Patroni took the data; converting it again" \
          "would adopt it a second time. Nothing was changed." \
          "${ev[@]}" "${ways[@]}" ;;
    esac
  fi

  # ── 1 ──────────────────────────────────────────────────────────────────────
  step "recording the witness in config/cluster.yml"
  NODE_NAME=""; NODE_ROLE=""
  local -a name_opt=(); [ -n "${name}" ] && name_opt=(--name "${name}")
  REQUESTED_NAME="${name}"
  record_in_manifest add-witness "${address}" ${name_opt[@]+"${name_opt[@]}"}
  local witness_name="${NODE_NAME}"

  # ── 2 ──────────────────────────────────────────────────────────────────────
  step "checking that init has produced everything the witness needs"
  [ -s "${CA_DIR}/ca.crt" ] || step_fail "no etcd CA at config/etcd-ca/ca.crt" \
    "The witness's certificate is signed by it, so there is nothing to join with." \
    "Cure:  ./taranac cluster init"
  case ",$(getenv ETCD_INITIAL_CLUSTER)," in
    *"=https://${address}:2380,"*) ok "the witness is named in the declared etcd ring" ;;
    *)
      # 🔑 The manifest is the declaration; ETCD_INITIAL_CLUSTER is this node's copy of
      # it. When the manifest DOES name this address and the .env does not, the two have
      # simply drifted — an eviction pruned the .env, or an earlier attempt left it half
      # written — and the fix is to restore the line, not to re-declare the cluster.
      #
      # Sending an operator to `init --force` here was actively dangerous: init is the
      # standalone-to-seed conversion, refuses on a node already marked TARANAC_HA=1, and
      # recreates the manifest, DISCARDING the operator's skip: entries. It answered a
      # bookkeeping mismatch with "start the cluster over". Seen on the stand.
      if cm get --address "${address}" >/dev/null 2>&1; then
        local declared_name; declared_name="$(cm get --address "${address}" 2>/dev/null | sed -n "s/^CM_NAME=//p" | tr -d "'")"
        info "the manifest declares ${address} but this node's .env does not — restoring it"
        local ring; ring="$(getenv ETCD_INITIAL_CLUSTER)"
        setenv ETCD_INITIAL_CLUSTER "${ring:+${ring},}${declared_name:-witness}=https://${address}:2380"
        local ehosts; ehosts="$(getenv ETCD_HOSTS)"
        case ",${ehosts}," in
          *",${address}:2379,"*) : ;;
          *) setenv ETCD_HOSTS "${ehosts:+${ehosts},}${address}:2379" ;;
        esac
        ok "the witness is named in the declared etcd ring"
      else
        step_fail "${address} is in neither the declared etcd ring nor config/cluster.yml" \
          "Nothing on this node knows about that address, so there is nothing to add it as." \
          "Cure — declare it first, then run this command again:" \
          "  ./lib/cluster-manifest.py add-witness --address ${address}"
      fi
      ;;
  esac

  # Before the conversion this node is still the standalone that seeds the cluster:
  # prove its replication credential now, while nothing — the witness included —
  # has been touched. A converted node was proved by init and has replicas since.
  # A conversion that stopped part-way may have left the standalone down, and the
  # wrapper refuses `up` on a half-way node; Patroni has not run on this data (asked
  # above), so it is started here exactly as it was, on the base compose.
  if [ -z "${converted}" ]; then
    if ! docker inspect -f '{{.State.Running}}' taranac-db 2>/dev/null | grep -qi true; then
      info "starting this node's standalone stack as it was — the conversion has not happened"
      docker compose --env-file "${ENV_FILE}" -f "${HERE}/docker-compose.yml" up -d || step_fail \
        "this node's standalone stack did not start" \
        "Nothing was converted, and no other machine was contacted." \
        "Cure: read the error above, then run the same command again:" \
        "  ./taranac cluster add-witness --address ${address}" \
        "Or give up on the cluster and run this node standalone again:" \
        "  ./ha-deconvert.sh --abandon"
      wait_until "${WAIT_SECONDS}" is_local_primary || step_fail \
        "this node's standalone database did not accept writes within ${WAIT_SECONDS}s" \
        "Nothing was converted. Cure: find out why, then run the same command again:" \
        "  docker logs --tail 80 taranac-db" \
        "  ./taranac cluster add-witness --address ${address}"
      ok "the standalone stack is up again"
    fi
    seed_login_probe
  fi

  # ── 3 ──────────────────────────────────────────────────────────────────────
  step "checking whether ${witness_name} is already a live etcd member"
  local already="" voting=""
  if etcd_running && etcd_members | grep -qF -- "//${address}:2380"; then
    already=1
    # A started member with a client URL that is not a learner VOTES: its join is
    # complete. A re-run after an interruption (an ssh drop during the long pull of the
    # conversion) must not ask for the witness's side again — that side is done, and
    # repeating it on the witness host was how a voting arbiter got its state wiped.
    if etcd_members | awk -F'\t' -v p="//${address}:2380" 'index($2, p) && $3 != "" && $4 == "false" { f = 1 } END { exit !f }'; then
      voting=1
      ok "${witness_name} is already a VOTING member of the ring — its side of the join is done"
    else
      ok "${witness_name} is already a member of the ring — the broker will re-issue only what it asks for"
    fi
  else
    ok "not a member yet (expected: on a first run this node's etcd is not even running)"
  fi

  # ── Bootstrap the ring at THREE declared members ─────────────────────────
  # 🔑 Three, not "all" and not "the two that are up" — both extremes fail, in
  # opposite ways, and this is the only size that works:
  #
  #   all declared (4+)  etcd elects a leader by a MAJORITY OF THE DECLARED members.
  #                      At convert time exactly two machines exist — this seed and
  #                      the witness — and 2 of 4 is not a majority, so both sit
  #                      exchanging pre-votes forever and the convert hangs with
  #                      nothing wrong on either box.
  #   only the two up    ha-convert refuses a declared ring under three: a two-member
  #                      ring cannot survive losing either member, so a cluster that
  #                      ended up that way would have no failover at all.
  #   THREE              2 of 3 IS a majority → the ring forms with seed + witness,
  #                      and ha-convert then prunes the third (not-yet-started) member
  #                      itself. Each remaining node re-adds itself to the LIVE ring
  #                      when it joins. This is the shape the convert was built for.
  #
  # Nothing is lost by trimming: `--prepare` has already issued a certificate to every
  # declared member, and the manifest keeps the operator's full declaration.
  local full_ring seed_addr keep_two rest trimmed
  full_ring="$(getenv ETCD_INITIAL_CLUSTER)"
  seed_addr="$(getenv NODE_ADDRESS)"
  keep_two="$(printf '%s' "${full_ring}" | tr ',' '\n' \
               | grep -E "=https?://(${seed_addr}|${address}):2380$" | paste -sd, -)"
  rest="$(printf '%s' "${full_ring}" | tr ',' '\n' \
           | grep -vE "=https?://(${seed_addr}|${address}):2380$" | head -1)"
  trimmed="${keep_two}${rest:+,${rest}}"
  if [ -n "${keep_two}" ] && [ -n "${rest}" ] && [ "${trimmed}" != "${full_ring}" ]; then
    setenv ETCD_INITIAL_CLUSTER "${trimmed}"
    info "bootstrapping the ring at three declared members (this node, the witness and"
    info "one more) — etcd needs a MAJORITY of the DECLARED members to elect a leader,"
    info "and only two machines exist yet. The rest join the live ring as they are added."
  fi

  # ── 4 ──────────────────────────────────────────────────────────────────────
  if [ -n "${voting}" ]; then
    step "skipping the join channel — ${witness_name} already votes"
    ok "nothing to run on ${address}: the witness joined in an earlier run of this command"
  else
  step "opening the one-shot join channel for ${witness_name} (${address})"
  [ -f "${BROKER}" ] || step_fail "cluster-broker.py is missing from the bundle" \
    "Cure: refresh the bundle once and retry:  ${REPAIR_CMD}"
  # A LOCAL one-shot secret, deliberately NOT './taranac cluster join-token'. A join
  # token is a roster-and-licence artifact for a Taranac NODE: outstanding tokens
  # count against max_nodes, and the token is only cleared when the joining node
  # calls `cluster register`. A witness runs etcd alone — no api, no roster row,
  # nothing to redeem with — so a join token issued here would sit pending forever
  # and permanently consume one licensed node slot.
  need_cmd openssl
  local token; token="$(openssl rand -hex 24)"
  [ -n "${token}" ] || step_fail "could not generate the channel secret" \
    "Cure: check that openssl works on this host:  openssl rand -hex 24"
  info "the broker prints the exact command to run on the witness host, with its own"
  info "certificate fingerprint — compare it there before pasting."
  WITNESS_REPORT="$(mktemp)"
  if ! python3 "${BROKER}" --token="${token}" --node-name "${witness_name}" \
      --node-address "${address}" --role witness --port "${port}" --timeout "${timeout}" \
      --env-file "${ENV_FILE}" --wizard --report-file "${WITNESS_REPORT}"; then
    # With --reinstall this run took the witness out of the ring at step 2 — that is
    # not "nothing changed", and evicted_state (appended by step_fail) says what is.
    [ -z "${EVICTED_ADDR}" ] || step_fail "${witness_name} did not complete its side of the join" \
      "The witness host's console names the step it stopped at and why. The channel is closed."
    step_fail "${witness_name} did not complete its side of the join" \
      "Nothing was changed on this node, and the channel is closed. A fresh secret is" \
      "issued every time, so simply run the command again once the cause is fixed:" \
      "  ./taranac cluster add-witness --address ${address}"
  fi
  EVICTED_ADDR=""   # back in the ring
  ok "${witness_name} reported a completed join"
  fi

  # ── 5 ──────────────────────────────────────────────────────────────────────
  if [ -n "${converted}" ]; then
    step "skipping the conversion — this node is already an HA node"
    ok "TARANAC_HA=1: the cluster exists, so the witness joins the running ring instead"
  else
    step "converting this node into the cluster's primary (ha-convert.sh --continue)"
    info "this is the half that could not run before: the witness is up, so the ring can"
    info "form quorum, drop the members that have not started yet, and promote this node."
    local crc=0
    TARANAC_WIZARD=1 bash "${CONVERT}" --continue || crc=$?
    if [ "${crc}" -eq 3 ]; then
      step_fail "the database is converted and this node is the primary, but services did not become healthy" \
        "TARANAC_HA=1 is set: this node's database is Patroni's from here on." \
        "Find out why (the message above names what did not start):" \
        "  ./taranac logs --tail 80 api" \
        "Forward — once the cause is fixed:" \
        "  ./taranac up -d" \
        "  ./taranac cluster add-witness --address ${address}" \
        "Back — to a standalone server (this node keeps its data):" \
        "  ./ha-deconvert.sh" \
        "  then on the witness host:  ./witness-join.sh --leave --confirm NOT-A-MEMBER"
    elif [ "${crc}" -ne 0 ] && [ "$(getenv TARANAC_HA)" = "1" ]; then
      step_fail "ha-convert.sh --continue did not complete — and this node's database is Patroni's now" \
        "TARANAC_HA=1 was set when Patroni was handed the data; the message above says what" \
        "happened after that." \
        "Forward — once the cause is fixed:" \
        "  ./taranac up -d" \
        "  ./taranac cluster add-witness --address ${address}" \
        "Back — to a standalone server (this node keeps its data):" \
        "  ./ha-deconvert.sh --force --confirm NO-OTHER-NODES" \
        "  then on the witness host:  ./witness-join.sh --leave --confirm NOT-A-MEMBER"
    elif [ "${crc}" -ne 0 ]; then
      step_fail "ha-convert.sh --continue did not complete" \
        "Patroni was not handed the data (TARANAC_HA=1 is not set), so the operation stays" \
        "retryable — read the message above, fix the cause, and run the same command again:" \
        "  ./taranac cluster add-witness --address ${address}"
    fi
    ok "ha-convert reported a completed conversion"
  fi

  # ── 6 ──────────────────────────────────────────────────────────────────────
  if [ -n "${converted}" ]; then
    # A cluster that existed before this command may have failed over since: any
    # leader will do, and Patroni is the one that says who it is.
    step "verifying that the cluster has a leader"
    local leader=""
    wait_until "${WAIT_SECONDS}" eval 'leader="$(patroni_leader_name)"; [ -n "${leader}" ]' || step_fail \
      "Patroni reported no leader within ${WAIT_SECONDS}s" \
      "Cure: the usual cause is that etcd has no quorum. Check both:" \
      "  docker exec taranac-etcd etcdctl endpoint health --cluster" \
      "  ./taranac logs --tail 80 postgres"
    ok "Patroni reports '${leader}' as the cluster's leader"
  else
  step "verifying that this node is the cluster's primary"
  wait_until "${WAIT_SECONDS}" is_local_primary || step_fail \
    "this node did not report itself as the primary within ${WAIT_SECONDS}s" \
    "'not pg_is_in_recovery()' is the only answer that proves it — a running container is not." \
    "Cure: the usual cause is that etcd has no quorum. Check both:" \
    "  docker exec taranac-etcd etcdctl endpoint health --cluster" \
    "  ./taranac logs --tail 80 postgres"
  ok "the local Postgres reports it is the primary (not in recovery)"
  fi

  # ── 7 ──────────────────────────────────────────────────────────────────────
  step "verifying that ${witness_name} is a VOTING member of the etcd ring"
  wait_until "${WAIT_SECONDS}" is_voting_member "${address}" || step_fail \
    "${witness_name} (${address}) is not a voting member of the ring after ${WAIT_SECONDS}s" \
    "A member that is present but not voting (a learner) or absent altogether does not count" \
    "toward quorum, so the cluster would still be one failure away from being unable to" \
    "elect a leader — which is the entire reason the witness exists." \
    "Cure: inspect the ring and the witness's own etcd:" \
    "  docker exec taranac-etcd etcdctl member list -w table" \
    "  on the witness:  docker compose -f docker-compose.witness.yml logs --tail 80"
  local members voting client_url
  members="$(etcd_members)"
  voting="$(printf '%s\n' "${members}" | grep -cv "$(printf '\ttrue')$")"
  client_url="$(printf '%s\n' "${members}" | grep -F -- "//${address}:2380" | cut -f3)"
  [ -n "${client_url}" ] || step_fail \
    "${witness_name} is in the ring but has never advertised a client URL" \
    "etcd shows that as an 'unstarted' member: it is declared, not running. A convert that" \
    "pruned around it would leave this node a 1-member cluster the witness could never join." \
    "Cure: start the witness and re-run:" \
    "  on the witness:  docker compose --env-file .env -f docker-compose.witness.yml up -d"
  ok "${witness_name} is a live voting member (client URL ${client_url}); the ring has ${voting} voter(s)"

  # The ring takes writes now: both founding members' versions go into the records
  # the update order reads, or a fresh cluster's status shows "—" for each of them.
  # This node's is its own; the witness's is the version it reported when it joined.
  record_joined_version "$(getenv NODE_ADDRESS)" "$(getenv TARANAC_NODE_NAME)"
  local wver=""
  [ -s "${WITNESS_REPORT:-}" ] && wver="$(sed -n 's/^version=//p' "${WITNESS_REPORT}" | head -1)"
  rm -f "${WITNESS_REPORT:-}"
  if [ -n "${wver}" ]; then
    record_joined_version "${address}" "${witness_name}" "${wver}" witness
  else
    # No report: the witness's side ran in an earlier run of this command. Its version
    # is not known here, and a record is a first-person statement — so the witness
    # writes its own, unless it already has one. With --no-restart, as the broker prints
    # a witness's update: a witness with no record is not "already on V", so its update
    # runs, refreshes the files and writes the record. (A DB node is told
    # `update --version V` without it: already on V, that restarts nothing.)
    local wename
    wename="$(etcd_member_ids 2>/dev/null | awk -F'\t' -v a="${address}" 'index($3, "//" a ":") { print $2; exit }')"
    if [ -z "$(docker exec taranac-etcd etcdctl get --print-value-only "/taranac/update/members/${wename:-${witness_name}}" 2>/dev/null)" ]; then
      warn "the witness joined in an earlier run and has no version record; on the witness run"
      info "  ./taranac update --version $(getenv TARANAC_VERSION) --no-restart"
      info "(it records its own)"
    fi
  fi
  publish_deferred_manifest

  if [ -n "${WITNESS_ALREADY}" ]; then
    hdr "Nothing was added: ${witness_name} (${address}) is already the voting witness; the primary and the ring are verified."
    return 0
  fi
  hdr "The cluster is up: one primary and a witness arbiter."
  printf '%s\n' \
    "" \
    "  Add each remaining Taranac node — one command per node, from HERE:" \
    "" \
    "      ./taranac cluster add-node --address <that node's address>" \
    "" \
    "  Each one runs a preflight against every existing member first, so a node is never" \
    "  added to a cluster that does not already agree with itself." \
    ""
}

# =============================================================================
# add-node
# =============================================================================
cmd_add_node() {
  local address="" name="" port=9443 timeout=1800 ttl=60
  REINSTALL=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --address)      address="${2:-}"; shift 2 ;;
      --name)         name="${2:-}"; shift 2 ;;
      --port)         port="${2:-}"; shift 2 ;;
      --timeout)      timeout="${2:-}"; shift 2 ;;
      --ttl-minutes)  ttl="${2:-}"; shift 2 ;;
      --reinstall)    REINSTALL=1; shift ;;
      --wait-seconds) WAIT_SECONDS="${2:-}"; shift 2 ;;
      --yes|-y)       ASSUME_YES=1; shift ;;
      -h|--help)      usage; exit 0 ;;
      *) fail "unknown option '$1' for 'cluster add-node'." "Run  ./taranac cluster add-node --help." ;;
    esac
  done
  [ -n "${address}" ] || fail \
    "missing --address for 'cluster add-node'." \
    "Give the address the OTHER nodes route to — it becomes this node's DB_HOSTS entry," \
    "its etcd member URL and the SAN of its certificate:" \
    "  ./taranac cluster add-node --address 10.0.0.2"

  require_bundle
  require_intact_images "./taranac cluster add-node --address ${address}"
  # Converted BEFORE seed, deliberately: on a node that never ran init both are
  # true, and "there is no cluster yet, here is the order" is the answer that
  # actually helps. "This node holds no CA" is the right answer only for someone
  # who does have a cluster and is standing on the wrong node.
  require_converted
  require_seed
  topology_lock add-node
  rotation_guard add-node
  steps 9

  # ── 1 ──────────────────────────────────────────────────────────────────────
  step "validating the address and this node's ability to grow the cluster"
  valid_address "${address}" || step_fail "'${address}' is not a usable node address" \
    "Give a bare IP or DNS name — no scheme, no port, no path (the tooling appends 5432," \
    "2379 and 2380 itself).  e.g. --address 10.0.0.2"
  etcd_running || step_fail "the local etcd container is not running" \
    "Growing the cluster means admitting a new member to the ring, and the ring cannot be" \
    "read — let alone changed — from here without it." \
    "Cure:  ./taranac up -d etcd  then  ./taranac cluster status"
  # BEFORE the sweeps, not with the recording step — both sweeps read the manifest
  # to decide what is a leftover, and on a node that has none they would see "nothing
  # is declared" and strip every declaration out of this node's .env. Restoring the
  # cluster's copy first is what makes those sweeps answer the question they mean.
  ensure_manifest
  # Both sweeps, called from HERE rather than one from inside the other: the first
  # returns early when there is nothing marked pending, which silently skipped the
  # second. Two independent leftovers, two independent sweeps.
  prune_unfinished_adds "${address}"
  prune_orphan_declarations "${address}"
  ok "address accepted; the local etcd answers"

  # ── 2 ──────────────────────────────────────────────────────────────────────
  step "asking the cluster whether ${address} is already a member"
  local membership; membership="$(address_in_cluster "${address}")"
  case "${membership}" in
    yes) ok "it IS a member (the manifest step will tell you what that means)" ;;
    no)  ok "it is not a member of the etcd ring nor of the node roster" ;;
    unknown) : ;;   # record_in_manifest turns this into a named stop
  esac

  # 🔑 --reinstall EVICTS first (the next step) and only then needs a join token and a
  # passing preflight. Checked the other way round, an expired license or a cluster
  # that disagrees with itself was found AFTER the member was gone, and it could not
  # come back: two database nodes became one, by our own command. So both questions
  # are answered here, while nothing has been touched — the preflight without the
  # member being rebuilt (it is usually the dead one, and silent).
  if [ "${REINSTALL}" -eq 1 ] && [ "${membership}" = yes ]; then
    info "--reinstall: checking the license and the rest of the cluster BEFORE anything is evicted"
    local st_out st_rc victim
    # A machine answer (exit code), never the wording of `cluster status`: a guard
    # reading a sentence switches itself off the first time it is reworded.
    st_out="$("${WRAPPER}" cluster license-check 2>&1)"; st_rc=$?
    case "${st_rc}" in
      0) ;;
      3) step_fail "this cluster holds no valid HA license — nothing was evicted" \
           "A reinstall takes ${address} out and then needs a join token to bring it back, and only" \
           "an HA license issues one: evicted now, the node could not return." \
           "Cure: upload a license granting 'ha' (Settings → License), then retry:" \
           "  ./taranac cluster add-node --address ${address} --reinstall" ;;
      *) step_fail "the license cannot be confirmed (the local api did not answer) — nothing was evicted" \
           "$(printf '%s\n' "${st_out}" | tail -n 5)" \
           "Cure: make sure the local api answers, then retry:" \
           "  ./taranac cluster status" \
           "  ./taranac cluster add-node --address ${address} --reinstall" ;;
    esac
    victim="$(cm get --address "${address}" 2>/dev/null | sed -n "s/^CM_NAME=//p" | tr -d "'")"
    PREFLIGHT_EXCLUDE="${victim}" preflight "${address}" || step_fail \
      "the rest of the cluster does not agree with itself — nothing was evicted" \
      "Every finding above names the node, the value and the cure. Fix them, then retry:" \
      "  ./taranac cluster add-node --address ${address} --reinstall"
    ok "license and preflight hold without ${victim:-${address}} — it is safe to evict it"
  fi

  # ── 3 ──────────────────────────────────────────────────────────────────────
  step "recording ${address} in config/cluster.yml"
  NODE_NAME=""; NODE_ROLE=""
  local -a name_opt=(); [ -n "${name}" ] && name_opt=(--name "${name}")
  REQUESTED_NAME="${name}"
  record_in_manifest add-node "${address}" --pending ${name_opt[@]+"${name_opt[@]}"}
  local node_name="${NODE_NAME}"

  # ── 4 ──────────────────────────────────────────────────────────────────────
  step "preflight — consulting every existing member before the cluster grows"
  # This node's own declared topology first: it is what the broker serves the
  # joiner, and the preflight checks it against the live ring.
  refresh_own_topology
  if [ -n "${REFRESHED_KEYS}" ]; then
    ok "this node's .env now names every member the roster and the live ring report (${REFRESHED_KEYS})"
  fi
  preflight "${address}" || step_fail \
    "the cluster does not agree with itself, so it is not grown" \
    "Every finding above names the node, the value and the command that cures it. Fix them" \
    "on the nodes they name, then run the same command again:" \
    "  ./taranac cluster add-node --address ${address}"
  ok "preflight passed"

  # ── 5 ──────────────────────────────────────────────────────────────────────
  step "making sure this node's declared topology names ${node_name}"
  # The broker serves the joining machine the values out of THIS node's .env. If
  # the ring/host lists here do not name the new node, it would be handed a
  # cluster description that does not include itself. We only ever write OUR OWN
  # .env — a live member's configuration is never touched (that is the preflight's
  # whole discipline) — and nothing is recreated: these are bootstrap lists. Every
  # member's write routing follows the replicated roster, so the other nodes learn
  # about the new one by themselves the moment its join completes.
  local changed=""
  local ic; ic="$(getenv ETCD_INITIAL_CLUSTER)"
  case ",${ic}," in
    *"=https://${address}:2380,"*) : ;;
    *) setenv ETCD_INITIAL_CLUSTER "${ic:+${ic},}${node_name}=https://${address}:2380"; changed=1 ;;
  esac
  local eh; eh="$(getenv ETCD_HOSTS)"
  case ",${eh}," in
    *",${address}:2379,"*) : ;;
    *) setenv ETCD_HOSTS "${eh:+${eh},}${address}:2379"; changed=1 ;;
  esac
  local dh; dh="$(getenv DB_HOSTS)"
  case ",${dh}," in
    *",${address}:5432,"*) : ;;
    *) setenv DB_HOSTS "${dh:+${dh},}${address}:5432"; changed=1 ;;
  esac
  if [ -n "${changed}" ]; then
    ok "this node's .env now names ${node_name} — the joining node is served a list that includes itself"
    info "nothing is restarted: every member routes writes by the replicated roster and"
    info "picks ${node_name} up within seconds of its join, without recreating anything."
  else
    ok "already declared in ETCD_INITIAL_CLUSTER, ETCD_HOSTS and DB_HOSTS — nothing to change"
  fi

  # ── 6 ──────────────────────────────────────────────────────────────────────
  step "issuing a join token for ${node_name}"
  # A real, license-gated token this time: a Taranac node DOES register a roster
  # row, and the token is the product's only hard enforcement point for growth.
  #
  # 🔑 First clear THIS address's own leftovers. An outstanding pending token
  # reserves a licensed slot (membership.py counts active nodes PLUS pending tokens
  # against max_nodes, so N tokens cannot over-subscribe one free slot). An add that
  # was interrupted after the token was issued therefore leaves a slot consumed by a
  # token nobody will ever redeem, and the retry is refused with "already at its
  # licensed node limit (2)" while `cluster status` cheerfully reports "1 node / max
  # 2". Both are true and the operator cannot reconcile them, because what consumes
  # the second slot is invisible. Found exactly that way on the stand.
  #
  # Only tokens for the SAME address are dropped: another node's pending token is
  # someone else's join in flight, and stealing its slot would break that one to fix
  # this one. Retry-after-interruption is safe by construction, the same property the
  # manifest's RESUME case gives, applied to the token.
  local stale_ids
  stale_ids="$(psql_q "select id from cluster_join_tokens
                            where node_address = '${address}'
                              and status = 'pending'
                              and expires_at > now();" 2>/dev/null || true)"
  if [ -n "${stale_ids}" ]; then
    local sid
    while IFS= read -r sid; do
      [ -n "${sid}" ] || continue
      if "${WRAPPER}" cluster revoke --id "${sid}" >/dev/null 2>&1; then
        info "revoked a leftover pending token for ${address} (an earlier add did not finish)"
      else
        info "could not revoke a leftover pending token ${sid} — it holds a licensed slot until it expires"
      fi
    done <<EOF
${stale_ids}
EOF
  fi
  local tok_out rc
  tok_out="$("${WRAPPER}" cluster join-token --name "${node_name}" --address "${address}" \
              --ttl-minutes "${ttl}" 2>&1)"; rc=$?
  [ ${rc} -eq 0 ] || step_fail "the cluster refused to issue a join token" \
    "${tok_out}" \
    "Cure: growth is license-gated. Check the edition and the node cap:" \
    "  ./taranac cluster status"
  local token; token="$(printf '%s\n' "${tok_out}" | awk '/^[[:space:]]*token:[[:space:]]/ {print $2; exit}')"
  [ -n "${token}" ] || step_fail "a join token was issued but could not be read from the output" \
    "${tok_out}" \
    "Cure: issue one by hand and pass it to the joining node yourself:" \
    "  ./taranac cluster join-token --name ${node_name} --address ${address}"
  ok "a single-use join token was issued (it is shown once, inside the command below)"

  # ── 7 ──────────────────────────────────────────────────────────────────────
  step "opening the one-shot join channel for ${node_name} (${address})"
  [ -f "${BROKER}" ] || step_fail "cluster-broker.py is missing from the bundle" \
    "Cure: refresh the bundle once and retry:  ${REPAIR_CMD}"
  info "the broker prints the exact command to run on ${address}, with its own certificate"
  info "fingerprint — compare it there before pasting; it is not trust-on-first-use."
  # A rebuild this run evicted (--reinstall): the operator chose "add it again from
  # scratch" here, so the printed command carries ha-join's discard confirmation —
  # typing it by hand on the member was a workaround for every rebuild. Any other add
  # leaves it to ha-join, which counts what the machine holds and asks.
  local -a discard=()
  [ -z "${EVICTED_ADDR}" ] || discard=(--confirm-discard)
  if ! python3 "${BROKER}" --token="${token}" --node-name "${node_name}" \
      --node-address "${address}" --role replica --port "${port}" --timeout "${timeout}" \
      --env-file "${ENV_FILE}" --wizard ${discard[@]+"${discard[@]}"}; then
    # 🔑 "Nothing was changed" is a claim about the cluster, so the cluster is asked
    # before it is made: a joiner that timed out may already have added itself to the
    # ring (member add) or registered its roster row before it stopped.
    local got="" has_row=""
    etcd_members 2>/dev/null | grep -qF -- "//${address}:2380" && got="a member of the etcd ring"
    if [ -n "$(psql_q "SELECT name FROM cluster_nodes WHERE status = 'active' AND address = '${address}'")" ]; then
      got="${got:+${got} and }an active roster row"; has_row=1
    fi
    # Back in the ring or the roster: the eviction this run made is no longer the state
    # to report — the branches below describe the member as it is now.
    [ -z "${got}" ] || EVICTED_ADDR=""
    if [ -z "${has_row}" ] && [ -n "${got}" ] && patroni_member_replicating "${node_name}"; then
      local -a fin=(); mapfile -t fin < <(finish_join_lines "${node_name}" "${address}")
      step_fail "${node_name} did not complete its side of the join — but it is streaming, with no roster row" \
        "Patroni cloned it and it replicates; the join stopped before its api registered it." \
        "${fin[@]}"
    fi
    if [ -n "${got}" ]; then
      step_fail "${node_name} did not complete its side of the join — but it got as far as ${got}" \
        "The cluster now counts a node that is not running as a member. Finish the add, or take" \
        "it out again — either from here:" \
        "  ./taranac cluster add-node --address ${address} --reinstall" \
        "  ./taranac cluster remove-node --address ${address}"
    fi
    # Asked of the cluster just above: in neither the ring nor the roster. Whether
    # that is "nothing changed" depends on this run — with --reinstall it is the
    # eviction this run made, and evicted_state (appended by step_fail) says so.
    if [ -n "${EVICTED_ADDR}" ]; then
      step_fail "${node_name} did not complete its side of the join" \
        "The joining machine's console names the step it stopped at and why. The channel is closed."
    fi
    step_fail "${node_name} did not complete its side of the join" \
      "Nothing was changed on this cluster (it is in neither the ring nor the roster) and the" \
      "channel is closed. Revoke the unused token if you are not retrying immediately, then" \
      "run the command again — a fresh token is issued every time:" \
      "  ./taranac cluster add-node --address ${address}"
  fi
  ok "${node_name} reported a completed join"
  EVICTED_ADDR=""   # it is back: a later failure is about the rejoined member, not an eviction

  # ── 8 ──────────────────────────────────────────────────────────────────────
  step "verifying that ${node_name} became a voting etcd member"
  wait_until "${WAIT_SECONDS}" is_voting_member "${address}" || step_fail \
    "${node_name} (${address}) is not a voting member of the etcd ring after ${WAIT_SECONDS}s" \
    "Cure: inspect the ring here and etcd on the joining node:" \
    "  docker exec taranac-etcd etcdctl member list -w table" \
    "  on ${address}:  ./taranac logs --tail 80 etcd"
  ok "${node_name} is in the ring and votes"

  # ── 9 ──────────────────────────────────────────────────────────────────────
  step "verifying that ${node_name} is really streaming from this primary"
  # The observable proof of a joined node is REPLICATION, not a running container
  # and not a roster row: a cluster that looks healthy while one node cannot follow
  # a failover is worse than one that failed loudly, because nobody finds out until
  # the failover.
  local streaming="" roster=""
  # Asked of PATRONI, not of the local pg_stat_replication: this command may well be
  # running on a replica (leadership moves, and after a failover it usually has), and
  # a replica's pg_stat_replication is empty by definition — which reads exactly like
  # "the new node is not replicating". Seen on the stand: a join that had demonstrably
  # started streaming was reported as failed because the wizard asked the wrong node.
  wait_until "${WAIT_SECONDS}" patroni_member_replicating "${node_name}"
  streaming="$(patroni_member_state "${node_name}")"
  if patroni_member_replicating "${node_name}"; then
    ok "Patroni reports ${node_name} as a replica in state '${streaming}'"
  else
    step_fail "${node_name} is not replicating after ${WAIT_SECONDS}s (Patroni state: '${streaming:-unknown}')" \
        "The node joined the ring but is not replicating, so it could not take over. The usual" \
        "causes are a PG_ALLOW_CIDR that does not reach it (pg_hba refuses the replicator" \
        "login AFTER the handshake, so nothing looks broken) or a still-running clone." \
        "Cure: watch it from both ends:" \
        "  docker exec taranac-db psql -U taranac -d taranac -c 'select * from pg_stat_replication'" \
        "  on ${address}:  ./taranac logs --tail 80 postgres"
  fi
  roster="$(psql_q "SELECT name FROM cluster_nodes WHERE status = 'active' AND address = '${address}'")"
  if [ -n "${roster}" ]; then
    ok "the node registered its roster row as '${roster}'"
    # The add is confirmed finished, so the entry is no longer an attempt in flight —
    # clear the mark, or the NEXT add would treat this healthy node as a leftover.
    # That clears a line from the file, so the cluster's copy has to learn about it
    # too — otherwise the node that materialises the published copy inherits a
    # `pending` mark for an add that finished long ago, and sweeps it as a leftover.
    cm mark-joined --address "${address}" >/dev/null 2>&1 || true
    publish_manifest || true
    record_joined_version "${address}" "${roster}"
  else
    warn "no active roster row for ${address} yet — its api registers it when it starts, after the clone"
    info "check it with:  ./taranac cluster status"
  fi

  hdr "${node_name} (${address}) is part of the cluster."
  printf '%s\n' \
    "" \
    "  Confirm the whole picture, including replication lag:" \
    "      ./taranac cluster status" \
    ""
}

# =============================================================================
# remove-witness
# =============================================================================
# A cluster that has grown to three database nodes no longer needs its arbiter:
# three DB voters hold a majority through any single loss on their own. Taking the
# witness out is a different operation from evicting a node, in every part:
#   · it has no roster row and no Patroni member, so there is no leader check and
#     no roster to decommission;
#   · the safety question is the RING's, not the database's — how many voters are
#     left, and whether the live ones still hold a majority;
#   · the host keeps nothing worth a word (no database, no MASTER_KEY), so what is
#     printed at the end is one command for that host, or nothing at all.
# remove-node given the witness's name or address hands over to this.
#
# WHO THE WITNESS IS — asked of the LIVE ring, never of the roster. It is the ring
# member matched to no roster row, by etcd name or by peer address: the rule the
# backend's ring reconcile uses (membership.py, reconcile_etcd_ring_alerts) — EXCEPT
# for one shape the ring cannot tell from a witness: a database node whose join did
# not finish (in the ring, cloned by Patroni, never registered). The manifest declared
# it a database node, so it is not a witness candidate here; the backend has no
# manifest and may still call it the witness in its alert until the join is finished
# or the node is taken out. A witness the manifest names that the ring no longer holds
# is a leftover, cleaned up here.
#
# THE ORDER, and why it is this one:
#   1. the manifest loses the witness and is PUBLISHED — fatal: a failure stops the
#      command with nothing changed;
#   2. `etcdctl member remove` — idempotent: a re-run finds it gone and moves on;
#   3. the departure is recorded at /taranac/departed/<address> — the leader watches
#      that address and raises cluster:departed_witness_running while it still runs;
#   4. this node's .env bootstrap lists lose it — no container is recreated (both
#      keys are in Patroni's environment, and recreating it on the leader is a
#      failover nobody asked for).
# Reversed, a failed step 1 would leave a manifest describing a member that no
# longer exists, and every node takes the published copy whole.
#
# --for-reinstall (internal: `add-witness --reinstall`): the witness is about to be
# added again, so the "the cluster still needs it" guard does not apply — the voters
# left must still hold a majority — and no departure is recorded.
etcd_member_ids() {  # id(hex)<TAB>name<TAB>peerURLs<TAB>clientURLs<TAB>isLearner
  # `member list -w json` prints the ID as a decimal uint64; `member remove` takes it
  # in hex. Converting here is the one place that can get it wrong, so it is here.
  docker exec taranac-etcd etcdctl member list -w json 2>/dev/null | python3 -c '
import json, sys
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for m in doc.get("members", []):
    print("\t".join([
        "%x" % int(m.get("ID", 0)),
        m.get("name", ""),
        ",".join(m.get("peerURLs", []) or []),
        ",".join(m.get("clientURLs", []) or []),
        "true" if m.get("isLearner") else "false",
    ]))
'
}

# Classify the ring: which member is the witness, and what removing it leaves.
# Prints eval-able RW_* lines. Inputs are files in <work>: members.tsv
# (etcd_member_ids), names.tsv (every roster name, any status), addrs.tsv (the
# ACTIVE rows' addresses), health.tsv (etcd_health), witnesses.tsv (the manifest's
# witness entries), declared.tsv (every manifest entry: name, address, role).
#
# A member with no roster row that the manifest declares a DATABASE node (primary or
# replica) is an unfinished join, not the witness: never a candidate, and asked for by
# name or address it is refused (RW_TARGET_UNFINISHED) with the finish/evict cure.
#
# A member is a database node when its etcd name is a roster name, or its peer
# address is an ACTIVE node's address. Only an active row's address counts: a
# witness may sit on the address a since-decommissioned database node once had, and
# a stale row must not turn the arbiter into a "database node" (critic #12) — while a
# decommissioned node that is still in the ring keeps its own name, and is matched
# by that.
classify_ring() {  # <work> <wanted name|address, or "">
  python3 - "$1" "$2" <<'PY'
import os, shlex, sys
from urllib.parse import urlsplit

work, wanted = sys.argv[1], sys.argv[2]

def rows(name, width):
    path = os.path.join(work, name)
    out = []
    if os.path.exists(path):
        for line in open(path, encoding="utf-8", errors="replace"):
            line = line.rstrip("\n")
            if line.strip():
                out.append((line.split("\t") + [""] * width)[:width])
    return out

def host(url):
    return urlsplit(url if "//" in url else "//" + url).hostname or ""

members = [dict(zip(("id", "name", "peers", "clients", "learner"), r)) for r in rows("members.tsv", 5)]
names = {r[0] for r in rows("names.tsv", 1) if r[0]}
addresses = {r[0] for r in rows("addrs.tsv", 1) if r[0]}
health = {host(e): h == "true" for e, h in rows("health.tsv", 2)}
declared = rows("declared.tsv", 3)
role_by_addr = {a: r for _, a, r in declared if a}
role_by_name = {n: r for n, _, r in declared if n}
for m in members:
    m["host"] = host((m["peers"].split(",") or [""])[0])
    hosts = {host(u) for u in (m["peers"] + "," + m["clients"]).split(",") if u}
    m["alive"] = any(health.get(h) for h in hosts if h)
    # The backend's rule: matched by etcd name, then by peer address. Only a member
    # matching neither can be the witness…
    m["db"] = bool(m["name"] and m["name"] in names) or m["host"] in addresses
    # …and only if the manifest does not declare it a database node.
    role = role_by_addr.get(m["host"]) or role_by_name.get(m["name"], "")
    m["unfinished"] = not m["db"] and role in ("primary", "replica")

candidates = [m for m in members if not m["db"] and not m["unfinished"]]
target = None
if wanted:
    hit = [m for m in members if wanted in (m["name"], m["host"])]
    if hit and hit[0]["db"]:
        print("RW_TARGET_IS_DB=%s" % shlex.quote(hit[0]["name"] or hit[0]["host"]))
    if hit and hit[0]["unfinished"]:
        print("RW_TARGET_UNFINISHED=%s" % shlex.quote(hit[0]["name"] or hit[0]["host"]))
        print("RW_TARGET_UNFINISHED_ADDR=%s" % shlex.quote(hit[0]["host"]))
    target = next((m for m in hit if not m["db"] and not m["unfinished"]), None)
elif len(candidates) == 1:
    target = candidates[0]

voters = [m for m in members if m["learner"] != "true"]
after = [m for m in voters if target is None or m is not target]
print("RW_MEMBERS=%d" % len(members))
print("RW_CANDIDATES=%s" % shlex.quote(", ".join("%s (%s)" % (m["name"] or "unnamed", m["host"]) for m in candidates)))
print("RW_CANDIDATE_COUNT=%d" % len(candidates))
print("RW_DB_VOTERS_AFTER=%d" % sum(1 for m in after if m["db"]))
print("RW_VOTERS_AFTER=%d" % len(after))
print("RW_HEALTHY_AFTER=%d" % sum(1 for m in after if m["alive"]))
print("RW_DOWN_AFTER=%s" % shlex.quote(", ".join("%s (%s)" % (m["name"], m["host"]) for m in after if not m["alive"])))
if target is not None:
    print("RW_ID=%s" % shlex.quote(target["id"]))
    print("RW_NAME=%s" % shlex.quote(target["name"]))
    print("RW_ADDR=%s" % shlex.quote(target["host"]))
    print("RW_ALIVE=%d" % (1 if target["alive"] else 0))
in_ring = {m["host"] for m in members}
stale = [a for _, a, _ in rows("witnesses.tsv", 3) if a and a not in in_ring]
print("RW_MANIFEST_STALE=%s" % shlex.quote(" ".join(stale)))
PY
}

# Drop every element of a comma list that names <address> (host:port or name=url).
csv_drop_host() {  # <csv> <address>
  printf '%s' "$1" | tr ',' '\n' | grep -vE "(^|=|//)$(printf '%s' "$2" | sed 's/[.]/\\./g'):[0-9]+$" | paste -sd, - || true
}

# --forget <address>: the escape for a removed witness whose host will never run
# `./witness-join.sh --leave` (the machine is gone, or was rebuilt as something
# else). The leader reports a witness that was running when it was removed until its
# departure record is deleted, and --leave is what deletes it; this deletes it from
# here instead. Only the record: the ring, the manifest and .env are untouched (the
# witness is already out of all three).
forget_departed() {  # <address>
  local addr="$1" rec
  [ -n "${addr}" ] || fail "--forget needs the removed witness's address." \
    "  ./taranac cluster remove-witness --forget <address>"
  require_bundle
  require_converted
  etcd_running || fail "the local etcd container is not running, so the record cannot be deleted." \
    "Cure:  ./taranac up -d etcd  then run the same command again."
  if etcd_member_ids 2>/dev/null | cut -f3 | grep -qE "//${addr//./\\.}:[0-9]+"; then
    fail "${addr} is a member of the etcd ring — it is not a departed witness." \
      "To take the witness out of the cluster:  ./taranac cluster remove-witness --address ${addr}"
  fi
  rec="$(docker exec taranac-etcd etcdctl get --print-value-only "/taranac/departed/${addr}" 2>/dev/null)"
  if [ -z "${rec}" ]; then
    ok "no departure is recorded for ${addr} — nothing to forget"
    return 0
  fi
  docker exec taranac-etcd etcdctl del "/taranac/departed/${addr}" >/dev/null 2>&1 \
    || fail "etcd did not take the delete of /taranac/departed/${addr}." \
      "Cure: check the ring with  ./taranac cluster status  and run the same command again."
  ok "forgot the removed witness ${addr} — the leader stops reporting it within a minute"
  info "If that machine ever comes back up as a witness, its etcd is turned away by the ring;"
  info "the cure there is still  ./witness-join.sh --leave"
}

# The joined node's update record (/taranac/update/members/<etcd name>), in
# cluster-versions.sh's format — the joiner writes it itself (ha-join.sh); this
# fills it in from the primary only when it is MISSING (an ha-join that could not
# reach etcd at that moment), so `cluster status` and the update navigator never
# show the new member's version as "—". The joiner runs this cluster's version:
# the broker refused it otherwise.
record_joined_version() {  # <address> <roster name> [version] [role]
  local address="$1" node="$2" ename ver now role="${4:-db}"
  ename="$(etcd_member_ids 2>/dev/null | awk -F'\t' -v a="${address}" 'index($3, "//" a ":") { print $2; exit }')"
  [ -n "${ename}" ] || ename="${node}"
  [ -z "$(docker exec taranac-etcd etcdctl get --print-value-only "/taranac/update/members/${ename}" 2>/dev/null)" ] || return 0
  ver="${3:-$(getenv TARANAC_VERSION)}"
  [ -n "${ver}" ] || return 0
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if docker exec taranac-etcd etcdctl put "/taranac/update/members/${ename}" \
       "version=${ver};state=updated;role=${role};node=${node};address=${address};at=${now};hb=${now};override=0" >/dev/null 2>&1; then
    ok "recorded ${node}'s version (${ver}) for the cluster's update order"
  else
    warn "could not record ${node}'s version in etcd — it is written, with nothing restarted, by this on ${address}:"
    info "  ./taranac update --version ${ver}"
  fi
}

# The rest of a removal that this node cannot do itself. Every database node keeps the
# ring in its OWN .env (ETCD_HOSTS / ETCD_INITIAL_CLUSTER), and this command writes only
# this node's — there is no channel to another node's .env, on purpose (the api and the
# etcd-agent are not given it), and recreating another node's Patroni from here would be
# a failover nobody asked for. The run used to end on "this node's .env no longer
# names it" and said nothing about the others, so the departed witness stayed in every
# other node's ETCD_HOSTS (seen on a customer's 1.3.3 cluster and on our stand). So the
# run names each of them and the one command that brings it up to date: `cluster sync`
# reconciles the lists with the live ring, drops the witness from that node's .env and
# from the config file of the Patroni running there, and restarts nothing.
other_nodes_sync_note() {  # <removed address>
  local gone="$1" self rows name addr
  self="$(getenv NODE_ADDRESS)"
  rows="$(psql_q "SELECT name, address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL ORDER BY name" || true)"
  printf '%s\n' \
    "" \
    "  The OTHER database nodes still name ${gone} (ETCD_HOSTS / ETCD_INITIAL_CLUSTER in" \
    "  their .env, etcd3.hosts in their Patroni's config) — this command writes only this" \
    "  node's. Run cluster sync on each remaining node, in its bundle directory (it drops" \
    "  ${gone} there and restarts nothing):"
  if [ -n "${rows}" ]; then
    while IFS="$(printf '\t')" read -r name addr; do
      [ -n "${addr}" ] && [ "${addr}" != "${self}" ] || continue
      printf '%s\n' "      on ${name} (${addr}):  ./taranac cluster sync --yes"
    done <<EOF
${rows}
EOF
  else
    printf '%s\n' "      on every other database node:  ./taranac cluster sync --yes"
  fi
  printf '%s\n' \
    "  A running Patroni follows the live ring, so it stops dialling ${gone} within ~5" \
    "  minutes by itself; sync makes patronictl and every later start of Patroni use the new list."
}

cmd_remove_witness() {
  local wanted="" reinstall="" forget="" forgetting=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --address|--node|--name) wanted="${2:-}"; shift 2 ;;
      --forget)       forgetting=1; forget="${2:-}"; shift
                      case "${forget}" in -*) forget="" ;; *) [ $# -gt 0 ] && shift ;; esac ;;
      --yes|-y)       ASSUME_YES=1; shift ;;
      --for-reinstall) reinstall=1; shift ;;
      -h|--help)      usage; exit 0 ;;
      *) fail "unknown option '$1' for 'cluster remove-witness'." "Run  ./taranac cluster remove-witness --help." ;;
    esac
  done
  if [ -n "${forgetting}" ]; then
    forget_departed "${forget}"
    return 0
  fi

  require_bundle
  require_converted
  topology_lock remove-witness
  steps 6

  # ── 1 ──────────────────────────────────────────────────────────────────────
  step "asking the LIVE etcd ring which member is the witness"
  etcd_running || step_fail "the local etcd container is not running, so the ring cannot be read" \
    "Which member is the witness, and whether the cluster can do without it, are both" \
    "questions only the live ring answers. Nothing was changed." \
    "Cure:  ./taranac up -d etcd  then  ./taranac cluster status"
  # The cluster's manifest first: it is what step 4 edits and publishes, and the
  # cross-check below reads it. A node that never held one (it joined late) takes
  # the cluster's copy here.
  ensure_manifest
  local work; work="$(mktemp -d)"
  etcd_member_ids > "${work}/members.tsv" 2>/dev/null || : > "${work}/members.tsv"
  [ -s "${work}/members.tsv" ] || { rm -rf "${work}"; step_fail "the etcd ring did not list its members" \
    "Nothing was changed. Cure: check the local etcd, then retry:" \
    "  ./taranac ps etcd" \
    "  ./taranac logs --tail 50 etcd"; }
  psql_q "SELECT name FROM cluster_nodes ORDER BY name" > "${work}/names.tsv" || true
  psql_q "SELECT address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL ORDER BY address" \
    > "${work}/addrs.tsv" || true
  [ -s "${work}/names.tsv" ] || { rm -rf "${work}"; step_fail "the node roster could not be read from this node's database" \
    "Without it a database node cannot be told from the witness — removing the wrong" \
    "member would cost the cluster a database node's vote. Nothing was changed." \
    "Cure: check the local database answers, then retry:" \
    "  docker exec taranac-db psql -U taranac -d taranac -tAc 'select 1'"; }
  etcd_health > "${work}/health.tsv" 2>/dev/null || true
  cm list --role witness > "${work}/witnesses.tsv" 2>/dev/null || : > "${work}/witnesses.tsv"
  cm list > "${work}/declared.tsv" 2>/dev/null || : > "${work}/declared.tsv"
  RW_ID=""; RW_NAME=""; RW_ADDR=""; RW_ALIVE=0; RW_TARGET_IS_DB=""; RW_MANIFEST_STALE=""
  RW_TARGET_UNFINISHED=""; RW_TARGET_UNFINISHED_ADDR=""
  local verdict; verdict="$(classify_ring "${work}" "${wanted}")" || { rm -rf "${work}"; step_fail \
    "the ring could not be classified" "Nothing was changed. Cure:  ./taranac cluster status"; }
  # shellcheck disable=SC1090
  eval "${verdict}"
  rm -rf "${work}"

  if [ -n "${RW_TARGET_IS_DB}" ]; then
    step_fail "'${wanted}' is a DATABASE node (${RW_TARGET_IS_DB}), not the witness" \
      "The witness is the ring member that has no row in the node roster; this one has." \
      "To take a database node out of the cluster:" \
      "  ./taranac cluster remove-node --node ${RW_TARGET_IS_DB}"
  fi
  if [ -n "${RW_TARGET_UNFINISHED}" ]; then
    # The finish (`up -d` there) only for a node Patroni reports replicating; anything
    # else has nothing to finish yet, and remove-node is the way out.
    local -a fin=()
    if patroni_member_replicating "${RW_TARGET_UNFINISHED}"; then
      mapfile -t fin < <(finish_join_lines "${RW_TARGET_UNFINISHED}" "${RW_TARGET_UNFINISHED_ADDR}")
    else
      fin=("Patroni does not report it replicating, so there is no join to finish there. Take it out — here:"
           "  ./taranac cluster remove-node --address ${RW_TARGET_UNFINISHED_ADDR}")
    fi
    step_fail "'${wanted}' is a DATABASE node whose join did not finish (${RW_TARGET_UNFINISHED}), not the witness" \
      "config/cluster.yml declares it a database node; it is in the ring and has no roster row." \
      "Nothing was changed." \
      "${fin[@]}"
  fi
  if [ -z "${RW_ID}" ]; then
    if [ "${RW_CANDIDATE_COUNT:-0}" -gt 1 ] && [ -z "${wanted}" ]; then
      step_fail "the ring holds more than one member with no roster row: ${RW_CANDIDATES}" \
        "Only one of them can be the witness; the others are leftovers of a database node" \
        "whose roster row is gone. Nothing was changed. Say which one to remove:" \
        "  ./taranac cluster remove-witness --address <one of the addresses above>"
    fi
    # Nothing in the ring to remove. A manifest that still declares a witness is the
    # leftover of an earlier run that stopped after the ring had changed — or of a
    # witness removed by hand. Cleaned up under the same publish-first rule.
    local stale_addr cleaned=""
    # "Not in the ring" was read from the local member's view (step 1). Before anything
    # is dropped on its word: a linearizable read, then the member list again — only a
    # list read after it is the committed membership (etcd_quorum_read).
    if [ -n "${RW_MANIFEST_STALE}${wanted}" ]; then
      etcd_quorum_read || step_fail "the etcd ring has no quorum from here (a linearizable read failed)" \
        "This node cannot prove that ${RW_MANIFEST_STALE:-${wanted}} has left the ring, so nothing was dropped" \
        "from config/cluster.yml or this node's .env. Nothing was changed." \
        "Cure: check the ring, then run the same command again:" \
        "  ./taranac cluster status"
      # A failed or empty list proves nothing: absence from it is not absence from the ring.
      local relisted=""
      relisted="$(etcd_member_ids 2>/dev/null)" && [ -n "${relisted}" ] || step_fail \
        "the etcd ring did not list its members after the quorum read" \
        "This node cannot prove that ${RW_MANIFEST_STALE:-${wanted}} has left the ring, so nothing was dropped." \
        "Nothing was changed. Cure: check the local etcd, then run the same command again:" \
        "  ./taranac cluster status"
      for stale_addr in ${RW_MANIFEST_STALE} ${wanted}; do
        ! printf '%s\n' "${relisted}" | cut -f3,4 | grep -qE "//${stale_addr//./\\.}:[0-9]+" || step_fail \
          "${stale_addr} is in the etcd ring after all (the first read was this member's stale view)" \
          "Nothing was changed. Run the same command again:" \
          "  ./taranac cluster remove-witness --address ${stale_addr}"
      done
    fi
    if [ -n "${RW_MANIFEST_STALE}" ]; then
      manifest_snapshot
      for stale_addr in ${RW_MANIFEST_STALE}; do
        cm remove-node --address "${stale_addr}" >/dev/null 2>&1 && cleaned="${cleaned:+${cleaned}, }${stale_addr}"
      done
      publish_or_stop "the manifest clean-up"
    fi
    if [ -n "${wanted}" ]; then
      ok "'${wanted}' is not a member of the etcd ring — it has already been removed"
    else
      ok "the etcd ring holds no witness — there is nothing to remove"
    fi
    [ -z "${cleaned}" ] || ok "config/cluster.yml no longer declares ${cleaned} (it was still listed there), and the cluster's copy says so too"
    # …and this node's bootstrap lists, for the same addresses (a removal done by hand
    # with etcdctl leaves them naming a member that is gone). Never a ring member: the
    # classification above found none of these in the ring.
    local key have want envdrop="" dropped=""
    for stale_addr in ${RW_MANIFEST_STALE} ${wanted}; do
      for key in ETCD_HOSTS ETCD_INITIAL_CLUSTER; do
        have="$(getenv "${key}")"; want="$(csv_drop_host "${have}" "${stale_addr}")"
        [ -n "${want}" ] && [ "${want}" != "${have}" ] || continue
        setenv "${key}" "${want}"; envdrop="${envdrop:+${envdrop}, }${key}"
        case " ${dropped} " in *" ${stale_addr} "*) ;; *) dropped="${dropped:+${dropped} }${stale_addr}" ;; esac
      done
    done
    [ -z "${envdrop}" ] || ok "this node's ${envdrop} no longer name it (no container was recreated)"
    # The Patroni running here, for the same addresses — also on a re-run whose .env is
    # already clean (a first run before this was done left the file naming it).
    drop_from_patroni_etcd_hosts ${RW_MANIFEST_STALE} ${wanted}
    if [ -z "${dropped}" ]; then
      hdr "Nothing left to do on this cluster."
    else
      # A removal by hand (etcdctl) left this node's lists naming it — so it left the
      # other nodes' too, and only they can drop it.
      hdr "Nothing left to do on this cluster from this node."
      for stale_addr in ${dropped}; do other_nodes_sync_note "${stale_addr}"; done
    fi
    printf '%s\n' "" "  If that host still runs the witness, on THAT host:" "      ./witness-join.sh --leave" ""
    exit 0
  fi
  ok "the witness is '${RW_NAME:-unnamed}' (${RW_ADDR}) — the ring member with no roster row"
  [ "${RW_ALIVE}" = 1 ] && info "it answers its health check right now" \
                        || info "it does NOT answer its health check (down, or unreachable from here)"

  # ── 2 ──────────────────────────────────────────────────────────────────────
  step "checking that the cluster is safe without it"
  local majority=$(( RW_VOTERS_AFTER / 2 + 1 ))
  info "after removal: ${RW_VOTERS_AFTER} voting member(s), ${RW_DB_VOTERS_AFTER} of them database nodes; ${RW_HEALTHY_AFTER} answer"
  if [ -z "${reinstall}" ]; then
    if [ "${RW_DB_VOTERS_AFTER}" -le 1 ]; then
      step_fail "this cluster has ONE database node — the witness is half of its quorum" \
        "With one database node there is nothing left to fail over to, and a single-node" \
        "ring without its witness has no HA at all. Nothing was changed." \
        "If the goal is a single server again, convert this node back to standalone — it" \
        "keeps the data in place, and the witness then has nothing to arbitrate:" \
        "  ./ha-deconvert.sh"
    fi
    if [ "${RW_DB_VOTERS_AFTER}" -lt 3 ]; then
      step_fail "a 2-node cluster needs its witness: add a third database node first (./taranac cluster add-node --address …)" \
        "Two voters cannot outvote each other: on a partition neither side holds a majority," \
        "so neither may become the primary and failover stops. Nothing was changed." \
        "With a third database node the ring keeps a majority through any single loss, and" \
        "the witness can then be removed:" \
        "  ./taranac cluster add-node --address <the third node's address>"
    fi
  fi
  if [ "${RW_HEALTHY_AFTER}" -lt "${majority}" ]; then
    step_fail "only ${RW_HEALTHY_AFTER} of the ${RW_VOTERS_AFTER} voters left would answer — the majority is ${majority}" \
      "Not answering now: ${RW_DOWN_AFTER:-unknown}" \
      "Removing the witness now would leave a ring that cannot elect a leader, and the" \
      "cluster would stop accepting writes. Nothing was changed." \
      "Cure: bring those members back first, then retry:" \
      "  ./taranac cluster status"
  fi
  ok "${RW_VOTERS_AFTER} voters remain, ${RW_HEALTHY_AFTER} of them answering — above the majority of ${majority}"

  # ── 3 ──────────────────────────────────────────────────────────────────────
  step "the plan"
  printf '%s\n' \
    "     · config/cluster.yml stops declaring ${RW_NAME:-the witness} (${RW_ADDR}), and the cluster's copy too" \
    "     · ${RW_NAME:-the witness} leaves the etcd ring (etcdctl member remove)" \
    "     · this node's .env stops naming it in ETCD_HOSTS / ETCD_INITIAL_CLUSTER" \
    "       (no container is restarted)"
  confirm "Remove the witness ${RW_NAME:-} (${RW_ADDR}) from the cluster?"
  ok "confirmed"

  # ── 4 ──────────────────────────────────────────────────────────────────────
  step "recording the removal in config/cluster.yml and publishing it first"
  manifest_snapshot
  local declared="" a
  for a in "${RW_ADDR}" ${RW_MANIFEST_STALE}; do
    cm remove-node --address "${a}" >/dev/null 2>&1 && declared="${declared:+${declared}, }${a}"
  done
  # Any other witness the file still declares is a leftover too: a cluster has one.
  while IFS="$(printf '\t')" read -r _n a _r; do
    [ -n "${a}" ] || continue
    cm remove-node --address "${a}" >/dev/null 2>&1 && declared="${declared:+${declared}, }${a}"
  done <<EOF
$(cm list --role witness 2>/dev/null)
EOF
  [ -n "${declared}" ] && ok "config/cluster.yml no longer declares ${declared}" \
                       || ok "config/cluster.yml did not declare it — nothing to change there"
  publish_or_stop "the removal"

  # ── 5 ──────────────────────────────────────────────────────────────────────
  step "removing ${RW_NAME:-the witness} from the etcd ring"
  local out
  if etcd_member_ids | cut -f1 | grep -qx "${RW_ID}"; then
    out="$(docker exec taranac-etcd etcdctl member remove "${RW_ID}" 2>&1)" || step_fail \
      "etcdctl member remove ${RW_ID} failed" \
      "$(indent_block "${out}")" \
      "The manifest is already published without it; the ring is unchanged. Running the" \
      "same command again picks up from here:" \
      "  ./taranac cluster remove-witness --address ${RW_ADDR}"
    ok "${out:-removed}"
  else
    ok "it is no longer in the ring — removed by an earlier run"
  fi
  if etcd_member_ids | cut -f1 | grep -qx "${RW_ID}"; then
    step_fail "the ring still lists ${RW_NAME:-the witness} after member remove" \
      "Cure: inspect it, then run the same command again:" \
      "  docker exec taranac-etcd etcdctl member list -w table"
  fi
  # Its version record (cluster-versions.sh) would otherwise outlive the member.
  [ -z "${RW_NAME}" ] || docker exec taranac-etcd etcdctl del "/taranac/update/members/${RW_NAME}" >/dev/null 2>&1 || true
  local note_departed=""
  if [ -z "${reinstall}" ]; then
    local record
    record="address=${RW_ADDR};name=${RW_NAME};at=$(date -u +%Y-%m-%dT%H:%M:%SZ);alive=${RW_ALIVE}"
    if docker exec taranac-etcd etcdctl put "/taranac/departed/${RW_ADDR}" "${record}" >/dev/null 2>&1; then
      if [ "${RW_ALIVE}" = 1 ]; then
        ok "recorded the departure — the leader reports ${RW_ADDR} until that host runs --leave"
      else
        ok "recorded the departure (it was not running)"
      fi
    else
      note_departed=1
      warn "could not record the departure in etcd — the leader cannot watch ${RW_ADDR} for a"
      info "witness that keeps running, so make sure the command below is run on that host"
    fi
  fi

  # ── 6 ──────────────────────────────────────────────────────────────────────
  step "rewriting this node's bootstrap lists from the live ring"
  derive_topology
  local key have want changed=""
  for key in ETCD_HOSTS ETCD_INITIAL_CLUSTER; do
    have="$(getenv "${key}")"
    want="$(csv_drop_host "${have}" "${RW_ADDR}")"
    case "${key}" in
      ETCD_HOSTS)           want="$(csv_union "${want}" "${DERIVED_ETCD}")" ;;
      ETCD_INITIAL_CLUSTER) want="$(ring_union "${want}" "${DERIVED_RING}")" ;;
    esac
    [ -n "${want}" ] && [ "${want}" != "${have}" ] || continue
    setenv "${key}" "${want}"
    changed="${changed:+${changed}, }${key}"
  done
  if [ -n "${changed}" ]; then
    ok "${changed} no longer name ${RW_ADDR} (no container was recreated — these are read at the next planned restart)"
  else
    ok "this node's .env did not name it — nothing to change"
  fi
  # This node is where `cluster sync` would run next, so its Patroni gets the same
  # treatment here and now; a full sync is not run — it would also rewrite DB_HOSTS,
  # TARANAC_HA and the manifest, none of which the removal changed.
  drop_from_patroni_etcd_hosts "${RW_ADDR}"

  if [ -n "${reinstall}" ]; then
    ok "${RW_NAME:-the witness} is out of the ring, ready to be added again"
    return 0
  fi
  hdr "${RW_NAME:-The witness} (${RW_ADDR}) is out of the cluster."
  other_nodes_sync_note "${RW_ADDR}"
  if [ "${RW_ALIVE}" = 1 ] || [ -n "${note_departed}" ]; then
    printf '%s\n' \
      "" \
      "  One command remains, on THAT host (${RW_ADDR}), in its bundle directory:" \
      "" \
      "      ./witness-join.sh --leave" \
      "" \
      "  Until then its etcd keeps restarting and being turned away. It has no vote, so the" \
      "  cluster is not at risk; the leader reports it (cluster status, and an alert) until" \
      "  that command has run. If that machine is gone for good, on any database node:" \
      "      ./taranac cluster remove-witness --forget ${RW_ADDR}" \
      ""
  else
    printf '%s\n' \
      "" \
      "  It was not answering, so there is nothing to do on that host. If it ever comes" \
      "  back up, the leader reports it, and the cure is the same one command there:" \
      "      ./witness-join.sh --leave" \
      ""
  fi
  ca_key_left_hint \
    "That host keeps a copy of the cluster's etcd CA key until --leave deletes it there." \
    "If --leave cannot run there, or the machine may have been copied, replace the CA —" \
    "on a database node (nothing restarts):"
}

# Internal: the manifest half of an eviction (cluster-remove.sh), under the rule
# every topology command follows — take the cluster's copy, edit, publish BEFORE the
# eviction acts. Exit 0 = published (or nothing to remove), 1 = stopped, said why.
cmd_manifest_remove() {
  local name="" address=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --name)    name="${2:-}"; shift 2 ;;
      --address) address="${2:-}"; shift 2 ;;
      *) fail "unknown option '$1' for manifest-remove." ;;
    esac
  done
  require_bundle
  STEP_TOTAL=1; STEP_NO=1; STEP_NAME="updating the cluster manifest"
  ensure_manifest
  manifest_snapshot
  if { [ -n "${name}" ] && cm remove-node --name "${name}" >/dev/null 2>&1; } \
     || { [ -n "${address}" ] && cm remove-node --address "${address}" >/dev/null 2>&1; }; then
    ok "removed from config/cluster.yml"
    publish_or_stop "the eviction"
  else
    manifest_commit
    ok "'${name:-${address}}' was not in config/cluster.yml — nothing to change there"
  fi
}

# =============================================================================
# =============================================================================
# reinit — rebuild ONE member's database copy from the leader
# =============================================================================
# The cure for a replica that can never catch up by streaming — above all one that
# asks the leader for WAL the leader has already recycled ("requested WAL segment …
# has already been removed": diagnose --ha's [WAL-REMOVED]). Found on the stand
# (1.4.0-ha2): a former primary, rewound after a failover under heavy writes, needed
# WAL from one checkpoint before the fork and sat `starting` for good. Patroni has the
# operation (`patronictl reinit`: it stops that member's Postgres, wipes its data
# directory and clones it again from the leader, the way it first joined); the
# product had no command for it, and `add-node --reinstall` — the only rebuild it had —
# takes the whole machine out of the ring and the roster to do the same to the data.
#
# Patroni does the work and refuses the two cases that must never happen: the leader
# ("I am the leader, can not reinitialize") and a cluster without one. This command
# refuses them first, in words, and adds what Patroni does not:
#   · an explicit --confirm WIPE-REPLICA — the member's data directory is deleted;
#   · a refusal for a member already streaming on the leader's timeline (nothing to
#     cure: rebuilding it only costs a spare for the length of a clone), unless
#     --even-if-streaming;
#   · the observable outcome: it waits until Patroni has the member streaming on the
#     leader's timeline, and says so — or says where it stands when the wait runs out.
# It runs on any database node: patronictl finds the member's own Patroni through the
# DCS. It changes no topology (ring, roster, manifest), so it takes no topology lock.
REINIT_CONFIRM_WORD="WIPE-REPLICA"
REINIT_POLL_S="${TARANAC_REINIT_POLL_S:-3}"

# One member of Patroni's GET /cluster, as `scope|leader|leader_tl|state|role|timeline|host|api_url|leader_host`
# (empty fields when absent); exit 1 when /cluster did not answer, 3 when the member is
# not listed (the names Patroni lists are printed instead).
reinit_member_facts() {  # <member>
  local raw
  raw="$(curl -fsS --max-time 10 http://127.0.0.1:8008/cluster 2>/dev/null)" || return 1
  printf '%s' "${raw}" | MEMBER="$1" python3 -c 'import json, os, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
members = d.get("members") or []
lead = next((m for m in members if m.get("role") in ("leader", "standby_leader")), {})
want = os.environ["MEMBER"]
me = next((m for m in members if m.get("name") == want), None)
if me is None:
    print(" ".join(m.get("name", "?") for m in members))
    raise SystemExit(3)
cell = lambda v: "" if v is None else str(v)
print("|".join(cell(v) for v in (d.get("scope"), lead.get("name"), lead.get("timeline"),
                                 me.get("state"), me.get("role"), me.get("timeline"), me.get("host"),
                                 me.get("api_url"), lead.get("host"))))' 2>/dev/null
}

# The member's replication slot on the leader, as `wal_status|active` ("" when it cannot be
# asked). Over the leader's 5432 as the app role, the password in the environment only
# (`docker exec -e PGPASSWORD`, never on a command line). The slot is named as Patroni names
# it — the member name lowercased, `-` and `.` as `_` (the only characters a name may have).
reinit_slot_sql() {  # <leader host> <sql>
  PGPASSWORD="$(getenv POSTGRES_PASSWORD)" docker exec -e PGPASSWORD taranac-db \
    psql -h "$1" -U "$(getenv POSTGRES_USER | grep . || echo taranac)" -d postgres -tAqX -c "$2" 2>/dev/null
}
reinit_slot_name() { printf '%s' "$1" | tr 'A-Z.-' 'a-z__'; }

# When the member's Postgres last started, from its own Patroni (GET <api_url>, unauthenticated);
# "" when it cannot be read. What tells a rebuilt member from the one that was asked to rebuild.
reinit_started_at() {  # <api_url>
  [ -n "$1" ] || return 0
  curl -fsS --max-time 5 "$1" 2>/dev/null | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin).get("postmaster_start_time") or "")
except Exception:
    pass' 2>/dev/null || true
}

cmd_reinit() {
  local member="" confirm="" wait_s=1800 even_if_streaming=""
  while [ $# -gt 0 ]; do
    case "$1" in
      # `shift 2` with one word left fails WITHOUT shifting, and this file runs without
      # -e: the loop would read the same flag for ever. Each value-taking flag checks first.
      --confirm)
        [ $# -ge 2 ] || fail "--confirm needs its word: --confirm ${REINIT_CONFIRM_WORD}."
        confirm="$2"; shift 2 ;;
      --wait-seconds)
        [ $# -ge 2 ] || fail "--wait-seconds needs a number of seconds."
        wait_s="$2"; shift 2 ;;
      --even-if-streaming) even_if_streaming=1; shift ;;
      -h|--help)           usage; exit 0 ;;
      -*) fail "unknown option '$1' for 'cluster reinit'." \
            "It takes: <member> [--confirm ${REINIT_CONFIRM_WORD}] [--wait-seconds N] [--even-if-streaming]." ;;
      *)
        [ -z "${member}" ] || fail "'cluster reinit' rebuilds one member at a time; it was given '${member}' and '$1'." \
          "Run it once per member, each after the one before streams again."
        member="$1"; shift ;;
    esac
  done
  [ -n "${member}" ] || fail "which member? 'cluster reinit' needs the member's name, as Patroni lists it." \
    "The NAME column of:  ./taranac cluster status" \
    "then:  ./taranac cluster reinit <member>"
  printf '%s' "${member}" | grep -qE '^[A-Za-z0-9._-]+$' || fail \
    "'${member}' is not a member name (letters, digits, '.', '_' and '-' only)." \
    "The NAME column of:  ./taranac cluster status"
  case "${wait_s}" in ''|*[!0-9]*) fail "--wait-seconds takes a number of seconds, not '${wait_s}'." ;; esac
  require_bundle
  require_converted
  need_cmd curl

  STEP_TOTAL=3; STEP_NO=0
  step "reading the cluster from Patroni on this node"
  [ "$(docker inspect -f '{{.State.Running}}' taranac-db 2>/dev/null)" = true ] || step_fail \
    "this node's database container (taranac-db) is not running, and patronictl runs inside it" \
    "Run the same command on another database node (any one will do):" \
    "  ./taranac cluster reinit ${member}"
  local facts rc=0
  facts="$(reinit_member_facts "${member}")" || rc=$?
  case "${rc}" in
    0) ;;
    3) step_fail "Patroni lists no member named '${member}'" \
         "The members it lists: ${facts:-none}." \
         "A machine that is not a member at all is added, not rebuilt:  ./taranac cluster add-node --address <address>" ;;
    *) step_fail "this node's Patroni did not answer GET /cluster on 127.0.0.1:8008" \
         "Nothing was changed. Find out why on this node, or run the command on another database node:" \
         "  ./taranac diagnose --ha" ;;
  esac
  local scope leader leader_tl state role tl host api_url leader_host
  IFS='|' read -r scope leader leader_tl state role tl host api_url leader_host <<<"${facts}"
  [ -n "${scope}" ] || scope="$(getenv TARANAC_CLUSTER_NAME)"
  [ -n "${leader}" ] || step_fail "the cluster has no leader right now, so there is nothing to clone '${member}' from" \
    "Nothing was changed. A failover may be in progress; look again in a minute:" \
    "  ./taranac cluster status"
  [ "${member}" != "${leader}" ] || step_fail "'${member}' is the leader — its database IS the cluster's, there is nothing to rebuild it from" \
    "Nothing was changed. To rebuild this machine's copy, hand the leadership over first, then rebuild it:" \
    "  ./taranac cluster switchover --to <replica>" \
    "  ./taranac cluster reinit ${member}"
  ok "leader: ${leader}, timeline ${leader_tl:-?}; ${member}${host:+ (${host})}: ${state:-?}, timeline ${tl:-none reported}"

  if [ "${state}" = streaming ] && [ -n "${tl}" ] && [ "${tl}" = "${leader_tl}" ] && [ -z "${even_if_streaming}" ]; then
    fail "${member} streams on the leader's timeline: there is nothing to cure." \
      "Rebuilding it only takes a spare away for as long as the clone runs. If you mean it anyway:" \
      "  ./taranac cluster reinit ${member} --even-if-streaming --confirm ${REINIT_CONFIRM_WORD}"
  fi

  # Done is "streaming on the leader's timeline" AFTER the rebuild, not before it: right after
  # patronictl returns, Patroni's record still shows the member as it was — on the stand it
  # read `streaming` for the first poll and a healthy member's rebuild was "done" in 1.5 s.
  # So the member must first be seen out of streaming, or its Postgres seen restarted.
  local left="" started_before=""
  if [ "${state}" = "creating replica" ]; then
    left=1
    step "Patroni is already cloning ${member} — waiting for that clone instead of starting another"
  else
    echo
    info "Rebuild ${member}'s database copy from the leader ${leader}:"
    info "  · ${member}'s database directory is DELETED, and cloned again from ${leader} (pg_basebackup),"
    info "    the way it first joined. What it holds that the leader does not is lost — on a replica, nothing."
    info "  · ${leader} and every other member are untouched; writes and authentication continue."
    info "  · Until the clone streams, ${member} is no spare. The clone takes as long as copying the"
    info "    database over the network does."
    if [ "${confirm}" != "${REINIT_CONFIRM_WORD}" ]; then
      fail "this deletes ${member}'s database copy, and needs that said explicitly." \
        "If that is what you want, re-run exactly as:" \
        "  ./taranac cluster reinit ${member} --confirm ${REINIT_CONFIRM_WORD}${even_if_streaming:+ --even-if-streaming}"
    fi

    [ "${state}" = streaming ] || left=1
    started_before="$(reinit_started_at "${api_url}")"
    # The member's slot on the leader holds WAL only for the copy this rebuild deletes, from
    # wherever that copy stopped. Kept, it goes on pinning that WAL through the whole clone, and
    # past max_slot_wal_keep_size it is invalidated (`lost`) — and Postgres keeps an invalidated
    # physical slot USABLE: the rebuilt member then streams through a slot that retains no WAL
    # for it, and cluster:slot_invalid stays open. Both seen on the stand: a slot already lost,
    # and one 2.4 GB behind that was lost during a five-minute clone. So a member that is not
    # streaming has its slot dropped now (it is idle, bar the stuck member's few-millisecond
    # retries — hence the retries here), and Patroni creates it again, fresh, within a loop.
    local slot slot_state="" try
    slot="$(reinit_slot_name "${member}")"
    if [ "${state}" != streaming ] && [ -n "${leader_host}" ]; then
      slot_state="$(reinit_slot_sql "${leader_host}" \
        "select wal_status || '|' || active from pg_replication_slots where slot_name = '${slot}'")"
    fi
    if [ -n "${slot_state}" ]; then
      for try in 1 2 3 4 5; do
        reinit_slot_sql "${leader_host}" "select pg_drop_replication_slot('${slot}')" >/dev/null && { slot_state=dropped; break; }
        sleep 1
      done
      if [ "${slot_state}" = dropped ]; then
        ok "its slot on ${leader} (${slot}) held WAL only for the copy being deleted — dropped; Patroni creates it fresh"
      else
        warn "its slot on ${leader} (${slot}) could not be dropped now (${slot_state}) — the end of this run checks it again"
      fi
    fi
    step "asking Patroni to rebuild ${member} from ${leader}"
    local out
    out="$(docker exec taranac-db patronictl -c /tmp/patroni.yml reinit "${scope}" "${member}" --force 2>&1)"
    rc=$?
    if [ "${rc}" -ne 0 ] || ! printf '%s' "${out}" | grep -q '^Success:'; then
      step_fail "Patroni did not start the rebuild (exit ${rc})" \
        "It said:" "$(printf '%s\n' "${out}" | tail -5 | sed 's/^/  | /')" \
        "Nothing was wiped unless Patroni says so above. Look at the member, then retry:" \
        "  ./taranac cluster status"
    fi
    ok "$(printf '%s\n' "${out}" | grep '^Success:' | head -1)"
    step "waiting for ${member} to stream on the leader's timeline (up to ${wait_s}s)"
  fi

  local deadline=$((SECONDS + wait_s)) last="" now_state="" started_now=""
  while :; do
    if facts="$(reinit_member_facts "${member}")"; then
      IFS='|' read -r scope leader leader_tl state role tl host api_url leader_host <<<"${facts}"
      now_state="${state:-?}${tl:+ on timeline ${tl}}"
      [ "${now_state}" = "${last}" ] || { info "Patroni: ${member} ${now_state}"; last="${now_state}"; }
      [ "${state}" = streaming ] || left=1
      if [ -z "${left}" ] && [ -n "${started_before}" ] && [ "${state}" = streaming ]; then
        started_now="$(reinit_started_at "${api_url}")"
        [ -n "${started_now}" ] && [ "${started_now}" != "${started_before}" ] && left=1
      fi
      if [ -n "${left}" ] && [ "${state}" = streaming ] && [ -n "${leader_tl}" ] && [ "${tl}" = "${leader_tl}" ]; then
        ok "${member} streams on timeline ${tl}, the leader's (${leader})"
        # The slot it streams through must hold WAL for it: `lost` (or `unreserved` while in
        # use) means invalidated — it retains nothing, and cluster:slot_invalid stays open.
        slot="$(reinit_slot_name "${member}")"
        slot_state=""
        [ -n "${leader_host}" ] && slot_state="$(reinit_slot_sql "${leader_host}" \
          "select wal_status from pg_replication_slots where slot_name = '${slot}'")"
        case "${slot_state}" in
          lost|unreserved)
            warn "but its slot on ${leader} (${slot}) is invalidated (${slot_state}): it holds no WAL for ${member}, and"
            info "cluster:slot_invalid stays open. Drop it while ${member} does not stream — Patroni creates it again:"
            info "  on ${member}:  docker stop taranac-db"
            info "  on ${leader}:  docker exec taranac-db psql -U taranac -d postgres -c \"select pg_drop_replication_slot('${slot}')\""
            info "  on ${member}:  docker start taranac-db" ;;
        esac
        echo
        return 0
      fi
    fi
    if [ "${SECONDS}" -ge "${deadline}" ]; then
      step_fail "${member} does not stream on the leader's timeline after ${wait_s}s (Patroni: ${last:-no answer})" \
        "The rebuild goes on without this command — a large database takes longer. Watch it:" \
        "  ./taranac cluster status" \
        "If it ends up 'starting' again instead, read why on ${member}:" \
        "  ./taranac diagnose --ha"
    fi
    sleep "${REINIT_POLL_S}"
  done
}

usage() {
  cat <<'USAGE'
cluster-wizard.sh — the primary-side commands of the Taranac HA setup wizard.
Reached through the bundle wrapper:  ./taranac cluster <command>

  init          Declare the cluster on this node and prepare the conversion.
                --cluster NAME        cluster name (identical on every node)
                --address ADDR        THIS node's routable address
                --name NAME           this node's cluster name (default <cluster>-node-1)
                --witness ADDR[=NAME] the 3rd etcd arbiter, on a separate host
                --node ADDR[=NAME]    another Taranac node (repeatable)
                --pg-allow-cidr LIST  pg_hba scope (default: the /24 of each address)
                --force               recreate config/cluster.yml (DISCARDS skip:)
                --yes                 non-interactive; every value must be given

                A name is chosen HERE or not at all: there is no rename, because the
                name is written into the etcd ring, the certificates and every node's
                .env — changing it later means rebuilding that machine. Omit =NAME and
                one is derived (<cluster>-node-N).

                Every command this tooling PRINTS is run through its own parser by
                tests/test_cures_are_executable.sh, so the example is one line:

                  ./taranac cluster init --witness 10.0.0.3=nacw-dc2-01 --node 10.0.0.2=nac-br-01

  add-witness   Bring the witness up and complete the conversion.
                --address ADDR        the witness host (required)
                --name NAME           its etcd member name (default from the manifest)
                --port N              broker port (default 9443)
                --timeout N           seconds to wait for the join (default 1800)
                --wait-seconds N      budget for each post-join check (default 120)

  add-node      Grow the cluster by one Taranac node.
                --address ADDR        the joining node (required)
                --name NAME           its cluster name (default derived by position)
                --port N              broker port (default 9443)
                --timeout N           seconds to wait for the join (default 1800)
                --ttl-minutes N       join-token lifetime (default 60)
                --wait-seconds N      budget for each post-join check (default 120)
                --reinstall           the node is ALREADY a member: evict it and add
                                      it again from scratch. Use after a node was
                                      rebuilt, replaced or died. Refused for the
                                      current leader (switch over first); on a node
                                      that is still streaming it must be explicit,
                                      because the cluster loses a replica until the
                                      re-clone finishes.

  remove-witness  Take the witness out of the cluster (a cluster of 3+ database
                nodes no longer needs it). Refused while it is still needed.
                --address ADDR        which member, when the ring has more than one
                                      candidate (default: the one the ring holds)
                --yes                 non-interactive; required without a terminal
                --forget ADDR         a witness already removed whose host will
                                      never run --leave (gone for good): stop
                                      the leader reporting it
                Run on any database node. It prints the one command for the
                witness host afterwards:  ./witness-join.sh --leave

  reinit MEMBER Rebuild ONE member's database copy from the leader (patronictl reinit):
                its data directory is deleted and cloned again, the way it first
                joined. The cure for a replica that can never catch up by streaming —
                diagnose --ha's [WAL-REMOVED]. Refused for the leader and for a member
                already streaming on the leader's timeline. Runs on any database node.
                --confirm WIPE-REPLICA  required: the member's data is deleted
                --wait-seconds N      how long to wait for it to stream (default 1800)
                --even-if-streaming   rebuild a member that is healthy anyway

  sync          Bring THIS node up to date with the cluster (run it on a node the
                preflight reported stale). Takes the cluster's config/cluster.yml
                (yours is kept as a .bak) and rewrites DB_HOSTS / ETCD_HOSTS in .env
                from the roster and the live ring — dropping an etcd endpoint the
                ring no longer holds (a removed witness), here and in the config of
                the Patroni running on this node. Restarts nothing; with no ring
                answer it leaves the etcd values as they are.
                --yes                 non-interactive

The cluster manifest travels with the cluster, not with one machine: every topology
command publishes its change into the replicated settings store BEFORE it makes it,
and stops — nothing changed — when it cannot. So the published copy is always the
newest, and every node takes it whole: a node with no copy, or a different one,
takes the cluster's (keeping its own file beside it as config/cluster.yml.<time>.bak).
To make an entry of yours part of it, put it in config/cluster.yml and publish:
  ./taranac cluster manifest-publish < config/cluster.yml

The order is mandatory and enforced by the mechanism, not by this script:
  ./taranac cluster init
  ./taranac cluster add-witness --address <witness>
  ./taranac cluster add-node    --address <node>          (once per node)

The operator runbook is HA.md, in this bundle.
USAGE
}


# =============================================================================
# sync — bring THIS node's topology up to date with the primary's
# =============================================================================
# Adding a node makes every node that joined earlier out of date, by construction.
# The wizard deliberately never writes a live member's .env from the primary — a
# surprise write during someone else's join is the worst possible moment — so the
# update has to be an action taken ON the node, by the operator, when they choose.
# That is this command.
#
# 🔑 The reference is read from the REPLICATED heartbeat, not fetched over a new
# channel: every node already publishes its own topology into node_config_reports
# (service_health.py), the write routes to the primary and replicates back here. So
# this node can read what the primary says about itself out of its OWN database —
# no port, no token, no second protocol, and it works from any member.
# The manifest half of sync is the same rule every topology command applies:
# ensure_manifest takes the cluster's copy whole (this node's file kept as a .bak),
# restores a missing one, and publishes this node's copy when the cluster has none.
sync_manifest() { ensure_manifest; }

cmd_sync() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y)  ASSUME_YES=1; shift ;;   # the GLOBAL confirm() reads, not a local
      -h|--help) usage; exit 0 ;;
      *) fail "unknown option '$1' for 'cluster sync'." "It takes only --yes." ;;
    esac
  done
  require_converted
  STEP_TOTAL=3; STEP_NO=0

  step "reconciling config/cluster.yml with the copy the cluster publishes"
  sync_manifest

  # 🔑 The reference is DERIVED, never copied from a peer's .env.
  #
  # "Take the values from the primary" is wrong, and wrong in a way that destroys
  # information: leadership moves. A node that joined early, never learned about a
  # later member, and then won a failover would become the reference and propagate
  # its SHORTER list — every peer would forget a node that really exists. Seen
  # exactly that way on the stand: the ex-primary knew about node-6, the new primary
  # did not, and syncing "from the primary" would have deleted it.
  #
  # So build the truth from sources that are authoritative by construction and the
  # same on every node:
  #   DB_HOSTS    ← cluster_nodes, the replicated roster of nodes that actually
  #                 completed a join. Every member reads the identical table.
  #   ETCD_HOSTS  ← the LIVE etcd ring. It is the ring itself talking, it includes
  #                 the witness (which has no roster row), and Raft keeps it current.
  # Neither can be stale on one node and fresh on another, so there is no reference
  # to choose and no direction to get backwards.

  step "reading the cluster's own record of who is in it, and the live etcd ring"
  # The linearizable read FIRST (etcd_quorum_read): a member list read after it is the
  # committed membership, one read before it may be this member's stale view.
  local quorum=""
  etcd_quorum_read && quorum=1
  derive_topology
  [ -n "${DERIVED_DB}" ] || step_fail "the node roster came back empty" \
    "This node's database did not answer, so there is nothing authoritative to build from." \
    "Cure: check it is up, then retry:" \
    "  ./taranac ps" \
    "  ./taranac cluster status"
  local want_db="${DERIVED_DB}" want_etcd="" want_ring="${DERIVED_RING}"
  ok "${DERIVED_ROSTER_COUNT} node(s) in the roster"
  # ETCD_HOSTS is RECONCILED, not replaced (reconcile_etcd_hosts): an entry stays while
  # the ring — or the manifest just adopted above — proves it, an entry nothing proves
  # is dropped — a removed witness, above all, which every node but the one
  # remove-witness ran on still names — and only an endpoint the ring advertises is
  # added. Nothing is decided from a ring that did not answer, or answered without a
  # quorum: its member list could be one member's stale view, and a list shorter than
  # the truth is the fault being repaired.
  local declared=""
  if [ -z "${DERIVED_ROWS}" ]; then
    want_ring=""
    warn "the etcd ring did not answer — ETCD_HOSTS and ETCD_INITIAL_CLUSTER are left as they are"
  elif [ -z "${quorum}" ]; then
    want_ring=""
    warn "the etcd ring has no quorum from here (a linearizable read failed) — ETCD_HOSTS and ETCD_INITIAL_CLUSTER are left as they are"
  else
    local cm_rows kept_host kept_role
    cm_rows="$(cm list 2>/dev/null || true)"
    declared="$(printf '%s\n' "${cm_rows}" | cut -f2)"
    want_etcd="$(reconcile_etcd_hosts "$(getenv ETCD_HOSTS)" "${DERIVED_ROWS}" "${declared}")"
    ok "${DERIVED_RING_COUNT} etcd client endpoint(s) in the ring"
    # Kept on the manifest's word alone — right for a join in flight, wrong for a member
    # removed by hand, so the run names it and the command that finishes a removal.
    while IFS="$(printf '\t')" read -r kept_host kept_role; do
      [ -n "${kept_host}" ] || continue
      warn "kept ${kept_host}: declared in config/cluster.yml but not in the etcd ring"
      case "${kept_role}" in
        witness) info "  if it was removed:  ./taranac cluster remove-witness --address ${kept_host}" ;;
        *)       info "  if it was removed:  ./taranac cluster remove-node --address ${kept_host}" ;;
      esac
    done <<EOF
$(declared_only_hosts "${want_etcd}" "${DERIVED_ROWS}" "${cm_rows}")
EOF
  fi
  # ETCD_INITIAL_CLUSTER is read when a member's etcd starts on an EMPTY data
  # directory, and `add-node` hands it to the JOINING node as-is; a stale one is a
  # member that cannot come back and a join that cannot succeed. Rebuilt only when
  # the ring answered in full (derive_topology).
  if [ -z "${want_ring}" ] && [ -n "${want_etcd}" ]; then
    warn "a ring member has no name or peer URL yet — ETCD_INITIAL_CLUSTER will be left as it is"
  fi

  step "comparing with this node's .env"
  # TARANAC_HA is included because the preflight can flag it and this command is the
  # cure it prints — a cure that does not cover what it is prescribed for is worse
  # than none, because the operator runs it, is told "nothing to do", and is left
  # exactly where they started. On a node that is in the cluster the value is not a
  # matter of opinion: it is 1.
  local changes="" key want have
  for key in DB_HOSTS ETCD_HOSTS ETCD_INITIAL_CLUSTER TARANAC_HA; do
    case "${key}" in
      DB_HOSTS)             want="${want_db}" ;;
      ETCD_HOSTS)           want="${want_etcd}" ;;
      ETCD_INITIAL_CLUSTER) want="${want_ring}" ;;
      TARANAC_HA)           want="1" ;;
    esac
    [ -n "${want}" ] || continue
    have="$(getenv "${key}")"
    [ "${want}" = "${have}" ] && continue
    printf '\n   · %s\n       now:  %s\n       new:  %s\n' "${key}" "${have:-(unset)}" "${want}"
    changes="${changes}${key}=${want}"$'\n'
  done
  # The same list in the config file of the Patroni running here (apply_patroni_etcd_hosts
  # says why a file and not a restart). Only from a ring that proved it, like .env's.
  local patroni_want="" patroni_change=""
  if [ -n "${want_etcd}" ]; then
    if read_patroni_etcd_hosts; then
      patroni_want="$(reconcile_etcd_hosts "${PATRONI_HAVE}" "${DERIVED_ROWS}" "${declared}")"
      if [ -n "${patroni_want}" ] && [ "${PATRONI_HAVE}" != "${patroni_want}" ]; then
        printf '\n   · %s\n       now:  %s\n       new:  %s\n' \
          "etcd3.hosts of the Patroni running here (${PATRONI_CONF_IN_DB} in taranac-db)" "${PATRONI_HAVE}" "${patroni_want}"
        patroni_change=1
      fi
      if [ -n "${patroni_want}" ] && [ -n "${PATRONI_READS}" ] && [ "${PATRONI_NEXT}" != "${patroni_want}" ]; then
        printf '\n   · %s\n       now:  %s\n       new:  %s\n' \
          "the list taranac-db's Patroni starts from after a container restart" "${PATRONI_NEXT:-(unset)}" "${patroni_want}"
        patroni_change=1
      fi
      if [ -n "${patroni_want}" ] && [ -z "${patroni_change}" ] && patroni_needs "${patroni_want}"; then
        printf '\n   · %s\n' "${PATRONI_OVERRIDE_IN_DB} in taranac-db repeats the container's own list — removed"
        patroni_change=1
      fi
    else
      info "Patroni here: ${PATRONI_UNREAD}"
    fi
  fi
  if [ -z "${changes}" ] && [ -z "${patroni_change}" ]; then
    ok "this node already matches what the cluster reports — nothing to do"
    return 0
  fi

  echo
  info "Only THIS node is written (.env, and Patroni's config file); no other member is touched, and nothing is restarted."
  confirm "Apply these to this node?" || fail "nothing was changed."
  local line etcd_before etcd_said
  etcd_before="$(getenv ETCD_HOSTS)"
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    setenv "${line%%=*}" "${line#*=}"
  done <<EOF
${changes}
EOF
  case "${changes}" in *ETCD_HOSTS=*)
    etcd_said="$(csv_change_line "${etcd_before}" "${want_etcd}")"
    ok "ETCD_HOSTS: ${etcd_said:-rewritten as the ring states it}" ;;
  esac
  [ -z "${patroni_change}" ] || apply_patroni_etcd_hosts "${patroni_want}"
  # 🔑 No recreate — not even of api. These are BOOTSTRAP lists: write routing
  # follows the replicated roster at runtime, so no running process needs them, and
  # ETCD_HOSTS / PG_ALLOW_CIDR are in the environment of the postgres (Patroni)
  # container — recreating it on the leader is an unplanned failover. A bare
  # `up -d` here used to do exactly that. The updater re-derives these values right
  # before its own planned restart, which is when they are next read.
  [ -z "${changes}" ] || ok ".env updated — read at this node's next planned restart (no container was recreated)"
  echo
}

case "${1:-}" in
  init)           shift; cmd_init "$@" ;;
  add-witness)    shift; cmd_add_witness "$@" ;;
  add-node)       shift; cmd_add_node "$@" ;;
  remove-witness) shift; cmd_remove_witness "$@" ;;
  sync)           shift; cmd_sync "$@" ;;
  reinit)         shift; cmd_reinit "$@" ;;
  # Internal, for cluster-remove.sh: the manifest half of an eviction, under the
  # same rule as every command here (take the cluster's copy, edit, publish first).
  manifest-remove) shift; cmd_manifest_remove "$@" ;;
  -h|--help|"")   usage ;;
  *)
    fail "unknown command 'cluster $1'." \
      "This wizard handles: init, add-witness, add-node, remove-witness, sync, reinit." \
      "Everything else under 'cluster' (status, join-token, register, revoke," \
      "decommission) is handled by the api container — run  ./taranac cluster --help."
    ;;
esac
