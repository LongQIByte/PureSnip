import CoreGraphics
import Foundation

/// Pure, unit-testable placement engine for the floating selection toolbar, dimension badge,
/// pixel loupe, and scrolling preview panel. Respects `visibleFrame`, notch safe areas,
/// Dock on any edge (bottom/left/right), and avoids overlapping handles or active cursors.
public enum HUDPlacement {

    public enum ToolbarEdge: String, Sendable, Equatable {
        case below
        case above
        case right
        case left
        case insideBottom
        case insideTop
        case hidden
    }

    public struct ToolbarInput: Sendable, Equatable {
        public let selectionRect: CGRect
        public let toolbarSize: CGSize
        public let viewBounds: CGRect
        /// Safe area inside `viewBounds` (intersecting `visibleFrame` and notch safeAreaInsets).
        public let safeAreaRect: CGRect
        public let isDraggingOrResizing: Bool
        public let isDirectScrollMode: Bool
        public let dimensionBadgeRect: CGRect?
        public let lastActionPoint: CGPoint?
        public let previousOrigin: CGPoint?
        public let gapFromSelection: CGFloat
        public let edgeMargin: CGFloat

        public init(
            selectionRect: CGRect,
            toolbarSize: CGSize,
            viewBounds: CGRect,
            safeAreaRect: CGRect? = nil,
            isDraggingOrResizing: Bool = false,
            isDirectScrollMode: Bool = false,
            dimensionBadgeRect: CGRect? = nil,
            lastActionPoint: CGPoint? = nil,
            previousOrigin: CGPoint? = nil,
            gapFromSelection: CGFloat = 12,
            edgeMargin: CGFloat = 10
        ) {
            self.selectionRect = selectionRect.standardized
            self.toolbarSize = toolbarSize
            self.viewBounds = viewBounds.standardized
            self.safeAreaRect = (safeAreaRect ?? viewBounds).standardized
            self.isDraggingOrResizing = isDraggingOrResizing
            self.isDirectScrollMode = isDirectScrollMode
            self.dimensionBadgeRect = dimensionBadgeRect
            self.lastActionPoint = lastActionPoint
            self.previousOrigin = previousOrigin
            self.gapFromSelection = gapFromSelection
            self.edgeMargin = edgeMargin
        }
    }

    public struct ToolbarResult: Sendable, Equatable {
        public let frame: CGRect
        public let edge: ToolbarEdge
        public let isVisible: Bool

        public static let hidden = ToolbarResult(frame: .zero, edge: .hidden, isVisible: false)
    }

    /// Computes optimal non-clipping toolbar placement inside the display's safe area.
    /// Priority order: below (right-aligned) -> above -> right -> left -> least-occluding inside edge.
    public static func placeSelectionToolbar(_ input: ToolbarInput) -> ToolbarResult {
        guard !input.isDraggingOrResizing,
              !input.isDirectScrollMode,
              input.selectionRect.width >= 8,
              input.selectionRect.height >= 8,
              input.toolbarSize.width > 0,
              input.toolbarSize.height > 0 else {
            return .hidden
        }

        let insetSafe = input.safeAreaRect.insetBy(dx: input.edgeMargin, dy: input.edgeMargin)
        let safe = (insetSafe.width >= input.toolbarSize.width && insetSafe.height >= input.toolbarSize.height)
            ? insetSafe
            : input.safeAreaRect.intersection(input.viewBounds)

        let sel = input.selectionRect
        let sz = input.toolbarSize
        let gap = input.gapFromSelection

        func clampX(_ proposed: CGFloat) -> CGFloat {
            let maxX = max(safe.minX, safe.maxX - sz.width)
            return min(maxX, max(safe.minX, proposed))
        }

        func clampY(_ proposed: CGFloat) -> CGFloat {
            let maxY = max(safe.minY, safe.maxY - sz.height)
            return min(maxY, max(safe.minY, proposed))
        }

        func fitsInSafe(_ rect: CGRect) -> Bool {
            rect.minX >= safe.minX - 0.5 &&
            rect.maxX <= safe.maxX + 0.5 &&
            rect.minY >= safe.minY - 0.5 &&
            rect.maxY <= safe.maxY + 0.5
        }

        func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
            let inter = a.intersection(b)
            return (inter.isNull || inter.isEmpty) ? 0 : (inter.width * inter.height)
        }

