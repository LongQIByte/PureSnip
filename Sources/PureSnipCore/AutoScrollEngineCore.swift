import CoreGraphics
import Foundation

/// Deterministic, closed-loop auto-scroll state machine (`PureSnipCore`).
///
/// Guarantees:
/// - Never posts step N+1 while step N is outstanding (`outstandingSteps <= 1`).
/// - Requires verified initial frame + dual permission (`AXIsProcessTrusted` AND `CGPreflightPostEventAccess`)
///   + verified Escape emergency stop + safe interior target before posting a single event.
/// - Zero frames NEVER report end-of-page (distinguishes `noFramesReceived`, `noResponseFromTarget`,
///   `processingTimeout`, `alreadyAtBottom`, `reachedBottomConfirmed`, and `noMoreContentTentative`).
/// - Real user takeover (mouse click, drag, manual wheel, >8pt move, modifier key, Esc, app switch)
///   immediately pauses with ZERO subsequent scroll events.
/// - Sanitized 128-entry in-memory diagnostic ring buffer (zero PII, zero titles, zero disk writes).
public struct AutoScrollStateMachine: Sendable {
    public enum StopReason: String, Sendable, Equatable {
        case userStopped
        case userMouseMoved
        case userMouseClicked
        case userManualScroll
        case userModifierKey
        case userEscapeKey
        case permissionMissing
        case permissionRevoked
        case targetUnavailable
        case targetChanged
        case targetOccluded
        case cursorWarpFailed
        case cursorSettleFailed
        case eventCreationFailed
        case escapeHotkeyUnavailable
        case noResponseFromTarget
        case noFramesReceived
        case processingTimeout
        case reverseScrollDetected
        case ambiguousContent
        case needsSlowerScroll
        case reachedLimit
        case alreadyAtBottom
        case reachedBottomConfirmed
        case noMoreContentTentative
        case displayChanged
        case systemInterrupted
        case smallBodyRegion

        public var userFacingStatus: String {
            switch self {
            case .userStopped: return "已手动停止自动滚动"
            case .userMouseMoved: return "检测到鼠标移动，已暂停自动滚动"
            case .userMouseClicked: return "检测到点击操作，已暂停自动滚动"
            case .userManualScroll: return "检测到手动滚动，已切换为手动模式"
            case .userModifierKey: return "检测到修饰键按下，已暂停自动滚动"
            case .userEscapeKey: return "已按 Esc 暂停自动滚动"
            case .permissionMissing: return "自动滚动需要辅助功能与事件投递权限"
            case .permissionRevoked: return "权限已变更，自动滚动已暂停"
            case .targetUnavailable: return "未确认可滚动目标，请指向正文或手动滚动"
            case .targetChanged: return "目标窗口已变化，自动滚动已暂停"
            case .targetOccluded: return "目标区域被遮挡，请移开遮挡或手动滚动"
            case .cursorWarpFailed: return "指针定位失败，请手动滚动"
            case .cursorSettleFailed: return "指针未稳定在目标正文内，已切回手动"
            case .eventCreationFailed: return "滚动事件创建失败，已暂停"
            case .escapeHotkeyUnavailable: return "紧急停止通道不可用，已禁用自动滚动"
            case .noResponseFromTarget: return "未检测到滚动，请选择正文或移至起点"
            case .noFramesReceived: return "画面未更新，已暂停自动滚动"
            case .processingTimeout: return "拼接处理超时，已暂停自动滚动"
            case .reverseScrollDetected: return "检测到反向位移，已暂停自动滚动"
            case .ambiguousContent: return "画面重复度过高，已暂停以避免错拼"
            case .needsSlowerScroll: return "滚动过快或缺少重叠，请略微回滚衔接"
            case .reachedLimit: return "已达长图尺寸或内存安全上限"
            case .alreadyAtBottom: return "起点已在页面末尾"
            case .reachedBottomConfirmed: return "已到达页面底部"
            case .noMoreContentTentative: return "未发现新内容，可能已到底"
            case .displayChanged: return "显示器配置变更，已暂停"
            case .systemInterrupted: return "系统中断采集，已暂停"
            case .smallBodyRegion: return "选区正文过小，请扩大选区或手动滚动"
            }
        }
    }

