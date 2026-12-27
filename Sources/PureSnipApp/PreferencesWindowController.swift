import AppKit
import Foundation
import PureSnipCore

/// Exclusive macOS shortcut recorder button that cleanly suspends global shortcuts during capture,
/// cancels automatically on focus loss / Esc / outside clicks / sibling activation, and validates via `HotKeyConfig`.
@MainActor
private final class HotKeyRecorderButton: NSButton {
    var hotKey: HotKeyConfig {
        didSet { updateLabel() }
    }
    var onWillBeginRecording: (@MainActor (HotKeyRecorderButton) -> Void)?
    var onDidEndRecording: (@MainActor (HotKeyRecorderButton) -> Void)?
    var onHotKeyRecorded: (@MainActor (HotKeyConfig) -> Void)?

    private(set) var isRecording: Bool = false {
        didSet { updateLabel() }
    }
    private var keyMonitor: Any?
    private var clickMonitor: Any?

    init(hotKey: HotKeyConfig) {
        self.hotKey = hotKey
        super.init(frame: NSRect(x: 0, y: 0, width: 136, height: 28))
        bezelStyle = .rounded
        wantsLayer = true
        target = self
        action = #selector(toggleRecording)
        updateLabel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func cancelRecording() {
        guard isRecording else { return }
        isRecording = false
        if let km = keyMonitor {
            NSEvent.removeMonitor(km)
            keyMonitor = nil
        }
        if let cm = clickMonitor {
            NSEvent.removeMonitor(cm)
            clickMonitor = nil
        }
        onDidEndRecording?(self)
    }

    @objc private func toggleRecording() {
        if isRecording {
            cancelRecording()
            return
        }
        onWillBeginRecording?(self)
        isRecording = true

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isRecording, self.window?.isKeyWindow == true else { return event }
            if event.isARepeat { return nil }
            if event.keyCode == 53 { // Escape cancels cleanly
                self.cancelRecording()
                return nil
            }
            let carbonMods = HotKeyConfig.carbonModifiers(from: event.modifierFlags)
            let candidate = HotKeyConfig(keyCode: UInt32(event.keyCode), carbonModifiers: carbonMods)
            guard candidate.isValid else {
                NSSound.beep()
                return nil
            }
            self.cancelRecording()
            self.onHotKeyRecorded?(candidate)
            return nil
        }

        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isRecording else { return event }
            let ptInSelf = self.convert(event.locationInWindow, from: nil)
            if event.window !== self.window || !self.bounds.contains(ptInSelf) {
                self.cancelRecording()
            }
            return event
        }
    }

    private func updateLabel() {
        if isRecording {
            title = "按下快捷键..."
            contentTintColor = HUDStyle.mint
        } else {
            title = hotKey.displayString
            contentTintColor = nil
        }
    }
}

