#!/usr/bin/env python3
"""Measure perception latency against the machine as it actually is.

There is no way to unit-test how long macOS takes to answer an accessibility query: it depends
on the application, on what that application is doing, and on how its UI framework implements
the AX protocol. So this measures the real thing — every application currently running — and
holds the result to a budget.

The budgets are latency contracts, not aspirations. A regression here means "find something on
the current screen" got slower, which is the difference between a robot that feels present and
one that feels absent.
"""

import json
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BINARY = ROOT / ".build" / "release" / "airobot"

# Wall-clock ceilings, in seconds, including process start.
BUDGET_SWEEP = 1.00        # every application and its windows — the heartbeat
# One accessibility messaging timeout is the floor for a targeted read of an application that
# is not answering: there is no way to learn that it will not answer without waiting for it.
BUDGET_WINDOWS = 1.70      # one application's window list
# The arithmetic, rather than a number somebody liked the look of: one accessibility messaging
# timeout to learn an unresponsive application will not answer for its windows (1.5s), plus the
# per-observation walk budget (1.5s), plus process start. An application that exceeds this is not
# slow — something is wrong with the budget.
BUDGET_TREE = 3.30         # one application's element trees
BUDGET_FIND = 2.60         # locate an element by description

REPEATS = 3


def run(args, timeout=90):
    started = time.monotonic()
    completed = subprocess.run(
        [str(BINARY), *args, "--embedded"],
        capture_output=True, text=True, timeout=timeout,
    )
    return time.monotonic() - started, completed


def median_time(args, repeats=REPEATS):
    samples = []
    output = None
    for _ in range(repeats):
        elapsed, completed = run(args)
        samples.append(elapsed)
        output = completed
    return statistics.median(samples), output


def running_applications():
    _, completed = run(["apps"])
    names = []
    for line in completed.stdout.splitlines()[1:]:
        # "● Name                      bundle    pid   windows"
        stripped = re.sub(r"\x1b\[[0-9;]*m", "", line)[2:]
        name = stripped[:26].strip()
        if name:
            names.append(name)
    return names


def main():
    if not BINARY.exists():
        print(f"missing {BINARY} — run: swift build -c release", file=sys.stderr)
        return 2

    failures = []
    rows = []

    print("=" * 78)
    print("AIRobot perception benchmark")
    print("=" * 78)

    sweep, _ = median_time(["apps"])
    rows.append(("full sweep (apps + windows)", sweep, BUDGET_SWEEP))

    applications = running_applications()
    print(f"\n{len(applications)} applications running\n")
    print(f"{'application':<26}{'windows':>10}{'tree':>10}{'elements':>10}")
    print("-" * 78)

    for name in applications:
        windows_time, _ = median_time(["windows", name], repeats=2)
        tree_time, tree_output = median_time(["tree", name], repeats=2)
        elements = len(tree_output.stdout.splitlines()) if tree_output else 0
        print(f"{name:<26}{windows_time:>9.2f}s{tree_time:>9.2f}s{elements:>10}")
        rows.append((f"windows {name}", windows_time, BUDGET_WINDOWS))
        rows.append((f"tree {name}", tree_time, BUDGET_TREE))

    find_time, find_output = median_time(["find", "button"], repeats=2)
    rows.append(("find (frontmost window)", find_time, BUDGET_FIND))

    print("\n" + "=" * 78)
    print(f"{'measurement':<44}{'median':>10}{'budget':>10}{'':>4}")
    print("-" * 78)
    for label, value, budget in rows:
        ok = value <= budget
        if not ok:
            failures.append((label, value, budget))
        print(f"{label:<44}{value:>9.2f}s{budget:>9.2f}s{'  OK' if ok else '  OVER'}")

    print("=" * 78)
    if failures:
        print(f"\n{len(failures)} measurement(s) over budget:")
        for label, value, budget in failures:
            print(f"  {label}: {value:.2f}s > {budget:.2f}s")
        return 1

    print("\nALL MEASUREMENTS WITHIN BUDGET")
    return 0


if __name__ == "__main__":
    sys.exit(main())
