import CoreGraphics
import Foundation

/// Industrial-grade vertical scrolling screenshot stitcher.
///
/// Key guarantees:
/// - Immutable validated configuration (rejects NaN, negative, out-of-range, and overflow budgets)
/// - Independent compact pixel strip storage (copies only newly appended rows; never retains parent `CGImage`s)
/// - Dual height + byte memory budgets enforced starting from Frame 0
/// - Lean budgeted undo with hold-until-realigned guard (static frames never auto-reappend undone segments)
/// - Source SDR color space preservation (Display P3 / sRGB preserved end-to-end)
/// - 8×16 block motion support, static sidebar masking, textured sticky header/footer detection,
///   aliasing-free coarse search, and strict multi-peak + bidirectional ambiguity rejection
/// - Chunked fixed-width preview tile rendering for crisp live previews up to 40,000+ px
public final class ScrollStitcher {
    public enum LimitReason: String, Sendable, Equatable {
        case maxTotalHeight
        case workingMemoryBudget
        case sessionMemoryBudget
    }

    public struct Configuration: Sendable, Equatable {
        public let scaleFactor: CGFloat
        public let maxTotalHeight: Int
        public let workingMemoryBudgetBytes: Int
        public let sessionMemoryBudgetBytes: Int
        public let unchangedMADThreshold: Double
        public let staticRowMADThreshold: Double
        public let maxAcceptedMAD: Double
        public let minAcceptedNCC: Double
        public let strictAcceptedMAD: Double
        public let maxShiftRatio: Double
        public let minOverlapRatio: Double
        public let minOverlapPixels: Int
        public let minShiftPixels: Int
        public let maxUndoHistory: Int

        public static var defaultWorkingMemoryBudgetBytes: Int {
            let phys = Int(min(UInt64(Int.max), ProcessInfo.processInfo.physicalMemory))
            return max(64 * 1024 * 1024, min(512 * 1024 * 1024, phys / 16))
        }

        public static var defaultSessionMemoryBudgetBytes: Int {
            let phys = Int(min(UInt64(Int.max), ProcessInfo.processInfo.physicalMemory))
            return max(192 * 1024 * 1024, min(1_536 * 1024 * 1024, phys / 6))
        }

        /// Sanitizing initializer with safe clamping for standard callers.
        public init(
            scaleFactor: CGFloat = 2.0,
            maxTotalHeight: Int = 40_000,
            workingMemoryBudgetBytes: Int = Configuration.defaultWorkingMemoryBudgetBytes,
            sessionMemoryBudgetBytes: Int = Configuration.defaultSessionMemoryBudgetBytes,
            unchangedMADThreshold: Double = 1.5,
            staticRowMADThreshold: Double = 2.5,
            maxAcceptedMAD: Double = 8.0,
            minAcceptedNCC: Double = 0.92,
            strictAcceptedMAD: Double = 2.5,
            maxShiftRatio: Double = 0.85,
            minOverlapRatio: Double = 0.12,
            minOverlapPixels: Int = 24,
            minShiftPixels: Int = 1,
            maxUndoHistory: Int = 40
        ) {
            func clampD(_ v: Double, _ lo: Double, _ hi: Double, fallback: Double) -> Double {
                guard v.isFinite else { return fallback }
                return max(lo, min(hi, v))
            }
            self.scaleFactor = scaleFactor.isFinite ? max(1.0, min(8.0, scaleFactor)) : 2.0
            self.maxTotalHeight = max(32, min(200_000, maxTotalHeight))
            self.workingMemoryBudgetBytes = max(1 * 1024 * 1024, workingMemoryBudgetBytes)
            self.sessionMemoryBudgetBytes = max(self.workingMemoryBudgetBytes, sessionMemoryBudgetBytes)
            self.unchangedMADThreshold = clampD(unchangedMADThreshold, 0.1, 20.0, fallback: 1.5)
            self.staticRowMADThreshold = clampD(staticRowMADThreshold, 0.1, 25.0, fallback: 2.5)
            self.maxAcceptedMAD = clampD(maxAcceptedMAD, 0.5, 40.0, fallback: 8.0)
            self.minAcceptedNCC = clampD(minAcceptedNCC, 0.5, 0.999, fallback: 0.92)
            self.strictAcceptedMAD = clampD(strictAcceptedMAD, 0.1, 15.0, fallback: 2.5)
            self.maxShiftRatio = clampD(maxShiftRatio, 0.10, 0.95, fallback: 0.85)
            self.minOverlapRatio = clampD(minOverlapRatio, 0.05, 0.50, fallback: 0.12)
            self.minOverlapPixels = max(8, min(2000, minOverlapPixels))
            self.minShiftPixels = max(1, min(100, minShiftPixels))
            self.maxUndoHistory = max(1, min(100, maxUndoHistory))
        }

        /// Strict failable initializer that rejects NaN, negative, or out-of-range values instead of silently clamping.
        public init?(
            validatingScaleFactor scaleFactor: CGFloat = 2.0,
            maxTotalHeight: Int = 40_000,
            workingMemoryBudgetBytes: Int = Configuration.defaultWorkingMemoryBudgetBytes,
            sessionMemoryBudgetBytes: Int = Configuration.defaultSessionMemoryBudgetBytes,
            unchangedMADThreshold: Double = 1.5,
            staticRowMADThreshold: Double = 2.5,
            maxAcceptedMAD: Double = 8.0,
            minAcceptedNCC: Double = 0.92,
            strictAcceptedMAD: Double = 2.5,
            maxShiftRatio: Double = 0.85,
            minOverlapRatio: Double = 0.12,
            minOverlapPixels: Int = 24,
            minShiftPixels: Int = 1,
            maxUndoHistory: Int = 40
        ) {
            guard scaleFactor.isFinite, scaleFactor >= 1.0, scaleFactor <= 8.0,
                  maxTotalHeight >= 32, maxTotalHeight <= 200_000,
                  workingMemoryBudgetBytes >= 1 * 1024 * 1024,
                  sessionMemoryBudgetBytes >= workingMemoryBudgetBytes,
                  unchangedMADThreshold.isFinite, unchangedMADThreshold > 0, unchangedMADThreshold <= 20.0,
                  staticRowMADThreshold.isFinite, staticRowMADThreshold > 0, staticRowMADThreshold <= 25.0,
                  maxAcceptedMAD.isFinite, maxAcceptedMAD > 0, maxAcceptedMAD <= 40.0,
                  minAcceptedNCC.isFinite, minAcceptedNCC >= 0.5, minAcceptedNCC < 1.0,
                  strictAcceptedMAD.isFinite, strictAcceptedMAD > 0, strictAcceptedMAD <= maxAcceptedMAD,
                  maxShiftRatio.isFinite, maxShiftRatio > 0.05, maxShiftRatio < 1.0,
                  minOverlapRatio.isFinite, minOverlapRatio > 0.0, minOverlapRatio <= 0.5,
                  minOverlapPixels >= 8,
                  minShiftPixels >= 1,
                  maxUndoHistory >= 1 else {
                return nil
            }
            self.scaleFactor = scaleFactor
            self.maxTotalHeight = maxTotalHeight
            self.workingMemoryBudgetBytes = workingMemoryBudgetBytes
            self.sessionMemoryBudgetBytes = sessionMemoryBudgetBytes
            self.unchangedMADThreshold = unchangedMADThreshold
            self.staticRowMADThreshold = staticRowMADThreshold
            self.maxAcceptedMAD = maxAcceptedMAD
            self.minAcceptedNCC = minAcceptedNCC
            self.strictAcceptedMAD = strictAcceptedMAD
            self.maxShiftRatio = maxShiftRatio
            self.minOverlapRatio = minOverlapRatio
            self.minOverlapPixels = minOverlapPixels
            self.minShiftPixels = minShiftPixels
            self.maxUndoHistory = maxUndoHistory
        }
    }

    public enum StitchOutcome: Sendable, Equatable {
        case initialized(width: Int, height: Int)
        case stitched(deltaY: Int, totalHeight: Int, segmentCount: Int, matchMAD: Double, matchNCC: Double)
        case noMotion
        case scrolledBack(deltaY: Int)
        case ambiguous
        case needsSlowerScroll
        case reachedLimit
        case dimensionMismatch(expectedWidth: Int, expectedHeight: Int, gotWidth: Int, gotHeight: Int)
        case invalidFrame
    }

    /// Rendered chunk of the live preview at fixed visual sharpness.
    public struct PreviewTile: @unchecked Sendable {
        public let index: Int
        public let scaledYStart: Int
        public let scaledHeight: Int
        public let image: CGImage
    }

    // MARK: - Internal Structures

    private static let coarseBandCount = 8
    private static let sidebarSliceCount = 16
    private static let rgbaBitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    /// Strictly independent compact pixel storage for a stitched slice (NEVER holds a parent `CGImage`).
    private struct OwnedPixelStrip {
        let width: Int
        /// Total stored pixel rows in `pixels`.
        let storedHeight: Int
        /// Active rows `0 ..< visibleHeight` contributing to final stitched output.
        var visibleHeight: Int
        /// Tightly packed RGBA8 (`width * 4 * storedHeight`) in `sourceColorSpace`.
        let pixels: Data

        var byteCount: Int { pixels.count }
    }

    private struct FrameData {
        let width: Int
        let height: Int
        /// Tightly packed RGBA8 in `sourceColorSpace`, top-to-bottom.
        let rgba: [UInt8]
        /// 8-bit luma (`width * height`), top-to-bottom.
        let luma: [UInt8]
        /// Precomputed `height * coarseBandCount` row means over active X `[xLeft, xRight)`.
        let coarseBands: [Float]
        let xLeft: Int
        let xRight: Int

        var byteCount: Int {
            rgba.count + luma.count + coarseBands.count * MemoryLayout<Float>.size
        }
    }

    /// Lean O(1) undo record storing indices + compact footer bytes ONLY (zero retained full-frame RGBA/luma copies!).
    private struct UndoRecord {
        let previousLastStripIndex: Int
        let previousLastStripVisibleHeight: Int
        let previousStickyTop: Int
        let previousStickyBottom: Int
        let previousHasStickyLock: Bool
        let previousFooterStrip: OwnedPixelStrip?

        var byteCount: Int {
            64 + (previousFooterStrip?.byteCount ?? 0)
        }
    }

    private struct MatchCandidate {
        let dy: Int
        let mad: Double
        let ncc: Double
        let hasTexture: Bool
        let hasVerticalTexture: Bool
        let overlap: Int
        let localizedMAD: Double
        let localizedNCC: Double
        let localizedPixelCount: Int
    }

    // MARK: - Public State

