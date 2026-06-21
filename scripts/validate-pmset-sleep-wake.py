#!/usr/bin/env python3
"""Validate that a pmset log contains real sleep and wake events."""

from __future__ import annotations

import argparse
from datetime import datetime
import re
import sys
from pathlib import Path


LINE_RE = re.compile(
    r"^(?P<date>\d{4}-\d{2}-\d{2})\s+"
    r"(?P<time>\d{2}:\d{2}:\d{2})\s+"
    r"(?P<zone>[+-]\d{4})\s+"
    r"(?P<kind>\S+)\s+"
)


def parse_epoch(match: re.Match[str]) -> float:
    value = f"{match.group('date')} {match.group('time')} {match.group('zone')}"
    return datetime.strptime(value, "%Y-%m-%d %H:%M:%S %z").timestamp()


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Require a pmset log to include real Sleep and Wake/DarkWake events."
    )
    parser.add_argument("--since-epoch", type=int, required=True)
    parser.add_argument("log_path")
    args = parser.parse_args()

    log_path = Path(args.log_path)
    if not log_path.is_file():
        print(f"pmset log not found: {log_path}", file=sys.stderr)
        return 2

    sleep_events: list[str] = []
    wake_events: list[str] = []
    parsed_events = 0

    for line in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        match = LINE_RE.match(line)
        if not match:
            continue
        kind = match.group("kind")
        if kind not in {"Sleep", "Wake", "DarkWake"}:
            continue
        parsed_events += 1
        try:
            event_epoch = parse_epoch(match)
        except ValueError:
            continue
        if event_epoch < args.since_epoch:
            continue
        if kind == "Sleep":
            sleep_events.append(line)
        else:
            wake_events.append(line)

    print(f"parsed_pmset_sleep_wake_events={parsed_events}")
    print(f"sleep_events_since_start={len(sleep_events)}")
    print(f"wake_events_since_start={len(wake_events)}")

    if sleep_events and wake_events:
        print(f"first_sleep={sleep_events[0]}")
        print(f"first_wake={wake_events[0]}")
        return 0

    print(
        "missing real Sleep plus Wake/DarkWake event after soak start",
        file=sys.stderr,
    )
    if sleep_events:
        print(f"first_sleep={sleep_events[0]}", file=sys.stderr)
    if wake_events:
        print(f"first_wake={wake_events[0]}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
