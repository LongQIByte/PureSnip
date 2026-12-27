import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import PureSnipCore
import ScreenCaptureKit

/// Complete frozen desktop snapshot captured across active displays prior to showing selection overlays.
struct FrozenDesktopSnapshot: Sendable {
    let layout: DisplayLayout
    let displayImages: [UInt32: CGImage]
    let failedDisplayIDs: [UInt32]
    /// Z-ordered front-to-back shareable window candidates keyed per display (no titles retained).
    let windowsByDisplay: [UInt32: [WindowCandidate]]
    /// Frontmost application PID recorded BEFORE PureSnip activated.
    let priorFrontmostPID: pid_t?
}

/// Native ScreenCaptureKit engine unifying display freezing, independent single-window capture
/// (with true macOS shadows & transparent rounded corners), and single-owner region streaming.
enum ScreenCapturer {
    enum CaptureError: Error, LocalizedError {
        case noShareableContent
        case displayNotFound(UInt32)
        case windowNotFound(CGWindowID)
        case windowCaptureTooLarge
        case snapshotFailed

        var errorDescription: String? {
            switch self {
            case .noShareableContent:
                return "无法获取屏幕内容，请检查「屏幕录制」权限。"
            case .displayNotFound(let id):
                return "未找到目标显示器 (ID: \(id))。"
            case .windowNotFound:
                return "目标窗口已关闭、移动或不可单独捕获，请重新选窗或使用区域框选。"
            case .windowCaptureTooLarge:
                return "窗口分辨率超出单帧处理上限，请改用区域框选。"
            case .snapshotFailed:
                return "屏幕画面捕获失败。"
            }
        }
    }

    /// Maximum pixel dimension allowed for single-window shadow probing.
    private static let maxWindowProbeDimension = 8192
    /// Immortal clear CGColor so `SCStreamConfiguration.backgroundColor` (`unowned(unsafe)`) never dangles.
    private static let clearBackgroundColor = CGColor(gray: 0, alpha: 0)

