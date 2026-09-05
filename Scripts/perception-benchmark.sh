#!/bin/bash
# Measure perception latency against the live machine and hold it to a budget.
#
# Needs Accessibility permission for the terminal running it, and measures whatever
# applications happen to be open — so the absolute numbers move between runs. What it pins is
# the shape: no observation may take longer than its budget.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release >/dev/null
exec python3 Scripts/perception-benchmark.py "$@"