    public enum State: Sendable, Equatable {
        case preparing
        case readyManual
        case authorizing
        case settling(startedAt: Double, stableSamples: Int)
        case probing(stepID: UInt64, sentAt: Double, requestUnits: Int)
        case waitingForFrame(stepID: UInt64, sentAt: Double, requestUnits: Int, freshRequested: Bool)
        case advancing(nextStepAt: Double)
        case checkingEnd(probesRemaining: Int, firstStallAt: Double, stableNoGrowthCount: Int, pendingStepID: UInt64?, pendingSentAt: Double?, freshRequested: Bool)
        case paused(StopReason)
        case finishing
    }

    public struct PermissionsSnapshot: Sendable, Equatable {
        public let accessibilityGranted: Bool
        public let postEventGranted: Bool

        public var allGrantedForAutoScroll: Bool {
            accessibilityGranted && postEventGranted
        }

        public init(accessibilityGranted: Bool, postEventGranted: Bool) {
            self.accessibilityGranted = accessibilityGranted
            self.postEventGranted = postEventGranted
        }
    }

    public struct TargetVerification: Sendable, Equatable {
        public let isTargetValid: Bool
        public let isOccluded: Bool
        public let isAtAXBottom: Bool?
        public let cursorPositionAppKit: CGPoint
        public let pressedMouseButtons: UInt32
        public let modifierKeysActive: Bool

        public init(
            isTargetValid: Bool = true,
            isOccluded: Bool = false,
            isAtAXBottom: Bool? = nil,
            cursorPositionAppKit: CGPoint = .zero,
            pressedMouseButtons: UInt32 = 0,
            modifierKeysActive: Bool = false
        ) {
            self.isTargetValid = isTargetValid
            self.isOccluded = isOccluded
            self.isAtAXBottom = isAtAXBottom
            self.cursorPositionAppKit = cursorPositionAppKit
            self.pressedMouseButtons = pressedMouseButtons
            self.modifierKeysActive = modifierKeysActive
        }
    }

    public enum Effect: Sendable, Equatable {
        case requestPermissions(accessibilityMissing: Bool, postEventMissing: Bool)
        case warpCursor(CGPoint)
        case scheduleTick(afterSeconds: Double)
        case postScrollWheel(stepID: UInt64, units: Int, isLineUnit: Bool, locationCG: CGPoint)
        case requestFreshFrame
        case restoreCursor(CGPoint)
        case notifyStopped(StopReason)
    }

    /// Sanitized in-memory diagnostic record (no PII, titles, absolute coordinates, or paths).
    public struct DiagnosticEntry: Sendable, Equatable {
        public let relativeSeconds: Double
        public let sessionToken: UInt64
        public let stateTag: String
        public let axGranted: Bool
        public let postGranted: Bool
        public let stepID: UInt64
        public let requestUnits: Int
        public let frameLatencyMs: Double?
        public let deltaY: Int?
        public let stopReason: StopReason?
    }

    // MARK: - Tuned Closed-Loop Constants (Audit Section 2.2)

    public static let minBodyHeightPx = 160
    public static let minBodyWidthPx = 96
    public static let initialProbeUnits = -18
    public static let maxCursorDriftPt: CGFloat = 8.0
    public static let settleTolerancePt: CGFloat = 2.0
    public static let settleMinSeconds: Double = 0.10
    public static let settleMaxSeconds: Double = 0.30
    public static let freshFrameRequestDelay: Double = 0.35
    public static let noFrameTimeoutSeconds: Double = 1.20
    public static let minStepIntervalSeconds: Double = 0.090
    public static let endConfirmationMinSpanSeconds: Double = 0.80
    public static let maxDiagnosticEntries = 128

