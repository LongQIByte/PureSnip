import AppKit
import Foundation
import PureSnipCore

/// Menu bar (`LSUIElement`) coordinator managing single-session lifecycle, system interrupt hooks,
/// global shortcuts, frozen multi-display selection, independent window capture, live scrolling, and preferences.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()

    private let hotKeyManager = HotKeyManager()
    private let selectionOverlayController = SelectionOverlayController()
    private lazy var scrollCaptureController = ScrollCaptureController(hotKeyManager: hotKeyManager)
    private var preferencesController: PreferencesWindowController?

    private var sessionCoordinator = CaptureSessionCoordinator()
    private var prepareTask: Task<Void, Never>?
    private var workspaceObservers: [Any] = []
    private var appObservers: [Any] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupStatusItem()
        setupCallbacks()
        installSystemInterruptObservers()
        registerHotKeys()
        rebuildMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelActiveSession(reason: .terminate)
        removeSystemInterruptObservers()
        hotKeyManager.unregisterAll()
    }

    // MARK: - Setup

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            if let sym = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "PureSnip")?
                .withSymbolConfiguration(cfg) {
                sym.isTemplate = true
                button.image = sym
            } else {
                button.title = "PS"
            }
            button.toolTip = "PureSnip — 轻量原生截图与滚动截长图"
        }
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    private func setupCallbacks() {
        hotKeyManager.onCaptureTriggered = { [weak self] in
            self?.handleCaptureHotKey(directScrollMode: false)
        }
        hotKeyManager.onScrollCaptureTriggered = { [weak self] in
            self?.handleCaptureHotKey(directScrollMode: true)
        }
        hotKeyManager.onStatusChanged = { [weak self] in
            self?.rebuildMenu()
            self?.preferencesController?.refreshState()
        }

        PreferencesStore.shared.onPreferencesChanged = { [weak self] in
            self?.rebuildMenu()
        }

        selectionOverlayController.onRequestScrollCapture = { [weak self] target in
            guard let self, self.sessionCoordinator.enterScrolling(sessionID: target.sessionID) != nil else {
                return
            }
            self.scrollCaptureController.start(target: target)
        }
        selectionOverlayController.onExportSucceeded = { [weak self] sid in
            guard let self, self.sessionCoordinator.isCurrent(sessionID: sid) else { return }
            _ = self.sessionCoordinator.cancel(reason: .userRequested)
        }
        selectionOverlayController.onSessionEnded = { [weak self] sid in
            guard let self, self.sessionCoordinator.isCurrent(sessionID: sid) else { return }
            _ = self.sessionCoordinator.cancel(reason: .userRequested)
        }

        scrollCaptureController.onExportSucceeded = { [weak self] sid in
            guard let self, self.sessionCoordinator.isCurrent(sessionID: sid) else { return }
            _ = self.sessionCoordinator.cancel(reason: .userRequested)
        }
        scrollCaptureController.onSessionEnded = { [weak self] sid in
            guard let self, self.sessionCoordinator.isCurrent(sessionID: sid) else { return }
            _ = self.sessionCoordinator.cancel(reason: .userRequested)
        }
    }

    private func installSystemInterruptObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let appCenter = NotificationCenter.default

        let observeWS: (Notification.Name, CaptureSessionCoordinator.CancelReason) -> Void = { [weak self] name, reason in
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] notif in
                let activatedPID = (notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                Task { @MainActor [weak self] in
                    self?.handleSystemNotification(reason: reason, activatedPID: activatedPID)
                }
            }
            self?.workspaceObservers.append(token)
        }

        observeWS(NSWorkspace.activeSpaceDidChangeNotification, .activeSpaceChanged)
        observeWS(NSWorkspace.didActivateApplicationNotification, .appDeactivated)
        observeWS(NSWorkspace.sessionDidResignActiveNotification, .sessionResignedActive)
        observeWS(NSWorkspace.screensDidSleepNotification, .screenSlept)
        observeWS(NSWorkspace.willSleepNotification, .screenSlept)

        let screenToken = appCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemNotification(reason: .displayParametersChanged, activatedPID: nil)
            }
        }
        appObservers.append(screenToken)

        let activeToken = appCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.preferencesController?.refreshState()
                self?.rebuildMenu()
            }
        }
        appObservers.append(activeToken)
    }

    private func removeSystemInterruptObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers { wsCenter.removeObserver(token) }
        workspaceObservers.removeAll()

        let appCenter = NotificationCenter.default
        for token in appObservers { appCenter.removeObserver(token) }
        appObservers.removeAll()
    }

    private func handleSystemNotification(
        reason: CaptureSessionCoordinator.CancelReason,
        activatedPID: pid_t?
    ) {
        let ownPID = ProcessInfo.processInfo.processIdentifier

        switch sessionCoordinator.phase {
        case .idle:
            return

        case .preparing:
            if reason == .appDeactivated && activatedPID == ownPID { return }
            cancelActiveSession(reason: reason)

        case .selecting:
            // During selection overlay, activating another app, changing Space, display change, sleep, or lock cancels cleanly!
            if reason == .appDeactivated && activatedPID == ownPID { return }
            cancelActiveSession(reason: reason)

        case .scrolling:
            // During scrolling capture, target app activation is expected (so user can scroll the target window!).
            // Display changes, Space changes, sleep, or fast-user-switch lock immediately stop capture & AutoScroll.
            if reason == .appDeactivated { return }
            scrollCaptureController.handleSystemInterrupt(reason: reason)
            if reason == .screenSlept || reason == .sessionResignedActive {
                _ = sessionCoordinator.cancel(reason: reason)
            }

        case .finalizing:
            return
        }
    }

    private func registerHotKeys() {
        let prefs = PreferencesStore.shared
        _ = hotKeyManager.registerConfiguredHotKeys(
            capture: prefs.captureHotKey,
            scrollCapture: prefs.scrollCaptureHotKey,
            rollbackOnFailure: false
        )
    }

    // MARK: - Menu Construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let prefs = PreferencesStore.shared

        let captureItem = NSMenuItem(
            title: "区域 / 窗口截图",
            action: #selector(menuActionCapture),
            keyEquivalent: ""
        )
        captureItem.target = self
        captureItem.image = NSImage(systemSymbolName: "viewfinder.rectangular", accessibilityDescription: nil)
        applyShortcutDisplay(prefs.captureHotKey, to: captureItem)
        menu.addItem(captureItem)

        let scrollItem = NSMenuItem(
            title: "滚动截长图",
            action: #selector(menuActionScrollCapture),
            keyEquivalent: ""
        )
        scrollItem.target = self
        scrollItem.image = NSImage(systemSymbolName: "arrow.down.to.line", accessibilityDescription: nil)
        applyShortcutDisplay(prefs.scrollCaptureHotKey, to: scrollItem)
        menu.addItem(scrollItem)

        if let conflictMsg = hotKeyManager.conflictDescription(
            captureConfig: prefs.captureHotKey,
            scrollConfig: prefs.scrollCaptureHotKey
        ) {
            menu.addItem(.separator())
            let warnItem = NSMenuItem(
                title: "快捷键被占用 — 点此重新注册",
                action: #selector(menuActionRetryHotKeys),
                keyEquivalent: ""
            )
            warnItem.target = self
            warnItem.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            warnItem.toolTip = conflictMsg
            menu.addItem(warnItem)
        }

        menu.addItem(.separator())

        let prefsItem = NSMenuItem(
            title: "快捷键与偏好设置...",
            action: #selector(menuActionPreferences),
            keyEquivalent: ","
        )
        prefsItem.target = self
        prefsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(prefsItem)

        let loginState = prefs.launchAtLoginState
        let launchItem = NSMenuItem(
            title: loginState.menuTitle,
            action: #selector(menuActionToggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchItem.target = self
        launchItem.state = (loginState == .enabled) ? .on : (loginState == .requiresApproval ? .mixed : .off)
        menu.addItem(launchItem)

        let hasScreenPerm = PermissionHelper.hasScreenRecordingPermission
        let permTitle = hasScreenPerm ? "屏幕录制权限：已授权" : "屏幕录制权限：未授权（点此开启）"
        let permItem = NSMenuItem(
            title: permTitle,
            action: #selector(menuActionCheckPermissions),
            keyEquivalent: ""
        )
        permItem.target = self
        permItem.image = NSImage(
            systemSymbolName: hasScreenPerm ? "checkmark.shield" : "exclamationmark.shield",
            accessibilityDescription: nil
        )
        menu.addItem(permItem)

        menu.addItem(.separator())

        let aboutItem = NSMenuItem(
            title: "关于 PureSnip",
            action: #selector(menuActionAbout),
            keyEquivalent: ""
        )
        aboutItem.target = self
        menu.addItem(aboutItem)

        let quitItem = NSMenuItem(
            title: "退出 PureSnip",
            action: #selector(menuActionQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func applyShortcutDisplay(_ config: HotKeyConfig, to item: NSMenuItem) {
        if let keyStr = HotKeyConfig.keyCodeToString(config.keyCode), keyStr.count == 1 {
            item.keyEquivalent = keyStr.lowercased()
            item.keyEquivalentModifierMask = config.cocoaModifiers
        } else {
            item.title = "\(item.title) (\(config.displayString))"
        }
    }

    // MARK: - Single-Session Capture Orchestration

    private func handleCaptureHotKey(directScrollMode: Bool) {
        // When scrolling capture is already active and user presses scroll hotkey:
        // pause auto-scroll and focus the completion panel instead of silently discarding stitched content!
        if directScrollMode && sessionCoordinator.isScrolling {
            scrollCaptureController.pauseAutoScrollAndFocusPanel()
            return
        }

        if !sessionCoordinator.isIdle {
            cancelActiveSession(reason: .hotkeyToggle)
            return
        }
        startCapture(directScrollMode: directScrollMode)
    }

    func startCapture(directScrollMode: Bool) {
        guard sessionCoordinator.isIdle else {
            cancelActiveSession(reason: .hotkeyToggle)
            return
        }

        guard PermissionHelper.ensureScreenRecordingPermission(onRetry: { [weak self] in
            self?.startCapture(directScrollMode: directScrollMode)
        }) else {
            return
        }

        // Capture prior frontmost PID BEFORE activating PureSnip!
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let priorTargetPID = (frontPID != ownPID) ? frontPID : nil

        guard let sessionID = sessionCoordinator.beginPreparing(directScrollMode: directScrollMode) else {
            return
        }

        prepareTask?.cancel()
        prepareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await ScreenCapturer.captureFrozenDesktop(priorFrontmostPID: priorTargetPID)
                guard !Task.isCancelled,
                      self.sessionCoordinator.enterSelecting(sessionID: sessionID) != nil else {
                    return
                }
                self.selectionOverlayController.present(
                    snapshot: snapshot,
                    sessionID: sessionID,
                    directScrollMode: directScrollMode
                )
            } catch is CancellationError {
                return
            } catch {
                guard self.sessionCoordinator.isCurrent(sessionID: sessionID) else { return }
                _ = self.sessionCoordinator.cancel(reason: .prepareFailed)
                if !PermissionHelper.hasScreenRecordingPermission {
                    PermissionHelper.ensureScreenRecordingPermission()
                } else {
                    ToastHUD.shared.show(
                        message: "截图启动失败：\(error.localizedDescription)",
                        symbolName: "exclamationmark.triangle.fill",
                        accent: HUDStyle.danger,
                        duration: 2.6,
                        isSuccess: false
                    )
                }
            }
        }
    }

    private func cancelActiveSession(reason: CaptureSessionCoordinator.CancelReason) {
        prepareTask?.cancel()
        prepareTask = nil
        _ = sessionCoordinator.cancel(reason: reason)
        selectionOverlayController.dismiss(notifyEnd: false)
        scrollCaptureController.stop(notifyEnd: false)
    }

    // MARK: - Menu Actions

    @objc private func menuActionCapture() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            self?.startCapture(directScrollMode: false)
        }
    }

    @objc private func menuActionScrollCapture() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            self?.startCapture(directScrollMode: true)
        }
    }

    @objc private func menuActionRetryHotKeys() {
        registerHotKeys()
        if hotKeyManager.hasAnyConflict {
            ToastHUD.shared.show(
                message: "快捷键仍被占用，请在偏好设置中修改或关闭占用应用",
                symbolName: "exclamationmark.triangle.fill",
                accent: HUDStyle.amber,
                duration: 2.4,
                isSuccess: false
            )
            menuActionPreferences()
        } else {
            ToastHUD.shared.show(message: "快捷键重新注册成功", isSuccess: true)
        }
    }

    @objc private func menuActionPreferences() {
        if preferencesController == nil {
            preferencesController = PreferencesWindowController(
                hotKeyManager: hotKeyManager,
                onHotKeysApplied: { [weak self] cap, scroll in
                    guard let self else {
                        return HotKeyApplyResult(captureStatus: .unregistered, scrollStatus: .unregistered, rolledBack: false)
                    }
                    return self.hotKeyManager.registerConfiguredHotKeys(
                        capture: cap,
                        scrollCapture: scroll,
                        rollbackOnFailure: true
                    )
                },
                onReregisterRequested: { [weak self] in
                    self?.registerHotKeys()
                }
            )
        }
        preferencesController?.showWindowAndRefresh()
    }

    @objc private func menuActionToggleLaunchAtLogin() {
        let state = PreferencesStore.shared.launchAtLoginState
        if state == .requiresApproval {
            _ = PermissionHelper.openLoginItemsSettings()
            ToastHUD.shared.show(
                message: "请在「系统设置 → 通用 → 登录项」中批准 PureSnip",
                symbolName: "gearshape",
                accent: HUDStyle.amber,
                duration: 2.5,
                isSuccess: false
            )
            return
        }

        let target = (state != .enabled)
        if let err = PreferencesStore.shared.setLaunchAtLogin(target) {
            ToastHUD.shared.show(
                message: "开机启动切换失败：\(err.localizedDescription)",
                symbolName: "exclamationmark.triangle.fill",
                accent: HUDStyle.amber,
                duration: 2.5,
                isSuccess: false
            )
        } else {
            let newState = PreferencesStore.shared.launchAtLoginState
            let msg: String
            switch newState {
            case .enabled: msg = "已开启开机自动启动"
            case .requiresApproval: msg = "已请求开机启动，请在系统登录项中批准"
            case .notRegistered, .notFound: msg = "已关闭开机自动启动"
            }
            ToastHUD.shared.show(message: msg, isSuccess: newState != .requiresApproval)
        }
        rebuildMenu()
    }

    @objc private func menuActionCheckPermissions() {
        if PermissionHelper.hasScreenRecordingPermission {
            ToastHUD.shared.show(message: "屏幕录制权限已就绪（本地运行）", isSuccess: true)
        } else {
            PermissionHelper.ensureScreenRecordingPermission()
        }
    }

    @objc private func menuActionAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let buildNum = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "PureSnip \(shortVer) (\(buildNum))"
        alert.informativeText = """
        轻量、零水印、纯本地运行的 macOS 原生截图与滚动截长图工具。

        • 区域 / 窗口截图：\(PreferencesStore.shared.captureHotKey.displayString)
        • 滚动截长图：\(PreferencesStore.shared.scrollCaptureHotKey.displayString)
        • 基于 Swift 6 + AppKit + ScreenCaptureKit 构建，无第三方依赖
        """
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @objc private func menuActionQuit() {
        NSApp.terminate(nil)
    }
}
