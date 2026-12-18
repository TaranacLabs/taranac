#!/usr/bin/env bash
# ha-etcd-ca.sh — the etcd client-TLS certificate authority for a Taranac HA cluster.
#
# Client TLS (Patroni ↔ etcd, port 2379) is ONE-WAY (server-only): every etcd member
# presents a CA-signed server cert; clients (Patroni, etcdctl, the healthcheck, the
# entrypoint DCS probe) VERIFY it against the shared CA and present NO client cert
# (docs/spec/backend/infra/cluster.md). That needs exactly one shared secret provisioned out-of-band
# BEFORE etcd starts: the etcd CA. This tool is that CA.
#
# It is part of the unified "cluster secret set" (ha.md §12): the seed (ha-convert)
# generates the CA + its own leaf; a joining node's leaf is signed by a member that
# holds the CA, and the join hands every member — the witness too — the CA key, wrapped.
# Since 1.3.3 each member's etcd-agent container renews its own leaf with that key.
# The CA key (ca.key) is the highest-value secret here: archive it like MASTER_KEY.
#
# Two ways to get a node its leaf:
#   * `issue`  — the seed makes the key AND the cert, and the operator SCPs both over.
#                Still used by `ha-convert.sh --prepare` to pre-issue leaves.
#   * `make-csr` + `sign-csr` — the JOINING node makes its own key and a CSR, the seed
#                signs it. The private key never travels; a signed cert is not a secret.
#                This is what the HA wizard's broker uses (docs/spec/backend/infra/cluster.md, "CSR instead of
#                SCP") and it is the reason the witness no longer needs an SCP step.
#
# Layout (relative to the bundle dir):
#   config/etcd-ca/{ca.crt,ca.key}   ← CA (every member; mounted into its etcd-agent only)
#   config/etcd-tls/{ca.crt,etcd-server.crt,etcd-server.key}  ← this node's deployed set (RO-mounted)
#
# Usage:
#   ha-etcd-ca.sh init-ca  <ca-dir>
#       Create ca.key + ca.crt in <ca-dir> if absent (idempotent — never clobbers a
#       usable CA). 10-year CA. A CA that OpenSSL itself rejects is moved aside to
#       <ca-dir>.unusable-<UTC time>, and a new one made. Prints a status line.
#
#   ha-etcd-ca.sh issue    <ca-dir> <out-dir> <cn> <san-csv>
#       Issue an etcd server leaf signed by the CA in <ca-dir> into <out-dir>:
#       etcd-server.crt + etcd-server.key (+ a copy of ca.crt). <san-csv> is a
#       comma-separated list of DNS names and/or IPv4 addresses that the cert must
#       cover — ALWAYS the node's routable NODE_ADDRESS, plus 127.0.0.1 + localhost for
#       the in-container healthcheck. 825-day leaf.
#
#   ha-etcd-ca.sh make-csr <out-dir> <cn>
#       RUNS ON THE JOINING NODE (no CA needed, none present). Generates
#       <out-dir>/etcd-server.key (2048, mode 0600 — it stays here forever) and
#       <out-dir>/etcd-server.csr, and prints the CSR path on stdout (status goes to
#       stderr, so a caller can capture the path with $(...)). Re-running reuses an
#       existing key rather than clobbering it — a new key would silently invalidate a
#       leaf that has already been signed.
#       Takes NO SAN list ON PURPOSE: the addresses a cert may carry are the SIGNER's
#       decision, not the requester's (see sign-csr).
#
#   ha-etcd-ca.sh sign-csr <ca-dir> <csr-file> <out-file> <san-csv>
#       RUNS ON THE SEED. Signs <csr-file> with the CA in <ca-dir> and writes the leaf
#       to <out-file>. 825-day leaf, same extensions as `issue`.
#       The SANs come from <san-csv> — the signer's argument — and NEVER from the CSR.
#
# Requires: openssl. Safe to re-run. Never touches a running container.
set -euo pipefail

