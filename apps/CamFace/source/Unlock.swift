import AppKit
import Carbon
import ApplicationServices
import Darwin
import IOKit
import OpenDirectory
import Security

// cam-face unlock path on the owner's Mac (owner decision 2026-12-07):
// lock → camera recognition → preflight → read the login password from the Keychain → type it with
// HID key events → observe the unlock. Not hardware-bound: posted key events reach whatever has
// keyboard focus and are not bound to the account, graphical session or lock episode at the receiver.

// MARK: - Session snapshot

struct SessionSnapshot: Equatable, Sendable {
    let uid: uid_t
    let audit: Int
    let onConsole: Bool
    let locked: Bool

    func sameOwner(as other: SessionSnapshot) -> Bool {
        uid == other.uid && audit == other.audit && onConsole && other.onConsole
    }

    // shortcut: CGSSessionScreenIsLocked and the audit ID are undocumented hints, not a qualified
    // lock-episode/graphical-session binding (review 67); replace once a supported issuer exists.
    static func current() -> SessionSnapshot? {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
              let uid = (dict[kCGSessionUserIDKey] as? NSNumber)?.uint32Value, uid == getuid(),
              let console = dict[kCGSessionOnConsoleKey] as? Bool else { return nil }
        return SessionSnapshot(uid: uid, audit: (dict["kCGSSessionAuditIDKey"] as? NSNumber)?.intValue ?? -1,
                               onConsole: console, locked: dict["CGSSessionScreenIsLocked"] as? Bool ?? false)
    }
}

// MARK: - Episode policy

struct EpisodePolicy {
    enum State: String, Sendable {
        case idle, refused, recognizing, ready, mismatch, unavailable, expired, cancelled, submitting
        case unlockObserved = "unlock-observed", unlockNotObserved = "unlock-not-observed"
    }
    /// Recognition time plus about 3 s for preflight and typing; set from the scan-time setting.
    var window: UInt64 = 15_000_000_000

    private(set) var episode: UInt64 = 0
    private(set) var state = State.idle
    private var session: SessionSnapshot?
    private var deadline: UInt64 = 0
    private var candidateUsed = false

    /// Every lock (or wake while locked) opens a new episode; an older result can never act on it.
    mutating func lock(now: UInt64, session snapshot: SessionSnapshot?, armed: Bool) -> UInt64? {
        episode += 1
        candidateUsed = false
        guard armed, let snapshot, snapshot.locked, snapshot.onConsole else {
            session = nil; state = .refused; return nil
        }
        session = snapshot; deadline = now + window; state = .recognizing
        return episode
    }

    mutating func recognized(_ match: Bool, episode id: UInt64, now: UInt64) -> Bool {
        guard id == episode, state == .recognizing else { return false }
        guard now <= deadline else { state = .expired; return false }
        state = match ? .ready : .mismatch
        return match
    }

    mutating func unavailable(episode id: UInt64) {
        if id == episode, state == .recognizing { state = .unavailable }
    }

    /// Last check before the secret is read. Consumes the episode's only submission candidate.
    mutating func preflight(episode id: UInt64, now: UInt64, current: SessionSnapshot?) -> Bool {
        guard id == episode, state == .ready, !candidateUsed else { return false }
        guard now <= deadline else { state = .expired; return false }
        guard let current, let session, current.locked, current.sameOwner(as: session) else {
            state = .refused; return false
        }
        candidateUsed = true; state = .submitting
        return true
    }

    mutating func unlocked() {
        switch state {
        case .submitting: state = .unlockObserved
        case .recognizing, .ready: state = .cancelled
        default: break
        }
    }

    mutating func submissionTimedOut(episode id: UInt64) {
        if id == episode, state == .submitting { state = .unlockNotObserved }
    }

    mutating func cancel() {
        if state == .recognizing || state == .ready { state = .cancelled }
    }

    var active: Bool { state == .recognizing || state == .ready || state == .submitting }
}

// MARK: - Safety guard (owner-selected limits)

/// After 3 mismatching episodes, after a restart, or when a typed password did not unlock, face
/// unlock pauses until the owner unlocks once with the password.
struct UnlockGuard: Equatable, Sendable, Codable {
    enum Pause: String, Sendable, Codable { case failures, restart, submissionFailed = "submission_failed" }
    static let maximumFailures = 3
    private(set) var failures = 0
    private(set) var paused: Pause?

