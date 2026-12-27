import AppKit
import CoreGraphics
import Foundation

/// Integer pixel dimensions for a captured surface or region.
public struct PixelSize: Sendable, Equatable, Hashable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public init?(validatingWidth width: Int, height: Int) {
        guard width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
    }

    public var isValid: Bool {
        width > 0 && height > 0
    }
}

/// Safe-area insets (e.g. notch / menu bar) expressed in AppKit logical points.
public struct DisplaySafeInsets: Sendable, Equatable, Hashable {
    public let top: CGFloat
    public let left: CGFloat
    public let bottom: CGFloat
    public let right: CGFloat

    public static let zero = DisplaySafeInsets(top: 0, left: 0, bottom: 0, right: 0)

    public init(top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat) {
        self.top = max(0, top.isFinite ? top : 0)
        self.left = max(0, left.isFinite ? left : 0)
        self.bottom = max(0, bottom.isFinite ? bottom : 0)
        self.right = max(0, right.isFinite ? right : 0)
    }
}

/// Immutable snapshot of a single display's geometry in both AppKit and CoreGraphics global spaces.
public struct DisplayDescriptor: Sendable, Equatable, Hashable {
    public let displayID: UInt32
    /// Display frame in AppKit global coordinates (origin at bottom-left of primary screen, +Y up).
    public let appKitFrame: CGRect
    /// Visible frame (excluding menu bar / Dock) in AppKit global coordinates.
    public let appKitVisibleFrame: CGRect
    /// Display frame in CoreGraphics / ScreenCaptureKit global coordinates (origin at top-left of primary screen, +Y down).
    public let cgFrame: CGRect
    /// Native backing scale factor (e.g. 2.0 for Retina, 1.0 for non-Retina).
    public let backingScaleFactor: CGFloat
    /// Whether this display is the primary display (`CGMainDisplayID()`).
    public let isPrimary: Bool
    /// Hardware safe area insets (e.g. notch top inset on built-in displays).
    public let safeAreaInsets: DisplaySafeInsets

    public var isValid: Bool {
        displayID != 0
            && appKitFrame.width > 0 && appKitFrame.height > 0
            && cgFrame.width > 0 && cgFrame.height > 0
            && backingScaleFactor.isFinite && backingScaleFactor >= 1.0
    }

    /// Safe interactive rect in display-local AppKit coordinates (bottom-left origin),
    /// intersecting `appKitVisibleFrame` with `appKitFrame` and subtracting `safeAreaInsets`.
    public var localSafeAppKitRect: CGRect {
        let visibleInDisplay = appKitVisibleFrame.intersection(appKitFrame)
        let baseGlobal = visibleInDisplay.isNull || visibleInDisplay.isEmpty ? appKitFrame : visibleInDisplay
        let localX = baseGlobal.minX - appKitFrame.minX
        let localY = baseGlobal.minY - appKitFrame.minY
        let localMaxX = baseGlobal.maxX - appKitFrame.minX
        let localMaxY = baseGlobal.maxY - appKitFrame.minY

        let insetMinX = max(localX, safeAreaInsets.left)
        let insetMinY = max(localY, safeAreaInsets.bottom)
        let insetMaxX = min(localMaxX, appKitFrame.width - safeAreaInsets.right)
        let insetMaxY = min(localMaxY, appKitFrame.height - safeAreaInsets.top)
        guard insetMaxX > insetMinX, insetMaxY > insetMinY else {
            return CGRect(origin: .zero, size: appKitFrame.size)
        }
        return CGRect(x: insetMinX, y: insetMinY, width: insetMaxX - insetMinX, height: insetMaxY - insetMinY)
    }