    // MARK: - State Fields

    public private(set) var sessionID: UInt64
    public private(set) var state: State = .preparing
    public private(set) var hasReceivedInitialFrame: Bool = false
    public private(set) var bodyWidthPx: Int = 0
    public private(set) var bodyHeightPx: Int = 0

    public private(set) var outstandingStepID: UInt64?
    public private(set) var postedStepCount: Int = 0
    public private(set) var hasVerifiedPositiveProgress: Bool = false
    public private(set) var observedGainPxPerUnit: Double?
    public private(set) var lastRequestUnits: Int = 0
    public private(set) var useLineUnitRetry: Bool = false

    private var anchorAppKitPoint: CGPoint = .zero
    private var anchorCGPoint: CGPoint = .zero
    private var originalCursorAppKitPoint: CGPoint?
    private var lastProcessedFrameID: UInt64 = 0
    private var sessionStartTime: Double = 0
    private var latencySamplesMs: [Double] = []
    private var diagnosticBuffer: [DiagnosticEntry] = []

    public var isRunning: Bool {
        switch state {
        case .settling, .probing, .waitingForFrame, .advancing, .checkingEnd:
            return true
        case .preparing, .readyManual, .authorizing, .paused, .finishing:
            return false
        }
    }

    public var diagnostics: [DiagnosticEntry] {
        diagnosticBuffer
    }

    public init(sessionID: UInt64 = 1, startTime: Double = 0) {
        self.sessionID = sessionID
        self.sessionStartTime = startTime
    }

    // MARK: - Lifecycle Events

    /// Called when Frame 0 initializes the stitcher cleanly. Transitions `.preparing` -> `.readyManual`.
    public mutating func markInitialFrameReady(
        widthPx: Int,
        heightPx: Int,
        frameID: UInt64,
        now: Double
    ) {
        hasReceivedInitialFrame = true
        bodyWidthPx = widthPx
        bodyHeightPx = heightPx
        lastProcessedFrameID = max(lastProcessedFrameID, frameID)
        if case .preparing = state {
            state = .readyManual
            recordDiag(now: now, perms: nil, stepID: 0, units: 0, latencyMs: nil, dy: nil, stop: nil)
        }
    }

    /// Requests starting automatic scrolling after verifying initial frame, dimensions, permissions,
    /// emergency Escape channel, and target validity.
    public mutating func requestStart(
        now: Double,
        permissions: PermissionsSnapshot,
        escapeAvailable: Bool,
        anchorAppKit: CGPoint,
        anchorCG: CGPoint,
        originalCursorAppKit: CGPoint?,
        target: TargetVerification,
        retryWithLineUnit: Bool = false
    ) -> [Effect] {
        guard hasReceivedInitialFrame else {
            return []
        }
        guard bodyHeightPx >= Self.minBodyHeightPx, bodyWidthPx >= Self.minBodyWidthPx else {
            return pause(reason: .smallBodyRegion, now: now, perms: permissions)
        }
        guard permissions.allGrantedForAutoScroll else {
            state = .authorizing
            recordDiag(now: now, perms: permissions, stepID: 0, units: 0, latencyMs: nil, dy: nil, stop: .permissionMissing)
            return [.requestPermissions(
                accessibilityMissing: !permissions.accessibilityGranted,
                postEventMissing: !permissions.postEventGranted
            )]
        }
        guard escapeAvailable else {
            return pause(reason: .escapeHotkeyUnavailable, now: now, perms: permissions)
        }
        guard target.isTargetValid else {
            return pause(reason: .targetUnavailable, now: now, perms: permissions)
        }
        guard !target.isOccluded else {
            return pause(reason: .targetOccluded, now: now, perms: permissions)
        }
        if target.isAtAXBottom == true {
            return pause(reason: .alreadyAtBottom, now: now, perms: permissions)
        }

        anchorAppKitPoint = anchorAppKit
        anchorCGPoint = anchorCG
        originalCursorAppKitPoint = originalCursorAppKit
        outstandingStepID = nil
        hasVerifiedPositiveProgress = false
        observedGainPxPerUnit = nil
        lastRequestUnits = 0
        useLineUnitRetry = retryWithLineUnit

        state = .settling(startedAt: now, stableSamples: 0)
        recordDiag(now: now, perms: permissions, stepID: 0, units: 0, latencyMs: nil, dy: nil, stop: nil)
        return [
            .warpCursor(anchorCG),
            .scheduleTick(afterSeconds: 0.025)
        ]
    }

