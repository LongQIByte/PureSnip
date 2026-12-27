import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PureSnipCore
import UniformTypeIdentifiers

/// Production visual snapshot & layout assertion runner.
/// Instantiates the EXACT production `SelectionToolbarView`, `ScrollPreviewPanelView`,
/// `ToastHUD`, and `SelectionVisualRenderer` inside offscreen AppKit windows (zero TCC,
/// zero ScreenCaptureKit, zero fake mockup duplication).
struct SnapshotAuditReport: Codable {
    let toolbarWindow: ToolbarLayoutAudit
    let toolbarRegion: ToolbarLayoutAudit
    let scrollPanel: ScrollPanelLayoutAudit
    let assertionsPassed: Bool
    let failures: [String]
}

@MainActor
func runVisualSnapshots(outputDir: URL) throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)

    try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

    func savePNG(_ cgImage: CGImage, name: String) throws {
        let url = outputDir.appendingPathComponent("\(name).png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "VisualSnapshotRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot create PNG destination"])
        }
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: 144.0,
            kCGImagePropertyDPIHeight: 144.0
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "VisualSnapshotRunner", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
    }

    func renderOffscreenView(_ rootView: NSView, size: CGSize) throws -> CGImage {
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        rootView.frame = NSRect(origin: .zero, size: size)
        win.contentView = rootView
        rootView.layoutSubtreeIfNeeded()
        rootView.displayIfNeeded()

        let wPx = Int(size.width * 2)
        let hPx = Int(size.height * 2)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: wPx,
            pixelsHigh: hPx,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "VisualSnapshotRunner", code: 3)
        }
        rep.size = size
        rootView.cacheDisplay(in: rootView.bounds, to: rep)
        guard let cg = rep.cgImage else {
            throw NSError(domain: "VisualSnapshotRunner", code: 4)
        }
        return cg
    }

    /// Generates a crisp fictional macOS window canvas with transparent drop shadow & rounded corners.
    func makeFictionalWindowBackdrop(size: CGSize, darkBackdrop: Bool) -> NSView {
        final class BackdropView: NSView {
            let dark: Bool
            init(frame: NSRect, dark: Bool) {
                self.dark = dark
                super.init(frame: frame)
                wantsLayer = true
            }
            @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
            override func draw(_ dirtyRect: NSRect) {
                guard let ctx = NSGraphicsContext.current?.cgContext else { return }
                let bgColor = dark ? HUDStyle.srgb(0x181A20) : HUDStyle.srgb(0xF5F6F8)
                ctx.setFillColor(bgColor.cgColor)
                ctx.fill(bounds)

                // Fictional Notes window card with soft native-style drop shadow
                let card = CGRect(x: 98, y: 145, width: 644, height: 384)
                let cardPath = CGPath(roundedRect: card, cornerWidth: 16, cornerHeight: 16, transform: nil)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 42, color: NSColor.black.withAlphaComponent(0.36).cgColor)
                ctx.addPath(cardPath)
                ctx.setFillColor(HUDStyle.srgb(0xFAFAFC).cgColor)
                ctx.fillPath()
                ctx.restoreGState()

                ctx.addPath(cardPath)
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.22).cgColor)
                ctx.setLineWidth(0.5)
                ctx.strokePath()

                // Traffic lights & title
                let dots: [UInt32] = [0xFF6057, 0xFFBD44, 0x29C840]
                for (i, hex) in dots.enumerated() {
                    ctx.setFillColor(HUDStyle.srgb(hex).cgColor)
                    ctx.fillEllipse(in: CGRect(x: card.minX + 18 + CGFloat(i) * 20, y: card.maxY - 28, width: 12, height: 12))
                }
                let titleStr = NSAttributedString(
                    string: "Notes",
                    attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: HUDStyle.srgb(0x303642)]
                )
                titleStr.draw(at: CGPoint(x: card.midX - titleStr.size().width * 0.5, y: card.maxY - 30))

                ctx.setFillColor(NSColor.black.withAlphaComponent(0.10).cgColor)
                ctx.fill(CGRect(x: card.minX, y: card.maxY - 45, width: card.width, height: 0.5))

                let heading = NSAttributedString(
                    string: "PureSnip Visual Audit",
                    attributes: [.font: NSFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: HUDStyle.srgb(0x242831)]
                )
                heading.draw(at: CGPoint(x: card.minX + 46, y: card.maxY - 98))

                for (i, rowTitle) in ["Window capture with native shadow", "Selection tools & zero-leak redaction", "Closed-loop scrolling capture"].enumerated() {
                    let rowY = card.maxY - 184 - CGFloat(i) * 76
                    let rowRect = CGRect(x: card.minX + 46, y: rowY, width: card.width - 92, height: 58)
                    let rp = CGPath(roundedRect: rowRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
                    ctx.addPath(rp)
                    ctx.setFillColor(HUDStyle.srgb(0xECEEF2).cgColor)
                    ctx.fillPath()
                    let text = NSAttributedString(
                        string: rowTitle,
                        attributes: [.font: NSFont.systemFont(ofSize: 14.5, weight: .medium), .foregroundColor: HUDStyle.srgb(0x313644)]
                    )
                    text.draw(at: CGPoint(x: rowRect.minX + 20, y: rowRect.midY - text.size().height * 0.5))
                }
            }
        }
        return BackdropView(frame: NSRect(origin: .zero, size: size), dark: darkBackdrop)
    }

    var failures: [String] = []
    let sceneSize = CGSize(width: 840, height: 610)
    let windowBodyRect = CGRect(x: 98, y: 145, width: 644, height: 384)

    // 1. Real Production SelectionToolbarView (Window Mode) on Light & Dark Backdrops
    var windowAudit: ToolbarLayoutAudit!
    for isDark in [false, true] {
        let host = makeFictionalWindowBackdrop(size: sceneSize, darkBackdrop: isDark)
        let toolbar = SelectionToolbarView(blendingMode: .withinWindow)
        toolbar.forceSolidSnapshotBackdrop = true
        toolbar.updateState(
            activeTool: .none,
            redactionStyle: .mosaic,
            activeColor: .red,
            canUndo: true,
            isWindowMode: true,
            includeWindowShadow: true,
            isLoadingWindow: false
        )
        let barSize = toolbar.fittingSize
        let placement = HUDPlacement.placeSelectionToolbar(HUDPlacement.ToolbarInput(
            selectionRect: windowBodyRect,
            toolbarSize: barSize,
            viewBounds: NSRect(origin: .zero, size: sceneSize),
            safeAreaRect: NSRect(origin: .zero, size: sceneSize)
        ))
        toolbar.frame = placement.frame
        host.addSubview(toolbar)

        let rendered = try renderOffscreenView(host, size: sceneSize)
        try savePNG(rendered, name: isDark ? "toolbar-window-dark" : "toolbar-window-light")
        if !isDark {
            windowAudit = toolbar.auditLayout()
        }
    }

    // 2. Real Production SelectionToolbarView (Region Mode) + SelectionVisualRenderer (Border, Handles, Badge, Loupe)
    final class RegionSceneView: NSView {
        let selRect: CGRect
        let syntheticBackdrop: CGImage
        init(frame: NSRect, selRect: CGRect) {
            self.selRect = selRect
            // Build deterministic synthetic 2x backdrop image for loupe sampling
            let w = Int(frame.width * 2), h = Int(frame.height * 2)
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
            ctx.setFillColor(HUDStyle.srgb(0xF5F6F8).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            for y in stride(from: 0, to: h, by: 40) {
                ctx.setFillColor(HUDStyle.srgb(0xE2E7EE).cgColor)
                ctx.fill(CGRect(x: 0, y: y, width: w, height: 1))
            }
            ctx.setFillColor(HUDStyle.srgb(0x2D333F).cgColor)
            ctx.fill(CGRect(x: 240, y: 360, width: 920, height: 520))
            ctx.setFillColor(HUDStyle.mint.cgColor)
            ctx.fill(CGRect(x: 280, y: 780, width: 220, height: 48))
            self.syntheticBackdrop = ctx.makeImage()!
            super.init(frame: frame)
            wantsLayer = true
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.draw(syntheticBackdrop, in: bounds)
            // 32% scrim outside selection
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.32).cgColor)
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(selRect)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()

            SelectionVisualRenderer.drawSelectionBorder(in: ctx, rect: selRect, bounds: bounds, backingScale: 2.0, isHoverPreview: false)
            SelectionVisualRenderer.drawResizeHandles(in: ctx, rect: selRect, backingScale: 2.0, hoveredIndex: 7)
            _ = SelectionVisualRenderer.drawDimensionBadge(in: ctx, text: "920 × 520 px", selectionRect: selRect, safeAreaRect: bounds)
            SelectionVisualRenderer.drawCompactCrosshair(in: ctx, at: CGPoint(x: 160, y: 420), backingScale: 2.0)
            _ = SelectionVisualRenderer.drawPixelLoupe(in: ctx, cursorPoint: CGPoint(x: 160, y: 420), viewBounds: bounds, safeAreaRect: bounds, frozenImage: syntheticBackdrop)
        }
    }

    let regionSel = CGRect(x: 120, y: 180, width: 460, height: 260)
    let regionHost = RegionSceneView(frame: NSRect(origin: .zero, size: sceneSize), selRect: regionSel)
    let regionToolbar = SelectionToolbarView(blendingMode: .withinWindow)
    regionToolbar.forceSolidSnapshotBackdrop = true
    regionToolbar.updateState(
        activeTool: .rectangle,
        redactionStyle: .mosaic,
        activeColor: .red,
        canUndo: true,
        isWindowMode: false,
        includeWindowShadow: false,
        isLoadingWindow: false
    )
    let regionBarSize = regionToolbar.fittingSize
    let regionPlacement = HUDPlacement.placeSelectionToolbar(HUDPlacement.ToolbarInput(
        selectionRect: regionSel,
        toolbarSize: regionBarSize,
        viewBounds: NSRect(origin: .zero, size: sceneSize),
        safeAreaRect: NSRect(origin: .zero, size: sceneSize)
    ))
    regionToolbar.frame = regionPlacement.frame
    regionHost.addSubview(regionToolbar)
    let regionImg = try renderOffscreenView(regionHost, size: sceneSize)
    try savePNG(regionImg, name: "toolbar-region-light")
    let regionAudit = regionToolbar.auditLayout()

    // 3. Real Production ScrollPreviewPanelView
    let panelHostSize = CGSize(width: 420, height: 580)
    let panelHost = NSView(frame: NSRect(origin: .zero, size: panelHostSize))
    panelHost.wantsLayer = true
    panelHost.layer?.backgroundColor = HUDStyle.srgb(0x181A20).cgColor

    let scrollPanel = ScrollPreviewPanelView(blendingMode: .behindWindow)
    scrollPanel.forceSolidSnapshotBackdrop = true
    scrollPanel.frame = NSRect(x: 46, y: 36, width: HUDStyle.panelWidth, height: 508)
    scrollPanel.setControlsReady(true)
    scrollPanel.setAutoScrollRunning(true)
    scrollPanel.setStatus(text: "自动滚动 · 12 段（移动鼠标或按 Esc 暂停）", color: HUDStyle.mint, symbolName: "checkmark.circle")
    scrollPanel.setMetrics(width: 1440, height: 8640, segments: 12, canUndo: true)

    // Populate ALL synthetic preview tiles inside the real panel
    let stitcher = ScrollStitcher(configuration: .init(scaleFactor: 2.0))
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let pCtx = CGContext(data: nil, width: 600, height: 1200, bitsPerComponent: 8, bytesPerRow: 2400, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
    pCtx.setFillColor(HUDStyle.srgb(0xF6F8FB).cgColor)
    pCtx.fill(CGRect(x: 0, y: 0, width: 600, height: 1200))
    for i in 0..<12 {
        pCtx.setFillColor(HUDStyle.srgb(i % 2 == 0 ? 0xE8EDF4 : 0xDCE5F0).cgColor)
        pCtx.fill(CGRect(x: 24, y: 20 + i * 96, width: 552, height: 74))
        pCtx.setFillColor(HUDStyle.mint.cgColor)
        pCtx.fill(CGRect(x: 40, y: 42 + i * 96, width: 120, height: 24))
        pCtx.setFillColor(HUDStyle.srgb(0x303642).cgColor)
        pCtx.fill(CGRect(x: 176, y: 46 + i * 96, width: 320, height: 14))
    }
    _ = stitcher.appendFrame(pCtx.makeImage()!)
    let tileCount = stitcher.previewTileCount(targetWidth: 600, tileHeightPx: 512)
    let allTiles = (0..<tileCount).compactMap { stitcher.makePreviewTile(tileIndex: $0, targetWidth: 600, tileHeightPx: 512) }
    scrollPanel.updateTiles(allTiles, width: 600, height: 1200, segments: 12, canUndo: true)

    panelHost.addSubview(scrollPanel)
    let panelImg = try renderOffscreenView(panelHost, size: panelHostSize)
    try savePNG(panelImg, name: "scroll-panel-dark")
    let panelAudit = scrollPanel.auditLayout()

    // 4. Real Production ToastHUD View
    let (toastView, toastSize) = ToastHUD.makeToastView(
        message: "已复制到剪贴板（1780 × 1409 px）",
        symbolName: "checkmark.circle.fill",
        accent: HUDStyle.mint,
        solidBackdrop: true
    )
    let toastHostSize = CGSize(width: toastSize.width + 64, height: toastSize.height + 64)
    let toastHost = NSView(frame: NSRect(origin: .zero, size: toastHostSize))
    toastHost.wantsLayer = true
    toastHost.layer?.backgroundColor = HUDStyle.srgb(0xF5F6F8).cgColor
    toastView.frame = NSRect(x: 32, y: 32, width: toastSize.width, height: toastSize.height)
    toastHost.addSubview(toastView)
    let toastImg = try renderOffscreenView(toastHost, size: toastHostSize)
    try savePNG(toastImg, name: "toast-hud")

    // Programmatic layout & contrast assertions
    for audit in [windowAudit!, regionAudit] {
        if audit.insetDelta > 1.0 {
            failures.append("[\(audit.mode)] Asymmetric horizontal insets: left=\(audit.leftInset) right=\(audit.rightInset) delta=\(audit.insetDelta)")
        }
        if audit.hasOverlap {
            failures.append("[\(audit.mode)] Overlapping toolbar controls detected")
        }
        if audit.hasClipping {
            failures.append("[\(audit.mode)] Clipped toolbar controls detected")
        }
        if audit.primaryCopyContrastRatio < 4.5 {
            failures.append("[\(audit.mode)] Primary copy contrast too low: \(audit.primaryCopyContrastRatio)")
        }
        if audit.secondaryLabelContrastRatio < 4.5 {
            failures.append("[\(audit.mode)] Secondary label contrast too low: \(audit.secondaryLabelContrastRatio)")
        }
        if audit.activeIconContrastRatio < 3.0 {
            failures.append("[\(audit.mode)] Active icon contrast too low: \(audit.activeIconContrastRatio)")
        }
    }
    if panelAudit.hasOverlap || panelAudit.hasClipping {
        failures.append("[scrollPanel] Overlap or clipping detected")
    }
    if panelAudit.primaryCopyWidth < 104 {
        failures.append("[scrollPanel] Primary copy button too narrow: \(panelAudit.primaryCopyWidth)")
    }
    if panelAudit.primaryCopyContrastRatio < 4.5 {
        failures.append("[scrollPanel] Primary copy contrast too low: \(panelAudit.primaryCopyContrastRatio)")
    }

    let report = SnapshotAuditReport(
        toolbarWindow: windowAudit,
        toolbarRegion: regionAudit,
        scrollPanel: panelAudit,
        assertionsPassed: failures.isEmpty,
        failures: failures
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let jsonData = try encoder.encode(report)
    try jsonData.write(to: outputDir.appendingPathComponent("layout-audit.json"))

    if let jsonStr = String(data: jsonData, encoding: .utf8) {
        print(jsonStr)
    }

    if !failures.isEmpty {
        fputs("VISUAL AUDIT FAILED:\n" + failures.joined(separator: "\n") + "\n", stderr)
        exit(1)
    }
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: VisualSnapshotRunner <output-directory>\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
do {
    try MainActor.assumeIsolated {
        try runVisualSnapshots(outputDir: outDir)
    }
} catch {
    fputs("VisualSnapshotRunner error: \(error)\n", stderr)
    exit(1)
}
