import AppKit
import CoreGraphics
import Foundation
import PureSnipCore

/// Serial background stitching worker keeping all pixel math strictly off the MainActor.
/// Holds at most 1 in-flight frame + 1 latest pending frame (replaces stale pending candidate;
/// never silently drops the final frame!) and emits stitch outcomes BEFORE rendering preview tiles.
private final class StitchPipelineWorker: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "io.github.LongQIByte.PureSnip.stitch-worker",
        qos: .userInitiated
    )
    private let stateLock = NSLock()
    private var isBusy: Bool = false
    private var pendingFrame: CapturedStreamFrame?
    private var isInvalidated: Bool = false

    private let sessionID: UInt64
    private let stitcher: ScrollStitcher
    private let previewTargetWidthPx: Int
    private let previewTileHeightPx: Int

    struct StitchOutcomeReport: Sendable {
        let sessionID: UInt64
        let editRevision: UInt64
        let frameID: UInt64
        let frameTimestamp: Double
        let outcome: ScrollStitcher.StitchOutcome
        let width: Int
        let totalHeight: Int
        let segmentCount: Int
        let canUndo: Bool
        let isAwaitingUndoRealign: Bool
        let hasStaticSidebar: Bool
        let limitReason: ScrollStitcher.LimitReason?
    }

    struct PreviewTileUpdate: @unchecked Sendable {
        let sessionID: UInt64
        let editRevision: UInt64
        let width: Int
        let totalHeight: Int
        let segmentCount: Int
        let canUndo: Bool
        let tiles: [ScrollStitcher.PreviewTile]
    }

    init(
        sessionID: UInt64,
        scaleFactor: CGFloat,
        previewTargetWidthPx: Int = 600,
        previewTileHeightPx: Int = 512
    ) {
        self.sessionID = sessionID
        self.stitcher = ScrollStitcher(configuration: .init(scaleFactor: scaleFactor))
        self.previewTargetWidthPx = max(300, previewTargetWidthPx)
        self.previewTileHeightPx = max(256, previewTileHeightPx)
    }

    var busyNow: Bool {
        stateLock.withLock { isBusy || pendingFrame != nil }
    }

    func invalidate() {
        stateLock.withLock {
            isInvalidated = true
            pendingFrame = nil
        }
    }

    /// Enqueues `frame` with bounded single-pending-slot coalescing.
    /// Calls `onOutcome` IMMEDIATELY after `appendFrame`, then renders only changed tail tiles via `onPreviewTiles`.
    func submitFrame(
        _ frame: CapturedStreamFrame,
        editRevisionProvider: @escaping @Sendable () -> UInt64,
        onOutcome: @escaping @Sendable (StitchOutcomeReport) -> Void,
        onPreviewTiles: @escaping @Sendable (PreviewTileUpdate) -> Void
    ) {
        var shouldStart = false
        stateLock.withLock {
            guard !isInvalidated else { return }
            if isBusy {
                // Keep only the single newest candidate frame while busy
                pendingFrame = frame
            } else {
                isBusy = true
                shouldStart = true
            }
        }
        guard shouldStart else { return }

        queue.async { [weak self] in
            self?.drainLoop(
                firstFrame: frame,
                editRevisionProvider: editRevisionProvider,
                onOutcome: onOutcome,
                onPreviewTiles: onPreviewTiles
            )
        }
    }

    private func drainLoop(
        firstFrame: CapturedStreamFrame,
        editRevisionProvider: @escaping @Sendable () -> UInt64,
        onOutcome: @escaping @Sendable (StitchOutcomeReport) -> Void,
        onPreviewTiles: @escaping @Sendable (PreviewTileUpdate) -> Void
    ) {
        var current: CapturedStreamFrame? = firstFrame
        while let frame = current {
            let invalidated = stateLock.withLock { isInvalidated }
            if invalidated { break }

            let rev = editRevisionProvider()
            let prevTileCount = stitcher.previewTileCount(
                targetWidth: previewTargetWidthPx,
                tileHeightPx: previewTileHeightPx
            )
            let outcome = stitcher.appendFrame(frame.image)

            let report = StitchOutcomeReport(
                sessionID: sessionID,
                editRevision: rev,
                frameID: frame.frameID,
                frameTimestamp: frame.timestamp,
                outcome: outcome,
                width: stitcher.frameWidth,
                totalHeight: stitcher.totalHeight,
                segmentCount: stitcher.segmentCount,
                canUndo: stitcher.canUndo,
                isAwaitingUndoRealign: stitcher.isAwaitingRealignmentAfterUndo,
                hasStaticSidebar: stitcher.hasStaticSidebarDetected,
                limitReason: stitcher.lastLimitReason
            )
            // 1. Report outcome IMMEDIATELY so AutoScrollEngine gets minimal latency!
            onOutcome(report)

            // 2. Render ONLY changed tail preview tiles asynchronously from same serial domain
            switch outcome {
            case .initialized, .stitched:
                let newTileCount = stitcher.previewTileCount(
                    targetWidth: previewTargetWidthPx,
                    tileHeightPx: previewTileHeightPx
                )
                let startIdx = max(0, prevTileCount - 1)
                var updatedTiles: [ScrollStitcher.PreviewTile] = []
                if newTileCount > 0 {
                    for idx in startIdx..<newTileCount {
                        if let tile = stitcher.makePreviewTile(
                            tileIndex: idx,
                            targetWidth: previewTargetWidthPx,
                            tileHeightPx: previewTileHeightPx
                        ) {
                            updatedTiles.append(tile)
                        }
                    }
                }
                if !updatedTiles.isEmpty {
                    onPreviewTiles(PreviewTileUpdate(
                        sessionID: sessionID,
                        editRevision: rev,
                        width: stitcher.frameWidth,
                        totalHeight: stitcher.totalHeight,
                        segmentCount: stitcher.segmentCount,
                        canUndo: stitcher.canUndo,
                        tiles: updatedTiles
                    ))
                }
            default:
                break
            }

            // Pick up the latest pending frame if one arrived while processing
            current = stateLock.withLock { () -> CapturedStreamFrame? in
                if isInvalidated {
                    pendingFrame = nil
                    isBusy = false
                    return nil
                }
                if let next = pendingFrame {
                    pendingFrame = nil
                    return next
                }
                isBusy = false
                return nil
            }
        }
        stateLock.withLock { isBusy = false }
    }

    func undoLastSegment(
        editRevision: UInt64,
        completion: @escaping @Sendable (PreviewTileUpdate?) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { completion(nil); return }
            let invalidated = self.stateLock.withLock { self.isInvalidated }
            guard !invalidated, self.stitcher.undoLastSegment() else {
                completion(nil)
                return
            }
            let tileCount = self.stitcher.previewTileCount(
                targetWidth: self.previewTargetWidthPx,
                tileHeightPx: self.previewTileHeightPx
            )
            // Rebuild last 2 tiles cleanly (footer / bottom seam changed)
            let startIdx = max(0, tileCount - 2)
            var tiles: [ScrollStitcher.PreviewTile] = []
            for idx in startIdx..<tileCount {
                if let t = self.stitcher.makePreviewTile(
                    tileIndex: idx,
                    targetWidth: self.previewTargetWidthPx,
                    tileHeightPx: self.previewTileHeightPx
                ) {
                    tiles.append(t)
                }
            }
            completion(PreviewTileUpdate(
                sessionID: self.sessionID,
                editRevision: editRevision,
                width: self.stitcher.frameWidth,
                totalHeight: self.stitcher.totalHeight,
                segmentCount: self.stitcher.segmentCount,
                canUndo: self.stitcher.canUndo,
                tiles: tiles
            ))
        }
    }

    func reset(completion: @escaping @Sendable () -> Void) {
        stateLock.withLock { pendingFrame = nil }
        queue.async { [weak self] in
            self?.stitcher.reset()
            completion()
        }
    }

    /// Barrier compose: waits for any active frame in `queue` to finish, then composes exact lossless output.
    func composeFinalImage(completion: @escaping @Sendable (CGImage?) -> Void) {
        queue.async { [weak self] in
            guard let self else { completion(nil); return }
            let image = self.stitcher.composeImage()
            completion(image)
        }
    }
}