    /// Called right after attempting `CGWarpMouseCursorPosition`.
    public mutating func handleWarpResult(succeeded: Bool, now: Double, permissions: PermissionsSnapshot) -> [Effect] {
        guard case .settling = state else { return [] }
        if !succeeded {
            return pause(reason: .cursorWarpFailed, now: now, perms: permissions)
        }
        return []
    }

    /// Called right after attempting `CGEvent` creation & posting for `stepID`.
    public mutating func handleEventPostResult(stepID: UInt64, succeeded: Bool, now: Double, permissions: PermissionsSnapshot) -> [Effect] {
        guard outstandingStepID == stepID else { return [] }
        if !succeeded {
            return pause(reason: .eventCreationFailed, now: now, perms: permissions)
        }
        return []
    }

    /// Real user takeover interruption (immediately pauses and guarantees zero future scroll posts).
    public mutating func handleUserInterrupt(reason: StopReason, now: Double) -> [Effect] {
        guard isRunning else { return [] }
        return pause(reason: reason, now: now, perms: nil, allowCursorRestore: false)
    }

    /// System/session interruption (display change, sleep, stream stop, finishing).
    public mutating func handleSystemStop(reason: StopReason, now: Double) -> [Effect] {
        guard isRunning || state == .authorizing else { return [] }
        return pause(reason: reason, now: now, perms: nil, allowCursorRestore: false)
    }

    /// Transitions into `.finishing` so no further steps can ever be posted.
    public mutating func beginFinishing(now: Double) {
        outstandingStepID = nil
        state = .finishing
        recordDiag(now: now, perms: nil, stepID: 0, units: 0, latencyMs: nil, dy: nil, stop: nil)
    }

