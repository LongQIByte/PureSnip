import AppKit
import CoreGraphics
import Foundation

/// Structured layout & accessibility audit snapshot produced directly from the real `SelectionToolbarView`.
public struct ToolbarLayoutAudit: Codable, Sendable, Equatable {
    public struct ControlEntry: Codable, Sendable, Equatable {
        public let identifier: String
        public let accessibilityLabel: String
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
        public let isHidden: Bool
        public let isEnabled: Bool
    }

    public let mode: String
    public let width: Double
    public let height: Double
    public let leftInset: Double
    public let rightInset: Double
    public let insetDelta: Double
    public let hasOverlap: Bool
    public let hasClipping: Bool
    public let primaryCopyContrastRatio: Double
    public let secondaryLabelContrastRatio: Double
    public let activeIconContrastRatio: Double
    public let controls: [ControlEntry]
}

/// Production floating HUD toolbar rendered below/around the selection rectangle.
///
/// Exact specifications:
/// - Height 44 pt, padding 6 pt, item gap 3 pt, outer R15 continuous, inner R9 continuous
/// - Separate non-clipping outer shadow container + contrast-guaranteed dark frosted glass
/// - Dynamic width computed strictly from `stack.fittingSize` (zero trailing dead space; symmetric 6pt margins)
/// - Window Shadow toggle (`rectangle.on.rectangle`) shown ONLY in window capture mode
/// - Mosaic button supports switching between pixelated mosaic and solid opaque redaction
@MainActor
public final class SelectionToolbarView: NSView {
    public var onScrollCapture: (() -> Void)?
    public var onSelectTool: ((AnnotationTool) -> Void)?
    public var onToggleRedactionStyle: (() -> Void)?
    public var onCycleColor: (() -> Void)?
    public var onUndo: (() -> Void)?
    public var onToggleWindowShadow: (() -> Void)?
    public var onCancel: (() -> Void)?
    public var onSave: (() -> Void)?
    public var onCopy: (() -> Void)?

    public let chrome: HUDGlassContainerView
    private let stack = NSStackView()

    private let scrollButton: HUDActionButton
    private var toolButtons: [AnnotationTool: HUDActionButton] = [:]
    private let colorButton: HUDActionButton
    private let undoButton: HUDActionButton
    private let windowShadowButton: HUDActionButton
    private let cancelButton: HUDActionButton
    private let saveButton: HUDActionButton
    private let copyButton: HUDActionButton

    private var orderedVisibleControls: [(id: String, view: NSView)] = []
    private var isWindowMode: Bool = false
    private var isWindowShadowEnabled: Bool = true
    private var isLoadingWindow: Bool = false
    private var redactionStyle: RedactionStyle = .mosaic

    public var forceSolidSnapshotBackdrop: Bool {
        get { chrome.forceSolidSnapshotBackdrop }
        set { chrome.forceSolidSnapshotBackdrop = newValue }
    }

    public init(blendingMode: NSVisualEffectView.BlendingMode = .withinWindow) {
        self.chrome = HUDGlassContainerView(cornerRadius: HUDStyle.toolbarOuterRadius, blendingMode: blendingMode)

        self.scrollButton = HUDActionButton(
            style: .secondaryPill,
            symbolName: "arrow.down.to.line",
            title: "长图",
            accessibilityLabel: "滚动截长图",
            tooltip: "对此区域开始滚动截长图 (L)",
            fixedWidth: HUDStyle.scrollPillWidth
        )
        self.colorButton = HUDActionButton(
            style: .colorSwatch,
            accessibilityLabel: "标注颜色",
            tooltip: "切换标注颜色"
        )
        self.undoButton = HUDActionButton(
            style: .icon,
            symbolName: "arrow.uturn.backward",
            accessibilityLabel: "撤销标注",
            tooltip: "撤销上一步标注 (⌘Z)"
        )
        self.windowShadowButton = HUDActionButton(
            style: .icon,
            symbolName: "rectangle.on.rectangle",
            accessibilityLabel: "窗口阴影",
            tooltip: "窗口阴影（⌥ 单击切换）"
        )
        self.cancelButton = HUDActionButton(
            style: .icon,
            symbolName: "xmark",
            accessibilityLabel: "取消截图",
            tooltip: "取消 (Esc)"
        )
        self.saveButton = HUDActionButton(
            style: .icon,
            symbolName: "square.and.arrow.down",
            accessibilityLabel: "保存截图",
            tooltip: "保存到默认目录 (⌘S)"
        )
        self.copyButton = HUDActionButton(
            style: .primaryMint,
            symbolName: "checkmark",
            title: "复制",
            accessibilityLabel: "复制到剪贴板",
            tooltip: "复制到剪贴板 (Enter / ⌘C)",
            fixedWidth: HUDStyle.copyPillWidth
        )

        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var fittingSize: NSSize {
        layoutSubtreeIfNeeded()
        let contentSize = stack.fittingSize
        return NSSize(width: ceil(contentSize.width), height: HUDStyle.toolbarHeight)
    }

    private func buildUI() {
        chrome.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chrome)
        NSLayoutConstraint.activate([
            chrome.leadingAnchor.constraint(equalTo: leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: trailingAnchor),
            chrome.topAnchor.constraint(equalTo: topAnchor),
            chrome.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: HUDStyle.toolbarHeight)
        ])

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = HUDStyle.toolbarItemSpacing
        stack.edgeInsets = NSEdgeInsets(
            top: HUDStyle.toolbarPadding,
            left: HUDStyle.toolbarPadding,
            bottom: HUDStyle.toolbarPadding,
            right: HUDStyle.toolbarPadding
        )
        stack.translatesAutoresizingMaskIntoConstraints = false

