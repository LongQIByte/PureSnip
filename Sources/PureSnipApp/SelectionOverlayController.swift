import AppKit
import CoreGraphics
import Foundation
import PureSnipCore

/// Exact geometric and identity target passed when transitioning from selection into live scrolling capture.
struct ScrollCaptureTarget: Sendable {
    let sessionID: UInt64
    let display: DisplayDescriptor
    let layout: DisplayLayout
    let appKitGlobalRect: CGRect
    let sourceRect: CGRect
    let pixelSize: PixelSize
    let priorFrontmostPID: pid_t?
    let windowCandidate: WindowCandidate?
    let fallbackInitialImage: CGImage?
}

@MainActor
private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Manages one frozen fullscreen selection overlay per valid captured display,
/// handling independent single-window capture, shadow caching, zero-leak redaction rendering,
/// and off-MainActor export with session preservation on error.
@MainActor
final class SelectionOverlayController {
    private var windows: [OverlayWindow] = []
    private var views: [SelectionOverlayView] = []
    private var activeSessionID: UInt64 = 0
    private var isActive: Bool = false
    private var isExporting: Bool = false
    private var priorFrontmostPID: pid_t?

    // Monotonic revision + per-window shadow/no-shadow cache inside current session
    private var windowCaptureRevision: UInt64 = 0
    private var windowCaptureTask: Task<Void, Never>?
    private var cachedWindowSurfaces: [String: CaptureSurface] = [:]

    var onRequestScrollCapture: ((ScrollCaptureTarget) -> Void)?
    var onExportSucceeded: ((UInt64) -> Void)?
    var onSessionEnded: ((UInt64) -> Void)?

    var isPresenting: Bool { isActive }