CA_DAYS=3650
LEAF_DAYS=825

die() { echo "ha-etcd-ca: $*" >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || die "openssl not found (required to manage etcd TLS certs)."

# Run openssl, keeping its stderr quiet on success but SURFACING it on failure (#31).
# The old code piped every openssl call to 2>/dev/null, so a real error — most often
# "permission denied" writing into a config/etcd-tls that Docker had already created
# root-owned on a prior RO mount — vanished into a bare `set -e` exit 1 that looked
# like the tool itself was broken. Capture stderr, echo it verbatim on a non-zero exit.
run_openssl() {
  local errf rc=0
  errf="$(mktemp)"
  openssl "$@" 2>"$errf" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "ha-etcd-ca: openssl failed (exit $rc): openssl $*" >&2
    sed 's/^/ha-etcd-ca:   /' "$errf" >&2
    rm -f "$errf"
    exit "$rc"
  fi
  rm -f "$errf"
}

# The CA MUST carry basicConstraints=CA:TRUE + keyUsage=keyCertSign, or Python's ssl
# layer (urllib3 — Patroni's etcd client) rejects it with "CA cert does not include key
# usage extension" and the whole cluster wedges. Proven in deploy/ha-dcs-spike.
# The archive carries config/etcd-ca (HA.md §7): losing one machine must never
# leave a cluster unable to admit or replace a node. That only works if the api
# container can READ the key — it runs as gid 999, while everything here is written
# 0600 under the operator's own uid. Granting it at creation is the only moment
# that costs nothing; leaving it for the operator is what produced an HA install
# whose every backup silently skipped the CA (found at a customer, 1.2.7).
#
# Sourced, not reimplemented: one definition of "readable by the api" (group + mode
# + the sudo ladder for a non-root operator) shared with install.sh and the updater.
#
# The helper is this file's neighbour in lib/, found from this file — never from an
# environment variable (SCRIPT_DIR is the install root in install.sh; leaked into this
# process it would point the lookup at the root, miss, and close the CA to the api
# without a word). A copy of this script staged on its own (the join channel's
# tests) has no neighbour: said, not silently skipped, and the CA is still made.
_secure_for_backup() {  # <dir>
  local helper
  helper="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/env-secrets.sh"
  [ -f "$helper" ] || {
    echo "ha-etcd-ca: ${helper} is missing — $1 is not opened to the api container, so a backup will skip it. Refresh the bundle." >&2
    return 0
  }
  # shellcheck source=/dev/null
  . "$helper" 2>/dev/null || return 0
  type secure_host_dir >/dev/null 2>&1 || return 0
  secure_host_dir "$1" "$(basename "$1")" || true
}

# The deployed set's directory (config/etcd-tls) must be traversable by the api
# container (uid/gid 999): the leader's ring reconcile reads ca.crt from it through
# the read-only ./config mount to verify each member over client TLS. A directory
# created under a strict umask — the operator's, or one a calling script set earlier
# and never restored — would be 0700 and hide a world-readable ca.crt behind it.
# Only the directory is widened: etcd-server.key inside stays 0600.
_traversable_dir() {  # <dir>
  chmod a+rx "$1" 2>/dev/null || true
}

# A leaf's serial: 128 random bits, not `-CAcreateserial`. Every member signs with the
# shared CA (and since 1.3.3 each member's etcd-agent renews its own leaf), so there is
# no single counter to keep — and the counter file, ca.srl, was written 0600 into
# config/etcd-ca under umask 077, where the api's group could not read it: the backup
# reads that directory all or nothing, so the CA key left the archive with it.
random_serial() { printf '0x%s' "$(openssl rand -hex 16)"; }

# Does OpenSSL on this host accept <cert> under the trust anchor <ca-file>? Its own
# words land in VERIFY_OUT either way. Success is the exit code AND the "<cert>: OK"
# line: the check stands in for every client of the cluster, so it does not lean on
# one sign alone. [flags…] go to `openssl verify` as they are.
VERIFY_OUT=""
_verifies() {  # <ca-file> <cert> [flags…]
  local ca="$1" crt="$2" rc=0
  shift 2
  VERIFY_OUT="$(openssl verify "$@" -CAfile "$ca" "$crt" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && printf '%s\n' "$VERIFY_OUT" | grep -qF "$crt: OK"
}

# A CA a client can use, judged by OpenSSL as a trust anchor of itself. -no_check_time:
# a CA past its end is still a whole CA, and replacing one is the operator's decision
# (HA.md, "expired etcd CA") — it is never moved aside behind their back.
# → 0 = usable; 1 = OpenSSL checked it and refused it — it reports a certificate error
# ("error <n> at <depth> depth lookup: …"), the one verdict a CA is moved aside on;
# 2 = the check itself did not run (an option this openssl does not know, a file it
# cannot read): no verdict about the CA at all, so nothing may be done to it.
_ca_usable() {  # <ca-dir>
  _verifies "$1/ca.crt" "$1/ca.crt" -no_check_time && return 0
  printf '%s\n' "$VERIFY_OUT" | grep -qE '^error [0-9]+ at [0-9]+ depth lookup' && return 1
  return 2
}

# Not one OpenSSL refused — one it could not ask. Its words, and the CA left alone.
_unchecked_die() {  # <what> <ca-dir> <what is left as it is>
  printf '%s\n' "$VERIFY_OUT" | sed 's/^/ha-etcd-ca:   /' >&2
  die "$1: could not check the CA in $2 — 'openssl verify' did not run ($(openssl version 2>/dev/null), above). $3 Check the openssl on this host, then run it again."
}

# A CA past its end signs nothing that verifies, and neither init-ca (which leaves an
# expired CA as it is) nor rotate-ca (which needs members that still verify each other)
# replaces it: that is done by hand, on every member — HA.md, "expired etcd CA". Said
# before anything is signed, rather than as a strict-verify failure that names the
# wrong cure. A ca.crt openssl cannot read is left to the signing step to report.
_ca_current_or_die() {  # <what> <ca-dir>
  openssl x509 -in "$2/ca.crt" -noout -checkend 0 >/dev/null 2>&1 && return 0
  openssl x509 -in "$2/ca.crt" -noout >/dev/null 2>&1 || return 0
  die "$1: the CA in $2 has expired ($(openssl x509 -in "$2/ca.crt" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')) — nothing it signs verifies, so nothing was signed. 'init-ca' leaves an expired CA as it is and './taranac cluster rotate-ca' cannot replace one: put a new CA in place on every member by hand, as HA.md describes under \"expired etcd CA\"."
}

init_ca() {  # <ca-dir>
  local cadir="$1" cnf aside f urc
  [ -n "$cadir" ] || die "init-ca: <ca-dir> required"
  mkdir -p "$cadir"
  # next.crt/next.key exist only while `./taranac cluster rotate-ca` is under way. A cluster
  # is being made here, so there is no rotation: these are debris of an earlier cluster on
  # this machine, and left in place they would look like a rotation cut short to the next one.
  if [ -e "$cadir/next.crt" ] || [ -e "$cadir/next.key" ]; then
    rm -f "$cadir/next.crt" "$cadir/next.key"
    echo "ha-etcd-ca: removed next.crt/next.key from $cadir — left by a CA rotation of an earlier cluster."
  fi
  if [ -s "$cadir/ca.crt" ] && [ -s "$cadir/ca.key" ]; then
    urc=0; _ca_usable "$cadir" || urc=$?
    case "$urc" in
      0) echo "ha-etcd-ca: CA already present in $cadir — leaving it as-is."
         return 0 ;;
      1) ;;
      *) _unchecked_die init-ca "$cadir" "The CA was left as it is." ;;
    esac
    # A CA OpenSSL rejects as its own anchor signs nothing any client accepts — the one
    # made on an OpenSSL 1.1 host before this release carries every extension twice, and
    # Python, Go (etcdctl), cryptography and OpenSSL 1.1 and 3 all refuse it. Moved aside,
    # never deleted: a tool does not destroy a key, and the operator may want to look.
    aside="${cadir%/}.unusable-$(date -u +%Y%m%dT%H%M%SZ)"
    ( umask 077; mkdir -p "$aside" ) || die "init-ca: cannot create $aside to move the unusable CA aside — check the path and permissions."
    chmod "$(stat -c '%a' "$cadir")" "$aside" 2>/dev/null || true
    for f in ca.crt ca.key ca.srl; do
      [ -e "$cadir/$f" ] && { mv -f "$cadir/$f" "$aside/$f" || die "init-ca: cannot move $cadir/$f to $aside."; }
    done
    echo "ha-etcd-ca: the CA in $cadir is one OpenSSL rejects ($(printf '%s\n' "$VERIFY_OUT" | grep -m1 -iE 'error|invalid' | sed 's/^ *//')) — it can sign nothing a client accepts; moved it to $aside and made a new one."
  fi
  umask 077
  # The CA's whole configuration is this file — never the host's openssl.cnf. OpenSSL 1.1
  # (RHEL 8, Ubuntu 20.04, Debian 11) ADDS -addext to the x509_extensions of the system
  # config instead of replacing them, and its v3_ca already states basicConstraints and
  # the key identifiers: the CA came out with each of them twice, and every client
  # rejects such a certificate. With its own -config the CA is the same on 1.1 and 3.x.
  # authorityKeyIdentifier is stated so it is there on both (3.x adds one by itself,
  # 1.1 does not); a strict verifier needs none on a root, so this is parity, not need.
  # The name is its own, as rotate-ca gives its CAs: a member's certificate from a release
  # before the key identifiers were stated may carry no authority key identifier, so
  # OpenSSL picks its issuer by NAME, and two CAs named alike in one trust bundle would
  # have it try the wrong one.
  cnf="$(mktemp)"; trap 'rm -f "$cnf"' RETURN
  {
    echo "[req]"; echo "distinguished_name=dn"; echo "x509_extensions=v3_ca"; echo "prompt=no"
    echo "[dn]"; echo "CN=taranac-etcd-ca-$(date -u +%Y%m%d)-$(openssl rand -hex 2)"
    echo "[v3_ca]"
    echo "basicConstraints=critical,CA:TRUE"
    echo "keyUsage=critical,keyCertSign,cRLSign"
    echo "subjectKeyIdentifier=hash"
    echo "authorityKeyIdentifier=keyid:always"
  } > "$cnf"
  run_openssl genrsa -out "$cadir/ca.key" 4096
  run_openssl req -x509 -new -nodes -config "$cnf" -key "$cadir/ca.key" -sha256 -days "$CA_DAYS" \
    -out "$cadir/ca.crt"
  chmod 600 "$cadir/ca.key"; chmod 644 "$cadir/ca.crt"
  # Its own output checked by the host's own OpenSSL: no command here used to, and that
  # is how a CA every client refuses was made on half the supported hosts since the
  # first HA release. An OpenSSL that still gets it wrong leaves nothing behind.
  urc=0; _ca_usable "$cadir" || urc=$?
  if [ "$urc" -ne 0 ]; then
    rm -f "$cadir/ca.crt" "$cadir/ca.key"
    [ "$urc" -eq 1 ] || _unchecked_die init-ca "$cadir" "The CA it had just made was removed: an unchecked CA is not left behind."
    printf '%s\n' "$VERIFY_OUT" | sed 's/^/ha-etcd-ca:   /' >&2
    die "init-ca: the CA OpenSSL on this host just made does not verify as its own anchor (above) — removed it. Run init-ca on a host with another OpenSSL, and report this OpenSSL version: $(openssl version 2>/dev/null)."
  fi
  _secure_for_backup "$cadir"
  echo "ha-etcd-ca: generated a new etcd CA in $cadir (ca.crt + ca.key). Every node receives a copy when it joins, so the cluster can still admit nodes after any single machine is lost."
}

