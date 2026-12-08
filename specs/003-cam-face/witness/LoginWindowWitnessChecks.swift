@main
struct LoginWindowWitnessChecks {
    static func main() {
        func event(_ kind: LoginWindowEvent.Kind, _ time: UInt64, _ sequence: UInt64?,
                   user: String = "fixture", session: UInt32 = 42) -> LoginWindowEvent {
            LoginWindowEvent(kind: kind, username: user, graphicalSession: session,
                             occurredAt: time, globalSequence: sequence)
        }
        let lock = event(.lock, 100, 51)
        let unlock = event(.unlock, 110, 52)
        var count = 0
        func check(_ name: String, _ events: [LoginWindowEvent],
                   expect: LoginWindowWitness = .unverified,
                   coverage: LoginWindowWitness.Coverage = .verified(from: 100, through: 120),
                   user: String = "fixture", session: UInt32 = 42,
                   trial: LoginWindowWitness.Trial = .observationOnly) {
            let result = LoginWindowWitness.assess(events, expectedUsername: user, expectedSession: session,
                                                   start: 100, expiry: 120, coverage: coverage, trial: trial)
            precondition(result == expect, "Fixture failed: \(name)")
            count += 1
        }
        check("intended session transitions once", [lock, unlock], expect: .sameSessionLockThenUnlock)
        check("no events", [])
        check("lock without unlock", [lock])
        check("unlock without lock", [unlock])
        check("reversed event types", [unlock, lock])
        check("another user's unlock", [lock, event(.unlock, 110, 52, user: "other")])
        check("same account, different graphical session", [lock, event(.unlock, 110, 52, session: 43)])
        check("internally consistent pair is not proof of intended session", [lock, unlock], session: 43)
        check("internally consistent pair is not proof of intended account", [lock, unlock], user: "other")
        check("duplicate lock", [lock, event(.lock, 110, 52)])
        check("intervening native event", [lock, event(.other, 109, 52), event(.unlock, 110, 53)])
        check("capture ended with unaccounted stream failure", [lock, unlock], coverage: .unverified)
        check("missing sequence evidence", [lock, event(.unlock, 110, nil)])
        check("sequence gap", [lock, event(.unlock, 110, 53)])
        check("duplicate sequence", [lock, event(.unlock, 110, 51)])
        check("sequence wrap", [event(.lock, 100, .max), event(.unlock, 110, 0)])
        check("equal timestamps", [lock, event(.unlock, 100, 52)])
        check("before admission", [event(.lock, 99, 51), unlock])
        check("expiry is exclusive", [lock, event(.unlock, 120, 52)])
        check("trailing lock invalidates observation", [lock, unlock, event(.lock, 111, 53)])
        check("empty account anchor", [event(.lock, 100, 51, user: ""), event(.unlock, 110, 52, user: "")], user: "")
        let composed = "\u{e9}"
        let decomposed = "e\u{301}"
        check("account token must match exact bytes", [event(.lock, 100, 51, user: composed),
                                                       event(.unlock, 110, 52, user: decomposed)], user: composed)
        let candidate = LoginWindowWitness.Trial.candidate(submittedAt: 105)
        check("candidate ordering", [lock, unlock], expect: .sameSessionUnlockAfterSubmission, trial: candidate)
        check("unknown submission time", [lock, unlock], trial: .candidate(submittedAt: nil))
        check("submission before lock", [lock, unlock], trial: .candidate(submittedAt: 99))
        check("submission at lock", [lock, unlock], trial: .candidate(submittedAt: 100))
        check("submission at unlock", [lock, unlock], trial: .candidate(submittedAt: 110))
        check("unlock before submission", [lock, unlock], trial: .candidate(submittedAt: 111))
        check("ordered but wrong session", [lock, unlock], session: 43, trial: candidate)
        check("ordered but incomplete capture", [lock, unlock], coverage: .unverified, trial: candidate)
        check("ordered but no unlock", [lock], trial: candidate)
        let control = LoginWindowWitness.Trial.expectNoUnlock
        check("complete negative control", [lock], expect: .noUnlockObservedThroughExpiry, trial: control)
        check("unexpected unlock in negative control", [lock, unlock], expect: .unexpectedSameSessionUnlock,
              trial: control)
        check("missing lock does not pass control", [], trial: control)
        check("unknown tail does not pass control", [lock], coverage: .unverified, trial: control)
        check("observation stops one tick too early", [lock], coverage: .verified(from: 100, through: 119),
              trial: control)
        check("late start cannot validate an otherwise complete pair", [event(.lock, 102, 51), unlock],
              coverage: .verified(from: 101, through: 120), trial: candidate)
        check("coverage can extend beyond the window", [lock], expect: .noUnlockObservedThroughExpiry,
              coverage: .verified(from: 99, through: 121), trial: control)
        check("wrong session does not pass control", [lock], session: 43, trial: control)
        check("missing sequence does not pass control", [event(.lock, 100, nil)], trial: control)
        check("lock at expiry does not pass control", [event(.lock, 120, 51)], trial: control)
        check("extra lock does not pass control", [lock, event(.lock, 110, 52)], trial: control)
        print("LoginWindow witness: \(count) offline fixtures passed; no native event subscription")
    }
}