    func present(snapshot: FrozenDesktopSnapshot, sessionID: UInt64, directScrollMode: Bool) {
        dismiss(notifyEnd: false)
        activeSessionID = sessionID
        isActive = true
        isExporting = false
        priorFrontmostPID = snapshot.priorFrontmostPID
        windowCaptureRevision = 0
        cachedWindowSurfaces.removeAll()

        let mouseLoc = NSEvent.mouseLocation
        var keyWindowCandidate: OverlayWindow?

        for display in snapshot.layout.displays {
            guard let image = snapshot.displayImages[display.displayID] else { continue }

            let win = OverlayWindow(
                contentRect: display.appKitFrame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.setFrame(display.appKitFrame, display: true)
            win.level = .screenSaver
            win.isOpaque = true
            win.hasShadow = false
            win.backgroundColor = .black
            // Scoped strictly to current active Space (never leaks frozen screenshot across Spaces!)
            win.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
            win.acceptsMouseMovedEvents = true
            win.isReleasedWhenClosed = false

            let candidates = snapshot.windowsByDisplay[display.displayID] ?? []
            let overlayView = SelectionOverlayView(
                frame: NSRect(origin: .zero, size: display.appKitFrame.size),
                display: display,
                layout: snapshot.layout,
                frozenImage: image,
                windows: candidates,
                directScrollMode: directScrollMode
            )

            overlayView.onSelectionBecameActive = { [weak self, weak overlayView] in
                guard let self, let active = overlayView else { return }
                self.windowCaptureTask?.cancel()
                for other in self.views where other !== active {
                    other.clearSelection()
                }
            }

            overlayView.onWindowClicked = { [weak self, weak overlayView] candidate, includeShadow in
                guard let self, let view = overlayView else { return }
                self.fetchIndependentWindow(candidate: candidate, includeShadow: includeShadow, in: view)
            }

            overlayView.onToggleWindowShadowRequested = { [weak self, weak overlayView] candidate, includeShadow in
                guard let self, let view = overlayView else { return }
                self.fetchIndependentWindow(candidate: candidate, includeShadow: includeShadow, in: view)
            }

            overlayView.onCopyRequested = { [weak self, weak overlayView] localRect, windowSurface, items in
                guard let self, let view = overlayView else { return }
                self.finishExport(from: view, localRect: localRect, windowSurface: windowSurface, annotations: items, saveToDisk: false)
            }

            overlayView.onSaveRequested = { [weak self, weak overlayView] localRect, windowSurface, items in
                guard let self, let view = overlayView else { return }
                self.finishExport(from: view, localRect: localRect, windowSurface: windowSurface, annotations: items, saveToDisk: true)
            }

            overlayView.onScrollCaptureRequested = { [weak self, weak overlayView] localRect, winCandidate, hasAnnotations in
                guard let self, let view = overlayView else { return }
                if hasAnnotations {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "切换为滚动截长图将清除当前标注"
                    alert.informativeText = "当前选区包含未导出的标注/打码。确定放弃这些标注并开始滚动截长图吗？"
                    alert.addButton(withTitle: "放弃标注并开始长图")
                    alert.addButton(withTitle: "取消")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                }
                self.handoffToScrollCapture(from: view, localRect: localRect, windowCandidate: winCandidate)
            }

            overlayView.onDirectScrollReady = { [weak self, weak overlayView] localRect, winCandidate in
                guard let self, let view = overlayView else { return }
                self.handoffToScrollCapture(from: view, localRect: localRect, windowCandidate: winCandidate)
            }

            overlayView.onCancelRequested = { [weak self] in
                self?.dismiss(notifyEnd: true)
            }

            win.contentView = overlayView
            windows.append(win)
            views.append(overlayView)

            if display.appKitFrame.contains(mouseLoc) {
                keyWindowCandidate = win
            }
        }

        guard !windows.isEmpty else {
            dismiss(notifyEnd: true)
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        for win in windows {
            win.orderFrontRegardless()
        }
        if let target = keyWindowCandidate ?? windows.first {
            target.makeKeyAndOrderFront(nil)
            if let contentView = target.contentView {
                target.makeFirstResponder(contentView)
            }
        }

        if !snapshot.failedDisplayIDs.isEmpty {
            ToastHUD.shared.show(
                message: "有 \(snapshot.failedDisplayIDs.count) 块显示器未能捕获，已在可用显示器启动",
                symbolName: "exclamationmark.triangle.fill",
                accent: HUDStyle.amber,
                duration: 2.2,
                isSuccess: false
            )
        }
    }

    func dismiss(notifyEnd: Bool = true) {
        let endedSession = activeSessionID
        windowCaptureTask?.cancel()
        windowCaptureTask = nil
        cachedWindowSurfaces.removeAll()

        guard isActive || !windows.isEmpty else { return }
        isActive = false
        isExporting = false
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()
        views.removeAll()
        NSCursor.arrow.set()
        if notifyEnd {
            onSessionEnded?(endedSession)
        }
    }

    // MARK: - Independent Single-Window Capture

    private func fetchIndependentWindow(
        candidate: WindowCandidate,
        includeShadow: Bool,
        in view: SelectionOverlayView
    ) {
        let cacheKey = "\(candidate.windowID)-\(candidate.processID)-\(includeShadow)"
        if let cached = cachedWindowSurfaces[cacheKey] {
            view.applyIndependentWindowSurface(cached, for: candidate)
            return
        }

        windowCaptureTask?.cancel()
        windowCaptureRevision &+= 1
        let expectedSession = activeSessionID
        let expectedRevision = windowCaptureRevision

        windowCaptureTask = Task { [weak self, weak view] in
            do {
                let surface = try await ScreenCapturer.captureIndependentWindow(
                    candidate: candidate,
                    includeShadow: includeShadow,
                    revision: expectedRevision
                )
                await MainActor.run {
                    guard let self, let view,
                          self.isActive,
                          self.activeSessionID == expectedSession,
                          self.windowCaptureRevision == expectedRevision else {
                        return
                    }
                    self.cachedWindowSurfaces[cacheKey] = surface
                    view.applyIndependentWindowSurface(surface, for: candidate)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard let self, let view,
                          self.isActive,
                          self.activeSessionID == expectedSession,
                          self.windowCaptureRevision == expectedRevision else {
                        return
                    }
                    view.handleIndependentWindowCaptureFailed(
                        message: "独立窗口获取失败，已切换为冻结区域：\(error.localizedDescription)",
                        for: candidate
                    )
                }
            }
        }
    }

    // MARK: - Zero-Leak Rendering & Off-MainActor Export

    private func buildSurfaceForExport(
        from view: SelectionOverlayView,
        localRect: CGRect,
        windowSurface: CaptureSurface?
    ) -> CaptureSurface? {
        if let winSurface = windowSurface {
            return winSurface
        }
        let sourceRect = view.layout.displayLocalSourceRect(fromLocalAppKitRect: localRect, on: view.display)
        let cropRect = view.layout.pixelCropRect(
            forSourceRect: sourceRect,
            on: view.display,
            imagePixelWidth: view.frozenImage.width,
            imagePixelHeight: view.frozenImage.height
        )
        guard !cropRect.isEmpty, let cropped = view.frozenImage.cropping(to: cropRect) else {
            return nil
        }
        return CaptureSurface(
            image: cropped,
            contentRectPx: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height),
            logicalContentSize: localRect.size,
            backingScaleFactor: view.display.backingScaleFactor,
            kind: .region,
            revision: 1
        )
    }

    private func finishExport(
        from view: SelectionOverlayView,
        localRect: CGRect,
        windowSurface: CaptureSurface?,
        annotations: [AnnotationItem],
        saveToDisk: Bool
    ) {
        guard isActive, !isExporting else { return }
        guard let surface = buildSurfaceForExport(from: view, localRect: localRect, windowSurface: windowSurface) else {
            ToastHUD.shared.show(
                message: "选区裁剪无效，请重新调整选区",
                symbolName: "exclamationmark.triangle.fill",
                accent: HUDStyle.danger,
                duration: 2.2,
                targetDisplayID: view.display.displayID,
                isSuccess: false
            )
            return
        }

        isExporting = true
        let expectedSession = activeSessionID
        let targetDisplayID = view.display.displayID
        let scale = surface.backingScaleFactor
        let prefs = PreferencesStore.shared
        let dirStatus = prefs.resolveSaveDirectory()
        let format = prefs.exportFormat
        let preserveDPI = prefs.preserveRetinaDPI

        // Perform annotation rendering & PNG/JPEG encoding completely off the MainActor!
        Task.detached(priority: .userInitiated) {
            do {
                // STRICT ZERO-LEAK: throws if ANY redaction or rendering step fails (NEVER falls back to unredacted baseImage!)
                let rendered = try AnnotationRenderer.render(
                    surface: surface,
                    items: annotations,
                    backingScale: scale
                )

                if saveToDisk {
                    let savedURL = try ImageExporter.save(
                        image: rendered,
                        toDirectory: dirStatus.url,
                        isLongScreenshot: false,
                        format: format,
                        backingScaleFactor: scale,
                        preserveRetinaDPI: preserveDPI,
                        createDirectoryIfMissing: dirStatus.isDefaultDesktop
                    )
                    await MainActor.run { [weak self] in
                        guard let self, self.activeSessionID == expectedSession else { return }
                        self.isExporting = false
                        self.dismiss(notifyEnd: false)
                        self.onExportSucceeded?(expectedSession)
                        ToastHUD.shared.show(
                            message: "已保存：\(savedURL.lastPathComponent)",
                            targetDisplayID: targetDisplayID,
                            isSuccess: true
                        )
                    }
                } else {
                    let payload = try ImageExporter.preparePasteboardPayload(
                        image: rendered,
                        backingScaleFactor: scale,
                        preserveRetinaDPI: preserveDPI
                    )
                    await MainActor.run { [weak self] in
                        guard let self, self.activeSessionID == expectedSession else { return }
                        let ok = ImageExporter.writeToPasteboard(payload)
                        self.isExporting = false
                        if ok {
                            self.dismiss(notifyEnd: false)
                            self.onExportSucceeded?(expectedSession)
                            ToastHUD.shared.show(
                                message: "已复制到剪贴板（\(payload.pixelWidth) × \(payload.pixelHeight) px）",
                                targetDisplayID: targetDisplayID,
                                isSuccess: true
                            )
                        } else {
                            // Preserve session so user can retry without losing annotations!
                            ToastHUD.shared.show(
                                message: "写入剪贴板失败，选区已保留，请重试或改为保存",
                                symbolName: "exclamationmark.triangle.fill",
                                accent: HUDStyle.danger,
                                duration: 2.6,
                                targetDisplayID: targetDisplayID,
                                isSuccess: false
                            )
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.activeSessionID == expectedSession else { return }
                    self.isExporting = false
                    // Preserve active overlay & annotations so user can fix directory or retry!
                    ToastHUD.shared.show(
                        message: "导出失败：\(error.localizedDescription)",
                        symbolName: "exclamationmark.triangle.fill",
                        accent: HUDStyle.danger,
                        duration: 3.0,
                        targetDisplayID: targetDisplayID,
                        isSuccess: false
                    )
                }
            }
        }
    }

    private func handoffToScrollCapture(
        from view: SelectionOverlayView,
        localRect: CGRect,
        windowCandidate: WindowCandidate?
    ) {
        let alignedLocal = view.layout.alignLocalRectToBackingGrid(localRect, on: view.display)
        let appKitGlobal = CGRect(
            x: view.display.appKitFrame.minX + alignedLocal.minX,
            y: view.display.appKitFrame.minY + alignedLocal.minY,
            width: alignedLocal.width,
            height: alignedLocal.height
        )
        let sourceRect = view.layout.displayLocalSourceRect(fromAppKitRect: appKitGlobal, on: view.display)
        guard let pixelSize = view.layout.nativePixelSize(forSourceRect: sourceRect, on: view.display),
              pixelSize.width >= 32, pixelSize.height >= 32 else {
            ToastHUD.shared.show(
                message: "选区尺寸过小，无法启动滚动截长图",
                symbolName: "exclamationmark.triangle.fill",
                accent: HUDStyle.amber,
                duration: 2.0,
                targetDisplayID: view.display.displayID,
                isSuccess: false
            )
            return
        }

        let cropRect = view.layout.pixelCropRect(
            forSourceRect: sourceRect,
            on: view.display,
            imagePixelWidth: view.frozenImage.width,
            imagePixelHeight: view.frozenImage.height
        )
        let fallbackCrop = cropRect.isEmpty ? nil : view.frozenImage.cropping(to: cropRect)

        let target = ScrollCaptureTarget(
            sessionID: activeSessionID,
            display: view.display,
            layout: view.layout,
            appKitGlobalRect: appKitGlobal,
            sourceRect: sourceRect,
            pixelSize: pixelSize,
            priorFrontmostPID: priorFrontmostPID,
            windowCandidate: windowCandidate,
            fallbackInitialImage: fallbackCrop
        )

        dismiss(notifyEnd: false)
        onRequestScrollCapture?(target)
    }
}
