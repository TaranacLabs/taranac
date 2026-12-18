#!/usr/bin/env bash
# Taranac diagnostic collector.
#
#   ./taranac diagnose --protocol tacacs --device 10.0.0.5
#
# Start it, reproduce the problem on the device, press Enter. It hands back one
# archive with everything needed to explain what happened — and tells you, in
# plain words, what it noticed.
#
# WHERE EACH PIECE COMES FROM
#   traffic  — tcpdump on the HOST, not inside the daemon container. The images
#              ship without tcpdump, and installing it into a container does not
#              survive the next recreate. On the host it is one package and it
#              stays. Capturing on `any` also sees BOTH the physical interface
#              and the docker bridge, so "arrived at the host but never reached
#              the container" (firewall/NAT) is visible instead of just absent.
#   logs     — docker exec into the daemon container (/var/log/taranac).
#   config   — the generated daemon config, secrets masked before it is stored.
#   facts    — docker exec into the api container: app.scripts.diag, which is
#              the only component that touches the database or the master key.
#   traces   — radius/nac: the radiusd supervisor's incident traces
#              (/var/log/taranac/supervisor), one per restart it caused;
#              tacacs: crash_watch's, one per worker crash series.
#   crashes  — tacacs: `crash_watch count` inside the tacacs container over the
#              window's syslog.log (the rule lives in that image only);
#              radius/nac: the supervisor's incident index — diagnose-crash.py
#              on the host puts either in words.
#   overload — radius/nac: the supervisor's overload counts (overload.json);
#              tacacs: crash_watch's (the same file name, its own kinds):
#              requests the node left unanswered because it had more than it
#              could serve; diagnose-crash.py on the host puts them in words.
#   CRLs     — nac only: crl-inventory.sh fed to `sh -s` inside the nac
#              container (the directory radiusd loads), compared with the DB's
#              CRLs and the window's logs by diagnose-crl.py on the host.
#
# NO SHARED SECRET IS EVER WRITTEN TO THE ARCHIVE. Secrets appear only as the
# 12-hex fingerprint Taranac already uses for key-anomaly reports: enough to
# prove "the device and Taranac disagree about the key", useless to an attacker
# who intercepts the archive on its way to support.
set -euo pipefail

LIB="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HERE="$(dirname "${LIB}")"                                              # install root
# The cure for a file missing from this bundle: this release once more, every file put back.
# A plain `./taranac update` is a no-op on a node already on its version. Only the files:
# without --no-restart the stack is recreated, and an HA DB member rewrites its bootstrap
# lists first (a Patroni restart; on the leader, a failover) — for one missing file.
REPAIR_VER="$(head -1 "${HERE}/VERSION" 2>/dev/null | tr -d '[:space:]' || true)"
REPAIR_CMD="./taranac update --repair --version ${REPAIR_VER:-<this release>} --no-restart"
# Read-only use only (resolve_container): this collector changes nothing.
# shellcheck source=container-names.sh
[ -f "${LIB}/container-names.sh" ] && . "${LIB}/container-names.sh"
# Read-only too: facts about the host (IPv6, the route a reply takes), changing nothing.
# shellcheck source=host-checks.sh
[ -f "${LIB}/host-checks.sh" ] && . "${LIB}/host-checks.sh"

# ── --ha forks before anything else ─────────────────────────────────────────
# HA is not a protocol and takes no --device: it is a snapshot of cluster state,
# collected on EVERY node and compared afterwards. Nothing below applies to it —
# no daemon container to read, no capture, no window — so it forks here rather
# than growing a fourth branch through checks that would all have to be skipped.
for arg in "$@"; do
  case "${arg}" in
    --ha)
      [ -f "${LIB}/diagnose-ha.sh" ] || {
        echo "✗ diagnose-ha.sh is missing from the bundle." >&2
        echo "  Refresh the bundle once ('${REPAIR_CMD}'), then retry." >&2
        exit 1
      }
      exec bash "${LIB}/diagnose-ha.sh" "$@"
      ;;
  esac
done

PROTOCOL=""
DEVICE_IP=""
CONFIG_REF=""
FULL_TRANSCRIPT=""
REPEAT=""
INTERVAL=""
DURATION=""
SINCE=""
NO_PROBE=""
REAL_NAMES=""
VIEW_REF=""
SNMP_WALKS=()
OUT_DIR="${HERE}/diagnostics"
SNAPLEN=0            # full packets — TACACS+ bodies are useless when truncated
MAX_FILE_MB=100

usage() {
  cat <<'USAGE'
Collect a diagnostic bundle for one device and one protocol.

  ./taranac diagnose --protocol tacacs|radius|nac --device <IP> [options]
  ./taranac diagnose --protocol ncm --config "<tracked config name>" [options]
  ./taranac diagnose --protocol snmp --device "<device name>"       [options]
  ./taranac diagnose --protocol ldap [--config "<directory name>"] [--since 24h] [--no-probe]
  ./taranac diagnose --protocol system [--since 24h] [--real-names]
  ./taranac diagnose --protocol net-map [--view "<view name>"] [--real-names]
  ./taranac diagnose --ha                                          [options]

Options:
  --protocol P      tacacs (device administration), radius (device admin over
                    RADIUS), nac (802.1X port access), ncm (configuration
                    collection), snmp (inventory polling), ldap (the directory
                    configurations: LDAP / Active Directory / Microsoft Entra),
                    system (a snapshot of the configuration) or net-map (why
                    the network map draws what it draws)
  --ha              a snapshot of this node's view of the HA cluster (Pro).
                    Takes no --protocol and no --device — see below.
  --device IP       the network device's IP address, as Taranac sees it
                    (tacacs/radius/nac)
  --device NAME     for snmp: the device's name in Taranac (or its id), not an
                    IP — the address to poll is a fact the report resolves and
                    explains
  --config NAME     the tracked configuration to diagnose (ncm), by name or id;
                    for ldap: one directory configuration, by name or id
                    (default: every one)
  --since WINDOW    ldap only: how far back refused logins and daemon log lines
                    are read — 90m, 24h, 7d (default 24h)
  --no-probe        ldap only: skip the live connection test
  --real-names      system and net-map: leave names, domains and addresses as
                    they are stored. Secrets are removed all the same.
  --view NAME       net-map only: the saved view to report on, by name or id
                    (default: the default view)
  --duration SEC    capture for SEC seconds instead of waiting for Enter
  --out DIR         where to write the archive/report (default: ./diagnostics)
  --max-size MB     stop the capture past this size (default: 100)
  --full-transcript ncm only: record the device's output past the first command
                    verbatim. INCLUDES THE DEVICE CONFIGURATION in the report —
                    share with care. Without it the report keeps only the shape
                    of that part: our commands, the prompts, and byte counts.
  --repeat N        ncm only: run the collection N times and compare the results
                    (default 1) — for a fault that happens one time in twenty.
                    Each attempt is one login, at most 100. On a just-in-time
                    credential each attempt gets the password as a real run
                    does: the live one, or a new one when none is live.
  --interval SEC    ncm only: seconds between those attempts (default 30, 0 allowed)
  --walk OID        snmp only: also walk this subtree through Taranac's own SNMP
                    engine and print every value (repeatable, numeric OID). This
                    is what support would otherwise ask you to run snmpwalk for —
                    with the profile's credentials, so none has to be shared. The
                    report then CONTAINS THOSE VALUES: share with care.
  -h, --help        this text

What it does (tacacs/radius/nac):
  1. checks the device really is configured in Taranac for that protocol
  2. checks which ports the daemons are ACTUALLY listening on
  3. captures traffic to/from that device while you reproduce the problem
  4. collects the daemon log, the generated config (secrets masked) and the
     records Taranac itself wrote during the window
  5. packs it all into one .tar.gz and prints what it found

  For nac it also answers "why did (or didn't) a revoked certificate get in":
  whether CRL checking is on and rendered correctly, every CRL on THIS node's
  disk against the one in the database, expired CRLs, missing hash links, when
  radiusd re-reads the directory, and each EAP-TLS reject in the window by reason
  (crl/report.txt in the archive).

What it does (ncm):
  Runs ONE real collection for that tracked configuration — the same engine a
  scheduled run uses, but nothing is written to the configuration history — and
  writes a single report: what driver was resolved and why, netmiko's effective
  settings for it, whether the device answered, what the SSH handshake agreed on,
  and the session transcript with millisecond timing — the login in full, then
  the command, the prompts and the SIZE of what came back, never the config
  itself. With --repeat it runs N collections and tabulates them side by side.
  No packet capture: Taranac is the client here and the session is encrypted,
  so the evidence is inside the session, not on the wire.

What it does (snmp):
  Runs ONE real poll of that device — the same collectors the hourly sweep uses,
  with nothing written to the database — and writes a single report: whether the
  device is polled at all and on whose say-so, which profile applied and from
  which step of the inheritance chain, which address is asked and why that one,
  which algorithms this image can actually perform, the SNMPv3 engine-id exchange
  on its own, every request with its timing and attempt number, and finally what
  the device did and did not tell us. That last part is the answer to "why is the
  MAC table empty": it names which forwarding MIB answered and, when the table
  carries no VLANs, asks one VLAN through a VLAN-indexed credential and prints
  both numbers. No packet capture: the interesting half of an SNMP fault is which
  object the device declined to have, and that is in the answer, not on the wire.
  The one exception is kept automatically: a response the SNMP library could not
  decode is printed byte for byte — its PDU only, never the header that carries
  the community or the v3 security parameters. --walk adds any subtree's values.

What it does (ldap):
  Reads what was recorded when the directory failed — it usually failed at night,
  on schedule, and may not fail again while you watch: every directory
  configuration as stored (secrets as fingerprints, blank filters with the default
  that really runs; MS-CHAPv2 — the switch, the machine account name as stored and
  as this node would use it, which configuration owns the domain membership and what
  the winbind sidecar reports and can resolve), the newest save / connection-test / sync traces with the node
  each ran on, the sync log, the open directory alerts, usernames held by more than
  one account, and the TACACS+/RADIUS logins refused for a directory reason in the
  window, by reason and node. Then it runs "Test connection" once from THIS node
  (--no-probe skips it; it leaves a trace and an audit record, like the button).
  Daemon log lines that mention the directory are added, every stored directory
  secret replaced by its fingerprint before they enter the archive. No capture.
  Under HA the database part covers every node; the daemon logs and the live test
  are this node's — run it on the node where logins fail.

What it does (system):
  A snapshot of how the installation is configured, for reproducing a fault that
  depends on the configuration rather than on a packet: every system setting, every
  table's row count, the configuration tables row by row (policy rules, profiles,
  groups — never accounts, endpoints or logs), what an operator changed and in which
  order (the audit trail), the open alerts — and from the host: the state of every
  container (restarts, health, exit codes, out-of-memory kills) and the error lines
  of each one's log in the window (--since, default 24h).
  NAMES ARE REPLACED: configuration names, domains, accounts and addresses become
  stand-ins of the same shape — the same name is the same stand-in everywhere, and
  addresses that shared a network still do — while the product's own words stay
  readable. The table of stand-ins is written BESIDE the archive (*.names.tsv) and
  stays with you. --real-names switches the replacement off. No secret is included
  either way. No capture, no device, nothing is changed.

What it does (net-map):
  Reads what the network map is built from and builds it once, exactly as the
  page does — nothing is written, no device is contacted — and writes a single
  report: the view (what it hides, its layer, whether grey neighbours and
  endpoints are shown), the inputs (devices and their SNMP state, ports, LLDP/CDP
  neighbours, how fresh the MAC tables are, endpoints, manual nodes and links,
  what people said the grey neighbours are), the graph (nodes and links by kind
  and source, every grey neighbour and where it is heard, devices with no link)
  and the placement (how many endpoints stand where, and why each unplaced one
  is unplaced). NAMES ARE REPLACED as for system: the table of stand-ins is
  written BESIDE the report (*.names.tsv) and stays with you; --real-names
  switches the replacement off.

What it does (--ha):
  Takes a snapshot of what THIS node believes about the cluster: its own role and
  timeline, the etcd ring, Patroni's view, replication and slots, reachability to
  every declared member, certificates, clocks and logs. No capture and no window —
  HA faults are state, not events.

  Run the SAME command on every node, including the witness, and send all the
  archives. Most HA faults are DISAGREEMENTS between nodes, and a disagreement
  cannot be seen from one side of it. It is safe on a node whose database will not
  start, on a node that is not clustered at all, and on the witness.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --protocol) PROTOCOL="${2:-}"; shift 2 ;;
    --device)   DEVICE_IP="${2:-}"; shift 2 ;;
    --config)   CONFIG_REF="${2:-}"; shift 2 ;;
    --duration) DURATION="${2:-}"; shift 2 ;;
    --out)      OUT_DIR="${2:-}"; shift 2 ;;
    --max-size) MAX_FILE_MB="${2:-}"; shift 2 ;;
    --full-transcript) FULL_TRANSCRIPT="--full-transcript"; shift ;;
    --repeat)   REPEAT="${2:-}"; shift 2 ;;
    --interval) INTERVAL="${2:-}"; shift 2 ;;
    --since)    SINCE="${2:-}"; shift 2 ;;
    --no-probe) NO_PROBE="--no-probe"; shift ;;
    --real-names) REAL_NAMES="--real-names"; shift ;;
    --view)     VIEW_REF="${2:-}"; shift 2 ;;
    --walk)     SNMP_WALKS+=(--walk "${2:-}"); shift 2 ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

case "${PROTOCOL}" in
  tacacs|radius|nac|ncm|snmp|ldap|system|net-map) ;;
  "") echo "✗ --protocol is required (tacacs, radius, nac, ncm, snmp, ldap, system or net-map)." >&2; exit 1 ;;
  *)  echo "✗ Unknown protocol '${PROTOCOL}' — expected tacacs, radius, nac, ncm, snmp, ldap, system or net-map." >&2; exit 1 ;;
esac
if [ "${#SNMP_WALKS[@]}" -gt 0 ] && [ "${PROTOCOL}" != "snmp" ]; then
  echo "✗ --walk does not apply to ${PROTOCOL} — it walks an SNMP subtree (snmp only)." >&2
  exit 1
fi
if [ -n "${VIEW_REF}" ] && [ "${PROTOCOL}" != "net-map" ]; then
  echo "✗ --view does not apply to ${PROTOCOL} — it picks the network map's view (net-map only)." >&2
  exit 1
fi

# ── Locate a container ──────────────────────────────────────────────────────
# Production names first, then the -dev suffix, so the same script serves a deployed
# bundle and a development stack without a flag to get wrong. Declared this early
# because the ncm and snmp branches below need it, and both of them run before the
# daemon lookup the packet-capturing protocols do.
find_container() {  # $1 = base name -> prints the running container name
  local base="$1" candidate
  # The third candidate is a container compose left under its temporary recreate
  # name (`<12 hex>_<base>`, container-names.sh) — still the service, still serving.
  for candidate in "${base}" "${base}-dev" \
      "$(type resolve_container >/dev/null 2>&1 && resolve_container "${base}")"; do
    [ -n "${candidate}" ] || continue
    if docker inspect -f '{{.State.Running}}' "${candidate}" 2>/dev/null | grep -q true; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  return 1
}