    mutating func mismatch() { failures += 1; if failures >= Self.maximumFailures { paused = .failures } }
    mutating func restarted() { paused = .restart }
    mutating func submissionFailed() { paused = .submissionFailed }
    mutating func faceUnlocked() { failures = 0 }
    mutating func manualUnlock() { failures = 0; paused = nil }
}

/// Boot time from the kernel; a change since the last run means the Mac restarted.
/// kern.boottime shifts slightly when the wall clock is corrected, so compare with a tolerance.
func bootTime() -> Int? {
    var value = timeval(), size = MemoryLayout<timeval>.size
    guard sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0 else { return nil }
    return value.tv_sec
}

func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

// MARK: - Keychain

/// Login-Keychain items, reached only through the bundled CamFaceVault helper (apps/CamFace/vault). The
/// helper's binary never changes between app builds, so the keychain's per-cdhash "Always Allow" survives
/// rebuilds of the app without a Team ID.
struct SecretStore: Sendable {
    static let password = SecretStore(account: "login-password")
    static let gallery = SecretStore(account: "face-gallery")
    let account: String

    func exists() -> Bool { call("exists").status == errSecSuccess }
    func save(_ data: Data) -> Bool { !data.isEmpty && call("save", input: data).status == errSecSuccess }
    func remove() { _ = call("delete") }

    /// `interactive: false` (the Lock Screen path) fails fast: nobody can answer an access dialog there.
    func read(interactive: Bool = false) -> (data: Data?, status: OSStatus) {
        let result = call(interactive ? "read" : "read-quiet")
        return (result.status == errSecSuccess && !result.data.isEmpty ? result.data : nil, result.status)
    }

    private func call(_ command: String, input: Data? = nil) -> (data: Data, status: OSStatus) {
        let vault = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CamFaceVault")
        guard FileManager.default.isExecutableFile(atPath: vault.path) else { return (Data(), errSecNotAvailable) }
        let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = vault
        process.arguments = [command, account]
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
        do { try process.run() } catch { return (Data(), errSecNotAvailable) }
        if let input { stdin.fileHandleForWriting.write(input) }
        try? stdin.fileHandleForWriting.close()
        // Drain stdout before waiting: the gallery is larger than a pipe buffer.
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let status = message.split(separator: "\n").last.flatMap { OSStatus($0) } ?? errSecInternalError
        return (data, process.terminationStatus == 0 ? status : (status == errSecSuccess ? errSecInternalError : status))
    }
}

/// Gallery bytes: UInt32 count, UInt32 dimension, then little-endian Float32 values.
enum GalleryCodec {
    static func encode(_ gallery: [[Float]]) -> Data {
        guard let dimension = gallery.first?.count else { return Data() }
        var data = Data()
        for value in [UInt32(gallery.count), UInt32(dimension)] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        for vector in gallery { for f in vector { withUnsafeBytes(of: f.bitPattern.littleEndian) { data.append(contentsOf: $0) } } }
        return data
    }

    static func decode(_ data: Data) -> [[Float]]? {
        let bytes = [UInt8](data)
        func word(_ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[i + $1]) << (8*UInt32($1)) } }
        guard bytes.count >= 8 else { return nil }
        let count = Int(word(0)), dimension = Int(word(4))
        guard (1...64).contains(count), dimension == 512, bytes.count == 8 + count*dimension*4 else { return nil }
        let gallery = (0..<count).map { v in (0..<dimension).map { Float(bitPattern: word(8 + (v*dimension + $0)*4)) } }
        return gallery.allSatisfy { $0.allSatisfy(\.isFinite) } ? gallery : nil
    }
}

/// Checks the password against this user's local account record before it is stored, so a typo is
/// never typed at the lock screen.
enum PasswordCheck {
    static func verify(_ password: String) -> Bool {
        guard !password.isEmpty,
              let node = try? ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication)),
              let record = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
        else { return false }
        return (try? record.verifyPassword(password)) != nil
    }
}

// MARK: - Delivery

enum KeyDelivery {
    enum Outcome: Equatable, Sendable {
        case sent, refused(String, at: Int)
        var log: String {
            switch self {
            case .sent: "sent"
            case .refused(let reason, let at): "refused=\(reason) at_key=\(at)"
            }
        }
    }
    /// Secure Input comes on only once the Lock Screen password field is up. A mouse move wakes the Lock Screen
    /// without raising that field (owner trials 2026-12-07 and 2026-12-08: a match, then `secure_input_off`), so the
    /// first key taps Shift once, the same as the owner would, then waits up to 60 × 50 ms for Secure Input and for
    /// a pause in the owner's own typing.
    static let secureInputWaits = 60
    static let firstKeyWaits: Set<String> = ["secure_input_off", "owner_typing"]
    /// The owner pressed a key this recently: they are typing the password themselves.
    static let typingPause = 0.5
    struct Key: Equatable, Sendable { var code: CGKeyCode; var unit: UniChar?; var command = false }

