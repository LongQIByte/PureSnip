import CoreGraphics
import Testing
@testable import PureSnipCore

@Suite("AutoScrollStateMachine Closed-Loop Deterministic Tests")
struct AutoScrollEngineTests {
    private let grantedPerms = AutoScrollStateMachine.PermissionsSnapshot(accessibilityGranted: true, postEventGranted: true)
    private let anchorAK = CGPoint(x: 400, y: 500)
    private let anchorCG = CGPoint(x: 400, y: 400)

    private func validTarget(
        cursor: CGPoint = CGPoint(x: 400, y: 500),
        axBottom: Bool? = nil,
        occluded: Bool = false,
        valid: Bool = true,
        pressed: UInt32 = 0,
        mods: Bool = false
    ) -> AutoScrollStateMachine.TargetVerification {
        .init(
            isTargetValid: valid,
            isOccluded: occluded,
            isAtAXBottom: axBottom,
            cursorPositionAppKit: cursor,
            pressedMouseButtons: pressed,
            modifierKeysActive: mods
        )
    }

    private func settleToFirstStep(_ sm: inout AutoScrollStateMachine) -> (stepID: UInt64, sentAt: Double) {
        sm.markInitialFrameReady(widthPx: 800, heightPx: 600, frameID: 1, now: 0.0)
        let startEffects = sm.requestStart(
            now: 1.0,
            permissions: grantedPerms,
            escapeAvailable: true,
            anchorAppKit: anchorAK,
            anchorCG: anchorCG,
            originalCursorAppKit: CGPoint(x: 900, y: 500),
            target: validTarget()
        )
        #expect(startEffects.contains(.warpCursor(anchorCG)))
        _ = sm.handleWarpResult(succeeded: true, now: 1.01, permissions: grantedPerms)

        // Two stable samples over >= 0.10s
        _ = sm.handleTick(now: 1.05, permissions: grantedPerms, target: validTarget(), isStitcherBusy: false)
        let postEffects = sm.handleTick(now: 1.12, permissions: grantedPerms, target: validTarget(), isStitcherBusy: false)
        for eff in postEffects {
            if case .postScrollWheel(let sid, _, _, _) = eff {
                return (sid, 1.12)
            }
        }
        Issue.record("Expected first .postScrollWheel after settling")
        return (0, 1.12)
    }

    @Test("Zero frames NEVER report bottom — requests single fresh frame at 0.35s, pauses noFramesReceived at 1.20s")
    func testZeroFramesNeverReportBottom() {
        var sm = AutoScrollStateMachine(sessionID: 1, startTime: 0)
        let (stepID, sentAt) = settleToFirstStep(&sm)
        #expect(stepID == 1)
        #expect(sm.postedStepCount == 1)
        #expect(sm.outstandingStepID == 1)

        // At +0.20s: still waiting, ZERO extra scroll steps posted!
        let e1 = sm.handleTick(now: sentAt + 0.20, permissions: grantedPerms, target: validTarget(), isStitcherBusy: false)
        #expect(!e1.contains { if case .postScrollWheel = $0 { return true }; return false })
        #expect(sm.postedStepCount == 1)

        // At +0.40s (>0.35s): emits ONE .requestFreshFrame, still ZERO extra scroll steps!
        let e2 = sm.handleTick(now: sentAt + 0.40, permissions: grantedPerms, target: validTarget(), isStitcherBusy: false)
        #expect(e2.contains(.requestFreshFrame))
        #expect(sm.postedStepCount == 1)

        // At +1.25s (>1.20s): pauses with .noFramesReceived — NEVER .reachedBottomConfirmed or .noMoreContentTentative!
        let e3 = sm.handleTick(now: sentAt + 1.25, permissions: grantedPerms, target: validTarget(), isStitcherBusy: false)
        #expect(sm.state == .paused(.noFramesReceived))
        #expect(e3.contains(.notifyStopped(.noFramesReceived)))
        #expect(sm.postedStepCount == 1)
    }

    @Test("Busy stitcher reports processingTimeout rather than bottom or noFrames")
    func testBusyStitcherTimeout() {
        var sm = AutoScrollStateMachine(sessionID: 2, startTime: 0)
        let (_, sentAt) = settleToFirstStep(&sm)
        let effects = sm.handleTick(now: sentAt + 1.25, permissions: grantedPerms, target: validTarget(), isStitcherBusy: true)
        #expect(sm.state == .paused(.processingTimeout))
        #expect(effects.contains(.notifyStopped(.processingTimeout)))
    }