# ── NCM: a session recorder, not a packet capture ───────────────────────────
# Handled here, before every check below it, because none of them apply: there is
# no daemon container to read, no device IP to filter on (a tracked config can
# carry a hostname), and nothing to capture — the session is encrypted and
# Taranac is the side that opens it. Everything happens inside the api container,
# which is the only place holding both the database and the master key.
if [ "${PROTOCOL}" = "ncm" ]; then
  if [ -z "${CONFIG_REF}" ]; then
    echo "✗ --config is required for ncm — the tracked configuration's name (or its id)." >&2
    echo "  Example: ./taranac diagnose --protocol ncm --config \"core-sw-01 running-config\"" >&2
    exit 1
  fi
  # Same limits as ncm_diag.py: 1-100 attempts, any whole number of seconds (0 included).
  if [ -n "${REPEAT}" ] && ! { [[ "${REPEAT}" =~ ^[0-9]+$ ]] && [ "${REPEAT}" -ge 1 ] && [ "${REPEAT}" -le 100 ]; }; then
    echo "✗ --repeat takes a whole number from 1 to 100, got '${REPEAT}'." >&2
    exit 1
  fi
  if [ -n "${INTERVAL}" ] && ! [[ "${INTERVAL}" =~ ^[0-9]+$ ]]; then
    echo "✗ --interval takes a whole number of seconds (0 or more), got '${INTERVAL}'." >&2
    exit 1
  fi
  REPEAT="$(( 10#${REPEAT:-1} ))"      # 10#: "08" is a number here, not bad octal
  INTERVAL="$(( 10#${INTERVAL:-30} ))"
  if ! NCM_API_CT="$(find_container taranac-api)"; then
    echo "✗ The api container is not running — it holds the database and the master key." >&2
    exit 1
  fi
  mkdir -p "${OUT_DIR}"
  REPORT="${OUT_DIR}/ncm-diagnostics-$(date -u +%Y%m%d-%H%M%S).txt"
  echo "Taranac diagnostic collector"
  echo "  protocol : ncm"
  echo "  config   : ${CONFIG_REF}"
  echo "  api      : ${NCM_API_CT}"
  echo
  if [ "${REPEAT}" -gt 1 ]; then
    echo "Collecting ${REPEAT} times, ${INTERVAL} s apart: one login each, $(( (REPEAT - 1) * INTERVAL )) s" \
         "of waiting in all. Nothing is written to the configuration history."
  else
    echo "Connecting to the device once. Nothing is written to the configuration history."
  fi
  echo
  # The report goes to a file rather than the terminal: it is meant to be attached
  # to a ticket whole, and a scrolled-past transcript is a transcript nobody sends.
  # Per-attempt progress of --repeat arrives on stderr, i.e. on the terminal.
  if docker exec "${NCM_API_CT}" python -m app.scripts.ncm_diag \
       --config "${CONFIG_REF}" ${FULL_TRANSCRIPT} \
       --repeat "${REPEAT}" --interval "${INTERVAL}" > "${REPORT}"; then
    grep -E '^(verdict|  - )' "${REPORT}" || true
    echo
    echo "Report: ${REPORT}  ($(wc -l < "${REPORT}") lines)"
    if [ -n "${FULL_TRANSCRIPT}" ]; then
      echo "⚠ --full-transcript was used: this report CONTAINS THE DEVICE CONFIGURATION."
    fi
    exit 0
  fi
  echo "✗ The diagnostics run failed. Partial output:" >&2
  cat "${REPORT}" >&2
  exit 1
fi

# ── SNMP: one poll, recorded and explained — no capture ─────────────────────
# Handled here for the same reasons as ncm, plus one of its own: --device is a
# device NAME here, not an IP, so this has to fork BEFORE the IP validation below.
# That is not a shortcut. Which address gets polled is derived from the device's
# network object, and a device entered as a subnet has none at all — so the address
# is one of the facts the report resolves and explains, and asking the operator to
# supply it would be asking them for the answer.
if [ "${PROTOCOL}" = "snmp" ]; then
  if [ -z "${DEVICE_IP}" ]; then
    echo "✗ --device is required for snmp — the device's NAME in Taranac (or its id)." >&2
    echo "  Example: ./taranac diagnose --protocol snmp --device \"core-sw-01\"" >&2
    exit 1
  fi
  if ! SNMP_API_CT="$(find_container taranac-api)"; then
    echo "✗ The api container is not running — it holds the database and the master key." >&2
    exit 1
  fi
  mkdir -p "${OUT_DIR}"
  REPORT="${OUT_DIR}/snmp-diagnostics-$(date -u +%Y%m%d-%H%M%S).txt"
  echo "Taranac diagnostic collector"
  echo "  protocol : snmp"
  echo "  device   : ${DEVICE_IP}"
  echo "  api      : ${SNMP_API_CT}"
  echo
  echo "Polling the device once. Nothing is written to the database."
  echo
  if docker exec "${SNMP_API_CT}" python -m app.scripts.snmp_diag \
       --device "${DEVICE_IP}" ${SNMP_WALKS[@]+"${SNMP_WALKS[@]}"} > "${REPORT}"; then
    grep -E '^(verdict|  - )' "${REPORT}" || true
    echo
    echo "Report: ${REPORT}  ($(wc -l < "${REPORT}") lines)"
    exit 0
  fi
  echo "✗ The diagnostics run failed. Partial output:" >&2
  cat "${REPORT}" >&2
  exit 1
fi

# ── net-map: why the network map draws what it draws — no capture ──────────
# The map is computed on every read from what SNMP collected and what people drew;
# netmap_diag in the api container reads the same inputs, runs the same builder and
# explains the result. Names go through the system snapshot's filter: the table of
# stand-ins is written beside the report and never inside it.
if [ "${PROTOCOL}" = "net-map" ]; then
  if [ -n "${DEVICE_IP}" ] || [ -n "${CONFIG_REF}" ]; then
    echo "✗ --device and --config do not apply to net-map — it reads the whole map (--view picks a view)." >&2
    echo "  Example: ./taranac diagnose --protocol net-map" >&2
    exit 1
  fi
  if ! MAP_API_CT="$(find_container taranac-api)"; then
    echo "✗ The api container is not running — it holds the database." >&2
    exit 1
  fi
  mkdir -p "${OUT_DIR}"
  STAMP="$(date -u +%Y%m%d-%H%M%S)"
  REPORT="${OUT_DIR}/net-map-diagnostics-${STAMP}.txt"
  echo "Taranac diagnostic collector"
  echo "  protocol : net-map"
  echo "  view     : ${VIEW_REF:-the default view}"
  echo "  names    : $([ -n "${REAL_NAMES}" ] && echo "REAL (--real-names)" || echo "replaced by stand-ins")"
  echo "  api      : ${MAP_API_CT}"
  echo
  echo "Building the map once. Nothing is changed and no device is contacted."
  echo
  MAP_TMP="/tmp/taranac-diag-net-map-${STAMP}.names"
  MAP_ARGS=()
  [ -n "${VIEW_REF}" ] && MAP_ARGS+=(--view "${VIEW_REF}")
  if [ -n "${REAL_NAMES}" ]; then
    MAP_ARGS+=(--real-names)
  else
    MAP_ARGS+=(--names "${MAP_TMP}")
  fi
  if docker exec "${MAP_API_CT}" python -m app.scripts.netmap_diag "${MAP_ARGS[@]}" > "${REPORT}"; then
    NAMES_FILE=""
    if [ -z "${REAL_NAMES}" ]; then
      NAMES_FILE="${OUT_DIR}/net-map-diagnostics-${STAMP}.names.tsv"
      ( umask 077; docker exec "${MAP_API_CT}" cat "${MAP_TMP}" 2>/dev/null | sort -u > "${NAMES_FILE}" ) || true
      [ -s "${NAMES_FILE}" ] || { rm -f "${NAMES_FILE}"; NAMES_FILE=""; }
    fi
    docker exec "${MAP_API_CT}" rm -f "${MAP_TMP}" >/dev/null 2>&1 || true
    echo "Report: ${REPORT}  ($(wc -l < "${REPORT}") lines)"
    echo "Send this file to support."
    if [ -n "${NAMES_FILE}" ]; then
      echo
      echo "Stand-ins: ${NAMES_FILE}"
      echo "KEEP this file and do NOT send it: it maps every stand-in back to the real name."
    fi
    exit 0
  fi
  docker exec "${MAP_API_CT}" rm -f "${MAP_TMP}" >/dev/null 2>&1 || true
  echo "✗ The diagnostics run failed. Partial output:" >&2
  cat "${REPORT}" >&2
  exit 1
fi