# Every leaf this tool signs is checked the way the strictest client checks it (Python
# 3.13+ — Patroni's etcd client, the api, the agent — verifies with X509_STRICT), and a
# leaf that does not pass is not left behind. With the extensions stated here that
# fails only when the CA itself is unusable. The leaf is checked where it was made — a
# directory of its own beside the output (_staging) — so a refusal leaves whatever pair
# the output already held exactly as it was.
_leaf_or_die() {  # <what> <ca-dir> <leaf file>
  _verifies "$2/ca.crt" "$3" -x509_strict && return 0
  printf '%s\n' "$VERIFY_OUT" | sed 's/^/ha-etcd-ca:   /' >&2
  die "$1: the certificate just signed does not verify strictly against $2/ca.crt (above) — not written, and nothing already there was touched. The CA in $2 is not one a strict client accepts. One made on an OpenSSL 1.1 host before 1.4.0 is replaced by 'ha-etcd-ca.sh init-ca $2'; the CA of a cluster that runs is replaced on every member with './taranac cluster rotate-ca'."
}

# A private directory beside the output, on its filesystem — so moving what was made
# into place is a rename — removed on every way out, a die included (the EXIT trap: a
# die never returns). It may hold a fresh private key, hence 0700 (mktemp's own).
STAGE=""
_staging() {  # <dir it goes beside, which exists> → STAGE
  STAGE="$(mktemp -d "${1%/}/.ha-etcd-ca.XXXXXX")" || die "cannot create a working directory in $1 — check the path and permissions."
  trap 'rm -rf "$STAGE"' EXIT
}