    public init(
        displayID: UInt32,
        appKitFrame: CGRect,
        appKitVisibleFrame: CGRect? = nil,
        cgFrame: CGRect,
        backingScaleFactor: CGFloat,
        isPrimary: Bool,
        safeAreaInsets: DisplaySafeInsets = .zero
    ) {
        self.displayID = displayID
        self.appKitFrame = appKitFrame.standardized
        self.appKitVisibleFrame = (appKitVisibleFrame ?? appKitFrame).standardized
        self.cgFrame = cgFrame.standardized
        self.backingScaleFactor = backingScaleFactor.isFinite ? max(1.0, backingScaleFactor) : 1.0
        self.isPrimary = isPrimary
        self.safeAreaInsets = safeAreaInsets
    }
}

/// Multi-display coordinate conversion engine anchored strictly on the primary display's height `H0`.
public struct DisplayLayout: Sendable, Equatable {
    public let displays: [DisplayDescriptor]
    public let primaryHeight: CGFloat
    public let hasPrimaryDisplay: Bool

    public init(displays: [DisplayDescriptor]) {
        // Deduplicate by displayID and drop invalid zero-ID / zero-dimension entries.
        var seen = Set<UInt32>()
        var valid: [DisplayDescriptor] = []
        valid.reserveCapacity(displays.count)
        for d in displays where d.isValid {
            if seen.insert(d.displayID).inserted {
                valid.append(d)
            }
        }
        self.displays = valid

        if let primary = valid.first(where: { $0.isPrimary }) {
            self.primaryHeight = primary.appKitFrame.height
            self.hasPrimaryDisplay = true
        } else if let originZero = valid.first(where: { abs($0.appKitFrame.origin.x) < 0.5 && abs($0.appKitFrame.origin.y) < 0.5 }) {
            self.primaryHeight = originZero.appKitFrame.height
            self.hasPrimaryDisplay = true
        } else {
            self.primaryHeight = 0
            self.hasPrimaryDisplay = false
        }
    }

    /// Convenience builder from CoreGraphics display bounds & scales (for tests and headless tools).
    public static func fromCGDisplays(
        _ entries: [(displayID: UInt32, cgFrame: CGRect, scale: CGFloat, isPrimary: Bool)],
        visibleInsets: [UInt32: DisplaySafeInsets] = [:],
        safeInsets: [UInt32: DisplaySafeInsets] = [:]
    ) -> DisplayLayout {
        let validEntries = entries.filter { $0.displayID != 0 && $0.cgFrame.width > 0 && $0.cgFrame.height > 0 }
        let primaryH: CGFloat = validEntries.first(where: { $0.isPrimary })?.cgFrame.height
            ?? validEntries.first(where: { abs($0.cgFrame.origin.x) < 0.5 && abs($0.cgFrame.origin.y) < 0.5 })?.cgFrame.height
            ?? 0

        let descriptors = validEntries.map { entry -> DisplayDescriptor in
            let akY = primaryH - (entry.cgFrame.origin.y + entry.cgFrame.height)
            let akFrame = CGRect(
                x: entry.cgFrame.origin.x,
                y: akY,
                width: entry.cgFrame.width,
                height: entry.cgFrame.height
            )
            let visInset = visibleInsets[entry.displayID] ?? .zero
            let visFrame = CGRect(
                x: akFrame.minX + visInset.left,
                y: akFrame.minY + visInset.bottom,
                width: max(1, akFrame.width - visInset.left - visInset.right),
                height: max(1, akFrame.height - visInset.top - visInset.bottom)
            )
            return DisplayDescriptor(
                displayID: entry.displayID,
                appKitFrame: akFrame,
                appKitVisibleFrame: visFrame,
                cgFrame: entry.cgFrame,
                backingScaleFactor: entry.scale,
                isPrimary: entry.isPrimary,
                safeAreaInsets: safeInsets[entry.displayID] ?? .zero
            )
        }
        return DisplayLayout(displays: descriptors)
    }

