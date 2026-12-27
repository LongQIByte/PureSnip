import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Unified Apple-grade visual design tokens and WCAG contrast helpers shared across
/// `PureSnipApp` and the production visual snapshot harness.
public enum HUDStyle {
    public static func srgb(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    // MARK: - Core Palette (Exact Tokens from Design Specification)

    /// Primary UI text & icons: `#F6F8FB`
    public static let primaryForeground = srgb(0xF6F8FB)
    /// Secondary UI text: `#CBD1DC`
    public static let secondaryForeground = srgb(0xCBD1DC)
    /// Disabled controls: `#858E9D`
    public static let disabledForeground = srgb(0x858E9D)

    /// Signature Mint Green primary button & active border: `#65E0B1`
    public static let mint = srgb(0x65E0B1)
    /// Primary Mint hover: `#7CEAC0`
    public static let mintHover = srgb(0x7CEAC0)
    /// Primary Mint pressed: `#4CCB9A`
    public static let mintPressed = srgb(0x4CCB9A)
    /// Active icon tint on dark glass: `#85EBC3`
    public static let mintActiveIcon = srgb(0x85EBC3)
    /// High-contrast dark ink on Mint primary pill: `#101915` (10.97:1 contrast!)
    public static let mintPrimaryText = srgb(0x101915)

    /// Semantic status colors
    public static let amber = srgb(0xF5A623)
    public static let slateBlue = srgb(0x5294F5)
    public static let danger = srgb(0xFF453A)
    public static let focusRing = srgb(0x92D4FF)

    /// Glass backing overlays
    public static let glassBackingTint = srgb(0x16191F, alpha: 0.86)
    public static let solidReduceTransparencyBacking = srgb(0x252830, alpha: 1.0)
    public static let highContrastBacking = srgb(0x191C22, alpha: 0.96)
    public static let previewCanvasBackground = srgb(0x101216, alpha: 1.0)
    public static let badgeBackground = srgb(0x14171D, alpha: 0.94)

    /// Surface strokes & fills
    public static let glassBorder = NSColor.white.withAlphaComponent(0.20)
    public static let glassBorderHighContrast = NSColor.white.withAlphaComponent(0.42)
    public static let dividerColor = NSColor.white.withAlphaComponent(0.20)
    public static let secondaryPillFill = NSColor.white.withAlphaComponent(0.09)
    public static let controlHoverFill = NSColor.white.withAlphaComponent(0.10)
    public static let controlPressedFill = NSColor.white.withAlphaComponent(0.17)
    public static let activeToolFill = srgb(0x65E0B1, alpha: 0.16)
    public static let activeToolBorder = srgb(0x65E0B1, alpha: 0.40)

    // MARK: - Metrics

    public static let toolbarHeight: CGFloat = 44
    public static let toolbarPadding: CGFloat = 6
    public static let toolbarOuterRadius: CGFloat = 15
    public static let toolbarItemSpacing: CGFloat = 3
    public static let controlCornerRadius: CGFloat = 9
    public static let iconButtonSize: CGFloat = 32
    public static let scrollPillWidth: CGFloat = 68
    public static let copyPillWidth: CGFloat = 74
    public static let panelWidth: CGFloat = 328
    public static let panelCornerRadius: CGFloat = 16

    // MARK: - Accessibility & Contrast Utilities

    @MainActor
    public static var reduceTransparencyEnabled: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    @MainActor
    public static var increaseContrastEnabled: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    @MainActor
    public static var reduceMotionEnabled: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Computes WCAG 2.1 relative luminance for an sRGB color.
    public static func relativeLuminance(of color: NSColor) -> Double {
        guard let c = color.usingColorSpace(.sRGB) else { return 0 }
        func linearize(_ v: CGFloat) -> Double {
            let x = Double(max(0, min(1, v)))
            return x <= 0.03928 ? (x / 12.92) : pow((x + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(c.redComponent)
            + 0.7152 * linearize(c.greenComponent)
            + 0.0722 * linearize(c.blueComponent)
    }

    /// Composites a semi-transparent foreground color over an opaque background color in sRGB.
    public static func compositeOver(_ foreground: NSColor, background: NSColor) -> NSColor {
        guard let fg = foreground.usingColorSpace(.sRGB),
              let bg = background.usingColorSpace(.sRGB) else {
            return foreground
        }
        let a = fg.alphaComponent
        return NSColor(
            srgbRed: fg.redComponent * a + bg.redComponent * (1 - a),
            green: fg.greenComponent * a + bg.greenComponent * (1 - a),
            blue: fg.blueComponent * a + bg.blueComponent * (1 - a),
            alpha: 1.0
        )
    }

    /// Computes WCAG 2.1 contrast ratio between `foreground` and `background` (1.0 ... 21.0).
    public static func contrastRatio(foreground: NSColor, background: NSColor) -> Double {
        let fg = compositeOver(foreground, background: background)
        let l1 = relativeLuminance(of: fg)
        let l2 = relativeLuminance(of: background)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

// MARK: - Non-Clipping Outer Shadow + Contrast-Guaranteed Dark Glass Container

/// Two-layer HUD chrome container:
/// 1. Outer non-clipping view renders crisp continuous-corner drop shadow (`opacity 0.32, offset (0,-5), radius 13`).
/// 2. Inner clipping shell renders `NSVisualEffectView` (`.hudWindow`, `.darkAqua`) + `#16191F @ 0.86` backing layer
///    (or opaque `#252830` under Reduce Transparency / offscreen snapshot mode) + 1-physical-px inner white hairline.
/// 3. `contentContainer` sits ABOVE the backing layer so system vibrancy NEVER washes out text or icons.
@MainActor
public final class HUDGlassContainerView: NSView {
    public let effectView = NSVisualEffectView()
    private let clipShell = NSView()
    private let backingView = NSView()
    private let borderOverlay = NSView()
    public let contentContainer = NSView()

    public let cornerRadius: CGFloat
    public var forceSolidSnapshotBackdrop: Bool = false {
        didSet { updateMaterialAppearance() }
    }

    public init(
        cornerRadius: CGFloat,
        blendingMode: NSVisualEffectView.BlendingMode = .withinWindow
    ) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        appearance = NSAppearance(named: .darkAqua)

        // Outer non-clipping shadow
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.32
        layer?.shadowOffset = CGSize(width: 0, height: -5)
        layer?.shadowRadius = 13

        // Inner clipping container with continuous rounded corners
        clipShell.wantsLayer = true
        clipShell.layer?.cornerRadius = cornerRadius
        clipShell.layer?.cornerCurve = .continuous
        clipShell.layer?.masksToBounds = true
        clipShell.translatesAutoresizingMaskIntoConstraints = false

        effectView.material = .hudWindow
        effectView.blendingMode = blendingMode
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.translatesAutoresizingMaskIntoConstraints = false

        backingView.wantsLayer = true
        backingView.translatesAutoresizingMaskIntoConstraints = false

        // Crisp 1-physical-pixel border layer placed above backing (ignores hit testing)
        borderOverlay.wantsLayer = true
        borderOverlay.layer?.cornerRadius = cornerRadius
        borderOverlay.layer?.cornerCurve = .continuous
        borderOverlay.translatesAutoresizingMaskIntoConstraints = false

        contentContainer.wantsLayer = true
        contentContainer.translatesAutoresizingMaskIntoConstraints = false

        addSubview(clipShell)
        clipShell.addSubview(effectView)
        clipShell.addSubview(backingView)
        clipShell.addSubview(contentContainer)
        clipShell.addSubview(borderOverlay)

        NSLayoutConstraint.activate([
            clipShell.leadingAnchor.constraint(equalTo: leadingAnchor),
            clipShell.trailingAnchor.constraint(equalTo: trailingAnchor),
            clipShell.topAnchor.constraint(equalTo: topAnchor),
            clipShell.bottomAnchor.constraint(equalTo: bottomAnchor),

            effectView.leadingAnchor.constraint(equalTo: clipShell.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: clipShell.trailingAnchor),
            effectView.topAnchor.constraint(equalTo: clipShell.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: clipShell.bottomAnchor),

            backingView.leadingAnchor.constraint(equalTo: clipShell.leadingAnchor),
            backingView.trailingAnchor.constraint(equalTo: clipShell.trailingAnchor),
            backingView.topAnchor.constraint(equalTo: clipShell.topAnchor),
            backingView.bottomAnchor.constraint(equalTo: clipShell.bottomAnchor),

            contentContainer.leadingAnchor.constraint(equalTo: clipShell.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: clipShell.trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: clipShell.topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: clipShell.bottomAnchor),

            borderOverlay.leadingAnchor.constraint(equalTo: clipShell.leadingAnchor),
            borderOverlay.trailingAnchor.constraint(equalTo: clipShell.trailingAnchor),
            borderOverlay.topAnchor.constraint(equalTo: clipShell.topAnchor),
            borderOverlay.bottomAnchor.constraint(equalTo: clipShell.bottomAnchor)
        ])

        updateMaterialAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layout() {
        super.layout()
        updateShadowPathAndHairline()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateShadowPathAndHairline()
    }

    public func updateMaterialAppearance() {
        let solid = forceSolidSnapshotBackdrop || HUDStyle.reduceTransparencyEnabled
        let highContrast = HUDStyle.increaseContrastEnabled

        effectView.isHidden = solid
        if solid {
            backingView.layer?.backgroundColor = (highContrast ? HUDStyle.highContrastBacking : HUDStyle.solidReduceTransparencyBacking).cgColor
        } else {
            backingView.layer?.backgroundColor = (highContrast ? HUDStyle.highContrastBacking : HUDStyle.glassBackingTint).cgColor
        }
        borderOverlay.layer?.borderColor = (highContrast ? HUDStyle.glassBorderHighContrast : HUDStyle.glassBorder).cgColor
        updateShadowPathAndHairline()
    }

    private func updateShadowPathAndHairline() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        borderOverlay.layer?.borderWidth = 1.0 / max(1.0, scale)
        if bounds.width > 0 && bounds.height > 0 {
            let path = CGPath(roundedRect: bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            layer?.shadowPath = path
        }
    }
}

// MARK: - Crisp 1-Physical-Pixel Vertical Divider

@MainActor
public final class HUDVerticalDivider: NSView {
    private let lineLayer = CALayer()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        lineLayer.backgroundColor = HUDStyle.dividerColor.cgColor
        layer?.addSublayer(lineLayer)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 1),
            heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let pxWidth = 1.0 / max(1.0, scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.frame = CGRect(x: (bounds.width - pxWidth) * 0.5, y: 0, width: pxWidth, height: bounds.height)
        CATransaction.commit()
    }
}

// MARK: - Custom Studio HUD Buttons (Zero Leading-Space Hacks, Full Hover/Press/Active/AX States)

@MainActor
public final class HUDActionButton: NSButton {
    public enum Style {
        case icon
        case colorSwatch
        case secondaryPill
        case primaryMint
    }

    public let hudStyle: Style
    public private(set) var isHovered: Bool = false
    public private(set) var isPressedDown: Bool = false
    public var isToggleActive: Bool = false {
        didSet {
            state = isToggleActive ? .on : .off
            updateAppearance()
        }
    }
    public var swatchColor: NSColor = HUDStyle.danger {
        didSet { updateAppearance() }
    }
    public var symbolName: String = "" {
        didSet { updateSymbolImage() }
    }
    public var displayTitle: String = "" {
        didSet {
            titleField.stringValue = displayTitle
            updateAppearance()
            invalidateIntrinsicContentSize()
        }
    }

    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let swatchDot = NSView()
    private let pillStack = NSStackView()
    private var trackingArea: NSTrackingArea?

    public override var isEnabled: Bool {
        didSet { updateAppearance() }
    }

    public init(
        style: Style,
        symbolName: String = "",
        title: String = "",
        accessibilityLabel: String,
        tooltip: String? = nil,
        fixedWidth: CGFloat? = nil,
        fixedHeight: CGFloat = HUDStyle.iconButtonSize
    ) {
        self.hudStyle = style
        self.symbolName = symbolName
        self.displayTitle = title
        super.init(frame: .zero)

        isBordered = false
        self.title = ""
        image = nil
        imagePosition = .imageOnly
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = HUDStyle.controlCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false

        self.toolTip = tooltip ?? accessibilityLabel
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityRole(.button)

        switch style {
        case .icon:
            iconView.imageScaling = .scaleNone
            iconView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(iconView)
            NSLayoutConstraint.activate([
                iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
                iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                widthAnchor.constraint(equalToConstant: fixedWidth ?? HUDStyle.iconButtonSize),
                heightAnchor.constraint(equalToConstant: fixedHeight)
            ])
            updateSymbolImage()

        case .colorSwatch:
            swatchDot.wantsLayer = true
            swatchDot.layer?.cornerRadius = 7
            swatchDot.layer?.borderWidth = 1.0
            swatchDot.layer?.borderColor = HUDStyle.primaryForeground.cgColor
            swatchDot.translatesAutoresizingMaskIntoConstraints = false
            addSubview(swatchDot)
            NSLayoutConstraint.activate([
                swatchDot.centerXAnchor.constraint(equalTo: centerXAnchor),
                swatchDot.centerYAnchor.constraint(equalTo: centerYAnchor),
                swatchDot.widthAnchor.constraint(equalToConstant: 14),
                swatchDot.heightAnchor.constraint(equalToConstant: 14),
                widthAnchor.constraint(equalToConstant: fixedWidth ?? HUDStyle.iconButtonSize),
                heightAnchor.constraint(equalToConstant: fixedHeight)
            ])

        case .secondaryPill, .primaryMint:
            iconView.imageScaling = .scaleNone
            iconView.translatesAutoresizingMaskIntoConstraints = false

            titleField.stringValue = title
            titleField.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            titleField.lineBreakMode = .byClipping
            titleField.maximumNumberOfLines = 1
            titleField.translatesAutoresizingMaskIntoConstraints = false

            pillStack.orientation = .horizontal
            pillStack.alignment = .centerY
            pillStack.spacing = 6
            pillStack.translatesAutoresizingMaskIntoConstraints = false
            pillStack.addArrangedSubview(iconView)
            pillStack.addArrangedSubview(titleField)
            addSubview(pillStack)

            var constraints: [NSLayoutConstraint] = [
                pillStack.centerXAnchor.constraint(equalTo: centerXAnchor),
                pillStack.centerYAnchor.constraint(equalTo: centerYAnchor),
                pillStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
                pillStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
                heightAnchor.constraint(equalToConstant: fixedHeight)
            ]
            if let fw = fixedWidth {
                constraints.append(widthAnchor.constraint(greaterThanOrEqualToConstant: fw))
            }
            NSLayoutConstraint.activate(constraints)
            updateSymbolImage()
        }

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance(animated: true)
    }

    public override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressedDown = false
        updateAppearance(animated: true)
    }

    public override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressedDown = true
        updateAppearance(animated: false)
        super.mouseDown(with: event)
        isPressedDown = false
        updateAppearance(animated: true)
    }

    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        updateAppearance()
        return ok
    }

    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        updateAppearance()
        return ok
    }

    public var currentForegroundColor: NSColor {
        if !isEnabled { return HUDStyle.disabledForeground }
        switch hudStyle {
        case .primaryMint:
            return HUDStyle.mintPrimaryText
        case .secondaryPill:
            return HUDStyle.primaryForeground
        case .icon:
            return isToggleActive ? HUDStyle.mintActiveIcon : HUDStyle.primaryForeground
        case .colorSwatch:
            return swatchColor
        }
    }

    public var currentBackgroundColor: NSColor {
        if !isEnabled {
            switch hudStyle {
            case .primaryMint: return HUDStyle.mint.withAlphaComponent(0.35)
            case .secondaryPill: return HUDStyle.secondaryPillFill.withAlphaComponent(0.05)
            case .icon, .colorSwatch: return .clear
            }
        }
        switch hudStyle {
        case .primaryMint:
            if isPressedDown { return HUDStyle.mintPressed }
            if isHovered { return HUDStyle.mintHover }
            return HUDStyle.mint

        case .secondaryPill:
            if isPressedDown { return HUDStyle.controlPressedFill }
            if isHovered { return NSColor.white.withAlphaComponent(0.14) }
            if isToggleActive { return HUDStyle.activeToolFill }
            return HUDStyle.secondaryPillFill

        case .icon, .colorSwatch:
            if isPressedDown { return HUDStyle.controlPressedFill }
            if isToggleActive { return HUDStyle.activeToolFill }
            if isHovered { return HUDStyle.controlHoverFill }
            return .clear
        }
    }

    private func updateSymbolImage() {
        guard !symbolName.isEmpty else {
            iconView.image = nil
            return
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        iconView.image = img
    }

    private func updateAppearance(animated: Bool = false) {
        let fg = currentForegroundColor
        let bg = currentBackgroundColor
        let isFocused = (window?.firstResponder === self)

        let applyChanges = {
            self.layer?.backgroundColor = bg.cgColor
            if isFocused {
                self.layer?.borderWidth = 2.0
                self.layer?.borderColor = HUDStyle.focusRing.cgColor
            } else if self.isToggleActive && (self.hudStyle == .icon || self.hudStyle == .secondaryPill) {
                self.layer?.borderWidth = 1.0
                self.layer?.borderColor = HUDStyle.activeToolBorder.cgColor
            } else {
                self.layer?.borderWidth = 0
                self.layer?.borderColor = nil
            }
            self.iconView.contentTintColor = fg
            self.titleField.textColor = fg
            self.swatchDot.layer?.backgroundColor = self.swatchColor.cgColor
        }

        if animated && !HUDStyle.reduceMotionEnabled {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.09)
            applyChanges()
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            applyChanges()
            CATransaction.commit()
        }
    }
}

// MARK: - Shared Selection Overlay Visual Drawing (Border, Handles, Crosshair, Pixel-Exact Loupe, Badge)

public enum SelectionVisualRenderer {
    /// Draws a dual-contrast pixel-grid-aligned selection border:
    /// 1 physical px dark outer (`0.82`) + 1 pt `#65E0B1` middle + 1 physical px white inner (`0.90`).
    public static func drawSelectionBorder(
        in ctx: CGContext,
        rect: CGRect,
        bounds: CGRect,
        backingScale: CGFloat,
        isHoverPreview: Bool
    ) {
        let scale = max(1.0, backingScale)
        let px = 1.0 / scale
        let aligned = CGRect(
            x: (rect.minX * scale).rounded() / scale,
            y: (rect.minY * scale).rounded() / scale,
            width: max(px, (rect.width * scale).rounded() / scale),
            height: max(px, (rect.height * scale).rounded() / scale)
        )

        ctx.saveGState()
        defer { ctx.restoreGState() }

        // Inset slightly if touching screen border so the outer hairline is never clipped off-screen.
        let canOutset = aligned.minX >= 2 && aligned.minY >= 2 && aligned.maxX <= bounds.maxX - 2 && aligned.maxY <= bounds.maxY - 2
        let base = canOutset ? aligned : aligned.insetBy(dx: 1.5, dy: 1.5)

        func fillFrame(_ outer: CGRect, thickness: CGFloat, color: CGColor) {
            ctx.setFillColor(color)
            ctx.fill([
                CGRect(x: outer.minX, y: outer.maxY - thickness, width: outer.width, height: thickness),
                CGRect(x: outer.minX, y: outer.minY, width: outer.width, height: thickness),
                CGRect(x: outer.minX, y: outer.minY + thickness, width: thickness, height: max(0, outer.height - thickness * 2)),
                CGRect(x: outer.maxX - thickness, y: outer.minY + thickness, width: thickness, height: max(0, outer.height - thickness * 2))
            ])
        }

        if isHoverPreview {
            // Subtle crisp window-hover highlight
            fillFrame(base.insetBy(dx: -1.5, dy: -1.5), thickness: px, color: NSColor.black.withAlphaComponent(0.70).cgColor)
            fillFrame(base.insetBy(dx: -1.5 + px, dy: -1.5 + px), thickness: 1.5, color: HUDStyle.mint.cgColor)
        } else {
            // Outer dark hairline (1 physical px)
            let darkOuter = base.insetBy(dx: -(1.0 + px), dy: -(1.0 + px))
            fillFrame(darkOuter, thickness: px, color: NSColor.black.withAlphaComponent(0.82).cgColor)
            // Middle Mint line (1.0 pt)
            let mintFrame = base.insetBy(dx: -1.0, dy: -1.0)
            fillFrame(mintFrame, thickness: 1.0, color: HUDStyle.mint.cgColor)
            // Inner crisp white hairline (1 physical px)
            fillFrame(base, thickness: px, color: NSColor.white.withAlphaComponent(0.90).cgColor)
        }
    }

