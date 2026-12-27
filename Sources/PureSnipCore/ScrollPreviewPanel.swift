import AppKit
import CoreGraphics
import Foundation

/// Layout audit snapshot produced directly from the live `ScrollPreviewPanelView`.
public struct ScrollPanelLayoutAudit: Codable, Sendable, Equatable {
    public let width: Double
    public let height: Double
    public let isCompact: Bool
    public let hasOverlap: Bool
    public let hasClipping: Bool
    public let primaryCopyWidth: Double
    public let primaryCopyContrastRatio: Double
    public let statusText: String
}

/// Click-through hollow outer highlight border drawn strictly outside the live scrolling capture rect.
@MainActor
public final class ScrollBorderOverlayView: NSView {
    public var borderColor: NSColor = HUDStyle.mint {
        didSet { needsDisplay = true }
    }
    public var outset: CGFloat = 3.0

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let scale = window?.backingScaleFactor ?? 2.0
        let px = 1.0 / max(1.0, scale)
        let innerRect = bounds.insetBy(dx: outset, dy: outset)

        // Crisp dual-contrast line (outer dark 1px + 1pt accent) strictly outside capture ROI
        func fillFrame(_ outer: CGRect, thickness: CGFloat, color: CGColor) {
            ctx.setFillColor(color)
            ctx.fill([
                CGRect(x: outer.minX, y: outer.maxY - thickness, width: outer.width, height: thickness),
                CGRect(x: outer.minX, y: outer.minY, width: outer.width, height: thickness),
                CGRect(x: outer.minX, y: outer.minY + thickness, width: thickness, height: max(0, outer.height - thickness * 2)),
                CGRect(x: outer.maxX - thickness, y: outer.minY + thickness, width: thickness, height: max(0, outer.height - thickness * 2))
            ])
        }

        let accentRect = innerRect.insetBy(dx: -1.0, dy: -1.0)
        fillFrame(accentRect.insetBy(dx: -px, dy: -px), thickness: px, color: NSColor.black.withAlphaComponent(0.75).cgColor)
        fillFrame(accentRect, thickness: 1.0, color: borderColor.cgColor)

        // Four subtle 10pt corner ticks (clean, non-distracting, no marching dashes!)
        let tickLen: CGFloat = min(10, min(innerRect.width, innerRect.height) * 0.25)
        let cornerRect = innerRect.insetBy(dx: -2.0, dy: -2.0)
        ctx.saveGState()
        ctx.setStrokeColor(borderColor.cgColor)
        ctx.setLineWidth(2.0)
        ctx.setLineCap(.round)
        let corners: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: cornerRect.minX, y: cornerRect.maxY - tickLen), CGPoint(x: cornerRect.minX, y: cornerRect.maxY), CGPoint(x: cornerRect.minX + tickLen, y: cornerRect.maxY)),
            (CGPoint(x: cornerRect.maxX - tickLen, y: cornerRect.maxY), CGPoint(x: cornerRect.maxX, y: cornerRect.maxY), CGPoint(x: cornerRect.maxX, y: cornerRect.maxY - tickLen)),
            (CGPoint(x: cornerRect.minX, y: cornerRect.minY + tickLen), CGPoint(x: cornerRect.minX, y: cornerRect.minY), CGPoint(x: cornerRect.minX + tickLen, y: cornerRect.minY)),
            (CGPoint(x: cornerRect.maxX - tickLen, y: cornerRect.minY), CGPoint(x: cornerRect.maxX, y: cornerRect.minY), CGPoint(x: cornerRect.maxX, y: cornerRect.minY + tickLen))
        ]
        for (a, b, c) in corners {
            ctx.beginPath()
            ctx.move(to: a); ctx.addLine(to: b); ctx.addLine(to: c)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}

