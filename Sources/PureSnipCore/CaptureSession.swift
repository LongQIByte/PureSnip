import Foundation

/// Unified single-session lifecycle state machine with monotonic `sessionID` and `editRevision`
/// gating every async capture, stream frame, undo, reset, compose, and export callback.
public struct CaptureSessionCoordinator: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case preparing(sessionID: UInt64, directScrollMode: Bool)
        case selecting(sessionID: UInt64, editRevision: UInt64)
        case scrolling(sessionID: UInt64, editRevision: UInt64)
        case finalizing(sessionID: UInt64, editRevision: UInt64, returnToScrolling: Bool)
    }

    public enum CancelReason: String, Sendable, Equatable {
        case userRequested
        case hotkeyToggle
        case appDeactivated
        case activeSpaceChanged
        case displayParametersChanged
        case sessionResignedActive
        case screenSlept
        case systemStoppedStream
        case permissionRevoked
        case prepareFailed
        case terminate
    }

    public private(set) var phase: Phase = .idle
    public private(set) var lastSessionID: UInt64 = 0
    public private(set) var commitCountForCurrentSession: Int = 0
    public private(set) var lastCancelReason: CancelReason?

    public init() {}

    public var activeSessionID: UInt64? {
        switch phase {
        case .idle:
            return nil
        case .preparing(let sid, _),
             .selecting(let sid, _),
             .scrolling(let sid, _),
             .finalizing(let sid, _, _):
            return sid
        }
    }

    public var currentEditRevision: UInt64? {
        switch phase {
        case .idle, .preparing:
            return nil
        case .selecting(_, let rev),
             .scrolling(_, let rev),
             .finalizing(_, let rev, _):
            return rev
        }
    }

    public var isIdle: Bool {
        if case .idle = phase { return true }
        return false
    }

    public var isPreparing: Bool {
        if case .preparing = phase { return true }
        return false
    }

    public var isSelecting: Bool {
        if case .selecting = phase { return true }
        return false
    }

    public var isScrolling: Bool {
        if case .scrolling = phase { return true }
        return false
    }

    public var isFinalizing: Bool {
        if case .finalizing = phase { return true }
        return false
    }

    /// Begins a new capture preparation session. Only succeeds from `.idle`.
    @discardableResult
    public mutating func beginPreparing(directScrollMode: Bool) -> UInt64? {
        guard case .idle = phase else { return nil }
        lastSessionID &+= 1
        if lastSessionID == 0 { lastSessionID = 1 }
        commitCountForCurrentSession = 0
        lastCancelReason = nil
        phase = .preparing(sessionID: lastSessionID, directScrollMode: directScrollMode)
        return lastSessionID
    }

    /// Transitions from `.preparing` to `.selecting` ONLY if `sessionID` still matches.
    @discardableResult
    public mutating func enterSelecting(sessionID: UInt64) -> UInt64? {
        guard case .preparing(let activeID, _) = phase, activeID == sessionID else {
            return nil
        }
        phase = .selecting(sessionID: activeID, editRevision: 1)
        return 1
    }

    /// Transitions from `.selecting` (or `.preparing` for direct tests) to `.scrolling` ONLY if `sessionID` matches.
    @discardableResult
    public mutating func enterScrolling(sessionID: UInt64) -> UInt64? {
        switch phase {
        case .selecting(let activeID, let rev) where activeID == sessionID:
            let nextRev = rev &+ 1
            phase = .scrolling(sessionID: activeID, editRevision: nextRev)
            return nextRev
        case .preparing(let activeID, _) where activeID == sessionID:
            phase = .scrolling(sessionID: activeID, editRevision: 1)
            return 1
        default:
            return nil
        }
    }

    /// Bumps `editRevision` on any state-mutating edit (undo, reset, annotation change, shadow toggle)
    /// so in-flight async operations targeting an older revision are cleanly discarded.
    @discardableResult
    public mutating func bumpEditRevision(sessionID: UInt64) -> UInt64? {
        switch phase {
        case .selecting(let activeID, let rev) where activeID == sessionID:
            let next = rev &+ 1
            phase = .selecting(sessionID: activeID, editRevision: next)
            return next
        case .scrolling(let activeID, let rev) where activeID == sessionID:
            let next = rev &+ 1
            phase = .scrolling(sessionID: activeID, editRevision: next)
            return next
        default:
            return nil
        }
    }

    /// Enters `.finalizing` strictly ONCE per export attempt, preventing double-copy / Enter+Click races.
    @discardableResult
    public mutating func beginFinalizing(sessionID: UInt64, editRevision: UInt64) -> Bool {
        switch phase {
        case .selecting(let activeID, let rev) where activeID == sessionID && rev == editRevision:
            phase = .finalizing(sessionID: activeID, editRevision: rev, returnToScrolling: false)
            return true
        case .scrolling(let activeID, let rev) where activeID == sessionID && rev == editRevision:
            phase = .finalizing(sessionID: activeID, editRevision: rev, returnToScrolling: true)
            return true
        default:
            return false
        }
    }

    /// Commits a finalized export exactly once and returns to `.idle`.
    @discardableResult
    public mutating func completeFinalizingSuccess(sessionID: UInt64, editRevision: UInt64) -> Bool {
        guard case .finalizing(let activeID, let rev, _) = phase,
              activeID == sessionID, rev == editRevision else {
            return false
        }
        commitCountForCurrentSession += 1
        phase = .idle
        return true
    }

    /// On export/encode/save failure, returns cleanly to interactive state so the user NEVER loses their work and can retry.
    @discardableResult
    public mutating func revertFinalizingForRetry(sessionID: UInt64, editRevision: UInt64) -> Bool {
        guard case .finalizing(let activeID, let rev, let wasScrolling) = phase,
              activeID == sessionID, rev == editRevision else {
            return false
        }
        let nextRev = rev &+ 1
        phase = wasScrolling
            ? .scrolling(sessionID: activeID, editRevision: nextRev)
            : .selecting(sessionID: activeID, editRevision: nextRev)
        return true
    }

    /// Immediately cancels the active session (if any), invalidating all pending callbacks for that session.
    @discardableResult
    public mutating func cancel(reason: CancelReason) -> UInt64? {
        guard let sid = activeSessionID else { return nil }
        lastCancelReason = reason
        phase = .idle
        return sid
    }

    /// Validates whether an async callback belongs to the active session.
    public func isCurrent(sessionID: UInt64) -> Bool {
        activeSessionID == sessionID
    }

    /// Validates whether an async callback belongs to both the active session and exact edit revision.
    public func isCurrent(sessionID: UInt64, editRevision: UInt64) -> Bool {
        activeSessionID == sessionID && currentEditRevision == editRevision
    }
}
