import CoreGraphics
import Foundation

/// Lightweight annotation tool types.
public enum AnnotationTool: String, CaseIterable, Sendable {
    case none
    case rectangle
    case arrow
    case mosaic
    case freehand
}

/// Redaction rendering style inside the mosaic/redaction tool.
public enum RedactionStyle: String, Codable, CaseIterable, Sendable {
    /// Pixelated mosaic sampling (aligned outward to exact pixel boundaries).
    case mosaic
    /// Solid opaque fill redaction (irreversible pixel replacement for sensitive credentials/numbers).
    case solid
}

/// Platform-independent sRGB color value for annotations.
public struct AnnotationColor: Equatable, Hashable, Sendable {
    public let r: CGFloat
    public let g: CGFloat
    public let b: CGFloat
    public let a: CGFloat

    public init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public static let red = AnnotationColor(r: 1.0, g: 0.271, b: 0.227)       // #FF453A
    public static let mint = AnnotationColor(r: 0.396, green: 0.878, blue: 0.694) // #65E0B1
    public static let orange = AnnotationColor(r: 1.0, g: 0.584, b: 0.0)      // #FF9500
    public static let blue = AnnotationColor(r: 0.039, g: 0.518, b: 1.0)      // #0A84FF
    public static let yellow = AnnotationColor(r: 1.0, g: 0.839, b: 0.039)    // #FFD60A
    public static let charcoal = AnnotationColor(r: 0.11, g: 0.125, b: 0.15)  // #1C2026 (ideal for solid redaction)
    public static let white = AnnotationColor(r: 0.965, g: 0.973, b: 0.984)   // #F6F8FB

    public static let presets: [AnnotationColor] = [.red, .mint, .orange, .blue, .yellow, .charcoal, .white]

    public var cgColor: CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    public var opaqueCGColor: CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

private extension AnnotationColor {
    init(r: CGFloat, green g: CGFloat, blue b: CGFloat, a: CGFloat = 1.0) {
        self.init(r: r, g: g, b: b, a: a)
    }
}

/// A single vector, mosaic, or solid redaction annotation stored in normalized top-left `[0, 1] x [0, 1]`
/// coordinates relative to the capture body (`CaptureSurface.contentRectPx`).
public struct AnnotationItem: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Normalized rectangle in top-left `[0, 1]` space.
        case rectangle(CGRect)
        /// Arrow from `start` to `end` in normalized top-left `[0, 1]` space.
        case arrow(start: CGPoint, end: CGPoint)
        /// Pixelated blur region in normalized top-left `[0, 1]` space, with block size in points.
        case mosaic(CGRect, blockSizePoints: CGFloat)
        /// Solid opaque redaction block in normalized top-left `[0, 1]` space (never leaks underlying pixels).
        case redaction(CGRect)
        /// Polyline points in normalized top-left `[0, 1]` space.
        case freehand([CGPoint])
    }

    public let kind: Kind
    public let color: AnnotationColor
    /// Stroke width in logical points (scaled by actual body pixels-per-point at render time).
    public let strokeWidthPoints: CGFloat

    public init(kind: Kind, color: AnnotationColor = .red, strokeWidthPoints: CGFloat = 3.0) {
        self.kind = kind
        self.color = color
        self.strokeWidthPoints = max(1.0, strokeWidthPoints.isFinite ? strokeWidthPoints : 3.0)
    }

    /// `true` if this annotation masks/obscures sensitive content (mosaic or solid redaction).
    public var isRedaction: Bool {
        switch kind {
        case .mosaic, .redaction:
            return true
        case .rectangle, .arrow, .freehand:
            return false
        }
    }

    /// Validates that the annotation has meaningful visible dimensions in logical points.
    public func hasMeaningfulGeometry(inLogicalSize logicalSize: CGSize) -> Bool {
        guard logicalSize.width > 0, logicalSize.height > 0 else { return false }
        switch kind {
        case .rectangle(let r), .mosaic(let r, _), .redaction(let r):
            let std = r.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !std.isNull && !std.isEmpty else { return false }
            return (std.width * logicalSize.width) >= 3.0 && (std.height * logicalSize.height) >= 3.0
        case .arrow(let s, let e):
            let dx = (e.x - s.x) * logicalSize.width
            let dy = (e.y - s.y) * logicalSize.height
            return hypot(dx, dy) >= 5.0
        case .freehand(let pts):
            guard pts.count >= 2 else { return false }
            var total: CGFloat = 0
            for i in 1..<pts.count {
                total += hypot((pts[i].x - pts[i - 1].x) * logicalSize.width, (pts[i].y - pts[i - 1].y) * logicalSize.height)
            }
            return total >= 2.0
        }
    }
}

/// Pure value-type undo + redo stack for annotations.
public struct AnnotationCanvasState: Equatable, Sendable {
    public private(set) var items: [AnnotationItem] = []
    private var redoStack: [AnnotationItem] = []

    public init(items: [AnnotationItem] = []) {
        self.items = items
    }

    public var canUndo: Bool { !items.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var isEmpty: Bool { items.isEmpty }
    public var hasAnyRedaction: Bool { items.contains { $0.isRedaction } }

    public mutating func append(_ item: AnnotationItem) {
        items.append(item)
        redoStack.removeAll()
    }

    @discardableResult
    public mutating func undo() -> AnnotationItem? {
        guard let last = items.popLast() else { return nil }
        redoStack.append(last)
        return last
    }

    @discardableResult
    public mutating func redo() -> AnnotationItem? {
        guard let item = redoStack.popLast() else { return nil }
        items.append(item)
        return item
    }

    public mutating func clear() {
        items.removeAll()
        redoStack.removeAll()
    }
}