# ── system: a de-identified snapshot of the configuration ───────────────────
# No device and no window of traffic: the question is "what does this installation
# look like", asked of the database by system_diag in the api container — and of
# Docker from here, because a container that keeps restarting cannot report it.
# Everything that leaves goes through ONE filter (system_diag --scrub, the same run
# key as the report, so a name is the same stand-in in a setting and in a log line);
# a log the filter has not seen is not shipped.
if [ "${PROTOCOL}" = "system" ]; then
  if [ -n "${DEVICE_IP}" ] || [ -n "${CONFIG_REF}" ]; then
    echo "✗ --device and --config do not apply to system — it reads the whole installation." >&2
    echo "  Example: ./taranac diagnose --protocol system" >&2
    exit 1
  fi
  SINCE="${SINCE:-24h}"
  if ! [[ "${SINCE}" =~ ^([0-9]+)([mhd])$ ]] || [ "$(( 10#${BASH_REMATCH[1]} ))" -eq 0 ]; then
    echo "✗ --since takes a number with m, h or d (90m, 24h, 7d), got '${SINCE}'." >&2
    exit 1
  fi
  case "${BASH_REMATCH[2]}" in
    m) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} ))" ;;
    h) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} * 60 ))" ;;
    d) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} * 1440 ))" ;;
  esac
  if ! SYS_API_CT="$(find_container taranac-api)"; then
    echo "✗ The api container is not running — it holds the database and the master key." >&2
    exit 1
  fi
  mkdir -p "${OUT_DIR}"
  STAMP="$(date -u +%Y%m%d-%H%M%S)"
  BUNDLE="taranac-diag-system-${STAMP}"
  WORK="${OUT_DIR}/${BUNDLE}"
  mkdir -p "${WORK}/logs"
  echo "Taranac diagnostic collector"
  echo "  protocol : system"
  echo "  names    : $([ -n "${REAL_NAMES}" ] && echo "REAL (--real-names)" || echo "replaced by stand-ins")"
  echo "  window   : ${SINCE} (container error lines)"
  echo "  api      : ${SYS_API_CT}"
  echo
  echo "Reading the configuration. Nothing is changed and no device is contacted."
  echo

  # One key for this run: the report and the log filter are separate processes and
  # must give one name one stand-in. Never written to the archive.
  SYS_KEY="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  SYS_TMP="/tmp/taranac-diag-${STAMP}"
  SYS_ARGS=(--run-key "${SYS_KEY}")
  [ -n "${REAL_NAMES}" ] && SYS_ARGS+=(--real-names)
  [ -z "${REAL_NAMES}" ] && SYS_ARGS+=(--names "${SYS_TMP}.names")
  sys_cleanup() { docker exec "${SYS_API_CT}" rm -f "${SYS_TMP}.names" "${SYS_TMP}.json" >/dev/null 2>&1 || true; }
  SYS_RAW="$(mktemp)"
  trap 'rm -f "${SYS_RAW}" "${SYS_RAW}.all"; sys_cleanup' EXIT
  if ! docker exec "${SYS_API_CT}" python -m app.scripts.system_diag "${SYS_ARGS[@]}" --json "${SYS_TMP}.json" \
       > "${WORK}/report.txt" 2> "${WORK}/report.stderr"; then
    echo "✗ The snapshot run failed:" >&2
    cat "${WORK}/report.stderr" "${WORK}/report.txt" >&2
    rm -rf "${WORK}"
    exit 1
  fi
  rm -f "${WORK}/report.stderr"
  docker exec "${SYS_API_CT}" cat "${SYS_TMP}.json" > "${WORK}/snapshot.json" 2>/dev/null || rm -f "${WORK}/snapshot.json"

  # Containers, as Docker sees them. A restart count, an exit code or an OOM kill is
  # exactly what a container cannot say about itself.
  SYS_CONTAINERS=()
  while IFS= read -r ct; do [ -n "${ct}" ] && SYS_CONTAINERS+=("${ct}"); done \
    < <(docker ps -a --filter "name=taranac-" --format '{{.Names}}' 2>/dev/null | sort || true)
  SYS_STATE_FINDINGS=()
  {
    printf '%-34s %-10s %-10s %8s %5s %4s  %s\n' CONTAINER STATE HEALTH RESTARTS EXIT OOM IMAGE
    for ct in "${SYS_CONTAINERS[@]:-}"; do
      [ -n "${ct}" ] || continue
      line="$(docker inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}|{{.RestartCount}}|{{.State.ExitCode}}|{{.State.OOMKilled}}|{{.Config.Image}}' "${ct}" 2>/dev/null || true)"
      [ -n "${line}" ] || continue
      IFS='|' read -r st health restarts code oom image <<< "${line}"
      printf '%-34s %-10s %-10s %8s %5s %4s  %s\n' "${ct}" "${st}" "${health}" "${restarts}" "${code}" "${oom}" "${image}"
      [ "${st}" = "running" ] || SYS_STATE_FINDINGS+=("${ct} is ${st} (exit code ${code})")
      [ "${health}" = "unhealthy" ] && SYS_STATE_FINDINGS+=("${ct} is unhealthy")
      [ "${oom}" = "true" ] && SYS_STATE_FINDINGS+=("${ct} was killed for running out of memory")
      case "${restarts}" in ''|0|*[!0-9]*) ;; *) SYS_STATE_FINDINGS+=("${ct} was restarted by Docker ${restarts} time(s)") ;; esac
    done
  } > "${WORK}/containers.txt"

  # Error lines of every container's log in the window: the lines that say error, and
  # a traceback whole. A structured line (the api's JSON) is judged by its LEVEL — its
  # text is full of words like "failed" at INFO, a statement echoed, a counter named. All of them go through the filter in ONE pass (it loads the
  # product's vocabulary once), told apart by a numbered marker the filter leaves alone.
  SYS_PATTERN='error|critical|fatal|exception|panic|traceback|failed|refused|denied|unhealthy|out of memory|killed'
  SYS_LINES=2000
  : > "${SYS_RAW}.all"
  index=0
  for ct in "${SYS_CONTAINERS[@]:-}"; do
    [ -n "${ct}" ] || continue
    index=$((index + 1))
    docker logs --since "${SINCE_MIN}m" "${ct}" > "${SYS_RAW}" 2>&1 || true
    printf '\036%d\036\n' "${index}" >> "${SYS_RAW}.all"
    {
      awk -v pattern="${SYS_PATTERN}" '
        /"level": ?"/ { if ($0 ~ /"level": ?"(WARNING|ERROR|CRITICAL)"/) print NR ":" $0; next }
        tolower($0) ~ pattern { print NR ":" $0 }' "${SYS_RAW}" || true
      grep -n -A 30 -F 'Traceback (most recent call last)' "${SYS_RAW}" | grep -v '^--$' | sed -E 's/^([0-9]+)-/\1:/' || true
    } | sort -t: -k1,1n -u | cut -d: -f2- | tail -n "${SYS_LINES}" >> "${SYS_RAW}.all"
  done
  SYS_SCRUB_FAILED=""
  SYS_ERROR_FINDINGS=()
  if docker exec -i "${SYS_API_CT}" python -m app.scripts.system_diag "${SYS_ARGS[@]}" --scrub \
       < "${SYS_RAW}.all" > "${SYS_RAW}" 2>/dev/null && [ -s "${SYS_RAW}" ]; then
    index=0
    for ct in "${SYS_CONTAINERS[@]:-}"; do
      [ -n "${ct}" ] || continue
      index=$((index + 1))
      awk -v want="${index}" 'BEGIN { RS="\n" } /^\036[0-9]+\036$/ { gsub(/\036/, ""); cur = $0; next } cur == want' \
        "${SYS_RAW}" > "${WORK}/logs/${ct}.errors.log"
      count="$(wc -l < "${WORK}/logs/${ct}.errors.log" | tr -d ' ')"
      if [ "${count}" -eq 0 ]; then rm -f "${WORK}/logs/${ct}.errors.log"; else SYS_ERROR_FINDINGS+=("${ct}: ${count} error line(s)"); fi
    done
  else
    SYS_SCRUB_FAILED=1
  fi
  rmdir "${WORK}/logs" 2>/dev/null || true

  # The table of stand-ins: beside the archive, never in it.
  NAMES_FILE=""
  if [ -z "${REAL_NAMES}" ]; then
    NAMES_FILE="${OUT_DIR}/${BUNDLE}.names.tsv"
    ( umask 077; docker exec "${SYS_API_CT}" cat "${SYS_TMP}.names" 2>/dev/null | sort -u > "${NAMES_FILE}" ) || true
    [ -s "${NAMES_FILE}" ] || { rm -f "${NAMES_FILE}"; NAMES_FILE=""; }
  fi
  sys_cleanup

  {
    echo "collected_at   : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "window         : ${SINCE} (${SINCE_MIN} min)"
    echo "protocol       : system"
    echo "names          : $([ -n "${REAL_NAMES}" ] && echo real || echo replaced)"
    echo "host_kernel    : $(uname -sr)"
    [ -f "${HERE}/VERSION" ] && echo "taranac_version: $(cat "${HERE}/VERSION")"
    echo "host_time      : $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
    echo "docker         : $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo unknown)"
    echo "cpus / memory  : $(nproc 2>/dev/null || echo ?) / $(awk '/MemTotal/ {printf "%.1f GB", $2/1048576}' /proc/meminfo 2>/dev/null || echo ?)"
    echo "disk (bundle)  : $(df -h "${HERE}" 2>/dev/null | awk 'NR==2 {print $5 " used of " $2}')"
  } > "${WORK}/environment.txt"

  SUMMARY="${WORK}/summary.txt"
  {
    echo "Taranac diagnostic bundle"
    echo "========================="
    echo
    echo "protocol : system"
    echo "names    : $([ -n "${REAL_NAMES}" ] && echo "REAL — names, domains and addresses are as stored" || echo "replaced by stand-ins of the same shape")"
    echo "window   : ${SINCE}"
    echo
    echo "Findings"
    echo "--------"
    for f in "${SYS_STATE_FINDINGS[@]:-}"; do [ -n "${f}" ] && echo "  [container] ${f}"; done
    for f in "${SYS_ERROR_FINDINGS[@]:-}"; do [ -n "${f}" ] && echo "  [errors]    ${f} in the window (logs/)"; done
    grep -E '^  (table|[a-z ]+): (could not be read|not in this)' "${WORK}/report.txt" | sed 's/^  /  [snapshot]  not read: /' || true
    if [ -n "${SYS_SCRUB_FAILED}" ]; then
      echo "  [logs]      The container error lines were NOT included: the filter in the api"
      echo "              container failed, and a line it has not seen is a line that may carry"
      echo "              a name or a password. report.txt and containers.txt are complete."
    fi
    if [ "${#SYS_STATE_FINDINGS[@]}" -eq 0 ] && [ "${#SYS_ERROR_FINDINGS[@]}" -eq 0 ] && [ -z "${SYS_SCRUB_FAILED}" ]; then
      echo "  every container is running, and none logged an error line in the window"
    fi
    echo
    echo "Contents"
    echo "--------"
    ( cd "${WORK}" && find . -type f ! -name summary.txt | sed 's|^\./||' | sort ) | while read -r item; do
      case "${item}" in
        report.txt)      echo "  ${item}  — the snapshot for a person: settings, row counts, configuration tables, audit, alerts" ;;
        snapshot.json)   echo "  ${item}  — the same snapshot, complete and machine-readable" ;;
        containers.txt)  echo "  ${item}  — every container as Docker sees it: state, health, restarts, exit code, OOM" ;;
        logs/*)          echo "  ${item}  — that container's error lines in the window" ;;
        environment.txt) echo "  ${item}  — versions, host" ;;
        *)               echo "  ${item}" ;;
      esac
    done
    echo
    echo "This archive is THIS node's view: the database part covers the installation,"
    echo "the containers and their logs are this node's only."
    echo
    echo "What is NOT in it: no secret (a secret is <secret>, ciphertext is <encrypted>);"
    echo "no account, endpoint, session or log row (those tables are counted, never read)."
    if [ -z "${REAL_NAMES}" ]; then
      echo "No real name either: names, domains, accounts and addresses are stand-ins. Words"
      echo "the product itself uses stay readable — so a name that is an ordinary word the"
      echo "product also uses (\"office\", \"guest\") stays as it is. Read report.txt before"
      echo "sending if that matters to you."
    fi
  } > "${SUMMARY}"

  ARCHIVE="${OUT_DIR}/${BUNDLE}.tar.gz"
  tar -czf "${ARCHIVE}" -C "${OUT_DIR}" "${BUNDLE}"
  echo
  cat "${SUMMARY}"
  rm -rf "${WORK}"
  echo
  echo "Archive: ${ARCHIVE}  ($(du -h "${ARCHIVE}" | cut -f1))"
  echo "Send this file to support."
  if [ -n "${NAMES_FILE}" ]; then
    echo
    echo "Stand-ins: ${NAMES_FILE}"
    echo "KEEP this file and do NOT send it: it maps every stand-in back to the real name."
    echo "When support names a stand-in, this is where you look it up."
  fi
  exit 0
fi

# ── LDAP: what the directory left on record, and one live test — no capture ──
# A directory fault is usually in the past: a scheduled sync that failed at night,
# logins refused while a domain controller was down. So the evidence is what was
# RECORDED — traces, sync log, alerts, refused logins, all in the database and all
# read by ldap_diag in the api container — plus one "Test connection" from here.
# There is no device to name and no traffic worth capturing: Taranac is the client
# and the session is encrypted. What only this host has is the daemons' own log
# lines; they go through ldap_diag --scrub first, which replaces every stored
# directory secret with its fingerprint, and a line that cannot be scrubbed is not
# shipped at all.
if [ "${PROTOCOL}" = "ldap" ]; then
  if [ -n "${DEVICE_IP}" ]; then
    echo "✗ --device does not apply to ldap — it reads the directory configurations, not a device." >&2
    echo "  Example: ./taranac diagnose --protocol ldap --config \"corp.example\"" >&2
    exit 1
  fi
  SINCE="${SINCE:-24h}"
  if ! [[ "${SINCE}" =~ ^([0-9]+)([mhd])$ ]] || [ "$(( 10#${BASH_REMATCH[1]} ))" -eq 0 ]; then
    echo "✗ --since takes a number with m, h or d (90m, 24h, 7d), got '${SINCE}'." >&2
    exit 1
  fi
  case "${BASH_REMATCH[2]}" in
    m) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} ))" ;;
    h) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} * 60 ))" ;;
    d) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} * 1440 ))" ;;
  esac
  if ! LDAP_API_CT="$(find_container taranac-api)"; then
    echo "✗ The api container is not running — it holds the database and the master key." >&2
    exit 1
  fi
  mkdir -p "${OUT_DIR}"
  STAMP="$(date -u +%Y%m%d-%H%M%S)"
  BUNDLE="taranac-diag-ldap-${STAMP}"
  WORK="${OUT_DIR}/${BUNDLE}"
  mkdir -p "${WORK}/logs"
  echo "Taranac diagnostic collector"
  echo "  protocol : ldap"
  echo "  config   : ${CONFIG_REF:-every directory configuration}"
  echo "  window   : ${SINCE}"
  echo "  api      : ${LDAP_API_CT}"
  echo
  if [ -n "${NO_PROBE}" ]; then
    echo "Reading what was recorded. No connection is made to the directory."
  else
    echo "Reading what was recorded, then testing the connection once from this node."
  fi
  echo
  LDAP_ARGS=(--since "${SINCE}")
  [ -n "${CONFIG_REF}" ] && LDAP_ARGS+=(--config "${CONFIG_REF}")
  [ -n "${NO_PROBE}" ] && LDAP_ARGS+=(--no-probe)
  if ! docker exec "${LDAP_API_CT}" python -m app.scripts.ldap_diag "${LDAP_ARGS[@]}" \
       > "${WORK}/report.txt" 2> "${WORK}/report.stderr"; then
    echo "✗ The diagnostics run failed:" >&2
    cat "${WORK}/report.stderr" "${WORK}/report.txt" >&2
    rm -rf "${WORK}"
    exit 1
  fi
  # Progress lines ("testing the connection of …") are not worth a file.
  rm -f "${WORK}/report.stderr"

  # Daemon log lines that mention the directory, from files touched in the window.
  # The whole file would be every login of the day; these are the lines that say
  # why a directory login failed (the reason tokens) or what the bind did.
  LDAP_PATTERN='ldap|directory_|domain_|username_ambiguous|ntlm_|winbind'
  LDAP_LINES=5000
  LDAP_RAW="$(mktemp)"
  trap 'rm -f "${LDAP_RAW}"' EXIT
  LDAP_SCRUB_FAILED=""
  ldap_keep() {  # $1 = destination — LDAP_RAW scrubbed into it, or nothing at all
    [ -s "${LDAP_RAW}" ] || return 0
    if docker exec -i "${LDAP_API_CT}" python -m app.scripts.ldap_diag --scrub < "${LDAP_RAW}" \
         | sed -E 's/((key|secret|password|passwd)[[:space:]]*[=:][[:space:]]*)("?[^"[:space:],;)]+"?)/\1<MASKED>/Ig' \
         > "$1" && [ -s "$1" ]; then
      return 0
    fi
    rm -f "$1"
    LDAP_SCRUB_FAILED=1
  }
  for base in taranac-tacacs taranac-radius taranac-nac; do
    ct="$(find_container "${base}" 2>/dev/null)" || continue
    while IFS= read -r f; do
      [ -n "${f}" ] || continue
      flat="$(printf '%s' "${ct}_${f#/var/log/taranac/}" | tr '/' '_')"
      docker exec "${ct}" sh -c "grep -hiE '${LDAP_PATTERN}' '${f}' 2>/dev/null | tail -n ${LDAP_LINES}" \
        > "${LDAP_RAW}" 2>/dev/null || true
      ldap_keep "${WORK}/logs/${flat}"
    done < <(docker exec "${ct}" sh -c \
      "find /var/log/taranac -maxdepth 3 -type f -name '*.log' -mmin -${SINCE_MIN} 2>/dev/null" 2>/dev/null || true)
  done
  # The api's own words about syncs and connection tests (it logs to stdout).
  docker logs --since "${SINCE_MIN}m" "${LDAP_API_CT}" 2>&1 \
    | grep -iE "${LDAP_PATTERN}" | tail -n "${LDAP_LINES}" > "${LDAP_RAW}" || true
  ldap_keep "${WORK}/logs/${LDAP_API_CT}_stdout.log"

  # The winbind sidecar, asked directly. report.txt carries what the sidecar last
  # PUBLISHED about the membership; this is what it can do right now — above all
  # whether it can find a domain controller at all. A join that fails with "no
  # domain controller could be found" is almost always this container's DNS, and
  # the host resolving the domain proves nothing about it.
  LDAP_DNS_FINDING=""
  if LDAP_WB_CT="$(find_container taranac-winbind 2>/dev/null)"; then
    {
      echo "container        : ${LDAP_WB_CT}"
      echo "dns (compose)    : $(docker inspect -f '{{.HostConfig.Dns}}' "${LDAP_WB_CT}" 2>/dev/null) — [] means Docker's resolver forwarding to the host's (WINBIND_DNS is unset)"
      echo
      echo "--- /etc/resolv.conf in the container ---"
      docker exec "${LDAP_WB_CT}" sh -c "grep -vE '^[[:space:]]*(#|$)' /etc/resolv.conf" 2>&1 || true
      echo
      echo "--- smb.conf as delivered (it holds no secret) ---"
      docker exec "${LDAP_WB_CT}" sh -c "grep -vE '^[[:space:]]*(#|;|$)' /etc/samba/smb.conf" 2>&1 || true
      echo
      echo "--- net ads testjoin ---"
      docker exec "${LDAP_WB_CT}" sh -c "timeout 20 net ads testjoin 2>&1 | tail -n 5" 2>&1 || true
      LDAP_REALM="$(docker exec "${LDAP_WB_CT}" sh -c \
        "sed -nE 's/^[[:space:]]*realm[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\\1/Ip' /etc/samba/smb.conf | head -n 1" \
        2>/dev/null | tr 'A-Z' 'a-z' || true)"
      if [ -n "${LDAP_REALM}" ]; then
        echo
        echo "--- SRV lookup a join depends on: _ldap._tcp.dc._msdcs.${LDAP_REALM} ---"
        LDAP_SRV="$(docker exec "${LDAP_WB_CT}" sh -c \
          "timeout 15 nslookup -type=SRV _ldap._tcp.dc._msdcs.${LDAP_REALM} 2>&1" 2>&1 || true)"
        printf '%s\n' "${LDAP_SRV}"
        if ! printf '%s' "${LDAP_SRV}" | grep -q 'service ='; then
          LDAP_DNS_FINDING="${LDAP_REALM}"
        fi
      fi
    } > "${WORK}/winbind.txt" 2>&1
    docker logs --since "${SINCE_MIN}m" "${LDAP_WB_CT}" 2>&1 | tail -n "${LDAP_LINES}" > "${LDAP_RAW}" || true
    ldap_keep "${WORK}/logs/${LDAP_WB_CT}_stdout.log"
  fi
  rmdir "${WORK}/logs" 2>/dev/null || true

  {
    echo "collected_at   : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "window         : ${SINCE} (${SINCE_MIN} min)"
    echo "protocol       : ldap"
    echo "config         : ${CONFIG_REF:-all}"
    echo "live_test      : $([ -n "${NO_PROBE}" ] && echo skipped || echo "run from this node")"
    echo "host           : $(hostname 2>/dev/null || echo unknown)"
    echo "host_kernel    : $(uname -sr)"
    [ -f "${HERE}/VERSION" ] && echo "taranac_version: $(cat "${HERE}/VERSION")"
    echo "host_time      : $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
    echo
    echo "--- containers ---"
    docker ps --filter "name=taranac-" --format '{{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null || true
  } > "${WORK}/environment.txt"

  SUMMARY="${WORK}/summary.txt"
  {
    echo "Taranac diagnostic bundle"
    echo "========================="
    echo
    echo "protocol : ldap"
    echo "config   : ${CONFIG_REF:-every directory configuration}"
    echo "window   : ${SINCE}"
    echo
    echo "Findings"
    echo "--------"
    grep -E '^verdict' "${WORK}/report.txt" | sed 's/^/  /' || true
    grep -E '^  - ' "${WORK}/report.txt" || true
    if [ -n "${LDAP_DNS_FINDING}" ]; then
      echo "  [domain]  The winbind container cannot find a domain controller of ${LDAP_DNS_FINDING}: the SRV"
      echo "            lookup a join depends on returns nothing from inside it (winbind.txt). A join"
      echo "            fails until it does. Set WINBIND_DNS in .env to a resolver that knows the"
      echo "            domain — usually a domain controller — and recreate the winbind container."
    fi
    if [ -n "${LDAP_SCRUB_FAILED}" ]; then
      echo "  [logs]    Some daemon log lines were NOT included: the secret filter in the api"
      echo "            container failed, and a line it has not seen is a line that may carry"
      echo "            a password. report.txt is complete; the logs/ directory is not."
    fi
    echo
    echo "Contents"
    echo "--------"
    ( cd "${WORK}" && find . -type f ! -name summary.txt | sed 's|^\./||' | sort ) | while read -r item; do
      case "${item}" in
        report.txt)      echo "  ${item}  — the directory report: configurations, traces, sync log, alerts, refused logins, live test" ;;
        winbind.txt)     echo "  ${item}  — the winbind sidecar asked directly: its DNS, smb.conf, testjoin, the SRV lookup" ;;
        logs/*winbind*_stdout.log) echo "  ${item}  — the winbind sidecar's own log, in the window" ;;
        logs/*_stdout.log) echo "  ${item}  — the api's log lines about the directory, in the window" ;;
        logs/*)          echo "  ${item}  — daemon log lines mentioning the directory, in the window" ;;
        environment.txt) echo "  ${item}  — versions, containers" ;;
        *)               echo "  ${item}" ;;
      esac
    done
    echo
    echo "This archive is THIS node's view. The database part (traces, sync log, alerts,"
    echo "refused logins) covers every node and names it; the daemon logs and the live"
    echo "connection test are this node's only."
    echo
    echo "Note on secrets: no bind password, client secret or token is included. A secret"
    echo "appears only as its 12-hex fingerprint. Usernames and UPNs are included."
  } > "${SUMMARY}"

  ARCHIVE="${OUT_DIR}/${BUNDLE}.tar.gz"
  tar -czf "${ARCHIVE}" -C "${OUT_DIR}" "${BUNDLE}"
  echo
  cat "${SUMMARY}"
  rm -rf "${WORK}"
  echo
  echo "Archive: ${ARCHIVE}  ($(du -h "${ARCHIVE}" | cut -f1))"
  echo "Send this file to support."
  exit 0
fi

if [ -z "${DEVICE_IP}" ]; then
  echo "✗ --device is required — the IP address of the device to diagnose." >&2
  exit 1
fi
# Validate here rather than letting tcpdump fail ten steps later with its own
# wording. A hostname is rejected on purpose: the daemons match clients by IP,
# so a name that resolves elsewhere would quietly capture the wrong traffic.
#
# The octet range is checked, not just the shape: a pattern of "one to three
# digits" accepts 10.0.0.999, which then fails deep inside tcpdump with a
# message about the filter expression rather than about the address.
valid_ip() {
  local address="$1" part
  case "${address}" in
    *:*) printf '%s' "${address}" | grep -Eq '^[0-9a-fA-F:]+$' && return 0; return 1 ;;
  esac
  printf '%s' "${address}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS=.
  for part in ${address}; do
    [ "${part}" -le 255 ] 2>/dev/null || return 1
  done
  return 0
}

if ! valid_ip "${DEVICE_IP}"; then
  echo "✗ '${DEVICE_IP}' is not an IP address. Taranac matches devices by IP, not by name." >&2
  exit 1
fi

case "${PROTOCOL}" in
  tacacs) DAEMON_BASE="taranac-tacacs" ;;
  radius) DAEMON_BASE="taranac-radius" ;;
  nac)    DAEMON_BASE="taranac-nac" ;;
esac

if ! DAEMON_CT="$(find_container "${DAEMON_BASE}")"; then
  echo "✗ The ${PROTOCOL} daemon container (${DAEMON_BASE}) is not running." >&2
  echo "  Nothing would be captured, because nothing is listening. Start the stack first:" >&2
  echo "      ./taranac up -d ${PROTOCOL}" >&2
  exit 1
fi
API_CT="$(find_container "taranac-api" || true)"

echo "Taranac diagnostic collector"
echo "  protocol : ${PROTOCOL}"
echo "  device   : ${DEVICE_IP}"
echo "  daemon   : ${DAEMON_CT}"
echo

# ── Step 1: is this device actually configured? ─────────────────────────────
# Before capturing anything. If the device is not configured, the capture will
# show requests arriving and nothing answering — and the operator would spend
# an hour on a packet trace to learn what one query answers now.
# The renderer is a real file, not a `python3 -c` string and not a heredoc on
# python's stdin: a heredoc would occupy stdin, leaving json.load() to read
# nothing and fail on valid data (observed — it reported an empty preflight
# while preflight.json in the bundle was perfectly fine).
RENDER_PY="$(mktemp)"
PREFLIGHT_FILE="$(mktemp)"
trap 'rm -f "${RENDER_PY}" "${PREFLIGHT_FILE}"' EXIT
cat > "${RENDER_PY}" <<'PY'
import json, sys

with open(sys.argv[1]) as fh:
    d = json.load(fh)
mode = sys.argv[2] if len(sys.argv) > 2 else ""
findings_only = mode == "--findings-only"

if mode == "--matches":
    # Every network object covering this address, not just the winner. One IP
    # can be inside a host entry AND two subnets at once, each with its own
    # key — support needs to see the whole set to explain which one the daemon
    # applied and why the device may be using another.
    matches = d.get("matched_devices", [])
    if not matches:
        print("  no device in Taranac covers this address")
    else:
        print("  {} object(s) in Taranac cover this address:".format(len(matches)))
        for i, m in enumerate(matches):
            marker = "  <- most specific, used by the daemon" if i == 0 else ""
            print("    {} [{}] {}{}".format(m["name"], m["address"], m["entry_type"], marker))
            print(
                "        enabled={}  protocol={}  key from {} (fp {})".format(
                    m["is_enabled"],
                    "on" if m["protocol_enabled"] else "OFF",
                    m["secret_source"],
                    m["secret_fingerprint"],
                )
            )
            coa = m.get("coa")
            if coa:
                print(
                    "        CoA -> port {}, secret {}".format(
                        coa.get("port") or "?",
                        "fp " + coa["secret_fingerprint"] if coa.get("secret_fingerprint") else "NOT CONFIGURED",
                    )
                )
            if m["groups"]:
                print("        groups: {}".format(", ".join(m["groups"])))
    raise SystemExit(0)

if not findings_only:
    for m in d.get("matched_devices", []):
        state = "enabled" if m["is_enabled"] else "DISABLED"
        proto = "on" if m["protocol_enabled"] else "OFF"
        print("  device: {} [{}] - {}, protocol {}".format(m["name"], m["address"], state, proto))
        print("          secret from {}, fingerprint {}".format(m["secret_source"], m["secret_fingerprint"]))
        coa = m.get("coa")
        if coa:
            print(
                "          CoA to port {}, secret {}".format(
                    coa.get("port") or "?",
                    "fp " + coa["secret_fingerprint"] if coa.get("secret_fingerprint") else "NOT CONFIGURED",
                )
            )
        if m["groups"]:
            print("          groups: {}".format(", ".join(m["groups"])))
    if not d.get("matched_devices"):
        print("  device: NOT FOUND in Taranac")

prefix = "  [config] " if findings_only else "  x "
note_prefix = "  [note]   " if findings_only else "  ! "
for p in d.get("problems", []):
    print(prefix + p)
for n in d.get("notes", []):
    print(note_prefix + n)
PY

PREFLIGHT_JSON=""
if [ -n "${API_CT}" ]; then
  echo "→ Checking how ${DEVICE_IP} is configured in Taranac…"
  if PREFLIGHT_JSON="$(docker exec "${API_CT}" python -m app.scripts.diag \
        preflight --device-ip "${DEVICE_IP}" --protocol "${PROTOCOL}" 2>/dev/null)" \
     && [ -n "${PREFLIGHT_JSON}" ]; then
    printf '%s' "${PREFLIGHT_JSON}" > "${PREFLIGHT_FILE}"
    python3 "${RENDER_PY}" "${PREFLIGHT_FILE}" || echo "  (could not render the preflight result)"
  else
    echo "  ! Preflight failed — continuing with the capture anyway."
    PREFLIGHT_JSON=""
  fi
else
  echo "! The api container is not running — skipping the configuration check."
  echo "  The capture still works, but nothing will verify the device is set up."
fi
echo

# A host-checks finding on screen: prose folded to <width> under <first>/<rest>
# prefixes, a line indented by 4 (a command) kept whole so it can be pasted.
render_finding() {  # <first prefix> <rest prefix> <width>  (the finding on stdin)
  local rest="$2" width="$3" line pre="$1"
  while IFS= read -r line; do
    case "${line}" in
      "    "*) printf '%s%s\n' "${rest}" "${line}" ;;
      *) printf '%s\n' "${line^}" | fold -s -w "${width}" | sed "1s/^/${pre}/; 2,\$s/^/${rest}/; s/[[:space:]]*\$//" ;;
    esac
    pre="${rest}"
  done
}

# Where the answer to this device leaves the host — before the capture, because when
# it goes into a Docker bridge every other finding is beside the point: requests
# arrive, configuration and key are fine, and nothing ever gets back.
REPLY_ROUTE_FINDING=""
if declare -F hc_reply_route_finding >/dev/null; then
  REPLY_ROUTE_FINDING="$(hc_reply_route_finding "${DEVICE_IP}")"
  if [ -n "${REPLY_ROUTE_FINDING}" ]; then
    printf '%s\n' "${REPLY_ROUTE_FINDING}" | render_finding '! ' '  ' 86
    echo
  fi
fi

# ── Step 2: which ports is the daemon ACTUALLY listening on? ────────────────
# Read them from the running process, never from the documented defaults: a
# custom port is exactly the kind of thing that makes a capture come back empty
# and get blamed on the device.
mapfile -t CONTAINER_PORTS < <(
  docker exec "${DAEMON_CT}" sh -c '(ss -lntup 2>/dev/null || netstat -lntup 2>/dev/null)' 2>/dev/null \
    | awk '$0 ~ /LISTEN|udp/ { print $4 }' \
    | sed 's/.*://' \
    | grep -E '^[0-9]+$' \
    | sort -un
)
# Drop loopback-only helper sockets (FreeRADIUS status server, docker DNS):
# they never carry device traffic and would widen the filter for nothing.
mapfile -t LOCAL_ONLY < <(
  docker exec "${DAEMON_CT}" sh -c '(ss -lntup 2>/dev/null || netstat -lntup 2>/dev/null)' 2>/dev/null \
    | awk '$4 ~ /^127\./ { print $4 }' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -un
)
PORTS=()
for p in "${CONTAINER_PORTS[@]:-}"; do
  [ -n "${p}" ] || continue
  skip=""
  for l in "${LOCAL_ONLY[@]:-}"; do [ "${p}" = "${l}" ] && skip=1; done
  [ -n "${skip}" ] || PORTS+=("${p}")
done

# The published host ports too. TACACS+, RADIUS and NAC publish the same number
# they bind, so for them the two sets agree; a port an override remaps (host
# 1820 → container 1812) would carry one number on the physical interface and
# the other on the bridge after docker's DNAT — filter on both.
mapfile -t HOST_PORTS < <(docker port "${DAEMON_CT}" 2>/dev/null | sed 's/.*://' | grep -E '^[0-9]+$' | sort -un)
for p in "${HOST_PORTS[@]:-}"; do
  [ -n "${p}" ] || continue
  seen=""
  for q in "${PORTS[@]:-}"; do [ "${p}" = "${q}" ] && seen=1; done
  [ -n "${seen}" ] || PORTS+=("${p}")
done

# What the daemon itself listens on, recorded before the capture list grows a
# port the daemon has nothing to do with.
DAEMON_PORT_LIST="$(IFS=,; echo "${PORTS[*]}")"

# CoA (RFC 5176) is the one direction the daemon never sees: it leaves the api
# container for the DEVICE's port 3799 (or whatever the Device -> group ->
# nac.coa_port chain resolves to), and nothing in the daemon container listens
# on it. Filtering on the daemon's ports alone therefore hides every disconnect,
# VLAN change, port bounce and stale-session probe — and hides the switch's
# answer to them, which is usually the whole question.
if [ -n "${PREFLIGHT_JSON}" ]; then
  mapfile -t COA_PORTS < <(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit(0)
for p in d.get("coa_ports") or []:
    print(p)
' "${PREFLIGHT_FILE}" 2>/dev/null || true)
  for p in "${COA_PORTS[@]:-}"; do
    [ -n "${p}" ] || continue
    seen=""
    for q in "${PORTS[@]:-}"; do [ "${p}" = "${q}" ] && seen=1; done
    [ -n "${seen}" ] || PORTS+=("${p}")
  done
fi

if [ ${#PORTS[@]} -eq 0 ]; then
  echo "✗ ${DAEMON_CT} is running but is not listening on any port." >&2
  echo "  Check the daemon's own log — it likely failed to load its config:" >&2
  echo "      ./taranac logs ${PROTOCOL}" >&2
  exit 1
fi

PORT_LIST="$(IFS=,; echo "${PORTS[*]}")"
echo "→ ${DAEMON_CT} is listening on: ${DAEMON_PORT_LIST:-${PORT_LIST}}"
if [ "${PORT_LIST}" != "${DAEMON_PORT_LIST:-${PORT_LIST}}" ]; then
  echo "→ Capturing CoA as well, on port(s): $(IFS=,; echo "${COA_PORTS[*]:-}")"
fi

# ── Step 3: tcpdump ─────────────────────────────────────────────────────────
if ! command -v tcpdump >/dev/null 2>&1; then
  echo "✗ tcpdump is not installed on this host — it is what captures the traffic." >&2
  echo >&2
  if command -v apt-get >/dev/null 2>&1; then
    echo "    sudo apt-get install -y tcpdump" >&2
  elif command -v dnf >/dev/null 2>&1; then
    echo "    sudo dnf install -y tcpdump" >&2
  elif command -v yum >/dev/null 2>&1; then
    echo "    sudo yum install -y tcpdump" >&2
  else
    echo "    install the 'tcpdump' package with this system's package manager" >&2
  fi
  echo >&2
  echo "  Then run this command again." >&2
  exit 1
fi

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  if sudo -n true 2>/dev/null; then
    SUDO="sudo -n"
  else
    echo "✗ Capturing packets needs root, and this account cannot sudo without a password." >&2
    echo "  Re-run as root:   sudo ./taranac diagnose --protocol ${PROTOCOL} --device ${DEVICE_IP}" >&2
    exit 1
  fi
fi

# ── Step 4: prepare the bundle ──────────────────────────────────────────────
STAMP="$(date -u +%Y%m%d-%H%M%S)"
BUNDLE="taranac-diag-${PROTOCOL}-${DEVICE_IP//[.:]/_}-${STAMP}"
WORK="${OUT_DIR}/${BUNDLE}"
mkdir -p "${WORK}"
[ -n "${PREFLIGHT_JSON}" ] && printf '%s\n' "${PREFLIGHT_JSON}" > "${WORK}/preflight.json"

# ── IPv6: does an IPv6 device reach this daemon with its own address? ───────
# Four things decide it, and none of them is visible from the device: Docker (28.0+,
# ip6tables on — host-checks.sh), the kernel, the daemon listening on IPv6 at the
# published port, and Docker's IPv6 DNAT for that port (root: ${SUDO}). Missing any
# one, the device gets no answer or arrives from the gateway's address — and an
# inventory entry covering the gateway decides which key it is held to.
IPV6_PROBLEMS=()
IPV6_NOTES=()
if [ -f "${LIB}/host-checks.sh" ]; then
  DAEMON_NET="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${DAEMON_CT}" 2>/dev/null | awk '{ print $1 }' || true)"
  {
    echo "IPv6 — what this host and ${DAEMON_CT} do with an IPv6 device"
    echo "================================================================"
    hc_facts
    echo "stack_network  : ${DAEMON_NET:-unknown}$(hc_stack_has_ipv6 "${DAEMON_NET:-taranac_default}" && echo ' (carries IPv6)' || echo ' (IPv4 only — IPv6 devices arrive from its gateway)')"
    echo
    echo "Published ports of ${DAEMON_CT} — the IPv6 listener is read inside the container,"
    echo "the DNAT in this host's IPv6 nat table:"
    hc_v6_ports "${DAEMON_CT}" "${SUDO}"
  } > "${WORK}/ipv6.txt" 2>/dev/null || true
  mapfile -t IPV6_PROBLEMS < <(hc_problems 2>/dev/null)
  IPV6_PROBLEMS+=(${HC_V6_FINDINGS[@]+"${HC_V6_FINDINGS[@]}"})
  if [ -n "${API_CT}" ]; then
    _gw="$(hc_stack_gateway "${DAEMON_NET:-taranac_default}")"
    _gw_rc=0
    _gw_rows="$(hc_gateway_entries "${API_CT}" "${DAEMON_NET:-taranac_default}" 2>/dev/null)" || _gw_rc=$?
    if [ "${_gw_rc}" = 2 ]; then
      printf '\nInventory entries covering the Docker gateway: not checked — %s did not answer within %s s.\n' \
        "${API_CT}" "${HC_EXEC_TIMEOUT:-30}" >> "${WORK}/ipv6.txt"
    fi
    if [ -n "${_gw_rows}" ]; then
      {
        echo
        echo "Inventory entries covering the Docker gateway ${_gw} (an IPv6 device matches them only"
        echo "when it arrives through Docker's proxy — ip6tables off, Docker older than 28, or no IPv6 on the"
        echo "stack network; with its own address it does not):"
        printf '%s\n' "${_gw_rows}" | awk -F'\t' '{ printf "  %s [%s] (%s)\n", $1, $2, $3 }'
      } >> "${WORK}/ipv6.txt"
      # A finding only while IPv6 devices still arrive from the gateway (hc_gateway_finding);
      # once they arrive with their own address the list above is the whole story.
      _gw_finding="$(hc_gateway_finding "${DAEMON_NET:-taranac_default}" "${_gw}" "${_gw_rows}")"
      [ -z "${_gw_finding}" ] || IPV6_NOTES+=("${_gw_finding}")
    fi
  fi
fi

# Log positions BEFORE the capture. Slicing by byte offset rather than by
# timestamp is deliberate: the daemons log in three different time formats
# (tac_plus' syslog has no year at all), and a parser for each is a parser that
# can silently return nothing. A byte offset cannot misread a date.
# Not just the top level: tac_plus files its per-day authentication,
# authorization and accounting logs under /var/log/taranac/<kind>/<YYYYMM>/, and
# the authorization log is where a request rejected before the ruleset shows up
# — the exact case a top-level-only search would miss. Restricted to files
# touched in the last day so a year of archives does not end up in the bundle.
file_inode() {  # <path in the daemon container> → its inode number, or nothing
  local ino
  ino="$(docker exec "${DAEMON_CT}" sh -c "stat -c %i '${1}' 2>/dev/null" 2>/dev/null | tr -d '[:space:]' || true)"
  case "${ino}" in ''|*[!0-9]*) ino="" ;; esac
  printf '%s' "${ino}"
}
declare -A LOG_START
# The inode too: busybox syslogd rotates syslog.log by rename (to syslog.log.0),
# and a byte offset into the old inode means nothing in the new one.
declare -A LOG_INODE
SLICE_EPOCH="$(date -u +%s)"
mapfile -t LOG_FILES < <(docker exec "${DAEMON_CT}" sh -c \
  'find /var/log/taranac -maxdepth 3 -type f -name "*.log" -mtime -1 2>/dev/null' 2>/dev/null || true)
LOG_OFFSETS=""
for f in "${LOG_FILES[@]:-}"; do
  [ -n "${f}" ] || continue
  offset="$(docker exec "${DAEMON_CT}" sh -c "wc -c < '${f}' 2>/dev/null || echo 0" 2>/dev/null | tr -d '[:space:]')"
  # A non-numeric answer (docker hiccup, file vanished) must not silently become
  # 0 — that would quietly ship the WHOLE log and call it "the window".
  case "${offset}" in
    ''|*[!0-9]*) offset=0 ;;
  esac
  LOG_START["${f}"]="${offset}"
  LOG_INODE["${f}"]="$(file_inode "${f}")"
  LOG_OFFSETS="${LOG_OFFSETS}${f} @ ${offset}"$'\n'
done

# Capture on `any`: one process covering the physical interface AND the docker
# bridge. Yes, a packet crossing both appears twice — that duplication is the
# point. Two copies means it was forwarded; one copy on the physical interface
# alone means it never reached the container.
# ICMP from this device belongs in the capture as much as the ports do: a
# "port unreachable" is how a switch says nothing is listening where we send
# — for CoA the difference between "the switch ignored our request" and "the
# request never had a listener" is the difference between two opposite
# diagnoses, and it is invisible in a ports-only filter.
FILTER="host ${DEVICE_IP} and ((port $(IFS=' '; echo "${PORTS[*]}" | sed 's/ / or port /g')) or icmp)"
PCAP="${WORK}/capture.pcap"

echo
echo "→ Capturing on all interfaces, filter: ${FILTER}"
# -C/-W caps the size so a forgotten collector cannot fill the disk. tcpdump
# appends a rotation suffix to the name when -C is used (capture.pcap1), so the
# real file is resolved after the capture rather than assumed here.
#
# -Z is not optional: on Debian/Ubuntu tcpdump drops privileges to the unrelated
# 'tcpdump' user right after opening the socket, and that user cannot create the
# output file in an operator-owned directory — the capture dies instantly with
# "Permission denied" on a path that is plainly writable. Hand it back the
# invoking account so the file lands with the right owner.
CAPTURE_USER="$(id -un)"
# shellcheck disable=SC2086
${SUDO} tcpdump -i any -s ${SNAPLEN} -Z "${CAPTURE_USER}" -w "${PCAP}" \
  -C "${MAX_FILE_MB}" -W 1 -U "${FILTER}" >"${WORK}/tcpdump.stderr" 2>&1 &
TCPDUMP_PID=$!

# `kill -0` is the usual liveness test, but tcpdump runs under sudo as root and
# this shell does not: kill -0 then fails with EPERM on a perfectly alive
# process, which reads exactly like "it died". /proc needs no privilege.
alive() { [ -d "/proc/${1}" ]; }

cleanup() {
  if alive "${TCPDUMP_PID}"; then
    ${SUDO} kill -INT "${TCPDUMP_PID}" 2>/dev/null || true
    wait "${TCPDUMP_PID}" 2>/dev/null || true
  fi
}
trap 'cleanup; echo; echo "Interrupted — collecting what we have."' INT TERM

sleep 1
if ! alive "${TCPDUMP_PID}"; then
  echo "✗ tcpdump exited immediately:" >&2
  sed 's/^/    /' "${WORK}/tcpdump.stderr" >&2
  exit 1
fi

START_EPOCH="$(date -u +%s)"
STARTED_AT="$(date -u -d "@${START_EPOCH}" +%Y-%m-%dT%H:%M:%SZ)"
echo
echo "════════════════════════════════════════════════════════════════"
echo "  Capturing. Reproduce the problem on ${DEVICE_IP} now."
if [ -n "${DURATION}" ]; then
  echo "  Stopping automatically in ${DURATION}s."
  echo "════════════════════════════════════════════════════════════════"
  sleep "${DURATION}"
else
  echo "  Press Enter when you are done."
  echo "════════════════════════════════════════════════════════════════"
  read -r _ || true
fi

cleanup
trap - INT TERM
END_EPOCH="$(date -u +%s)"
ENDED_AT="$(date -u -d "@${END_EPOCH}" +%Y-%m-%dT%H:%M:%SZ)"
echo
echo "→ Capture stopped."

# ── Step 5: collect everything else ─────────────────────────────────────────
mkdir -p "${WORK}/logs" "${WORK}/config"

# Resolve the file tcpdump actually wrote and give it the canonical name. Done
# here, immediately after the capture, because everything below — the decode
# above all — refers to ${PCAP} by that name.
if [ ! -f "${PCAP}" ]; then
  ROTATED="$(ls -1 "${PCAP}"* 2>/dev/null | head -1 || true)"
  [ -n "${ROTATED}" ] && ${SUDO} mv "${ROTATED}" "${PCAP}"
fi
[ -f "${PCAP}" ] && ${SUDO} chown "$(id -u):$(id -g)" "${PCAP}" 2>/dev/null || true

# Count packets here, before anything decides whether to decode: an empty
# capture is still a 24-byte file, so "the file exists" is not the same as
# "there is traffic", and acting on the file alone produced a bundle that
# announced a decode of nothing.
PKT_COUNT=0
CAPTURE_TRUNCATED=""
if [ -f "${PCAP}" ]; then
  PKT_COUNT="$(tcpdump -r "${PCAP}" 2>/dev/null | wc -l | tr -d '[:space:]')"
  # At the cap, -W 1 wraps and overwrites from the start: the tail survived,
  # the beginning did not. Say so — a silently half-missing trace is worse
  # than a short one, because the gap looks like the device went quiet.
  size_mb=$(( $(stat -c %s "${PCAP}" 2>/dev/null || echo 0) / 1048576 ))
  [ "${size_mb}" -ge "${MAX_FILE_MB}" ] && CAPTURE_TRUNCATED=1
fi

# Files that appeared DURING the window are not in the list taken before it —
# a debug log switched on to reproduce the problem, or the first log line after
# midnight rolls to a new daily file. Those are exactly the interesting ones, so
# look again and take anything new from the beginning.
mapfile -t LOG_FILES_AFTER < <(docker exec "${DAEMON_CT}" sh -c \
  'find /var/log/taranac -maxdepth 3 -type f -name "*.log" -mtime -1 2>/dev/null' 2>/dev/null || true)
for f in "${LOG_FILES_AFTER[@]:-}"; do
  [ -n "${f}" ] || continue
  known=""
  for seen_file in "${LOG_FILES[@]:-}"; do [ "${f}" = "${seen_file}" ] && known=1; done
  if [ -z "${known}" ]; then
    LOG_FILES+=("${f}")
    LOG_START["${f}"]=0
    LOG_OFFSETS="${LOG_OFFSETS}${f} @ 0 (appeared during the capture)"$'\n'
  fi
done

ROTATED_NOTE=""
for f in "${LOG_FILES[@]:-}"; do
  [ -n "${f}" ] || continue
  start="${LOG_START[${f}]:-0}"
  now="$(docker exec "${DAEMON_CT}" sh -c "wc -c < '${f}' 2>/dev/null || echo 0" 2>/dev/null | tr -d '[:space:]')"
  case "${now}" in ''|*[!0-9]*) now=0 ;; esac
  # Where the slice is read from: the file itself, or — when it was renamed to
  # <file>.0 mid-window (busybox syslogd's rotation) — the old inode from the
  # offset on, then the new file whole. Nothing is lost there, so no [logs] note:
  # a crash storm (~30 lines of SIGSEGV apology each) rotates syslog.log within a
  # window almost surely, and the crash lines are what the window is for.
  src="'${f}'"
  start_ino="${LOG_INODE[${f}]:-}"
  now_ino=""
  [ -z "${start_ino}" ] || now_ino="$(file_inode "${f}")"
  if [ -n "${start_ino}" ] && [ -n "${now_ino}" ] && [ "${now_ino}" != "${start_ino}" ] \
     && [ "$(file_inode "${f}.0")" = "${start_ino}" ]; then
    src="'${f}.0'"
    slice_rest="; cat '${f}' 2>/dev/null"
  else
    slice_rest=""
    # The file shrank, or is another file now: the log trimmer rotated or
    # truncated it mid-window, so the offset points at the wrong content. Taking
    # the file WHOLE was the first instinct and it is wrong — observed live, it put
    # seven days and 679KB of unrelated log into an 18-second bundle, burying the
    # part that mattered. Take a bounded tail instead and say so, rather than
    # pretending precision we no longer have.
    if [ "${now}" -lt "${start}" ] || { [ -n "${now_ino}" ] && [ "${now_ino}" != "${start_ino}" ]; }; then
      start=$(( now > 262144 ? now - 262144 : 0 ))
      ROTATED_NOTE="${ROTATED_NOTE}${f} "
    fi
  fi
  # Flatten the path into the filename: three subdirectories can each hold a
  # file named 2026-08-12.log, and basename alone would silently keep one.
  flat="$(printf '%s' "${f#/var/log/taranac/}" | tr '/' '_')"
  # A byte offset can land mid-line, and then the slice opens with the tail of
  # a sentence — seen in a real bundle as "ser=ad_user1 rule=15 …", which reads
  # like a corrupted log. That fragment belongs to an event from BEFORE the
  # window anyway, so drop it — but only when the cut really was mid-line:
  # check whether the byte just before the slice is a newline.
  drop_partial=""
  if [ "${start}" -gt 0 ]; then
    boundary="$(docker exec "${DAEMON_CT}" sh -c \
      "tail -c +${start} ${src} 2>/dev/null | head -c 1 | od -An -c | tr -d '[:space:]'" 2>/dev/null || true)"
    [ "${boundary}" = '\n' ] || drop_partial=1
  fi
  if [ -n "${drop_partial}" ]; then
    docker exec "${DAEMON_CT}" sh -c "tail -c +$((start + 1)) ${src} 2>/dev/null${slice_rest}" \
      | tail -n +2 > "${WORK}/logs/${flat}" 2>/dev/null || true
  else
    docker exec "${DAEMON_CT}" sh -c "tail -c +$((start + 1)) ${src} 2>/dev/null${slice_rest}" \
      > "${WORK}/logs/${flat}" 2>/dev/null || true
  fi
  # Drop the empties so the bundle shows what actually happened, not a directory
  # of zero-byte files that reads like data was collected.
  [ -s "${WORK}/logs/${flat}" ] || rm -f "${WORK}/logs/${flat}"
done

# ── Context logs from the services around the daemon ────────────────────────
# The chosen daemon's log is sliced to the window; these are short tails, and
# they earn their place for two reasons.
#
# Winbind is the one that actually verifies a DOMAIN password: MS-CHAPv2 and
# PEAP for directory accounts go out through ntlm_auth, so when a domain login
# fails the reason is in winbind's log and NOWHERE in ours — the RADIUS side
# only sees "the backend said no".
#
# The other two daemons are here because the operator may have collected the
# wrong protocol. A device sending RADIUS while `--protocol tacacs` runs
# produces an empty capture and a bundle that says "nothing arrived", when the
# truth — traffic, on the other port — is one file away.
mkdir -p "${WORK}/logs/context"
context_tail() {  # $1 = container, $2 = directory to look in
  local container="$1" directory="$2" file base
  docker inspect -f '{{.State.Running}}' "${container}" 2>/dev/null | grep -q true || return 0
  while IFS= read -r file; do
    [ -n "${file}" ] || continue
    base="$(printf '%s' "${container}_${file#"${directory}"/}" | tr '/' '_')"
    docker exec "${container}" sh -c "tail -c 65536 '${file}' 2>/dev/null" \
      > "${WORK}/logs/context/${base}" 2>/dev/null || true
    [ -s "${WORK}/logs/context/${base}" ] || rm -f "${WORK}/logs/context/${base}"
  done < <(docker exec "${container}" sh -c \
    "find '${directory}' -maxdepth 2 -type f \\( -name '*.log' -o -name 'log.*' \\) -mmin -30 2>/dev/null | head -12" 2>/dev/null || true)
}

# Winbind first — it is the one nobody thinks to ask for.
if WINBIND_CT="$(find_container "taranac-winbind" 2>/dev/null)"; then
  context_tail "${WINBIND_CT}" "/var/log/samba"
fi
for other in taranac-tacacs taranac-radius taranac-nac; do
  case "${other}" in *"${PROTOCOL}") continue ;; esac   # the chosen daemon is sliced above
  if OTHER_CT="$(find_container "${other}" 2>/dev/null)"; then
    context_tail "${OTHER_CT}" "/var/log/taranac"
  fi
done

# The backend, sliced to the capture window. It logs to stdout, so this is
# `docker logs` rather than a file tail. It earns its place for the half of NAC
# that never passes through the daemon: CoA. A disconnect, a VLAN change, a port
# bounce and the stale-session probe are all sent from here, and their outcome
# ("CoA-ACK received", "Timeout waiting for CoA response", "no CoA secret") is
# recorded ONLY here — the daemon log cannot mention a packet it never saw.
if [ -n "${API_CT}" ]; then
  docker logs --since "${STARTED_AT}" --until "${ENDED_AT}" "${API_CT}" \
    > "${WORK}/logs/context/${API_CT}_stdout.log" 2>&1 || true
  # Nothing during the window is the normal case for a short capture; keep the
  # last lines instead of an empty file, so "was the worker even running?" has
  # an answer.
  if [ ! -s "${WORK}/logs/context/${API_CT}_stdout.log" ]; then
    docker logs --tail 200 "${API_CT}" \
      > "${WORK}/logs/context/${API_CT}_stdout.log" 2>&1 || true
  fi
  [ -s "${WORK}/logs/context/${API_CT}_stdout.log" ] || rm -f "${WORK}/logs/context/${API_CT}_stdout.log"
fi
rmdir "${WORK}/logs/context" 2>/dev/null || true

# Generated daemon config, with every secret masked. The config is the single
# place a plaintext key is legitimately written, so it is also the one file
# that must never be handed over as-is.
case "${PROTOCOL}" in
  tacacs) CONFIG_SRC="/etc/tac_plus" ;;
  *)      CONFIG_SRC="/etc/raddb" ;;
esac
docker exec "${DAEMON_CT}" sh -c "find ${CONFIG_SRC} -maxdepth 1 -type f \( -name '*.conf' -o -name '*.cfg' \) -exec cat {} + 2>/dev/null" \
  | sed -E 's/((key|secret|password|passwd)[[:space:]]*=[[:space:]]*)("?[^"[:space:]]+"?)/\1<MASKED>/Ig' \
  > "${WORK}/config/daemon-config.masked.txt" 2>/dev/null || true

# The daemon's own stdout, sliced to the window by docker's timestamps. FreeRADIUS
# runs with `-l stdout`, and that is the ONLY place it says why a TLS handshake
# failed ("OpenSSL says error 23 : certificate revoked") — the handler's log sees
# just "EAP sub-module failed". Under logs/stdout/, not logs/: LOG_BYTES below
# counts the top level only, and a daemon chattering about its own timers must not
# turn "packets arrived and nothing was recorded" into a false [ok].
mkdir -p "${WORK}/logs/stdout"
docker logs --since "${STARTED_AT}" --until "${ENDED_AT}" "${DAEMON_CT}" \
  > "${WORK}/logs/stdout/${DAEMON_CT}.log" 2>&1 || true
[ -s "${WORK}/logs/stdout/${DAEMON_CT}.log" ] || rm -f "${WORK}/logs/stdout/${DAEMON_CT}.log"
rmdir "${WORK}/logs/stdout" 2>/dev/null || true

# ── The daemon's incident traces ────────────────────────────────────────────
# radius/nac: every restart the radiusd supervisor causes (a crashed radiusd
# respawned, a crash loop, a misroute it could not cure) leaves
# trace-<UTC>-<reason>.json and a line in incidents.json on the log volume, which
# outlives the container. tacacs: crash_watch writes the same for worker crashes
# (and for its own and syslogd's restarts); its cursor (.syslog_cursor, no .json)
# is not evidence and stays. All of them, not just the window: the restart that
# matters may be the one that came before. The api mounts the same volume at
# /app/logs/<protocol>: that is where they are read from when the daemon
# container is restarting — the very moment they matter.
if [ "${PROTOCOL}" = "radius" ] || [ "${PROTOCOL}" = "nac" ] || [ "${PROTOCOL}" = "tacacs" ]; then
  mkdir -p "${WORK}/supervisor"
  TRACE_CT="${DAEMON_CT}"
  TRACE_DIR="/var/log/taranac/supervisor"
  TRACE_FILES="$(docker exec "${TRACE_CT}" sh -c "ls ${TRACE_DIR} 2>/dev/null" 2>/dev/null || true)"
  if [ -z "${TRACE_FILES}" ] && [ -n "${API_CT}" ]; then
    TRACE_CT="${API_CT}"
    TRACE_DIR="/app/logs/${PROTOCOL}/supervisor"
    TRACE_FILES="$(docker exec "${TRACE_CT}" sh -c "ls ${TRACE_DIR} 2>/dev/null" 2>/dev/null || true)"
  fi
  for f in ${TRACE_FILES}; do
    case "${f}" in
      *.json)
        docker exec "${TRACE_CT}" cat "${TRACE_DIR}/${f}" \
          > "${WORK}/supervisor/${f}" 2>/dev/null || rm -f "${WORK}/supervisor/${f}"
        ;;
    esac
  done
  rmdir "${WORK}/supervisor" 2>/dev/null || true
fi

# ── [crash]: did the daemon crash during the window? ────────────────────────
# tacacs: tac_plus-ng's master logs every worker death to syslog.log; which lines
# are a crash is crash_watch's rule, run where it lives — inside the tacacs
# container (`count`, lines on stdin) — over the window's slice. Not counted when
# that container is gone or older than crash_watch (1.3.x): CRASH_NOTE says so.
# When the slice is a bounded tail ([logs]), only the lines stamped since the
# window's start go in: a crash from before it is not this window's.
# radius/nac: the supervisor's incident index, filtered to the window.
CRASH_FINDING=""
CRASH_NOTE=""
CRASH_PY="${LIB}/diagnose-crash.py"
if [ "${PROTOCOL}" = "tacacs" ] && [ -s "${WORK}/logs/syslog.log" ] && [ -f "${CRASH_PY}" ]; then
  SYSLOG_IN="${WORK}/logs/syslog.log"
  case " ${ROTATED_NOTE}" in
    *" /var/log/taranac/syslog.log "*)
      SYSLOG_IN="$(mktemp)"
      python3 "${CRASH_PY}" syslog-since --since "${SLICE_EPOCH}" < "${WORK}/logs/syslog.log" > "${SYSLOG_IN}" 2>/dev/null || true
      ;;
  esac
  CRASH_COUNTS="$(docker exec -i "${DAEMON_CT}" env PYTHONPATH=/opt/scripts python3 -m crash_watch count \
    < "${SYSLOG_IN}" 2>/dev/null || true)"
  [ "${SYSLOG_IN}" = "${WORK}/logs/syslog.log" ] || rm -f "${SYSLOG_IN}"
  # diagnose-crash.py exits 3 when crash_watch's answer is missing; any other
  # failure is the helper's own, and saying "did not run crash_watch" then would
  # send the operator to a container that is fine.
  crash_rc=0
  CRASH_FINDING="$(python3 "${CRASH_PY}" tacacs --counts "${CRASH_COUNTS}" 2>/dev/null)" || crash_rc=$?
  if [ "${crash_rc}" -eq 3 ]; then
    CRASH_FINDING=""
    CRASH_NOTE="  [note]    Worker crashes were not counted: ${DAEMON_CT} did not run crash_watch (stopped, or older than 1.4.0)."
  elif [ "${crash_rc}" -ne 0 ]; then
    CRASH_FINDING=""
    CRASH_NOTE="  [note]    Worker crashes were not counted: diagnose-crash.py failed on this host (exit ${crash_rc})."
  fi
elif { [ "${PROTOCOL}" = "radius" ] || [ "${PROTOCOL}" = "nac" ]; } \
     && [ -f "${WORK}/supervisor/incidents.json" ] && [ -f "${CRASH_PY}" ]; then
  CRASH_FINDING="$(python3 "${CRASH_PY}" supervisor --index "${WORK}/supervisor/incidents.json" \
    --start "${START_EPOCH}" --end "${END_EPOCH}" 2>/dev/null || true)"
fi

# ── [overload]: did the node drop requests because it had too many? ─────────
# radius/nac: the supervisor counts every request radiusd left unanswered under
# overload (expired in the queue, refused at a limit, EAP sessions refused, lost
# by the kernel) in supervisor/overload.json, collected above. A request from the
# device may be among them: the NAS retransmits, then fails over.
# tacacs: crash_watch counts what tac_plus-ng shed (expired in the MAVIS backlog,
# abandoned while queued, the connection limit reached) into the same file name;
# a device does not retransmit, it fails over after its own timeout.
OVERLOAD_FINDING=""
if { [ "${PROTOCOL}" = "radius" ] || [ "${PROTOCOL}" = "nac" ] || [ "${PROTOCOL}" = "tacacs" ]; } \
   && [ -f "${WORK}/supervisor/overload.json" ] && [ -f "${CRASH_PY}" ]; then
  OVERLOAD_FINDING="$(python3 "${CRASH_PY}" overload --file "${WORK}/supervisor/overload.json" \
    --start "${START_EPOCH}" --end "${END_EPOCH}" --config "${WORK}/config/daemon-config.masked.txt" \
    --daemon "${PROTOCOL}" 2>/dev/null || true)"
fi

# ── NAC: is EAP-TLS revocation actually applied on this node? ───────────────
# A revocation can be in the database and still not reach FreeRADIUS: checking
# off, this node's disk behind the DB, no hash link to the file, an expired CRL,
# or radiusd not having rebuilt its store yet. Each of those leaves a different
# trace in a different place, so all of them are collected and compared here:
#   config/eap.masked.txt   the rendered eap module (check_crl, ca_policy lines, reload interval, cache)
#   crl/inventory.tsv       the CRL directory as radiusd sees it, read INSIDE the nac
#                           container by crl-inventory.sh (openssl is in that image)
#   crl/files/              copies of every CRL and CA certificate there — public
#                           data by design; a file carrying a private key is skipped
#   crl/crl-facts.json      what the database holds per source, and the per-CA CRL policy
#                           with the chain the daemon walks from each CA (app.scripts.diag);
#                           per-CA OCSP: the lines, blockers, open alerts, the last day's
#                           OCSP rejects by class and a live probe of each responder URL
#                           (from the api container, 15 s in all)
#   crl/report.txt          diagnose-crl.py's comparison of all of the above with
#                           the window's logs; its findings go into summary.txt
CRL_FINDINGS=""
if [ "${PROTOCOL}" = "nac" ]; then
  mkdir -p "${WORK}/crl"
  EAP_SRC="/etc/raddb/mods-enabled/eap"
  docker exec "${DAEMON_CT}" sh -c "cat '${EAP_SRC}' 2>/dev/null" \
    | sed -E 's/((key|secret|password|passwd)[[:space:]]*=[[:space:]]*)("?[^"[:space:]]+"?)/\1<MASKED>/Ig' \
    > "${WORK}/config/eap.masked.txt" 2>/dev/null || true
  [ -s "${WORK}/config/eap.masked.txt" ] || rm -f "${WORK}/config/eap.masked.txt"
  # The directory radiusd loads CRLs from is the rendered ca_path — but only while
  # check_crl is on. With checking off, ca_path is the server-certificate directory
  # and no CRL is consulted; the deployed CRL directory is still described, so the
  # bundle shows what turning checking on would load.
  CRL_PATH="/etc/raddb/certs/crl"
  if [ -f "${WORK}/config/eap.masked.txt" ] \
     && grep -Eq '^[[:space:]]*check_crl[[:space:]]*=[[:space:]]*yes' "${WORK}/config/eap.masked.txt"; then
    rendered="$(sed -nE 's/^[[:space:]]*ca_path[[:space:]]*=[[:space:]]*"?([^"[:space:]]+)"?.*/\1/p' \
      "${WORK}/config/eap.masked.txt" | head -1)"
    [ -n "${rendered}" ] && CRL_PATH="${rendered}"
  fi
  if [ -f "${LIB}/crl-inventory.sh" ]; then
    docker exec -i "${DAEMON_CT}" sh -s -- "${CRL_PATH}" --serials --radiusd \
      < "${LIB}/crl-inventory.sh" > "${WORK}/crl/inventory.tsv" 2>/dev/null || true
    # Copy only what the inventory described as a certificate or a CRL: a name it
    # skipped (private key, unreadable) never leaves the container.
    mkdir -p "${WORK}/crl/files"
    awk -F'\t' '$1 == "CRL" || $1 == "CERT" { print $2 }' "${WORK}/crl/inventory.tsv" 2>/dev/null \
      | sort -u | while IFS= read -r name; do
        case "${name}" in */*|.*|'') continue ;; esac
        docker exec "${DAEMON_CT}" sh -c "cat '${CRL_PATH}/${name}'" \
          > "${WORK}/crl/files/${name}" 2>/dev/null || rm -f "${WORK}/crl/files/${name}"
      done
    rmdir "${WORK}/crl/files" 2>/dev/null || true
  else
    echo "! crl-inventory.sh is missing from the bundle — the CRL directory is not described." \
      > "${WORK}/crl/inventory.missing.txt"
  fi
  if [ -n "${API_CT}" ]; then
    docker exec "${API_CT}" python -m app.scripts.diag crl-facts \
      > "${WORK}/crl/crl-facts.json" 2>/dev/null || echo '{"error": "crl-facts failed"}' > "${WORK}/crl/crl-facts.json"
  fi
  if [ -f "${LIB}/diagnose-crl.py" ] && [ -s "${WORK}/crl/inventory.tsv" ]; then
    CRL_FINDINGS_FILE="$(mktemp)"
    python3 "${LIB}/diagnose-crl.py" --inventory "${WORK}/crl/inventory.tsv" \
      --facts "${WORK}/crl/crl-facts.json" --eap "${WORK}/config/eap.masked.txt" \
      --logs "${WORK}/logs" --findings-out "${CRL_FINDINGS_FILE}" \
      > "${WORK}/crl/report.txt" 2>"${WORK}/crl/report.stderr" || true
    [ -s "${WORK}/crl/report.stderr" ] || rm -f "${WORK}/crl/report.stderr"
    CRL_FINDINGS="$(cat "${CRL_FINDINGS_FILE}" 2>/dev/null || true)"
    rm -f "${CRL_FINDINGS_FILE}"
  fi
fi

# What Taranac itself recorded during the window.
if [ -n "${API_CT}" ]; then
  docker exec "${API_CT}" python -m app.scripts.diag db-logs \
    --device-ip "${DEVICE_IP}" --protocol "${PROTOCOL}" \
    --since "${STARTED_AT}" --until "${ENDED_AT}" \
    > "${WORK}/db-logs.json" 2>/dev/null || echo '{"error": "db-logs failed"}' > "${WORK}/db-logs.json"
fi

# Decode the capture. This is the whole reason the bundle can afford to omit the
# shared secret: the key stays in the api container, the capture goes in, and
# readable text comes back. For TACACS+ this is the difference between a usable
# bundle and an opaque one — its bodies are obfuscated, so without this step
# nobody outside the customer's own network could read them at all.
if [ -n "${API_CT}" ] && [ "${PKT_COUNT}" -gt 0 ]; then
  if docker cp "${PCAP}" "${API_CT}:/tmp/taranac-diag-capture.pcap" >/dev/null 2>&1; then
    # Keep the decoder's stderr instead of discarding it. Swallowing it hid a
    # crash that produced a silently missing decoded.txt, and a bundle that is
    # quietly missing its most useful file is worse than one that says why.
    docker exec "${API_CT}" python -m app.scripts.diag decode \
      --device-ip "${DEVICE_IP}" --protocol "${PROTOCOL}" \
      --pcap /tmp/taranac-diag-capture.pcap --ports "${PORT_LIST}" \
      > "${WORK}/decoded.txt" 2>"${WORK}/decode.stderr" || true
    docker exec "${API_CT}" rm -f /tmp/taranac-diag-capture.pcap >/dev/null 2>&1 || true
    if [ ! -s "${WORK}/decoded.txt" ]; then
      rm -f "${WORK}/decoded.txt"
      echo "! Decoding failed — see decode.stderr in the archive."
    else
      rm -f "${WORK}/decode.stderr"
    fi
    [ -s "${WORK}/decode.stderr" ] || rm -f "${WORK}/decode.stderr"
  fi
fi

# Facts about the host CPU and the kernel's crash lines, for environment.txt.
CPU_FLAGS=" $(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | tr -s ' \t' '  ' || true) "
cpu_model() {
  local model
  model="$(grep -m1 '^model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^[[:space:]]*//' || true)"
  echo "${model:-unknown}"
}
cpu_flag() {  # <flag> → yes|no, by whole word: avx is not avx2 nor avx512f
  case "${CPU_FLAGS}" in *" $1 "*) echo yes ;; *) echo no ;; esac
}
cpu_flags_summary() {
  if [ -z "${CPU_FLAGS// /}" ]; then
    echo "unknown (no flags line in /proc/cpuinfo)"
  else
    echo "avx=$(cpu_flag avx) avx2=$(cpu_flag avx2) hypervisor=$(cpu_flag hypervisor)"
  fi
}
host_virt() {
  local virt
  virt="$(systemd-detect-virt 2>/dev/null || true)"
  if [ -z "${virt}" ]; then
    virt="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true) $(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
    virt="$(printf '%s' "${virt}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  fi
  echo "${virt:-unknown}"
}
KERNEL_CRASH_RE='traps:|segfault|general protection|invalid opcode|Out of memory|oom-kill|Killed process'
kernel_lines() {
  local lines
  # shellcheck disable=SC2086
  if command -v journalctl >/dev/null 2>&1 \
     && lines="$(${SUDO} journalctl -k --utc --no-pager -q -o short-iso \
          --since "@$((START_EPOCH - 5))" --until "@$((END_EPOCH + 5))" 2>/dev/null)"; then
    printf '%s\n' "${lines}" | grep -E "${KERNEL_CRASH_RE}" || echo "(none)"
  else
    echo "(no journal — the last 50 matching lines of dmesg, not limited to the window)"
    # shellcheck disable=SC2086
    ${SUDO} dmesg 2>/dev/null | grep -E "${KERNEL_CRASH_RE}" | tail -50 || echo "(none)"
  fi
}