    static var trusted: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }

    /// Command-A (replaces whatever the wake keypress typed; with Command held nothing is typed if the
    /// field ignores it), the password, then Return.
    static func keys(_ text: String) -> [Key] {
        [Key(code: 0, unit: nil, command: true)] + text.utf16.map { Key(code: 0, unit: $0) } + [Key(code: 36, unit: nil)]
    }

    /// Re-checks `allowed` before every key, so a manual unlock (Touch ID, typed password) or a focus
    /// change mid-way stops delivery before the rest of the password and Return go elsewhere.
    /// `nudge` (a lone Shift tap) runs at most once, only before the first key and only while Secure Input is off.
    static func deliver(_ keys: [Key], allowed: () -> String?, pause: () -> Void = { usleep(50_000) },
                        nudge: () -> Void = {}, press: (Key) -> Bool) -> Outcome {
        for (index, key) in keys.enumerated() {
            var reason = allowed(), waits = index == 0 ? secureInputWaits : 0
            if index == 0, reason == "secure_input_off" { nudge() }
            while let wait = reason, firstKeyWaits.contains(wait), waits > 0 { pause(); waits -= 1; reason = allowed() }
            if let reason { return .refused(reason, at: index) }
            guard press(key) else { return .refused("event_failed", at: index) }
        }
        return .sent
    }

    // shortcut: global HID key events still reach whatever has focus between a check and its key (one
    // key, about 30 ms). Swift String/Data copies are not zeroized.
    /// Also returns whether Shift was tapped to raise the password field, for the log.
    static func type(_ secret: Data, allowed: () -> String?) -> (outcome: Outcome, nudged: Bool) {
        guard trusted else { return (.refused("not_trusted", at: 0), false) }
        guard let text = String(data: secret, encoding: .utf8) else { return (.refused("not_utf8", at: 0), false) }
        let source = CGEventSource(stateID: .hidSystemState)
        var nudged = false
        // Shift types nothing wherever focus is; posted as flag changes, it does not count as the owner typing.
        let tapShift = {
            nudged = true
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: false) else { return }
            down.type = .flagsChanged; down.flags = .maskShift
            up.type = .flagsChanged; up.flags = []
            down.post(tap: .cghidEventTap); usleep(15_000)
            up.post(tap: .cghidEventTap)
        }
        // Only before the first key: the keys posted here reset the same timer.
        var started = false
        let check = {
            allowed() ?? (!started && CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < typingPause
                ? "owner_typing" : nil)
        }
        let outcome = deliver(keys(text), allowed: check, nudge: tapShift) { key in
            started = true
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: false) else { return false }
            let flags: CGEventFlags = key.command ? .maskCommand : []
            down.flags = flags; up.flags = flags
            if var unit = key.unit {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
            }
            down.post(tap: .cghidEventTap); usleep(15_000)
            up.post(tap: .cghidEventTap); usleep(15_000)
            return true
        }
        return (outcome, nudged)
    }

    /// Delivery is allowed only while the same owner session is still locked and Secure Input is on
    /// (loginwindow turns it on while its password field has focus).
    // shortcut: Secure Input is a system-wide flag any app can raise, so it is a hint, not proof that
    // the Lock Screen field has focus; together with the lock flag it narrows, not closes, that gap.
    static func lockScreenCheck(_ reference: SessionSnapshot) -> String? {
        guard let now = SessionSnapshot.current(), now.sameOwner(as: reference) else { return "session_changed" }
        guard now.locked else { return "not_locked" }
        return IsSecureEventInputEnabled() ? nil : "secure_input_off"
    }
}

/// Private trigger used by "Khóa màn hình để thử"; Control-Command-Q does the same.
func lockScreenNow() {
    typealias LockFn = @convention(c) () -> Int32
    guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
          let symbol = dlsym(handle, "SACLockScreenImmediate") else { return }
    _ = unsafeBitCast(symbol, to: LockFn.self)()
}

/// Seconds since the last keyboard, mouse or trackpad input (IOHIDSystem HIDIdleTime).
func idleSeconds() -> Double? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? NSNumber else { return nil }
    return value.doubleValue/1e9
}