issue() {  # <ca-dir> <out-dir> <cn> <san-csv>
  local cadir="$1" outdir="$2" cn="$3" sans="$4" cnf tok dn=0 ip=0
  [ -n "$cadir" ] && [ -n "$outdir" ] && [ -n "$cn" ] && [ -n "$sans" ] \
    || die "issue: usage: issue <ca-dir> <out-dir> <cn> <san-csv>"
  [ -s "$cadir/ca.crt" ] && [ -s "$cadir/ca.key" ] || die "issue: no CA in $cadir — run 'init-ca $cadir' first."
  _ca_current_or_die issue "$cadir"
  mkdir -p "$outdir"
  _traversable_dir "$outdir"
  cnf="$(mktemp)"; trap 'rm -f "$cnf" "$cnf.csr"' RETURN
  {
    echo "[req]"; echo "distinguished_name=dn"; echo "req_extensions=v3"; echo "prompt=no"
    echo "[dn]"; echo "CN=$cn"
    echo "[v3]"
    echo "basicConstraints=CA:FALSE"
    echo "keyUsage=critical,digitalSignature,keyEncipherment"
    echo "extendedKeyUsage=serverAuth"       # one-way TLS: etcd is the server; no clientAuth
    echo "subjectAltName=@san"
    # The certificate's own section: the request's plus the key identifiers, which a
    # request cannot carry (an AKI needs the issuer). Stated, not left to the default:
    # OpenSSL 1.1 writes none, and Python's ssl — Patroni's etcd client, the api, the
    # agent — refuses a leaf without an AKI since 3.13 ("Missing Authority Key Identifier").
    echo "[v3_cert]"
    echo "basicConstraints=CA:FALSE"
    echo "keyUsage=critical,digitalSignature,keyEncipherment"
    echo "extendedKeyUsage=serverAuth"
    echo "subjectKeyIdentifier=hash"
    echo "authorityKeyIdentifier=keyid"
    echo "subjectAltName=@san"
    echo "[san]"
  } > "$cnf"
  # SAN classification: IPv4 → IP SAN, everything else → DNS SAN. IPv6 literals are NOT
  # detected (they'd become a DNS SAN and fail IP verification) — client-TLS assumes an
  # IPv4 or hostname NODE_ADDRESS. IP-SAN verification via Python's ssl/urllib3 (exactly
  # Patroni's etcd client) is proven; see ha.md §7.3.
  local IFS=,
  for tok in $sans; do
    tok="$(printf '%s' "$tok" | tr -d '[:space:]')"
    [ -n "$tok" ] || continue
    if printf '%s' "$tok" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
      ip=$((ip+1)); echo "IP.$ip=$tok" >> "$cnf"
    else
      dn=$((dn+1)); echo "DNS.$dn=$tok" >> "$cnf"
    fi
  done
  unset IFS
  umask 077
  # Made and checked in a directory of its own; the key and the certificate move into
  # <out-dir> together, and only once the certificate verifies — a refusal or a failed
  # openssl leaves the pair already there untouched, never a new key beside an old leaf.
  _staging "$outdir"
  run_openssl genrsa -out "$STAGE/etcd-server.key" 2048
  run_openssl req -new -key "$STAGE/etcd-server.key" -config "$cnf" -out "$cnf.csr"
  run_openssl x509 -req -in "$cnf.csr" -CA "$cadir/ca.crt" -CAkey "$cadir/ca.key" \
    -set_serial "$(random_serial)" -days "$LEAF_DAYS" -sha256 -extensions v3_cert -extfile "$cnf" \
    -out "$STAGE/etcd-server.crt"
  _leaf_or_die issue "$cadir" "$STAGE/etcd-server.crt"
  chmod 600 "$STAGE/etcd-server.key"; chmod 644 "$STAGE/etcd-server.crt"
  mv -f "$STAGE/etcd-server.key" "$outdir/etcd-server.key"
  mv -f "$STAGE/etcd-server.crt" "$outdir/etcd-server.crt"
  cp -f "$cadir/ca.crt" "$outdir/ca.crt"
  chmod 644 "$outdir/ca.crt"
  echo "ha-etcd-ca: issued etcd server leaf for CN=$cn (SAN=$sans) → $outdir/{etcd-server.crt,etcd-server.key,ca.crt}"
}

