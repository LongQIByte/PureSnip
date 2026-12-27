import AppKit
import CoreGraphics
import Foundation
import PureSnipCore

/// Full-screen interactive selection, independent window preview, and lightweight annotation view
/// rendered over a single frozen display.
@MainActor
final class SelectionOverlayView: NSView {
    private enum DragMode {
        case none
        case creating(origin: CGPoint)
        case moving(startPoint: CGPoint, initialRect: CGRect, didMutateGeometry: Bool)
        case resizing(handle: ResizeHandle, startPoint: CGPoint, initialRect: CGRect, didMutateGeometry: Bool)
        case annotatingRect(originNorm: CGPoint)
        case annotatingArrow(originNorm: CGPoint)
        case annotatingMosaic(originNorm: CGPoint)
        case annotatingFreehand(pointsNorm: [CGPoint], lastViewPt: CGPoint)
    }

    private enum ResizeHandle: Int, CaseIterable {
        case topLeft = 0, top = 1, topRight = 2
        case left = 3, right = 4
        case bottomLeft = 5, bottom = 6, bottomRight = 7
    }

    // MARK: - Dependencies

    let display: DisplayDescriptor
    let layout: DisplayLayout
    let frozenImage: CGImage
    let windowCandidates: [WindowCandidate]
    let directScrollMode: Bool

    // MARK: - Callbacks

    var onSelectionBecameActive: (() -> Void)?
    var onDirectScrollReady: ((CGRect, WindowCandidate?) -> Void)?
    var onWindowClicked: ((WindowCandidate, Bool) -> Void)? // (candidate, includeShadow)
    var onToggleWindowShadowRequested: ((WindowCandidate, Bool) -> Void)?
    var onCopyRequested: ((CGRect, CaptureSurface?, [AnnotationItem]) -> Void)?
    var onSaveRequested: ((CGRect, CaptureSurface?, [AnnotationItem]) -> Void)?
    var onScrollCaptureRequested: ((CGRect, WindowCandidate?, Bool) -> Void)? // Bool = hasAnnotations
    var onCancelRequested: (() -> Void)?

    // MARK: - Interactive State

    private(set) var selectionRect: CGRect = .zero {
        didSet {
            if selectionRect != oldValue {
                invalidateCroppedPreview()
                needsDisplay = true
            }
        }
    }

    private var hoveredWindow: WindowCandidate?
    private(set) var selectedWindowCandidate: WindowCandidate?
    private(set) var activeWindowSurface: CaptureSurface?
    private var isLoadingWindowSurface: Bool = false
    private var includeWindowShadow: Bool = PreferencesStore.shared.includeWindowShadow
    private var windowFallbackNotice: String?

    private var mouseLocation: CGPoint = .zero
    private var isMouseInside: Bool = false
    private var hoveredHandle: ResizeHandle?
    private var dragMode: DragMode = .none
    private var lastActionPoint: CGPoint?
    private var lastDimensionBadgeRect: CGRect?
    private var previousToolbarOrigin: CGPoint?

    private var activeTool: AnnotationTool = .none {
        didSet {
            syncToolbarState()
            updateCursor(at: mouseLocation)
        }
    }
    private var redactionStyle: RedactionStyle = PreferencesStore.shared.redactionStyle {
        didSet {
            PreferencesStore.shared.redactionStyle = redactionStyle
            syncToolbarState()
        }
    }
    private var colorIndex: Int = 0
    private var activeColor: AnnotationColor { AnnotationColor.presets[colorIndex % AnnotationColor.presets.count] }
    private var annotations = AnnotationCanvasState()
    private var inProgressAnnotation: AnnotationItem?
    private var cachedRegionCrop: CGImage?
    private var cachedWindowBodyCrop: CGImage?
    private var isSpaceTemporarilyHidingToolbar: Bool = false