private final class AtomicRevisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: UInt64 = 0

    var current: UInt64 {
        lock.withLock { storage }
    }

    func set(_ value: UInt64) {
        lock.withLock { storage = value }
    }

    @discardableResult
    func bump() -> UInt64 {
        lock.withLock {
            storage &+= 1
            return storage
        }
    }
}

/// Coordinates the entire live Scrolling Screenshot HUD:
/// - Click-through hollow dual-contrast border strictly outside the capture ROI
/// - Redesigned 328pt floating `ScrollPreviewPanelView` with chunked tile preview & pauseable auto-follow
/// - Closed-loop `AutoScrollEngine` with dual permission checks, target verification, & user takeover
/// - Strict `(sessionID, editRevision)` gating + single-commit finalize guard + retryable export failures
@MainActor
final class ScrollCaptureController {
    private var target: ScrollCaptureTarget?
    private var activeSessionID: UInt64 = 0
    private let revisionBox = AtomicRevisionBox()

    private var borderWindow: NSWindow?
    private var borderView: ScrollBorderOverlayView?
    private var previewPanel: NSPanel?
    private var previewView: ScrollPreviewPanelView?

    private var streamCapturer: RegionStreamCapturer?
    private var worker: StitchPipelineWorker?
    private let autoScrollEngine = AutoScrollEngine()
    private var localKeyMonitor: Any?
    private weak var hotKeyManager: HotKeyManager?