# Environment facts — the questions support asks first.
{
  echo "collected_at   : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "window         : ${STARTED_AT} .. ${ENDED_AT}"
  echo "protocol       : ${PROTOCOL}"
  echo "device_ip      : ${DEVICE_IP}"
  echo "daemon         : ${DAEMON_CT}"
  echo "listening_ports: ${DAEMON_PORT_LIST:-${PORT_LIST}}"
  echo "coa_ports      : $(IFS=,; echo "${COA_PORTS[*]:-}")"
  echo "capture_ports  : ${PORT_LIST}"
  echo "capture_filter : ${FILTER}"
  echo "host_kernel    : $(uname -sr)"
  echo "reply_route    : $(ip route get "${DEVICE_IP}" 2>/dev/null | head -1 | sed 's/[[:space:]]*$//' || echo unknown)"
  [ -f "${HERE}/VERSION" ] && echo "taranac_version: $(cat "${HERE}/VERSION")"
  # The daemon's own version is the first thing support asks and the last thing
  # anyone can reconstruct from a bundle afterwards.
  case "${PROTOCOL}" in
    tacacs) echo "daemon_version : $(docker exec "${DAEMON_CT}" sh -c 'tac_plus-ng -v 2>&1 | head -1' 2>/dev/null || echo unknown)" ;;
    *)      echo "daemon_version : $(docker exec "${DAEMON_CT}" sh -c 'radiusd -v 2>&1 | head -1' 2>/dev/null || echo unknown)" ;;
  esac
  # Timestamps in this bundle come from three clocks in two zones: the capture
  # window is UTC, tac_plus' syslog is UTC, and the FreeRADIUS log is container
  # local time. Seen in a real bundle as a three-hour "gap" that was purely a
  # timezone difference, so both clocks are recorded explicitly.
  echo "host_time      : $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
  echo "daemon_time    : $(docker exec "${DAEMON_CT}" date '+%Y-%m-%d %H:%M:%S %Z %z' 2>/dev/null || echo unknown)"
  echo "NOTE           : the capture window above is UTC; daemon logs may be in the daemon's local zone."
  echo
  echo "--- log slice offsets (bytes at capture start) ---"
  printf '%s' "${LOG_OFFSETS:-（none）}"
  echo
  echo "--- containers ---"
  docker ps --filter "name=taranac-" --format '{{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null || true
  # The CPU a crash ran on, as facts: an illegal instruction (SIGILL) is most
  # often code built for a CPU feature this one, or the one a hypervisor shows
  # it, does not have. No conclusion is drawn here.
  echo
  echo "--- cpu ---"
  echo "cpu_model      : $(cpu_model)"
  echo "cpu_count      : $(nproc 2>/dev/null || echo unknown)"
  echo "cpu_flags      : $(cpu_flags_summary)"
  echo "virt           : $(host_virt)"
  # The kernel's own record of a crash (a trap, a segfault, the OOM killer), in the
  # window ± 5 s by the journal's UTC clock. Evidence beside [crash], not a count.
  echo
  echo "--- kernel lines (window ± 5 s) ---"
  kernel_lines
} > "${WORK}/environment.txt"

