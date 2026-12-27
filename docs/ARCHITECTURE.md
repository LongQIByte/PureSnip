# PureSnip Architecture

PureSnip is split cleanly into two Swift 6 targets (`PureSnipCore` and `PureSnipApp`) plus an offscreen production UI audit harness (`VisualSnapshotRunner`), with zero external package dependencies.

## High-Level Data & Control Flow

```text
HotKey / Menu Trigger
        │
        ▼
┌────────────────────────────────────────────────────────┐
│ AppDelegate + CaptureSessionCoordinator (MainActor)    │
│ Phases: idle → preparing → selecting → scrolling       │
│         → finalizing (monotonic sessionID & revision)  │
└───────────────┬────────────────────────────────────────┘
                │
                ▼
┌────────────────────────────────────────────────────────┐
│ ScreenCapturer (ScreenCaptureKit, off-MainActor)       │
│ • Frozen multi-display snapshot (displayP3 / sRGB)     │
│ • Shareable WindowCandidates (CG Z-order ∩ SCWindow)   │
│ • Independent window capture (desktopIndependentWindow)│
│ • Single-owner RegionStreamCapturer (no silent polling)│
└──────┬─────────────────────────────────┬───────────────┘
       │                                 │
       ▼                                 ▼
┌────────────────────────────┐   ┌─────────────────────────────────────┐
│ SelectionOverlayController │   │ ScrollCaptureController             │
│ • SelectionOverlayView     │   │ • Click-through ScrollBorderOverlay │
│ • CaptureSurface (body +   │   │ • ScrollPreviewPanelView (328pt)    │
│   transparent shadow mask) │   │ • StitchPipelineWorker (serial Q,   │
│ • SelectionToolbarView     │   │   1 in-flight + 1 latest pending)   │
│   + HUDPlacement engine    │   │ • AutoScrollEngine -> PureSnipCore  │
└──────────────┬─────────────┘   │   AutoScrollStateMachine (<=1 step) │
               │                 └──────────────────┬──────────────────┘
               ▼                                    ▼
┌──────────────────────────────────────────────────────────────────────┐
│ AnnotationRenderer (throws on any redaction failure, P3 preserved)   │
│ ImageExporter (off-MainActor encode, white-matte JPEG, RENAME_EXCL)  │
└──────────────────────────────────────────────────────────────────────┘
```

## Coordinate Systems & Display Geometry (`DisplayGeometry.swift`)

1. **Primary-Height Anchor (`H0`)**: All bidirectional conversions between AppKit global coordinates (`+Y` up, primary display bottom-left origin) and CoreGraphics / ScreenCaptureKit global coordinates (`+Y` down, primary display top-left origin) anchor strictly on the primary display (`CGMainDisplayID()`), never on keyboard-focused `NSScreen.main`.
2. **Display-Local `sourceRect` & Unified Pixel Rounding**: Display-local top-left logical points map to output pixels via unified boundary rounding (`round(max * scale) - round(min * scale)`), guaranteeing `nativePixelSize` and `pixelCropRect` stay aligned within `<= 1 px` across mixed 1×/2× and negative-coordinate setups.
3. **`CaptureSurface` Body vs Shadow Separation**:
   - Independent window captures probe transparent padding around the window (`shouldBeOpaque = false`, `ignoreShadowsSingleWindow = !includeShadow`), then trim only completely transparent (`A == 0`) margins while preserving every faint shadow pixel (`A >= 1` + `6 pt` safety border).
   - `CaptureSurface.contentRectPx = (L, T, W, H)` marks the exact inner window body. Annotations normalize to `[0, 1] × [0, 1]` over `contentRectPx` and clip strictly against both `contentRectPx` and the original window alpha mask, leaving rounded corners and outer shadows pixel-identical.

## Closed-Loop Auto-Scroll (`AutoScrollEngineCore.swift` + `AutoScrollEngine.swift`)

- **Core State Machine**: Lives in `PureSnipCore` for 100% deterministic virtual-clock unit testing.
- **Closed-Loop Invariant (`outstanding <= 1`)**: No scroll event `N + 1` is ever posted until a post-send fresh frame (`frameTimestamp >= stepSentAt`, monotonic `frameID`) is analyzed, or an explicit timeout triggers one single-frame check before pausing honestly (`noFramesReceived`, `processingTimeout`, or `noResponseFromTarget`).
- **Real User Takeover**: Synthetic wheel events use a private `CGEventSource` tagged with a random per-session `.eventSourceUserData` token. Local and global observation-only monitors ignore our tagged events while immediately pausing on any real mouse click, manual wheel, modifier key, `> 8 pt` cursor movement, window occlusion/change, or `Esc`.

## Scrolling Stitcher & Memory Budgets (`ScrollStitcher.swift`)

- **Compact Independent Strips**: Every appended segment copies only its newly revealed rows into an owned `Data` buffer preserving the source SDR color space (`Display P3` / `sRGB`). No `CGImage.cropping(...)` parent frame references are retained.
- **Dual Budgets**: Enforces both `maxTotalHeight` (`40,000 px` default) and working/session byte caps (`min(512 MiB, RAM/16)` working, `min(1.5 GiB, RAM/6)` session) starting from Frame 0.
- **Disambiguated Alignment**:
  - Block-aware zero-shift check prevents sparse moving elements from being diluted while filtering narrow blinking carets.
  - 16-slice static sidebar masking + textured-only sticky header/footer detection prevent fixed chrome or flat whitespace from skewing overlap scoring.
  - Aliasing-free coarse search + deterministic strict-weak-ordering multi-peak refinement reject periodic and bidirectional ambiguity explicitly (`.ambiguous`).
  - Lean O(1) undo reconstructs the previous reference frame from retained strips and holds incoming static frames until the viewport actually moves away from the undone position.
- **Chunked Preview Tiles**: Renders `512 px`-high fixed-width preview tiles, updating only changed tail tiles so long captures remain sharp and responsive.

## Threading & Concurrency Boundaries

- **MainActor**: AppKit windows/panels, HUD layout, hotkey management, user takeover monitors, pasteboard final write, and `CaptureSessionCoordinator` transitions.
- **Serial `StitchPipelineWorker` Queue**: Owns `ScrollStitcher` exclusively; holds at most 1 in-flight frame + 1 newest pending frame and reports outcomes before generating preview tiles.
- **Detached Background Tasks**: `SCShareableContent` / `SCScreenshotManager` capture, `AnnotationRenderer.render`, PNG/TIFF/JPEG encoding, and atomic `RENAME_EXCL` disk publishing.
