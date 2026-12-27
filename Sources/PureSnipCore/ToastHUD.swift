import AppKit
import Foundation

/// Subtle, non-blocking floating HUD toast anchored cleanly to a target display ID.
/// Reuses a single controlled panel, cancels prior timers/animations, respects Reduce Motion,
/// and stays silent by default (optional sound only when explicitly opted in).
@MainActor
public final class ToastHUD {
    public static let shared = ToastHUD()

    private var panel: NSPanel?
    private var glassView: HUDGlassContainerView?
    private var iconView = NSImageView()
    private var messageLabel = NSTextField(labelWithString: "")
    private var dismissWorkItem: DispatchWorkItem?
    private var generation: UInt64 = 0

    public var playCompletionSound: Bool = false

    private init() {}

    /// Builds a standalone toast view for offscreen visual snapshots or live panel hosting.
    public static func makeToastView(
        message: String,
        symbolName: String = "checkmark.circle.fill",
        accent: NSColor = HUDStyle.mint,
        solidBackdrop: Bool = false
    ) -> (view: HUDGlassContainerView, size: CGSize) {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let textWidth = (message as NSString).size(withAttributes: [.font: font]).width
        let width = min(460, max(168, ceil(textWidth) + 54))
        let height: CGFloat = 38

        let container = HUDGlassContainerView(cornerRadius: 12, blendingMode: .behindWindow)
        container.forceSolidSnapshotBackdrop = solidBackdrop
        container.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let icon = NSImageView()
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            icon.image = sym.withSymbolConfiguration(cfg)
            icon.contentTintColor = accent
        }

        let label = NSTextField(labelWithString: message)
        label.font = font
        label.textColor = HUDStyle.primaryForeground
        label.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.contentContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.contentContainer.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.contentContainer.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.contentContainer.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.contentContainer.trailingAnchor, constant: -14)
        ])
        container.layoutSubtreeIfNeeded()
        return (container, CGSize(width: width, height: height))
    }

    public func show(
        message: String,
        symbolName: String = "checkmark.circle.fill",
        accent: NSColor = HUDStyle.mint,
        duration: TimeInterval = 1.4,
        targetDisplayID: UInt32? = nil,
        isSuccess: Bool = true
    ) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        generation &+= 1
        let currentGen = generation

        let (toastView, size) = Self.makeToastView(message: message, symbolName: symbolName, accent: accent)
        let targetScreen = resolveScreen(displayID: targetDisplayID)
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = NSRect(
            x: visible.midX - size.width * 0.5,
            y: visible.maxY - size.height - 28,
            width: size.width,
            height: size.height
        ).integral

        let p: NSPanel
        if let existing = panel {
            p = existing
            p.setFrame(frame, display: true)
        } else {
            let created = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false // Shadow rendered by HUDGlassContainerView
            created.ignoresMouseEvents = true
            created.level = .statusBar
            created.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            created.isReleasedWhenClosed = false
            panel = created
            p = created
        }

        // Pad panel slightly so outer drop shadow isn't clipped by window frame
        let pad: CGFloat = 18
        let paddedFrame = frame.insetBy(dx: -pad, dy: -pad)
        p.setFrame(paddedFrame, display: false)

        let host = NSView(frame: NSRect(origin: .zero, size: paddedFrame.size))
        host.wantsLayer = true
        host.layer?.masksToBounds = false
        toastView.frame = NSRect(x: pad, y: pad, width: size.width, height: size.height)
        host.addSubview(toastView)
        p.contentView = host
        glassView = toastView

        p.orderFrontRegardless()
        if HUDStyle.reduceMotionEnabled {
            p.alphaValue = 1.0
        } else {
            p.alphaValue = 0.0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                p.animator().alphaValue = 1.0
            }
        }

        if isSuccess && playCompletionSound {
            NSSound(named: NSSound.Name("Pop"))?.play()
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == currentGen, let activePanel = self.panel else { return }
            if HUDStyle.reduceMotionEnabled {
                activePanel.orderOut(nil)
            } else {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.20
                    activePanel.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.generation == currentGen else { return }
                        self.panel?.orderOut(nil)
                    }
                })
            }
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    public func dismissImmediately() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        generation &+= 1
        panel?.orderOut(nil)
    }

    private func resolveScreen(displayID: UInt32?) -> NSScreen? {
        if let id = displayID, id != 0 {
            if let exact = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }) {
                return exact
            }
        }
        let mouseLoc = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }
}
