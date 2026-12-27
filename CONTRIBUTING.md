# Contributing to PureSnip

Thank you for your interest in contributing to PureSnip!

## Development Environment

- **macOS 14.0+**
- **Swift 6.0+** (Xcode or Command Line Tools)
- Zero third-party dependencies — please avoid introducing external packages for functionality that native AppKit, CoreGraphics, ScreenCaptureKit, or ImageIO already handles cleanly.

## Local Build & Verification Checklist

Before opening a pull request, run all four verification gates cleanly:

```bash
# 1. Strict Swift 6 concurrency release build
swift build -c release -Xswiftc -strict-concurrency=complete

# 2. Full unit test suites (Release & Debug)
swift test -c release
swift test

# 3. Build-only .app bundle verification (must stay strictly < 3,000,000 bytes)
./scripts/build_app.sh

# 4. Offscreen production HUD visual snapshot & contrast/layout audit
./scripts/visual_snapshots.sh "$(mktemp -d)"
```

## Coding & Testing Guidelines

- **Synthetic Fixtures Only**: Never commit personal screenshots, real chat logs, personal usernames/paths, or real monitor serial/model metadata in tests or documentation. All visual and stitching fixtures must be synthetically generated.
- **Pure Core Logic**: Put geometry, placement, state machines, stitching, rendering, and export logic in `PureSnipCore` so they stay covered by fast headless Swift Testing suites.
- **Strict Concurrency**: All code must compile cleanly under Swift 6 (`-strict-concurrency=complete`).
- **Safe Scripts**: Build scripts must never kill processes, invoke `osascript`/`pkill`, or modify `/Applications` unless explicitly requested via `--install`.
- **Honest Claims**: Document real platform boundaries and limitations clearly in `README.md` / `README_CN.md`.