# ─────────────────────────────────────────────────────────────────────────────────────
# CSR flow (docs/spec/backend/infra/cluster.md, "CSR instead of SCP"): key on the node, CA on the seed.
# ─────────────────────────────────────────────────────────────────────────────────────

# make-csr runs on the JOINING node, which has no CA and never will. It produces a key
# that stays put and a request that is safe to hand to anyone.
#
# It deliberately writes NO subjectAltName into the request. Not because openssl would
# honour one (it would not — see sign_csr), but because putting a SAN here would tell
# every future reader that the requester gets a say in its own identity. It does not.
make_csr() {  # <out-dir> <cn>
  local outdir="$1" cn="$2" cnf
  [ -n "$outdir" ] && [ -n "$cn" ] \
    || die "make-csr: usage: make-csr <out-dir> <cn>"
  mkdir -p "$outdir" || die "make-csr: cannot create $outdir — check the path and permissions."
  _traversable_dir "$outdir"
  cnf="$(mktemp)"; trap 'rm -f "$cnf"' RETURN
  {
    echo "[req]"; echo "distinguished_name=dn"; echo "prompt=no"
    echo "[dn]"; echo "CN=$cn"
  } > "$cnf"
  umask 077
  # Reuse an existing key. Regenerating it would leave the node holding a key that does
  # not match the certificate the seed already signed for it — a failure that shows up
  # only as an etcd TLS handshake error hours later, which is a miserable way to find it.
  if [ -s "$outdir/etcd-server.key" ]; then
    echo "ha-etcd-ca: reusing the existing private key in $outdir (a new one would orphan any leaf already signed for it)." >&2
  else
    run_openssl genrsa -out "$outdir/etcd-server.key" 2048
  fi
  run_openssl req -new -key "$outdir/etcd-server.key" -config "$cnf" -out "$outdir/etcd-server.csr"
  chmod 600 "$outdir/etcd-server.key"; chmod 644 "$outdir/etcd-server.csr"
  # stdout = the path (machine), stderr = the story (human). The broker captures $(...).
  echo "ha-etcd-ca: CN=$cn — private key stays in $outdir/etcd-server.key (never copy it anywhere); send only the CSR." >&2
  echo "$outdir/etcd-server.csr"
}

