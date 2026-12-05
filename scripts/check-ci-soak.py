#!/usr/bin/env python3
"""Fail if the real sync-server soak is not wired into CI."""
from __future__ import annotations

import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
workflow = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
script = (ROOT / "scripts" / "check-sync-soak.sh").read_text()
tests = (ROOT / "Tests" / "OmacatchCoreTests" / "SyncServerSoakTests.swift").read_text()

required = [
    ("workflow invokes scripts/check-sync-soak.sh",
     "scripts/check-sync-soak.sh" in workflow),
    ("workflow checks out the sync server repo",
     "joshuaswarren/omacatch" in workflow and "sync-server" in workflow),
    ("workflow supplies OMACATCH_SYNC_SERVER",
     "OMACATCH_SYNC_SERVER" in workflow),
    ("script runs the XCTest filter",
     "swift test --filter SyncServerSoakTests" in script),
    ("tests exercise two devices",
     'device("iphone"' in tests and 'device("m5-max"' in tests),
    ("tests exercise service restart",
     "server.stop()" in tests and "try await server.start()" in tests),
    ("tests assert one preserved loser copy",
     "PreservesOneLoserCopy" in tests and "count, 1" in tests),
]

failed = [name for name, ok in required if not ok]
if failed:
    for name in failed:
        print(f"CI SOAK MISSING: {name}", file=sys.stderr)
    raise SystemExit(1)
print("CI SOAK WIRED")