/// Drag-handle header view so ONLY the title bar drags the floating panel (never stealing scroll/button clicks).
@MainActor
private final class PanelTitlebarDragView: NSView {
    var onWindowMoved: (() -> Void)?
    private var dragStartScreen: NSPoint?
    private var dragStartOrigin: NSPoint?

    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        dragStartScreen = NSEvent.mouseLocation
        dragStartOrigin = win.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let win = window, let startMouse = dragStartScreen, let startOrigin = dragStartOrigin else { return }
        let curr = NSEvent.mouseLocation
        let newOrigin = NSPoint(
            x: startOrigin.x + (curr.x - startMouse.x),
            y: startOrigin.y + (curr.y - startMouse.y)
        )
        win.setFrameOrigin(newOrigin)
    }

    override func mouseUp(with event: NSEvent) {
        if dragStartScreen != nil {
            dragStartScreen = nil
            dragStartOrigin = nil
            onWindowMoved?()
        }
    }
}

/// Chunked fixed-width preview document view keeping 40,000px previews sharp without full-height redraws.
@MainActor
public final class ChunkedPreviewDocumentView: NSView {
    private var tileViews: [Int: NSImageView] = [:]
    private var totalScaledHeight: CGFloat = 120
    private var fitWidth: CGFloat = 300

    public override var isFlipped: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func clear() {
        for (_, iv) in tileViews { iv.removeFromSuperview() }
        tileViews.removeAll()
        totalScaledHeight = 120
        frame = NSRect(x: 0, y: 0, width: fitWidth, height: totalScaledHeight)
    }

    /// Updates total canvas geometry and refreshes only the supplied rendered tiles (typically tail tile(s)).
    public func applyTiles(
        _ tiles: [ScrollStitcher.PreviewTile],
        totalPixelWidth: Int,
        totalPixelHeight: Int,
        fitWidth: CGFloat,
        backingScale: CGFloat
    ) {
        self.fitWidth = max(120, fitWidth)
        let aspect = CGFloat(max(1, totalPixelHeight)) / CGFloat(max(1, totalPixelWidth))
        let targetLogicalH = max(40, (self.fitWidth * aspect).rounded())
        self.totalScaledHeight = targetLogicalH
        frame = NSRect(x: 0, y: 0, width: self.fitWidth, height: targetLogicalH)

        // Remove obsolete tiles beyond total height
        let maxValidY = targetLogicalH + 2
        for (idx, iv) in tileViews where iv.frame.minY >= maxValidY {
            iv.removeFromSuperview()
            tileViews.removeValue(forKey: idx)
        }

        for tile in tiles {
            let pxToPt = self.fitWidth / CGFloat(max(1, tile.image.width))
            let yPt = (CGFloat(tile.scaledYStart) * pxToPt).rounded(.down)
            let hPt = max(1, (CGFloat(tile.scaledHeight) * pxToPt).rounded(.up))
            let iv: NSImageView
            if let existing = tileViews[tile.index] {
                iv = existing
            } else {
                let created = NSImageView()
                created.imageScaling = .scaleAxesIndependently
                created.imageAlignment = .alignTop
                addSubview(created)
                tileViews[tile.index] = created
                iv = created
            }
            iv.frame = NSRect(x: 0, y: yPt, width: self.fitWidth, height: hPt)
            iv.image = NSImage(cgImage: tile.image, size: NSSize(width: self.fitWidth, height: hPt))
        }
    }

    /// Simple fallback preview setter (e.g. initial frozen frame while stream starts).
    public func setSingleImage(_ image: CGImage, fitWidth: CGFloat) {
        clear()
        self.fitWidth = max(120, fitWidth)
        let aspect = CGFloat(max(1, image.height)) / CGFloat(max(1, image.width))
        let targetH = max(40, (self.fitWidth * aspect).rounded())
        totalScaledHeight = targetH
        frame = NSRect(x: 0, y: 0, width: self.fitWidth, height: targetH)

        let iv = NSImageView(frame: NSRect(x: 0, y: 0, width: self.fitWidth, height: targetH))
        iv.imageScaling = .scaleAxesIndependently
        iv.image = NSImage(cgImage: image, size: NSSize(width: self.fitWidth, height: targetH))
        addSubview(iv)
        tileViews[0] = iv
    }
}

