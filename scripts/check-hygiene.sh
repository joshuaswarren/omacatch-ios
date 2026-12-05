#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if git diff --cached --quiet && git diff --quiet && [[ -z "$(git status --porcelain)" ]]; then
    echo "error: hygiene check needs a non-empty work diff" >&2
    exit 2
fi

private_hits=$(git diff HEAD -- . ':(exclude)Package.resolved' \
    ':(exclude)scripts/check-hygiene.sh' \
    | grep -E '(10\.[0-9]{1,3}\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|macstudio|tailscale|Bearer [A-Za-z0-9._-]{8,})' \
    | grep -v 'Bearer soak-token' || true)
if [[ -n "$private_hits" ]]; then
    printf '%s\n' "$private_hits" >&2
    echo "error: private host, network detail, or credential-like token in diff" >&2
    exit 1
fi

git diff HEAD --check
echo "HYGIENE PASS"