    /// Periodic clock tick driven by virtual or monotonic timer.
    public mutating func handleTick(
        now: Double,
        permissions: PermissionsSnapshot,
        target: TargetVerification,
        isStitcherBusy: Bool
    ) -> [Effect] {
        guard isRunning else { return [] }

        // Global pre-flight safety check on EVERY tick
        if !permissions.allGrantedForAutoScroll {
            return pause(reason: .permissionRevoked, now: now, perms: permissions)
        }
        if !target.isTargetValid {
            return pause(reason: .targetChanged, now: now, perms: permissions)
        }
        if target.isOccluded {
            return pause(reason: .targetOccluded, now: now, perms: permissions)
        }
        if target.modifierKeysActive {
            return pause(reason: .userModifierKey, now: now, perms: permissions, allowCursorRestore: false)
        }

        switch state {
        case .settling(let startedAt, let stableSamples):
            if target.pressedMouseButtons != 0 {
                if now - startedAt >= Self.settleMaxSeconds {
                    return pause(reason: .cursorSettleFailed, now: now, perms: permissions)
                }
                return [.scheduleTick(afterSeconds: 0.020)]
            }

            let dist = hypot(
                target.cursorPositionAppKit.x - anchorAppKitPoint.x,
                target.cursorPositionAppKit.y - anchorAppKitPoint.y
            )
            let nextSamples = dist <= Self.settleTolerancePt ? (stableSamples + 1) : 0
            let elapsed = now - startedAt

            if nextSamples >= 2 && elapsed >= Self.settleMinSeconds {
                // Target & cursor settled cleanly -> send initial small probe!
                return issueNextScrollStep(now: now, permissions: permissions, isEndCheckProbe: false)
            }
            if elapsed >= Self.settleMaxSeconds {
                return pause(reason: .cursorSettleFailed, now: now, perms: permissions)
            }
            state = .settling(startedAt: startedAt, stableSamples: nextSamples)
            return [.scheduleTick(afterSeconds: 0.025)]

        case .probing(let stepID, let sentAt, let units):
            // Transition into waitingForFrame tracking timeouts
            state = .waitingForFrame(stepID: stepID, sentAt: sentAt, requestUnits: units, freshRequested: false)
            return handleWaitingTimeout(
                now: now,
                sentAt: sentAt,
                freshRequested: false,
                isStitcherBusy: isStitcherBusy,
                permissions: permissions,
                nextFreshState: .waitingForFrame(stepID: stepID, sentAt: sentAt, requestUnits: units, freshRequested: true)
            )

        case .waitingForFrame(let stepID, let sentAt, let units, let freshRequested):
            if checkUserDrift(target: target) {
                return pause(reason: .userMouseMoved, now: now, perms: permissions, allowCursorRestore: false)
            }
            return handleWaitingTimeout(
                now: now,
                sentAt: sentAt,
                freshRequested: freshRequested,
                isStitcherBusy: isStitcherBusy,
                permissions: permissions,
                nextFreshState: .waitingForFrame(stepID: stepID, sentAt: sentAt, requestUnits: units, freshRequested: true)
            )

        case .advancing(let nextStepAt):
            if checkUserDrift(target: target) {
                return pause(reason: .userMouseMoved, now: now, perms: permissions, allowCursorRestore: false)
            }
            if isStitcherBusy {
                return [.scheduleTick(afterSeconds: 0.025)]
            }
            if now >= nextStepAt {
                return issueNextScrollStep(now: now, permissions: permissions, isEndCheckProbe: false)
            }
            return [.scheduleTick(afterSeconds: max(0.015, nextStepAt - now))]

        case .checkingEnd(let probesRemaining, let firstStallAt, let stableNoGrowthCount, let pendingStepID, let pendingSentAt, let freshRequested):
            if checkUserDrift(target: target) {
                return pause(reason: .userMouseMoved, now: now, perms: permissions, allowCursorRestore: false)
            }
            if let pid = pendingStepID, let sentAt = pendingSentAt {
                return handleWaitingTimeout(
                    now: now,
                    sentAt: sentAt,
                    freshRequested: freshRequested,
                    isStitcherBusy: isStitcherBusy,
                    permissions: permissions,
                    nextFreshState: .checkingEnd(
                        probesRemaining: probesRemaining,
                        firstStallAt: firstStallAt,
                        stableNoGrowthCount: stableNoGrowthCount,
                        pendingStepID: pid,
                        pendingSentAt: sentAt,
                        freshRequested: true
                    )
                )
            }
            // No outstanding probe: decide whether to send another small verification probe or conclude bottom.
            if probesRemaining > 0 {
                return issueNextScrollStep(now: now, permissions: permissions, isEndCheckProbe: true)
            }
            if now - firstStallAt >= Self.endConfirmationMinSpanSeconds && stableNoGrowthCount >= 3 {
                let reason: StopReason = (target.isAtAXBottom == true) ? .reachedBottomConfirmed : .noMoreContentTentative
                return pause(reason: reason, now: now, perms: permissions, allowCursorRestore: true)
            }
            return [.requestFreshFrame, .scheduleTick(afterSeconds: 0.18)]

        default:
            return []
        }
    }