/// Redesigned 328pt-wide scrolling capture HUD panel matching `SelectionToolbarView` tokens.
@MainActor
public final class ScrollPreviewPanelView: NSView {
    public var onToggleAutoScroll: (() -> Void)?
    public var onUndo: (() -> Void)?
    public var onReset: (() -> Void)?
    public var onCancel: (() -> Void)?
    public var onSave: (() -> Void)?
    public var onCopy: (() -> Void)?
    public var onPanelMoved: (() -> Void)?

    public let chrome: HUDGlassContainerView
    private let titleDragView = PanelTitlebarDragView()
    private let titleLabel = NSTextField(labelWithString: "滚动截长图")
    private let metricsLabel = NSTextField(labelWithString: "等待首帧...")

    private let statusPill = NSView()
    private let statusDot = NSView()
    private let statusSymbolView = NSImageView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "正在初始化画面流...")

    private let previewFrame = NSView()
    public let scrollView = NSScrollView()
    public let documentView = ChunkedPreviewDocumentView(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
    private let jumpToBottomButton: HUDActionButton

    public let autoScrollButton: HUDActionButton
    public let undoButton: HUDActionButton
    public let resetButton: HUDActionButton
    public let cancelButton: HUDActionButton
    public let saveButton: HUDActionButton
    public let copyButton: HUDActionButton

    private var userPausedAutoFollow: Bool = false
    private var isProgrammaticScroll: Bool = false
    private var isCompact: Bool = false

    public var forceSolidSnapshotBackdrop: Bool {
        get { chrome.forceSolidSnapshotBackdrop }
        set { chrome.forceSolidSnapshotBackdrop = newValue }
    }

    public init(blendingMode: NSVisualEffectView.BlendingMode = .behindWindow) {
        self.chrome = HUDGlassContainerView(cornerRadius: HUDStyle.panelCornerRadius, blendingMode: blendingMode)

        self.autoScrollButton = HUDActionButton(
            style: .secondaryPill,
            symbolName: "play.circle",
            title: "自动滚动",
            accessibilityLabel: "自动滚动",
            tooltip: "自动向下滚动并拼接（需辅助功能与事件投递权限）",
            fixedHeight: 32
        )
        self.undoButton = HUDActionButton(
            style: .secondaryPill,
            symbolName: "arrow.uturn.backward",
            title: "撤销",
            accessibilityLabel: "撤销上一段",
            tooltip: "撤销最近一段拼接",
            fixedHeight: 32
        )
        self.resetButton = HUDActionButton(
            style: .secondaryPill,
            symbolName: "arrow.counterclockwise",
            title: "重来",
            accessibilityLabel: "重新开始",
            tooltip: "清空已拼内容并重新捕获首帧",
            fixedHeight: 32
        )
        self.cancelButton = HUDActionButton(
            style: .secondaryPill,
            symbolName: "xmark",
            title: "取消",
            accessibilityLabel: "取消长图",
            tooltip: "取消本次长图捕获 (Esc)",
            fixedHeight: 32
        )
        self.saveButton = HUDActionButton(
            style: .secondaryPill,
            symbolName: "square.and.arrow.down",
            title: "保存",
            accessibilityLabel: "保存长图",
            tooltip: "保存长图到默认目录",
            fixedHeight: 32
        )
        self.copyButton = HUDActionButton(
            style: .primaryMint,
            symbolName: "checkmark",
            title: "复制长图",
            accessibilityLabel: "复制长图到剪贴板",
            tooltip: "完成并复制长图到剪贴板",
            fixedWidth: 104,
            fixedHeight: 32
        )
        self.jumpToBottomButton = HUDActionButton(
            style: .secondaryPill,
            symbolName: "arrow.down",
            title: "回到底部",
            accessibilityLabel: "回到底部",
            tooltip: "恢复自动跟随最新拼接位置",
            fixedWidth: 96,
            fixedHeight: 26
        )

        super.init(frame: NSRect(x: 0, y: 0, width: HUDStyle.panelWidth, height: 480))
        wantsLayer = true
        layer?.masksToBounds = false
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildUI() {
        chrome.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chrome)
        NSLayoutConstraint.activate([
            chrome.leadingAnchor.constraint(equalTo: leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: trailingAnchor),
            chrome.topAnchor.constraint(equalTo: topAnchor),
            chrome.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        let container = chrome.contentContainer

        // Titlebar drag strip (ONLY this strip moves the panel)
        titleDragView.translatesAutoresizingMaskIntoConstraints = false
        titleDragView.onWindowMoved = { [weak self] in
            self?.onPanelMoved?()
        }

        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = HUDStyle.primaryForeground
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        metricsLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        metricsLabel.textColor = HUDStyle.secondaryForeground
        metricsLabel.alignment = .right
        metricsLabel.lineBreakMode = .byTruncatingHead
        metricsLabel.translatesAutoresizingMaskIntoConstraints = false

        titleDragView.addSubview(titleLabel)
        titleDragView.addSubview(metricsLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: titleDragView.leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: titleDragView.centerYAnchor),
            metricsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8),
            metricsLabel.trailingAnchor.constraint(equalTo: titleDragView.trailingAnchor, constant: -12),
            metricsLabel.centerYAnchor.constraint(equalTo: titleDragView.centerYAnchor),
            titleDragView.heightAnchor.constraint(equalToConstant: 32)
        ])

        // Status pill (adaptive height, 6pt dot + symbol + text)
        statusPill.wantsLayer = true
        statusPill.layer?.cornerRadius = 9
        statusPill.layer?.cornerCurve = .continuous
        statusPill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        statusPill.translatesAutoresizingMaskIntoConstraints = false

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3
        statusDot.layer?.backgroundColor = HUDStyle.mint.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        statusSymbolView.imageScaling = .scaleNone
        statusSymbolView.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = HUDStyle.primaryForeground
        statusLabel.maximumNumberOfLines = 2
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        statusPill.addSubview(statusDot)
        statusPill.addSubview(statusSymbolView)
        statusPill.addSubview(statusLabel)
        statusDot.isHidden = true // Crisp SF Symbol leads the status pill cleanly
        NSLayoutConstraint.activate([
            statusSymbolView.leadingAnchor.constraint(equalTo: statusPill.leadingAnchor, constant: 10),
            statusSymbolView.centerYAnchor.constraint(equalTo: statusPill.centerYAnchor),
            statusSymbolView.widthAnchor.constraint(equalToConstant: 14),
            statusSymbolView.heightAnchor.constraint(equalToConstant: 14),

            statusLabel.leadingAnchor.constraint(equalTo: statusSymbolView.trailingAnchor, constant: 7),
            statusLabel.trailingAnchor.constraint(equalTo: statusPill.trailingAnchor, constant: -10),
            statusLabel.topAnchor.constraint(equalTo: statusPill.topAnchor, constant: 6),
            statusLabel.bottomAnchor.constraint(equalTo: statusPill.bottomAnchor, constant: -6),
            statusPill.heightAnchor.constraint(greaterThanOrEqualToConstant: 30)
        ])

        // Preview frame (#101216, R10, separate from outer shadow)
        previewFrame.wantsLayer = true
        previewFrame.layer?.cornerRadius = 10
        previewFrame.layer?.cornerCurve = .continuous
        previewFrame.layer?.masksToBounds = true
        previewFrame.layer?.backgroundColor = HUDStyle.previewCanvasBackground.cgColor
        previewFrame.layer?.borderWidth = 0.5
        previewFrame.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        previewFrame.translatesAutoresizingMaskIntoConstraints = false

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = HUDStyle.previewCanvasBackground
        scrollView.documentView = documentView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(previewDidScroll),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        jumpToBottomButton.isHidden = true
        jumpToBottomButton.target = self
        jumpToBottomButton.action = #selector(tapJumpToBottom)
        jumpToBottomButton.translatesAutoresizingMaskIntoConstraints = false

        previewFrame.addSubview(scrollView)
        previewFrame.addSubview(jumpToBottomButton)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: previewFrame.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: previewFrame.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: previewFrame.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: previewFrame.bottomAnchor),

            jumpToBottomButton.centerXAnchor.constraint(equalTo: previewFrame.centerXAnchor),
            jumpToBottomButton.bottomAnchor.constraint(equalTo: previewFrame.bottomAnchor, constant: -8)
        ])

        // Action row 1
        autoScrollButton.target = self
        autoScrollButton.action = #selector(tapAutoScroll)
        undoButton.target = self
        undoButton.action = #selector(tapUndo)
        undoButton.isEnabled = false
        resetButton.target = self
        resetButton.action = #selector(tapReset)

        let toolRow = NSStackView(views: [autoScrollButton, undoButton, resetButton])
        toolRow.orientation = .horizontal
        toolRow.distribution = .fillEqually
        toolRow.spacing = 6
        toolRow.translatesAutoresizingMaskIntoConstraints = false

        // Action row 2: Cancel / Save / Copy (>=104pt wide)
        cancelButton.target = self
        cancelButton.action = #selector(tapCancel)
        saveButton.target = self
        saveButton.action = #selector(tapSave)
        copyButton.target = self
        copyButton.action = #selector(tapCopy)

        let finishRow = NSStackView(views: [cancelButton, saveButton, copyButton])
        finishRow.orientation = .horizontal
        finishRow.distribution = .fill
        finishRow.spacing = 6
        finishRow.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            cancelButton.widthAnchor.constraint(equalTo: saveButton.widthAnchor),
            copyButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 104)
        ])

        container.addSubview(titleDragView)
        container.addSubview(statusPill)
        container.addSubview(previewFrame)
        container.addSubview(toolRow)
        container.addSubview(finishRow)

        NSLayoutConstraint.activate([
            titleDragView.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            titleDragView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            titleDragView.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            statusPill.topAnchor.constraint(equalTo: titleDragView.bottomAnchor, constant: 4),
            statusPill.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            statusPill.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),

            previewFrame.topAnchor.constraint(equalTo: statusPill.bottomAnchor, constant: 10),
            previewFrame.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            previewFrame.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            previewFrame.bottomAnchor.constraint(equalTo: toolRow.topAnchor, constant: -10),

            toolRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            toolRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            toolRow.heightAnchor.constraint(equalToConstant: 32),
            toolRow.bottomAnchor.constraint(equalTo: finishRow.topAnchor, constant: -6),

            finishRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            finishRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            finishRow.heightAnchor.constraint(equalToConstant: 32),
            finishRow.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)
        ])

        setStatus(text: "等待首帧...", color: HUDStyle.slateBlue, symbolName: "hourglass")
        setControlsReady(false)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Public Updates

    public func setControlsReady(_ ready: Bool) {
        autoScrollButton.isEnabled = ready
        resetButton.isEnabled = ready
        saveButton.isEnabled = ready
        copyButton.isEnabled = ready
        cancelButton.isEnabled = true
    }

    public func setAutoScrollRunning(_ running: Bool) {
        autoScrollButton.displayTitle = running ? "停止滚动" : "自动滚动"
        autoScrollButton.symbolName = running ? "pause.circle.fill" : "play.circle"
        autoScrollButton.isToggleActive = running
        autoScrollButton.setAccessibilityValue(running ? "运行中" : "已停止")
    }

    public func setStatus(text: String, color: NSColor, symbolName: String = "circle.fill") {
        statusLabel.stringValue = text
        statusDot.layer?.backgroundColor = color.cgColor
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        statusSymbolView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        statusSymbolView.contentTintColor = color
    }

    public func setMetrics(width: Int, height: Int, segments: Int, canUndo: Bool) {
        metricsLabel.stringValue = "\(width) × \(height) px · \(segments) 段"
        undoButton.isEnabled = canUndo
    }

    public func updateTiles(
        _ tiles: [ScrollStitcher.PreviewTile],
        width: Int,
        height: Int,
        segments: Int,
        canUndo: Bool
    ) {
        layoutSubtreeIfNeeded()
        setMetrics(width: width, height: height, segments: segments, canUndo: canUndo)
        let fitW = max(200, scrollView.contentSize.width)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        documentView.applyTiles(tiles, totalPixelWidth: width, totalPixelHeight: height, fitWidth: fitW, backingScale: scale)
        if !userPausedAutoFollow {
            scrollToBottomImmediately()
        }
    }

    public func setInitialFallbackImage(_ image: CGImage) {
        let fitW = max(200, scrollView.contentSize.width)
        documentView.setSingleImage(image, fitWidth: fitW)
        scrollToBottomImmediately()
    }

    public func resetPreviewState() {
        documentView.clear()
        userPausedAutoFollow = false
        jumpToBottomButton.isHidden = true
        undoButton.isEnabled = false
        metricsLabel.stringValue = "等待首帧..."
    }

    public func scrollToBottomImmediately() {
        let maxY = max(0, documentView.frame.height - scrollView.contentSize.height)
        isProgrammaticScroll = true
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isProgrammaticScroll = false
        userPausedAutoFollow = false
        jumpToBottomButton.isHidden = true
    }

    public func auditLayout() -> ScrollPanelLayoutAudit {
        layoutSubtreeIfNeeded()
        let buttons: [NSView] = [autoScrollButton, undoButton, resetButton, cancelButton, saveButton, copyButton]
        let rects = buttons.map { $0.convert($0.bounds, to: self) }
        var hasOverlap = false
        for i in 0..<rects.count {
            for j in (i + 1)..<rects.count {
                let inter = rects[i].intersection(rects[j])
                if !inter.isNull && inter.width > 0.5 && inter.height > 0.5 {
                    hasOverlap = true
                }
            }
        }
        var hasClipping = false
        for r in rects {
            if r.minX < -0.5 || r.minY < -0.5 || r.maxX > bounds.width + 0.5 || r.maxY > bounds.height + 0.5 {
                hasClipping = true
            }
        }
        let copyRect = copyButton.convert(copyButton.bounds, to: self)
        let copyContrast = HUDStyle.contrastRatio(foreground: HUDStyle.mintPrimaryText, background: HUDStyle.mint)
        return ScrollPanelLayoutAudit(
            width: Double(bounds.width),
            height: Double(bounds.height),
            isCompact: isCompact,
            hasOverlap: hasOverlap,
            hasClipping: hasClipping,
            primaryCopyWidth: Double(copyRect.width),
            primaryCopyContrastRatio: copyContrast,
            statusText: statusLabel.stringValue
        )
    }

    // MARK: - Scroll Follow & Actions

    @objc private func previewDidScroll() {
        guard !isProgrammaticScroll else { return }
        let docH = documentView.frame.height
        let visRect = scrollView.contentView.bounds
        let distanceFromBottom = docH - visRect.maxY
        if distanceFromBottom > 24 {
            userPausedAutoFollow = true
            jumpToBottomButton.isHidden = false
        } else {
            userPausedAutoFollow = false
            jumpToBottomButton.isHidden = true
        }
    }

    @objc private func tapJumpToBottom() {
        scrollToBottomImmediately()
    }

    @objc private func tapAutoScroll() { onToggleAutoScroll?() }
    @objc private func tapUndo() { onUndo?() }
    @objc private func tapReset() { onReset?() }
    @objc private func tapCancel() { onCancel?() }
    @objc private func tapSave() { onSave?() }
    @objc private func tapCopy() { onCopy?() }
}