    private var escapeHotkeyRegistered: Bool = false
    private var hasInitializedFirstFrame: Bool = false
    private var isFinalizingExport: Bool = false
    private var lastAutoScrollNoResponse: Bool = false

    private(set) var isActive: Bool = false
    var isAutoScrolling: Bool { autoScrollEngine.isRunning }

    var onExportSucceeded: ((UInt64) -> Void)?
    var onSessionEnded: ((UInt64) -> Void)?

    init(hotKeyManager: HotKeyManager) {
        self.hotKeyManager = hotKeyManager
        autoScrollEngine.onStopped = { [weak self] reason in
            self?.handleAutoScrollStopped(reason)
        }
        autoScrollEngine.onPermissionsRequired = { [weak self] axMissing, postMissing in
            self?.handleAutoScrollPermissionsMissing(axMissing: axMissing, postMissing: postMissing)
        }
    }

    func start(target: ScrollCaptureTarget) {
        stop(notifyEnd: false)

        self.target = target
        self.activeSessionID = target.sessionID
        self.setEditRevision(1)
        self.isActive = true
        self.hasInitializedFirstFrame = false
        self.isFinalizingExport = false
        self.lastAutoScrollNoResponse = false
        self.autoScrollEngine.resetForSession(target.sessionID)

        buildBorderWindow(for: target)
        buildPreviewPanel(for: target)

        let previewWidthPx = Int((300.0 * target.display.backingScaleFactor).rounded())
        let pipeline = StitchPipelineWorker(
            sessionID: target.sessionID,
            scaleFactor: target.display.backingScaleFactor,
            previewTargetWidthPx: previewWidthPx,
            previewTileHeightPx: 512
        )
        self.worker = pipeline

        // Show initial frozen fallback visual while Stream Frame 0 initializes (controls remain disabled until Frame 0 arrives!)
        if let fallback = target.fallbackInitialImage {
            previewView?.setInitialFallbackImage(fallback)
        }
        previewView?.setControlsReady(false)
        previewView?.setStatus(text: "等待首帧就绪...", color: HUDStyle.slateBlue, symbolName: "hourglass")

        let sessionID = target.sessionID
        let revBox = revisionBox
        let capturer = RegionStreamCapturer(
            sessionID: sessionID,
            displayID: target.display.displayID,
            sourceRect: target.sourceRect,
            pixelSize: target.pixelSize,
            onFrame: { [weak self, weak pipeline] frame in
                guard let controller = self, let pipe = pipeline else { return }
                pipe.submitFrame(
                    frame,
                    editRevisionProvider: { revBox.current },
                    onOutcome: { [weak controller] report in
                        Task { @MainActor [weak controller] in
                            controller?.handleStitchOutcome(report)
                        }
                    },
                    onPreviewTiles: { [weak controller] tileUpdate in
                        Task { @MainActor [weak controller] in
                            controller?.handlePreviewTiles(tileUpdate)
                        }
                    }
                )
            },
            onStopped: { [weak self] sid, stopReason in
                Task { @MainActor [weak self] in
                    self?.handleStreamStopped(sessionID: sid, reason: stopReason)
                }
            }
        )
        self.streamCapturer = capturer
        capturer.start()

        installKeyMonitors()
    }

    /// Pauses active auto-scroll and brings focus to the completion panel (e.g. when user presses Scroll hotkey again).
    func pauseAutoScrollAndFocusPanel() {
        guard isActive else { return }
        if autoScrollEngine.isRunning {
            autoScrollEngine.stop(reason: .userStopped)
            previewView?.setAutoScrollRunning(false)
            previewView?.setStatus(text: "已暂停自动滚动，可点击复制或保存", color: HUDStyle.slateBlue, symbolName: "pause.circle")
        }
        NSApp.activate(ignoringOtherApps: true)
        previewPanel?.makeKeyAndOrderFront(nil)
    }

