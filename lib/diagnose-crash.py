#!/usr/bin/env python3
"""The ``[crash]`` finding of ``diagnose``: did the daemon crash during the window.

``diagnose.sh`` runs this on the host with what it collected; the finding lines
come out on stdout (nothing when there is nothing to say).

  tacacs --counts JSON
      Words for what ``crash_watch count`` (inside the tacacs container, over
      the window's ``logs/syslog.log``) returned:
      ``{"worker_crash": N, "signals": {"SIGILL": N}}``. The rule which lines
      are a crash lives there only (``tacacs/scripts/crash_watch/crash_lines.py``).
      Exit 3 when the answer is not that JSON — an image without crash_watch,
      a container that stopped — so the caller can say the count is missing.

  supervisor --index incidents.json --start EPOCH --end EPOCH
      radius/nac: the restarts the radiusd supervisor recorded in the window
      (its incident index, collected into ``supervisor/``). Restarts that mean
      radiusd died — crash, crash_loop, rollback, supervisor_crash — not a
      misroute cure, which restarts a healthy radiusd on purpose. The signal
      comes from the trace (``dead.signal``), else from the summary.

  overload --file overload.json --start EPOCH --end EPOCH [--config daemon-config.masked.txt]
           [--daemon radius|nac|tacacs]
      The ``[overload]`` line — the requests the node left unanswered because
      it had more than it could serve (``supervisor/overload.json``): the
      minutes that touch the window by kind and type, and the hours of the 24 h
      before the window's end. Nothing when neither saw a drop.
      radius/nac (the default): as the radiusd supervisor counted them, plus how
      full the request table got against ``max_requests`` (from the collected
      config). tacacs: as crash_watch counted them from tac_plus-ng's lines
      (expired in the MAVIS backlog, abandoned while queued, connection limit).
  syslog-since --since EPOCH  (stdin → stdout)
      The lines of a busybox syslog whose stamp (``Jun 14 08:31:07``, UTC, no
      year) is at or after EPOCH. For the bounded tail diagnose takes when the
      window's start in syslog.log was lost: without it a crash from before the
      window would be counted in it.

Standard library only, conservative syntax: it runs on the host's python3.
"""

from __future__ import annotations

import argparse
import calendar
import json
import os
import re
import sys
import textwrap
import time
from typing import Any, Dict, List, Optional, Tuple

FIRST = "  [crash]   "
REST = "            "
WIDTH = 88

# The supervisor reasons that mean radiusd (or the supervisor) died.
CRASH_REASONS = ("crash", "crash_loop", "rollback", "supervisor_crash")
# An index entry is written just before the restart it records; a crash at the
# very end of the window can land a moment after it.
END_GRACE_S = 2.0

_SIGNAL_IN_SUMMARY = re.compile(r"\((SIG[A-Z0-9]+)\)")
_SYSLOG_STAMP = re.compile(r"^([A-Z][a-z]{2}) +(\d{1,2}) (\d{2}):(\d{2}):(\d{2}) ")
_MONTHS = {name: i for i, name in enumerate(calendar.month_abbr) if name}


def finding(*paragraph: str, first: str = FIRST) -> str:
    """One finding, folded to the summary's width under its prefixes."""
    return "\n".join(
        textwrap.wrap(" ".join(paragraph), width=WIDTH, initial_indent=first, subsequent_indent=REST)
    )


def tally(counts: Dict[str, int]) -> str:
    """``SIGILL ×3, SIGSEGV ×1`` — most frequent first, then by name."""
    return ", ".join("{} ×{}".format(k, v) for k, v in sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])))


# ── tacacs ───────────────────────────────────────────────────────────────────


def tacacs(raw: str) -> Tuple[int, str]:
    try:
        data = json.loads(raw.strip().splitlines()[-1]) if raw.strip() else None
        total = int(data["worker_crash"])
        signals = {str(k): int(v) for k, v in dict(data["signals"]).items()}
    except (ValueError, TypeError, KeyError, IndexError):
        return 3, ""
    if total <= 0:
        return 0, ""
    return 0, finding(
        "tac_plus-ng: {} worker crash(es) during the window — {}.".format(total, tally(signals) or "signal unknown"),
        "The requests each worker was serving, if any, got no answer.",
        "Lines: logs/syslog.log; CPU and kernel lines: environment.txt.",
    )


# ── radius / nac ─────────────────────────────────────────────────────────────


def _trace_signal(directory: str, entry: Dict[str, Any]) -> Optional[str]:
    name = entry.get("trace")
    if isinstance(name, str) and name and "/" not in name:
        try:
            with open(os.path.join(directory, name), encoding="utf-8") as fh:
                dead = json.load(fh).get("dead")
            if isinstance(dead, dict) and dead.get("signal"):
                return str(dead["signal"])
        except (OSError, ValueError, AttributeError):
            pass
    match = _SIGNAL_IN_SUMMARY.search(str(entry.get("summary") or ""))
    return match.group(1) if match else None