# ── Step 6: report ──────────────────────────────────────────────────────────
# (PKT_COUNT and CAPTURE_TRUNCATED were computed in step 5, before the decode.)

# How much did Taranac itself record during the window? Used for the correlation
# below; counted here so summary.txt and the console agree.
DB_ROWS=0
if [ -f "${WORK}/db-logs.json" ]; then
  DB_ROWS="$(python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as fh:
        d = json.load(fh)
except Exception:
    print(0); raise SystemExit
print(sum(s.get("count", 0) for s in d.get("sections", {}).values()))
' "${WORK}/db-logs.json" 2>/dev/null || echo 0)"
fi
# Whether the database query itself succeeded. A zero row count only means
# "nothing was written" when the query ran; a failed db-logs leaves an "error"
# key instead, and then zero says nothing at all.
#
# The records are read from THIS node's database (app/scripts/_db_source.py). A replica
# whose newest change is past 90 s old holds none written since — every HA node writes
# its heartbeat every 30 s — so its zero is no answer either; the preflight's [note]
# says so on screen.
db_logs_answer() {  # <db-logs.json> → 0 when the query ran AND the copy it read is current
  [ -f "$1" ] && python3 -c '
import json, sys
with open(sys.argv[1]) as fh:
    d = json.load(fh)
ok = isinstance(d, dict) and "error" not in d and not (d.get("db_source") or {}).get("stale")
raise SystemExit(0 if ok else 1)
' "$1" 2>/dev/null
}
DB_QUERY_OK=""
db_logs_answer "${WORK}/db-logs.json" && DB_QUERY_OK=1
# [no reply]: TACACS+ requests the decode saw go unanswered (pcap_decode.py's rule).
# TACACS+ only: a RADIUS request goes unanswered for ordinary reasons too (a
# Status-Server the daemon does not serve, a BlastRADIUS discard, a wrong secret).
NO_REPLY_FINDING=""
NO_REPLY_COUNT=""
if [ "${PROTOCOL}" = "tacacs" ] && [ -f "${WORK}/decoded.txt" ] \
   && grep -qE '^\*\*\* [0-9]+ request\(s\) got no reply from Taranac' "${WORK}/decoded.txt"; then
  NO_REPLY_FINDING=1
  NO_REPLY_COUNT="$(sed -n 's/^\*\*\* \([0-9]*\) request(s) got no reply from Taranac.*/\1/p' "${WORK}/decoded.txt" | head -1)"