    public let configuration: Configuration

    public private(set) var frameWidth: Int = 0
    public private(set) var frameHeight: Int = 0
    public private(set) var stickyTop: Int = 0
    public private(set) var stickyBottom: Int = 0
    public private(set) var lastLimitReason: LimitReason?
    public private(set) var hasStaticSidebarDetected: Bool = false
    /// `true` right after `undoLastSegment()` until the viewport changes away from the undone position.
    public private(set) var isAwaitingRealignmentAfterUndo: Bool = false

    /// Preserved source SDR color space (Display P3 / sRGB).
    public private(set) var sourceColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private var hasStickyLock: Bool = false
    private var referenceFrame: FrameData?
    private var strips: [OwnedPixelStrip] = []
    private var footerStrip: OwnedPixelStrip?
    private var undoStack: [UndoRecord] = []
    private var cachedTotalHeight: Int = 0
    private var undoneViewportLuma: [UInt8]?
    private var staticSidebarVotes: [Int] = Array(repeating: 0, count: ScrollStitcher.sidebarSliceCount)

    public var segmentCount: Int {
        max(0, strips.count - 1)
    }

    public var canUndo: Bool {
        !undoStack.isEmpty && strips.count > 1
    }

    public var totalHeight: Int {
        cachedTotalHeight
    }

    /// Approximate total owned pixel & feature bytes currently held in working memory.
    public var workingMemoryBytesInUse: Int {
        let stripBytes = strips.reduce(0) { $0 + $1.byteCount }
        let footerBytes = footerStrip?.byteCount ?? 0
        let refBytes = referenceFrame?.byteCount ?? 0
        let undoBytes = undoStack.reduce(0) { $0 + $1.byteCount }
        let holdBytes = undoneViewportLuma?.count ?? 0
        return stripBytes + footerBytes + refBytes + undoBytes + holdBytes
    }

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    // MARK: - Public Operations

    public func reset() {
        frameWidth = 0
        frameHeight = 0
        stickyTop = 0
        stickyBottom = 0
        hasStickyLock = false
        lastLimitReason = nil
        hasStaticSidebarDetected = false
        isAwaitingRealignmentAfterUndo = false
        undoneViewportLuma = nil
        staticSidebarVotes = Array(repeating: 0, count: Self.sidebarSliceCount)
        referenceFrame = nil
        strips.removeAll()
        footerStrip = nil
        undoStack.removeAll()
        cachedTotalHeight = 0
    }

    public func clearUndoHold() {
        isAwaitingRealignmentAfterUndo = false
        undoneViewportLuma = nil
    }

    /// Releases matching features & undo history right before final export to minimize peak memory footprint.
    public func releaseTransientWorkingBuffers() {
        referenceFrame = nil
        undoStack.removeAll()
        undoneViewportLuma = nil
        isAwaitingRealignmentAfterUndo = false
    }

    /// Lean O(1) undo of the most recently appended segment.
    /// Enters hold-until-realigned state so identical static frames never auto-reappend the undone segment.
    @discardableResult
    public func undoLastSegment() -> Bool {
        guard strips.count > 1, let record = undoStack.popLast() else {
            return false
        }

        // Snapshot undone viewport luma so static stream frames sitting at the undone position do not re-append.
        if let currentRef = referenceFrame {
            undoneViewportLuma = currentRef.luma
            isAwaitingRealignmentAfterUndo = true
        }

        strips.removeLast()
        if record.previousLastStripIndex >= 0 && record.previousLastStripIndex < strips.count {
            strips[record.previousLastStripIndex].visibleHeight = record.previousLastStripVisibleHeight
        }
        stickyTop = record.previousStickyTop
        stickyBottom = record.previousStickyBottom
        hasStickyLock = record.previousHasStickyLock
        footerStrip = record.previousFooterStrip
        recomputeCachedTotalHeight()

        // Reconstruct previous reference frame directly from retained strips + footer (zero full-frame undo copies!).
        referenceFrame = reconstructReferenceFrameFromTail()
        return true
    }

    /// Processes the next captured `CGImage` frame and stitches newly revealed bottom content if uniquely aligned.
    @discardableResult
    public func appendFrame(_ image: CGImage) -> StitchOutcome {
        let w = image.width
        let h = image.height
        guard w >= 16, h >= 16 else { return .invalidFrame }

        if let ref = referenceFrame {
            if w != frameWidth || h != frameHeight {
                return .dimensionMismatch(expectedWidth: frameWidth, expectedHeight: frameHeight, gotWidth: w, gotHeight: h)
            }
            guard let curr = extractFrameData(from: image, colorSpace: sourceColorSpace) else {
                return .invalidFrame
            }

            // Hold-until-realigned guard after undo: ignore static frames still showing the undone viewport.
            if isAwaitingRealignmentAfterUndo, let undoneLuma = undoneViewportLuma, undoneLuma.count == curr.luma.count {
                let diffToUndone = computeLumaBlockCheck(
                    lumaA: undoneLuma,
                    lumaB: curr.luma,
                    width: w,
                    height: h,
                    xLeft: curr.xLeft,
                    xRight: curr.xRight
                )
                if diffToUndone.meanMAD < 3.5 && diffToUndone.maxBlockMAD < 8.0 {
                    return .noMotion
                }
                // User moved the viewport away from the undone position; lift hold and process normally.
                isAwaitingRealignmentAfterUndo = false
                undoneViewportLuma = nil
            }

            return processSubsequentFrame(prev: ref, curr: curr)
        } else {
            // Enforce maxTotalHeight & memory budgets starting from Frame 0!
            guard h <= configuration.maxTotalHeight else {
                lastLimitReason = .maxTotalHeight
                return .reachedLimit
            }
            guard let frameBytes = checkedByteCount(width: w, height: h, bytesPerPixel: 4) else {
                lastLimitReason = .workingMemoryBudget
                return .reachedLimit
            }
            if frameBytes * 2 > configuration.workingMemoryBudgetBytes {
                lastLimitReason = .workingMemoryBudget
                return .reachedLimit
            }
            if frameBytes * 2 > configuration.sessionMemoryBudgetBytes {
                lastLimitReason = .sessionMemoryBudget
                return .reachedLimit
            }

            let chosenCS = Self.preferredSDRColorSpace(for: image)
            guard let first = extractFrameData(from: image, colorSpace: chosenCS) else {
                return .invalidFrame
            }

            let strip0 = OwnedPixelStrip(
                width: w,
                storedHeight: h,
                visibleHeight: h,
                pixels: Data(first.rgba)
            )

            sourceColorSpace = chosenCS
            frameWidth = w
            frameHeight = h
            stickyTop = 0
            stickyBottom = 0
            hasStickyLock = false
            lastLimitReason = nil
            hasStaticSidebarDetected = false
            isAwaitingRealignmentAfterUndo = false
            undoneViewportLuma = nil
            staticSidebarVotes = Array(repeating: 0, count: Self.sidebarSliceCount)
            referenceFrame = first
            strips = [strip0]
            footerStrip = nil
            undoStack.removeAll()
            cachedTotalHeight = h
            return .initialized(width: w, height: h)
        }
    }