    private lazy var toolbarView: SelectionToolbarView = {
        let bar = SelectionToolbarView(blendingMode: .withinWindow)
        bar.isHidden = true
        bar.onScrollCapture = { [weak self] in
            guard let self, self.hasValidSelection, !self.isLoadingWindowSurface else { return }
            self.onScrollCaptureRequested?(self.selectionRect, self.selectedWindowCandidate, !self.annotations.isEmpty)
        }
        bar.onSelectTool = { [weak self] tool in
            guard let self, !self.isLoadingWindowSurface else { return }
            self.activeTool = (self.activeTool == tool) ? .none : tool
        }
        bar.onToggleRedactionStyle = { [weak self] in
            guard let self, !self.isLoadingWindowSurface else { return }
            self.redactionStyle = (self.redactionStyle == .mosaic) ? .solid : .mosaic
            ToastHUD.shared.show(
                message: self.redactionStyle == .solid ? "打码样式已切换为：实色遮挡" : "打码样式已切换为：像素马赛克",
                symbolName: self.redactionStyle == .solid ? "rectangle.inset.filled" : "square.grid.3x3",
                accent: HUDStyle.mint,
                duration: 1.1,
                targetDisplayID: self.display.displayID,
                isSuccess: false
            )
        }
        bar.onCycleColor = { [weak self] in
            guard let self, !self.isLoadingWindowSurface else { return }
            self.colorIndex = (self.colorIndex + 1) % AnnotationColor.presets.count
            self.syncToolbarState()
        }
        bar.onUndo = { [weak self] in
            self?.undoAnnotation()
        }
        bar.onToggleWindowShadow = { [weak self] in
            guard let self, let cand = self.selectedWindowCandidate, !self.isLoadingWindowSurface else { return }
            let nextShadow = !self.includeWindowShadow
            self.includeWindowShadow = nextShadow
            self.isLoadingWindowSurface = true
            self.syncToolbarState()
            self.needsDisplay = true
            self.onToggleWindowShadowRequested?(cand, nextShadow)
        }
        bar.onCancel = { [weak self] in
            self?.onCancelRequested?()
        }
        bar.onSave = { [weak self] in
            self?.triggerSave()
        }
        bar.onCopy = { [weak self] in
            self?.triggerCopy()
        }
        return bar
    }()

    var hasValidSelection: Bool {
        selectionRect.width >= 8 && selectionRect.height >= 8
    }

    var hasAnnotations: Bool {
        !annotations.isEmpty
    }

    var isWindowMode: Bool {
        selectedWindowCandidate != nil
    }

    // MARK: - Init