fi
# -maxdepth 1 on purpose: logs/context/ holds tails from OTHER services, which
# are always non-empty. Counting them would make "traffic arrived but Taranac
# recorded nothing" impossible to reach — the one finding that matters most.
LOG_BYTES="$(find "${WORK}/logs" -maxdepth 1 -type f -exec cat {} + 2>/dev/null | wc -c | tr -d '[:space:]')"
# Does the slice name THIS device? LOG_BYTES covers every device, so on a busy
# server it is non-zero whatever happened to ours. Same files as LOG_BYTES, the
# address as a literal with non-address boundaries, so 10.0.0.1 does not match
# 10.0.0.12 or 110.0.0.1.
LOG_NAMES_DEVICE=""
DEVICE_IP_RE="$(printf '%s' "${DEVICE_IP}" | sed 's/[.[\*^$()+?{}|]/\\&/g')"
# grep runs on the files directly: piped, `grep -q` quits on the first match,
# cat dies of SIGPIPE and pipefail turns a hit into a miss.
if find "${WORK}/logs" -maxdepth 1 -type f \
     -exec grep -qE "(^|[^0-9A-Fa-f:.])${DEVICE_IP_RE}([^0-9A-Fa-f:]|\$)" {} + 2>/dev/null; then
  LOG_NAMES_DEVICE=1
