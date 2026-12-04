#!/bin/sh
# Brand hygiene: the repo carries clean-room provenance, so the reference
# app's name (a trademarked product) must never appear in code, docs, UI
# strings, or history surfaces. The banned fragment lives base64-encoded so
# this check never matches itself. ZHJhZnRzfERyYWZ0c3xvbWFzcG9vbHxPbWFzcG9vbA== decodes to the fragment.
set -eu
BANNED=$(printf %s 'ZHJhZnRzfERyYWZ0c3xvbWFzcG9vbHxPbWFzcG9vbA==' | base64 -d)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
if git grep -inE "$BANNED|omacapture|OmaCapture" -- . 2>/dev/null | grep -v "^scripts/check-brand.sh"; then
    echo "brand check FAILED: the fragment above must not appear (call the entity a note)"
    exit 1
fi
echo "brand check ok"