def supervisor(index: str, start: float, end: float) -> str:
    try:
        with open(index, encoding="utf-8") as fh:
            entries = json.load(fh).get("incidents")
    except (OSError, ValueError, AttributeError):
        return ""
    if not isinstance(entries, list):
        return ""
    directory = os.path.dirname(index)
    kinds: Dict[str, int] = {}
    total = 0
    for entry in entries:
        if not isinstance(entry, dict) or entry.get("reason") not in CRASH_REASONS:
            continue
        try:
            ts = float(entry["ts"])
        except (KeyError, TypeError, ValueError):
            continue
        if not start <= ts <= end + END_GRACE_S:
            continue
        sig = _trace_signal(directory, entry)
        label = "{} ({})".format(entry["reason"], sig) if sig else str(entry["reason"])
        kinds[label] = kinds.get(label, 0) + 1
        total += 1
    if not total:
        return ""
    return finding(
        "The radiusd supervisor recorded {} restart(s) during the window — {}.".format(total, tally(kinds)),
        "Traces: supervisor/.",
    )


# ── radius/nac: overload ─────────────────────────────────────────────────────

OVERLOAD_FIRST = "  [overload] "
OVERLOAD_TYPES = ("auth", "acct", "other")
# The supervisor's kinds (radiusd_supervisor/overload.py), in its order, with words and types.
OVERLOAD_KINDS = (
    ("expired", "expired in the queue", OVERLOAD_TYPES),
    ("max_requests", "refused, request table full", OVERLOAD_TYPES),
    ("queue_full", "refused, queue full", OVERLOAD_TYPES),
    ("eap_sessions", "EAP sessions refused (seconds)", OVERLOAD_TYPES),
    ("kernel_udp", "dropped by the kernel", OVERLOAD_TYPES),
)
# crash_watch's kinds in the tacacs image (crash_watch/overload_lines.py TYPES), in its order.
TACACS_OVERLOAD_KINDS = (
    ("expired", "expired in the MAVIS backlog, no reply", ("auth", "info")),
    ("abandoned", "abandoned by the device while queued", ("auth", "info")),
    ("connection_limit", "times every worker was full", ("times",)),
)
OverloadTable = Tuple[Tuple[str, str, Tuple[str, ...]], ...]


def _overload_sum(buckets: List[Any], table: OverloadTable = OVERLOAD_KINDS) -> Dict[str, Dict[str, int]]:
    out = {kind: dict.fromkeys(types, 0) for kind, _, types in table}
    for counts in buckets:
        if not isinstance(counts, dict):
            continue
        for kind, _, types in table:
            per = counts.get(kind)
            if not isinstance(per, dict):
                continue
            for rtype in types:
                n = per.get(rtype)
                if isinstance(n, int) and not isinstance(n, bool) and n > 0:
                    out[kind][rtype] += n
    return out


def _buckets(raw: Any) -> List[Tuple[float, Dict[str, Any]]]:
    """``(ts, entry)`` of every bucket with a numeric ``ts``."""
    out = []
    for entry in raw if isinstance(raw, list) else []:
        try:
            out.append((float(entry["ts"]), entry))
        except (KeyError, TypeError, ValueError):
            continue
    return out


def _overload_words(counts: Dict[str, Dict[str, int]], table: OverloadTable = OVERLOAD_KINDS) -> Tuple[int, str]:
    total = 0
    parts = []
    for kind, words, types in table:
        per = counts[kind]
        n = sum(per.values())
        if n:
            total += n
            split = ""
            if len(types) > 1:  # a kind with one type has nothing to split
                split = " ({})".format(", ".join("{} {}".format(t, per[t]) for t in types))
            parts.append("{} {}{}".format(words, n, split))
    return total, ", ".join(parts)


_MAX_REQUESTS = re.compile(r"^max_requests\s*=\s*(\d+)\s*$", re.MULTILINE)


def _max_requests(config: Optional[str]) -> Optional[int]:
    """``max_requests`` of radiusd.conf in the collected config (top level only: not ``max_requests_per_server``)."""
    if not config:
        return None
    try:
        with open(config, encoding="utf-8", errors="replace") as fh:
            match = _MAX_REQUESTS.search(fh.read())
    except OSError:
        return None
    return int(match.group(1)) if match else None


