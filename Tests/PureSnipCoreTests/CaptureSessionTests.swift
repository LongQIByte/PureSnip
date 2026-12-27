import Testing
@testable import PureSnipCore

@Suite("CaptureSessionCoordinator Concurrency & Isolation Tests")
struct CaptureSessionTests {
    @Test("Stale callbacks from cancelled Session A cannot mutate or close Session B")
    func testCrossSessionIsolation() {
        var coord = CaptureSessionCoordinator()
        #expect(coord.isIdle)

        let sessionA = coord.beginPreparing(directScrollMode: false)!
        #expect(coord.isPreparing)
        #expect(coord.isCurrent(sessionID: sessionA))

        // Cancel Session A while preparing -> begin Session B
        #expect(coord.cancel(reason: .userRequested) == sessionA)
        #expect(coord.isIdle)

        let sessionB = coord.beginPreparing(directScrollMode: true)!
        #expect(sessionB != sessionA)

        // Late async completion from Session A is rejected cleanly!
        #expect(coord.enterSelecting(sessionID: sessionA) == nil)
        #expect(coord.enterScrolling(sessionID: sessionA) == nil)
        #expect(coord.isPreparing)
        #expect(coord.activeSessionID == sessionB)

        // Session B advances cleanly into selecting -> scrolling
        let revB1 = coord.enterSelecting(sessionID: sessionB)!
        #expect(coord.isCurrent(sessionID: sessionB, editRevision: revB1))
        let revB2 = coord.enterScrolling(sessionID: sessionB)!
        #expect(revB2 > revB1)

        // Stale revision from earlier Session B step is rejected
        #expect(!coord.isCurrent(sessionID: sessionB, editRevision: revB1))
        #expect(coord.beginFinalizing(sessionID: sessionA, editRevision: 1) == false)
        #expect(coord.beginFinalizing(sessionID: sessionB, editRevision: revB1) == false)
    }

    @Test("Double-copy / Enter race commits at most once; failed export preserves session for retry")
    func testSingleCommitGuardAndRetryPreservation() {
        var coord = CaptureSessionCoordinator()
        let sid = coord.beginPreparing(directScrollMode: false)!
        let rev1 = coord.enterSelecting(sessionID: sid)!

        // First copy acquires finalizing lock; second simultaneous copy/Enter is rejected!
        #expect(coord.beginFinalizing(sessionID: sid, editRevision: rev1) == true)
        #expect(coord.beginFinalizing(sessionID: sid, editRevision: rev1) == false)
        #expect(coord.isFinalizing)

        // Suppose disk save fails -> revert back to interactive state with bumped revision!
        #expect(coord.revertFinalizingForRetry(sessionID: sid, editRevision: rev1) == true)
        #expect(coord.isSelecting)
        let rev2 = coord.currentEditRevision!
        #expect(rev2 > rev1)
        // Old revision cannot complete anymore
        #expect(coord.completeFinalizingSuccess(sessionID: sid, editRevision: rev1) == false)

        // User retries and succeeds -> commits exactly once and transitions to idle
        #expect(coord.beginFinalizing(sessionID: sid, editRevision: rev2) == true)
        #expect(coord.completeFinalizingSuccess(sessionID: sid, editRevision: rev2) == true)
        #expect(coord.isIdle)
        #expect(coord.commitCountForCurrentSession == 1)
    }
}
