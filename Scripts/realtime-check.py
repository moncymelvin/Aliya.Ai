"""Check one realtime run against the motion it was pointed at."""

import json, sys

REPORT, FPS, TRUTH = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
FAILURES = []


def check(label, condition, detail=""):
    print("        [%s] %s%s" % ("ok  " if condition else "FAIL", label,
                                 ("  — " + detail) if detail else ""))
    if not condition:
        FAILURES.append(label)


raw = open(REPORT).read()
report = json.loads(raw[raw.index("{"):])
metrics = report["metrics"]
events = report["events"]

print("\n[%d fps, target moving at %d pt/s]" % (FPS, TRUTH))

# --- throughput ------------------------------------------------------------------------------
delivered = (metrics["framesCaptured"] + metrics["framesIdentical"]) / max(metrics["duration"], 1e-9)
check("the capture rate is close to what was asked for",
      delivered >= FPS * 0.75,
      "%.1f of %d fps" % (delivered, FPS))
check("frames were actually processed", metrics["framesProcessed"] > FPS,
      "%d frames" % metrics["framesProcessed"])
check("the pipeline kept up", metrics["framesDropped"] <= metrics["framesProcessed"] * 0.1,
      "%d declined of %d" % (metrics["framesDropped"], metrics["framesCaptured"]))

# --- latency ---------------------------------------------------------------------------------
budget = 1000.0 / FPS
end_to_end = metrics["endToEndMilliseconds"]
check("median latency is inside the frame budget", end_to_end["p50"] < budget,
      "p50 %.2fms of %.1fms" % (end_to_end["p50"], budget))
check("p99 latency is inside the frame budget", end_to_end["p99"] < budget,
      "p99 %.2fms" % end_to_end["p99"])
check("every stage is measured",
      metrics["downscaleMilliseconds"]["count"] > 0
      and "difference" in metrics["processorMilliseconds"]
      and "luminance" in metrics["processorMilliseconds"])

# --- perception ------------------------------------------------------------------------------
check("change was detected", events.get("regionsChanged", 0) > FPS,
      "%d change events" % events.get("regionsChanged", 0))
check("the moving square was tracked as an object", events.get("objectAppeared", 0) >= 1,
      "%d appearances" % events.get("objectAppeared", 0))
check("and its movement was reported", events.get("objectMoved", 0) > 5,
      "%d movements" % events.get("objectMoved", 0))

# --- ground truth ----------------------------------------------------------------------------
# The check the rest of the pipeline is judged by. Detection, the buffer-to-screen conversion and
# the tracker all have to be right for this number to come out right; any one of them being wrong
# makes it wrong.
measured = report["medianObservedSpeed"]
error = abs(measured - TRUTH) / TRUTH
check("the measured speed matches the real speed", error < 0.20,
      "%.0f pt/s measured, %.0f actual (%.0f%% off)" % (measured, TRUTH, error * 100))

# --- cost ------------------------------------------------------------------------------------
check("CPU stays within one core", metrics["averageCPUPercent"] < 100,
      "%.0f%%" % metrics["averageCPUPercent"])
check("memory stays modest", metrics["peakResidentMegabytes"] < 400,
      "%.0f MB" % metrics["peakResidentMegabytes"])

sys.exit(1 if FAILURES else 0)
