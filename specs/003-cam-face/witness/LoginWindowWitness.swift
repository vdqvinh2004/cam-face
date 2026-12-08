// Offline evidence reducer. It does not subscribe to events or authorize an attempt.
struct LoginWindowEvent {
    enum Kind: Equatable { case lock, unlock, other }
    let kind: Kind
    let username: String
    let graphicalSession: UInt32
    let occurredAt: UInt64
    let globalSequence: UInt64?
}

enum LoginWindowWitness: Equatable {
    // Attested loss-free bounds from the independent collector, not elapsed wall time.
    enum Coverage {
        case unverified
        case verified(from: UInt64, through: UInt64)
    }

    enum Trial {
        case observationOnly
        // Nil means there is no trusted submission timestamp, not observation-only mode.
        case candidate(submittedAt: UInt64?)
        case expectNoUnlock
    }

    case sameSessionLockThenUnlock
    case sameSessionUnlockAfterSubmission
    case noUnlockObservedThroughExpiry
    case unexpectedSameSessionUnlock
    case unverified

    // The caller must bind the target independently and attest capture from one
    // independently observed source. The array must not be filtered or reordered.
    // Candidate ordering requires actual occurrence times from one monotonic clock;
    // delayed log delivery times cannot establish this ordering. Coverage must span
    // the whole interval [start, expiry), including the tail after the last event;
    // this cannot be inferred from a lock or a collector timeout.
    static func assess(
        _ events: [LoginWindowEvent],
        expectedUsername: String,
        expectedSession: UInt32,
        start: UInt64,
        expiry: UInt64,
        coverage: Coverage,
        trial: Trial
    ) -> Self {
        func matchesTargetInWindow(_ event: LoginWindowEvent) -> Bool {
            event.username.utf8.elementsEqual(expectedUsername.utf8) &&
                event.graphicalSession == expectedSession &&
                start <= event.occurredAt && event.occurredAt < expiry
        }

        guard case .verified(let from, let through) = coverage,
              from <= start, start < expiry, expiry <= through,
              (1...255).contains(expectedUsername.utf8.count), !expectedUsername.utf8.contains(0),
              let lock = events.first, lock.kind == .lock, matchesTargetInWindow(lock),
              let first = lock.globalSequence
        else { return .unverified }

        if case .expectNoUnlock = trial, events.count == 1 {
            return .noUnlockObservedThroughExpiry
        }
        guard events.count == 2 else { return .unverified }
        let unlock = events[1]
        guard unlock.kind == .unlock, matchesTargetInWindow(unlock),
              lock.occurredAt < unlock.occurredAt,
              let second = unlock.globalSequence, first < UInt64.max, second == first + 1
        else { return .unverified }
        switch trial {
        case .expectNoUnlock:
            return .unexpectedSameSessionUnlock
        case .observationOnly:
            return .sameSessionLockThenUnlock
        case .candidate(let submittedAt):
            guard let submittedAt, lock.occurredAt < submittedAt, submittedAt < unlock.occurredAt
            else { return .unverified }
            // Temporal order only. This does not show what caused the unlock.
            return .sameSessionUnlockAfterSubmission
        }
    }
}