def overload(path: str, start: float, end: float, config: Optional[str] = None, daemon: str = "radius") -> str:
    tacacs = daemon == "tacacs"
    kinds = TACACS_OVERLOAD_KINDS if tacacs else OVERLOAD_KINDS
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return ""
    if not isinstance(data, dict):
        return ""
    in_window = []
    peak = None
    for entry in _buckets(data.get("minutes")):
        if entry[0] + 60 > start and entry[0] <= end:
            in_window.append(entry[1].get("counts"))
            table = entry[1].get("table_peak")
            if isinstance(table, int) and not isinstance(table, bool):
                peak = table if peak is None else max(peak, table)
    window_total, window_words = _overload_words(_overload_sum(in_window, kinds), kinds)
    # No stored total: the hours that started in the day before the window's end.
    day = [e[1].get("counts") for e in _buckets(data.get("hours")) if e[0] >= end - 86400]
    day_total, _ = _overload_words(_overload_sum(day, kinds), kinds)
    if not window_total and not day_total:
        return ""
    last = data.get("last_drop_at")
    tail = "In the last 24 h: {}{}. Counts: supervisor/overload.json.".format(
        day_total, ", the last at {}".format(last) if isinstance(last, str) else ""
    )
    if window_total and tacacs:
        # TACACS+ has no retransmit: a device waits out its timeout, then fails over.
        return finding(
            "tac_plus-ng shed load in the minutes of the window — {}.".format(window_words),
            "A request from the device may be among them: an expired one got no reply, and",
            "the device failed over after its own timeout.",
            tail,
            first=OVERLOAD_FIRST,
        )
    if window_total:
        table_words = ""
        if peak is not None:
            limit = _max_requests(config)
            table_words = " The request table held up to {} request(s){}.".format(
                peak, " (max_requests = {})".format(limit) if limit else ""
            )
        return finding(
            "radiusd left {} request(s) unanswered under overload in the minutes of the window — {}.{}".format(
                window_total, window_words, table_words
            ),
            tail,
            first=OVERLOAD_FIRST,
        )
    return finding("No request was dropped under overload in the window.", tail, first=OVERLOAD_FIRST)


# ── syslog window ────────────────────────────────────────────────────────────


def stamp_epoch(line: str, year: int) -> Optional[int]:
    m = _SYSLOG_STAMP.match(line)
    if not m or m.group(1) not in _MONTHS:
        return None
    try:
        return calendar.timegm(
            (year, _MONTHS[m.group(1)], int(m.group(2)), int(m.group(3)), int(m.group(4)), int(m.group(5)), 0, 0, 0)
        )
    except (ValueError, OverflowError):
        return None


def syslog_since(lines: List[str], since: float, now: float) -> List[str]:
    """Lines stamped at or after ``since``; an unstamped line follows the one before it.

    The stamp has no year: the current one, or the one before when that would put
    the line more than a day in the future (a window across New Year).
    """
    year = time.gmtime(now).tm_year
    keep = False
    out: List[str] = []
    for line in lines:
        when = stamp_epoch(line, year)
        if when is not None and when > now + 86400:
            when = stamp_epoch(line, year - 1)
        if when is not None:
            keep = when >= since
        if keep:
            out.append(line)
    return out


def write_out(text: str) -> None:
    """stdout as UTF-8 whatever the host's locale: ``×`` and ``—`` would raise on an ASCII one."""
    out = getattr(sys.stdout, "buffer", None)
    if out is None:  # a text-only stream (a test's capture): it takes str
        sys.stdout.write(text)
        return
    sys.stdout.flush()
    out.write(text.encode("utf-8", "surrogateescape"))
    out.flush()


def main(argv: Optional[List[str]] = None) -> int:
    p = argparse.ArgumentParser(description="The [crash] finding of diagnose.")
    sub = p.add_subparsers(dest="command")
    t = sub.add_parser("tacacs")
    t.add_argument("--counts", required=True, help="crash_watch count's JSON line")
    s = sub.add_parser("supervisor")
    s.add_argument("--index", required=True)
    s.add_argument("--start", required=True, type=float)
    s.add_argument("--end", required=True, type=float)
    o = sub.add_parser("overload")
    o.add_argument("--file", required=True)
    o.add_argument("--start", required=True, type=float)
    o.add_argument("--end", required=True, type=float)
    o.add_argument("--config", help="the collected daemon config, for max_requests")
    o.add_argument("--daemon", default="radius", choices=("radius", "nac", "tacacs"))
    w = sub.add_parser("syslog-since")
    w.add_argument("--since", required=True, type=float)
    args = p.parse_args(argv)

    if args.command == "tacacs":
        rc, text = tacacs(args.counts)
    elif args.command == "supervisor":
        rc, text = 0, supervisor(args.index, args.start, args.end)
    elif args.command == "overload":
        rc, text = 0, overload(args.file, args.start, args.end, args.config, args.daemon)
    elif args.command == "syslog-since":
        # Bytes in, the same bytes out: a line that is not UTF-8 passes through untouched.
        lines = sys.stdin.buffer.read().decode("utf-8", "surrogateescape").splitlines(True)
        write_out("".join(syslog_since(lines, args.since, time.time())))
        return 0
    else:
        p.print_usage(sys.stderr)
        return 2
    if text:
        write_out(text + "\n")
    return rc


if __name__ == "__main__":
    sys.exit(main())
