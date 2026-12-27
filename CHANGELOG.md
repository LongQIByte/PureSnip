# Changelog

All notable changes to PureSnip are documented in this file.

## [1.1.0] - 2026-12-27

### Added
- **Independent Single-Window Capture**: Click any snapped window to capture via `SCContentFilter(desktopIndependentWindow:)` with real anti-aliased rounded corners, transparent alpha, and optional native macOS drop shadow (`⌥`-click inverts per capture; toolbar toggle in window mode; global default in Preferences).
- **Apple-Grade Floating HUD & Visual Snapshot Gate**: Exact studio design tokens (`44 pt` height, symmetric `6 pt` insets, zero trailing dead space, `10.97:1` Mint primary contrast, non-clipping outer shadow + dark frosted backing, `328 pt` redesigned scrolling preview panel with chunked tile rendering & pauseable auto-follow, pixel-exact `104×104` checkerboard-edge loupe, and `scripts/visual_snapshots.sh` production audit harness).
- **Closed-Loop Auto-Scroll State Machine (`AutoScrollStateMachine`)**: Deterministic `outstanding <= 1` closed-loop driver with dual permission verification (`AXIsProcessTrusted` + `CGPreflightPostEventAccess`), target window/PID/occlusion checks, private tagged `CGEventSource`, immediate real-user takeover detection, adaptive EMA pacing, and honest end-of-page verification.
- **Solid Opaque Redaction & Redo**: Added irreversible solid redaction mode alongside outward-pixel-aligned mosaic, `⌘⇧Z` redo stack, and strict throwing `AnnotationRenderer.render` (zero silent fallback to unredacted pixels).
- **Atomic Release Packaging**: Added `scripts/package_release.sh` for versioned `.zip` / optional `.dmg` + SHA-256 and optional Developer ID signing & notarization.
- **Open-Source Governance**: Added `LICENSE` (MIT), bilingual `README.md` / `README_CN.md`, `docs/ARCHITECTURE.md`, `CONTRIBUTING.md`, `SECURITY.md`, and GitHub Actions CI.

### Changed
- **Breaking (`scripts/build_app.sh`)**: Default `./scripts/build_app.sh` now builds **only** `dist/PureSnip.app` without touching `/Applications` or killing running processes. Pass `--install` explicitly (after quitting PureSnip) to perform a verified same-volume atomic install. Enforces strict `< 3,000,000` byte uncompressed bundle budget.
- **Industrial-Grade `ScrollStitcher` Overhaul**: Independent compact row-copy strip storage (no parent `CGImage` retention), Frame-0 height + working/session byte budgets, multi-peak & bidirectional periodic ambiguity rejection (`.ambiguous`), 16-slice static sidebar masking, textured-only sticky header/footer detection, aliasing-free coarse search, Display P3 preservation, and undo hold-until-realigned guard.
- **Atomic File Export & Off-MainActor Encoding**: `ImageExporter.save` uses temp file + `renameatx_np(..., RENAME_EXCL)` for collision-safe concurrent saves; JPEG export flattens alpha on white matte; pasteboard writes validate before clearing and omit oversized TIFF automatically.
- **Clean SwiftPM Manifest**: Removed hardcoded local CommandLineTools `unsafeFlags` from `Package.swift`.
- **Optical-Tuned App Icon**: Simplified `<= 32 px` icon rendering and reduced `AppIcon.icns` footprint by >60% while keeping total `.app` under 1.5 MB.

### Fixed
- Eliminated false "reached bottom of page" reporting when zero frames arrive during auto-scroll.
- Eliminated silent infinite fallback polling in `RegionStreamCapturer` after system/user stream stops.
- Eliminated cross-session and double-export races via monotonic `CaptureSessionCoordinator`.
- Fixed hotkey modifier whitelist bypass in `Codable` decode, atomic swap rollback, and mutually exclusive shortcut recording.
- Fixed `SMAppService` `requiresApproval` status reporting and adaptive scrolling Preferences window height.

## [1.0.0] - 2026-12-27

- Initial prototype release of PureSnip with frozen multi-display selection, basic scrolling stitcher, and global Carbon hotkeys.
