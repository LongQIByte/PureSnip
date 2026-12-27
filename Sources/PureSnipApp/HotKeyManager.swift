import Carbon.HIToolbox
import Foundation
import PureSnipCore

enum HotKeyAction: UInt32, CaseIterable, Sendable {
    case capture = 1
    case scrollCapture = 2
    case temporaryEscape = 99
}

enum HotKeyRegistrationStatus: Equatable, Sendable {
    case registered
    case conflict(OSStatus)
    case handlerFailed(OSStatus)
    case invalid
    case unregistered

    var isConflict: Bool {
        if case .conflict = self { return true }
        return false
    }

    var isRegistered: Bool {
        if case .registered = self { return true }
        return false
    }
}

struct HotKeyApplyResult: Equatable, Sendable {
    let captureStatus: HotKeyRegistrationStatus
    let scrollStatus: HotKeyRegistrationStatus
    let rolledBack: Bool

    var allSucceeded: Bool {
        captureStatus.isRegistered && scrollStatus.isRegistered
    }
}

/// Zero-Accessibility global hotkey manager backed by `Carbon.HIToolbox.RegisterEventHotKey`.
///
/// Key guarantees:
/// - Instance-scoped Carbon callback context (no global mutable weak slot)
/// - Checks `InstallEventHandler` return `OSStatus` and returns `eventNotHandledErr` for foreign signatures
/// - Atomic unregister-both / register-both / rollback on swap or failure
/// - Explicit `OSStatus` return on temporary Escape registration so AutoScroll never runs without emergency stop
@MainActor
final class HotKeyManager {
    private static let signature: OSType = 0x5053_4E50 // 'PSNP'

    private var eventHandlerRef: EventHandlerRef?
    private var handlerInstallStatus: OSStatus = noErr
    private var hotKeyRefs: [HotKeyAction: EventHotKeyRef] = [:]
    private var activeConfigs: [HotKeyAction: HotKeyConfig] = [:]
    private var suspendedConfigs: (capture: HotKeyConfig, scroll: HotKeyConfig)?
    private var temporaryEscapeGeneration: UInt64 = 0

    private(set) var statuses: [HotKeyAction: HotKeyRegistrationStatus] = [
        .capture: .unregistered,
        .scrollCapture: .unregistered
    ]

    var onCaptureTriggered: (() -> Void)?
    var onScrollCaptureTriggered: (() -> Void)?
    var onTemporaryEscapeTriggered: (() -> Void)?
    var onStatusChanged: (() -> Void)?

    init() {
        installHandlerIfNeeded()
    }

    /// Registers both shortcuts atomically. Unregisters both old bindings first so swapping
    /// `capture` and `scrollCapture` never self-conflicts; optionally rolls back to previous bindings on failure.
    @discardableResult
    func registerConfiguredHotKeys(
        capture: HotKeyConfig,
        scrollCapture: HotKeyConfig,
        rollbackOnFailure: Bool = false
    ) -> HotKeyApplyResult {
        let previousCapture = activeConfigs[.capture]
        let previousScroll = activeConfigs[.scrollCapture]

        // Validate handler first
        installHandlerIfNeeded()
        if handlerInstallStatus != noErr {
            statuses[.capture] = .handlerFailed(handlerInstallStatus)
            statuses[.scrollCapture] = .handlerFailed(handlerInstallStatus)
            onStatusChanged?()
            return HotKeyApplyResult(
                captureStatus: .handlerFailed(handlerInstallStatus),
                scrollStatus: .handlerFailed(handlerInstallStatus),
                rolledBack: false
            )
        }

        // Unregister both first so swapping capture <-> scrollCapture succeeds cleanly!
        unregister(action: .capture)
        unregister(action: .scrollCapture)

        let capStatus: HotKeyRegistrationStatus
        if capture.isValid {
            capStatus = registerRaw(action: .capture, keyCode: capture.keyCode, carbonModifiers: capture.carbonModifiers)
        } else {
            capStatus = .invalid
        }
        statuses[.capture] = capStatus

        let scrStatus: HotKeyRegistrationStatus
        if !scrollCapture.isValid {
            scrStatus = .invalid
        } else if scrollCapture == capture {
            scrStatus = .conflict(OSStatus(eventHotKeyExistsErr))
        } else {
            scrStatus = registerRaw(action: .scrollCapture, keyCode: scrollCapture.keyCode, carbonModifiers: scrollCapture.carbonModifiers)
        }
        statuses[.scrollCapture] = scrStatus

        if capStatus.isRegistered && scrStatus.isRegistered {
            activeConfigs[.capture] = capture
            activeConfigs[.scrollCapture] = scrollCapture
            onStatusChanged?()
            return HotKeyApplyResult(captureStatus: capStatus, scrollStatus: scrStatus, rolledBack: false)
        }

        if rollbackOnFailure, let prevCap = previousCapture, let prevScr = previousScroll {
            unregister(action: .capture)
            unregister(action: .scrollCapture)
            let rbCap = registerRaw(action: .capture, keyCode: prevCap.keyCode, carbonModifiers: prevCap.carbonModifiers)
            let rbScr = registerRaw(action: .scrollCapture, keyCode: prevScr.keyCode, carbonModifiers: prevScr.carbonModifiers)
            statuses[.capture] = rbCap
            statuses[.scrollCapture] = rbScr
            if rbCap.isRegistered { activeConfigs[.capture] = prevCap }
            if rbScr.isRegistered { activeConfigs[.scrollCapture] = prevScr }
            onStatusChanged?()
            return HotKeyApplyResult(captureStatus: capStatus, scrollStatus: scrStatus, rolledBack: true)
        }

        if capStatus.isRegistered { activeConfigs[.capture] = capture }
        if scrStatus.isRegistered { activeConfigs[.scrollCapture] = scrollCapture }
        onStatusChanged?()
        return HotKeyApplyResult(captureStatus: capStatus, scrollStatus: scrStatus, rolledBack: false)
    }