fi

SUMMARY="${WORK}/summary.txt"
{
  echo "Taranac diagnostic bundle"
  echo "========================="
  echo
  echo "protocol : ${PROTOCOL}"
  echo "device   : ${DEVICE_IP}"
  echo "window   : ${STARTED_AT} .. ${ENDED_AT}"
  echo "packets  : ${PKT_COUNT}"
  echo
  echo "How this address is configured"
  echo "------------------------------"
  if [ -n "${PREFLIGHT_JSON}" ]; then
    python3 "${RENDER_PY}" "${PREFLIGHT_FILE}" --matches 2>/dev/null || echo "  (unavailable)"
  else
    echo "  (preflight did not run — the api container was not reachable)"
  fi
  echo
  echo "Findings"
  echo "--------"
  if [ -n "${PREFLIGHT_JSON}" ]; then
    python3 "${RENDER_PY}" "${PREFLIGHT_FILE}" --findings-only 2>/dev/null || true
  fi
  if [ "${PKT_COUNT}" -eq 0 ]; then
    echo "  [EMPTY]   NOT WORTH SENDING — no traffic from ${DEVICE_IP} was captured at all."
    echo
    echo "            This bundle cannot show what went wrong, because nothing arrived"
    echo "            on ports ${PORT_LIST} during the window. Sending it to support only"
    echo "            costs a round-trip: the answer will be 'please collect it again'."
    echo
    echo "            Before re-running, check that:"
    echo "              - the problem was actually reproduced while the collector was running"
    echo "              - ${DEVICE_IP} is the address the device sends FROM (its source IP,"
    echo "                which is often a loopback or management interface, not the one you"
    echo "                log in to)"
    echo "              - the device points at THIS server, on the port(s) above"
    echo "              - nothing between them drops it — a firewall or an ACL on the path"
  else
    echo "  [traffic] ${PKT_COUNT} packets captured."
  fi
  if [ -n "${REPLY_ROUTE_FINDING}" ]; then
    printf '%s\n' "${REPLY_ROUTE_FINDING}" | render_finding '  [route]   ' '            ' 78
  fi
  [ -z "${CRASH_FINDING}" ] || printf '%s\n' "${CRASH_FINDING}"
  [ -z "${CRASH_NOTE}" ] || printf '%s\n' "${CRASH_NOTE}"
  [ -z "${OVERLOAD_FINDING}" ] || printf '%s\n' "${OVERLOAD_FINDING}"
  if [ -n "${NO_REPLY_FINDING}" ]; then
    echo "  [no reply] ${NO_REPLY_COUNT:-?} request(s) from ${DEVICE_IP} got no reply from Taranac — see decoded.txt."
    echo "            Each is marked '** no reply' there: Taranac closed the connection without"
    echo "            answering, or 60 s passed with the device still waiting."
  fi
  # The one correlation worth making automatically: traffic arrived, but did
  # Taranac react to it? Packets with no record anywhere means the request was
  # dropped before processing — an unknown client, the wrong shared secret or
  # the wrong protocol on that port. That is a different problem from "policy
  # said no", and the two look identical to whoever reports "it doesn't work".
  DAEMON_ANSWERED=""
  if [ -f "${WORK}/decoded.txt" ] && grep -qE "(REPLY|RESPONSE)" "${WORK}/decoded.txt"; then
    DAEMON_ANSWERED=1
  fi
  # An unanswered request from THIS device already says how Taranac reacted, and
  # every line of this chain would contradict it — the [?]/[!] lines send the
  # operator to the key or the reply route — so none of them is printed then.
  # A worker crash is the server's (any worker, any device): it silences only
  # [ok], which would count the crash's log lines as a reaction; the [?]/[!]
  # lines about this device still hold.
  if [ -n "${NO_REPLY_FINDING}" ]; then
    :
  elif [ "${PKT_COUNT}" -gt 0 ] && [ "${DB_ROWS}" = "0" ] && [ "${LOG_BYTES}" = "0" ] && [ -n "${DAEMON_ANSWERED}" ]; then
    # The daemon clearly processed the request — the decode contains its
    # replies. So "dropped before processing" would be wrong; what is missing
    # is an OUTCOME, which is what an exchange that never finished looks like.
    echo "  [!]       ${PKT_COUNT} packets arrived and the daemon DID answer (see decoded.txt),"
    echo "            but nothing was recorded: no log line and no database row. The exchange"
    echo "            started and never completed — the device stopped mid-conversation, or"
    echo "            gave up before sending credentials."
  elif [ "${PKT_COUNT}" -gt 0 ] && [ "${DB_ROWS}" = "0" ] && [ "${LOG_BYTES}" = "0" ]; then
    echo "  [!]       ${PKT_COUNT} packets arrived from ${DEVICE_IP}, but Taranac recorded"
    echo "            NOTHING — no daemon log output, no database rows, and no reply sent."
    echo "            The requests are being discarded before any policy runs. Usual causes:"
    echo "            the device is not a configured client, the shared secret does not match,"
    echo "            or it is sending a different protocol to this port."
  elif [ "${PKT_COUNT}" -gt 0 ] && [ "${DB_ROWS}" = "0" ] && [ -n "${DB_QUERY_OK}" ] \
       && [ "${PROTOCOL}" = "radius" ] && [ -n "${LOG_NAMES_DEVICE}" ]; then
    # The handler processed a request from this address (its log names it) yet
    # no database record exists. It records every outcome, so either a Log
    # Exclusion swallowed it or the write failed and went to the outage spool.
    echo "  [!]       The daemon logged requests from ${DEVICE_IP} but wrote no database record."
    echo "            Check Log Exclusions matching this user/device, and the daemon log for database"
    echo "            write errors (outage spool)."
  elif [ "${PKT_COUNT}" -gt 0 ] && [ "${DB_ROWS}" = "0" ] && [ -n "${DB_QUERY_OK}" ] \
       && [ "${PROTOCOL}" = "radius" ]; then
    # LOG_BYTES counts the whole slice — every device on a busy server — so a
    # non-empty log says nothing about THIS device. Without its address in the
    # handler log, the requests most likely never reached policy at all.
    echo "  [?]       Traffic arrived and the daemon log is not empty, but nothing in it names"
    echo "            ${DEVICE_IP} and no database record was written. Usual causes: the device"
    echo "            is not a configured client, the shared secret does not match, or a Log"
    echo "            Exclusion."
  elif [ "${PKT_COUNT}" -gt 0 ] && [ "${DB_ROWS}" = "0" ] && [ -n "${DB_QUERY_OK}" ] \
       && [ "${PROTOCOL}" = "tacacs" ] && [ -n "${LOG_NAMES_DEVICE}" ]; then
    # tac_plus-ng names the peer address even when it refuses the connection
    # (unknown host, wrong key), so the log cannot tell "processed" from
    # "dropped" here. State only what is known.
    echo "  [?]       The daemon log names ${DEVICE_IP}, but no database record was written for it."
    echo "            Look for this address in the daemon log: usual causes are the device is not"
    echo "            a configured client, the key does not match, or a Log Exclusion."
  elif [ "${PKT_COUNT}" -gt 0 ] && [ "${DB_ROWS}" = "0" ] && [ -n "${DB_QUERY_OK}" ] \
       && [ "${PROTOCOL}" = "tacacs" ]; then
    # A refusal (CONN-REJECT, a key mismatch) and every request the daemon decodes
    # leave the device's address in its log or in a database row; only a connection
    # that carried nothing leaves neither (the connection log keeps refusals only).
    # So neither most often means no exchange at all: the TCP handshake did not
    # complete. LOG_BYTES counts every device's log lines, so a non-empty slice says
    # nothing about this device: it once read as "the daemon logged" while the
    # answers to the device were going into docker0.
    echo "  [!]       Traffic arrived, but the daemon log does not name ${DEVICE_IP} and no database"
    echo "            record was written. Most often no TACACS+ exchange took place: the TCP"
    echo "            handshake did not complete, because the daemon's answer (SYN-ACK) did not get"
    echo "            back to the device — a reply route on this host (see [route] if shown), a"
    echo "            firewall on the way back, or asymmetric routing. In capture.pcap that is SYN"
    echo "            after SYN from the device and no exchange after it."
  elif [ "${PKT_COUNT}" -gt 0 ] && [ -z "${CRASH_FINDING}" ]; then
    echo "  [ok]      Taranac reacted: ${DB_ROWS} database record(s), ${LOG_BYTES} bytes of daemon log."
  fi
  # A key mismatch is invisible from the outside: the daemon simply stops
  # answering. The decode is the only place it can be stated outright. The
  # phrases below are the decoder's own findings, word for word.
  DECODE_FINDING=""
  if [ -f "${WORK}/decoded.txt" ] && grep -q "did not verify against any key Taranac holds" "${WORK}/decoded.txt"; then
    DECODE_FINDING=1
    echo "  [KEY]     The captured bodies do NOT decode with the key Taranac holds for"
    echo "            ${DEVICE_IP}. The device is configured with a different shared secret."
    echo "            Re-enter the key on both sides — see decoded.txt."
  fi
  # The daemon logs these as "key mismatch" too, and re-entering a key that is
  # right changes nothing — so this one says outright that the key is fine.
  if [ -f "${WORK}/decoded.txt" ] && grep -q "the device sends malformed packets" "${WORK}/decoded.txt"; then
    DECODE_FINDING=1
    echo "  [PACKET]  The key is right, but ${DEVICE_IP} sends packets whose field lengths do not"
    echo "            add up to their own header. The daemon refuses them and logs \"key mismatch\"."
    echo "            A device-side defect: its firmware version and decoded.txt are what support needs."
  fi
  if [ -z "${DECODE_FINDING}" ] && [ -f "${WORK}/decoded.txt" ]; then
    echo "  [decode]  Traffic decoded into readable text — see decoded.txt."
  fi
  if [ -n "${ROTATED_NOTE}" ]; then
    echo "  [logs]    The daemon rotated or trimmed a log mid-capture (${ROTATED_NOTE%% })."
    echo "            The window boundary was lost there, so the bundle carries a bounded"
    echo "            tail of that file instead of an exact slice."
  fi
  if [ -n "${CAPTURE_TRUNCATED}" ]; then
    echo "  [traffic] The capture hit the ${MAX_FILE_MB}MB cap and wrapped — the EARLIEST"
    echo "            packets were overwritten. Re-run with a shorter window or a"
    echo "            larger --max-size if the start of the exchange matters."
  fi
  for p in ${IPV6_PROBLEMS[@]+"${IPV6_PROBLEMS[@]}"}; do
    [ -n "${p}" ] && echo "  [IPv6]    ${p}"
  done
  for p in ${IPV6_NOTES[@]+"${IPV6_NOTES[@]}"}; do
    [ -n "${p}" ] && echo "  [IPv6]    ${p}"
  done
  # EAP-TLS revocation, in words (crl/report.txt has the numbers behind each line).
  if [ -n "${CRL_FINDINGS}" ]; then
    printf '%s\n' "${CRL_FINDINGS}"
  elif [ -f "${WORK}/crl/report.txt" ]; then
    echo "  [CRL]     Nothing wrong noticed with CRL checking on this node — see crl/report.txt."
  fi
  echo
  echo "Contents"
  echo "--------"
  # Listed from what is actually on disk. A fixed list would promise a daemon
  # log that is not there and send the reader looking for a file that was never
  # written — the bundle has to describe itself honestly.
  ( cd "${WORK}" && find . -type f ! -name summary.txt | sed 's|^\./||' | sort ) | while read -r item; do
    case "${item}" in
      capture.pcap)  echo "  ${item}  — raw traffic (${PKT_COUNT} packets; open in Wireshark)" ;;
      preflight.json) echo "  ${item}  — how the device is configured in Taranac" ;;
      db-logs.json)  echo "  ${item}  — what Taranac recorded during the window (${DB_ROWS} rows)" ;;
      decoded.txt)   echo "  ${item}  — the exchange decoded into readable text (no secret included)" ;;
      logs/context/*) echo "  ${item}  — recent tail from a neighbouring service (context, not the window)" ;;
      logs/stdout/*) echo "  ${item}  — the daemon's stdout during the window (FreeRADIUS: TLS failure reasons)" ;;
      config/eap.masked.txt) echo "  ${item}  — rendered EAP module: check_crl, ca_path, reload interval, cache" ;;
      crl/report.txt) echo "  ${item}  — EAP-TLS revocation on this node: disk vs database vs window, in words" ;;
      crl/inventory.tsv) echo "  ${item}  — the CRL directory as radiusd sees it: files, CRLs, hash links" ;;
      crl/crl-facts.json) echo "  ${item}  — what the database holds for every CRL source, alerts, the per-CA CRL/OCSP policy, OCSP probes" ;;
      crl/files/*)   echo "  ${item}  — copy of a CRL / CA certificate from that directory (public data)" ;;
      supervisor/incidents.json)
        if [ "${PROTOCOL}" = "tacacs" ]; then
          echo "  ${item}  — worker crashes and crash_watch/syslogd restarts crash_watch recorded, with a 24 h count"
        else
          echo "  ${item}  — every restart the radiusd supervisor caused, with a 24 h count"
        fi ;;
      supervisor/overload.json)
        echo "  ${item}  — requests the node left unanswered under overload, by kind and type: last hour by minute, last day by hour" ;;
      supervisor/*)
        if [ "${PROTOCOL}" = "tacacs" ]; then
          echo "  ${item}  — crash_watch's trace of a crash series or a restart: the lines, the CPU, the daemon version"
        else
          echo "  ${item}  — the supervisor's trace of one restart: sockets, generations, last output"
        fi ;;
      logs/*)        echo "  ${item}  — daemon log output during the window" ;;
      config/*)      echo "  ${item}  — generated daemon config, secrets masked" ;;
      environment.txt) echo "  ${item}  — versions, containers, capture settings, CPU, kernel crash lines" ;;
      ipv6.txt)      echo "  ${item}  — IPv6: Docker, kernel, accept_ra, the daemon's IPv6 listeners and DNAT, gateway entries" ;;
      tcpdump.stderr) echo "  ${item}  — capture tool output (empty unless something went wrong)" ;;
      *)             echo "  ${item}" ;;
    esac
  done
  if [ "${LOG_BYTES}" = "0" ]; then
    echo "  (no daemon log output at all during the window — see the finding above)"
  fi
  echo
  echo "Note on secrets: no shared secret is included. Secrets appear only as a"
  echo "12-hex fingerprint. To decode TACACS+ payloads in Wireshark yourself, enter"
  echo "the device's key locally — it is not, and must not be, in this archive."
} > "${SUMMARY}"

ARCHIVE="${OUT_DIR}/${BUNDLE}.tar.gz"
tar -czf "${ARCHIVE}" -C "${OUT_DIR}" "${BUNDLE}"

echo
cat "${SUMMARY}"
rm -rf "${WORK}"
echo
echo "Archive: ${ARCHIVE}  ($(du -h "${ARCHIVE}" | cut -f1))"
if [ "${PKT_COUNT}" -eq 0 ]; then
  # Do not end an empty collection with "send this to support" — that is how a
  # useless archive gets mailed and a day gets lost waiting for the reply.
  echo
  echo "⚠  DO NOT SEND THIS ONE — it captured no traffic (see the finding above)."
  echo "   Reproduce the problem while the collector is running, then collect again."
else
  echo "Send this file to support."
fi
