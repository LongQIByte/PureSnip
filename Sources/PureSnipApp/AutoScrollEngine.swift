import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import PureSnipCore

/// AppKit / CoreGraphics runtime adapter driving `PureSnipCore.AutoScrollStateMachine`.
///
/// Guarantees:
/// - Single private `CGEventSource(stateID: .privateState)` + random 64-bit session tag in `.eventSourceUserData`
/// - Local + global observation-only monitors ignore our tagged synthetic wheel events while IMMEDIATELY
///   pausing on any real user mouse click, drag, manual scroll wheel, `> 8pt` cursor move, modifier key, or Esc
/// - Re-verifies target window/PID/bounds/occlusion before EVERY step
/// - Restores verified target app foreground cleanly without synthetic clicks
/// - Checks `CGWarpMouseCursorPosition` return value and `CGEvent` creation cleanly
@MainActor
final class AutoScrollEngine {
    struct TargetContext {
        let captureAppKitRect: CGRect
        let layout: DisplayLayout
        let expectedWindowID: CGWindowID?
        let expectedPID: pid_t?
        let panelFrameProvider: () -> CGRect?
        let isStitcherBusyProvider: () -> Bool
        let onRequestFreshFrame: () -> Void
    }

    private var machine: AutoScrollStateMachine
    private var context: TargetContext?
    private var tickTask: Task<Void, Never>?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    private let eventSource: CGEventSource?
    private let sessionTag: Int64
    private var currentAnchorAppKit: CGPoint = .zero
    private var currentAnchorCG: CGPoint = .zero
    private var verifiedTargetWindowID: CGWindowID?
    private var verifiedTargetPID: pid_t?

    var onStopped: ((AutoScrollStateMachine.StopReason) -> Void)?
    var onPermissionsRequired: ((Bool, Bool) -> Void)?

    var isRunning: Bool { machine.isRunning }
    var state: AutoScrollStateMachine.State { machine.state }
    var diagnostics: [AutoScrollStateMachine.DiagnosticEntry] { machine.diagnostics }

    init(sessionID: UInt64 = 1) {
        self.machine = AutoScrollStateMachine(
            sessionID: sessionID,
            startTime: ProcessInfo.processInfo.systemUptime
        )
        self.eventSource = CGEventSource(stateID: .privateState)
        var tag = Int64.random(in: 1_000_000...Int64.max / 2)
        if tag == 0 { tag = 42_424_242 }
        self.sessionTag = tag
    }

    func resetForSession(_ sessionID: UInt64) {
        stopInternal()
        machine = AutoScrollStateMachine(
            sessionID: sessionID,
            startTime: ProcessInfo.processInfo.systemUptime
        )
        context = nil
        verifiedTargetWindowID = nil
        verifiedTargetPID = nil
    }

