#!/bin/bash
# Usage: sim-destination.sh "iPhone 17 Pro"
# Prints an xcodebuild destination ("id=UDID") for the newest available runtime that has the device.
# Override with IOS_SIM_UDID (iPhone) or IPAD_SIM_UDID (iPad); the override is used when the name starts with that device family.
set -euo pipefail
NAME="${1:?usage: sim-destination.sh \"Device Name\"}"
case "$NAME" in
  iPad*) OVERRIDE="${IPAD_SIM_UDID:-}" ;;
  *)     OVERRIDE="${IOS_SIM_UDID:-}" ;;
esac
if [ -n "$OVERRIDE" ]; then echo "id=$OVERRIDE"; exit 0; fi
xcrun simctl list devices available -j | python3 -c '
import json, re, sys
name = sys.argv[1]
def key(rt):
    m = re.search(r"iOS-(\d+(?:-\d+)*)$", rt)
    return tuple(int(x) for x in m.group(1).split("-")) if m else None
best = None
for rt, devs in json.load(sys.stdin)["devices"].items():
    k = key(rt)
    if k is None: continue
    for d in devs:
        if d["name"] == name and (best is None or k > best[0]):
            best = (k, d["udid"])
if best is None:
    sys.exit("sim-destination.sh: no available iOS simulator named \"%s\". Install one in Xcode (Settings > Components), or set IOS_SIM_UDID / IPAD_SIM_UDID." % name)
print("id=" + best[1])
' "$NAME"
