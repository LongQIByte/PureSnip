import CoreGraphics
import Testing
@testable import PureSnipCore

@Suite("HUDPlacement Smart Positioning Tests")
struct HUDPlacementTests {
    private let toolbarSize = CGSize(width: 480, height: 44)
    private let viewBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test("Prefers below selection right-aligned when space allows, hidden while dragging")
    func testBelowPreferenceAndDragHide() {
        let safe = CGRect(x: 0, y: 72, width: 1440, height: 900 - 72 - 37)
        let sel = CGRect(x: 300, y: 260, width: 600, height: 380)

        let res = HUDPlacement.placeSelectionToolbar(.init(
            selectionRect: sel,
            toolbarSize: toolbarSize,
            viewBounds: viewBounds,
            safeAreaRect: safe
        ))
        #expect(res.isVisible)
        #expect(res.edge == .below)
        #expect(res.frame.maxX == sel.maxX)
        #expect(res.frame.maxY == sel.minY - 12)
        #expect(res.frame.minY >= safe.minY)

        // Hidden while dragging or resizing
        let hiddenDrag = HUDPlacement.placeSelectionToolbar(.init(
            selectionRect: sel,
            toolbarSize: toolbarSize,
            viewBounds: viewBounds,
            safeAreaRect: safe,
            isDraggingOrResizing: true
        ))
        #expect(!hiddenDrag.isVisible)
        #expect(hiddenDrag.edge == .hidden)
    }

    @Test("Avoids bottom Dock, left/right Dock, and top notch safe area")
    func testDockAndNotchAvoidance() {
        // Bottom Dock takes 80pt; selection sits right above Dock -> flips ABOVE selection!
        let bottomDockSafe = CGRect(x: 0, y: 80, width: 1440, height: 783)
        let nearBottomSel = CGRect(x: 400, y: 90, width: 520, height: 320)
        let resAbove = HUDPlacement.placeSelectionToolbar(.init(
            selectionRect: nearBottomSel,
            toolbarSize: toolbarSize,
            viewBounds: viewBounds,
            safeAreaRect: bottomDockSafe
        ))
        #expect(resAbove.edge == .above)
        #expect(resAbove.frame.minY >= nearBottomSel.maxY + 12)
        #expect(resAbove.frame.maxY <= bottomDockSafe.maxY)

        // Left Dock takes 84pt; narrow window near left edge clamps inside safeAreaRect.minX!
        let leftDockSafe = CGRect(x: 84, y: 0, width: 1356, height: 868)
        let narrowLeftSel = CGRect(x: 96, y: 260, width: 320, height: 300)
        let resLeftDock = HUDPlacement.placeSelectionToolbar(.init(
            selectionRect: narrowLeftSel,
            toolbarSize: toolbarSize,
            viewBounds: viewBounds,
            safeAreaRect: leftDockSafe
        ))
        #expect(resLeftDock.isVisible)
        #expect(resLeftDock.frame.minX >= leftDockSafe.minX + 10)

        // Right Dock takes 84pt; selection near right edge stays strictly inside right safe edge!
        let rightDockSafe = CGRect(x: 0, y: 0, width: 1356, height: 868)
        let nearRightSel = CGRect(x: 1020, y: 260, width: 320, height: 300)
        let resRightDock = HUDPlacement.placeSelectionToolbar(.init(
            selectionRect: nearRightSel,
            toolbarSize: toolbarSize,
            viewBounds: viewBounds,
            safeAreaRect: rightDockSafe
        ))
        #expect(resRightDock.isVisible)
        #expect(resRightDock.frame.maxX <= rightDockSafe.maxX - 10)
    }

    @Test("Fullscreen selection falls back inside edge avoiding last annotation point")
    func testFullscreenInsideFallback() {
        let safe = CGRect(x: 0, y: 60, width: 1440, height: 800)
        let fullSel = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let resNearBottomAnnot = HUDPlacement.placeSelectionToolbar(.init(
            selectionRect: fullSel,
            toolbarSize: toolbarSize,
            viewBounds: viewBounds,
            safeAreaRect: safe,
            lastActionPoint: CGPoint(x: 1100, y: 90)
        ))
        #expect(resNearBottomAnnot.isVisible)
        #expect(resNearBottomAnnot.edge == .insideTop)
        #expect(resNearBottomAnnot.frame.maxY <= safe.maxY)
    }

    @Test("Scroll preview panel avoids capture ROI and moves to adjacent display or compact bar")
    func testScrollPanelMultiDisplayAndAnchorSafety() {
        let layout = DisplayLayout.fromCGDisplays([
            (displayID: 1, cgFrame: CGRect(x: 0, y: 0, width: 1200, height: 800), scale: 2.0, isPrimary: true),
            (displayID: 2, cgFrame: CGRect(x: 1200, y: 0, width: 1200, height: 800), scale: 2.0, isPrimary: false)
        ])
        let d1 = layout.display(id: 1)!

        // Wide capture spanning nearly all of display 1 -> places panel cleanly onto display 2!
        let wideROI = CGRect(x: 40, y: 60, width: 1120, height: 680)
        let placed = HUDPlacement.placeScrollPreviewPanel(captureGlobalRect: wideROI, display: d1, layout: layout)
        #expect(!placed.isCompactFallback)
        #expect(!placed.overlapsCaptureRect)
        #expect(placed.frame.minX >= 1200)

        // Single display full-width ROI -> compact fallback bar
        let singleLayout = DisplayLayout.fromCGDisplays([
            (displayID: 1, cgFrame: CGRect(x: 0, y: 0, width: 1200, height: 800), scale: 2.0, isPrimary: true)
        ])
        let compact = HUDPlacement.placeScrollPreviewPanel(
            captureGlobalRect: wideROI,
            display: singleLayout.display(id: 1)!,
            layout: singleLayout
        )
        #expect(compact.isCompactFallback)
        #expect(compact.frame.width == 238)
        #expect(compact.frame.height == 48)

        // Safe scroll anchor avoids panel overlap
        let anchor = HUDPlacement.safeScrollAnchorAppKitPoint(
            captureAppKitRect: CGRect(x: 100, y: 100, width: 600, height: 500),
            panelFrame: CGRect(x: 340, y: 260, width: 120, height: 180)
        )
        #expect(anchor != nil)
        #expect(!CGRect(x: 340, y: 260, width: 120, height: 180).contains(anchor!))
    }
}
