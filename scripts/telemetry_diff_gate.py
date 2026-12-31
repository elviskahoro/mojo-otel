#!/usr/bin/env python3
"""Fail if `weaver registry diff --format json` reports a removed signal/attribute.

Weaver 0.30.0's diff exits 0 even for breaking renames (a rename shows as
removed + added), so CI needs this assertion. A deliberate removal lands by
bumping the registry version (upstream, in incidentio-oss), updating the
pinned snapshot in telemetry/registry/incidentioss/, recopying
telemetry/baseline/incidentioss/, and saying so in the commit.

Usage: telemetry_diff_gate.py <diff.json>
"""

import json
import sys


def main() -> int:
    with open(sys.argv[1]) as f:
        diff = json.load(f)
    removed = [
        change
        for changes in diff.get("changes", {}).values()
        for change in changes
        if change.get("type") == "removed"
    ]
    if removed:
        print("BREAKING telemetry changes vs baseline:", file=sys.stderr)
        for change in removed:
            print(f"  removed: {change.get('name')}", file=sys.stderr)
        print(
            "If intentional: bump the registry version upstream, refresh "
            "telemetry/registry/incidentioss/ and telemetry/baseline/incidentioss/.",
            file=sys.stderr,
        )
        return 1
    print("telemetry diff: no breaking removals vs baseline")
    return 0


if __name__ == "__main__":
    sys.exit(main())