    /// Stops active scrolling immediately on system interrupts (display change, sleep, lock, space change).
    func handleSystemInterrupt(reason: CaptureSessionCoordinator.CancelReason) {
        guard isActive else { return }
        autoScrollEngine.stop(reason: reason == .displayParametersChanged ? .displayChanged : .systemInterrupted)
        streamCapturer?.stop()
        streamCapturer = nil
        previewView?.setAutoScrollRunning(false)

        if reason == .screenSlept || reason == .sessionResignedActive {
            stop(notifyEnd: true)
        } else {
            previewView?.setStatus(
                text: "系统或屏幕状态变化，采集已停止（可复制已拼结果）",
                color: HUDStyle.amber,
                symbolName: "exclamationmark.triangle"
            )
            borderView?.borderColor = HUDStyle.amber
        }
    }

    func stop(notifyEnd: Bool = true) {
        let endedSession = activeSessionID
        guard isActive || previewPanel != nil || borderWindow != nil else { return }
        isActive = false
        isFinalizingExport = false
        hasInitializedFirstFrame = false

        autoScrollEngine.beginFinishing()
        streamCapturer?.stop()
        streamCapturer = nil
        worker?.invalidate()
        worker = nil

        removeKeyMonitors()

        borderWindow?.orderOut(nil)
        borderWindow?.close()
        borderWindow = nil
        borderView = nil

        previewView?.resetPreviewState()
        previewPanel?.orderOut(nil)
        previewPanel?.close()
        previewPanel = nil
        previewView = nil

        target = nil
        if notifyEnd {
            onSessionEnded?(endedSession)
        }
    }

    // MARK: - Window Construction

    private func buildBorderWindow(for target: ScrollCaptureTarget) {
        let outset: CGFloat = 4.0
        let frame = target.appKitGlobalRect.insetBy(dx: -outset, dy: -outset)

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.setFrame(frame, display: true)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = .statusBar
        win.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        win.isReleasedWhenClosed = false

        let view = ScrollBorderOverlayView(frame: NSRect(origin: .zero, size: frame.size))
        view.outset = outset
        win.contentView = view
        win.orderFrontRegardless()

        borderWindow = win
        borderView = view
    }

