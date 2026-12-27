# PureSnip

**Lightweight, zero-watermark, local-only macOS native screenshot & scrolling capture tool.**

[English](README.md) · [简体中文](README_CN.md)

[![macOS CI](https://github.com/LongQIByte/PureSnip/actions/workflows/ci.yml/badge.svg)](https://github.com/LongQIByte/PureSnip/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-65E0B1.svg)](LICENSE)
[![Platform: macOS 14+](https://img.shields.io/badge/macOS-14.0%2B-black.svg)](#requirements--permissions)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-orange.svg)](#build-from-source)

PureSnip is built exclusively with native **Swift 6**, **AppKit**, **ScreenCaptureKit**, and **CoreGraphics** with zero third-party packages, zero watermarks, zero telemetry, and a compact signed `.app` bundle under **1.5 MB**.

<table>
  <tr>
    <td width="65%" align="center" valign="top">
      <img src="docs/assets/toolbar-window-light.png" alt="PureSnip independent window capture with native macOS drop shadow and floating Studio HUD toolbar" />
      <br />
      <sub><strong>Window Capture + Studio HUD Toolbar</strong> — Native rounded corners, transparent shadow alpha, and dark glass annotation controls</sub>
    </td>
    <td width="35%" align="center" valign="top">
      <img src="docs/assets/scroll-panel-dark.png" alt="PureSnip closed-loop scrolling capture live preview panel" />
      <br />
      <sub><strong>Closed-Loop Scrolling Capture</strong> — Live chunked preview, progress telemetry, and one-click auto-scroll</sub>
    </td>
  </tr>
</table>

---

## Features

### 1. Window & Region Capture (Default `⌘⇧X`)
- **Independent Window Capture with Native macOS Shadows**: Hover to snap to any on-screen window; single-click captures that window independently via `SCContentFilter(desktopIndependentWindow:)`, preserving true anti-aliased rounded corners, transparent PNG alpha, and optional native drop shadow (`⌥`-click inverts shadow per capture, or toggle via toolbar).
- **Frozen Multi-Display Selection**: Captures active displays prior to showing the selection overlay so transient menus and popovers remain visible. Anchored strictly on the primary display's height (`CGMainDisplayID()`) to support mixed 1×/2× scales, negative origins, and portrait displays.
- **Pixel-Exact Loupe & Refined Studio HUD**: Dual-contrast border, `13×13` square-cell nearest-neighbor loupe with checkerboard out-of-bounds edges, smart Dock/notch-aware toolbar placement, and WCAG-verified dark glass contrast.
- **Zero-Leak Annotations & Redaction**: Rectangle, arrow, freehand pen, pixelated mosaic, and **solid opaque redaction** (toggleable via right-click or `⌥`-click on the mosaic tool) with Undo (`⌘Z`) & Redo (`⌘⇧Z`). Annotations align strictly to the window body without altering rounded corners or outer drop shadow. Any redaction rendering error aborts export rather than leaking unredacted pixels.
- **Color-Accurate Lossless Export**: Preserves SDR Display P3 / sRGB profiles, writes optional Retina DPI metadata (`pHYs` 144 DPI on 2× screens), flattens transparent alpha onto an explicit white matte when saving JPEG (92%), and publishes files atomically with `RENAME_EXCL` collision safety.

### 2. Scrolling Capture (Default `⌘⇧L` or `L` inside selection)
- **Live `SCStream` Capture**: Excludes PureSnip's own windows and mouse cursor, using a click-through hollow outer highlight frame outside the capture region.
- **Disambiguated Vertical Stitcher (`ScrollStitcher`)**:
  - Independent compact strip storage (copies only newly revealed rows without retaining parent frames) enforced by both height (`40,000 px` default) and byte memory budgets.
  - Excludes right-edge overlay scrollbars, detects textured sticky headers/footers (without mistaking flat blank margins for sticky bars), masks static vertical sidebars during matching, and rejects ambiguous periodic content rather than silently mis-stitching.
  - Supports upward scrollback recovery, overspeed protection, lean O(1) undo with hold-until-realigned protection, and chunked fixed-width live preview tiles with pauseable auto-follow.
- **Closed-Loop Optional Auto-Scroll**:
  - **Manual scrolling requires ZERO Accessibility permission.**
  - Optional Auto-Scroll uses a single-step closed-loop state machine (`outstanding <= 1`): verifies dual permissions (`AXIsProcessTrusted` + `CGPreflightPostEventAccess`), target window/PID/occlusion, and emergency `Esc` channel before posting tagged private-source scroll steps. Any real user click, manual scroll wheel, `> 8 pt` cursor movement, modifier key, or `Esc` pauses immediately.

---

## Requirements & Permissions

- **macOS 14.0 (Sonoma) or later** (Apple Silicon & Intel source builds supported).

| Permission | Required For | Notes |
|---|---|---|
| **Screen Recording** | All screenshot & scrolling captures | Processed strictly locally; no network requests or uploads. |
| **Accessibility + PostEvent** | Optional **Auto-Scroll** button only | **Not required** for region/window screenshots, global shortcuts, or manual scrolling. |

---

## Keyboard Shortcuts & Focus Behavior

| Action | Shortcut | Active Scope |
|---|---|---|
| Region / Window Capture | `⌘⇧X` (configurable) | Global (Carbon `RegisterEventHotKey`, no Accessibility needed) |
| Direct Scrolling Capture | `⌘⇧L` (configurable) | Global (when actively auto-scrolling, pauses & focuses panel) |
| Enter Scrolling Mode | `L` | While selection overlay is focused |
| Copy to Clipboard | `Enter` / `⌘C` / Double-click | Only when PureSnip overlay or scroll panel has keyboard focus |
| Save to Default Folder | `⌘S` | Only when PureSnip overlay or scroll panel has keyboard focus |
| Undo / Redo Annotation | `⌘Z` / `⌘⇧Z` | Selection overlay focused (`⌘Z` also undoes last scroll segment when panel is focused) |
| Temporarily Hide Toolbar | Hold `Space` | Selection overlay focused |
| Cancel / Pause Auto-Scroll | `Esc` / Right-click | During active auto-scroll, first `Esc` pauses while keeping stitched output; second `Esc` cancels |

> **Important Note on `Enter` during Scrolling Capture**: PureSnip deliberately does **not** register a global `Enter` hotkey. When the target app (e.g., a chat app or terminal) holds keyboard focus while you scroll, pressing `Enter` goes to that app as usual—use the floating panel's **复制长图** button or press `⌘⇧L` to focus the panel safely.

---

## Known Limitations

- **Periodic or Textureless Content**: Perfectly repeating rows or blank uniform pages cannot be uniquely aligned from pixels alone; PureSnip pauses with an ambiguity warning rather than guessing.
- **Auto-Scroll Target Compatibility**: Custom self-drawn scroll containers (e.g., some Electron/web views or nested panes) may not expose full Accessibility scrollbars; when end-of-page cannot be verified via AX, PureSnip reports a tentative pause ("no new content found") rather than guaranteeing physical bottom. Manual scrolling always remains available.
- **DPI Paste Scaling Across Apps**: Writing `144 DPI` / `pHYs` enables 1:1 visual sizing in apps that honor DPI metadata, while third-party apps that ignore image DPI apply their own display scaling.
- **Protected / DRM Content**: System-protected windows cannot be captured and fail cleanly without bypassing macOS privacy protections.
- **SDR Color Pipeline**: Preserves SDR Display P3 and sRGB; HDR / XDR highlight preservation is not currently implemented.

---

## Build from Source

```bash
# 1. Verify strict Swift 6 concurrency release build
swift build -c release -Xswiftc -strict-concurrency=complete

# 2. Run unit tests (Debug & Release)
swift test -c release
swift test

# 3. Build local app bundle (dist/PureSnip.app — does NOT touch /Applications)
./scripts/build_app.sh

# 4. Run offscreen visual snapshot & layout/contrast audit
./scripts/visual_snapshots.sh /tmp/puresnip-visual-audit

# 5. Optional: safely install to /Applications/PureSnip.app (quit PureSnip first)
./scripts/build_app.sh --install

# 6. Optional: create versioned ZIP (+ SHA-256) or DMG release archive
./scripts/package_release.sh --app dist/PureSnip.app --dmg
```

---

## Privacy & Uninstall

- PureSnip performs **zero network requests**, includes **zero analytics/telemetry SDKs**, and never saves screenshots unless you explicitly click Save (`⌘S`).
- **Uninstall**: Quit PureSnip from the menu bar, move `/Applications/PureSnip.app` to Trash, and optionally clear preferences via `defaults delete io.github.LongQIByte.PureSnip`.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), and [CHANGELOG.md](CHANGELOG.md) for engineering details.
