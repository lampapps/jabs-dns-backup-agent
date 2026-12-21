#!/usr/bin/env python3
"""Prints when a five-field cron expression next runs (local time), for `dns_backup.sh --check`.

Usage: cron_next.py "0 1 * * 2"

Supports numbers, `*`, lists, ranges and `/step`; day-of-week 0-7 (0 and 7 are Sunday). Names (`mon`, `jan`) and
`@` macros are not supported and exit with status 1. As in cron, when both day-of-month and day-of-week are
restricted a day matches if either does.
"""
import sys
from datetime import datetime, timedelta
from typing import Optional, Set

RANGES = ((0, 59), (0, 23), (1, 31), (1, 12), (0, 7))


def parse_field(text: str, low: int, high: int) -> Set[int]:
    """The values a single cron field selects; ValueError when it is malformed or out of range."""
    values: Set[int] = set()
    for part in text.split(","):
        base, _, step_text = part.partition("/")
        step = int(step_text) if step_text else 1
        if step < 1:
            raise ValueError(f"bad step in {text!r}")
        if base == "*":
            start, stop = low, high
        elif "-" in base:
            first, _, last = base.partition("-")
            start, stop = int(first), int(last)
        else:
            start = int(base)
            stop = high if step_text else start
        if not (low <= start <= stop <= high):
            raise ValueError(f"{part!r} is outside {low}-{high}")
        values.update(range(start, stop + 1, step))
    return values


def next_run(expression: str, after: Optional[datetime] = None) -> datetime:
    """The first minute after `after` (default now) that matches EXPRESSION."""
    fields = expression.split()
    if len(fields) != 5:
        raise ValueError("a cron expression has five fields")
    minutes, hours, days, months, weekdays = (parse_field(f, lo, hi) for f, (lo, hi) in zip(fields, RANGES))
    weekdays = {day % 7 for day in weekdays}
    day_restricted = fields[2] != "*"
    weekday_restricted = fields[4] != "*"
    start = (after or datetime.now()).replace(second=0, microsecond=0) + timedelta(minutes=1)
    for offset in range(366 * 8):
        day = (start + timedelta(days=offset)).replace(hour=0, minute=0)
        if day.month not in months:
            continue
        by_date = day.day in days
        by_weekday = (day.weekday() + 1) % 7 in weekdays
        if day_restricted and weekday_restricted:
            matches = by_date or by_weekday
        else:
            matches = by_date and by_weekday
        if not matches:
            continue
        for hour in sorted(hours):
            for minute in sorted(minutes):
                candidate = day.replace(hour=hour, minute=minute)
                if candidate >= start:
                    return candidate
    raise ValueError("the expression never runs")


def main(argv: list) -> int:
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    try:
        print(next_run(argv[1]).strftime("%Y-%m-%d %H:%M"))
    except ValueError as exc:
        print(f"cron_next: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