    private func buildPreviewPanel(for target: ScrollCaptureTarget) {
        let placement = HUDPlacement.placeScrollPreviewPanel(
            captureGlobalRect: target.appKitGlobalRect,
            display: target.display,
            layout: target.layout
        )

        let shadowPad: CGFloat = 18
        let paddedFrame = placement.frame.insetBy(dx: -shadowPad, dy: -shadowPad)

        let panel = NSPanel(
            contentRect: paddedFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // Rendered cleanly by HUDGlassContainerView
        panel.level = .floating
        // ONLY the explicit titlebar drag handle moves the panel — NEVER `isMovableByWindowBackground = true`!
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isReleasedWhenClosed = false

        let host = NSView(frame: NSRect(origin: .zero, size: paddedFrame.size))
        host.wantsLayer = true
        host.layer?.masksToBounds = false

        let contentPanel = ScrollPreviewPanelView(blendingMode: .behindWindow)
        contentPanel.frame = NSRect(origin: CGPoint(x: shadowPad, y: shadowPad), size: placement.frame.size)
        contentPanel.autoresizingMask = [.width, .height]

        contentPanel.onToggleAutoScroll = { [weak self] in self?.toggleAutoScroll() }
        contentPanel.onUndo = { [weak self] in self?.tapUndo() }
        contentPanel.onReset = { [weak self] in self?.tapReset() }
        contentPanel.onCancel = { [weak self] in self?.tapCancel() }
        contentPanel.onSave = { [weak self] in self?.tapSave() }
        contentPanel.onCopy = { [weak self] in self?.tapCopy() }
        contentPanel.onPanelMoved = { [weak self] in self?.checkPanelOcclusionAfterMove() }

        host.addSubview(contentPanel)
        panel.contentView = host
        panel.orderFrontRegardless()

        previewPanel = panel
        previewView = contentPanel
    }

    private func currentPanelVisibleFrame() -> CGRect? {
        guard let winFrame = previewPanel?.frame else { return nil }
        return winFrame.insetBy(dx: 18, dy: 18)
    }

    private func checkPanelOcclusionAfterMove() {
        guard isActive, let target else { return }
        if autoScrollEngine.isRunning {
            let anchor = HUDPlacement.safeScrollAnchorAppKitPoint(
                captureAppKitRect: target.appKitGlobalRect,
                panelFrame: currentPanelVisibleFrame()
            )
            if anchor == nil {
                autoScrollEngine.stop(reason: .targetOccluded)
            }
        }
    }

    // MARK: - Stitch & Stream Callbacks (Strictly Gated by sessionID + editRevision)

    private func handleStitchOutcome(_ report: StitchPipelineWorker.StitchOutcomeReport) {
        let currentRev = revisionBox.current
        guard isActive, report.sessionID == activeSessionID, report.editRevision == currentRev else {
            return
        }

        switch report.outcome {
        case .initialized(let w, let h):
            hasInitializedFirstFrame = true
            autoScrollEngine.markInitialFrameReady(widthPx: w, heightPx: h, frameID: report.frameID)
            previewView?.setControlsReady(true)
            previewView?.setMetrics(width: w, height: h, segments: 0, canUndo: false)
            previewView?.setStatus(
                text: "已就绪 · 请从起点向下滚动（或点自动滚动）",
                color: HUDStyle.mint,
                symbolName: "arrow.down.circle"
            )
            borderView?.borderColor = HUDStyle.mint

        case .stitched(_, let totalH, let segs, _, _):
            lastAutoScrollNoResponse = false
            autoScrollEngine.handleFrameOutcome(
                report.outcome,
                frameID: report.frameID,
                frameTimestamp: report.frameTimestamp
            )
            previewView?.setMetrics(width: report.width, height: totalH, segments: segs, canUndo: report.canUndo)
            let msg: String
            if autoScrollEngine.isRunning {
                msg = "自动滚动 · \(segs) 段（移动鼠标或按 Esc 暂停）"
            } else if report.hasStaticSidebar {
                msg = "已拼 \(segs) 段 · 检测到固定侧栏（建议仅框选正文）"
            } else {
                msg = "拼接中 · 已捕获 \(segs) 段"
            }
            previewView?.setStatus(text: msg, color: HUDStyle.mint, symbolName: "checkmark.circle")
            borderView?.borderColor = HUDStyle.mint

        case .noMotion:
            autoScrollEngine.handleFrameOutcome(
                report.outcome,
                frameID: report.frameID,
                frameTimestamp: report.frameTimestamp
            )

        case .scrolledBack:
            autoScrollEngine.handleFrameOutcome(
                report.outcome,
                frameID: report.frameID,
                frameTimestamp: report.frameTimestamp
            )
            if !autoScrollEngine.isRunning {
                previewView?.setStatus(
                    text: "检测到回滚，请继续向下滚动超出已拼位置",
                    color: HUDStyle.slateBlue,
                    symbolName: "arrow.uturn.down"
                )
                borderView?.borderColor = HUDStyle.slateBlue
            }

        case .ambiguous:
            autoScrollEngine.handleFrameOutcome(
                report.outcome,
                frameID: report.frameID,
                frameTimestamp: report.frameTimestamp
            )
            previewView?.setStatus(
                text: "画面周期重复度过高，请带上有区别的内容或缩小选区",
                color: HUDStyle.amber,
                symbolName: "exclamationmark.triangle"
            )
            borderView?.borderColor = HUDStyle.amber

        case .needsSlowerScroll:
            autoScrollEngine.handleFrameOutcome(
                report.outcome,
                frameID: report.frameID,
                frameTimestamp: report.frameTimestamp
            )
            previewView?.setStatus(
                text: "滚动稍快或缺少重叠，请略微回滚到衔接线",
                color: HUDStyle.amber,
                symbolName: "tortoise"
            )
            borderView?.borderColor = HUDStyle.amber

        case .reachedLimit:
            autoScrollEngine.handleFrameOutcome(
                report.outcome,
                frameID: report.frameID,
                frameTimestamp: report.frameTimestamp
            )
            let reasonText = (report.limitReason == .maxTotalHeight)
                ? "已达最大拼接高度上限，可立即复制或保存"
                : "已达安全内存上限，已保留完整已拼结果"
            previewView?.setStatus(text: reasonText, color: HUDStyle.amber, symbolName: "exclamationmark.shield")
            borderView?.borderColor = HUDStyle.amber

        case .dimensionMismatch, .invalidFrame:
            autoScrollEngine.handleFrameOutcome(
                report.outcome,
                frameID: report.frameID,
                frameTimestamp: report.frameTimestamp
            )
        }
    }

    private func handlePreviewTiles(_ update: StitchPipelineWorker.PreviewTileUpdate) {
        let currentRev = revisionBox.current
        guard isActive, update.sessionID == activeSessionID, update.editRevision == currentRev else {
            return
        }
        previewView?.updateTiles(
            update.tiles,
            width: update.width,
            height: update.totalHeight,
            segments: update.segmentCount,
            canUndo: update.canUndo
        )
    }

    private func handleStreamStopped(sessionID: UInt64, reason: RegionStreamCapturer.StreamStopReason) {
        guard isActive, sessionID == activeSessionID else { return }
        autoScrollEngine.stop(reason: .systemInterrupted)
        previewView?.setAutoScrollRunning(false)

        let msg: String
        switch reason {
        case .systemStopped(let detail): msg = detail
        case .displayUnavailable: msg = "目标显示器不可用，采集已停止"
        case .startFailed(let detail): msg = detail
        }
        previewView?.setStatus(text: msg, color: HUDStyle.danger, symbolName: "exclamationmark.octagon")
        borderView?.borderColor = HUDStyle.danger
    }

    // MARK: - Auto-Scroll Controls

    private func toggleAutoScroll() {
        guard isActive, hasInitializedFirstFrame, let target else { return }
        if autoScrollEngine.isRunning {
            autoScrollEngine.stop(reason: .userStopped)
            return
        }

        let currentSession = activeSessionID
        let currentWorker = worker
        let currentCapturer = streamCapturer

        let ctx = AutoScrollEngine.TargetContext(
            captureAppKitRect: target.appKitGlobalRect,
            layout: target.layout,
            expectedWindowID: target.windowCandidate?.windowID,
            expectedPID: target.windowCandidate?.processID ?? target.priorFrontmostPID,
            panelFrameProvider: { [weak self] in self?.currentPanelVisibleFrame() },
            isStitcherBusyProvider: { [weak currentWorker] in currentWorker?.busyNow ?? false },
            onRequestFreshFrame: { [weak self, weak currentCapturer, weak currentWorker] in
                Task { [weak self, weak currentCapturer, weak currentWorker] in
                    guard let frame = await currentCapturer?.captureSingleFreshFrame() else { return }
                    await MainActor.run {
                        guard let self, self.isActive, self.activeSessionID == currentSession else { return }
                        let revBox = self.revisionBox
                        currentWorker?.submitFrame(
                            frame,
                            editRevisionProvider: { revBox.current },
                            onOutcome: { [weak self] report in
                                Task { @MainActor [weak self] in self?.handleStitchOutcome(report) }
                            },
                            onPreviewTiles: { [weak self] tiles in
                                Task { @MainActor [weak self] in self?.handlePreviewTiles(tiles) }
                            }
                        )
                    }
                }
            }
        )

        // If prior pixel attempt returned noResponseFromTarget on verified target, explicit second click retries once with -1 line unit.
        let retryLine = lastAutoScrollNoResponse
        lastAutoScrollNoResponse = false

        let started = autoScrollEngine.start(
            context: ctx,
            escapeHotkeyRegistered: escapeHotkeyRegistered,
            retryWithLineUnit: retryLine
        )
        previewView?.setAutoScrollRunning(started)
        if started {
            previewView?.setStatus(
                text: "自动滚动已启动（移动鼠标或按 Esc 暂停）",
                color: HUDStyle.mint,
                symbolName: "play.circle"
            )
        }
    }

    private func handleAutoScrollStopped(_ reason: AutoScrollStateMachine.StopReason) {
        previewView?.setAutoScrollRunning(false)
        lastAutoScrollNoResponse = (reason == .noResponseFromTarget)

        let color: NSColor
        let symbol: String
        switch reason {
        case .reachedBottomConfirmed, .noMoreContentTentative, .alreadyAtBottom:
            color = HUDStyle.mint
            symbol = "checkmark.circle"
        case .userStopped, .userMouseMoved, .userMouseClicked, .userManualScroll, .userModifierKey, .userEscapeKey:
            color = HUDStyle.slateBlue
            symbol = "pause.circle"
        default:
            color = HUDStyle.amber
            symbol = "exclamationmark.triangle"
        }
        previewView?.setStatus(text: reason.userFacingStatus, color: color, symbolName: symbol)
    }

    private func handleAutoScrollPermissionsMissing(axMissing: Bool, postMissing: Bool) {
        // Pause stream capture while Settings opens so Settings window is never stitched into the capture!
        previewView?.setAutoScrollRunning(false)
        previewView?.setStatus(
            text: "缺少自动滚动权限，授权返回后请再次点击启动",
            color: HUDStyle.amber,
            symbolName: "lock.shield"
        )
        PermissionHelper.showAutoScrollPermissionGuide(
            accessibilityMissing: axMissing,
            postEventMissing: postMissing
        )
    }

    // MARK: - Undo, Reset & Export (Session-Gated & Retryable)

    private func tapUndo() {
        guard isActive, !isFinalizingExport, let activeWorker = worker else { return }
        autoScrollEngine.stop(reason: nil)
        previewView?.setAutoScrollRunning(false)

        let nextRev = bumpEditRevision()
        let sid = activeSessionID
        activeWorker.undoLastSegment(editRevision: nextRev) { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.activeSessionID == sid else { return }
                guard let update else { return }
                self.previewView?.updateTiles(
                    update.tiles,
                    width: update.width,
                    height: update.totalHeight,
                    segments: update.segmentCount,
                    canUndo: update.canUndo
                )
                self.previewView?.setStatus(
                    text: "已撤销上段 · 请回滚到上段衔接或直接复制",
                    color: HUDStyle.slateBlue,
                    symbolName: "arrow.uturn.backward"
                )
            }
        }
    }