    @Test("Strict startup guards: no initial frame, missing PostEvent, unavailable Esc, small body, warp fail")
    func testStartupGuardsAndWarpFailure() {
        // 1. Before initial frame -> refuses cleanly
        var sm1 = AutoScrollStateMachine(sessionID: 3, startTime: 0)
        let eNoInit = sm1.requestStart(now: 1.0, permissions: grantedPerms, escapeAvailable: true, anchorAppKit: anchorAK, anchorCG: anchorCG, originalCursorAppKit: nil, target: validTarget())
        #expect(eNoInit.isEmpty)
        #expect(!sm1.isRunning)

        // 2. Missing PostEvent (even if AX is true!) -> enters authorizing & requests PostEvent
        sm1.markInitialFrameReady(widthPx: 600, heightPx: 500, frameID: 1, now: 1.1)
        let partialPerms = AutoScrollStateMachine.PermissionsSnapshot(accessibilityGranted: true, postEventGranted: false)
        let ePerm = sm1.requestStart(now: 1.2, permissions: partialPerms, escapeAvailable: true, anchorAppKit: anchorAK, anchorCG: anchorCG, originalCursorAppKit: nil, target: validTarget())
        #expect(sm1.state == .authorizing)
        #expect(ePerm.contains(.requestPermissions(accessibilityMissing: false, postEventMissing: true)))

        // 3. Escape hotkey unavailable -> refuses start
        let eEsc = sm1.requestStart(now: 1.3, permissions: grantedPerms, escapeAvailable: false, anchorAppKit: anchorAK, anchorCG: anchorCG, originalCursorAppKit: nil, target: validTarget())
        #expect(sm1.state == .paused(.escapeHotkeyUnavailable))
        #expect(eEsc.contains(.notifyStopped(.escapeHotkeyUnavailable)))

        // 4. Body too small (< 160px tall)
        var smSmall = AutoScrollStateMachine(sessionID: 4, startTime: 0)
        smSmall.markInitialFrameReady(widthPx: 300, heightPx: 120, frameID: 1, now: 0.1)
        _ = smSmall.requestStart(now: 0.2, permissions: grantedPerms, escapeAvailable: true, anchorAppKit: anchorAK, anchorCG: anchorCG, originalCursorAppKit: nil, target: validTarget())
        #expect(smSmall.state == .paused(.smallBodyRegion))

        // 5. Warp failure immediately pauses without ever posting a wheel event
        var smWarp = AutoScrollStateMachine(sessionID: 5, startTime: 0)
        smWarp.markInitialFrameReady(widthPx: 600, heightPx: 500, frameID: 1, now: 0.1)
        _ = smWarp.requestStart(now: 0.2, permissions: grantedPerms, escapeAvailable: true, anchorAppKit: anchorAK, anchorCG: anchorCG, originalCursorAppKit: nil, target: validTarget())
        let eWarpFail = smWarp.handleWarpResult(succeeded: false, now: 0.21, permissions: grantedPerms)
        #expect(smWarp.state == .paused(.cursorWarpFailed))
        #expect(eWarpFail.contains(.notifyStopped(.cursorWarpFailed)))
        #expect(smWarp.postedStepCount == 0)
    }

    @Test("User takeover (click, manual scroll, modifier, >8pt drift, Esc) pauses immediately with ZERO post-takeover events")
    func testUserTakeoverZeroPostEvents() {
        let interruptCases: [AutoScrollStateMachine.StopReason] = [
            .userMouseClicked, .userManualScroll, .userModifierKey, .userEscapeKey
        ]
        for reason in interruptCases {
            var sm = AutoScrollStateMachine(sessionID: 10, startTime: 0)
            let (_, sentAt) = settleToFirstStep(&sm)
            let countBefore = sm.postedStepCount
            let effects = sm.handleUserInterrupt(reason: reason, now: sentAt + 0.05)
            #expect(!sm.isRunning)
            #expect(sm.state == .paused(reason))
            #expect(effects.contains(.notifyStopped(reason)))
            // Subsequent ticks & late frames emit ZERO scroll events!
            let lateTick = sm.handleTick(now: sentAt + 0.5, permissions: grantedPerms, target: validTarget(), isStitcherBusy: false)
            let lateFrame = sm.handleFrameOutcome(.stitched(deltaY: 40, totalHeight: 640, segmentCount: 1, matchMAD: 0, matchNCC: 1), frameID: 2, frameTimestamp: sentAt + 0.08, now: sentAt + 0.1, permissions: grantedPerms, target: validTarget())
            #expect(lateTick.isEmpty)
            #expect(lateFrame.isEmpty)
            #expect(sm.postedStepCount == countBefore)
        }

        // Cursor drift > 8pt during waiting pauses with .userMouseMoved
        var smDrift = AutoScrollStateMachine(sessionID: 11, startTime: 0)
        let (_, sentAt) = settleToFirstStep(&smDrift)
        let movedTarget = validTarget(cursor: CGPoint(x: anchorAK.x + 12, y: anchorAK.y))
        _ = smDrift.handleTick(now: sentAt + 0.05, permissions: grantedPerms, target: movedTarget, isStitcherBusy: false)
        // First tick transitioned probing->waitingForFrame, second tick checks drift
        if smDrift.isRunning {
            _ = smDrift.handleTick(now: sentAt + 0.10, permissions: grantedPerms, target: movedTarget, isStitcherBusy: false)
        }
        #expect(smDrift.state == .paused(.userMouseMoved))
    }