        // 1. Below selection (preferred, right-aligned with selection)
        let belowRect = CGRect(
            x: clampX(sel.maxX - sz.width),
            y: sel.minY - gap - sz.height,
            width: sz.width,
            height: sz.height
        )

        // 2. Above selection (right-aligned, avoiding dimension badge if it sits at top-left)
        let aboveRect = CGRect(
            x: clampX(sel.maxX - sz.width),
            y: sel.maxY + gap,
            width: sz.width,
            height: sz.height
        )

        // 3. Right of selection (aligned to bottom of selection)
        let rightRect = CGRect(
            x: sel.maxX + gap,
            y: clampY(sel.minY),
            width: sz.width,
            height: sz.height
        )

        // 4. Left of selection (aligned to bottom of selection)
        let leftRect = CGRect(
            x: sel.minX - gap - sz.width,
            y: clampY(sel.minY),
            width: sz.width,
            height: sz.height
        )

        let externalCandidates: [(ToolbarEdge, CGRect, Int)] = [
            (.below, belowRect, 0),
            (.above, aboveRect, 1),
            (.right, rightRect, 2),
            (.left, leftRect, 3)
        ]

        // Filter candidates strictly inside safe area and non-overlapping selection.
        var validExternal: [(edge: ToolbarEdge, rect: CGRect, score: CGFloat)] = []
        for (edge, rect, priority) in externalCandidates {
            guard fitsInSafe(rect) else { continue }
            guard overlapArea(rect, sel) <= 0.5 else { continue }

            var penalty: CGFloat = CGFloat(priority) * 40.0
            if let badge = input.dimensionBadgeRect {
                let badgeOverlap = overlapArea(rect, badge.insetBy(dx: -4, dy: -4))
                if badgeOverlap > 0 {
                    penalty += 250.0 + badgeOverlap
                }
            }
            if let lastPt = input.lastActionPoint {
                let cx = rect.midX
                let cy = rect.midY
                penalty += hypot(cx - lastPt.x, cy - lastPt.y) * 0.02
            }
            if let prev = input.previousOrigin {
                penalty += hypot(rect.origin.x - prev.x, rect.origin.y - prev.y) * 0.015
            }
            validExternal.append((edge, rect.integral, penalty))
        }

        if let best = validExternal.min(by: { $0.score < $1.score }) {
            return ToolbarResult(frame: best.rect, edge: best.edge, isVisible: true)
        }

        // 5. Fallback for fullscreen / oversized selections: inside bottom or top edge (14pt inset),
        // picking whichever side is farther from the last annotation point.
        let innerMargin: CGFloat = 14
        let insideBottom = CGRect(
            x: clampX(sel.maxX - sz.width - innerMargin),
            y: clampY(max(safe.minY, sel.minY + innerMargin)),
            width: sz.width,
            height: sz.height
        ).integral

        let insideTop = CGRect(
            x: clampX(sel.maxX - sz.width - innerMargin),
            y: clampY(min(safe.maxY - sz.height, sel.maxY - sz.height - innerMargin)),
            width: sz.width,
            height: sz.height
        ).integral