    private func tapReset() {
        guard isActive, !isFinalizingExport, let activeWorker = worker, let capturer = streamCapturer else { return }
        autoScrollEngine.stop(reason: nil)
        previewView?.setAutoScrollRunning(false)

        let sid = activeSessionID
        _ = bumpEditRevision()
        hasInitializedFirstFrame = false
        previewView?.resetPreviewState()
        previewView?.setControlsReady(false)
        previewView?.setStatus(text: "正在重置并重新捕获首帧...", color: HUDStyle.slateBlue, symbolName: "arrow.counterclockwise")

        activeWorker.reset { [weak self, weak activeWorker, weak capturer] in
            Task { [weak self, weak activeWorker, weak capturer] in
                guard let frame = await capturer?.captureSingleFreshFrame() else {
                    await MainActor.run {
                        guard let self, self.isActive, self.activeSessionID == sid else { return }
                        self.previewView?.setStatus(text: "重置首帧捕获失败，请检查画面权限", color: HUDStyle.danger, symbolName: "exclamationmark.triangle")
                    }
                    return
                }
                await MainActor.run {
                    guard let self, self.isActive, self.activeSessionID == sid else { return }
                    let revBox = self.revisionBox
                    activeWorker?.submitFrame(
                        frame,
                        editRevisionProvider: { revBox.current },
                        onOutcome: { [weak self] report in
                            Task { @MainActor [weak self] in self?.handleStitchOutcome(report) }
                        },
                        onPreviewTiles: { [weak self] tiles in
                            Task { @MainActor [weak self] in self?.handlePreviewTiles(tiles) }
                        }
                    )
                }
            }
        }
    }