        scrollButton.target = self
        scrollButton.action = #selector(tapScrollCapture)
        stack.addArrangedSubview(scrollButton)
        orderedVisibleControls.append(("scroll", scrollButton))

        let div1 = HUDVerticalDivider()
        stack.addArrangedSubview(div1)

        let tools: [(AnnotationTool, String, String, String)] = [
            (.rectangle, "rectangle", "矩形标注", "矩形标注"),
            (.arrow, "arrow.up.right", "箭头标注", "箭头标注"),
            (.mosaic, "square.grid.3x3", "马赛克与遮挡", "马赛克打码（再次点击切换实色遮挡）"),
            (.freehand, "pencil", "画笔标注", "画笔标注")
        ]
        for (idx, (tool, sym, axLabel, tip)) in tools.enumerated() {
            let btn = HUDActionButton(
                style: .icon,
                symbolName: sym,
                accessibilityLabel: axLabel,
                tooltip: tip
            )
            btn.tag = idx
            btn.target = self
            btn.action = #selector(tapTool(_:))
            toolButtons[tool] = btn
            stack.addArrangedSubview(btn)
            orderedVisibleControls.append(("tool_\(tool.rawValue)", btn))
        }

        colorButton.target = self
        colorButton.action = #selector(tapCycleColor)
        stack.addArrangedSubview(colorButton)
        orderedVisibleControls.append(("color", colorButton))

        undoButton.target = self
        undoButton.action = #selector(tapUndo)
        stack.addArrangedSubview(undoButton)
        orderedVisibleControls.append(("undo", undoButton))

        let div2 = HUDVerticalDivider()
        stack.addArrangedSubview(div2)

        windowShadowButton.target = self
        windowShadowButton.action = #selector(tapWindowShadow)
        windowShadowButton.isHidden = true // Shown ONLY in window mode
        stack.addArrangedSubview(windowShadowButton)
        orderedVisibleControls.append(("window_shadow", windowShadowButton))

        cancelButton.target = self
        cancelButton.action = #selector(tapCancel)
        stack.addArrangedSubview(cancelButton)
        orderedVisibleControls.append(("cancel", cancelButton))

        saveButton.target = self
        saveButton.action = #selector(tapSave)
        stack.addArrangedSubview(saveButton)
        orderedVisibleControls.append(("save", saveButton))

        copyButton.target = self
        copyButton.action = #selector(tapCopy)
        stack.addArrangedSubview(copyButton)
        orderedVisibleControls.append(("copy", copyButton))

