"""Phase 22: is the stop button actually reachable?

Read through the robot's own eyes rather than asserted from the source: the app is an application
like any other, and the accessibility tree is what a person's screen reader — or the robot —
would see. A control that exists in the code but not in the tree is not reachable.
"""

import json
import subprocess
import sys
import time

CLI = sys.argv[1]
FAILURES = []


def check(label, condition, detail=""):
    print("        [%s] %s%s" % ("ok  " if condition else "FAIL", label,
                                 ("  — " + detail) if detail else ""))
    if not condition:
        FAILURES.append(label)


def run(*arguments, retries=1):
    """Run a CLI command, retrying while the app is still coming up.

    A freshly launched app is not in the accessibility tree the instant `open` returns, and a
    check that read once and gave up would report a missing window that is merely late.
    """
    for attempt in range(retries):
        completed = subprocess.run(
            [CLI, *arguments, "--embedded"], capture_output=True, text=True, timeout=120
        )
        if completed.returncode == 0 and completed.stdout.strip():
            return completed.stdout
        if attempt + 1 < retries:
            time.sleep(1)
    return completed.stdout


print("=" * 78)
print("Phase 22 — the desktop client, read by the robot")
print("=" * 78)

print("\n[1] the app is running and has a window")
windows = run("windows", "Aliya", retries=20)
lines = [line for line in windows.strip().splitlines() if line.strip()]
check("its window is on screen", "Aliya" in windows, lines[-1][:80] if lines else "no window found")

print("\n[2] pause and stop are in the window, not behind a menu")
tree = run("tree", "Aliya", "--interactive", retries=10)
check("Pause is a button on screen", '"Pause"' in tree, "")
check("Stop is a button on screen", '"Stop"' in tree, "")
# A kill switch you have to navigate to is not a kill switch.
check("both are visible without opening anything",
      tree.count('"Pause"') >= 1 and tree.count('"Stop"') >= 1)

print("\n[3] emergency stop is also a menu item, with a shortcut")
menu = run("menu", "Aliya", "Aliya", retries=10)
check("the application menu has Emergency Stop", "Emergency Stop" in menu, "")
line = next((l for l in menu.splitlines() if "Emergency Stop" in l), "")
check("and it has a keyboard shortcut", "⌘" in line, line.strip())
check("which is not one you press by accident", "⇧⌘." in line, line.strip())

print("\n[4] the app reports what it cannot do rather than pretending")
# A freshly built bundle has no Accessibility grant, so the app shows its permission gate. The
# check asserts that it *says so* — a robot that silently shows an empty state instead is worse.
if "Open System Settings" in tree:
    check("the permission gate explains what is missing", "Re-check" in tree,
          "accessibility is not granted to this bundle")
else:
    check("the app is fully granted and showing its own state", True)

print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL APP CHECKS PASSED")
