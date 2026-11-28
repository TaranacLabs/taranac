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


def finding(*paragraph: str) -> str:
    """One finding, folded to the summary's width under its prefixes."""
    return "\n".join(
        textwrap.wrap(" ".join(paragraph), width=WIDTH, initial_indent=FIRST, subsequent_indent=REST)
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
    w = sub.add_parser("syslog-since")
    w.add_argument("--since", required=True, type=float)
    args = p.parse_args(argv)

    if args.command == "tacacs":
        rc, text = tacacs(args.counts)
    elif args.command == "supervisor":
        rc, text = 0, supervisor(args.index, args.start, args.end)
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