    /// Processes a stitch result arriving from the pipeline for a specific `frameID` and capture `frameTimestamp`.
    public mutating func handleFrameOutcome(
        _ outcome: ScrollStitcher.StitchOutcome,
        frameID: UInt64,
        frameTimestamp: Double,
        now: Double,
        permissions: PermissionsSnapshot,
        target: TargetVerification
    ) -> [Effect] {
        // Drop stale / out-of-order frames
        guard frameID > lastProcessedFrameID else { return [] }
        lastProcessedFrameID = frameID

        guard isRunning else { return [] }

        // Verify frame was captured AFTER the currently outstanding step was posted!
        let currentStepInfo: (stepID: UInt64, sentAt: Double, units: Int, isCheckingEnd: Bool)?
        switch state {
        case .probing(let sid, let sentAt, let units):
            currentStepInfo = (sid, sentAt, units, false)
        case .waitingForFrame(let sid, let sentAt, let units, _):
            currentStepInfo = (sid, sentAt, units, false)
        case .checkingEnd(_, _, _, let sidOpt, let sentAtOpt, _):
            if let sid = sidOpt, let sentAt = sentAtOpt {
                currentStepInfo = (sid, sentAt, lastRequestUnits, true)
            } else {
                currentStepInfo = (0, 0, 0, true)
            }
        default:
            currentStepInfo = nil
        }

        guard let stepInfo = currentStepInfo else { return [] }
        if stepInfo.stepID != 0 && frameTimestamp < stepInfo.sentAt {
            // Frame predates the posted scroll event — ignore and keep waiting for post-send frame!
            return []
        }

        let latencyMs = stepInfo.sentAt > 0 ? max(0, (now - stepInfo.sentAt) * 1000.0) : nil
        if let lat = latencyMs {
            latencySamplesMs.append(lat)
            if latencySamplesMs.count > 24 { latencySamplesMs.removeFirst() }
        }

        // Clear outstanding step since we received its post-send analyzed frame!
        outstandingStepID = nil

        switch outcome {
        case .stitched(let dy, _, _, _, _):
            hasVerifiedPositiveProgress = true
            if stepInfo.units != 0 {
                let observed = Double(abs(dy)) / Double(abs(stepInfo.units))
                if let prevGain = observedGainPxPerUnit {
                    observedGainPxPerUnit = 0.75 * prevGain + 0.25 * observed
                } else {
                    observedGainPxPerUnit = max(0.25, observed)
                }
            }
            // If displacement spiked (>30% of bodyH), halve step magnitude safely on next turn
            if Double(dy) > Double(bodyHeightPx) * 0.30, let g = observedGainPxPerUnit {
                observedGainPxPerUnit = g * 1.5
            }

            let pace = computePacingIntervalSeconds()
            state = .advancing(nextStepAt: now + pace)
            recordDiag(now: now, perms: permissions, stepID: stepInfo.stepID, units: stepInfo.units, latencyMs: latencyMs, dy: dy, stop: nil)
            return [.scheduleTick(afterSeconds: pace)]

        case .noMotion:
            recordDiag(now: now, perms: permissions, stepID: stepInfo.stepID, units: stepInfo.units, latencyMs: latencyMs, dy: 0, stop: nil)

            // Never declare bottom without prior verified positive progress!
            if !hasVerifiedPositiveProgress {
                if target.isAtAXBottom == true {
                    return pause(reason: .alreadyAtBottom, now: now, perms: permissions, allowCursorRestore: true)
                }
                return pause(reason: .noResponseFromTarget, now: now, perms: permissions, allowCursorRestore: true)
            }

            // Already had positive progress -> enter / advance checkingEnd (requires >= 2 smaller probes + >= 0.8s span).
            switch state {
            case .checkingEnd(let probesRemaining, let firstStallAt, let stableCount, _, _, _):
                let nextStable = stableCount + 1
                if probesRemaining == 0 && nextStable >= 3 && (now - firstStallAt) >= Self.endConfirmationMinSpanSeconds {
                    let reason: StopReason = (target.isAtAXBottom == true) ? .reachedBottomConfirmed : .noMoreContentTentative
                    return pause(reason: reason, now: now, perms: permissions, allowCursorRestore: true)
                }
                state = .checkingEnd(
                    probesRemaining: probesRemaining,
                    firstStallAt: firstStallAt,
                    stableNoGrowthCount: nextStable,
                    pendingStepID: nil,
                    pendingSentAt: nil,
                    freshRequested: false
                )
                return [.scheduleTick(afterSeconds: 0.22)]

            default:
                state = .checkingEnd(
                    probesRemaining: 2,
                    firstStallAt: now,
                    stableNoGrowthCount: 1,
                    pendingStepID: nil,
                    pendingSentAt: nil,
                    freshRequested: false
                )
                return [.scheduleTick(afterSeconds: 0.22)]
            }

        case .scrolledBack:
            return pause(reason: .reverseScrollDetected, now: now, perms: permissions, allowCursorRestore: false)

        case .ambiguous:
            return pause(reason: .ambiguousContent, now: now, perms: permissions, allowCursorRestore: true)

        case .needsSlowerScroll:
            return pause(reason: .needsSlowerScroll, now: now, perms: permissions, allowCursorRestore: true)

        case .reachedLimit:
            return pause(reason: .reachedLimit, now: now, perms: permissions, allowCursorRestore: true)

        case .invalidFrame, .dimensionMismatch:
            return pause(reason: .systemInterrupted, now: now, perms: permissions, allowCursorRestore: false)

        case .initialized:
            return []
        }
    }