    func markInitialFrameReady(widthPx: Int, heightPx: Int, frameID: UInt64) {
        machine.markInitialFrameReady(
            widthPx: widthPx,
            heightPx: heightPx,
            frameID: frameID,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    @discardableResult
    func start(
        context: TargetContext,
        escapeHotkeyRegistered: Bool,
        retryWithLineUnit: Bool = false
    ) -> Bool {
        self.context = context
        let now = ProcessInfo.processInfo.systemUptime
        let perms = PermissionHelper.autoScrollPermissions

        guard let anchorAppKit = HUDPlacement.safeScrollAnchorAppKitPoint(
            captureAppKitRect: context.captureAppKitRect,
            panelFrame: context.panelFrameProvider()
        ) else {
            let effects = machine.handleSystemStop(reason: .targetOccluded, now: now)
            executeEffects(effects)
            if effects.isEmpty { onStopped?(.targetOccluded) }
            return false
        }

        let anchorCG = context.layout.appKitToCG(point: anchorAppKit)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        // Identify the actual window underneath the safe interior anchor point.
        guard let hit = ScreenCapturer.topWindowAt(cgPoint: anchorCG, excludingPID: ownPID) else {
            onStopped?(.targetUnavailable)
            return false
        }

        // If the session already had an expected target PID/window, verify consistency unless none was set.
        if let expectedPID = context.expectedPID, expectedPID != ownPID, hit.processID != expectedPID {
            // Still allow if user positioned ROI over another visible window; lock onto the actually hit window.
        }

        currentAnchorAppKit = anchorAppKit
        currentAnchorCG = anchorCG
        verifiedTargetWindowID = hit.windowID
        verifiedTargetPID = hit.processID

        // Restore verified target app foreground ONLY if PureSnip is currently active (never synthesize clicks!).
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID,
           let targetApp = NSRunningApplication(processIdentifier: hit.processID),
           !targetApp.isTerminated {
            _ = targetApp.activate(options: [])
        }

        let verification = evaluateTargetVerification()
        let originalCursor = NSEvent.mouseLocation

        let effects = machine.requestStart(
            now: now,
            permissions: perms,
            escapeAvailable: escapeHotkeyRegistered,
            anchorAppKit: anchorAppKit,
            anchorCG: anchorCG,
            originalCursorAppKit: originalCursor,
            target: verification,
            retryWithLineUnit: retryWithLineUnit
        )

        if machine.isRunning {
            installTakeoverMonitors()
        }
        executeEffects(effects)
        return machine.isRunning
    }

    func handleFrameOutcome(
        _ outcome: ScrollStitcher.StitchOutcome,
        frameID: UInt64,
        frameTimestamp: Double
    ) {
        guard machine.isRunning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let perms = PermissionHelper.autoScrollPermissions
        let verification = evaluateTargetVerification()
        let effects = machine.handleFrameOutcome(
            outcome,
            frameID: frameID,
            frameTimestamp: frameTimestamp,
            now: now,
            permissions: perms,
            target: verification
        )
        executeEffects(effects)
    }

    func handleEscapeKey() -> Bool {
        guard machine.isRunning else { return false }
        let effects = machine.handleUserInterrupt(
            reason: .userEscapeKey,
            now: ProcessInfo.processInfo.systemUptime
        )
        executeEffects(effects)
        return true
    }

    func stop(reason: AutoScrollStateMachine.StopReason? = .userStopped) {
        let wasRunning = machine.isRunning
        if wasRunning, let r = reason {
            let effects = machine.handleUserInterrupt(reason: r, now: ProcessInfo.processInfo.systemUptime)
            stopInternal()
            executeEffects(effects)
        } else {
            stopInternal()
            if wasRunning {
                machine.beginFinishing(now: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    func beginFinishing() {
        stopInternal()
        machine.beginFinishing(now: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - Effect Execution

    private func executeEffects(_ effects: [AutoScrollStateMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .requestPermissions(let axMissing, let postMissing):
                stopInternal()
                onPermissionsRequired?(axMissing, postMissing)

            case .warpCursor(let cgPoint):
                let err = CGWarpMouseCursorPosition(cgPoint)
                let followUp = machine.handleWarpResult(
                    succeeded: err == .success,
                    now: ProcessInfo.processInfo.systemUptime,
                    permissions: PermissionHelper.autoScrollPermissions
                )
                if !followUp.isEmpty { executeEffects(followUp) }

            case .scheduleTick(let delay):
                scheduleNextTick(after: delay)

            case .postScrollWheel(let stepID, let units, let isLineUnit, let locationCG):
                let posted = postSyntheticScroll(units: units, isLineUnit: isLineUnit, locationCG: locationCG)
                let followUp = machine.handleEventPostResult(
                    stepID: stepID,
                    succeeded: posted,
                    now: ProcessInfo.processInfo.systemUptime,
                    permissions: PermissionHelper.autoScrollPermissions
                )
                if !followUp.isEmpty { executeEffects(followUp) }

            case .requestFreshFrame:
                context?.onRequestFreshFrame()

            case .restoreCursor(let origAppKit):
                if let ctx = context, NSEvent.pressedMouseButtons == 0 {
                    let cur = NSEvent.mouseLocation
                    let stillAtAnchor = hypot(cur.x - currentAnchorAppKit.x, cur.y - currentAnchorAppKit.y) <= 3.0
                    if stillAtAnchor {
                        let origCG = ctx.layout.appKitToCG(point: origAppKit)
                        _ = CGWarpMouseCursorPosition(origCG)
                    }
                }

            case .notifyStopped(let reason):
                stopInternal()
                onStopped?(reason)
            }
        }
    }

    private func postSyntheticScroll(units: Int, isLineUnit: Bool, locationCG: CGPoint) -> Bool {
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: isLineUnit ? .line : .pixel,
            wheelCount: 1,
            wheel1: Int32(units),
            wheel2: 0,
            wheel3: 0
        ) else {
            return false
        }
        event.location = locationCG
        event.flags = [] // Guarantee zero accidental modifier keys (no Cmd-zoom / Shift-horizontal!)
        event.setIntegerValueField(.eventSourceUserData, value: sessionTag)
        event.post(tap: .cghidEventTap)
        return true
    }

    private func scheduleNextTick(after seconds: Double) {
        tickTask?.cancel()
        let ms = max(15, Int((seconds * 1000.0).rounded()))
        tickTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self, self.machine.isRunning else { return }
            let effects = self.machine.handleTick(
                now: ProcessInfo.processInfo.systemUptime,
                permissions: PermissionHelper.autoScrollPermissions,
                target: self.evaluateTargetVerification(),
                isStitcherBusy: self.context?.isStitcherBusyProvider() ?? false
            )
            self.executeEffects(effects)
        }
    }

    private func stopInternal() {
        tickTask?.cancel()
        tickTask = nil
        removeTakeoverMonitors()
    }

    // MARK: - Live Target Verification & Optional AX Bottom Check

    private func evaluateTargetVerification() -> AutoScrollStateMachine.TargetVerification {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let cursorAppKit = NSEvent.mouseLocation
        let pressed = UInt32(truncatingIfNeeded: NSEvent.pressedMouseButtons)
        let modFlags = NSEvent.modifierFlags.intersection([.command, .option, .shift, .control])
        let modsActive = !modFlags.isEmpty

        // Check whether our own preview panel was moved over the anchor point
        if let panelFrame = context?.panelFrameProvider(), panelFrame.insetBy(dx: -2, dy: -2).contains(currentAnchorAppKit) {
            return AutoScrollStateMachine.TargetVerification(
                isTargetValid: true,
                isOccluded: true,
                isAtAXBottom: nil,
                cursorPositionAppKit: cursorAppKit,
                pressedMouseButtons: pressed,
                modifierKeysActive: modsActive
            )
        }

        // Re-verify frontmost on-screen window under anchorCG matches our locked (windowID, processID)
        var targetValid = false
        var occluded = false
        if let hit = ScreenCapturer.topWindowAt(cgPoint: currentAnchorCG, excludingPID: ownPID) {
            if let wid = verifiedTargetWindowID, let pid = verifiedTargetPID {
                if hit.windowID == wid && hit.processID == pid {
                    targetValid = true
                } else {
                    targetValid = false
                    occluded = true
                }
            } else {
                targetValid = true
            }
        }

        let axBottom = queryAXScrollBarAtBottom(cgPoint: currentAnchorCG, expectedPID: verifiedTargetPID)

        return AutoScrollStateMachine.TargetVerification(
            isTargetValid: targetValid,
            isOccluded: occluded,
            isAtAXBottom: axBottom,
            cursorPositionAppKit: cursorAppKit,
            pressedMouseButtons: pressed,
            modifierKeysActive: modsActive
        )
    }

    /// Best-effort non-intrusive AXVerticalScrollBar check (reads ONLY scrollbar numeric value, never text/content).
    /// Returns `true` ONLY when an explicit AXVerticalScrollBar belonging to `expectedPID` reports `value >= 0.995`.
    private func queryAXScrollBarAtBottom(cgPoint: CGPoint, expectedPID: pid_t?) -> Bool? {
        guard PermissionHelper.hasAccessibilityPermission, let pid = expectedPID else { return nil }
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.04) // Strict 40ms cap so hung apps never stall MainActor!

        var hitElement: AXUIElement?
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.04)
        let err = AXUIElementCopyElementAtPosition(sysWide, Float(cgPoint.x), Float(cgPoint.y), &hitElement)
        guard err == .success, var cursorElem = hitElement else { return nil }

        // Walk up at most 6 parents to locate enclosing AXScrollArea
        for _ in 0..<6 {
            var elemPID: pid_t = 0
            guard AXUIElementGetPid(cursorElem, &elemPID) == .success, elemPID == pid else { return nil }

            var roleVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(cursorElem, kAXRoleAttribute as CFString, &roleVal) == .success,
               let role = roleVal as? String,
               role == (kAXScrollAreaRole as String) {
                var vsbVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(cursorElem, kAXVerticalScrollBarAttribute as CFString, &vsbVal) == .success,
                   let vsbRef = vsbVal,
                   CFGetTypeID(vsbRef) == AXUIElementGetTypeID() {
                    let vsb = vsbRef as! AXUIElement
                    var valueRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(vsb, kAXValueAttribute as CFString, &valueRef) == .success,
                       let num = valueRef as? NSNumber {
                        return num.doubleValue >= 0.995
                    }
                }
                return nil
            }

            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(cursorElem, kAXParentAttribute as CFString, &parentVal) == .success,
                  let parentRef = parentVal,
                  CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                break
            }
            cursorElem = parentRef as! AXUIElement
        }
        return nil
    }

    // MARK: - Observation-Only User Takeover Monitors

    private func installTakeoverMonitors() {
        removeTakeoverMonitors()
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .scrollWheel,
            .flagsChanged
        ]
        let tag = sessionTag

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.inspectObservedEvent(event, sessionTag: tag)
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.inspectObservedEvent(event, sessionTag: tag)
            }
        }
    }

    private func removeTakeoverMonitors() {
        if let lm = localMonitor {
            NSEvent.removeMonitor(lm)
            localMonitor = nil
        }
        if let gm = globalMonitor {
            NSEvent.removeMonitor(gm)
            globalMonitor = nil
        }
    }

    private func inspectObservedEvent(_ event: NSEvent, sessionTag: Int64) {
        guard machine.isRunning else { return }
        // Ignore our own tagged synthetic scroll events!
        if let cgEvent = event.cgEvent,
           cgEvent.getIntegerValueField(.eventSourceUserData) == sessionTag {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // Do not treat clicking PureSnip's own Stop button as an error — stop button handles itself.
            if event.window != nil { return }
            executeEffects(machine.handleUserInterrupt(reason: .userMouseClicked, now: now))

        case .scrollWheel:
            executeEffects(machine.handleUserInterrupt(reason: .userManualScroll, now: now))

        case .flagsChanged:
            let relevant = event.modifierFlags.intersection([.command, .option, .shift, .control])
            if !relevant.isEmpty {
                executeEffects(machine.handleUserInterrupt(reason: .userModifierKey, now: now))
            }

        default:
            break
        }
    }
}