        if let lastPt = input.lastActionPoint {
            let distBottom = abs(insideBottom.midY - lastPt.y)
            let distTop = abs(insideTop.midY - lastPt.y)
            if distTop > distBottom + 40 {
                return ToolbarResult(frame: insideTop, edge: .insideTop, isVisible: true)
            }
        }
        return ToolbarResult(frame: insideBottom, edge: .insideBottom, isVisible: true)
    }

    // MARK: - Dimension Badge Placement

    public static func placeDimensionBadge(
        selectionRect: CGRect,
        badgeSize: CGSize,
        safeAreaRect: CGRect,
        gap: CGFloat = 6
    ) -> CGRect {
        let sel = selectionRect.standardized
        var x = sel.minX
        var y = sel.maxY + gap

        if y + badgeSize.height > safeAreaRect.maxY - 6 {
            // Place neatly inside top-left of selection if above clips menu bar/notch
            y = max(safeAreaRect.minY + 6, sel.maxY - badgeSize.height - 8)
            x = sel.minX + 8
        }
        x = max(safeAreaRect.minX + 6, min(safeAreaRect.maxX - badgeSize.width - 6, x))
        return CGRect(origin: CGPoint(x: x, y: y), size: badgeSize).integral
    }

    // MARK: - Pixel Loupe Placement

    public static func placeLoupe(
        cursorPoint: CGPoint,
        loupeSize: CGSize,
        safeAreaRect: CGRect,
        offset: CGFloat = 20
    ) -> CGRect {
        var x = cursorPoint.x + offset
        var y = cursorPoint.y - loupeSize.height - offset
        if x + loupeSize.width > safeAreaRect.maxX - 8 {
            x = cursorPoint.x - loupeSize.width - offset
        }
        if y < safeAreaRect.minY + 8 {
            y = cursorPoint.y + offset
        }
        x = max(safeAreaRect.minX + 8, min(safeAreaRect.maxX - loupeSize.width - 8, x))
        y = max(safeAreaRect.minY + 8, min(safeAreaRect.maxY - loupeSize.height - 8, y))
        return CGRect(origin: CGPoint(x: x, y: y), size: loupeSize).integral
    }

    // MARK: - Scroll Preview Panel Placement

    public struct ScrollPanelResult: Sendable, Equatable {
        public let frame: CGRect
        public let isCompactFallback: Bool
        public let overlapsCaptureRect: Bool
    }

    /// Places the `328 pt` scrolling preview panel in AppKit global coordinates so it NEVER covers the capture ROI
    /// (and therefore never intercepts synthetic or manual scroll events over the target window).
    /// Order: right of ROI -> left of ROI -> below ROI -> above ROI -> adjacent display -> compact bar `238x48`.
    public static func placeScrollPreviewPanel(
        captureGlobalRect: CGRect,
        display: DisplayDescriptor,
        layout: DisplayLayout,
        preferredWidth: CGFloat = 328,
        minHeight: CGFloat = 400,
        maxHeight: CGFloat = 600,
        gap: CGFloat = 14
    ) -> ScrollPanelResult {
        let visible = display.appKitVisibleFrame.intersection(display.appKitFrame)
        let safe = (visible.isNull || visible.isEmpty) ? display.appKitFrame : visible
        let margin: CGFloat = 10
        let panelH = min(min(maxHeight, max(240, safe.height - margin * 2)), max(minHeight, captureGlobalRect.height))

        func clampY(_ y: CGFloat, in container: CGRect, height: CGFloat) -> CGFloat {
            max(container.minY + margin, min(container.maxY - height - margin, y))
        }

        // 1. Right of capture rect on same screen
        let rightX = captureGlobalRect.maxX + gap
        if rightX + preferredWidth <= safe.maxX - margin {
            let y = clampY(captureGlobalRect.maxY - panelH, in: safe, height: panelH)
            return ScrollPanelResult(
                frame: CGRect(x: rightX, y: y, width: preferredWidth, height: panelH).integral,
                isCompactFallback: false,
                overlapsCaptureRect: false
            )
        }

        // 2. Left of capture rect on same screen
        let leftX = captureGlobalRect.minX - gap - preferredWidth
        if leftX >= safe.minX + margin {
            let y = clampY(captureGlobalRect.maxY - panelH, in: safe, height: panelH)
            return ScrollPanelResult(
                frame: CGRect(x: leftX, y: y, width: preferredWidth, height: panelH).integral,
                isCompactFallback: false,
                overlapsCaptureRect: false
            )
        }

        // 3. Adjacent display safe area (if multi-display)
        for other in layout.displays where other.displayID != display.displayID {
            let oVis = other.appKitVisibleFrame.intersection(other.appKitFrame)
            let oSafe = (oVis.isNull || oVis.isEmpty) ? other.appKitFrame : oVis
            let oH = min(panelH, max(240, oSafe.height - margin * 2))
            if oSafe.width >= preferredWidth + margin * 2 {
                // Anchor near the side closest to capture display
                let nearLeft = other.appKitFrame.minX >= display.appKitFrame.maxX - 1
                let x = nearLeft ? (oSafe.minX + margin) : (oSafe.maxX - preferredWidth - margin)
                let y = clampY(captureGlobalRect.maxY - oH, in: oSafe, height: oH)
                return ScrollPanelResult(
                    frame: CGRect(x: x, y: y, width: preferredWidth, height: oH).integral,
                    isCompactFallback: false,
                    overlapsCaptureRect: false
                )
            }
        }

        // 4. Compact non-intrusive bar (238 x 48) docked at bottom-right or top-right corner outside anchor center
        let compactW: CGFloat = 238
        let compactH: CGFloat = 48
        let compactX = max(safe.minX + margin, safe.maxX - compactW - margin)
        let compactY: CGFloat
        if captureGlobalRect.minY - gap - compactH >= safe.minY + margin {
            compactY = captureGlobalRect.minY - gap - compactH
        } else if captureGlobalRect.maxY + gap + compactH <= safe.maxY - margin {
            compactY = captureGlobalRect.maxY + gap
        } else {
            compactY = safe.minY + margin
        }
        let compactFrame = CGRect(x: compactX, y: compactY, width: compactW, height: compactH).integral
        let overlaps = !compactFrame.intersection(captureGlobalRect).isNull && !compactFrame.intersection(captureGlobalRect).isEmpty
        return ScrollPanelResult(
            frame: compactFrame,
            isCompactFallback: true,
            overlapsCaptureRect: overlaps
        )
    }

    /// Computes a safe interior scroll anchor point inside `captureAppKitRect` (AppKit global coords),
    /// inset from borders/scrollbars/sticky bars and avoiding `panelFrame` if it overlaps.
    public static func safeScrollAnchorAppKitPoint(
        captureAppKitRect: CGRect,
        panelFrame: CGRect?,
        insetPt: CGFloat = 16
    ) -> CGPoint? {
        let std = captureAppKitRect.standardized
        let dx = min(insetPt, std.width * 0.2)
        let dy = min(insetPt, std.height * 0.2)
        // Exclude rightmost ~24pt overlay scrollbar area
        let scrollbarInset = min(24, std.width * 0.15)
        let safeBody = CGRect(
            x: std.minX + dx,
            y: std.minY + dy,
            width: max(0, std.width - dx - max(dx, scrollbarInset)),
            height: max(0, std.height - dy * 2)
        )
        guard safeBody.width >= 4, safeBody.height >= 4 else { return nil }

        let candidates: [CGPoint] = [
            CGPoint(x: safeBody.midX, y: safeBody.midY),
            CGPoint(x: safeBody.minX + safeBody.width * 0.30, y: safeBody.midY),
            CGPoint(x: safeBody.minX + safeBody.width * 0.70, y: safeBody.midY),
            CGPoint(x: safeBody.midX, y: safeBody.minY + safeBody.height * 0.30),
            CGPoint(x: safeBody.midX, y: safeBody.minY + safeBody.height * 0.70)
        ]

        if let panel = panelFrame {
            let expandedPanel = panel.insetBy(dx: -4, dy: -4)
            for pt in candidates {
                if !expandedPanel.contains(pt) {
                    return pt
                }
            }
            return nil
        }
        return candidates[0]
    }
}