/// Adaptive native AppKit Preferences window:
/// - Dynamic height calculated from `fittingSize` capped at 85% of `visibleFrame` with `NSScrollView` fallback
/// - Mutually exclusive hotkey recording with atomic register + rollback before persisting
/// - Honest `SMAppService` status (`requiresApproval` handled separately from `enabled`)
/// - Bookmark-backed save directory validation without silently recreating unmounted volumes
@MainActor
final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    private let hotKeyManager: HotKeyManager
    private let onHotKeysApplied: (HotKeyConfig, HotKeyConfig) -> HotKeyApplyResult
    private let onReregisterRequested: () -> Void

    private lazy var captureRecorder = HotKeyRecorderButton(hotKey: PreferencesStore.shared.captureHotKey)
    private lazy var scrollRecorder = HotKeyRecorderButton(hotKey: PreferencesStore.shared.scrollCaptureHotKey)
    private let captureStatusLabel = NSTextField(labelWithString: "")
    private let scrollStatusLabel = NSTextField(labelWithString: "")
    private let conflictBanner = NSView()
    private let conflictMessageLabel = NSTextField(wrappingLabelWithString: "")

    private let savePathLabel = NSTextField(labelWithString: "")
    private let savePathWarningLabel = NSTextField(labelWithString: "")
    private let formatControl = NSSegmentedControl(labels: ["PNG 无损（推荐）", "JPEG 高清 (92% · 白底)"], trackingMode: .selectOne, target: nil, action: nil)
    private let retinaCheckbox = NSButton(checkboxWithTitle: "写入 2× 逻辑尺寸 DPI 元数据（支持该元数据的应用按 1:1 尺寸显示）", target: nil, action: nil)
    private let windowShadowCheckbox = NSButton(checkboxWithTitle: "独立窗口截图默认包含原生阴影（⌥ 单击可单次切换）", target: nil, action: nil)
    private let soundCheckbox = NSButton(checkboxWithTitle: "导出成功后播放轻提示音（默认静音）", target: nil, action: nil)

    private let launchAtLoginCheckbox = NSButton(checkboxWithTitle: "开机自动启动 PureSnip", target: nil, action: nil)
    private let loginItemsButton = NSButton(title: "前往登录项批准", target: nil, action: nil)

    private let screenPermBadge = NSTextField(labelWithString: "")
    private let autoScrollPermBadge = NSTextField(labelWithString: "")

    private let scrollContainer = NSScrollView()
    private let rootStack = NSStackView()
    private var isSuspendingHotKeys = false

    init(
        hotKeyManager: HotKeyManager,
        onHotKeysApplied: @escaping (HotKeyConfig, HotKeyConfig) -> HotKeyApplyResult,
        onReregisterRequested: @escaping () -> Void
    ) {
        self.hotKeyManager = hotKeyManager
        self.onHotKeysApplied = onHotKeysApplied
        self.onReregisterRequested = onReregisterRequested

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 540),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "PureSnip 快捷键与偏好设置"
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self

        buildContentView()
        refreshState()
        resizeWindowToFitContent(centerWindow: true)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppResignedActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleAppResignedActive() {
        cancelAllRecording()
    }

    func showWindowAndRefresh() {
        refreshState()
        resizeWindowToFitContent(centerWindow: false)
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        cancelAllRecording()
    }

    func windowDidResignKey(_ notification: Notification) {
        cancelAllRecording()
    }

    private func cancelAllRecording() {
        captureRecorder.cancelRecording()
        scrollRecorder.cancelRecording()
        if isSuspendingHotKeys {
            isSuspendingHotKeys = false
            hotKeyManager.resumeAfterRecording()
        }
    }

    func refreshState() {
        let prefs = PreferencesStore.shared
        captureRecorder.hotKey = prefs.captureHotKey
        scrollRecorder.hotKey = prefs.scrollCaptureHotKey

        applyHotKeyStatus(hotKeyManager.statuses[.capture] ?? .unregistered, to: captureStatusLabel)
        applyHotKeyStatus(hotKeyManager.statuses[.scrollCapture] ?? .unregistered, to: scrollStatusLabel)

        if let conflict = hotKeyManager.conflictDescription(
            captureConfig: prefs.captureHotKey,
            scrollConfig: prefs.scrollCaptureHotKey
        ) {
            conflictBanner.isHidden = false
            conflictMessageLabel.stringValue = conflict
        } else {
            conflictBanner.isHidden = true
        }

        let dirInfo = prefs.resolveSaveDirectory()
        let path = dirInfo.url.path
        let home = NSHomeDirectory()
        savePathLabel.stringValue = path.hasPrefix(home) ? ("~" + path.dropFirst(home.count)) : path
        savePathLabel.toolTip = path
        if dirInfo.isAvailable {
            savePathWarningLabel.isHidden = true
        } else {
            savePathWarningLabel.isHidden = false
            savePathWarningLabel.stringValue = "目录不可用或所在卷未挂载，请重新选择或恢复桌面"
        }

        formatControl.selectedSegment = (prefs.exportFormat == .png) ? 0 : 1
        retinaCheckbox.state = prefs.preserveRetinaDPI ? .on : .off
        windowShadowCheckbox.state = prefs.includeWindowShadow ? .on : .off
        soundCheckbox.state = prefs.playCompletionSound ? .on : .off

        let loginState = prefs.launchAtLoginState
        launchAtLoginCheckbox.title = loginState.checkboxTitle
        switch loginState {
        case .enabled:
            launchAtLoginCheckbox.state = .on
            loginItemsButton.isHidden = true
        case .requiresApproval:
            launchAtLoginCheckbox.state = .mixed
            loginItemsButton.isHidden = false
        case .notRegistered, .notFound:
            launchAtLoginCheckbox.state = .off
            loginItemsButton.isHidden = true
        }

        let hasScreen = PermissionHelper.hasScreenRecordingPermission
        screenPermBadge.stringValue = hasScreen ? "✓ 已授权" : "▲ 未授权"
        screenPermBadge.textColor = hasScreen ? .labelColor : HUDStyle.amber

        let autoPerms = PermissionHelper.autoScrollPermissions
        if autoPerms.allGrantedForAutoScroll {
            autoScrollPermBadge.stringValue = "✓ 辅助功能与投递已就绪"
            autoScrollPermBadge.textColor = .labelColor
        } else {
            autoScrollPermBadge.stringValue = "○ 未开启（仅自动滚动需要，手动无需授权）"
            autoScrollPermBadge.textColor = .secondaryLabelColor
        }

        resizeWindowToFitContent(centerWindow: false)
    }

    // MARK: - UI Construction

    private func buildContentView() {
        guard let contentView = window?.contentView else { return }

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 12
        rootStack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        // Section 1: Global Hotkeys
        rootStack.addArrangedSubview(makeSectionHeader("全局快捷键（无需辅助功能权限）"))

        func wireRecorder(_ btn: HotKeyRecorderButton, commit: @escaping @MainActor (HotKeyConfig) -> Void) {
            btn.onWillBeginRecording = { [weak self] active in
                guard let self else { return }
                if active === self.captureRecorder {
                    self.scrollRecorder.cancelRecording()
                } else {
                    self.captureRecorder.cancelRecording()
                }
                if !self.isSuspendingHotKeys {
                    self.isSuspendingHotKeys = true
                    self.hotKeyManager.suspendForRecording()
                }
            }
            btn.onDidEndRecording = { [weak self] _ in
                guard let self else { return }
                if !self.captureRecorder.isRecording && !self.scrollRecorder.isRecording && self.isSuspendingHotKeys {
                    self.isSuspendingHotKeys = false
                    self.hotKeyManager.resumeAfterRecording()
                }
            }
            btn.onHotKeyRecorded = { [weak self] candidate in
                guard let self else { return }
                self.isSuspendingHotKeys = false
                commit(candidate)
            }
        }

        wireRecorder(captureRecorder) { [weak self] newCap in
            self?.applyNewHotKeys(capture: newCap, scroll: PreferencesStore.shared.scrollCaptureHotKey)
        }
        wireRecorder(scrollRecorder) { [weak self] newScroll in
            self?.applyNewHotKeys(capture: PreferencesStore.shared.captureHotKey, scroll: newScroll)
        }

        let resetCaptureBtn = makeSmallButton("默认 ⌘⇧X", action: #selector(resetCaptureHotKey))
        let resetScrollBtn = makeSmallButton("默认 ⌘⇧L", action: #selector(resetScrollHotKey))

        rootStack.addArrangedSubview(makeRow(
            label: "区域 / 窗口截图：",
            views: [captureRecorder, resetCaptureBtn, captureStatusLabel]
        ))
        rootStack.addArrangedSubview(makeRow(
            label: "直接滚动截长图：",
            views: [scrollRecorder, resetScrollBtn, scrollStatusLabel]
        ))

        // Conflict banner
        conflictBanner.wantsLayer = true
        conflictBanner.layer?.cornerRadius = 8
        conflictBanner.layer?.backgroundColor = HUDStyle.amber.withAlphaComponent(0.14).cgColor
        conflictBanner.layer?.borderWidth = 1.0
        conflictBanner.layer?.borderColor = HUDStyle.amber.withAlphaComponent(0.45).cgColor
        conflictBanner.translatesAutoresizingMaskIntoConstraints = false

        conflictMessageLabel.font = NSFont.systemFont(ofSize: 12)
        conflictMessageLabel.textColor = .labelColor
        conflictMessageLabel.translatesAutoresizingMaskIntoConstraints = false

        let retryBtn = makeSmallButton("重新注册", action: #selector(tapRetryRegistration))
        retryBtn.translatesAutoresizingMaskIntoConstraints = false

        conflictBanner.addSubview(conflictMessageLabel)
        conflictBanner.addSubview(retryBtn)
        NSLayoutConstraint.activate([
            conflictMessageLabel.leadingAnchor.constraint(equalTo: conflictBanner.leadingAnchor, constant: 10),
            conflictMessageLabel.topAnchor.constraint(equalTo: conflictBanner.topAnchor, constant: 8),
            conflictMessageLabel.bottomAnchor.constraint(equalTo: conflictBanner.bottomAnchor, constant: -8),
            conflictMessageLabel.trailingAnchor.constraint(equalTo: retryBtn.leadingAnchor, constant: -10),
            retryBtn.trailingAnchor.constraint(equalTo: conflictBanner.trailingAnchor, constant: -10),
            retryBtn.centerYAnchor.constraint(equalTo: conflictBanner.centerYAnchor),
            retryBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
            conflictBanner.widthAnchor.constraint(equalToConstant: 500)
        ])
        rootStack.addArrangedSubview(conflictBanner)

        rootStack.addArrangedSubview(makeSeparator())

        // Section 2: Capture & Export
        rootStack.addArrangedSubview(makeSectionHeader("截图与导出设置"))

        savePathLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        savePathLabel.textColor = .secondaryLabelColor
        savePathLabel.lineBreakMode = .byTruncatingMiddle
        savePathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let chooseFolderBtn = makeSmallButton("更改目录...", action: #selector(chooseSaveDirectory))
        let resetDesktopBtn = makeSmallButton("恢复桌面", action: #selector(resetSaveDirectory))

        rootStack.addArrangedSubview(makeRow(
            label: "默认保存位置：",
            views: [savePathLabel, chooseFolderBtn, resetDesktopBtn]
        ))

        savePathWarningLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        savePathWarningLabel.textColor = HUDStyle.amber
        savePathWarningLabel.isHidden = true
        rootStack.addArrangedSubview(savePathWarningLabel)

        formatControl.target = self
        formatControl.action = #selector(formatChanged)
        rootStack.addArrangedSubview(makeRow(label: "导出图像格式：", views: [formatControl]))

        windowShadowCheckbox.target = self
        windowShadowCheckbox.action = #selector(windowShadowChanged)
        rootStack.addArrangedSubview(windowShadowCheckbox)

        retinaCheckbox.target = self
        retinaCheckbox.action = #selector(retinaDPIChanged)
        rootStack.addArrangedSubview(retinaCheckbox)

        soundCheckbox.target = self
        soundCheckbox.action = #selector(soundChanged)
        rootStack.addArrangedSubview(soundCheckbox)

        rootStack.addArrangedSubview(makeSeparator())

        // Section 3: System & Permissions
        rootStack.addArrangedSubview(makeSectionHeader("系统集成与权限"))

        launchAtLoginCheckbox.target = self
        launchAtLoginCheckbox.action = #selector(launchAtLoginChanged)
        loginItemsButton.bezelStyle = .rounded
        loginItemsButton.controlSize = .small
        loginItemsButton.target = self
        loginItemsButton.action = #selector(openLoginItems)
        loginItemsButton.isHidden = true

        let loginRow = NSStackView(views: [launchAtLoginCheckbox, loginItemsButton])
        loginRow.orientation = .horizontal
        loginRow.alignment = .centerY
        loginRow.spacing = 8
        rootStack.addArrangedSubview(loginRow)

        screenPermBadge.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let openScreenBtn = makeSmallButton("前往设置", action: #selector(openScreenSettings))
        let refreshPermBtn = makeSmallButton("刷新状态", action: #selector(tapRefreshPermissions))
        rootStack.addArrangedSubview(makeRow(
            label: "屏幕录制权限：",
            views: [screenPermBadge, openScreenBtn, refreshPermBtn]
        ))

        autoScrollPermBadge.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let openAXBtn = makeSmallButton("前往设置", action: #selector(openAXSettings))
        rootStack.addArrangedSubview(makeRow(
            label: "自动滚动权限：",
            views: [autoScrollPermBadge, openAXBtn]
        ))

        // Wrap rootStack inside an adaptive NSScrollView so content never clips on small screens or large text
        let clipDoc = FlippedContainerView()
        clipDoc.translatesAutoresizingMaskIntoConstraints = false
        clipDoc.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: clipDoc.topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor)
        ])

        scrollContainer.hasVerticalScroller = true
        scrollContainer.hasHorizontalScroller = false
        scrollContainer.autohidesScrollers = true
        scrollContainer.drawsBackground = false
        scrollContainer.documentView = clipDoc
        scrollContainer.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(scrollContainer)
        NSLayoutConstraint.activate([
            scrollContainer.topAnchor.constraint(equalTo: contentView.topAnchor),
            scrollContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scrollContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scrollContainer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            clipDoc.widthAnchor.constraint(equalTo: scrollContainer.contentView.widthAnchor)
        ])
    }

    private func resizeWindowToFitContent(centerWindow: Bool) {
        guard let win = window else { return }
        rootStack.layoutSubtreeIfNeeded()
        let contentH = ceil(rootStack.fittingSize.height)
        let visibleH = (win.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let maxAllowedH = floor(visibleH * 0.85)
        let desiredH = max(360, min(maxAllowedH, contentH))
        let desiredSize = NSSize(width: 540, height: desiredH)

        var frame = win.frameRect(forContentRect: NSRect(origin: .zero, size: desiredSize))
        frame.origin = CGPoint(x: win.frame.minX, y: win.frame.maxY - frame.height)
        win.setFrame(frame, display: true, animate: false)
        if centerWindow {
            win.center()
        }
    }

    private func applyNewHotKeys(capture: HotKeyConfig, scroll: HotKeyConfig) {
        let result = onHotKeysApplied(capture, scroll)
        if result.allSucceeded {
            PreferencesStore.shared.captureHotKey = capture
            PreferencesStore.shared.scrollCaptureHotKey = scroll
        } else {
            let msg = result.rolledBack
                ? "新快捷键不可用或已被占用，已自动回滚到先前设置"
                : "快捷键注册失败或与现有快捷键冲突，请尝试其他组合"
            ToastHUD.shared.show(
                message: msg,
                symbolName: "exclamationmark.triangle.fill",
                accent: HUDStyle.amber,
                duration: 2.5,
                isSuccess: false
            )
        }
        refreshState()
    }

    private func makeSectionHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    private func makeSmallButton(_ title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        return btn
    }

    private func makeRow(label: String, views: [NSView]) -> NSStackView {
        let title = NSTextField(labelWithString: label)
        title.font = NSFont.systemFont(ofSize: 12.5)
        title.alignment = .right
        title.translatesAutoresizingMaskIntoConstraints = false
        title.widthAnchor.constraint(equalToConstant: 112).isActive = true

        let stack = NSStackView(views: [title] + views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        return stack
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: 500).isActive = true
        return box
    }

    private func applyHotKeyStatus(_ status: HotKeyRegistrationStatus, to label: NSTextField) {
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        switch status {
        case .registered:
            label.stringValue = "✓ 已生效"
            label.textColor = .labelColor
        case .conflict:
            label.stringValue = "▲ 被占用"
            label.textColor = HUDStyle.amber
        case .handlerFailed, .invalid:
            label.stringValue = "✕ 无效"
            label.textColor = HUDStyle.danger
        case .unregistered:
            label.stringValue = "○ 未注册"
            label.textColor = .secondaryLabelColor
        }
    }

    // MARK: - Actions

    @objc private func resetCaptureHotKey() {
        applyNewHotKeys(capture: .defaultCapture, scroll: PreferencesStore.shared.scrollCaptureHotKey)
    }

    @objc private func resetScrollHotKey() {
        applyNewHotKeys(capture: PreferencesStore.shared.captureHotKey, scroll: .defaultScrollCapture)
    }

    @objc private func tapRetryRegistration() {
        onReregisterRequested()
        refreshState()
    }

    @objc private func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        let resolved = PreferencesStore.shared.resolveSaveDirectory()
        panel.directoryURL = resolved.isAvailable ? resolved.url : PreferencesStore.shared.defaultDesktopURL
        panel.prompt = "选择保存目录"
        if panel.runModal() == .OK, let url = panel.url {
            PreferencesStore.shared.saveDirectoryURL = url
            refreshState()
        }
    }

    @objc private func resetSaveDirectory() {
        PreferencesStore.shared.resetSaveDirectoryToDesktop()
        refreshState()
    }

    @objc private func formatChanged() {
        PreferencesStore.shared.exportFormat = (formatControl.selectedSegment == 0) ? .png : .jpeg
    }

    @objc private func retinaDPIChanged() {
        PreferencesStore.shared.preserveRetinaDPI = (retinaCheckbox.state == .on)
    }

    @objc private func windowShadowChanged() {
        PreferencesStore.shared.includeWindowShadow = (windowShadowCheckbox.state == .on)
    }

    @objc private func soundChanged() {
        PreferencesStore.shared.playCompletionSound = (soundCheckbox.state == .on)
    }

    @objc private func launchAtLoginChanged() {
        let desired = (launchAtLoginCheckbox.state == .on)
        if let err = PreferencesStore.shared.setLaunchAtLogin(desired) {
            ToastHUD.shared.show(
                message: "开机启动设置失败：\(err.localizedDescription)",
                symbolName: "exclamationmark.triangle.fill",
                accent: HUDStyle.amber,
                duration: 2.5,
                isSuccess: false
            )
        }
        refreshState()
    }

    @objc private func openLoginItems() {
        _ = PermissionHelper.openLoginItemsSettings()
    }

    @objc private func openScreenSettings() {
        _ = PermissionHelper.openScreenRecordingSettings()
    }

    @objc private func openAXSettings() {
        _ = PermissionHelper.openAccessibilitySettings()
    }

    @objc private func tapRefreshPermissions() {
        refreshState()
    }
}

@MainActor
private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}