    /// Renders the complete lossless stitched `CGImage` preserving the source SDR color space.
    public func composeImage() -> CGImage? {
        guard frameWidth > 0, !strips.isEmpty else { return nil }
        let outH = cachedTotalHeight
        guard outH > 0 else { return nil }
        guard let totalBytes = checkedByteCount(width: frameWidth, height: outH, bytesPerPixel: 4) else {
            return nil
        }

        let bytesPerRow = frameWidth * 4
        var output = Data(count: totalBytes)
        var writtenRows = 0

        let copyOK: Bool = output.withUnsafeMutableBytes { dstPtr in
            guard let dstBase = dstPtr.baseAddress else { return false }

            func appendStrip(_ strip: OwnedPixelStrip, rows: Int) -> Bool {
                guard rows > 0, rows <= strip.storedHeight, writtenRows + rows <= outH else {
                    return rows == 0
                }
                let copyByteCount = rows * bytesPerRow
                guard copyByteCount <= strip.pixels.count else { return false }
                strip.pixels.withUnsafeBytes { srcPtr in
                    guard let srcBase = srcPtr.baseAddress else { return }
                    memcpy(dstBase.advanced(by: writtenRows * bytesPerRow), srcBase, copyByteCount)
                }
                writtenRows += rows
                return true
            }

            for strip in strips {
                if !appendStrip(strip, rows: strip.visibleHeight) { return false }
            }
            if let footer = footerStrip {
                if !appendStrip(footer, rows: footer.visibleHeight) { return false }
            }
            return true
        }

        guard copyOK, writtenRows == outH else { return nil }

        guard let provider = CGDataProvider(data: output as CFData) else { return nil }
        return CGImage(
            width: frameWidth,
            height: outH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: sourceColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: Self.rgbaBitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Number of fixed-width preview tiles needed to display the stitched image cleanly without height downsampling blur.
    public func previewTileCount(targetWidth: Int, tileHeightPx: Int = 512) -> Int {
        guard frameWidth > 0, cachedTotalHeight > 0, targetWidth > 0, tileHeightPx > 0 else { return 0 }
        let scale = min(1.0, Double(max(32, targetWidth)) / Double(frameWidth))
        let totalScaledH = max(1, Int((Double(cachedTotalHeight) * scale).rounded()))
        return (totalScaledH + tileHeightPx - 1) / tileHeightPx
    }

    /// Renders a single fixed-width preview tile (`tileIndex`) covering scaled vertical rows `[y0 ..< y1)`.
    public func makePreviewTile(tileIndex: Int, targetWidth: Int, tileHeightPx: Int = 512) -> PreviewTile? {
        guard frameWidth > 0, cachedTotalHeight > 0, tileIndex >= 0, tileHeightPx > 0 else { return nil }
        let scale = min(1.0, Double(max(32, targetWidth)) / Double(frameWidth))
        let outW = max(1, Int((Double(frameWidth) * scale).rounded()))
        let totalScaledH = max(1, Int((Double(cachedTotalHeight) * scale).rounded()))

        let yStart = tileIndex * tileHeightPx
        guard yStart < totalScaledH else { return nil }
        let yEnd = min(totalScaledH, yStart + tileHeightPx)
        let tileH = yEnd - yStart
        guard tileH > 0 else { return nil }

        // Map scaled tile range back to source pixel rows [srcRowStart ..< srcRowEnd).
        let srcRowStart = max(0, Int(floor(Double(yStart) / scale)))
        let srcRowEnd = min(cachedTotalHeight, max(srcRowStart + 1, Int(ceil(Double(yEnd) / scale))))
        let srcSliceH = srcRowEnd - srcRowStart
        guard let sliceImage = makeSourceRowRangeCGImage(rowStart: srcRowStart, rowCount: srcSliceH) else {
            return nil
        }

        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: tileH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: sourceColorSpace,
            bitmapInfo: Self.rgbaBitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .medium
        ctx.draw(sliceImage, in: CGRect(x: 0, y: 0, width: outW, height: tileH))
        guard let tileImg = ctx.makeImage() else { return nil }

        return PreviewTile(
            index: tileIndex,
            scaledYStart: yStart,
            scaledHeight: tileH,
            image: tileImg
        )
    }

    /// Renders a single downscaled preview `CGImage` using exact cumulative rounded boundaries (zero overlap/gap seams).
    public func makePreviewImage(maxWidth: Int, maxHeight: Int = 4800) -> CGImage? {
        guard frameWidth > 0, !strips.isEmpty else { return nil }
        let fullH = cachedTotalHeight
        guard fullH > 0 else { return nil }

        let widthScale = min(1.0, Double(max(32, maxWidth)) / Double(frameWidth))
        let heightScale = min(1.0, Double(max(64, maxHeight)) / Double(fullH))
        let scale = min(widthScale, heightScale)

        let outW = max(1, Int((Double(frameWidth) * scale).rounded()))
        let outH = max(1, Int((Double(fullH) * scale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: sourceColorSpace,
            bitmapInfo: Self.rgbaBitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .medium
        let ok = drawStitchedContentRounded(into: ctx, targetWidth: outW, targetHeight: outH)
        return ok ? ctx.makeImage() : nil
    }

    // MARK: - Core Stitching Pipeline

    private func processSubsequentFrame(prev: FrameData, curr: FrameData) -> StitchOutcome {
        let h = frameHeight
        let checkTop = hasStickyLock ? stickyTop : 0
        let checkBottom = hasStickyLock ? (h - stickyBottom) : h

        // Step 1: Block-aware motion check (eliminates sparse-content dilution AND filters 2px blinking cursors!).
        let motionProbe = analyzeZeroShiftMotion(
            prev: prev,
            curr: curr,
            rowStart: checkTop,
            rowEnd: max(checkTop + 1, checkBottom)
        )
        if !motionProbe.hasMeaningfulMotion {
            return .noMotion
        }

        // Step 2: Identify persistent static vertical sidebar slices (e.g. left 1/3 static sidebar).
        let activeSliceMask = detectActiveColumnSlices(
            prev: prev,
            curr: curr,
            rowStart: checkTop,
            rowEnd: max(checkTop + 1, checkBottom)
        )
        let activeSpans = activePixelSpans(for: activeSliceMask, xLeft: curr.xLeft, xRight: curr.xRight)
        guard !activeSpans.isEmpty else { return .noMotion }

        // Step 3: Detect textured sticky header & sticky footer (uniform blank margins are NOT treated as sticky bars!).
        let detected = detectTexturedStaticBands(prev: prev, curr: curr, activeSpans: activeSpans)
        let candidateStickyTop: Int
        let candidateStickyBottom: Int
        if hasStickyLock {
            candidateStickyTop = min(stickyTop, detected.top)
            candidateStickyBottom = min(stickyBottom, detected.bottom)
        } else {
            candidateStickyTop = detected.top
            candidateStickyBottom = detected.bottom
        }

        let activeTop = candidateStickyTop
        let activeBottom = h - candidateStickyBottom
        let bodyH = activeBottom - activeTop
        guard bodyH >= min(h, max(24, configuration.minOverlapPixels + configuration.minShiftPixels)) else {
            return .noMotion
        }

        // Confirm interior body actually has motion (guards against clock/badge ticking solely inside sticky header).
        let bodyMotion = analyzeZeroShiftMotion(
            prev: prev,
            curr: curr,
            rowStart: activeTop,
            rowEnd: activeBottom,
            activeSpans: activeSpans
        )
        if !bodyMotion.hasMeaningfulMotion {
            return .noMotion
        }
        let zeroShiftMAD = bodyMotion.meanMAD

        // Step 4: Dual-direction aliasing-free coarse search (dyStep = 1 so odd shifts like +37 on 1000px are NEVER missed!).
        let minOverlap = min(
            bodyH / 2,
            max(configuration.minOverlapPixels, Int((Double(bodyH) * configuration.minOverlapRatio).rounded()))
        )
        let prevBodyEndForJoin = hasStickyLock ? (h - stickyBottom) : activeBottom
        let maxDownByRatio = Int((Double(bodyH) * configuration.maxShiftRatio).rounded())
        let maxDownByOverlap = bodyH - minOverlap
        let maxDownByJoin = max(0, prevBodyEndForJoin - activeTop)
        let maxDownShift = min(maxDownByRatio, min(maxDownByOverlap, maxDownByJoin))
        let maxUpShift = min(Int((Double(bodyH) * 0.70).rounded()), bodyH - minOverlap)

        guard maxDownShift >= configuration.minShiftPixels else {
            return .needsSlowerScroll
        }

        let downCoarse = coarseSearch(
            prev: prev,
            curr: curr,
            activeTop: activeTop,
            activeBottom: activeBottom,
            minShift: configuration.minShiftPixels,
            maxShift: maxDownShift,
            isDownward: true,
            activeSpans: activeSpans,
            topK: 16
        )

        let upCoarse: [Int]
        if maxUpShift >= configuration.minShiftPixels {
            upCoarse = coarseSearch(
                prev: prev,
                curr: curr,
                activeTop: activeTop,
                activeBottom: activeBottom,
                minShift: configuration.minShiftPixels,
                maxShift: maxUpShift,
                isDownward: false,
                activeSpans: activeSpans,
                topK: 12
            )
        } else {
            upCoarse = []
        }

        // Step 5: Fine refinement retaining ALL distinct local-minimum peaks (for multi-peak ambiguity detection).
        let downPeaks = refinePeaks(
            prev: prev,
            curr: curr,
            activeTop: activeTop,
            activeBottom: activeBottom,
            coarseShifts: downCoarse,
            minShift: configuration.minShiftPixels,
            maxShift: maxDownShift,
            isDownward: true,
            activeSpans: activeSpans
        )

        let upPeaks = refinePeaks(
            prev: prev,
            curr: curr,
            activeTop: activeTop,
            activeBottom: activeBottom,
            coarseShifts: upCoarse,
            minShift: configuration.minShiftPixels,
            maxShift: maxUpShift,
            isDownward: false,
            activeSpans: activeSpans
        )

        let passingDown = downPeaks.filter {
            passesAcceptanceGate($0, zeroShiftMAD: zeroShiftMAD, bodyMotion: bodyMotion, minOverlap: minOverlap)
        }
        let passingUp = upPeaks.filter {
            passesAcceptanceGate($0, zeroShiftMAD: zeroShiftMAD, bodyMotion: bodyMotion, minOverlap: minOverlap)
        }

        let bestDown = passingDown.first
        let bestUp = passingUp.first

        // Step 6: Strict bidirectional & same-direction periodic ambiguity gate!
        if let down = bestDown, let up = bestUp {
            let madGap = abs(down.mad - up.mad)
            let nccGap = abs(down.ncc - up.ncc)
            let bothNearPerfect = down.mad <= 1.0 && up.mad <= 1.0 && down.ncc >= 0.97 && up.ncc >= 0.97
            if bothNearPerfect || (madGap <= 0.5 && nccGap <= 0.01) {
                return .ambiguous
            }
        }

        if let up = bestUp {
            let upIsClearlyBetter: Bool
            if let down = bestDown {
                upIsClearlyBetter = up.mad < down.mad * 0.85 && up.ncc >= down.ncc - 0.02
            } else {
                upIsClearlyBetter = true
            }
            if upIsClearlyBetter {
                if hasCompetingPeak(best: up, allPassing: passingUp) {
                    return .ambiguous
                }
                return .scrolledBack(deltaY: abs(up.dy))
            }
        }

        guard let match = bestDown else {
            return .needsSlowerScroll
        }

        if hasCompetingPeak(best: match, allPassing: passingDown) {
            return .ambiguous
        }

        // Step 7: Distributed 8×16 block consensus verification (or strict sparse-object uniqueness verification).
        let consensus = verifyBlockConsensus(
            prev: prev,
            curr: curr,
            activeTop: activeTop,
            activeBottom: activeBottom,
            dy: match.dy,
            activeSpans: activeSpans,
            match: match,
            allDownPeaks: downPeaks,
            allUpPeaks: upPeaks
        )
        switch consensus {
        case .accepted:
            break
        case .ambiguous:
            return .ambiguous
        case .rejected:
            return .needsSlowerScroll
        }

        let dy = match.dy

        // Step 8: Pre-check height & memory budgets BEFORE mutating any state!
        guard cachedTotalHeight + dy <= configuration.maxTotalHeight else {
            lastLimitReason = .maxTotalHeight
            return .reachedLimit
        }

        let prevBodyEnd = hasStickyLock ? (h - stickyBottom) : activeBottom
        let currBodyEnd = activeBottom
        let joinRowCurr = prevBodyEnd - dy
        let availableAboveJoin = max(0, joinRowCurr - activeTop)
        let lastStripIndex = strips.count - 1
        let prevLastVisibleHeight = strips[lastStripIndex].visibleHeight
        let effectiveLastStripHeightAfterInitialFooterTrim = hasStickyLock
            ? prevLastVisibleHeight
            : max(1, prevLastVisibleHeight - candidateStickyBottom)

        let maxSeamWindow = min(
            32,
            min(availableAboveJoin / 2, max(0, effectiveLastStripHeightAfterInitialFooterTrim - 1))
        )
        let seamTrim = findOptimalSeamTrim(
            prev: prev,
            curr: curr,
            prevBodyEnd: prevBodyEnd,
            joinRowCurr: joinRowCurr,
            maxTrim: maxSeamWindow,
            activeSpans: activeSpans
        )

        let stripStartCurr = joinRowCurr - seamTrim
        let stripHeightCurr = currBodyEnd - stripStartCurr
        guard stripStartCurr >= 0, stripHeightCurr > 0, stripStartCurr + stripHeightCurr <= h else {
            return .needsSlowerScroll
        }

        // Verify expected delta height invariant atomically!
        let newLastVisible = hasStickyLock
            ? (prevLastVisibleHeight - seamTrim)
            : (prevLastVisibleHeight - candidateStickyBottom - seamTrim)
        guard newLastVisible > 0 else {
            return .needsSlowerScroll
        }
        let expectedNewTotal = (cachedTotalHeight - (footerStrip?.visibleHeight ?? 0))
            - (prevLastVisibleHeight - newLastVisible)
            + stripHeightCurr
            + candidateStickyBottom
        guard expectedNewTotal - cachedTotalHeight == dy else {
            return .needsSlowerScroll
        }

        guard let newStripBytes = checkedByteCount(width: frameWidth, height: stripHeightCurr, bytesPerPixel: 4),
              let newFooterBytes = checkedByteCount(width: frameWidth, height: candidateStickyBottom, bytesPerPixel: 4),
              let estimatedComposeBytes = checkedByteCount(width: frameWidth, height: expectedNewTotal, bytesPerPixel: 4) else {
            lastLimitReason = .sessionMemoryBudget
            return .reachedLimit
        }

        // Check session budget (final composed RGBA + encoding headroom)
        if estimatedComposeBytes * 2 > configuration.sessionMemoryBudgetBytes {
            lastLimitReason = .sessionMemoryBudget
            return .reachedLimit
        }

        // Check working memory budget (prune oldest undo history if needed before refusing)
        var projectedWorking = workingMemoryBytesInUse + newStripBytes + newFooterBytes - (footerStrip?.byteCount ?? 0)
        while projectedWorking > configuration.workingMemoryBudgetBytes && undoStack.count > 1 {
            let dropped = undoStack.removeFirst()
            projectedWorking -= dropped.byteCount
        }
        if projectedWorking > configuration.workingMemoryBudgetBytes {
            lastLimitReason = .workingMemoryBudget
            return .reachedLimit
        }

        // Step 9: Copy strictly independent pixel slices (zero parent CGImage retention!).
        guard let newStrip = copyPixelStrip(from: curr.rgba, width: frameWidth, rowStart: stripStartCurr, rowCount: stripHeightCurr) else {
            return .invalidFrame
        }
        let newFooter: OwnedPixelStrip?
        if candidateStickyBottom > 0 {
            guard let copiedFooter = copyPixelStrip(
                from: curr.rgba,
                width: frameWidth,
                rowStart: h - candidateStickyBottom,
                rowCount: candidateStickyBottom
            ) else {
                return .invalidFrame
            }
            newFooter = copiedFooter
        } else {
            newFooter = nil
        }

        // Step 10: Atomic state commit & lean undo record.
        let undoRecord = UndoRecord(
            previousLastStripIndex: lastStripIndex,
            previousLastStripVisibleHeight: prevLastVisibleHeight,
            previousStickyTop: stickyTop,
            previousStickyBottom: stickyBottom,
            previousHasStickyLock: hasStickyLock,
            previousFooterStrip: footerStrip
        )
        undoStack.append(undoRecord)
        if undoStack.count > configuration.maxUndoHistory {
            undoStack.removeFirst()
        }

        strips[lastStripIndex].visibleHeight = newLastVisible
        strips.append(newStrip)
        stickyTop = candidateStickyTop
        stickyBottom = candidateStickyBottom
        hasStickyLock = true
        footerStrip = newFooter
        referenceFrame = curr
        cachedTotalHeight = expectedNewTotal

        return .stitched(
            deltaY: dy,
            totalHeight: cachedTotalHeight,
            segmentCount: segmentCount,
            matchMAD: match.mad,
            matchNCC: match.ncc
        )
    }

    // MARK: - Block Motion, Static Sidebar & Sticky Bar Analysis

    private struct ZeroShiftMotionProbe {
        let hasMeaningfulMotion: Bool
        let meanMAD: Double
        let maxBlockMAD: Double
        let changedPixelCount: Int
        let changedBoxWidth: Int
        let changedBoxHeight: Int
    }

    private func analyzeZeroShiftMotion(
        prev: FrameData,
        curr: FrameData,
        rowStart: Int,
        rowEnd: Int,
        activeSpans: [Range<Int>]? = nil
    ) -> ZeroShiftMotionProbe {
        let lo = max(0, rowStart)
        let hi = min(curr.height, rowEnd)
        guard lo < hi else {
            return ZeroShiftMotionProbe(hasMeaningfulMotion: false, meanMAD: 0, maxBlockMAD: 0, changedPixelCount: 0, changedBoxWidth: 0, changedBoxHeight: 0)
        }

        let spans = activeSpans ?? [curr.xLeft..<curr.xRight]
        let totalSpanW = spans.reduce(0) { $0 + $1.count }
        guard totalSpanW > 0 else {
            return ZeroShiftMotionProbe(hasMeaningfulMotion: false, meanMAD: 0, maxBlockMAD: 0, changedPixelCount: 0, changedBoxWidth: 0, changedBoxHeight: 0)
        }

        let w = curr.width
        let bytesPerRow = w * 4
        let blockRows = min(16, max(1, (hi - lo) / 16))
        let blockCols = min(8, max(1, (curr.xRight - curr.xLeft) / 24))
        let bH = max(1, (hi - lo) / blockRows)
        let bW = max(1, (curr.xRight - curr.xLeft) / blockCols)

        var blockSum = [Int](repeating: 0, count: blockRows * blockCols)
        var blockCnt = [Int](repeating: 0, count: blockRows * blockCols)

        // Dense enough to catch sparse 20x10 objects reliably while staying <0.3ms!
        let colStep = max(1, min(4, totalSpanW / 120))
        let rowStep = max(1, min(4, (hi - lo) / 120))

        var totalDiff = 0
        var totalSamples = 0
        var changedSamples = 0
        var minCX = w
        var maxCX = -1
        var minCY = hi
        var maxCY = -1

        prev.rgba.withUnsafeBufferPointer { bufA in
            curr.rgba.withUnsafeBufferPointer { bufB in
                guard let a = bufA.baseAddress, let b = bufB.baseAddress else { return }
                var r = lo
                while r < hi {
                    let br = min(blockRows - 1, (r - lo) / bH)
                    let rowOff = r * bytesPerRow
                    for span in spans {
                        var c = span.lowerBound
                        while c < span.upperBound {
                            let p = rowOff + c * 4
                            let d = abs(Int(a[p]) - Int(b[p]))
                                + abs(Int(a[p + 1]) - Int(b[p + 1]))
                                + abs(Int(a[p + 2]) - Int(b[p + 2]))
                            totalDiff += d
                            totalSamples += 1

                            let bc = min(blockCols - 1, max(0, (c - curr.xLeft) / bW))
                            let bi = br * blockCols + bc
                            blockSum[bi] += d
                            blockCnt[bi] += 1

                            if d > 36 { // >12 per channel average
                                changedSamples += 1
                                if c < minCX { minCX = c }
                                if c > maxCX { maxCX = c }
                                if r < minCY { minCY = r }
                                if r > maxCY { maxCY = r }
                            }
                            c += colStep
                        }
                    }
                    r += rowStep
                }
            }
        }

        let meanMAD = Double(totalDiff) / Double(max(1, totalSamples * 3))
        var maxBlockMAD = 0.0
        for i in 0..<blockSum.count where blockCnt[i] > 0 {
            let m = Double(blockSum[i]) / Double(blockCnt[i] * 3)
            if m > maxBlockMAD { maxBlockMAD = m }
        }

        let estChangedPixels = changedSamples * colStep * rowStep
        let boxW = maxCX >= minCX ? (maxCX - minCX + colStep) : 0
        let boxH = maxCY >= minCY ? (maxCY - minCY + rowStep) : 0

        // Reject tiny blinking text cursor (narrow <= 5px and short <= 36px) when global MAD is negligible.
        let isTinyCaret = (meanMAD < configuration.unchangedMADThreshold) && (boxW <= 5) && (boxH <= 36)
        let hasLocalizedMotion = (maxBlockMAD >= 6.0) && (estChangedPixels >= 48) && !isTinyCaret
        let hasGlobalMotion = meanMAD >= configuration.unchangedMADThreshold

        return ZeroShiftMotionProbe(
            hasMeaningfulMotion: hasGlobalMotion || hasLocalizedMotion,
            meanMAD: meanMAD,
            maxBlockMAD: maxBlockMAD,
            changedPixelCount: estChangedPixels,
            changedBoxWidth: boxW,
            changedBoxHeight: boxH
        )
    }

    private func detectActiveColumnSlices(
        prev: FrameData,
        curr: FrameData,
        rowStart: Int,
        rowEnd: Int
    ) -> [Bool] {
        let count = Self.sidebarSliceCount
        let activeW = curr.xRight - curr.xLeft
        guard activeW >= count * 8 else { return Array(repeating: true, count: count) }

        let lo = max(0, rowStart + (rowEnd - rowStart) / 8)
        let hi = min(curr.height, rowEnd - (rowEnd - rowStart) / 8)
        guard hi - lo >= 24 else { return Array(repeating: true, count: count) }

        let w = curr.width
        let bytesPerRow = w * 4
        let rowStep = max(1, (hi - lo) / 96)

        var sliceMAD = [Double](repeating: 0, count: count)
        var sliceYGrad = [Double](repeating: 0, count: count)

        prev.rgba.withUnsafeBufferPointer { bufA in
            curr.rgba.withUnsafeBufferPointer { bufB in
                prev.luma.withUnsafeBufferPointer { lumaA in
                    guard let a = bufA.baseAddress, let b = bufB.baseAddress, let la = lumaA.baseAddress else { return }
                    for s in 0..<count {
                        let c0 = curr.xLeft + (activeW * s) / count
                        let c1 = curr.xLeft + (activeW * (s + 1)) / count
                        let cStep = max(1, (c1 - c0) / 10)
                        var diffSum = 0
                        var gradSum = 0
                        var n = 0

                        var r = lo
                        while r < hi - 1 {
                            let rowOff = r * bytesPerRow
                            let lOff = r * w
                            let lNext = (r + 1) * w
                            var c = c0
                            while c < c1 {
                                let p = rowOff + c * 4
                                diffSum += abs(Int(a[p]) - Int(b[p]))
                                    + abs(Int(a[p + 1]) - Int(b[p + 1]))
                                    + abs(Int(a[p + 2]) - Int(b[p + 2]))
                                gradSum += abs(Int(la[lNext + c]) - Int(la[lOff + c]))
                                n += 1
                                c += cStep
                            }
                            r += rowStep
                        }
                        sliceMAD[s] = Double(diffSum) / Double(max(1, n * 3))
                        sliceYGrad[s] = Double(gradSum) / Double(max(1, n))
                    }
                }
            }
        }

        let movingSlices = sliceMAD.filter { $0 >= 2.0 }.count
        // Only mask out static sidebars when >= 4 slices clearly move AND there are textured static slices.
        guard movingSlices >= 4 else {
            return Array(repeating: true, count: count)
        }

        var mask = [Bool](repeating: true, count: count)
        var maskedAny = false
        for s in 0..<count {
            if sliceMAD[s] <= 1.2 && sliceYGrad[s] >= 2.0 {
                mask[s] = false
                staticSidebarVotes[s] += 1
                maskedAny = true
            }
        }

        // Guard: keep at least 35% of slices active.
        let activeCount = mask.filter { $0 }.count
        if activeCount < max(4, count * 35 / 100) {
            return Array(repeating: true, count: count)
        }

        if maskedAny {
            hasStaticSidebarDetected = true
        }
        return mask
    }

    private func activePixelSpans(for sliceMask: [Bool], xLeft: Int, xRight: Int) -> [Range<Int>] {
        let count = sliceMask.count
        let activeW = xRight - xLeft
        guard activeW > 0 else { return [] }
        var spans: [Range<Int>] = []
        var currentStart: Int?

        for s in 0..<count {
            let c0 = xLeft + (activeW * s) / count
            if sliceMask[s] {
                if currentStart == nil { currentStart = c0 }
            } else if let st = currentStart {
                if c0 > st { spans.append(st..<c0) }
                currentStart = nil
            }
        }
        if let st = currentStart, xRight > st {
            spans.append(st..<xRight)
        }
        return spans
    }

    /// Detects contiguous top (sticky header) and bottom (sticky footer) static bands.
    /// Separates "uniform blank whitespace (no evidence)" from "textured static bar".
    private func detectTexturedStaticBands(
        prev: FrameData,
        curr: FrameData,
        activeSpans: [Range<Int>]
    ) -> (top: Int, bottom: Int) {
        let h = curr.height
        let threshold = configuration.staticRowMADThreshold
        let totalSpanW = activeSpans.reduce(0) { $0 + $1.count }
        let colStep = max(2, totalSpanW / 160)

        var topStatic = 0
        var topHasTexture = false
        var topMinLuma = 255
        var topMaxLuma = 0

        while topStatic < h {
            let diff = rowRGBMAD(prev: prev, rowA: topStatic, curr: curr, rowB: topStatic, activeSpans: activeSpans, colStep: colStep)
            if diff <= threshold {
                let (rMin, rMax) = rowLumaMinMax(frame: curr, row: topStatic, activeSpans: activeSpans, colStep: colStep)
                topMinLuma = min(topMinLuma, rMin)
                topMaxLuma = max(topMaxLuma, rMax)
                if topMaxLuma - topMinLuma >= 12 {
                    topHasTexture = true
                }
                topStatic += 1
            } else {
                break
            }
        }
        if !topHasTexture {
            topStatic = 0
        }

        var bottomStatic = 0
        var bottomHasTexture = false
        var botMinLuma = 255
        var botMaxLuma = 0

        while bottomStatic < (h - topStatic) {
            let row = h - 1 - bottomStatic
            let diff = rowRGBMAD(prev: prev, rowA: row, curr: curr, rowB: row, activeSpans: activeSpans, colStep: colStep)
            if diff <= threshold {
                let (rMin, rMax) = rowLumaMinMax(frame: curr, row: row, activeSpans: activeSpans, colStep: colStep)
                botMinLuma = min(botMinLuma, rMin)
                botMaxLuma = max(botMaxLuma, rMax)
                if botMaxLuma - botMinLuma >= 12 {
                    bottomHasTexture = true
                }
                bottomStatic += 1
            } else {
                break
            }
        }
        if !bottomHasTexture {
            bottomStatic = 0
        }

        // Enforce safety floor so active body height is always >= max(48, H / 4).
        let minBodyH = min(h, max(48, h / 4))
        let maxTotalSticky = max(0, h - minBodyH)
        if topStatic + bottomStatic > maxTotalSticky {
            let excess = (topStatic + bottomStatic) - maxTotalSticky
            let total = max(1, topStatic + bottomStatic)
            let topReduce = Int((Double(excess) * Double(topStatic) / Double(total)).rounded())
            topStatic = max(0, topStatic - topReduce)
            bottomStatic = max(0, bottomStatic - (excess - topReduce))
        }

        return (topStatic, bottomStatic)
    }

    // MARK: - Aliasing-Free Coarse Search & Multi-Peak Refinement

    private func computeFilteredCoarseBands(frame: FrameData, activeSpans: [Range<Int>]) -> [Float] {
        // Fast path: if all pixels in [xLeft, xRight) are active, reuse precomputed coarseBands.
        if activeSpans.count == 1 && activeSpans[0].lowerBound == frame.xLeft && activeSpans[0].upperBound == frame.xRight {
            return frame.coarseBands
        }
        let h = frame.height
        let w = frame.width
        let bands = Self.coarseBandCount
        var result = [Float](repeating: 0, count: h * bands)
        let totalW = max(1, activeSpans.reduce(0) { $0 + $1.count })

        // Flatten active column sample points into `bands` buckets.
        var bucketCols = [[Int]](repeating: [], count: bands)
        var logicalIdx = 0
        for span in activeSpans {
            let step = max(1, span.count / 32)
            var c = span.lowerBound
            while c < span.upperBound {
                let b = min(bands - 1, (logicalIdx * bands) / totalW)
                bucketCols[b].append(c)
                c += step
                logicalIdx += step
            }
        }

        frame.luma.withUnsafeBufferPointer { lumaBuf in
            result.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = lumaBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                for r in 0..<h {
                    let rowOff = r * w
                    let bandOff = r * bands
                    for b in 0..<bands {
                        let cols = bucketCols[b]
                        if cols.isEmpty {
                            dst[bandOff + b] = 0
                        } else {
                            var sum = 0
                            for c in cols { sum += Int(src[rowOff + c]) }
                            dst[bandOff + b] = Float(sum) / Float(cols.count)
                        }
                    }
                }
            }
        }
        return result
    }

    private func coarseSearch(
        prev: FrameData,
        curr: FrameData,
        activeTop: Int,
        activeBottom: Int,
        minShift: Int,
        maxShift: Int,
        isDownward: Bool,
        activeSpans: [Range<Int>],
        topK: Int
    ) -> [Int] {
        guard minShift <= maxShift else { return [] }
        let bodyH = activeBottom - activeTop
        let bands = Self.coarseBandCount

        let prevBands = computeFilteredCoarseBands(frame: prev, activeSpans: activeSpans)
        let currBands = computeFilteredCoarseBands(frame: curr, activeSpans: activeSpans)

        // Never skip odd integer shifts for bodyH <= 2400 (eliminates odd-shift aliasing such as +37 on 1000px!).
        let dyStep = bodyH > 2400 ? 2 : 1
        var scored: [(shift: Int, cost: Float)] = []
        scored.reserveCapacity((maxShift - minShift) / dyStep + 1)

        prevBands.withUnsafeBufferPointer { prevBuf in
            currBands.withUnsafeBufferPointer { currBuf in
                guard let pBase = prevBuf.baseAddress, let cBase = currBuf.baseAddress else { return }

                var s = minShift
                while s <= maxShift {
                    let overlap = bodyH - s
                    let rowStep = max(1, overlap / 140)
                    var sumDiff: Float = 0
                    var count = 0

                    var r = 0
                    while r < overlap {
                        let prevRow = isDownward ? (activeTop + r + s) : (activeTop + r)
                        let currRow = isDownward ? (activeTop + r) : (activeTop + r + s)
                        let pOff = prevRow * bands
                        let cOff = currRow * bands
                        var bandDiff: Float = 0
                        for b in 0..<bands {
                            bandDiff += abs(pBase[pOff + b] - cBase[cOff + b])
                        }
                        sumDiff += bandDiff
                        count += 1
                        r += rowStep
                    }

                    let avgCost = sumDiff / Float(max(1, count * bands))
                    scored.append((s, avgCost))
                    s += dyStep
                }
            }
        }

        scored.sort {
            if $0.cost != $1.cost { return $0.cost < $1.cost }
            return $0.shift < $1.shift
        }

        // Pick diverse local minima spaced at least 3px apart so multiple periodic peaks are ALL surfaced.
        var picked: [Int] = []
        picked.reserveCapacity(topK + 4)
        for item in scored {
            if picked.allSatisfy({ abs($0 - item.shift) >= 3 }) {
                picked.append(item.shift)
                if picked.count >= topK { break }
            }
        }
        // Always ensure very small shifts (minShift...minShift+2) are considered so +1 micro-steps aren't crowded out.
        for small in minShift...min(maxShift, minShift + 2) {
            if picked.allSatisfy({ abs($0 - small) >= 2 }) {
                picked.append(small)
            }
        }
        return picked
    }

    private func refinePeaks(
        prev: FrameData,
        curr: FrameData,
        activeTop: Int,
        activeBottom: Int,
        coarseShifts: [Int],
        minShift: Int,
        maxShift: Int,
        isDownward: Bool,
        activeSpans: [Range<Int>]
    ) -> [MatchCandidate] {
        guard !coarseShifts.isEmpty else { return [] }
        let bodyH = activeBottom - activeTop
        let totalSpanW = activeSpans.reduce(0) { $0 + $1.count }
        let colStep = max(1, totalSpanW / 180)

        var evaluated: [Int: MatchCandidate] = [:]
        for coarse in coarseShifts {
            let lo = max(minShift, coarse - 4)
            let hi = min(maxShift, coarse + 4)
            for s in lo...hi {
                if evaluated[s] != nil { continue }
                let overlap = bodyH - s
                let rowStep = max(1, overlap / 160)
                let signedDY = isDownward ? s : -s
                evaluated[s] = evaluateOverlap(
                    prev: prev,
                    curr: curr,
                    activeTop: activeTop,
                    activeBottom: activeBottom,
                    dy: signedDY,
                    activeSpans: activeSpans,
                    colStep: colStep,
                    rowStep: rowStep
                )
            }
        }

        // Strict weak ordering (100% transitive & deterministic; never depends on Dictionary hash order).
        func candidateRank(_ c: MatchCandidate) -> (Int, Double, Int) {
            let textureBucket = (c.hasTexture && c.hasVerticalTexture) ? 0 : 1
            let score = c.mad + (1.0 - max(0.0, c.ncc)) * 8.0
            return (textureBucket, score, abs(c.dy))
        }

        let sorted = evaluated.keys.sorted().compactMap { evaluated[$0] }.sorted { candidateRank($0) < candidateRank($1) }

        // Extract top distinct local peaks separated by > 2px, prioritizing textured candidates so
        // pure-white zero-texture overlaps never crowd out valid peaks.
        var distinctPeaks: [MatchCandidate] = []
        for cand in sorted {
            if distinctPeaks.allSatisfy({ abs(abs($0.dy) - abs(cand.dy)) > 2 }) {
                distinctPeaks.append(cand)
                if distinctPeaks.count >= 6 { break }
            }
        }

        let denseColStep = max(1, totalSpanW / 260)
        var verified: [MatchCandidate] = []
        verified.reserveCapacity(distinctPeaks.count)

        for (idx, peak) in distinctPeaks.enumerated() {
            if idx < 3 && peak.hasTexture {
                let center = abs(peak.dy)
                let lo = max(minShift, center - 1)
                let hi = min(maxShift, center + 1)
                var bestLocal: MatchCandidate?
                for s in lo...hi {
                    let overlap = bodyH - s
                    let denseRowStep = max(1, overlap / 240)
                    let signedDY = isDownward ? s : -s
                    let c = evaluateOverlap(
                        prev: prev,
                        curr: curr,
                        activeTop: activeTop,
                        activeBottom: activeBottom,
                        dy: signedDY,
                        activeSpans: activeSpans,
                        colStep: denseColStep,
                        rowStep: denseRowStep
                    )
                    if let cur = bestLocal {
                        if candidateRank(c) < candidateRank(cur) {
                            bestLocal = c
                        }
                    } else {
                        bestLocal = c
                    }
                }
                if let b = bestLocal { verified.append(b) }
            } else {
                verified.append(peak)
            }
        }

        verified.sort { candidateRank($0) < candidateRank($1) }
        return verified
    }

    private func evaluateOverlap(
        prev: FrameData,
        curr: FrameData,
        activeTop: Int,
        activeBottom: Int,
        dy: Int,
        activeSpans: [Range<Int>],
        colStep: Int,
        rowStep: Int
    ) -> MatchCandidate {
        let shift = abs(dy)
        let bodyH = activeBottom - activeTop
        let overlap = bodyH - shift
        guard overlap > 0 else {
            return MatchCandidate(dy: dy, mad: 255.0, ncc: -1.0, hasTexture: false, hasVerticalTexture: false, overlap: 0, localizedMAD: 255.0, localizedNCC: -1.0, localizedPixelCount: 0)
        }

        let w = curr.width
        let bytesPerRow = w * 4

        var rgbDiffSum: Int = 0
        var n: Double = 0
        var sumA: Double = 0
        var sumB: Double = 0
        var sumA2: Double = 0
        var sumB2: Double = 0
        var sumAB: Double = 0
        var yGradSum: Int = 0
        var yGradCount: Int = 0

        // Track localized textured / non-background support for sparse-content screens
        var locDiffSum: Int = 0
        var locN: Double = 0
        var locSumA: Double = 0
        var locSumB: Double = 0
        var locSumA2: Double = 0
        var locSumB2: Double = 0
        var locSumAB: Double = 0

        prev.rgba.withUnsafeBufferPointer { prevRGBABuf in
            curr.rgba.withUnsafeBufferPointer { currRGBABuf in
                prev.luma.withUnsafeBufferPointer { prevLumaBuf in
                    curr.luma.withUnsafeBufferPointer { currLumaBuf in
                        guard let pRGBA = prevRGBABuf.baseAddress,
                              let cRGBA = currRGBABuf.baseAddress,
                              let pLuma = prevLumaBuf.baseAddress,
                              let cLuma = currLumaBuf.baseAddress else { return }

                        // Estimate modal background luma from top-left active pixel
                        let bgSample = Int(cLuma[activeTop * w + (activeSpans.first?.lowerBound ?? 0)])

                        var r = 0
                        while r < overlap {
                            let prevRow = dy >= 0 ? (activeTop + r + shift) : (activeTop + r)
                            let currRow = dy >= 0 ? (activeTop + r) : (activeTop + r + shift)

                            let pRowRGBA = prevRow * bytesPerRow
                            let cRowRGBA = currRow * bytesPerRow
                            let pRowLuma = prevRow * w
                            let cRowLuma = currRow * w
                            let hasNextRow = (currRow + 1) < curr.height

                            for span in activeSpans {
                                var c = span.lowerBound
                                while c < span.upperBound {
                                    let pOff = pRowRGBA + c * 4
                                    let cOff = cRowRGBA + c * 4
                                    let d = abs(Int(pRGBA[pOff]) - Int(cRGBA[cOff]))
                                        + abs(Int(pRGBA[pOff + 1]) - Int(cRGBA[cOff + 1]))
                                        + abs(Int(pRGBA[pOff + 2]) - Int(cRGBA[cOff + 2]))
                                    rgbDiffSum += d

                                    let aInt = Int(pLuma[pRowLuma + c])
                                    let bInt = Int(cLuma[cRowLuma + c])
                                    let a = Double(aInt)
                                    let b = Double(bInt)
                                    sumA += a
                                    sumB += b
                                    sumA2 += a * a
                                    sumB2 += b * b
                                    sumAB += a * b
                                    n += 1

                                    var yG = 0
                                    if hasNextRow {
                                        yG = abs(Int(cLuma[(currRow + 1) * w + c]) - bInt)
                                        yGradSum += yG
                                        yGradCount += 1
                                    }

                                    // Include pixel in localized support if it has edge energy or differs from background
                                    if yG >= 6 || abs(aInt - bgSample) >= 16 || abs(bInt - bgSample) >= 16 {
                                        locDiffSum += d
                                        locSumA += a
                                        locSumB += b
                                        locSumA2 += a * a
                                        locSumB2 += b * b
                                        locSumAB += a * b
                                        locN += 1
                                    }

                                    c += colStep
                                }
                            }
                            r += rowStep
                        }
                    }
                }
            }
        }

        guard n > 0 else {
            return MatchCandidate(dy: dy, mad: 255.0, ncc: -1.0, hasTexture: false, hasVerticalTexture: false, overlap: overlap, localizedMAD: 255.0, localizedNCC: -1.0, localizedPixelCount: 0)
        }

        let mad = Double(rgbDiffSum) / (3.0 * n)
        let meanA = sumA / n
        let meanB = sumB / n
        let varA = max(0.0, (sumA2 / n) - meanA * meanA)
        let varB = max(0.0, (sumB2 / n) - meanB * meanB)
        let cov = (sumAB / n) - meanA * meanB
        let ncc: Double = (varA >= 1e-6 && varB >= 1e-6) ? max(-1.0, min(1.0, cov / sqrt(varA * varB))) : 0.0

        let meanYGrad = Double(yGradSum) / Double(max(1, yGradCount))
        let locMAD = locN > 0 ? (Double(locDiffSum) / (3.0 * locN)) : 255.0
        let locNCC: Double
        if locN >= 4 {
            let lMeanA = locSumA / locN
            let lMeanB = locSumB / locN
            let lVarA = max(0.0, (locSumA2 / locN) - lMeanA * lMeanA)
            let lVarB = max(0.0, (locSumB2 / locN) - lMeanB * lMeanB)
            let lCov = (locSumAB / locN) - lMeanA * lMeanB
            if lVarA >= 1e-6 && lVarB >= 1e-6 {
                locNCC = max(-1.0, min(1.0, lCov / sqrt(lVarA * lVarB)))
            } else {
                // Uniformly colored moving object (e.g. solid black 20x10 square on white):
                // luma inside object is constant (var=0), so check exact RGB equality!
                locNCC = (locMAD <= 1.5 && abs(lMeanA - lMeanB) <= 2.0) ? 1.0 : 0.0
            }
        } else {
            locNCC = 0.0
        }

        let estLocPixels = Int(locN) * colStep * rowStep
        let hasGlobalTexture = (varA >= 9.0 && varB >= 9.0)
        let hasSparseTexture = (estLocPixels >= 48) && (locMAD <= 1.5)
        let hasVerticalTex = (meanYGrad >= 0.4) || (estLocPixels >= 48 && yGradSum >= 120)

        return MatchCandidate(
            dy: dy,
            mad: mad,
            ncc: ncc,
            hasTexture: hasGlobalTexture || hasSparseTexture,
            hasVerticalTexture: hasVerticalTex,
            overlap: overlap,
            localizedMAD: locMAD,
            localizedNCC: locNCC,
            localizedPixelCount: estLocPixels
        )
    }

    private func passesAcceptanceGate(
        _ candidate: MatchCandidate,
        zeroShiftMAD: Double,
        bodyMotion: ZeroShiftMotionProbe,
        minOverlap: Int
    ) -> Bool {
        guard candidate.overlap >= minOverlap else { return false }
        guard candidate.hasTexture && candidate.hasVerticalTexture else { return false }
        guard candidate.mad <= configuration.maxAcceptedMAD else { return false }

        let qualityOK = (candidate.ncc >= configuration.minAcceptedNCC)
            || (candidate.mad <= configuration.strictAcceptedMAD && candidate.ncc >= 0.80)
            || (candidate.localizedPixelCount >= 48 && candidate.localizedMAD <= 1.5 && candidate.localizedNCC >= 0.96)
        guard qualityOK else { return false }

        // Must genuinely beat zero-shift similarity (supports both dense & sparse white-page motions).
        let effectiveZeroMAD = max(zeroShiftMAD, bodyMotion.maxBlockMAD * 0.25)
        let beatsZeroShift = (candidate.mad < zeroShiftMAD * 0.72)
            || (candidate.mad <= configuration.strictAcceptedMAD && effectiveZeroMAD >= 2.0 && candidate.mad < zeroShiftMAD * 0.90)
            || (candidate.localizedPixelCount >= 48 && candidate.localizedMAD <= 1.5 && bodyMotion.maxBlockMAD >= 8.0)
        return beatsZeroShift
    }

    private func hasCompetingPeak(best: MatchCandidate, allPassing: [MatchCandidate]) -> Bool {
        for other in allPassing {
            guard abs(abs(other.dy) - abs(best.dy)) > 2 else { continue }
            let madClose = (other.mad - best.mad) <= 0.5
            let nccClose = abs(best.ncc - other.ncc) <= 0.01
            let bothNearZero = (best.mad <= 1.0 && other.mad <= 1.0 && other.ncc >= 0.97)
            if bothNearZero || (madClose && nccClose) {
                return true
            }
        }
        return false
    }

    private enum ConsensusVerdict {
        case accepted
        case ambiguous
        case rejected
    }

    private func verifyBlockConsensus(
        prev: FrameData,
        curr: FrameData,
        activeTop: Int,
        activeBottom: Int,
        dy: Int,
        activeSpans: [Range<Int>],
        match: MatchCandidate,
        allDownPeaks: [MatchCandidate],
        allUpPeaks: [MatchCandidate]
    ) -> ConsensusVerdict {
        let bodyH = activeBottom - activeTop
        let overlap = bodyH - dy
        guard overlap > 0 else { return .rejected }

        let blockRows = min(16, max(2, overlap / 20))
        let blockCols = min(8, max(2, (curr.xRight - curr.xLeft) / 32))
        let bH = max(1, overlap / blockRows)
        let bW = max(1, (curr.xRight - curr.xLeft) / blockCols)

        let w = curr.width
        let bytesPerRow = w * 4

        // Build fast lookup for whether column c is inside activeSpans
        var activeColLookup = [Bool](repeating: false, count: w)
        for span in activeSpans {
            for c in span { activeColLookup[c] = true }
        }

        var validBlockCount = 0
        var agreeingWeight = 0.0
        var totalWeight = 0.0
        var agreeingBands = Set<Int>()
        var nonAdjacentAgreeing = 0
        var lastAgreeingCell: (Int, Int)?

        prev.rgba.withUnsafeBufferPointer { pRGBABuf in
            curr.rgba.withUnsafeBufferPointer { cRGBABuf in
                curr.luma.withUnsafeBufferPointer { cLumaBuf in
                    guard let pRGBA = pRGBABuf.baseAddress,
                          let cRGBA = cRGBABuf.baseAddress,
                          let cLuma = cLumaBuf.baseAddress else { return }

                    let blockThreshold = max(configuration.maxAcceptedMAD * 1.4, match.mad * 2.5 + 3.5)

                    for br in 0..<blockRows {
                        let r0 = br * bH
                        let r1 = (br == blockRows - 1) ? overlap : min(overlap, (br + 1) * bH)
                        guard r1 > r0 else { continue }
                        let rStep = max(1, (r1 - r0) / 8)

                        for bc in 0..<blockCols {
                            let c0 = curr.xLeft + bc * bW
                            let c1 = (bc == blockCols - 1) ? curr.xRight : min(curr.xRight, curr.xLeft + (bc + 1) * bW)
                            guard c1 > c0 else { continue }
                            let cStep = max(1, (c1 - c0) / 8)

                            var zeroDiff = 0
                            var shiftedDiff = 0
                            var yGrad = 0
                            var n = 0

                            var r = r0
                            while r < r1 {
                                let currRow = activeTop + r
                                let prevRowShifted = activeTop + r + dy
                                let cRowOff = currRow * bytesPerRow
                                let pRowZeroOff = currRow * bytesPerRow
                                let pRowShiftOff = prevRowShifted * bytesPerRow
                                let cLumaOff = currRow * w
                                let hasNext = (currRow + 1) < curr.height

                                var c = c0
                                while c < c1 {
                                    if activeColLookup[c] {
                                        let off = c * 4
                                        zeroDiff += abs(Int(pRGBA[pRowZeroOff + off]) - Int(cRGBA[cRowOff + off]))
                                            + abs(Int(pRGBA[pRowZeroOff + off + 1]) - Int(cRGBA[cRowOff + off + 1]))
                                            + abs(Int(pRGBA[pRowZeroOff + off + 2]) - Int(cRGBA[cRowOff + off + 2]))

                                        shiftedDiff += abs(Int(pRGBA[pRowShiftOff + off]) - Int(cRGBA[cRowOff + off]))
                                            + abs(Int(pRGBA[pRowShiftOff + off + 1]) - Int(cRGBA[cRowOff + off + 1]))
                                            + abs(Int(pRGBA[pRowShiftOff + off + 2]) - Int(cRGBA[cRowOff + off + 2]))

                                        if hasNext {
                                            yGrad += abs(Int(cLuma[(currRow + 1) * w + c]) - Int(cLuma[cLumaOff + c]))
                                        }
                                        n += 1
                                    }
                                    c += cStep
                                }
                                r += rStep
                            }

                            guard n >= 4 else { continue }
                            let zMAD = Double(zeroDiff) / Double(n * 3)
                            let sMAD = Double(shiftedDiff) / Double(n * 3)
                            let avgYGrad = Double(yGrad) / Double(n)

                            // Ignore static blocks (zMAD < 1.5) and textureless flat blocks (avgYGrad < 1.2)
                            guard zMAD >= 1.5 && avgYGrad >= 1.2 else { continue }

                            validBlockCount += 1
                            let weight = min(40.0, avgYGrad)
                            totalWeight += weight

                            if sMAD <= blockThreshold && sMAD < zMAD * 0.78 {
                                agreeingWeight += weight
                                agreeingBands.insert(br / max(1, blockRows / 4))
                                if let last = lastAgreeingCell {
                                    if abs(last.0 - br) + abs(last.1 - bc) >= 2 {
                                        nonAdjacentAgreeing += 1
                                        lastAgreeingCell = (br, bc)
                                    }
                                } else {
                                    nonAdjacentAgreeing = 1
                                    lastAgreeingCell = (br, bc)
                                }
                            }
                        }
                    }
                }
            }
        }

        if validBlockCount >= 3 {
            let ratio = agreeingWeight / max(1e-6, totalWeight)
            if ratio >= 0.70 && agreeingBands.count >= 2 && nonAdjacentAgreeing >= 2 {
                return .accepted
            }
            return .rejected
        }

        // Sparse-content path (e.g., single distinct card/object on clean white page):
        // Require exact localized match, clear separation from ALL competing shifts in both directions.
        guard match.localizedPixelCount >= 48,
              match.localizedMAD <= 1.5,
              match.localizedNCC >= 0.96 else {
            return .rejected
        }
        for other in allDownPeaks where abs(other.dy - match.dy) > 2 {
            if other.localizedMAD <= match.localizedMAD + 6.0 && other.localizedNCC >= 0.85 {
                return .ambiguous
            }
        }
        for other in allUpPeaks {
            if other.localizedMAD <= match.localizedMAD + 6.0 && other.localizedNCC >= 0.85 {
                return .ambiguous
            }
        }
        return .accepted
    }

    // MARK: - Improved Seam Selection (5-row band + text-line preservation + trim=0 support)

    private func findOptimalSeamTrim(
        prev: FrameData,
        curr: FrameData,
        prevBodyEnd: Int,
        joinRowCurr: Int,
        maxTrim: Int,
        activeSpans: [Range<Int>]
    ) -> Int {
        guard maxTrim > 0 else { return 0 }
        let totalSpanW = activeSpans.reduce(0) { $0 + $1.count }
        let colStep = max(2, totalSpanW / 200)

        var bestTrim = 0
        var bestScore = Double.infinity

        for trim in 0...maxTrim {
            let rPrev = prevBodyEnd - trim
            let rCurr = joinRowCurr - trim
            guard rPrev >= 1, rCurr >= 1, rPrev <= prev.height, rCurr <= curr.height else { continue }

            // Evaluate 5-row neighborhood [-2...+2] continuity where indices are valid
            var bandErr = 0.0
            var bandSamples = 0
            for offset in -2...2 {
                let rp = rPrev + offset
                let rc = rCurr + offset
                if rp >= 0 && rp < prev.height && rc >= 0 && rc < curr.height {
                    bandErr += rowRGBMAD(prev: prev, rowA: rp, curr: curr, rowB: rc, activeSpans: activeSpans, colStep: colStep)
                    bandSamples += 1
                }
            }
            guard bandSamples > 0 else { continue }
            let meanBandErr = bandErr / Double(bandSamples)

            // Evaluate vertical gradient across the exact cut boundary (penalize cutting mid-glyph)
            let cutGrad: Double
            if rCurr < curr.height {
                cutGrad = rowRGBMAD(prev: curr, rowA: rCurr - 1, curr: curr, rowB: rCurr, activeSpans: activeSpans, colStep: colStep)
            } else {
                cutGrad = 0
            }

            let score = meanBandErr * 2.0 + 0.25 * cutGrad
            if score < bestScore {
                bestScore = score
                bestTrim = trim
            }
        }
        return bestTrim
    }

    // MARK: - Frame Normalization, Strip Extraction & Reference Reconstruction

    private static func preferredSDRColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace, cs.model == .rgb {
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private func computeActiveXBounds(width: Int) -> (left: Int, right: Int) {
        let leftMargin = min(4, max(0, width / 20))
        let scaledScrollbar = Int((24.0 * configuration.scaleFactor).rounded())
        let rightMargin = max(min(scaledScrollbar, width / 10), leftMargin)
        let xLeft = leftMargin
        let xRight = max(xLeft + 16, width - rightMargin)
        if xRight - xLeft < max(16, width / 2) {
            return (0, width)
        }
        return (xLeft, min(width, xRight))
    }

    private func extractFrameData(from image: CGImage, colorSpace: CGColorSpace) -> FrameData? {
        let w = image.width
        let h = image.height
        guard let byteCount = checkedByteCount(width: w, height: h, bytesPerPixel: 4) else { return nil }
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: byteCount)

        let rendered: Bool = rgba.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: Self.rgbaBitmapInfo
                  ) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard rendered else { return nil }
        return buildFrameData(fromRGBA: rgba, width: w, height: h)
    }

    private func buildFrameData(fromRGBA rgba: [UInt8], width w: Int, height h: Int) -> FrameData {
        let bytesPerRow = w * 4
        let (xLeft, xRight) = computeActiveXBounds(width: w)
        let activeW = max(1, xRight - xLeft)
        let bands = Self.coarseBandCount

        var luma = [UInt8](repeating: 0, count: w * h)
        var coarseBands = [Float](repeating: 0, count: h * bands)

        var bucketStarts = [Int](repeating: xLeft, count: bands + 1)
        for b in 0...bands {
            bucketStarts[b] = xLeft + (activeW * b) / bands
        }

        rgba.withUnsafeBufferPointer { rgbaBuf in
            luma.withUnsafeMutableBufferPointer { lumaBuf in
                coarseBands.withUnsafeMutableBufferPointer { bandBuf in
                    guard let src = rgbaBuf.baseAddress,
                          let dstLuma = lumaBuf.baseAddress,
                          let dstBand = bandBuf.baseAddress else { return }

                    for r in 0..<h {
                        let rowRGBA = r * bytesPerRow
                        let rowLuma = r * w
                        for c in 0..<w {
                            let p = rowRGBA + c * 4
                            let y = (77 * Int(src[p]) + 150 * Int(src[p + 1]) + 29 * Int(src[p + 2])) >> 8
                            dstLuma[rowLuma + c] = UInt8(truncatingIfNeeded: y)
                        }

                        let bandOffset = r * bands
                        for b in 0..<bands {
                            let c0 = bucketStarts[b]
                            let c1 = max(c0 + 1, bucketStarts[b + 1])
                            var sum = 0
                            var c = c0
                            let step = max(1, (c1 - c0) / 32)
                            var count = 0
                            while c < c1 {
                                sum += Int(dstLuma[rowLuma + c])
                                count += 1
                                c += step
                            }
                            dstBand[bandOffset + b] = Float(sum) / Float(max(1, count))
                        }
                    }
                }
            }
        }

        return FrameData(
            width: w,
            height: h,
            rgba: rgba,
            luma: luma,
            coarseBands: coarseBands,
            xLeft: xLeft,
            xRight: xRight
        )
    }

    private func copyPixelStrip(from rgba: [UInt8], width: Int, rowStart: Int, rowCount: Int) -> OwnedPixelStrip? {
        guard rowStart >= 0, rowCount > 0 else { return nil }
        let bytesPerRow = width * 4
        let byteStart = rowStart * bytesPerRow
        let byteCount = rowCount * bytesPerRow
        guard byteStart + byteCount <= rgba.count else { return nil }

        let copied = rgba.withUnsafeBytes { raw -> Data in
            Data(bytes: raw.baseAddress!.advanced(by: byteStart), count: byteCount)
        }
        return OwnedPixelStrip(width: width, storedHeight: rowCount, visibleHeight: rowCount, pixels: copied)
    }

    /// Reconstructs the latest `frameWidth x frameHeight` reference frame directly from the retained strips + footer,
    /// eliminating the need to keep 40 full RGBA+luma copies in `undoStack`!
    private func reconstructReferenceFrameFromTail() -> FrameData? {
        guard frameWidth > 0, frameHeight > 0, !strips.isEmpty else { return nil }
        let bytesPerRow = frameWidth * 4
        guard let frameBytes = checkedByteCount(width: frameWidth, height: frameHeight, bytesPerPixel: 4) else { return nil }
        var rgba = [UInt8](repeating: 0, count: frameBytes)

        let bodyTotal = strips.reduce(0) { $0 + $1.visibleHeight }
        let topH = min(stickyTop, frameHeight)
        let botH = min(footerStrip?.visibleHeight ?? 0, frameHeight - topH)
        let neededBodyH = frameHeight - topH - botH
        let bodyStartGlobal = max(0, bodyTotal - neededBodyH)

        rgba.withUnsafeMutableBytes { dstPtr in
            guard let dst = dstPtr.baseAddress else { return }

            // 1. Copy sticky header rows [0 ..< topH] from strip 0
            if topH > 0, let s0 = strips.first {
                let copyH = min(topH, s0.storedHeight)
                s0.pixels.withUnsafeBytes { src in
                    _ = memcpy(dst, src.baseAddress!, copyH * bytesPerRow)
                }
            }

            // 2. Copy tail body rows [bodyStartGlobal ..< bodyTotal] across strips into [topH ..< topH + neededBodyH]
            var globalCursor = 0
            var dstRow = topH
            for strip in strips {
                let stripStart = globalCursor
                let stripEnd = globalCursor + strip.visibleHeight
                globalCursor = stripEnd

                let overlapStart = max(stripStart, bodyStartGlobal)
                let overlapEnd = min(stripEnd, bodyStartGlobal + neededBodyH)
                if overlapEnd > overlapStart {
                    let localStart = overlapStart - stripStart
                    let count = overlapEnd - overlapStart
                    strip.pixels.withUnsafeBytes { src in
                        _ = memcpy(
                            dst.advanced(by: dstRow * bytesPerRow),
                            src.baseAddress!.advanced(by: localStart * bytesPerRow),
                            count * bytesPerRow
                        )
                    }
                    dstRow += count
                }
            }

            // 3. Copy sticky footer rows at bottom [frameHeight - botH ..< frameHeight]
            if botH > 0, let footer = footerStrip {
                footer.pixels.withUnsafeBytes { src in
                    _ = memcpy(
                        dst.advanced(by: (frameHeight - botH) * bytesPerRow),
                        src.baseAddress!,
                        botH * bytesPerRow
                    )
                }
            }
        }

        return buildFrameData(fromRGBA: rgba, width: frameWidth, height: frameHeight)
    }

    // MARK: - Low-Level Pixel Helpers

    private func computeLumaBlockCheck(
        lumaA: [UInt8],
        lumaB: [UInt8],
        width: Int,
        height: Int,
        xLeft: Int,
        xRight: Int
    ) -> (meanMAD: Double, maxBlockMAD: Double) {
        let blockRows = min(8, max(1, height / 32))
        let blockCols = min(4, max(1, (xRight - xLeft) / 40))
        let bH = max(1, height / blockRows)
        let bW = max(1, (xRight - xLeft) / blockCols)
        var bSum = [Int](repeating: 0, count: blockRows * blockCols)
        var bCnt = [Int](repeating: 0, count: blockRows * blockCols)
        let rStep = max(1, height / 96)
        let cStep = max(1, (xRight - xLeft) / 96)

        var total = 0
        var n = 0
        var r = 0
        while r < height {
            let br = min(blockRows - 1, r / bH)
            let off = r * width
            var c = xLeft
            while c < xRight {
                let d = abs(Int(lumaA[off + c]) - Int(lumaB[off + c]))
                total += d
                n += 1
                let bc = min(blockCols - 1, (c - xLeft) / bW)
                bSum[br * blockCols + bc] += d
                bCnt[br * blockCols + bc] += 1
                c += cStep
            }
            r += rStep
        }
        var maxBMAD = 0.0
        for i in 0..<bSum.count where bCnt[i] > 0 {
            let m = Double(bSum[i]) / Double(bCnt[i])
            if m > maxBMAD { maxBMAD = m }
        }
        return (Double(total) / Double(max(1, n)), maxBMAD)
    }

    private func rowRGBMAD(
        prev: FrameData,
        rowA: Int,
        curr: FrameData,
        rowB: Int,
        activeSpans: [Range<Int>],
        colStep: Int
    ) -> Double {
        let bytesPerRow = curr.width * 4
        let offA = rowA * bytesPerRow
        let offB = rowB * bytesPerRow

        var sum = 0
        var count = 0

        prev.rgba.withUnsafeBufferPointer { bufA in
            curr.rgba.withUnsafeBufferPointer { bufB in
                guard let a = bufA.baseAddress, let b = bufB.baseAddress else { return }
                for span in activeSpans {
                    var c = span.lowerBound
                    while c < span.upperBound {
                        let pA = offA + c * 4
                        let pB = offB + c * 4
                        sum += abs(Int(a[pA]) - Int(b[pB]))
                            + abs(Int(a[pA + 1]) - Int(b[pB + 1]))
                            + abs(Int(a[pA + 2]) - Int(b[pB + 2]))
                        count += 1
                        c += colStep
                    }
                }
            }
        }
        return Double(sum) / Double(max(1, count * 3))
    }

    private func rowLumaMinMax(
        frame: FrameData,
        row: Int,
        activeSpans: [Range<Int>],
        colStep: Int
    ) -> (min: Int, max: Int) {
        let off = row * frame.width
        var lo = 255
        var hi = 0
        frame.luma.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for span in activeSpans {
                var c = span.lowerBound
                while c < span.upperBound {
                    let v = Int(base[off + c])
                    if v < lo { lo = v }
                    if v > hi { hi = v }
                    c += colStep
                }
            }
        }
        return (lo, hi)
    }

    private func makeSourceRowRangeCGImage(rowStart: Int, rowCount: Int) -> CGImage? {
        guard rowStart >= 0, rowCount > 0, rowStart + rowCount <= cachedTotalHeight else { return nil }
        let bytesPerRow = frameWidth * 4
        guard let totalBytes = checkedByteCount(width: frameWidth, height: rowCount, bytesPerPixel: 4) else { return nil }
        var slice = Data(count: totalBytes)
        var written = 0

        slice.withUnsafeMutableBytes { dstPtr in
            guard let dst = dstPtr.baseAddress else { return }
            var globalRow = 0

            func consume(_ strip: OwnedPixelStrip, visible: Int) {
                let start = globalRow
                let end = globalRow + visible
                globalRow = end
                let ov0 = max(start, rowStart)
                let ov1 = min(end, rowStart + rowCount)
                guard ov1 > ov0 else { return }
                let localStart = ov0 - start
                let count = ov1 - ov0
                strip.pixels.withUnsafeBytes { src in
                    _ = memcpy(
                        dst.advanced(by: written * bytesPerRow),
                        src.baseAddress!.advanced(by: localStart * bytesPerRow),
                        count * bytesPerRow
                    )
                }
                written += count
            }

            for s in strips { consume(s, visible: s.visibleHeight) }
            if let f = footerStrip { consume(f, visible: f.visibleHeight) }
        }

        guard written == rowCount, let provider = CGDataProvider(data: slice as CFData) else { return nil }
        return CGImage(
            width: frameWidth,
            height: rowCount,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: sourceColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: Self.rgbaBitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func drawStitchedContentRounded(into ctx: CGContext, targetWidth: Int, targetHeight: Int) -> Bool {
        let totalPx = cachedTotalHeight
        guard totalPx > 0 else { return false }
        let scale = Double(targetHeight) / Double(totalPx)

        // Draw in clean chunks of at most 2048 source rows using exact cumulative rounded boundaries
        // so sub-pixel strips never overlap or leave 1px hairlines.
        var srcCursor = 0
        var prevDestY = 0

        while srcCursor < totalPx {
            let chunkH = min(2048, totalPx - srcCursor)
            let nextSrc = srcCursor + chunkH
            let nextDestY = (nextSrc == totalPx)
                ? targetHeight
                : min(targetHeight, Int((Double(nextSrc) * scale).rounded()))
            let drawH = nextDestY - prevDestY
            if drawH > 0 {
                guard let img = makeSourceRowRangeCGImage(rowStart: srcCursor, rowCount: chunkH) else {
                    return false
                }
                let cgY = targetHeight - nextDestY
                ctx.draw(img, in: CGRect(x: 0, y: cgY, width: targetWidth, height: drawH))
                prevDestY = nextDestY
            }
            srcCursor = nextSrc
        }
        return prevDestY == targetHeight
    }

    private func recomputeCachedTotalHeight() {
        let bodySum = strips.reduce(0) { $0 + $1.visibleHeight }
        cachedTotalHeight = bodySum + (footerStrip?.visibleHeight ?? 0)
    }

    private func checkedByteCount(width: Int, height: Int, bytesPerPixel: Int) -> Int? {
        guard width >= 0, height >= 0, bytesPerPixel > 0 else { return nil }
        let (rowBytes, ov1) = width.multipliedReportingOverflow(by: bytesPerPixel)
        guard !ov1 else { return nil }
        let (total, ov2) = rowBytes.multipliedReportingOverflow(by: height)
        guard !ov2 else { return nil }
        return total
    }
}