    // MARK: - Internal Helpers

    private func checkUserDrift(target: TargetVerification) -> Bool {
        if target.pressedMouseButtons != 0 { return true }
        let dist = hypot(
            target.cursorPositionAppKit.x - anchorAppKitPoint.x,
            target.cursorPositionAppKit.y - anchorAppKitPoint.y
        )
        return dist > Self.maxCursorDriftPt
    }

    private mutating func handleWaitingTimeout(
        now: Double,
        sentAt: Double,
        freshRequested: Bool,
        isStitcherBusy: Bool,
        permissions: PermissionsSnapshot,
        nextFreshState: State
    ) -> [Effect] {
        let elapsed = now - sentAt
        if elapsed >= Self.noFrameTimeoutSeconds {
            let reason: StopReason = isStitcherBusy ? .processingTimeout : .noFramesReceived
            return pause(reason: reason, now: now, perms: permissions, allowCursorRestore: true)
        }
        if !freshRequested && elapsed >= Self.freshFrameRequestDelay {
            state = nextFreshState
            return [.requestFreshFrame, .scheduleTick(afterSeconds: 0.20)]
        }
        return [.scheduleTick(afterSeconds: 0.12)]
    }

    private mutating func issueNextScrollStep(
        now: Double,
        permissions: PermissionsSnapshot,
        isEndCheckProbe: Bool
    ) -> [Effect] {
        // Strict invariant: NEVER issue a second concurrent scroll step!
        precondition(outstandingStepID == nil, "AutoScrollStateMachine invariant violated: outstandingStepID != nil")

        postedStepCount += 1
        let stepID = UInt64(postedStepCount)
        outstandingStepID = stepID

        let units: Int
        let isLine = useLineUnitRetry
        if isLine {
            units = -1
        } else if isEndCheckProbe {
            units = -max(6, min(14, abs(lastRequestUnits) / 2))
        } else if let gain = observedGainPxPerUnit {
            let minOverlap = min(bodyHeightPx / 2, max(24, Int((Double(bodyHeightPx) * 0.12).rounded())))
            let limit = min(Int((Double(bodyHeightPx) * 0.85).rounded()), bodyHeightPx - minOverlap)
            let upper = min(180, Int(floor(0.35 * Double(limit))))
            guard upper >= 12 else {
                outstandingStepID = nil
                return pause(reason: .smallBodyRegion, now: now, perms: permissions)
            }
            let targetPx = max(12, min(upper, Int((0.16 * Double(bodyHeightPx)).rounded())))
            let rawUnits = max(4, min(96, Int((Double(targetPx) / max(0.2, gain)).rounded())))
            // Cap step increase to <= 25% over previous step
            let prevMag = max(8, abs(lastRequestUnits))
            let cappedMag = min(rawUnits, Int(ceil(Double(prevMag) * 1.25)))
            units = -max(4, min(96, cappedMag))
        } else {
            units = Self.initialProbeUnits
        }

        lastRequestUnits = units

        if isEndCheckProbe, case .checkingEnd(let rem, let firstAt, let stable, _, _, _) = state {
            state = .checkingEnd(
                probesRemaining: max(0, rem - 1),
                firstStallAt: firstAt,
                stableNoGrowthCount: stable,
                pendingStepID: stepID,
                pendingSentAt: now,
                freshRequested: false
            )
        } else if !hasVerifiedPositiveProgress {
            state = .probing(stepID: stepID, sentAt: now, requestUnits: units)
        } else {
            state = .waitingForFrame(stepID: stepID, sentAt: now, requestUnits: units, freshRequested: false)
        }

        recordDiag(now: now, perms: permissions, stepID: stepID, units: units, latencyMs: nil, dy: nil, stop: nil)
        return [
            .postScrollWheel(stepID: stepID, units: units, isLineUnit: isLine, locationCG: anchorCGPoint),
            .scheduleTick(afterSeconds: 0.12)
        ]
    }

