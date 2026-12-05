#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

: "${OMACATCH_SYNC_SERVER:?set OMACATCH_SYNC_SERVER to the omacatch_sync.py path}"
if [[ ! -f "$OMACATCH_SYNC_SERVER" ]]; then
    echo "error: OMACATCH_SYNC_SERVER does not point at omacatch_sync.py: $OMACATCH_SYNC_SERVER" >&2
    echo "the soak gate must never pass on an XCTSkip-only run" >&2
    exit 2
fi

if [[ -n "${OMACATCH_SYNC_PYTHON:-}" ]]; then
    PYTHON_BIN="$OMACATCH_SYNC_PYTHON"
    if ! "$PYTHON_BIN" -c 'import sys; raise SystemExit(sys.version_info < (3, 11))' \
        >/dev/null 2>&1; then
        echo "error: OMACATCH_SYNC_PYTHON must be Python 3.11+" >&2
        exit 2
    fi
else
    PYTHON_BIN=""
    for candidate in python3.14 python3.13 python3.12 python3.11 python3; do
        if command -v "$candidate" >/dev/null 2>&1 \
            && "$candidate" -c 'import sys; raise SystemExit(sys.version_info < (3, 11))' \
                >/dev/null 2>&1; then
            PYTHON_BIN="$(command -v "$candidate")"
            break
        fi
    done
    if [[ -z "$PYTHON_BIN" ]]; then
        echo "error: omacatch_sync.py needs Python 3.11+" >&2
        exit 2
    fi
fi

export OMACATCH_SYNC_SERVER OMACATCH_SYNC_PYTHON="$PYTHON_BIN"
swift test --filter SyncServerSoakTests
echo "IOS SYNC SOAK PASS"