    /// Captures the live macOS display layout on the main actor, skipping invalid and mirrored secondary displays.
    @MainActor
    public static func currentSystemLayout() -> DisplayLayout {
        let mainID = CGMainDisplayID()
        let screens = NSScreen.screens
        var descriptors: [DisplayDescriptor] = []
        descriptors.reserveCapacity(screens.count)

        for screen in screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = number.uint32Value
            guard displayID != 0 else { continue }
            // Deduplicate hardware-mirrored secondary displays (mirroring another active display).
            let mirroredMaster = CGDisplayMirrorsDisplay(displayID)
            if mirroredMaster != kCGNullDirectDisplay && mirroredMaster != displayID {
                continue
            }

            let cgBounds = CGDisplayBounds(displayID)
            guard cgBounds.width > 0, cgBounds.height > 0,
                  screen.frame.width > 0, screen.frame.height > 0 else {
                continue
            }
            let scale = screen.backingScaleFactor
            guard scale.isFinite, scale >= 1.0 else { continue }

            let insets = screen.safeAreaInsets
            let safe = DisplaySafeInsets(
                top: insets.top,
                left: insets.left,
                bottom: insets.bottom,
                right: insets.right
            )

            descriptors.append(
                DisplayDescriptor(
                    displayID: displayID,
                    appKitFrame: screen.frame,
                    appKitVisibleFrame: screen.visibleFrame,
                    cgFrame: cgBounds,
                    backingScaleFactor: scale,
                    isPrimary: displayID == mainID,
                    safeAreaInsets: safe
                )
            )
        }
        return DisplayLayout(displays: descriptors)
    }

    // MARK: - Bidirectional Global Coordinate Conversions

    public func appKitToCG(rect: CGRect) -> CGRect {
        let standardized = rect.standardized
        return CGRect(
            x: standardized.origin.x,
            y: primaryHeight - (standardized.origin.y + standardized.height),
            width: standardized.width,
            height: standardized.height
        )
    }

    public func cgToAppKit(rect: CGRect) -> CGRect {
        let standardized = rect.standardized
        return CGRect(
            x: standardized.origin.x,
            y: primaryHeight - (standardized.origin.y + standardized.height),
            width: standardized.width,
            height: standardized.height
        )
    }

    public func appKitToCG(point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    public func cgToAppKit(point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    // MARK: - Display Lookup & Clamping (Half-Open Interval Semantics)

    public func display(id: UInt32) -> DisplayDescriptor? {
        guard id != 0 else { return nil }
        return displays.first { $0.displayID == id }
    }

    /// Looks up the display containing `point` using half-open `[min, max)` first,
    /// falling back to exact edge membership (`min <= p <= max`) without ever jumping gaps.
    public func display(containingAppKitPoint point: CGPoint) -> DisplayDescriptor? {
        guard point.x.isFinite && point.y.isFinite else { return nil }
        if let halfOpen = displays.first(where: {
            point.x >= $0.appKitFrame.minX && point.x < $0.appKitFrame.maxX &&
            point.y >= $0.appKitFrame.minY && point.y < $0.appKitFrame.maxY
        }) {
            return halfOpen
        }
        return displays.first {
            point.x >= $0.appKitFrame.minX && point.x <= $0.appKitFrame.maxX &&
            point.y >= $0.appKitFrame.minY && point.y <= $0.appKitFrame.maxY
        }
    }

    public func display(containingCGPoint point: CGPoint) -> DisplayDescriptor? {
        guard point.x.isFinite && point.y.isFinite else { return nil }
        if let halfOpen = displays.first(where: {
            point.x >= $0.cgFrame.minX && point.x < $0.cgFrame.maxX &&
            point.y >= $0.cgFrame.minY && point.y < $0.cgFrame.maxY
        }) {
            return halfOpen
        }
        return displays.first {
            point.x >= $0.cgFrame.minX && point.x <= $0.cgFrame.maxX &&
            point.y >= $0.cgFrame.minY && point.y <= $0.cgFrame.maxY
        }
    }

    /// Returns the display sharing the largest non-empty intersection area with `rect`.
    /// Returns `nil` when `rect` lies strictly in inter-display dead space.
    public func display(forBestOverlapWithAppKitRect rect: CGRect) -> DisplayDescriptor? {
        let std = rect.standardized
        guard std.width > 0, std.height > 0 else { return nil }
        var best: DisplayDescriptor?
        var bestArea: CGFloat = 0

        for display in displays {
            let intersection = std.intersection(display.appKitFrame)
            if !intersection.isNull && !intersection.isEmpty {
                let area = intersection.width * intersection.height
                if area > bestArea {
                    bestArea = area
                    best = display
                }
            }
        }
        return best
    }

    public func clampedAppKitRect(_ rect: CGRect, to display: DisplayDescriptor) -> CGRect {
        let intersection = rect.standardized.intersection(display.appKitFrame)
        guard !intersection.isNull && !intersection.isEmpty else {
            return .zero
        }
        return intersection
    }

    public func clampedCGRect(_ rect: CGRect, to display: DisplayDescriptor) -> CGRect {
        let intersection = rect.standardized.intersection(display.cgFrame)
        guard !intersection.isNull && !intersection.isEmpty else {
            return .zero
        }
        return intersection
    }

    // MARK: - Display-Local Source Rect & Unified Pixel Sizing

    public func displayLocalSourceRect(fromAppKitRect appKitRect: CGRect, on display: DisplayDescriptor) -> CGRect {
        let cgRect = appKitToCG(rect: appKitRect)
        return displayLocalSourceRect(fromCGRect: cgRect, on: display)
    }

    public func displayLocalSourceRect(fromCGRect cgRect: CGRect, on display: DisplayDescriptor) -> CGRect {
        let clamped = clampedCGRect(cgRect, to: display)
        guard !clamped.isEmpty else { return .zero }
        return CGRect(
            x: clamped.minX - display.cgFrame.minX,
            y: clamped.minY - display.cgFrame.minY,
            width: clamped.width,
            height: clamped.height
        )
    }

    public func displayLocalSourceRect(fromLocalAppKitRect localRect: CGRect, on display: DisplayDescriptor) -> CGRect {
        let bounds = CGRect(origin: .zero, size: display.appKitFrame.size)
        let clamped = localRect.standardized.intersection(bounds)
        guard !clamped.isNull && !clamped.isEmpty else { return .zero }
        return CGRect(
            x: clamped.minX,
            y: bounds.height - clamped.maxY,
            width: clamped.width,
            height: clamped.height
        )
    }

    /// Snaps a local AppKit rect onto exact backing pixel boundaries for `display` (preserves 0.5pt precision on 2x displays).
    public func alignLocalRectToBackingGrid(_ localRect: CGRect, on display: DisplayDescriptor) -> CGRect {
        let scale = max(1.0, display.backingScaleFactor)
        let std = localRect.standardized
        let minX = (std.minX * scale).rounded() / scale
        let minY = (std.minY * scale).rounded() / scale
        let maxX = (std.maxX * scale).rounded() / scale
        let maxY = (std.maxY * scale).rounded() / scale
        let bounds = CGRect(origin: .zero, size: display.appKitFrame.size)
        let aligned = CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        let clipped = aligned.intersection(bounds)
        return clipped.isNull || clipped.isEmpty ? .zero : clipped
    }

    /// Computes native pixel dimensions using unified half-open boundary rounding so `nativePixelSize`
    /// and `pixelCropRect` match exactly (`<= 1 px` even under fractional inputs).
    public func nativePixelSize(forSourceRect sourceRect: CGRect, on display: DisplayDescriptor) -> PixelSize? {
        guard !sourceRect.isNull && !sourceRect.isEmpty, display.isValid else { return nil }
        let scale = display.backingScaleFactor
        let x0 = Int((sourceRect.minX * scale).rounded())
        let x1 = Int((sourceRect.maxX * scale).rounded())
        let y0 = Int((sourceRect.minY * scale).rounded())
        let y1 = Int((sourceRect.maxY * scale).rounded())
        return PixelSize(validatingWidth: x1 - x0, height: y1 - y0)
    }

    /// Computes the exact pixel crop rectangle inside a full-display `CGImage` (top-left origin).
    /// Returns `.zero` when input or intersection is empty.
    public func pixelCropRect(
        forSourceRect sourceRect: CGRect,
        on display: DisplayDescriptor,
        imagePixelWidth: Int,
        imagePixelHeight: Int
    ) -> CGRect {
        guard display.isValid,
              imagePixelWidth > 0, imagePixelHeight > 0,
              !sourceRect.isNull, !sourceRect.isEmpty else {
            return .zero
        }

        let scaleX = CGFloat(imagePixelWidth) / display.cgFrame.width
        let scaleY = CGFloat(imagePixelHeight) / display.cgFrame.height

        let minX = max(0, min(imagePixelWidth, Int((sourceRect.minX * scaleX).rounded())))
        let minY = max(0, min(imagePixelHeight, Int((sourceRect.minY * scaleY).rounded())))
        let maxX = max(0, min(imagePixelWidth, Int((sourceRect.maxX * scaleX).rounded())))
        let maxY = max(0, min(imagePixelHeight, Int((sourceRect.maxY * scaleY).rounded())))

        guard maxX > minX, maxY > minY else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

// MARK: - Window Identity & Unified Capture Surface Model

/// Privacy-minimal on-screen window candidate combining CG Z-order with SCK shareability.
/// Intentionally does NOT retain window titles.
public struct WindowCandidate: Sendable, Equatable, Hashable {
    public let windowID: CGWindowID
    public let processID: pid_t
    /// Complete window frame in CoreGraphics global coordinates (top-left primary, Y-down).
    public let fullCGFrame: CGRect
    /// Visible hit region on `displayID` in display-local AppKit coordinates (bottom-left origin).
    public let visibleHitRect: CGRect
    public let displayID: UInt32

    public init(
        windowID: CGWindowID,
        processID: pid_t,
        fullCGFrame: CGRect,
        visibleHitRect: CGRect,
        displayID: UInt32
    ) {
        self.windowID = windowID
        self.processID = processID
        self.fullCGFrame = fullCGFrame.standardized
        self.visibleHitRect = visibleHitRect.standardized
        self.displayID = displayID
    }
}

/// Immutable captured image surface separating the outer transparent/shadow canvas
/// from the exact inner window body (`contentRectPx`) so annotations never corrupt shadows or corners.
public struct CaptureSurface: @unchecked Sendable {
    public enum Kind: Sendable, Equatable {
        case region
        case window(windowID: CGWindowID, processID: pid_t, includeShadow: Bool)

        public var isWindow: Bool {
            if case .window = self { return true }
            return false
        }

        public var includesShadow: Bool {
            if case .window(_, _, let shadow) = self { return shadow }
            return false
        }
    }

    public let image: CGImage
    /// Window/region body rectangle in top-left `image` pixel coordinates `(L, T, W, H)`.
    public let contentRectPx: CGRect
    /// Logical body size in points.
    public let logicalContentSize: CGSize
    public let backingScaleFactor: CGFloat
    public let colorSpaceName: String?
    public let kind: Kind
    public let revision: UInt64

    public var canvasPixelSize: PixelSize {
        PixelSize(width: image.width, height: image.height)
    }

    /// Actual pixels per logical point along the content body.
    public var actualBodyPixelsPerPoint: CGFloat {
        guard logicalContentSize.width > 0 else { return max(1.0, backingScaleFactor) }
        return max(1.0, contentRectPx.width / logicalContentSize.width)
    }

    /// Quartz bottom-left origin of the body rectangle inside `image` pixel space: `(L, canvasH - T - H)`.
    public var quartzContentOriginPx: CGPoint {
        CGPoint(
            x: contentRectPx.minX,
            y: CGFloat(image.height) - contentRectPx.minY - contentRectPx.height
        )
    }

    public init(
        image: CGImage,
        contentRectPx: CGRect? = nil,
        logicalContentSize: CGSize? = nil,
        backingScaleFactor: CGFloat = 2.0,
        kind: Kind = .region,
        revision: UInt64 = 1
    ) {
        self.image = image
        let fullRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let body = (contentRectPx ?? fullRect).standardized.intersection(fullRect)
        self.contentRectPx = (body.isNull || body.isEmpty) ? fullRect : body
        let safeScale = backingScaleFactor.isFinite ? max(1.0, backingScaleFactor) : 1.0
        self.backingScaleFactor = safeScale
        self.logicalContentSize = logicalContentSize ?? CGSize(
            width: self.contentRectPx.width / safeScale,
            height: self.contentRectPx.height / safeScale
        )
        self.colorSpaceName = image.colorSpace?.name as String?
        self.kind = kind
        self.revision = revision
    }

    /// Maps an unflipped AppKit view point inside `displayedBodyRect` to normalized top-left `[0, 1] x [0, 1]`.
    public static func normalizedTopLeftPoint(fromViewPoint pt: CGPoint, displayedBodyRect: CGRect) -> CGPoint {
        guard displayedBodyRect.width > 0, displayedBodyRect.height > 0 else { return .zero }
        let u = max(0, min(1, (pt.x - displayedBodyRect.minX) / displayedBodyRect.width))
        let v = max(0, min(1, (displayedBodyRect.maxY - pt.y) / displayedBodyRect.height))
        return CGPoint(x: u, y: v)
    }

    /// Maps normalized top-left `(u, v)` to top-left pixel coordinates inside the full canvas `(L + u*W, T + v*H)`.
    public func topLeftPixelPoint(fromNormalizedTopLeft uv: CGPoint) -> CGPoint {
        CGPoint(
            x: contentRectPx.minX + uv.x * contentRectPx.width,
            y: contentRectPx.minY + uv.y * contentRectPx.height
        )
    }

    /// Maps normalized top-left `(u, v)` to Quartz bottom-left pixel coordinates inside the full canvas.
    public func quartzPixelPoint(fromNormalizedTopLeft uv: CGPoint) -> CGPoint {
        let topLeft = topLeftPixelPoint(fromNormalizedTopLeft: uv)
        return CGPoint(x: topLeft.x, y: CGFloat(image.height) - topLeft.y)
    }

    /// Maps a normalized top-left rect `(u, v, w, h)` to Quartz bottom-left pixel coordinates inside the full canvas.
    public func quartzPixelRect(fromNormalizedTopLeft normRect: CGRect) -> CGRect {
        let std = normRect.standardized
        let x = contentRectPx.minX + std.minX * contentRectPx.width
        let w = std.width * contentRectPx.width
        let h = std.height * contentRectPx.height
        let yBottom = CGFloat(image.height) - contentRectPx.minY - (std.minY + std.height) * contentRectPx.height
        return CGRect(x: x, y: yBottom, width: w, height: h)
    }

    /// Computes where the body rect sits in view coordinates when the complete surface canvas is drawn inside `surfaceViewRect`.
    public func displayedBodyRect(whenSurfaceDrawnIn surfaceViewRect: CGRect) -> CGRect {
        guard image.width > 0, image.height > 0 else { return surfaceViewRect }
        let sx = surfaceViewRect.width / CGFloat(image.width)
        let sy = surfaceViewRect.height / CGFloat(image.height)
        let x = surfaceViewRect.minX + contentRectPx.minX * sx
        let y = surfaceViewRect.minY + quartzContentOriginPx.y * sy
        return CGRect(x: x, y: y, width: contentRectPx.width * sx, height: contentRectPx.height * sy)
    }

    /// Result of trimming purely transparent (`A == 0`) outer margin from a probed window capture canvas.
    public struct ShadowTrimResult: @unchecked Sendable {
        public let image: CGImage
        public let contentRectPx: CGRect
        public let alphaBoundingBoxPx: CGRect
        public let shadowTouchesEdge: Bool
    }

    /// Trims ONLY completely transparent (`A == 0`) outer margin while strictly preserving EVERY faint shadow pixel (`A >= 1`)
    /// plus up to `ceil(safetyMarginPoints * scale)` pixels of transparent breathing room.
    /// Also estimates the opaque/body bounding box (`A >= 128`) if `knownContentRectPx` is omitted.
    public static func trimTransparentOuterMargin(
        image: CGImage,
        knownContentRectPx: CGRect? = nil,
        safetyMarginPoints: CGFloat = 6.0,
        scale: CGFloat = 2.0
    ) -> ShadowTrimResult? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * h)
        let targetCS = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = rgba.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: targetCS,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard rendered else { return nil }

        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1

        var bodyMinX = w
        var bodyMinY = h
        var bodyMaxX = -1
        var bodyMaxY = -1

        rgba.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for y in 0..<h {
                let rowOff = y * bytesPerRow
                for x in 0..<w {
                    let a = base[rowOff + x * 4 + 3]
                    if a >= 1 {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                    if a >= 128 {
                        if x < bodyMinX { bodyMinX = x }
                        if x > bodyMaxX { bodyMaxX = x }
                        if y < bodyMinY { bodyMinY = y }
                        if y > bodyMaxY { bodyMaxY = y }
                    }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else { return nil }

        let touchesEdge = (minX == 0) || (minY == 0) || (maxX == w - 1) || (maxY == h - 1)
        let pad = max(0, Int(ceil(safetyMarginPoints * max(1.0, scale))))
        let cropMinX = max(0, minX - pad)
        let cropMinY = max(0, minY - pad)
        let cropMaxX = min(w, maxX + 1 + pad)
        let cropMaxY = min(h, maxY + 1 + pad)
        let cropW = cropMaxX - cropMinX
        let cropH = cropMaxY - cropMinY
        guard cropW > 0, cropH > 0 else { return nil }

        // Copy cropped pixels into a strictly independent buffer preserving source color space (never retaining parent image).
        let outBytesPerRow = cropW * 4
        var outBytes = Data(count: outBytesPerRow * cropH)
        outBytes.withUnsafeMutableBytes { dstPtr in
            rgba.withUnsafeBytes { srcPtr in
                guard let dst = dstPtr.baseAddress, let src = srcPtr.baseAddress else { return }
                for row in 0..<cropH {
                    let srcOff = (cropMinY + row) * bytesPerRow + cropMinX * 4
                    let dstOff = row * outBytesPerRow
                    memcpy(dst.advanced(by: dstOff), src.advanced(by: srcOff), outBytesPerRow)
                }
            }
        }

        guard let provider = CGDataProvider(data: outBytes as CFData),
              let trimmedImage = CGImage(
                width: cropW,
                height: cropH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: outBytesPerRow,
                space: targetCS,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }

        let detectedBody: CGRect
        if let known = knownContentRectPx, !known.isNull, !known.isEmpty {
            detectedBody = CGRect(
                x: max(0, known.minX - CGFloat(cropMinX)),
                y: max(0, known.minY - CGFloat(cropMinY)),
                width: min(CGFloat(cropW), known.width),
                height: min(CGFloat(cropH), known.height)
            )
        } else if bodyMaxX >= bodyMinX, bodyMaxY >= bodyMinY {
            detectedBody = CGRect(
                x: CGFloat(bodyMinX - cropMinX),
                y: CGFloat(bodyMinY - cropMinY),
                width: CGFloat(bodyMaxX - bodyMinX + 1),
                height: CGFloat(bodyMaxY - bodyMinY + 1)
            )
        } else {
            detectedBody = CGRect(x: 0, y: 0, width: cropW, height: cropH)
        }

        let alphaBox = CGRect(
            x: CGFloat(minX - cropMinX),
            y: CGFloat(minY - cropMinY),
            width: CGFloat(maxX - minX + 1),
            height: CGFloat(maxY - minY + 1)
        )

        return ShadowTrimResult(
            image: trimmedImage,
            contentRectPx: detectedBody,
            alphaBoundingBoxPx: alphaBox,
            shadowTouchesEdge: touchesEdge
        )
    }
}