    private func computePacingIntervalSeconds() -> Double {
        guard !latencySamplesMs.isEmpty else { return Self.minStepIntervalSeconds }
        let sorted = latencySamplesMs.sorted()
        let p90Idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.90))
        let p90Seconds = sorted[p90Idx] / 1000.0
        return max(Self.minStepIntervalSeconds, min(0.50, p90Seconds + 0.020))
    }

    private mutating func pause(
        reason: StopReason,
        now: Double,
        perms: PermissionsSnapshot?,
        allowCursorRestore: Bool = false
    ) -> [Effect] {
        outstandingStepID = nil
        state = .paused(reason)
        recordDiag(now: now, perms: perms, stepID: 0, units: 0, latencyMs: nil, dy: nil, stop: reason)
        var effects: [Effect] = []
        if allowCursorRestore, let orig = originalCursorAppKitPoint {
            effects.append(.restoreCursor(orig))
        }
        effects.append(.notifyStopped(reason))
        return effects
    }

    private mutating func recordDiag(
        now: Double,
        perms: PermissionsSnapshot?,
        stepID: UInt64,
        units: Int,
        latencyMs: Double?,
        dy: Int?,
        stop: StopReason?
    ) {
        let tag: String
        switch state {
        case .preparing: tag = "preparing"
        case .readyManual: tag = "readyManual"
        case .authorizing: tag = "authorizing"
        case .settling: tag = "settling"
        case .probing: tag = "probing"
        case .waitingForFrame: tag = "waitingForFrame"
        case .advancing: tag = "advancing"
        case .checkingEnd: tag = "checkingEnd"
        case .paused: tag = "paused"
        case .finishing: tag = "finishing"
        }
        let entry = DiagnosticEntry(
            relativeSeconds: max(0, now - sessionStartTime),
            sessionToken: sessionID,
            stateTag: tag,
            axGranted: perms?.accessibilityGranted ?? false,
            postGranted: perms?.postEventGranted ?? false,
            stepID: stepID,
            requestUnits: units,
            frameLatencyMs: latencyMs,
            deltaY: dy,
            stopReason: stop
        )
        diagnosticBuffer.append(entry)
        if diagnosticBuffer.count > Self.maxDiagnosticEntries {
            diagnosticBuffer.removeFirst()
        }
    }
}