    /// Temporarily suspends PureSnip's own shortcuts while the user is recording a new shortcut in Preferences.
    func suspendForRecording() {
        guard suspendedConfigs == nil else { return }
        if let cap = activeConfigs[.capture], let scr = activeConfigs[.scrollCapture] {
            suspendedConfigs = (cap, scr)
        }
        unregister(action: .capture)
        unregister(action: .scrollCapture)
    }

    func resumeAfterRecording() {
        guard let saved = suspendedConfigs else { return }
        suspendedConfigs = nil
        _ = registerConfiguredHotKeys(capture: saved.capture, scrollCapture: saved.scroll, rollbackOnFailure: false)
    }

    /// Registers a temporary global Escape emergency-stop hotkey and returns whether Carbon registration succeeded.
    @discardableResult
    func registerTemporaryEscape(handler: @escaping () -> Void) -> Bool {
        installHandlerIfNeeded()
        guard handlerInstallStatus == noErr else { return false }
        unregisterTemporaryEscape()
        temporaryEscapeGeneration &+= 1
        let expectedGen = temporaryEscapeGeneration
        onTemporaryEscapeTriggered = { [weak self] in
            guard let self, self.temporaryEscapeGeneration == expectedGen else { return }
            handler()
        }
        let st = registerRaw(action: .temporaryEscape, keyCode: UInt32(kVK_Escape), carbonModifiers: 0)
        if !st.isRegistered {
            onTemporaryEscapeTriggered = nil
            return false
        }
        return true
    }

    func unregisterTemporaryEscape() {
        temporaryEscapeGeneration &+= 1
        onTemporaryEscapeTriggered = nil
        unregister(action: .temporaryEscape)
    }

    func unregisterAll() {
        temporaryEscapeGeneration &+= 1
        onTemporaryEscapeTriggered = nil
        for action in HotKeyAction.allCases {
            unregister(action: action)
        }
        activeConfigs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    var hasAnyConflict: Bool {
        statuses[.capture]?.isConflict == true || statuses[.scrollCapture]?.isConflict == true
    }

    func conflictDescription(captureConfig: HotKeyConfig, scrollConfig: HotKeyConfig) -> String? {
        var conflicts: [String] = []
        if statuses[.capture]?.isConflict == true {
            conflicts.append(captureConfig.displayString)
        }
        if statuses[.scrollCapture]?.isConflict == true {
            conflicts.append(scrollConfig.displayString)
        }
        guard !conflicts.isEmpty else { return nil }
        let joined = conflicts.joined(separator: "、")
        return "\(joined) 当前被其他应用占用，请关闭占用应用后重试，或自定义新快捷键"
    }

    // MARK: - Private Carbon Plumbing

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        handlerInstallStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, rawUserData -> OSStatus in
                guard let eventRef, let rawUserData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == HotKeyManager.signature else {
                    // Never swallow foreign hotkey events!
                    return OSStatus(eventNotHandledErr)
                }
                let rawID = hotKeyID.id
                let manager = Unmanaged<HotKeyManager>.fromOpaque(rawUserData).takeUnretainedValue()
                Task { @MainActor in
                    manager.dispatch(rawID: rawID)
                }
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &eventHandlerRef
        )
    }

    private func dispatch(rawID: UInt32) {
        guard let action = HotKeyAction(rawValue: rawID) else { return }
        switch action {
        case .capture:
            onCaptureTriggered?()
        case .scrollCapture:
            onScrollCaptureTriggered?()
        case .temporaryEscape:
            onTemporaryEscapeTriggered?()
        }
    }

    @discardableResult
    private func registerRaw(action: HotKeyAction, keyCode: UInt32, carbonModifiers: UInt32) -> HotKeyRegistrationStatus {
        unregister(action: action)
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        let status = RegisterEventHotKey(
            keyCode,
            carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[action] = ref
            return .registered
        }
        return .conflict(status)
    }

    private func unregister(action: HotKeyAction) {
        if let ref = hotKeyRefs.removeValue(forKey: action) {
            UnregisterEventHotKey(ref)
        }
        if action != .temporaryEscape {
            statuses[action] = .unregistered
        }
    }
}
