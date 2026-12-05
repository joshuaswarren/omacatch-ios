#!/usr/bin/env python3
"""Fail if the real sync-server soak is not wired into CI."""
from __future__ import annotations

import os
import pathlib
import subprocess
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

def _gate_exit(env_overrides):
    env = dict(os.environ)
    env.pop("OMACATCH_SYNC_SERVER", None)
    env.pop("OMACATCH_SYNC_PYTHON", None)
    env.update(env_overrides)
    run = subprocess.run(
        ["bash", "scripts/check-sync-soak.sh"],
        cwd=ROOT, env=env, capture_output=True, text=True)
    return run.returncode


required += [
    # The gate must fail closed: a soak that cannot find the service must
    # never exit 0 on an XCTSkip-only run. Both checks exit before swift.
    ("script fails when OMACATCH_SYNC_SERVER is unset",
     _gate_exit({}) != 0),
    ("script fails when OMACATCH_SYNC_SERVER points at a missing file",
     _gate_exit(
         {"OMACATCH_SYNC_SERVER": "/nonexistent/omacatch_sync.py"}) != 0),
]

failed = [name for name, ok in required if not ok]
if failed:
    for name in failed:
        print(f"CI SOAK MISSING: {name}", file=sys.stderr)
    raise SystemExit(1)
print("CI SOAK WIRED")