sign_csr() {  # <ca-dir> <csr-file> <out-file> <san-csv>
  local cadir="$1" csr="$2" out="$3" sans="$4" cnf tok dn=0 ip=0 subj alg bits min outdir
  [ -n "$cadir" ] && [ -n "$csr" ] && [ -n "$out" ] && [ -n "$sans" ] \
    || die "sign-csr: usage: sign-csr <ca-dir> <csr-file> <out-file> <san-csv>"
  [ -s "$cadir/ca.crt" ] && [ -s "$cadir/ca.key" ] || die "sign-csr: no CA in $cadir — run 'init-ca $cadir' first."
  [ -s "$csr" ] || die "sign-csr: '$csr' is missing or empty — the joining node produces it with 'ha-etcd-ca.sh make-csr'."
  _ca_current_or_die sign-csr "$cadir"

  # A CSR is UNTRUSTED INPUT — it arrives over the network from a machine that is not
  # yet a cluster member. Parse it defensively before the CA key is anywhere near it.
  # `req -verify` checks the request's self-signature, i.e. that the sender actually
  # holds the private key for the public key it is asking us to certify.
  openssl req -in "$csr" -noout -verify >/dev/null 2>&1 \
    || die "sign-csr: '$csr' is not a valid PKCS#10 request, or its self-signature does not verify. Have the node regenerate it with 'ha-etcd-ca.sh make-csr'."

  # Refuse a weak key. The requester chooses its own key strength, so this is the only
  # place it can be policed; signing a 512-bit key would produce a CA-blessed cert that
  # is trivially forgeable and would then be trusted by every member of the cluster.
  alg="$(openssl req -in "$csr" -noout -text | sed -n 's/.*Public Key Algorithm: *//p' | head -1)"
  bits="$(openssl req -in "$csr" -noout -text | sed -n 's/.*Public-Key: *(\([0-9]*\) bit).*/\1/p' | head -1)"
  case "$alg" in
    rsaEncryption|dsaEncryption) min=2048 ;;
    id-ecPublicKey)              min=256 ;;
    *) die "sign-csr: unsupported public key algorithm '${alg:-unknown}' in '$csr'. Regenerate the request with 'ha-etcd-ca.sh make-csr' (RSA-2048)." ;;
  esac
  [ -n "$bits" ] && [ "$bits" -ge "$min" ] 2>/dev/null \
    || die "sign-csr: refusing to sign a ${bits:-?}-bit $alg key (minimum $min). Regenerate the request with 'ha-etcd-ca.sh make-csr'."

  # The subject is read for the LOG LINE ONLY. It is whatever the requester typed; it
  # carries no authority and is not used to derive anything.
  subj="$(openssl req -in "$csr" -noout -subject 2>/dev/null | sed 's/^subject= *//')"

  outdir="$(dirname "$out")"
  mkdir -p "$outdir" || die "sign-csr: cannot create $outdir — check the path and permissions."

  # ══ THE LOAD-BEARING RULE ═════════════════════════════════════════════════════════
  # The SANs are written HERE, from the <san-csv> the SIGNER passed, and are never read
  # out of the CSR. Client TLS is one-way: a member's identity IS the set of addresses
  # in its certificate. Honouring a requester-supplied subjectAltName would let a
  # joining node mint itself a cert for any address it names — including an existing
  # member's — and then impersonate that member to every Patroni/etcdctl client in the
  # cluster, which verifies only "signed by our CA, address matches". The seed already
  # knows the right address: it issued the join token FOR that address.
  # openssl's default is on our side (`x509 -req` copies no extensions from the CSR),
  # but "the default protects us" is not a security control — the -extfile below is the
  # control, and -copy_extensions none locks the default down explicitly where the
  # installed openssl is new enough to accept the flag.
  # ══════════════════════════════════════════════════════════════════════════════════
  cnf="$(mktemp)"; trap 'rm -f "$cnf"' RETURN
  {
    echo "[v3]"
    echo "basicConstraints=CA:FALSE"
    echo "keyUsage=critical,digitalSignature,keyEncipherment"
    echo "extendedKeyUsage=serverAuth"       # one-way TLS: etcd is the server; no clientAuth
    echo "subjectKeyIdentifier=hash"         # key identifiers stated: see issue()
    echo "authorityKeyIdentifier=keyid"
    echo "subjectAltName=@san"
    echo "[san]"
  } > "$cnf"
  # Same SAN classification as issue() — IPv4 → IP SAN, everything else → DNS SAN, no
  # IPv6 literals. Duplicated rather than factored out on purpose: issue() is the path
  # `ha-convert.sh --prepare` depends on and it works; a shared helper would put a
  # working production path at risk to save nine lines. test_ha_etcd_ca_csr.sh asserts
  # that both paths still emit identical extensions, so a divergence cannot go unseen.
  local IFS=,
  for tok in $sans; do
    tok="$(printf '%s' "$tok" | tr -d '[:space:]')"
    [ -n "$tok" ] || continue
    if printf '%s' "$tok" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
      ip=$((ip+1)); echo "IP.$ip=$tok" >> "$cnf"
    else
      dn=$((dn+1)); echo "DNS.$dn=$tok" >> "$cnf"
    fi
  done
  unset IFS
  [ $((ip+dn)) -gt 0 ] || die "sign-csr: <san-csv> '$sans' yielded no usable names. Pass the node's address, e.g. '10.0.0.2,127.0.0.1,localhost'."

  # -copy_extensions exists from OpenSSL 3.0; on 1.1.1 the behaviour is the same (no
  # copying) but the flag is not accepted, so probe instead of assuming.
  local nocopy=()
  if openssl x509 -help 2>&1 | grep -q -- '-copy_extensions'; then nocopy=(-copy_extensions none); fi

  # Signed and checked beside <out-file>, moved over it only once it verifies: a refusal
  # leaves a certificate already at <out-file> as it was.
  _staging "$outdir"
  run_openssl x509 -req -in "$csr" -CA "$cadir/ca.crt" -CAkey "$cadir/ca.key" \
    -set_serial "$(random_serial)" -days "$LEAF_DAYS" -sha256 -extensions v3 -extfile "$cnf" \
    ${nocopy[@]+"${nocopy[@]}"} \
    -out "$STAGE/leaf.crt"
  _leaf_or_die sign-csr "$cadir" "$STAGE/leaf.crt"
  chmod 644 "$STAGE/leaf.crt"
  mv -f "$STAGE/leaf.crt" "$out"
  echo "ha-etcd-ca: signed CSR [$subj] → $out (SAN=$sans, chosen by this signer; any SAN in the request was ignored)."
}

cmd="${1:-}"; shift || true
case "$cmd" in
  init-ca)  init_ca "${1:-}" ;;
  issue)    issue "${1:-}" "${2:-}" "${3:-}" "${4:-}" ;;
  make-csr) make_csr "${1:-}" "${2:-}" ;;
  sign-csr) sign_csr "${1:-}" "${2:-}" "${3:-}" "${4:-}" ;;
  ""|-h|--help|help)
    # The header block above IS the help text — keep this range covering it (2..56).
    sed -n '2,56p' "$0" | sed 's/^# \{0,1\}//'
    ;;
  *) die "unknown command '$cmd' (expected: init-ca | issue | make-csr | sign-csr). See --help." ;;
esac