    @Test("Closed-loop gain learning, reverse-scroll pause, initial no-response, and honest end-of-page confirmation")
    func testClosedLoopPacingAndHonestEndDetection() {
        // 1. No prior positive progress + noMotion -> .noResponseFromTarget (NEVER claims bottom!)
        var smNoResp = AutoScrollStateMachine(sessionID: 20, startTime: 0)
        let (_, sentAt0) = settleToFirstStep(&smNoResp)
        _ = smNoResp.handleFrameOutcome(.noMotion, frameID: 2, frameTimestamp: sentAt0 + 0.04, now: sentAt0 + 0.05, permissions: grantedPerms, target: validTarget(axBottom: nil))
        #expect(smNoResp.state == .paused(.noResponseFromTarget))

        // 2. Initial AX bottom -> .alreadyAtBottom immediately before even scrolling!
        var smAlreadyEnd = AutoScrollStateMachine(sessionID: 21, startTime: 0)
        smAlreadyEnd.markInitialFrameReady(widthPx: 800, heightPx: 600, frameID: 1, now: 0)
        _ = smAlreadyEnd.requestStart(now: 0.1, permissions: grantedPerms, escapeAvailable: true, anchorAppKit: anchorAK, anchorCG: anchorCG, originalCursorAppKit: nil, target: validTarget(axBottom: true))
        #expect(smAlreadyEnd.state == .paused(.alreadyAtBottom))
        #expect(smAlreadyEnd.postedStepCount == 0)

        // 3. Reverse scroll immediately pauses
        var smRev = AutoScrollStateMachine(sessionID: 22, startTime: 0)
        let (_, sentAtRev) = settleToFirstStep(&smRev)
        _ = smRev.handleFrameOutcome(.scrolledBack(deltaY: 20), frameID: 2, frameTimestamp: sentAtRev + 0.05, now: sentAtRev + 0.06, permissions: grantedPerms, target: validTarget())
        #expect(smRev.state == .paused(.reverseScrollDetected))

        // 4. Positive progress -> adaptive step -> checkingEnd with 2 probes over >=0.8s -> honest tentative vs AX bottom!
        for axConfirmed in [false, true] {
            var sm = AutoScrollStateMachine(sessionID: axConfirmed ? 24 : 23, startTime: 0)
            let (_, t1) = settleToFirstStep(&sm)

            // Frame predating sentAt MUST be ignored!
            let staleEffects = sm.handleFrameOutcome(.stitched(deltaY: 50, totalHeight: 650, segmentCount: 1, matchMAD: 0, matchNCC: 1), frameID: 2, frameTimestamp: t1 - 0.05, now: t1 + 0.01, permissions: grantedPerms, target: validTarget())
            #expect(staleEffects.isEmpty)
            #expect(sm.outstandingStepID == 1)

            // Valid post-send positive progress (+72 px)
            _ = sm.handleFrameOutcome(.stitched(deltaY: 72, totalHeight: 672, segmentCount: 1, matchMAD: 0, matchNCC: 1), frameID: 3, frameTimestamp: t1 + 0.04, now: t1 + 0.05, permissions: grantedPerms, target: validTarget())
            #expect(sm.hasVerifiedPositiveProgress)
            #expect(sm.observedGainPxPerUnit != nil)
            #expect(sm.outstandingStepID == nil)

            // Advance past min pacing -> posts step 2
            let eStep2 = sm.handleTick(now: t1 + 0.20, permissions: grantedPerms, target: validTarget(), isStitcherBusy: false)
            #expect(eStep2.contains { if case .postScrollWheel(let id, _, _, _) = $0 { return id == 2 }; return false })

            // Step 2 produces noMotion -> enters checkingEnd (probesRemaining=2)
            let stall0 = t1 + 0.25
            _ = sm.handleFrameOutcome(.noMotion, frameID: 4, frameTimestamp: stall0, now: stall0, permissions: grantedPerms, target: validTarget(axBottom: axConfirmed ? true : nil))
            #expect(sm.isRunning)

            // Probe 1 in checkingEnd
            _ = sm.handleTick(now: stall0 + 0.25, permissions: grantedPerms, target: validTarget(axBottom: axConfirmed ? true : nil), isStitcherBusy: false)
            _ = sm.handleFrameOutcome(.noMotion, frameID: 5, frameTimestamp: stall0 + 0.30, now: stall0 + 0.35, permissions: grantedPerms, target: validTarget(axBottom: axConfirmed ? true : nil))
            #expect(sm.isRunning)

            // Probe 2 in checkingEnd (>= 0.8s after stall0)
            _ = sm.handleTick(now: stall0 + 0.70, permissions: grantedPerms, target: validTarget(axBottom: axConfirmed ? true : nil), isStitcherBusy: false)
            _ = sm.handleFrameOutcome(.noMotion, frameID: 6, frameTimestamp: stall0 + 0.85, now: stall0 + 0.90, permissions: grantedPerms, target: validTarget(axBottom: axConfirmed ? true : nil))

            let expectedReason: AutoScrollStateMachine.StopReason = axConfirmed ? .reachedBottomConfirmed : .noMoreContentTentative
            #expect(sm.state == .paused(expectedReason))
        }
    }
}