    init(
        frame: NSRect,
        display: DisplayDescriptor,
        layout: DisplayLayout,
        frozenImage: CGImage,
        windows: [WindowCandidate],
        directScrollMode: Bool
    ) {
        self.display = display
        self.layout = layout
        self.frozenImage = frozenImage
        self.windowCandidates = windows
        self.directScrollMode = directScrollMode

        super.init(frame: frame)
        wantsLayer = true
        addSubview(toolbarView)
        syncToolbarState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    // MARK: - External Window Surface State Updates

    func applyIndependentWindowSurface(_ surface: CaptureSurface, for candidate: WindowCandidate) {
        guard selectedWindowCandidate?.windowID == candidate.windowID else { return }
        activeWindowSurface = surface
        includeWindowShadow = surface.kind.includesShadow
        isLoadingWindowSurface = false
        windowFallbackNotice = nil
        cachedWindowBodyCrop = nil
        syncToolbarState()
        updateToolbarLayout()
        needsDisplay = true
    }

    func handleIndependentWindowCaptureFailed(message: String, for candidate: WindowCandidate) {
        guard selectedWindowCandidate?.windowID == candidate.windowID else { return }
        // Do NOT silently masquerade frozen desktop as independent window: switch explicitly to region mode & notify!
        selectedWindowCandidate = nil
        activeWindowSurface = nil
        isLoadingWindowSurface = false
        windowFallbackNotice = message
        syncToolbarState()
        updateToolbarLayout()
        needsDisplay = true
        ToastHUD.shared.show(
            message: message,
            symbolName: "exclamationmark.triangle.fill",
            accent: HUDStyle.amber,
            duration: 2.2,
            targetDisplayID: display.displayID,
            isSuccess: false
        )
    }

    func clearSelection() {
        selectionRect = .zero
        selectedWindowCandidate = nil
        activeWindowSurface = nil
        isLoadingWindowSurface = false
        windowFallbackNotice = nil
        annotations.clear()
        inProgressAnnotation = nil
        activeTool = .none
        cachedRegionCrop = nil
        cachedWindowBodyCrop = nil
        toolbarView.isHidden = true
        previousToolbarOrigin = nil
        syncToolbarState()
        needsDisplay = true
    }

    func undoAnnotation() {
        guard !isLoadingWindowSurface, annotations.undo() != nil else { return }
        syncToolbarState()
        needsDisplay = true
    }

    func redoAnnotation() {
        guard !isLoadingWindowSurface, annotations.redo() != nil else { return }
        syncToolbarState()
        needsDisplay = true
    }

    func triggerCopy() {
        guard hasValidSelection, !isLoadingWindowSurface else { return }
        onCopyRequested?(selectionRect, activeWindowSurface, annotations.items)
    }

    func triggerSave() {
        guard hasValidSelection, !isLoadingWindowSurface else { return }
        onSaveRequested?(selectionRect, activeWindowSurface, annotations.items)
    }

    // MARK: - Keyboard Events

    override func keyDown(with event: NSEvent) {
        let relevantFlags = event.modifierFlags.intersection([.command, .shift, .option, .control])

        if event.keyCode == 53 { // Escape
            if inProgressAnnotation != nil {
                inProgressAnnotation = nil
                dragMode = .none
                needsDisplay = true
                return
            }
            onCancelRequested?()
            return
        }

        if event.keyCode == 49 && relevantFlags.isEmpty && hasValidSelection && !event.isARepeat { // Space hides toolbar temporarily
            isSpaceTemporarilyHidingToolbar = true
            toolbarView.isHidden = true
            return
        }

        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if hasValidSelection && !isLoadingWindowSurface {
                triggerCopy()
            }
            return
        }

        if relevantFlags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": triggerCopy(); return
            case "s": triggerSave(); return
            case "z": undoAnnotation(); return
            default: break
            }
        }
        if relevantFlags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
            redoAnnotation()
            return
        }
        if relevantFlags.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "l", hasValidSelection, !isLoadingWindowSurface {
            onScrollCaptureRequested?(selectionRect, selectedWindowCandidate, !annotations.isEmpty)
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 && isSpaceTemporarilyHidingToolbar {
            isSpaceTemporarilyHidingToolbar = false
            updateToolbarLayout()
            return
        }
        super.keyUp(with: event)
    }

    // MARK: - Mouse Events

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        mouseLocation = convert(event.locationInWindow, from: nil)
        if !hasValidSelection {
            updateHoverWindow(at: mouseLocation)
            needsDisplay = true
        }
        updateCursor(at: mouseLocation)
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        hoveredWindow = nil
        hoveredHandle = nil
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        isMouseInside = true
        mouseLocation = convert(event.locationInWindow, from: nil)
        if !hasValidSelection {
            updateHoverWindow(at: mouseLocation)
            needsDisplay = true
        } else {
            let newHandle = hitTestResizeHandle(at: mouseLocation)
            if newHandle != hoveredHandle {
                hoveredHandle = newHandle
                needsDisplay = true
            }
        }
        updateCursor(at: mouseLocation)
    }

    override func rightMouseDown(with event: NSEvent) {
        if hasValidSelection {
            if annotations.hasAnyRedaction && !confirmDiscardAnnotations(actionDescription: "清除当前选区") {
                return
            }
            clearSelection()
            mouseLocation = convert(event.locationInWindow, from: nil)
            updateHoverWindow(at: mouseLocation)
            needsDisplay = true
        } else {
            onCancelRequested?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)

        let pt = convert(event.locationInWindow, from: nil)
        mouseLocation = pt
        isMouseInside = true
        lastActionPoint = pt

        if !toolbarView.isHidden && toolbarView.frame.contains(pt) {
            super.mouseDown(with: event)
            return
        }

        guard !isLoadingWindowSurface else { return }

        // Double-click inside selection -> instant copy on already-confirmed preview
        if event.clickCount == 2 && hasValidSelection && activeTool == .none && selectionRect.contains(pt) {
            triggerCopy()
            return
        }

        if hasValidSelection {
            // Unified hit-test order (matches updateCursor identically!):
            // 1) Active annotation tool inside selection body
            if activeTool != .none && selectionRect.contains(pt) {
                let norm = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
                switch activeTool {
                case .rectangle:
                    dragMode = .annotatingRect(originNorm: norm)
                case .arrow:
                    dragMode = .annotatingArrow(originNorm: norm)
                case .mosaic:
                    dragMode = .annotatingMosaic(originNorm: norm)
                case .freehand:
                    dragMode = .annotatingFreehand(pointsNorm: [norm], lastViewPt: pt)
                case .none:
                    break
                }
                return
            }

            // 2) Resize handle (only when activeTool == .none)
            if activeTool == .none, let handle = hitTestResizeHandle(at: pt) {
                if annotations.hasAnyRedaction {
                    if !confirmDiscardAnnotations(actionDescription: "调整选区大小（会清空现有打码）") {
                        return
                    }
                    annotations.clear()
                    syncToolbarState()
                }
                dragMode = .resizing(handle: handle, startPoint: pt, initialRect: selectionRect, didMutateGeometry: false)
                toolbarView.isHidden = true
                return
            }

            // 3) Move selection (only when activeTool == .none)
            if activeTool == .none && selectionRect.contains(pt) {
                if annotations.hasAnyRedaction {
                    if !confirmDiscardAnnotations(actionDescription: "移动选区（会清空现有打码）") {
                        return
                    }
                    annotations.clear()
                    syncToolbarState()
                }
                dragMode = .moving(startPoint: pt, initialRect: selectionRect, didMutateGeometry: false)
                toolbarView.isHidden = true
                return
            }
        }

        // Creating a brand-new selection
        if annotations.hasAnyRedaction && !confirmDiscardAnnotations(actionDescription: "重新选区（会清空现有打码）") {
            return
        }
        onSelectionBecameActive?()
        clearSelection()
        dragMode = .creating(origin: pt)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampPointToBounds(convert(event.locationInWindow, from: nil))
        mouseLocation = pt
        lastActionPoint = pt

        switch dragMode {
        case .creating(let origin):
            let dx = pt.x - origin.x
            let dy = pt.y - origin.y
            if hypot(dx, dy) >= 4 {
                let raw = CGRect(x: min(origin.x, pt.x), y: min(origin.y, pt.y), width: abs(dx), height: abs(dy))
                selectionRect = layout.alignLocalRectToBackingGrid(raw, on: display)
                toolbarView.isHidden = true
            }

        case .moving(let startPoint, let initialRect, _):
            var newOrigin = CGPoint(
                x: initialRect.minX + (pt.x - startPoint.x),
                y: initialRect.minY + (pt.y - startPoint.y)
            )
            newOrigin.x = max(0, min(bounds.width - initialRect.width, newOrigin.x))
            newOrigin.y = max(0, min(bounds.height - initialRect.height, newOrigin.y))
            let candidate = layout.alignLocalRectToBackingGrid(CGRect(origin: newOrigin, size: initialRect.size), on: display)
            let moved = hypot(pt.x - startPoint.x, pt.y - startPoint.y) >= 2
            dragMode = .moving(startPoint: startPoint, initialRect: initialRect, didMutateGeometry: moved)
            if moved {
                convertWindowToRegionIfNeeded()
                selectionRect = candidate
                toolbarView.isHidden = true
            }

        case .resizing(let handle, let startPoint, let initial, _):
            let dx = pt.x - startPoint.x
            let dy = pt.y - startPoint.y
            let moved = hypot(dx, dy) >= 2
            dragMode = .resizing(handle: handle, startPoint: startPoint, initialRect: initial, didMutateGeometry: moved)
            guard moved else { return }

            convertWindowToRegionIfNeeded()

            var minX = initial.minX
            var maxX = initial.maxX
            var minY = initial.minY
            var maxY = initial.maxY

            switch handle {
            case .topLeft:     minX += dx; maxY += dy
            case .top:         maxY += dy
            case .topRight:    maxX += dx; maxY += dy
            case .left:        minX += dx
            case .right:       maxX += dx
            case .bottomLeft:  minX += dx; minY += dy
            case .bottom:      minY += dy
            case .bottomRight: maxX += dx; minY += dy
            }

            // Pin opposite corner cleanly when dragging across edges; enforce 16pt minimum
            let x0 = min(minX, maxX)
            let x1 = max(minX, maxX)
            let y0 = min(minY, maxY)
            let y1 = max(minY, maxY)
            let raw = CGRect(x: x0, y: y0, width: max(16, x1 - x0), height: max(16, y1 - y0)).intersection(bounds)
            selectionRect = layout.alignLocalRectToBackingGrid(raw, on: display)
            toolbarView.isHidden = true

        case .annotatingRect(let originNorm):
            let curr = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
            let r = CGRect(
                x: min(originNorm.x, curr.x),
                y: min(originNorm.y, curr.y),
                width: abs(curr.x - originNorm.x),
                height: abs(curr.y - originNorm.y)
            )
            inProgressAnnotation = AnnotationItem(kind: .rectangle(r), color: activeColor, strokeWidthPoints: 3.0)
            needsDisplay = true

        case .annotatingArrow(let originNorm):
            let curr = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
            inProgressAnnotation = AnnotationItem(kind: .arrow(start: originNorm, end: curr), color: activeColor, strokeWidthPoints: 3.0)
            needsDisplay = true

        case .annotatingMosaic(let originNorm):
            let curr = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
            let r = CGRect(
                x: min(originNorm.x, curr.x),
                y: min(originNorm.y, curr.y),
                width: abs(curr.x - originNorm.x),
                height: abs(curr.y - originNorm.y)
            )
            let kind: AnnotationItem.Kind = (redactionStyle == .solid)
                ? .redaction(r)
                : .mosaic(r, blockSizePoints: 10.0)
            inProgressAnnotation = AnnotationItem(kind: kind, color: activeColor)
            needsDisplay = true

        case .annotatingFreehand(var pts, let lastPt):
            if hypot(pt.x - lastPt.x, pt.y - lastPt.y) >= 0.75 {
                let curr = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
                pts.append(curr)
                dragMode = .annotatingFreehand(pointsNorm: pts, lastViewPt: pt)
                inProgressAnnotation = AnnotationItem(kind: .freehand(pts), color: activeColor, strokeWidthPoints: 3.0)
                needsDisplay = true
            }

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = clampPointToBounds(convert(event.locationInWindow, from: nil))
        mouseLocation = pt
        lastActionPoint = pt

        switch dragMode {
        case .creating(let origin):
            let dist = hypot(pt.x - origin.x, pt.y - origin.y)
            if dist < 4 {
                // Single-click on a hovered window -> independent single-window capture (with Option inverting shadow default!)
                updateHoverWindow(at: pt)
                if let win = hoveredWindow {
                    selectionRect = layout.alignLocalRectToBackingGrid(win.visibleHitRect, on: display)
                    if directScrollMode {
                        dragMode = .none
                        onDirectScrollReady?(selectionRect, win)
                        return
                    }
                    let invertShadow = event.modifierFlags.contains(.option)
                    let desiredShadow = invertShadow ? !PreferencesStore.shared.includeWindowShadow : PreferencesStore.shared.includeWindowShadow
                    selectedWindowCandidate = win
                    includeWindowShadow = desiredShadow
                    activeWindowSurface = nil
                    isLoadingWindowSurface = true
                    syncToolbarState()
                    dragMode = .none
                    updateToolbarLayout()
                    needsDisplay = true
                    onWindowClicked?(win, desiredShadow)
                    return
                }
            } else if hasValidSelection {
                if directScrollMode {
                    dragMode = .none
                    onDirectScrollReady?(selectionRect, nil)
                    return
                }
            }

        case .moving, .resizing:
            break

        case .annotatingRect(let originNorm):
            let curr = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
            let r = CGRect(x: min(originNorm.x, curr.x), y: min(originNorm.y, curr.y), width: abs(curr.x - originNorm.x), height: abs(curr.y - originNorm.y))
            let item = AnnotationItem(kind: .rectangle(r), color: activeColor, strokeWidthPoints: 3.0)
            commitAnnotationIfMeaningful(item)

        case .annotatingArrow(let originNorm):
            let curr = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
            let item = AnnotationItem(kind: .arrow(start: originNorm, end: curr), color: activeColor, strokeWidthPoints: 3.0)
            commitAnnotationIfMeaningful(item)

        case .annotatingMosaic(let originNorm):
            let curr = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
            let r = CGRect(x: min(originNorm.x, curr.x), y: min(originNorm.y, curr.y), width: abs(curr.x - originNorm.x), height: abs(curr.y - originNorm.y))
            let kind: AnnotationItem.Kind = (redactionStyle == .solid) ? .redaction(r) : .mosaic(r, blockSizePoints: 10.0)
            let item = AnnotationItem(kind: kind, color: activeColor)
            commitAnnotationIfMeaningful(item)

        case .annotatingFreehand(var pts, _):
            let finalNorm = CaptureSurface.normalizedTopLeftPoint(fromViewPoint: pt, displayedBodyRect: selectionRect)
            if pts.last != finalNorm { pts.append(finalNorm) }
            let item = AnnotationItem(kind: .freehand(pts), color: activeColor, strokeWidthPoints: 3.0)
            commitAnnotationIfMeaningful(item)

        case .none:
            break
        }

        dragMode = .none
        if hasValidSelection && !directScrollMode {
            updateToolbarLayout()
        }
        updateCursor(at: pt)
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. Frozen full-display backdrop at native sharpness
        ctx.interpolationQuality = .none
        ctx.draw(frozenImage, in: bounds)

        let activeRect: CGRect = hasValidSelection ? selectionRect : (hoveredWindow?.visibleHitRect ?? .zero)
        let hasActiveRect = activeRect.width >= 8 && activeRect.height >= 8

        // 2. Dark scrim (32% selected, 24% hover)
        ctx.saveGState()
        let scrimAlpha: CGFloat = hasValidSelection ? 0.32 : 0.24
        ctx.setFillColor(NSColor.black.withAlphaComponent(scrimAlpha).cgColor)
        if hasActiveRect && activeWindowSurface == nil {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(activeRect)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        // 3. When displaying a real independent window CaptureSurface, render the TRUE transparent window
        //    (including its real macOS rounded corners & native drop shadow!) centered around `selectionRect`
        //    so the user sees exact output pixels before copying/saving!
        var annotationBodyRect = selectionRect
        if let surface = activeWindowSurface, hasValidSelection {
            let bodyPx = surface.contentRectPx
            let canvasW = CGFloat(surface.image.width)
            let canvasH = CGFloat(surface.image.height)
            let scaleX = selectionRect.width / max(1, bodyPx.width)
            let scaleY = selectionRect.height / max(1, bodyPx.height)
            let drawRect = CGRect(
                x: selectionRect.minX - bodyPx.minX * scaleX,
                y: selectionRect.minY - surface.quartzContentOriginPx.y * scaleY,
                width: canvasW * scaleX,
                height: canvasH * scaleY
            )
            ctx.saveGState()
            ctx.interpolationQuality = .high
            ctx.draw(surface.image, in: drawRect)
            ctx.restoreGState()
            annotationBodyRect = selectionRect
        }

        // 4. Live annotations rendered inside body rect (vectors first, redactions last)
        if hasValidSelection && (!annotations.items.isEmpty || inProgressAnnotation != nil) {
            ctx.saveGState()
            ctx.clip(to: annotationBodyRect)
            let sourceBody = ensureBodyImageForPreview()
            let allItems = annotations.items + (inProgressAnnotation.map { [$0] } ?? [])
            for item in allItems where !item.isRedaction {
                AnnotationRenderer.drawPreview(
                    item: item,
                    in: ctx,
                    canvasSize: annotationBodyRect.size,
                    origin: annotationBodyRect.origin,
                    scale: 1.0,
                    bodySourceImage: sourceBody
                )
            }
            for item in allItems where item.isRedaction {
                AnnotationRenderer.drawPreview(
                    item: item,
                    in: ctx,
                    canvasSize: annotationBodyRect.size,
                    origin: annotationBodyRect.origin,
                    scale: 1.0,
                    bodySourceImage: sourceBody
                )
            }
            ctx.restoreGState()
        }

        // 5. Dual-contrast selection border, refined handles, and dimension badge
        let safeRect = display.localSafeAppKitRect
        if hasActiveRect {
            // In window mode with resolved shadow surface, keep frame clean and unobtrusive over body outline
            SelectionVisualRenderer.drawSelectionBorder(
                in: ctx,
                rect: activeRect,
                bounds: bounds,
                backingScale: display.backingScaleFactor,
                isHoverPreview: !hasValidSelection || (activeWindowSurface != nil)
            )

            if hasValidSelection && !isLoadingWindowSurface {
                let dragIdx: Int?
                if case .resizing(let h, _, _, _) = dragMode { dragIdx = h.rawValue } else { dragIdx = nil }
                SelectionVisualRenderer.drawResizeHandles(
                    in: ctx,
                    rect: activeRect,
                    backingScale: display.backingScaleFactor,
                    hoveredIndex: hoveredHandle?.rawValue,
                    draggingIndex: dragIdx
                )
            }

            let badgeText = formatDimensionBadgeText(for: activeRect)
            lastDimensionBadgeRect = SelectionVisualRenderer.drawDimensionBadge(
                in: ctx,
                text: badgeText,
                selectionRect: activeRect,
                safeAreaRect: safeRect
            )
        } else {
            lastDimensionBadgeRect = nil
        }

        // 6. Loading badge while async independent window capture resolves
        if isLoadingWindowSurface && hasValidSelection {
            drawCenteredStatusPill(in: ctx, rect: selectionRect, text: "正在获取独立窗口...")
        }

        // 7. Compact 12pt cursor crosshair & pixel-exact 104×104 loupe (NO full-screen green dashed lines!)
        let showLoupe: Bool
        switch dragMode {
        case .creating: showLoupe = true
        case .none: showLoupe = isMouseInside && !hasValidSelection
        default: showLoupe = false
        }

        if showLoupe && isMouseInside {
            SelectionVisualRenderer.drawCompactCrosshair(
                in: ctx,
                at: mouseLocation,
                backingScale: display.backingScaleFactor
            )
            _ = SelectionVisualRenderer.drawPixelLoupe(
                in: ctx,
                cursorPoint: mouseLocation,
                viewBounds: bounds,
                safeAreaRect: safeRect,
                frozenImage: frozenImage
            )
        }

        // 8. Direct scroll mode top hint
        if directScrollMode && !hasValidSelection {
            drawTopHintBanner(in: ctx, text: "框选或点击窗口区域以开始滚动截长图  ·  Esc 取消")
        }
    }

    // MARK: - Helpers

    private func formatDimensionBadgeText(for rect: CGRect) -> String {
        if let surface = activeWindowSurface {
            let bodyW = Int(surface.contentRectPx.width.rounded())
            let bodyH = Int(surface.contentRectPx.height.rounded())
            if surface.kind.includesShadow {
                return "窗口 \(bodyW) × \(bodyH) · 含阴影 \(surface.image.width) × \(surface.image.height) px"
            }
            return "窗口 \(surface.image.width) × \(surface.image.height) px"
        }
        let scale = display.backingScaleFactor
        let pxW = Int((rect.width * scale).rounded())
        let pxH = Int((rect.height * scale).rounded())
        if NSEvent.modifierFlags.contains(.option) && scale > 1.05 {
            return "\(Int(rect.width.rounded())) × \(Int(rect.height.rounded())) pt · \(pxW) × \(pxH) px"
        }
        return "\(pxW) × \(pxH) px"
    }

    private func drawCenteredStatusPill(in ctx: CGContext, rect: CGRect, text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: HUDStyle.primaryForeground
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let pillSize = CGSize(width: ceil(sz.width) + 28, height: 34)
        let pillRect = CGRect(
            x: rect.midX - pillSize.width * 0.5,
            y: rect.midY - pillSize.height * 0.5,
            width: pillSize.width,
            height: pillSize.height
        )
        let path = CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(HUDStyle.badgeBackground.cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(HUDStyle.glassBorder.cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()
        str.draw(at: CGPoint(x: pillRect.minX + 14, y: pillRect.minY + (pillSize.height - sz.height) * 0.5))
    }

    private func drawTopHintBanner(in ctx: CGContext, text: String) {
        let safe = display.localSafeAppKitRect
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: HUDStyle.primaryForeground
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let pillSize = CGSize(width: ceil(sz.width) + 28, height: 34)
        let pillRect = CGRect(
            x: safe.midX - pillSize.width * 0.5,
            y: safe.maxY - pillSize.height - 20,
            width: pillSize.width,
            height: pillSize.height
        )
        let path = CGPath(roundedRect: pillRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(HUDStyle.badgeBackground.cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(HUDStyle.glassBorder.cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()
        str.draw(at: CGPoint(x: pillRect.minX + 14, y: pillRect.minY + (pillSize.height - sz.height) * 0.5))
    }

    private func convertWindowToRegionIfNeeded() {
        guard selectedWindowCandidate != nil else { return }
        selectedWindowCandidate = nil
        activeWindowSurface = nil
        cachedWindowBodyCrop = nil
        isLoadingWindowSurface = false
        syncToolbarState()
        ToastHUD.shared.show(
            message: "已切换为区域选区",
            symbolName: "crop",
            accent: HUDStyle.slateBlue,
            duration: 1.1,
            targetDisplayID: display.displayID,
            isSuccess: false
        )
    }

    private func commitAnnotationIfMeaningful(_ item: AnnotationItem) {
        inProgressAnnotation = nil
        if item.hasMeaningfulGeometry(inLogicalSize: selectionRect.size) {
            annotations.append(item)
            syncToolbarState()
        }
        needsDisplay = true
    }

    private func confirmDiscardAnnotations(actionDescription: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认\(actionDescription)？"
        alert.informativeText = "当前选区包含隐私打码/遮挡标注，继续操作将清除已有标注。"
        alert.addButton(withTitle: "放弃标注并继续")
        alert.addButton(withTitle: "保留当前选区")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func syncToolbarState() {
        toolbarView.updateState(
            activeTool: activeTool,
            redactionStyle: redactionStyle,
            activeColor: activeColor,
            canUndo: annotations.canUndo,
            isWindowMode: isWindowMode,
            includeWindowShadow: includeWindowShadow,
            isLoadingWindow: isLoadingWindowSurface
        )
    }

    private func updateHoverWindow(at point: CGPoint) {
        hoveredWindow = windowCandidates.first { $0.visibleHitRect.contains(point) }
    }

    private func clampPointToBounds(_ pt: CGPoint) -> CGPoint {
        CGPoint(x: max(0, min(bounds.width, pt.x)), y: max(0, min(bounds.height, pt.y)))
    }

    private func handleCenter(_ handle: ResizeHandle, for rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft:     return CGPoint(x: rect.minX, y: rect.maxY)
        case .top:         return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight:    return CGPoint(x: rect.maxX, y: rect.maxY)
        case .left:        return CGPoint(x: rect.minX, y: rect.midY)
        case .right:       return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomLeft:  return CGPoint(x: rect.minX, y: rect.minY)
        case .bottom:      return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.minY)
        }
    }

    private func hitTestResizeHandle(at pt: CGPoint) -> ResizeHandle? {
        guard hasValidSelection else { return nil }
        let showH = selectionRect.width >= 40
        let showV = selectionRect.height >= 40
        var best: (ResizeHandle, CGFloat)?

        for handle in ResizeHandle.allCases {
            if (handle == .top || handle == .bottom) && !showH { continue }
            if (handle == .left || handle == .right) && !showV { continue }
            let center = handleCenter(handle, for: selectionRect)
            let d = hypot(pt.x - center.x, pt.y - center.y)
            if d <= 9.0 {
                if let cur = best {
                    if d < cur.1 { best = (handle, d) }
                } else {
                    best = (handle, d)
                }
            }
        }
        return best?.0
    }

    private func updateCursor(at pt: CGPoint) {
        if !toolbarView.isHidden && toolbarView.frame.contains(pt) {
            NSCursor.arrow.set()
            return
        }
        if hasValidSelection {
            if activeTool != .none && selectionRect.contains(pt) {
                NSCursor.crosshair.set()
                return
            }
            if activeTool == .none, let handle = hitTestResizeHandle(at: pt) {
                switch handle {
                case .left, .right: NSCursor.resizeLeftRight.set()
                case .top, .bottom: NSCursor.resizeUpDown.set()
                default: NSCursor.crosshair.set()
                }
                return
            }
            if activeTool == .none && selectionRect.contains(pt) {
                NSCursor.openHand.set()
                return
            }
        }
        NSCursor.crosshair.set()
    }

    private func updateToolbarLayout() {
        let isDragging: Bool
        switch dragMode {
        case .creating, .moving, .resizing: isDragging = true
        default: isDragging = false
        }

        if isSpaceTemporarilyHidingToolbar || isDragging || !hasValidSelection || directScrollMode {
            toolbarView.isHidden = true
            return
        }

        let barSize = toolbarView.fittingSize
        let result = HUDPlacement.placeSelectionToolbar(HUDPlacement.ToolbarInput(
            selectionRect: selectionRect,
            toolbarSize: barSize,
            viewBounds: bounds,
            safeAreaRect: display.localSafeAppKitRect,
            isDraggingOrResizing: isDragging,
            isDirectScrollMode: directScrollMode,
            dimensionBadgeRect: lastDimensionBadgeRect,
            lastActionPoint: lastActionPoint,
            previousOrigin: previousToolbarOrigin
        ))

        if result.isVisible {
            let wasHidden = toolbarView.isHidden
            toolbarView.frame = result.frame
            previousToolbarOrigin = result.frame.origin
            toolbarView.isHidden = false
            if wasHidden && !HUDStyle.reduceMotionEnabled {
                toolbarView.alphaValue = 0.0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.12
                    toolbarView.animator().alphaValue = 1.0
                }
            } else {
                toolbarView.alphaValue = 1.0
            }
        } else {
            toolbarView.isHidden = true
        }
    }

    private func invalidateCroppedPreview() {
        cachedRegionCrop = nil
    }

    private func ensureBodyImageForPreview() -> CGImage? {
        if let surface = activeWindowSurface {
            if let cached = cachedWindowBodyCrop { return cached }
            cachedWindowBodyCrop = surface.image.cropping(to: surface.contentRectPx) ?? surface.image
            return cachedWindowBodyCrop
        }
        if let cached = cachedRegionCrop { return cached }
        guard hasValidSelection else { return nil }
        let sourceRect = layout.displayLocalSourceRect(fromLocalAppKitRect: selectionRect, on: display)
        let cropRect = layout.pixelCropRect(
            forSourceRect: sourceRect,
            on: display,
            imagePixelWidth: frozenImage.width,
            imagePixelHeight: frozenImage.height
        )
        guard !cropRect.isEmpty else { return nil }
        cachedRegionCrop = frozenImage.cropping(to: cropRect)
        return cachedRegionCrop
    }
}