    /// Draws refined studio resize handles:
    /// - 4 corners: `6×6` rounded squares (`R=2`)
    /// - 4 edges: `12×4` capsules (hidden automatically on edges `< 40 pt`)
    public static func drawResizeHandles(
        in ctx: CGContext,
        rect: CGRect,
        backingScale: CGFloat,
        hoveredIndex: Int? = nil,
        draggingIndex: Int? = nil
    ) {
        let px = 1.0 / max(1.0, backingScale)
        let showHorizontalMid = rect.width >= 40
        let showVerticalMid = rect.height >= 40

        struct HandleShape {
            let idx: Int
            let rect: CGRect
            let radius: CGFloat
        }

        var shapes: [HandleShape] = [
            HandleShape(idx: 0, rect: CGRect(x: rect.minX - 3, y: rect.maxY - 3, width: 6, height: 6), radius: 2),
            HandleShape(idx: 2, rect: CGRect(x: rect.maxX - 3, y: rect.maxY - 3, width: 6, height: 6), radius: 2),
            HandleShape(idx: 5, rect: CGRect(x: rect.minX - 3, y: rect.minY - 3, width: 6, height: 6), radius: 2),
            HandleShape(idx: 7, rect: CGRect(x: rect.maxX - 3, y: rect.minY - 3, width: 6, height: 6), radius: 2)
        ]
        if showHorizontalMid {
            shapes.append(HandleShape(idx: 1, rect: CGRect(x: rect.midX - 6, y: rect.maxY - 2, width: 12, height: 4), radius: 2))
            shapes.append(HandleShape(idx: 6, rect: CGRect(x: rect.midX - 6, y: rect.minY - 2, width: 12, height: 4), radius: 2))
        }
        if showVerticalMid {
            shapes.append(HandleShape(idx: 3, rect: CGRect(x: rect.minX - 2, y: rect.midY - 6, width: 4, height: 12), radius: 2))
            shapes.append(HandleShape(idx: 4, rect: CGRect(x: rect.maxX - 2, y: rect.midY - 6, width: 4, height: 12), radius: 2))
        }

        for shape in shapes {
            let isActive = (draggingIndex == shape.idx) || (hoveredIndex == shape.idx)
            let isDimmed = (draggingIndex != nil && draggingIndex != shape.idx)
            let alpha: CGFloat = isDimmed ? 0.35 : 1.0
            let drawRect = isActive ? shape.rect.insetBy(dx: -0.75, dy: -0.75) : shape.rect
            let path = CGPath(roundedRect: drawRect, cornerWidth: shape.radius, cornerHeight: shape.radius, transform: nil)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 2, color: NSColor.black.withAlphaComponent(0.28 * alpha).cgColor)
            ctx.addPath(path)
            ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(path)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.32 * alpha).cgColor)
            ctx.setLineWidth(px)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    /// Compact 12pt cursor crosshair (replaces distracting full-screen green dashed crosshair lines).
    public static func drawCompactCrosshair(in ctx: CGContext, at pt: CGPoint, backingScale: CGFloat) {
        let px = 1.0 / max(1.0, backingScale)
        let arm: CGFloat = 12
        let gap: CGFloat = 3
        ctx.saveGState()
        // Outer dark halo for readability on light backgrounds
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(1.0 + px * 2)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: pt.x - arm, y: pt.y)); ctx.addLine(to: CGPoint(x: pt.x - gap, y: pt.y))
        ctx.move(to: CGPoint(x: pt.x + gap, y: pt.y)); ctx.addLine(to: CGPoint(x: pt.x + arm, y: pt.y))
        ctx.move(to: CGPoint(x: pt.x, y: pt.y - arm)); ctx.addLine(to: CGPoint(x: pt.x, y: pt.y - gap))
        ctx.move(to: CGPoint(x: pt.x, y: pt.y + gap)); ctx.addLine(to: CGPoint(x: pt.x, y: pt.y + arm))
        ctx.strokePath()

        // Inner bright white hairline
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(1.0)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: pt.x - arm, y: pt.y)); ctx.addLine(to: CGPoint(x: pt.x - gap, y: pt.y))
        ctx.move(to: CGPoint(x: pt.x + gap, y: pt.y)); ctx.addLine(to: CGPoint(x: pt.x + arm, y: pt.y))
        ctx.move(to: CGPoint(x: pt.x, y: pt.y - arm)); ctx.addLine(to: CGPoint(x: pt.x, y: pt.y - gap))
        ctx.move(to: CGPoint(x: pt.x, y: pt.y + gap)); ctx.addLine(to: CGPoint(x: pt.x, y: pt.y + arm))
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Draws the `24 pt`-high dimension pill (`R=7`, `#14171D @ 0.94`, monospaced 12pt medium) and returns its frame.
    @discardableResult
    public static func drawDimensionBadge(
        in ctx: CGContext,
        text: String,
        selectionRect: CGRect,
        safeAreaRect: CGRect
    ) -> CGRect {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: HUDStyle.primaryForeground
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let textSize = str.size()
        let badgeSize = CGSize(width: ceil(textSize.width) + 16, height: 24)
        let pillRect = HUDPlacement.placeDimensionBadge(
            selectionRect: selectionRect,
            badgeSize: badgeSize,
            safeAreaRect: safeAreaRect
        )

        let path = CGPath(roundedRect: pillRect, cornerWidth: 7, cornerHeight: 7, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(HUDStyle.badgeBackground.cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(HUDStyle.glassBorder.cgColor)
        ctx.setLineWidth(0.5)
        ctx.strokePath()
        ctx.restoreGState()

        str.draw(at: CGPoint(
            x: pillRect.minX + 8,
            y: pillRect.minY + (badgeSize.height - textSize.height) * 0.5
        ))
        return pillRect
    }

    /// Pixel-exact `104×104` (+ `24 pt` info footer) square-cell `13×13` magnifier loupe (`8 pt` per cell).
    /// Uses `floor` pixel indexing and renders checkerboard for out-of-bounds edges so the center cell `(6, 6)`
    /// is ALWAYS the exact physical pixel under the cursor — even at `(0, 0)` or `(maxX, maxY)`!
    @discardableResult
    public static func drawPixelLoupe(
        in ctx: CGContext,
        cursorPoint: CGPoint,
        viewBounds: CGRect,
        safeAreaRect: CGRect,
        frozenImage: CGImage
    ) -> CGRect {
        let cellCount = 13
        let gridHalf = 6
        let cellPt: CGFloat = 8.0
        let previewSide = CGFloat(cellCount) * cellPt // 104 pt
        let footerH: CGFloat = 24.0
        let loupeSize = CGSize(width: previewSide, height: previewSide + footerH)

        let container = HUDPlacement.placeLoupe(
            cursorPoint: cursorPoint,
            loupeSize: loupeSize,
            safeAreaRect: safeAreaRect
        )
        let previewRect = CGRect(x: container.minX, y: container.minY + footerH, width: previewSide, height: previewSide)

        // Exact floor pixel indexing into frozenImage (top-left origin)
        let sx = CGFloat(frozenImage.width) / max(1, viewBounds.width)
        let sy = CGFloat(frozenImage.height) / max(1, viewBounds.height)
        let pxCenterX = max(0, min(frozenImage.width - 1, Int(floor(cursorPoint.x * sx))))
        let pxCenterY = max(0, min(frozenImage.height - 1, Int(floor((viewBounds.height - cursorPoint.y) * sy))))

        let clipPath = CGPath(roundedRect: container, cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 12, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.addPath(clipPath)
        ctx.setFillColor(HUDStyle.badgeBackground.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        // Fill preview area with crisp checkerboard for out-of-bounds screen edges
        for row in 0..<cellCount {
            for col in 0..<cellCount {
                let isLight = ((row + col) % 2) == 0
                ctx.setFillColor(isLight ? NSColor(white: 0.22, alpha: 1).cgColor : NSColor(white: 0.14, alpha: 1).cgColor)
                ctx.fill(CGRect(
                    x: previewRect.minX + CGFloat(col) * cellPt,
                    y: previewRect.minY + CGFloat(row) * cellPt,
                    width: cellPt,
                    height: cellPt
                ))
            }
        }

        // Compute valid intersection of `[pxCenterX - 6 ..< pxCenterX + 7]` with `[0 ..< imgW)`
        let srcMinX = max(0, pxCenterX - gridHalf)
        let srcMaxX = min(frozenImage.width, pxCenterX + gridHalf + 1)
        let srcMinY = max(0, pxCenterY - gridHalf)
        let srcMaxY = min(frozenImage.height, pxCenterY + gridHalf + 1)
        if srcMaxX > srcMinX && srcMaxY > srcMinY {
            let cropRect = CGRect(x: srcMinX, y: srcMinY, width: srcMaxX - srcMinX, height: srcMaxY - srcMinY)
            if let patch = frozenImage.cropping(to: cropRect) {
                let destColStart = srcMinX - (pxCenterX - gridHalf)
                let destRowTopStart = srcMinY - (pxCenterY - gridHalf)
                let destW = CGFloat(srcMaxX - srcMinX) * cellPt
                let destH = CGFloat(srcMaxY - srcMinY) * cellPt
                // Convert top-down row offset inside previewRect to Quartz bottom-left Y
                let destY = previewRect.maxY - CGFloat(destRowTopStart) * cellPt - destH
                let destX = previewRect.minX + CGFloat(destColStart) * cellPt
                ctx.interpolationQuality = .none
                ctx.draw(patch, in: CGRect(x: destX, y: destY, width: destW, height: destH))
            }
        }

        // Subtle pixel grid + crisp dual-contrast center cell reticle
        let centerCell = CGRect(
            x: previewRect.minX + CGFloat(gridHalf) * cellPt,
            y: previewRect.minY + CGFloat(gridHalf) * cellPt,
            width: cellPt,
            height: cellPt
        )
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(2.0)
        ctx.stroke(centerCell.insetBy(dx: -0.5, dy: -0.5))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.0)
        ctx.stroke(centerCell.insetBy(dx: 0.5, dy: 0.5))

        // Footer bar background & coordinates
        ctx.setFillColor(HUDStyle.badgeBackground.cgColor)
        ctx.fill(CGRect(x: container.minX, y: container.minY, width: previewSide, height: footerH))

        let coordText = "\(pxCenterX), \(pxCenterY)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: HUDStyle.primaryForeground
        ]
        let attrStr = NSAttributedString(string: coordText, attributes: attrs)
        let sz = attrStr.size()
        attrStr.draw(at: CGPoint(
            x: container.minX + (previewSide - sz.width) * 0.5,
            y: container.minY + (footerH - sz.height) * 0.5
        ))
        ctx.restoreGState()

        // Outer hairline border
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.setStrokeColor(HUDStyle.glassBorder.cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        return container
    }
}