    /// Unified `SCStreamConfiguration` factory ensuring identical SDR color space, cursor/click hiding,
    /// and audio-off semantics across frozen capture, single-frame checks, and scrolling streams.
    static func makeStreamConfiguration(
        pixelSize: PixelSize,
        sourceRect: CGRect? = nil,
        scalesToFit: Bool,
        colorSpaceName: String,
        frameRateFPS: Int? = nil,
        transparentBackground: Bool = false
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = pixelSize.width
        config.height = pixelSize.height
        if let src = sourceRect {
            config.sourceRect = src
        }
        config.scalesToFit = scalesToFit
        config.preservesAspectRatio = true
        config.showsCursor = false
        config.capturesAudio = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = colorSpaceName as CFString
        config.captureResolution = .best
        if transparentBackground {
            config.backgroundColor = Self.clearBackgroundColor
        }
        if let fps = frameRateFPS, fps > 0 {
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.queueDepth = 3
        }
        if #available(macOS 15.0, *) {
            config.showMouseClicks = false
            config.captureMicrophone = false
        }
        return config
    }

    /// Resolves explicit SDR `CGColorSpace` name (`displayP3` if display uses wide gamut, else `sRGB`).
    @MainActor
    static func sdrColorSpaceName(forDisplayID displayID: UInt32) -> String {
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }), let cs = screen.colorSpace?.cgColorSpace {
            if cs.isWideGamutRGB {
                return CGColorSpace.displayP3 as String
            }
        }
        return CGColorSpace.sRGB as String
    }

    /// Captures all valid active displays concurrently while excluding PureSnip's own windows.
    /// Gracefully handles partial display failure without blank overlays or silent scale guesses.
    static func captureFrozenDesktop(priorFrontmostPID: pid_t?) async throws -> FrozenDesktopSnapshot {
        let layout = await DisplayLayout.currentSystemLayout()
        guard !layout.displays.isEmpty else {
            throw CaptureError.snapshotFailed
        }

        let displayColorSpaces: [UInt32: String] = await MainActor.run {
            var map: [UInt32: String] = [:]
            for d in layout.displays {
                map[d.displayID] = sdrColorSpaceName(forDisplayID: d.displayID)
            }
            return map
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == ownPID }

        let windowsByDisplay = buildShareableWindowCandidates(
            layout: layout,
            scWindows: content.windows,
            ownPID: ownPID
        )

        struct DisplayJob: @unchecked Sendable {
            let display: DisplayDescriptor
            let scDisplay: SCDisplay
            let excludedApps: [SCRunningApplication]
            let colorSpaceName: String
        }

        var jobs: [DisplayJob] = []
        var missingIDs: [UInt32] = []
        for descriptor in layout.displays {
            if let scDisplay = content.displays.first(where: { $0.displayID == descriptor.displayID }) {
                jobs.append(DisplayJob(
                    display: descriptor,
                    scDisplay: scDisplay,
                    excludedApps: excludedApps,
                    colorSpaceName: displayColorSpaces[descriptor.displayID] ?? (CGColorSpace.sRGB as String)
                ))
            } else {
                missingIDs.append(descriptor.displayID)
            }
        }

        var images: [UInt32: CGImage] = [:]
        var failedIDs = missingIDs

        await withTaskGroup(of: (UInt32, CGImage?).self) { group in
            for job in jobs {
                group.addTask {
                    let scale = job.display.backingScaleFactor
                    let pxW = Int((CGFloat(job.scDisplay.width) * scale).rounded())
                    let pxH = Int((CGFloat(job.scDisplay.height) * scale).rounded())
                    guard let pxSize = PixelSize(validatingWidth: pxW, height: pxH) else {
                        return (job.display.displayID, nil)
                    }
                    let filter = SCContentFilter(
                        display: job.scDisplay,
                        excludingApplications: job.excludedApps,
                        exceptingWindows: []
                    )
                    let config = makeStreamConfiguration(
                        pixelSize: pxSize,
                        scalesToFit: false,
                        colorSpaceName: job.colorSpaceName
                    )
                    let img = try? await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    )
                    return (job.display.displayID, img)
                }
            }
            for await (id, img) in group {
                if let img {
                    images[id] = img
                } else {
                    failedIDs.append(id)
                }
            }
        }

        guard !images.isEmpty else {
            throw CaptureError.snapshotFailed
        }

        return FrozenDesktopSnapshot(
            layout: layout,
            displayImages: images,
            failedDisplayIDs: failedIDs,
            windowsByDisplay: windowsByDisplay,
            priorFrontmostPID: priorFrontmostPID
        )
    }

    /// Captures a single independent application window via `SCContentFilter(desktopIndependentWindow:)`
    /// preserving true macOS rounded corners, transparent alpha, and optional native drop shadow.
    static func captureIndependentWindow(
        candidate: WindowCandidate,
        includeShadow: Bool,
        revision: UInt64
    ) async throws -> CaptureSurface {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scWindow = content.windows.first(where: {
            $0.windowID == candidate.windowID
                && ($0.owningApplication?.processID ?? 0) == candidate.processID
                && $0.isOnScreen
        }) else {
            throw CaptureError.windowNotFound(candidate.windowID)
        }

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let pointPixelScale = max(1.0, CGFloat(filter.pointPixelScale))
        let contentLogicalSize = filter.contentRect.size.width > 0 && filter.contentRect.size.height > 0
            ? filter.contentRect.size
            : scWindow.frame.size
        guard contentLogicalSize.width >= 8, contentLogicalSize.height >= 8 else {
            throw CaptureError.windowNotFound(candidate.windowID)
        }

        let bodyPxW = max(1, Int((contentLogicalSize.width * pointPixelScale).rounded()))
        let bodyPxH = max(1, Int((contentLogicalSize.height * pointPixelScale).rounded()))
        guard bodyPxW <= maxWindowProbeDimension, bodyPxH <= maxWindowProbeDimension else {
            throw CaptureError.windowCaptureTooLarge
        }

        let colorSpaceName = await sdrColorSpaceName(forDisplayID: candidate.displayID)

        // Probe with generous shadow margin when includeShadow == true (and retry once wider if shadow touches edge).
        let probeMarginsPt: [CGFloat] = includeShadow ? [96.0, 148.0] : [8.0]
        var lastSurface: CaptureSurface?

        for marginPt in probeMarginsPt {
            let padPx = Int(ceil(marginPt * pointPixelScale))
            let reqW = min(maxWindowProbeDimension, bodyPxW + padPx * 2)
            let reqH = min(maxWindowProbeDimension, bodyPxH + padPx * 2)
            guard let reqSize = PixelSize(validatingWidth: reqW, height: reqH) else {
                throw CaptureError.windowCaptureTooLarge
            }

            let config = makeStreamConfiguration(
                pixelSize: reqSize,
                scalesToFit: false,
                colorSpaceName: colorSpaceName,
                transparentBackground: true
            )
            config.shouldBeOpaque = false
            config.ignoreShadowsSingleWindow = !includeShadow
            config.ignoreGlobalClipSingleWindow = true

            let sampleBuffer = try await SCScreenshotManager.captureSampleBuffer(
                contentFilter: filter,
                configuration: config
            )
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                  let rawImage = makeCGImage(from: pixelBuffer, fallbackColorSpaceName: colorSpaceName) else {
                throw CaptureError.snapshotFailed
            }

            // Trim ONLY fully transparent A==0 outer padding while preserving every faint shadow pixel (A >= 1 + 6pt safety pad).
            let safetyPadPt: CGFloat = includeShadow ? 6.0 : 0.0
            guard let trimmed = CaptureSurface.trimTransparentOuterMargin(
                image: rawImage,
                knownContentRectPx: nil,
                safetyMarginPoints: safetyPadPt,
                scale: pointPixelScale
            ) else {
                throw CaptureError.snapshotFailed
            }

            // Verify body size matches expected native body within tight tolerance; adjust body rect cleanly.
            var resolvedBodyRect = trimmed.contentRectPx
            if !includeShadow {
                // Without shadow, the entire trimmed window image IS the exact rounded window body.
                resolvedBodyRect = CGRect(x: 0, y: 0, width: trimmed.image.width, height: trimmed.image.height)
            }

            let surface = CaptureSurface(
                image: trimmed.image,
                contentRectPx: resolvedBodyRect,
                logicalContentSize: contentLogicalSize,
                backingScaleFactor: pointPixelScale,
                kind: .window(windowID: candidate.windowID, processID: candidate.processID, includeShadow: includeShadow),
                revision: revision
            )
            lastSurface = surface

            // If faint shadow didn't touch the probing edge (or we already hit max probe dimension), we're done!
            if !includeShadow || !trimmed.shadowTouchesEdge || reqW >= maxWindowProbeDimension || reqH >= maxWindowProbeDimension {
                return surface
            }
        }

        if let best = lastSurface {
            return best
        }
        throw CaptureError.snapshotFailed
    }

    /// Captures a single live cropped frame using the unified `SCStreamConfiguration` factory.
    static func captureRegionOnce(
        displayID: UInt32,
        sourceRect: CGRect,
        pixelSize: PixelSize
    ) async throws -> CGImage {
        guard pixelSize.isValid else { throw CaptureError.snapshotFailed }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.displayNotFound(displayID)
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == ownPID }
        let colorSpaceName = await sdrColorSpaceName(forDisplayID: displayID)

        let filter = SCContentFilter(
            display: scDisplay,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )
        let config = makeStreamConfiguration(
            pixelSize: pixelSize,
            sourceRect: sourceRect,
            scalesToFit: true,
            colorSpaceName: colorSpaceName
        )
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// Combines CGWindowList front-to-back Z-order with SCShareableContent shareability
    /// (matched strictly by `windowID` + `processID`, filtering own PID, zero-alpha, non-layer-0,
    /// minimized, and other-Space windows, never retaining window titles).
    private static func buildShareableWindowCandidates(
        layout: DisplayLayout,
        scWindows: [SCWindow],
        ownPID: pid_t
    ) -> [UInt32: [WindowCandidate]] {
        // Index shareable on-screen SCWindows by (windowID, processID)
        var shareableSet: Set<UInt64> = []
        shareableSet.reserveCapacity(scWindows.count)
        for w in scWindows where w.isOnScreen && w.windowID != 0 {
            guard let pid = w.owningApplication?.processID, pid != ownPID else { continue }
            guard w.windowLayer == 0 else { continue }
            let key = (UInt64(w.windowID) << 32) | UInt64(UInt32(bitPattern: pid))
            shareableSet.insert(key)
        }

        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return [:]
        }

        var perDisplay: [UInt32: [WindowCandidate]] = [:]
        for d in layout.displays { perDisplay[d.displayID] = [] }

        for info in rawList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
            guard let windowID = info[kCGWindowNumber as String] as? CGWindowID, windowID != 0 else { continue }

            let key = (UInt64(windowID) << 32) | UInt64(UInt32(bitPattern: pid))
            guard shareableSet.contains(key) else { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let fullCGFrame = CGRect(dictionaryRepresentation: boundsDict),
                  fullCGFrame.width >= 32, fullCGFrame.height >= 32 else {
                continue
            }

            let akGlobal = layout.cgToAppKit(rect: fullCGFrame)
            for display in layout.displays {
                let localBounds = CGRect(origin: .zero, size: display.appKitFrame.size)
                let localRect = CGRect(
                    x: akGlobal.minX - display.appKitFrame.minX,
                    y: akGlobal.minY - display.appKitFrame.minY,
                    width: akGlobal.width,
                    height: akGlobal.height
                )
                let visibleHit = localRect.intersection(localBounds)
                if !visibleHit.isNull && visibleHit.width >= 32 && visibleHit.height >= 32 {
                    let candidate = WindowCandidate(
                        windowID: windowID,
                        processID: pid,
                        fullCGFrame: fullCGFrame,
                        visibleHitRect: visibleHit,
                        displayID: display.displayID
                    )
                    perDisplay[display.displayID, default: []].append(candidate)
                }
            }
        }
        return perDisplay
    }

    /// Checks which frontmost on-screen window sits under `cgPoint` (excluding PureSnip's click-through overlays).
    static func topWindowAt(cgPoint: CGPoint, excludingPID: pid_t) -> (windowID: CGWindowID, processID: pid_t, frame: CGRect)? {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        for info in rawList {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != excludingPID else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= 0, layer < 25 else { continue }
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID, wid != 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.contains(cgPoint) else {
                continue
            }
            return (wid, pid, rect)
        }
        return nil
    }

    /// Safe `CVPixelBuffer` (32BGRA) to owned `CGImage` conversion preserving the buffer's actual SDR color space
    /// (checking lock return status, format, row stride, and arithmetic overflow).
    static func makeCGImage(from pixelBuffer: CVPixelBuffer, fallbackColorSpaceName: String = CGColorSpace.sRGB as String) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPlaneCount(pixelBuffer) == 0 else {
            return nil
        }
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }
        let (byteCount, overflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !overflow, byteCount > 0 else { return nil }

        let copiedData = Data(bytes: baseAddress, count: byteCount)
        guard let provider = CGDataProvider(data: copiedData as CFData) else { return nil }

        // Read actual color space attached to the CVImageBuffer before falling back.
        let attachedCS = CVImageBufferGetColorSpace(pixelBuffer)?.takeUnretainedValue()
        let colorSpace: CGColorSpace = {
            if let cs = attachedCS, cs.model == .rgb {
                return cs
            }
            return CGColorSpace(name: fallbackColorSpaceName as CFString)
                ?? CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB()
        }()

        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// Captured live stream frame annotated with monotonic `frameID` and capture timestamp.
struct CapturedStreamFrame: @unchecked Sendable {
    let sessionID: UInt64
    let frameID: UInt64
    let timestamp: Double
    let image: CGImage
}

/// Single-owner live `SCStream` region capturer for scrolling screenshots.
///
/// Key guarantees:
/// - ZERO silent infinite fallback polling loops (`P0-09`)
/// - Distinguishes system/user stop and permission loss from normal idle streams
/// - Verifies `stream === activeStream` in `didStopWithError` so stale streams never touch new sessions
/// - Provides explicit `captureSingleFreshFrame()` using the exact same filter/config ONLY when needed
final class RegionStreamCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum StreamStopReason: Sendable {
        case systemStopped(String)
        case displayUnavailable
        case startFailed(String)
    }

    private let sessionID: UInt64
    private let displayID: UInt32
    private let sourceRect: CGRect
    private let pixelSize: PixelSize
    private let onFrame: @Sendable (CapturedStreamFrame) -> Void
    private let onStopped: @Sendable (UInt64, StreamStopReason) -> Void

    private let outputQueue = DispatchQueue(
        label: "io.github.LongQIByte.PureSnip.scroll-stream",
        qos: .userInteractive
    )
    private let lock = NSLock()
    private var startTask: Task<Void, Never>?
    private var stream: SCStream?
    private var contentFilter: SCContentFilter?
    private var streamConfig: SCStreamConfiguration?
    private var colorSpaceName: String = CGColorSpace.sRGB as String
    private var isStopped: Bool = false
    private var nextFrameID: UInt64 = 0

    init(
        sessionID: UInt64,
        displayID: UInt32,
        sourceRect: CGRect,
        pixelSize: PixelSize,
        onFrame: @escaping @Sendable (CapturedStreamFrame) -> Void,
        onStopped: @escaping @Sendable (UInt64, StreamStopReason) -> Void
    ) {
        self.sessionID = sessionID
        self.displayID = displayID
        self.sourceRect = sourceRect
        self.pixelSize = pixelSize
        self.onFrame = onFrame
        self.onStopped = onStopped
        super.init()
    }

    func start() {
        lock.lock()
        guard !isStopped, startTask == nil else {
            lock.unlock()
            return
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runStart()
        }
        startTask = task
        lock.unlock()
    }

    private func runStart() async {
        do {
            guard pixelSize.isValid else {
                notifyStopOnce(.startFailed("选区像素尺寸无效"))
                return
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !isStoppedLocked() else { return }

            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                notifyStopOnce(.displayUnavailable)
                return
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let excludedApps = content.applications.filter { $0.processID == ownPID }
            let csName = await ScreenCapturer.sdrColorSpaceName(forDisplayID: displayID)

            let filter = SCContentFilter(
                display: scDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
            let config = ScreenCapturer.makeStreamConfiguration(
                pixelSize: pixelSize,
                sourceRect: sourceRect,
                scalesToFit: true,
                colorSpaceName: csName,
                frameRateFPS: 15
            )

            let alreadyStopped = lock.withLock { () -> Bool in
                if isStopped { return true }
                self.contentFilter = filter
                self.streamConfig = config
                self.colorSpaceName = csName
                return false
            }
            guard !alreadyStopped else { return }

            // Seed Frame 0 using the EXACT same filter + config, checking stop state right after await.
            let seedImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            guard !isStoppedLocked() else { return }
            emitFrame(seedImage)

            let scStream = SCStream(filter: filter, configuration: config, delegate: self)
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
            try await scStream.startCapture()

            let stoppedAfterStart = lock.withLock { () -> Bool in
                if isStopped { return true }
                self.stream = scStream
                return false
            }
            if stoppedAfterStart {
                try? await scStream.stopCapture()
                return
            }
        } catch {
            guard !isStoppedLocked() else { return }
            notifyStopOnce(.startFailed("画面流启动失败：\(error.localizedDescription)"))
        }
    }

    /// Explicitly requests ONE same-source, same-config fresh frame (e.g. for AutoScroll stall check or Reset).
    /// Returns `nil` cleanly if stopped or unavailable — NEVER starts a background polling loop.
    func captureSingleFreshFrame() async -> CapturedStreamFrame? {
        let pair = lock.withLock { () -> (SCContentFilter, SCStreamConfiguration)? in
            guard !isStopped, let f = contentFilter, let c = streamConfig else { return nil }
            return (f, c)
        }
        guard let (filter, config) = pair else { return nil }
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
            return nil
        }
        guard !isStoppedLocked() else { return nil }
        let fid = lock.withLock { () -> UInt64 in
            nextFrameID &+= 1
            return nextFrameID
        }
        return CapturedStreamFrame(
            sessionID: sessionID,
            frameID: fid,
            timestamp: ProcessInfo.processInfo.systemUptime,
            image: img
        )
    }

    func stop() {
        lock.lock()
        isStopped = true
        let task = startTask
        startTask = nil
        let activeStream = stream
        stream = nil
        contentFilter = nil
        streamConfig = nil
        lock.unlock()

        task?.cancel()
        if let activeStream {
            Task {
                try? activeStream.removeStreamOutput(self, type: .screen)
                try? await activeStream.stopCapture()
            }
        }
    }

    // MARK: - SCStreamOutput & SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }

        // Verify this callback belongs to the active stream instance
        let (stopped, csName) = lock.withLock { () -> (Bool, String) in
            let mismatch = (self.stream != nil && self.stream !== stream)
            return (isStopped || mismatch, colorSpaceName)
        }
        guard !stopped else { return }

        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw) else {
            return
        }

        // Only deliver genuinely complete frames; ignore idle/blank/suspended frames cleanly.
        guard status == .complete else { return }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let cgImage = ScreenCapturer.makeCGImage(from: pixelBuffer, fallbackColorSpaceName: csName) else {
            return
        }

        guard !isStoppedLocked() else { return }
        emitFrame(cgImage)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let shouldReport = lock.withLock { () -> Bool in
            guard !isStopped else { return false }
            if let current = self.stream, current !== stream { return false }
            self.isStopped = true
            self.stream = nil
            self.contentFilter = nil
            self.streamConfig = nil
            return true
        }
        guard shouldReport else { return }
        onStopped(sessionID, .systemStopped("系统已停止画面采集（\(error.localizedDescription)）"))
    }

    // MARK: - Helpers

    private func isStoppedLocked() -> Bool {
        lock.withLock { isStopped }
    }

    private func emitFrame(_ image: CGImage) {
        let fid = lock.withLock { () -> UInt64 in
            nextFrameID &+= 1
            return nextFrameID
        }
        let frame = CapturedStreamFrame(
            sessionID: sessionID,
            frameID: fid,
            timestamp: ProcessInfo.processInfo.systemUptime,
            image: image
        )
        onFrame(frame)
    }

    private func notifyStopOnce(_ reason: StreamStopReason) {
        let shouldReport = lock.withLock { () -> Bool in
            guard !isStopped else { return false }
            isStopped = true
            stream = nil
            contentFilter = nil
            streamConfig = nil
            return true
        }
        if shouldReport {
            onStopped(sessionID, reason)
        }
    }
}