        chrome.contentContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: chrome.contentContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: chrome.contentContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: chrome.contentContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: chrome.contentContainer.bottomAnchor)
        ])
    }

    /// Synchronizes every visual, toggle, loading, and accessibility state cleanly.
    public func updateState(
        activeTool: AnnotationTool,
        redactionStyle: RedactionStyle = .mosaic,
        activeColor: AnnotationColor,
        canUndo: Bool,
        isWindowMode: Bool,
        includeWindowShadow: Bool,
        isLoadingWindow: Bool = false
    ) {
        self.isWindowMode = isWindowMode
        self.isWindowShadowEnabled = includeWindowShadow
        self.isLoadingWindow = isLoadingWindow
        self.redactionStyle = redactionStyle

        for (tool, btn) in toolButtons {
            let selected = (tool == activeTool)
            btn.isToggleActive = selected
            btn.isEnabled = !isLoadingWindow
            if tool == .mosaic {
                btn.symbolName = (redactionStyle == .solid) ? "rectangle.inset.filled" : "square.grid.3x3"
                let modeText = (redactionStyle == .solid) ? "实色遮挡" : "像素马赛克"
                btn.toolTip = "打码工具：当前为\(modeText)（点击选中，再次点击或右键切换样式）"
                btn.setAccessibilityValue(selected ? "已启用-\(modeText)" : modeText)
            } else {
                btn.setAccessibilityValue(selected ? "已启用" : "未启用")
            }
        }

        colorButton.swatchColor = NSColor(srgbRed: activeColor.r, green: activeColor.g, blue: activeColor.b, alpha: 1.0)
        colorButton.isEnabled = !isLoadingWindow

        undoButton.isEnabled = canUndo && !isLoadingWindow

        windowShadowButton.isHidden = !isWindowMode
        windowShadowButton.isToggleActive = includeWindowShadow
        windowShadowButton.isEnabled = !isLoadingWindow
        windowShadowButton.setAccessibilityValue(includeWindowShadow ? "开" : "关")

        scrollButton.isEnabled = !isLoadingWindow
        saveButton.isEnabled = !isLoadingWindow
        copyButton.isEnabled = !isLoadingWindow
        cancelButton.isEnabled = true

        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// Computes an objective geometric + contrast audit directly from live rendered frames.
    public func auditLayout() -> ToolbarLayoutAudit {
        layoutSubtreeIfNeeded()
        var entries: [ToolbarLayoutAudit.ControlEntry] = []
        var visibleRects: [CGRect] = []

        for (id, view) in orderedVisibleControls {
            let rectInSelf = view.convert(view.bounds, to: self)
            entries.append(ToolbarLayoutAudit.ControlEntry(
                identifier: id,
                accessibilityLabel: view.accessibilityLabel() ?? id,
                x: Double(rectInSelf.minX),
                y: Double(rectInSelf.minY),
                width: Double(rectInSelf.width),
                height: Double(rectInSelf.height),
                isHidden: view.isHidden,
                isEnabled: (view as? NSControl)?.isEnabled ?? true
            ))
            if !view.isHidden {
                visibleRects.append(rectInSelf)
            }
        }

        let leftInset = visibleRects.map { Double($0.minX) }.min() ?? 0
        let maxRight = visibleRects.map { Double($0.maxX) }.max() ?? 0
        let rightInset = Double(bounds.width) - maxRight

        var hasOverlap = false
        for i in 0..<visibleRects.count {
            for j in (i + 1)..<visibleRects.count {
                let inter = visibleRects[i].intersection(visibleRects[j])
                if !inter.isNull && inter.width > 0.5 && inter.height > 0.5 {
                    hasOverlap = true
                }
            }
        }

        var hasClipping = false
        for r in visibleRects {
            if r.minX < -0.5 || r.minY < -0.5 || r.maxX > bounds.width + 0.5 || r.maxY > bounds.height + 0.5 {
                hasClipping = true
            }
        }

        let backingOpaque = HUDStyle.solidReduceTransparencyBacking
        let copyContrast = HUDStyle.contrastRatio(foreground: HUDStyle.mintPrimaryText, background: HUDStyle.mint)
        let secondaryBg = HUDStyle.compositeOver(HUDStyle.secondaryPillFill, background: backingOpaque)
        let secondaryContrast = HUDStyle.contrastRatio(foreground: HUDStyle.primaryForeground, background: secondaryBg)
        let activeBg = HUDStyle.compositeOver(HUDStyle.activeToolFill, background: backingOpaque)
        let activeContrast = HUDStyle.contrastRatio(foreground: HUDStyle.mintActiveIcon, background: activeBg)

        return ToolbarLayoutAudit(
            mode: isWindowMode ? "window" : "region",
            width: Double(bounds.width),
            height: Double(bounds.height),
            leftInset: leftInset,
            rightInset: rightInset,
            insetDelta: abs(leftInset - rightInset),
            hasOverlap: hasOverlap,
            hasClipping: hasClipping,
            primaryCopyContrastRatio: copyContrast,
            secondaryLabelContrastRatio: secondaryContrast,
            activeIconContrastRatio: activeContrast,
            controls: entries
        )
    }

    // MARK: - Actions

    @objc private func tapScrollCapture() { onScrollCapture?() }
    @objc private func tapCycleColor() { onCycleColor?() }
    @objc private func tapUndo() { onUndo?() }
    @objc private func tapWindowShadow() { onToggleWindowShadow?() }
    @objc private func tapCancel() { onCancel?() }
    @objc private func tapSave() { onSave?() }
    @objc private func tapCopy() { onCopy?() }

    @objc private func tapTool(_ sender: NSButton) {
        let order: [AnnotationTool] = [.rectangle, .arrow, .mosaic, .freehand]
        guard sender.tag >= 0 && sender.tag < order.count else { return }
        let tapped = order[sender.tag]
        if tapped == .mosaic, toolButtons[.mosaic]?.isToggleActive == true {
            // Clicking active mosaic toggles between pixelated mosaic and solid opaque redaction;
            // Option-click or second toggle lets users switch effortlessly.
            if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
                onToggleRedactionStyle?()
                return
            }
        }
        onSelectTool?(tapped)
    }

    public override func rightMouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let mosaicBtn = toolButtons[.mosaic] {
            let mosaicRect = mosaicBtn.convert(mosaicBtn.bounds, to: self)
            if mosaicRect.contains(pt) {
                onToggleRedactionStyle?()
                return
            }
        }
        super.rightMouseDown(with: event)
    }
}
