# Omacatch for iPhone

A native SwiftUI companion app for [Omacatch](https://github.com/joshuaswarren/omacatch),
the Omarchy capture tool. One store, one contract: **every keystroke you type
is committed to SQLite (WAL, synchronous FULL) before it reaches the screen,
so a force-kill, a crash, or a reboot loses zero characters.**

MIT licensed. No accounts, no telemetry, no third-party cloud — sync rides
your own tailnet to your own machine.

## Clean-room provenance

Omacatch is an independent implementation. It was written from a written
specification of behaviors this project wanted (crash-proof per-keystroke
persistence, tags, version history, a capture-first editor), with no
reference application code, assets, or resources involved at any point.
The repository carries a CI check (scripts/check-brand.sh) that keeps any
third-party product name out of the tree.

## What ships in this repo

- **OmacatchCore** — the store (SQLite WAL + FULL, per-keystroke commits,
  50 ms derived-data coalescer for the FTS index and revision snapshots),
  tags, folders (Inbox / Flagged / Archive / Trash), search, version
  history, and the sync client contract (push/pull by modified watermark,
  last-writer-wins with conflict copies — additive, never destructive).
- **OmacatchApp** — the SwiftUI app: launches straight into the capture
  editor, then Inbox / Flagged / Archive / Trash / Search / History.
- **CaptureShareExtension** — capture selected text from the share sheet.
- **CaptureWidgets** — WidgetKit capture tiles (home screen and lock
  screen).

## Building

The persistence core is plain Swift + system SQLite and builds anywhere:

```sh
swift build && swift test
```

The multi-device sync soak runs the real Python service on loopback. Point it
at a checkout of `joshuaswarren/omacatch` (Python 3.11+):

```sh
OMACATCH_SYNC_SERVER=/path/to/omacatch/server/omacatch_sync.py \
  ./scripts/check-sync-soak.sh
```

The app targets build with [xtool](https://github.com/xtool-org/xtool)
on the mac (the same path the Main Status app ships through):

```sh
xtool dev build
```

## The persistence contract (the product)

1. The editor's change handler calls `commitKeystroke(noteID:content:)`
   synchronously — one `BEGIN IMMEDIATE`/`COMMIT` per keystroke — and the
   character is painted only after the commit returns.
2. `PRAGMA synchronous=FULL` fsyncs each commit; WAL survives process death
   and kernel reboots.
3. Derived data (the FTS row, revision snapshots) refreshes on a 50 ms idle
   coalescer. It never touches the content row, and it never delays a
   keystroke.
4. On open, the database row wins: the UI holds no independent state.

The crash-loop test (`testCrashLoopReopenPreservesEveryKeystroke`) writes
10,000 keystrokes in batches and reopens the store fresh between batches —
the content must equal the input every run.