    private func tapCancel() {
        stop(notifyEnd: true)
    }

    private func tapCopy() {
        exportFinal(saveToDisk: false)
    }

    private func tapSave() {
        exportFinal(saveToDisk: true)
    }

    private func exportFinal(saveToDisk: Bool) {
        guard isActive, hasInitializedFirstFrame, !isFinalizingExport,
              let target, let activeWorker = worker else {
            return
        }

        // Single-commit finalize lock: prevents double-copy or Enter+Click races!
        isFinalizingExport = true
        autoScrollEngine.beginFinishing()
        previewView?.setAutoScrollRunning(false)
        previewView?.setControlsReady(false)
        previewView?.setStatus(text: "正在合成最终长图...", color: HUDStyle.mint, symbolName: "sparkles")

        let sid = activeSessionID
        let scale = target.display.backingScaleFactor
        let targetDisplayID = target.display.displayID
        let prefs = PreferencesStore.shared
        let dirStatus = prefs.resolveSaveDirectory()
        let format = prefs.exportFormat
        let preserveDPI = prefs.preserveRetinaDPI

        activeWorker.composeFinalImage { [weak self] composed in
            // NEVER fall back to stale fallbackInitialImage on compose failure!
            guard let finalImage = composed else {
                Task { @MainActor [weak self] in
                    guard let self, self.isActive, self.activeSessionID == sid else { return }
                    self.isFinalizingExport = false
                    self.previewView?.setControlsReady(true)
                    self.previewView?.setStatus(
                        text: "长图合成失败，请重试或撤销后保存",
                        color: HUDStyle.danger,
                        symbolName: "exclamationmark.triangle"
                    )
                }
                return
            }

            // Encode & write completely off the MainActor!
            Task.detached(priority: .userInitiated) {
                do {
                    if saveToDisk {
                        let url = try ImageExporter.save(
                            image: finalImage,
                            toDirectory: dirStatus.url,
                            isLongScreenshot: true,
                            format: format,
                            backingScaleFactor: scale,
                            preserveRetinaDPI: preserveDPI,
                            createDirectoryIfMissing: dirStatus.isDefaultDesktop
                        )
                        await MainActor.run { [weak self] in
                            guard let self, self.isActive, self.activeSessionID == sid else { return }
                            self.stop(notifyEnd: false)
                            self.onExportSucceeded?(sid)
                            ToastHUD.shared.show(
                                message: "长图已保存：\(url.lastPathComponent)",
                                targetDisplayID: targetDisplayID,
                                isSuccess: true
                            )
                        }
                    } else {
                        let payload = try ImageExporter.preparePasteboardPayload(
                            image: finalImage,
                            backingScaleFactor: scale,
                            preserveRetinaDPI: preserveDPI
                        )
                        await MainActor.run { [weak self] in
                            guard let self, self.isActive, self.activeSessionID == sid else { return }
                            let ok = ImageExporter.writeToPasteboard(payload)
                            if ok {
                                self.stop(notifyEnd: false)
                                self.onExportSucceeded?(sid)
                                ToastHUD.shared.show(
                                    message: "长图已复制到剪贴板（\(payload.pixelWidth) × \(payload.pixelHeight) px）",
                                    targetDisplayID: targetDisplayID,
                                    isSuccess: true
                                )
                            } else {
                                // Preserve session so user can retry or Save instead!
                                self.isFinalizingExport = false
                                self.previewView?.setControlsReady(true)
                                self.previewView?.setStatus(
                                    text: "写入剪贴板失败，已保留结果，请重试或改为保存",
                                    color: HUDStyle.danger,
                                    symbolName: "exclamationmark.triangle"
                                )
                            }
                        }
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, self.isActive, self.activeSessionID == sid else { return }
                        // Preserve session on write failure so user never loses a long stitched capture!
                        self.isFinalizingExport = false
                        self.previewView?.setControlsReady(true)
                        self.previewView?.setStatus(
                            text: "导出失败：\(error.localizedDescription)（已保留结果）",
                            color: HUDStyle.danger,
                            symbolName: "exclamationmark.triangle"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Keyboard Monitors (First Esc pauses AutoScroll; local shortcuts only when PureSnip panel is key)

    private func installKeyMonitors() {
        removeKeyMonitors()
        escapeHotkeyRegistered = hotKeyManager?.registerTemporaryEscape { [weak self] in
            self?.handleEscapeInterrupt()
        } ?? false

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isActive else { return event }
            let relevantFlags = event.modifierFlags.intersection([.command, .shift, .option, .control])

            if event.keyCode == 53 {
                self.handleEscapeInterrupt()
                return nil
            }
            if (event.keyCode == 36 || event.keyCode == 76) && relevantFlags.isEmpty {
                // Only fires when PureSnip's own panel is focused (never intercepts external chat windows!)
                if self.previewPanel?.isKeyWindow == true {
                    self.tapCopy()
                    return nil
                }
            }
            if relevantFlags == .command {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "c": self.tapCopy(); return nil
                case "s": self.tapSave(); return nil
                case "z": self.tapUndo(); return nil
                default: break
                }
            }
            return event
        }
    }

    private func handleEscapeInterrupt() {
        guard isActive else { return }
        // First Esc pauses active AutoScroll while keeping all stitched progress!
        if autoScrollEngine.handleEscapeKey() {
            previewView?.setAutoScrollRunning(false)
            return
        }
        tapCancel()
    }

    private func removeKeyMonitors() {
        hotKeyManager?.unregisterTemporaryEscape()
        escapeHotkeyRegistered = false
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    // MARK: - Revision Helpers

    private func setEditRevision(_ rev: UInt64) {
        revisionBox.set(rev)
    }

    @discardableResult
    private func bumpEditRevision() -> UInt64 {
        revisionBox.bump()
    }
}
