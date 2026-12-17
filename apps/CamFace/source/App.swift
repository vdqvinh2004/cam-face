import AVFoundation
import AppKit
import CamKit
import SwiftUI

// CamFace: unlocks the owner's own locked macOS session with the built-in camera (owner decision
// 2026-12-07: real Mac, main account, user-space app, basic anti-photo, failure limit, centre face).
// Not a hardware-bound unlock; see Unlock.swift and SECURITY.md.

@MainActor @Observable final class AppModel {
    struct Entry: Identifiable { let id: Int; let text: String }
    enum Activity { case idle, enrolling, testing, unlocking }

    private(set) var activity = Activity.idle
    private var gallery: [[Float]]?
    var enrolled: Bool { gallery != nil }
    private(set) var sampleCount = 0
    private(set) var message = ""
    // Live camera state, shown only while the camera runs.
    private(set) var session: SessionBox?
    private(set) var imageSize = CGSize(width: 16, height: 9)
    private(set) var boxes: [FaceBox] = []
    private(set) var marker: CGPoint?
    private(set) var covered: [Bool] = []
    private(set) var centerCount = 0
    private(set) var score: Float?

    private(set) var passwordSaved = SecretStore.password.exists()
    private(set) var passwordMessage: String?
    private(set) var trusted = KeyDelivery.trusted
    private(set) var camera = AVCaptureDevice.authorizationStatus(for: .video)
    let loginItem = CamLoginItem()
    private(set) var limits: UnlockGuard
    private(set) var episodeText = EpisodePolicy.State.idle.rawValue
    private(set) var locked = false
    private(set) var entries: [Entry] = []
    static let scanChoices = [5, 8, 12, 20, 30]
    /// Seconds the camera looks for the owner in one lock episode (owner setting).
    var scanSeconds: Int {
        didSet { UserDefaults.standard.set(scanSeconds, forKey: "scanSeconds") }
    }
    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "enabled")
            if !enabled { cancelEpisode("disabled") } else { updateActivityTimer() }
        }
    }

    /// The face model is in the app or installed and matches its pinned hashes (ModelStore).
    private(set) var modelReady = false
    private(set) var modelBusy = false
    private(set) var modelMessage: String?
    /// Settings › General › Show in menu bar. Off: no icon; opening CamFace again shows Settings.
    var showInMenuBar: Bool {
        didSet { UserDefaults.standard.set(showInMenuBar, forKey: "showInMenuBar") }
    }
    /// Settings › General › Language. System follows macOS.
    var language: CamLanguageChoice {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "language")
            CamLanguage.isVietnamese = CamLanguage.resolve(language)
        }
    }
    /// The update state, copied from `updates` by the menu bar's subscription. The Updates pane reads this: in the first
    /// Settings window after launch, its own subscription to the controller stopped redrawing, so a check stayed on
    /// "Checking…" (2026-12-09), while observed model properties kept updating.
    var updateSnapshot: UpdateSnapshot?
    @ObservationIgnored private(set) lazy var updates: UpdateController = {
        // The daily check is on unless the owner turned it off (owner choice 2026-12-09; CamKit's default is off).
        UserDefaults.standard.register(defaults: ["\(CamAppIdentity.camFace.assetPrefix)AutomaticUpdateChecks": true])
        let updates = UpdateController(identity: .camFace) { [weak self] in
            // Replacing the app while the camera runs would end a scan or an enrollment half way.
            UpdateSafety(installBlocker: (self?.busy ?? false) || (self?.policy.active ?? false) ? "cameraBusy" : nil)
        }
        updates.onInstallLaunched = { NSApp.terminate(nil) }
        return updates
    }()

    var cameraAllowed: Bool { camera == .authorized }
    var setupComplete: Bool { passwordSaved && enrolled && trusted && cameraAllowed && modelReady }
    var ready: Bool { enabled && setupComplete }
    var busy: Bool { activity != .idle }

    @ObservationIgnored private let faceCamera = FaceCamera(modelURL: { ModelStore.current() })
    @ObservationIgnored private var policy = EpisodePolicy()
    @ObservationIgnored private let hud = LockScreenHUD()
    @ObservationIgnored private var tokens: [NSObjectProtocol] = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var pendingWake: Task<Void, Never>?
    @ObservationIgnored private var enrollmentCancelled = false
    /// Opens Settings at a pane; set by the menu bar (`AppDelegate`).
    @ObservationIgnored var showSettings: (SettingsPane) -> Void = { _ in }
    @ObservationIgnored private var lockedAt: UInt64 = 0
    @ObservationIgnored private var lastEnd: UInt64 = 0
    /// One activity-started scan per lock or wake: after a failed scan the owner types the password, and
    /// those keys must not start another scan that could type over them.
    @ObservationIgnored private var activityArmed = false
    @ObservationIgnored private let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/cam-face.log")

    init() {
        let defaults = UserDefaults.standard
        let choice = defaults.string(forKey: "language").flatMap(CamLanguageChoice.init(rawValue:)) ?? .system
        language = choice
        CamLanguage.isVietnamese = CamLanguage.resolve(choice)
        enabled = defaults.bool(forKey: "enabled")
        showInMenuBar = defaults.object(forKey: "showInMenuBar") as? Bool ?? true
        let storedScan = defaults.integer(forKey: "scanSeconds")
        scanSeconds = Self.scanChoices.contains(storedScan) ? storedScan : 12
        limits = defaults.data(forKey: "guard").flatMap { try? JSONDecoder().decode(UnlockGuard.self, from: $0) } ?? UnlockGuard()
        // Interactive while the owner is at the desktop: after a rebuild the login keychain may ask once
        // here instead of silently failing later at the Lock Screen.
        let stored = SecretStore.gallery.read(interactive: true)
        let passwordAccess = passwordSaved ? SecretStore.password.read(interactive: true).status : errSecItemNotFound
        if let data = stored.data, let saved = GalleryCodec.decode(data) { gallery = saved; sampleCount = saved.count }
        message = enrolled ? tr("Your face is enrolled.") : tr("No face enrolled yet.")
        locked = SessionSnapshot.current()?.locked ?? false
        record("APP_READY pid=\(getpid()) enabled=\(enabled) enrolled=\(enrolled) samples=\(sampleCount) password=\(passwordSaved) trusted=\(trusted) camera=\(cameraAllowed) paused=\(limits.paused?.rawValue ?? "no") lock_badge=\(hud.aboveLockScreen) password_access=\(passwordAccess)")
        ModelStore.adoptBundled()
        // The model is not in the release zip: fetch it on the first launch (and the next one, if that failed).
        modelReady = ModelStore.current() != nil
        if !modelReady { downloadModel() }
        // After a restart the owner must unlock once with the password, like Touch ID.
        if let boot = bootTime() {
            if let previous = defaults.object(forKey: "boot") as? Int, abs(previous - boot) > 60 {
                updateGuard { $0.restarted() }
                record("RESTART_DETECTED paused=restart")
            }
            defaults.set(boot, forKey: "boot")
        }

        let distributed = DistributedNotificationCenter.default()
        tokens.append(distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.screenLocked() }
        })
        tokens.append(distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.screenUnlocked() }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        // Lid open / display wake shows the Lock Screen by itself: scan without waiting for a key.
        tokens.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.wake() }
        })
        tokens.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.cancelEpisode("display-sleep") }
        })
        tokens.append(workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.cancelEpisode("session-resigned") }
        })
        tokens.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.refresh() }
        })
    }

    private func updateActivityTimer() {
        let needed = locked && activityArmed && ready && limits.paused == nil && !policy.active && !busy
        guard needed else { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func refresh() {
        trusted = KeyDelivery.trusted
        camera = AVCaptureDevice.authorizationStatus(for: .video)
        loginItem.refresh()
        passwordSaved = SecretStore.password.exists()
        if !modelReady { modelReady = ModelStore.current() != nil }
        updates.refreshSafety()
        updateActivityTimer()
        // Keep the owner's choice: `ready` already waits for setup, and an update once briefly failed a check and
        // switched face unlock off for good (2026-12-11). Removing the face or password turns it off on purpose.
    }

    // MARK: Camera

    func requestCamera() {
        AVCaptureDevice.requestAccess(for: .video) { _ in Task { @MainActor in self.refresh() } }
    }

    private func run(_ mode: CameraMode, _ activity: Activity, seconds: Double,
                     finished: @escaping @MainActor @Sendable (CameraOutcome) -> Void) {
        self.activity = activity
        boxes = []; marker = nil; score = nil; covered = []; centerCount = 0
        let ready: @Sendable (SessionBox) -> Void = { box in
            Task { @MainActor in if self.activity != .idle { self.session = box } }
        }
        let report: @Sendable (FrameReport) -> Void = { report in
            Task { @MainActor in self.apply(report) }
        }
        let preview = activity != .unlocking
        let id = policy.episode
        let hint: @Sendable (ScanGuidance.Hint) -> Void = { hint in
            Task { @MainActor in
                guard self.locked, self.activity == .unlocking, self.policy.episode == id,
                      self.policy.state == .recognizing else { return }
                self.hud.show(.guidance(hint))
            }
        }
        updateActivityTimer()
        faceCamera.start(mode, seconds: seconds, ready: preview ? ready : nil, report: preview ? report : nil,
                         hint: preview ? nil : hint, finished: { outcome in
            Task { @MainActor in
                self.activity = .idle; self.session = nil; self.boxes = []; self.marker = nil
                finished(outcome)
                self.updateActivityTimer()
            }
        })
    }

    private func apply(_ report: FrameReport) {
        guard activity != .idle else { return }
        if activity != .unlocking { message = report.message }
        imageSize = report.imageSize
        boxes = report.boxes
        marker = report.marker
        if !report.covered.isEmpty { covered = report.covered; centerCount = report.centerCount }
        if report.score != nil { score = report.score }
    }

    func enroll() {
        guard !busy, cameraAllowed, !locked else { return }
        message = tr("Look straight at the camera…")
        enrollmentCancelled = false
        record("ENROLL_START")
        run(.enroll, .enrolling, seconds: 45) { [self] outcome in
            let candidate = enrollmentCancelled || locked ? nil : outcome.gallery
            let saved = candidate.map { SecretStore.gallery.save(GalleryCodec.encode($0)) } ?? false
            if saved, let new = candidate {
                gallery = new; sampleCount = new.count
                message = trf("Face enrolled (%lld samples, stored in the Keychain).", new.count)
            } else {
                message = candidate == nil ? tr("Enrollment stopped. Complete the ring to save a new face.")
                    : tr("The samples couldn’t be saved to the Keychain.")
            }
            record("ENROLL_END reason=\(outcome.reason) samples=\(outcome.gallery?.count ?? 0) ring=\(Int(outcome.coverage*100))% missing_directions=\(outcome.missingSectors) saved=\(saved) rejected=\(Self.counts(outcome.rejected))")
        }
    }

    /// Same rule as unlocking, including the liveness cue.
    func test() {
        guard !busy, cameraAllowed, let gallery else { return }
        record("TEST_START")
        run(.compare(gallery), .testing, seconds: 15) { [self] outcome in
            var parts = [outcome.decision == .match ? tr("Test: MATCH") : trf("Test: no match (%@)", outcome.decision.rawValue)]
            if let best = outcome.best { parts.append(trf("best score %@", String(format: "%.2f", best))) }
            if outcome.blink { parts.append(tr("blink seen")) }
            if outcome.headTurned { parts.append(tr("head turn seen")) }
            message = parts.joined(separator: ", ") + "."
            record("TEST_END \(Self.summary(outcome))")
        }
    }

    func stop() {
        if activity == .enrolling { enrollmentCancelled = true }
        faceCamera.stop("user_stop")
    }

    func forget() {
        guard !busy else { return }
        enabled = false
        SecretStore.gallery.remove()
        gallery = nil; sampleCount = 0; covered = []
        message = tr("The face samples were removed.")
        record("TEMPLATE_REMOVED")
    }

    // MARK: Password and permissions

    func savePassword(_ password: String) {
        // Checked against the account first so a typo is never typed at the lock screen.
        guard PasswordCheck.verify(password) else {
            passwordMessage = trf("That isn’t the password of the account %@.", NSUserName())
            record("PASSWORD_REJECTED"); return
        }
        cancelEpisode("password-changed")
        passwordSaved = SecretStore.password.save(Data(password.utf8)) && SecretStore.password.exists()
        passwordMessage = passwordSaved ? tr("Checked and saved in the Keychain.") : tr("It couldn’t be saved to the Keychain.")
        if passwordSaved, limits.paused == .submissionFailed { updateGuard { $0.manualUnlock() } }
        record(passwordSaved ? "PASSWORD_SAVED" : "PASSWORD_SAVE_FAILED")
    }

    func removePassword() {
        enabled = false
        SecretStore.password.remove()
        passwordSaved = SecretStore.password.exists()
        passwordMessage = nil
        record("PASSWORD_REMOVED")
    }

    func requestTrust() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        _ = CGRequestPostEventAccess()
        refresh()
    }

    func setLoginItem(_ on: Bool) {
        loginItem.set(on)
        if loginItem.state == .error { record("LOGIN_ITEM_FAILED") }
    }

    func lockNow() { lockScreenNow() }

    // MARK: Model

    func downloadModel() {
        guard !modelBusy else { return }
        modelBusy = true; modelMessage = tr("Downloading the face model (18 MB) from GitHub…")
        record("MODEL_DOWNLOAD_START")
        Task {
            let failure: String?
            do { try await ModelStore.downloadAndInstall(); failure = nil } catch {
                failure = (error as? ModelStore.Failure)?.rawValue ?? "modelDownloadFailed"
            }
            modelBusy = false
            modelReady = ModelStore.current() != nil
            modelMessage = modelReady ? tr("The face model is installed and checked.") : Self.modelFailureText(failure)
            updateActivityTimer()
            record("MODEL_DOWNLOAD_END ready=\(modelReady) failure=\(failure ?? "none")")
        }
    }

    func importModel(_ url: URL) {
        let failure: String?
        do { try ModelStore.install(from: url); failure = nil } catch {
            failure = (error as? ModelStore.Failure)?.rawValue ?? "modelMismatch"
        }
        modelReady = ModelStore.current() != nil
        modelMessage = modelReady ? tr("The face model is installed and checked.") : Self.modelFailureText(failure)
        record("MODEL_IMPORT ready=\(modelReady) failure=\(failure ?? "none")")
    }

    private static func modelFailureText(_ failure: String?) -> String {
        failure == "modelMismatch" ? tr("That file isn’t the expected face model, so nothing was installed.")
            : tr("The face model couldn’t be downloaded. Check the connection and try again, or choose the file yourself.")
    }

    // MARK: Lock episodes

    private func screenLocked() {
        locked = true; lockedAt = uptime(); activityArmed = true
        if activity == .enrolling { enrollmentCancelled = true }
        if activity == .enrolling || activity == .testing { faceCamera.stop("locked") }
        refresh()
        record("LOCKED ready=\(ready) paused=\(limits.paused?.rawValue ?? "no")")
    }

    /// Recognition starts on wake, or on keyboard/mouse activity at the lock screen, never on the lock
    /// itself: the owner is still in front of the camera when they lock and walk away.
    private func tick() {
        guard locked, activityArmed, ready, limits.paused == nil, !policy.active, activity == .idle else { return }
        let now = uptime()
        guard now >= lockedAt + 3_000_000_000, now >= lastEnd + 2_000_000_000,
              let idle = idleSeconds(), idle < 1 else { return }
        startEpisode("activity")
    }

    private func wake() {
        // A wake is a fresh approach to the Mac; a wake during a running scan is not.
        guard !policy.active, activity == .idle else { return }
        activityArmed = true
        updateActivityTimer()
        scheduleWake("wake", after: .milliseconds(700))
    }

    private func scheduleWake(_ trigger: String, after delay: Duration) {
        pendingWake?.cancel()
        pendingWake = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.startEpisode(trigger)
        }
    }

    private func startEpisode(_ trigger: String) {
        guard locked || SessionSnapshot.current()?.locked == true, !policy.active, activity == .idle else { return }
        locked = true
        trusted = KeyDelivery.trusted
        let snapshot = SessionSnapshot.current()
        policy.window = UInt64(scanSeconds + 3)*1_000_000_000
        guard let gallery, let id = policy.lock(now: uptime(), session: snapshot, armed: ready && limits.paused == nil) else {
            lastEnd = uptime()
            record("EPISODE_REFUSED trigger=\(trigger) ready=\(ready) paused=\(limits.paused?.rawValue ?? "no") locked_flag=\(snapshot?.locked.description ?? "unknown")")
            sync(); return
        }
        activityArmed = false
        pendingWake?.cancel(); pendingWake = nil
        let startedAt = uptime()
        // Start the camera queue before constructing the badge or writing to disk.
        // The episode window adds 3 s to the scan time for preflight and typing.
        run(.compare(gallery), .unlocking, seconds: Double(scanSeconds)) { [self] outcome in
            lastEnd = uptime()
            record("EPISODE_RESULT id=\(id) \(Self.summary(outcome)) elapsed_ms=\((lastEnd - startedAt)/1_000_000) \(outcome.timing.summary)")
            switch outcome.decision {
            case .match: hud.show(.matched); submit(id)
            case .nomatch:
                _ = policy.recognized(false, episode: id, now: uptime())
                if policy.state == .mismatch {
                    updateGuard { $0.mismatch() }
                    record("MISMATCH failures=\(limits.failures)" + (limits.paused != nil ? " paused=failures" : ""))
                }
            case .unavailable:
                policy.unavailable(episode: id)
                // Right after a wake the camera can still be starting: try once more.
                if trigger == "wake", policy.state == .unavailable, outcome.reason.hasPrefix("camera") {
                    scheduleWake("wake-retry", after: .seconds(1))
                }
            }
            switch policy.state {
            case .submitting, .unlockObserved, .cancelled: break // the unlock handler owns the badge
            case .mismatch: badgeFailure(limits.paused != nil ? tr("Password needed") : tr("No match"))
            case .unavailable: badgeFailure(tr("No face seen"))
            case .unlockNotObserved: badgeFailure(tr("Password needed"))
            default: badgeFailure(tr("Try again"))
            }
            sync()
        }
        record("EPISODE_START id=\(id) trigger=\(trigger)")
        hud.show(.scanning)
        sync()
    }

    private func submit(_ id: UInt64) {
        guard policy.recognized(true, episode: id, now: uptime()) else {
            record("RECOGNITION_LATE id=\(id) state=\(policy.state.rawValue)"); return
        }
        // Re-read the session right before the secret is touched.
        let reference = SessionSnapshot.current()
        guard policy.preflight(episode: id, now: uptime(), current: reference), let reference else {
            record("PREFLIGHT_REFUSED id=\(id) state=\(policy.state.rawValue)"); return
        }
        let (data, status) = SecretStore.password.read()
        guard let secret = data else {
            policy.submissionTimedOut(episode: id)
            record("PASSWORD_UNAVAILABLE id=\(id) status=\(status)"); return
        }
        let (outcome, fieldReady) = KeyDelivery.type(secret) {
            KeyDelivery.lockScreenCheck(reference, current: SessionSnapshot.current())
        }
        if case .refused(_, let at) = outcome {
            // Stopped before Return. Pause only if part of the password may sit in the field.
            policy.submissionTimedOut(episode: id)
            let stillLocked = SessionSnapshot.current()?.locked == true
            let pause = stillLocked && at > KeyDelivery.clearing
            if pause { updateGuard { $0.submissionFailed() } }
            record("DELIVERY_ABORTED id=\(id) \(outcome.log) field_ready=\(fieldReady) still_locked=\(stillLocked)" + (pause ? " paused=submission_failed" : ""))
            sync(); return
        }
        record("SUBMITTED id=\(id) keys_checked=each to=loginwindow field_ready=\(fieldReady)")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            policy.submissionTimedOut(episode: id)
            if policy.state == .unlockNotObserved, policy.episode == id {
                updateGuard { $0.submissionFailed() }
                record("UNLOCK_NOT_OBSERVED id=\(id) paused=submission_failed")
                badgeFailure(tr("Password needed"))
            }
            sync()
        }
    }

    private func screenUnlocked() {
        locked = false; activityArmed = false
        pendingWake?.cancel(); pendingWake = nil
        updateActivityTimer()
        let before = policy.state
        policy.unlocked()
        if activity == .unlocking { faceCamera.stop("unlocked") }
        if before == .submitting && policy.state == .unlockObserved {
            updateGuard { $0.faceUnlocked() }
            record("FACE_UNLOCK id=\(policy.episode)")
            hud.show(.matched, hideAfter: 0.8)
        } else {
            hud.hide()
            let wasPaused = limits.paused
            updateGuard { $0.manualUnlock() }
            record("MANUAL_UNLOCK id=\(policy.episode) state=\(policy.state.rawValue) cleared=\(wasPaused?.rawValue ?? "none")")
            // A typed password that did not unlock is most often a changed password: re-check it now.
            if wasPaused == .submissionFailed, let data = SecretStore.password.read(interactive: true).data,
               !PasswordCheck.verify(String(decoding: data, as: UTF8.self)) {
                removePassword()
                passwordMessage = tr("The saved password no longer worked, so it was removed. Enter it again.")
                record("PASSWORD_STALE_REMOVED")
            }
        }
        sync()
    }

    private func cancelEpisode(_ reason: String) {
        activityArmed = false
        pendingWake?.cancel(); pendingWake = nil
        updateActivityTimer()
        if activity == .enrolling && (reason == "display-sleep" || reason == "session-resigned") {
            enrollmentCancelled = true; faceCamera.stop(reason)
        }
        let before = policy.state
        policy.cancel()
        if activity == .unlocking { faceCamera.stop(reason) }
        hud.hide()
        if before != policy.state { record("EPISODE_CANCELLED id=\(policy.episode) reason=\(reason)") }
        sync()
    }

    /// Failure badge only while still locked; it must not linger on the desktop.
    private func badgeFailure(_ text: String) {
        if locked && SessionSnapshot.current()?.locked == true { hud.show(.failed(text), hideAfter: 2) } else { hud.hide() }
    }

    private func updateGuard(_ change: (inout UnlockGuard) -> Void) {
        change(&limits)
        UserDefaults.standard.set(try? JSONEncoder().encode(limits), forKey: "guard")
    }

    private func sync() {
        episodeText = policy.state.rawValue
        updateActivityTimer()
    }

    // MARK: Log (events, counts and scores only: no images, vectors or secrets)

    private static func summary(_ o: CameraOutcome) -> String {
        "result=\(o.decision.rawValue) reason=\(o.reason) hits=\(o.hits)/\(o.scored) best=\(o.best.map { String(format: "%.2f", $0) } ?? "-") blink=\(o.blink) head=\(o.headTurned) \(o.depth.isEmpty ? "" : o.depth + " ")denied=\(o.denied ?? "-") rejected=\(counts(o.rejected))"
    }
    private static func counts(_ c: [String: Int]) -> String {
        c.sorted { $0.value > $1.value }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }

    private func record(_ text: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)"
        entries.append(Entry(id: entries.count, text: line))
        if entries.count > 300 { entries.removeFirst(entries.count - 300) }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile(); handle.write(data); try? handle.close()
        } else {
            FileManager.default.createFile(atPath: logURL.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }
}


@main enum Entry {
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == "--hud-preview" { HUDPreview.run() }
        if arguments.first == "--vault-probe" { // attributes only: never shows a keychain dialog
            print("VAULT_PROBE password=\(SecretStore.password.exists()) gallery=\(SecretStore.gallery.exists())")
            exit(0)
        }
        if arguments.first == "--bench-lfw" {
            let rest = Array(arguments.dropFirst())
            guard rest.count == 3 else { print("usage: CamFace --bench-lfw <model.mlmodelc> <lfw image dir> <pairs.txt>"); exit(2) }
            exit(Bench.lfw(model: rest[0], images: rest[1], pairs: rest[2]) ? 0 : 1)
        }
        if arguments.first == "--self-test" {
            let rest = Array(arguments.dropFirst())
            exit(SelfTest.run(model: rest.first, fixtures: rest.dropFirst().first) ? 0 : 1)
        }
        MainActor.assumeIsolated {
            let delegate = AppDelegate()
            NSApplication.shared.delegate = delegate
            withExtendedLifetime(delegate) { NSApplication.shared.run() }
        }
    }
}

// MARK: - Self-test

enum SelfTest {
    static func run(model modelPath: String?, fixtures: String?) -> Bool {
        var passed = 0, failed = 0
        func check(_ ok: Bool, _ name: String) { if ok { passed += 1 } else { failed += 1; print("FAIL \(name)") } }

        // Scan timings contain only elapsed time and retain the first frame and hit.
        var timing = CameraTiming(start: 1_000_000)
        check(timing.summary == "camera_ms=- first_frame_ms=- first_hit_ms=- stop_ms=-", "timing-missing-stages")
        timing.cameraReady(at: 21_000_000)
        timing.frame(at: 46_000_000); timing.frame(at: 96_000_000)
        timing.hit(at: 106_000_000); timing.hit(at: 156_000_000)
        timing.stopped(from: 161_000_000, to: 166_000_000)
        check(timing.summary == "camera_ms=20 first_frame_ms=45 first_hit_ms=105 stop_ms=5", "timing-firsts-and-stop")

        // Alignment
        let identity = FaceMath.fit(FaceMath.template)!
        check(abs(identity.a - 1) < 1e-9 && abs(identity.b) < 1e-9 && abs(identity.tx) < 1e-6, "fit-identity")
        let shifted = FaceMath.template.map { FacePoint(x: $0.x*1.5 + 30, y: $0.y*1.5 + 20) }
        let t = FaceMath.fit(shifted)!
        let back = t.inverse(.init(x: 10, y: 5))
        check(abs(back.x - 45) < 1e-6 && abs(back.y - 27.5) < 1e-6, "fit-scale-translate")
        let pose = FaceMath.pose(FaceMath.template)
        check(abs(pose.h) < 0.01 && pose.v > 0.5 && pose.v < 0.65, "pose-frontal")

        // Crop: R = x, G = y, B = 50 in a 250×200 BGRA image.
        let w = 250, h = 200
        var pixels = [UInt8](repeating: 255, count: w*h*4)
        for y in 0..<h { for x in 0..<w { pixels[(y*w + x)*4] = 50; pixels[(y*w + x)*4 + 1] = UInt8(y); pixels[(y*w + x)*4 + 2] = UInt8(x) } }
        let aligned = pixels.withUnsafeBytes { FaceMath.crop(bgra: $0, width: w, height: h, rowBytes: w*4, transform: t) }
        let plane = 112*112, index = 5*112 + 10 // row 5, column 10 → source (45, 27.5)
        check(abs(aligned.tensor[index] - Float(45/127.5 - 1)) < 1e-4 && abs(aligned.tensor[plane + index] - Float(27.5/127.5 - 1)) < 1e-4
              && abs(aligned.tensor[2*plane + index] - Float(50/127.5 - 1)) < 1e-4, "crop-rgb-order")
        check(aligned.outside == 0, "crop-inside")
        let far = FaceMath.Similarity(a: 1, b: 0, tx: -1000, ty: 0)
        check(pixels.withUnsafeBytes { FaceMath.crop(bgra: $0, width: w, height: h, rowBytes: w*4, transform: far) }.outside == 1, "crop-outside")

        // Enrollment (synthetic unit vectors; owner ≈ e0, stranger = e1)
        func vector(_ i: Int, noise: Float = 0) -> [Float] {
            var v = [Float](repeating: 0, count: 512); v[i] = 1; v[(i + 7) % 512] = noise
            return FaceMath.normalized(v)!
        }
        var e = Enrollment()
        check(e.add(vector(0), h: -0.3, v: 0.6) == .lookStraight, "enroll-center-first")
        check(e.add(vector(0, noise: 0.1), h: 0, v: 0.6) == .accepted, "enroll-center-1")
        check(e.add(vector(1), h: 0, v: 0.6) == .differentFace, "enroll-center-stranger")
        _ = e.add(vector(0, noise: 0.2), h: 0.02, v: 0.61); _ = e.add(vector(0, noise: 0.15), h: -0.02, v: 0.59)
        check(e.centerDone && abs((e.baseline ?? 0) - 0.6) < 1e-9 && e.coverage == 0, "enroll-baseline")
        check(e.completedGallery(reason: "enrollment_complete") == nil, "enroll-never-save-partial")
        check(e.add(vector(0, noise: 0.5), h: 0.1, v: 0.6) == .turnMore, "enroll-turn-more")
        check(e.add(vector(1), h: -0.3, v: 0.6) == .differentFace && e.coverage == 0, "enroll-side-stranger")
        check(e.add(vector(0, noise: 0.5), h: -0.3, v: 0.6) == .accepted && e.covered[0] && e.covered[1] && e.covered[59], "enroll-right")
        check(e.add(vector(0, noise: 0.5), h: -0.3, v: 0.6) == .covered && e.missingSectors == 7, "enroll-sector-once")
        for degrees in stride(from: 0.0, to: 360, by: 3) { // one slow head circle
            let a = degrees*Double.pi/180, x = 1.2*cos(a), y = 1.2*sin(a)
            _ = e.add(vector(0, noise: 0.4), h: -x*0.20, v: 0.6 - y*(y >= 0 ? 0.08 : 0.10))
        }
        check(e.complete && e.coverage == 1 && e.completedGallery(reason: "enrollment_complete")?.count == 11, "enroll-circle-complete")
        check(["locked", "deadline", "user_stop", "display-sleep"].allSatisfy { e.completedGallery(reason: $0) == nil }, "enroll-interrupted-keeps-gallery")
        var guide = ScanGuidance()
        let ms: UInt64 = 1_000_000, grace = ScanGuidance.blinkGrace
        check(guide.change(to: .center, at: 0) == nil && guide.change(to: .lighting, at: 1) == nil && guide.change(to: .lighting, at: 2) == nil
              && guide.change(to: .lighting, at: 3) == nil && guide.change(to: .lighting, at: 4) == .lighting
              && guide.change(to: .lighting, at: 5) == nil, "guidance-stable-changes-only")
        // Early match: "Scanning" replaces the stale hint at once, then the blink request at the exact end of the grace.
        guide.deadline = 12_000*ms
        check(guide.change(to: .blink, at: 10) == .scanning && !guide.askingForBlink && guide.change(to: .blink, at: 9 + grace) == nil
              && guide.change(to: .blink, at: 10 + grace) == .blink && guide.askingForBlink, "guidance-blink-grace-boundary")
        // A new face after the grace is asked at once; other hints keep their debounce.
        check((0..<3).allSatisfy { guide.change(to: .center, at: 20 + grace + UInt64($0)) == nil }
              && guide.change(to: .center, at: 23 + grace) == .center && !guide.askingForBlink
              && guide.change(to: .blink, at: 24 + grace) == .blink, "guidance-blink-grace-once-per-scan")
        // Resets during the grace do not extend it; a new scan starts a new one.
        var reset = ScanGuidance(), next = ScanGuidance()
        reset.deadline = 12_000*ms; next.deadline = 12_000*ms
        check(reset.change(to: .blink, at: 100) == nil && (0..<4).map { reset.change(to: .center, at: 101 + UInt64($0)) }.last == .center
              && reset.change(to: .blink, at: 99 + grace) == .scanning && reset.change(to: .blink, at: 100 + grace) == .blink
              && next.change(to: .blink, at: 100 + grace) == nil && !next.askingForBlink, "guidance-blink-grace-not-extended-by-reset")
        // Late in a 5 s scan the grace shrinks to leave the 2 s reserve; inside the reserve the request comes at once.
        var near = ScanGuidance(), edge = ScanGuidance(), late = ScanGuidance()
        near.deadline = 5_000*ms; edge.deadline = 5_000*ms; late.deadline = 5_000*ms
        check(near.change(to: .blink, at: 2_500*ms) == nil && near.change(to: .blink, at: 3_000*ms - 1) == nil
              && near.change(to: .blink, at: 3_000*ms) == .blink, "guidance-blink-grace-keeps-reserve")
        check(edge.change(to: .blink, at: 3_000*ms) == .blink && late.change(to: .blink, at: 4_900*ms) == .blink, "guidance-blink-late-at-once")
        // A scan no longer than the reserve (no underflow) or an unknown deadline gets no grace.
        var short = ScanGuidance(), unknown = ScanGuidance()
        short.deadline = 2_000*ms
        check(short.change(to: .blink, at: 200*ms) == .blink && unknown.change(to: .blink, at: 200*ms) == .blink, "guidance-blink-short-scan-at-once")
        // Sweep match starts over a 5 s scan at 20 fps: asked at min(start + grace, deadline - reserve), else at once.
        check(stride(from: UInt64(0), to: 5_000, by: 50).allSatisfy { start in
            var g = ScanGuidance(), t = start*ms
            g.deadline = 5_000*ms
            while t < 10_000*ms, g.change(to: .blink, at: t) != .blink { t += 50*ms }
            return t == (start >= 3_000 ? start : min(start + 800, 3_000))*ms && g.askingForBlink
        }, "guidance-blink-sweep-keeps-reserve")

        // Liveness: a still photo (landmark jitter only) must not pass; a blink or a head turn must.
        var still = Liveness()
        for i in 0..<40 { still.add(eye: 0.30 + (i % 2 == 0 ? 0.02 : -0.02), h: i % 2 == 0 ? 0.03 : -0.03) }
        check(!still.live, "liveness-still-photo")
        var blink = Liveness()
        for eye in [0.30, 0.31, 0.12, 0.10, 0.29] { blink.add(eye: eye, h: 0) }
        check(blink.blink && blink.live, "liveness-blink")
        var halfBlink = Liveness()
        for eye in [0.30, 0.31, 0.12, 0.20] { halfBlink.add(eye: eye, h: 0) }
        check(!halfBlink.blink, "liveness-blink-needs-reopen")
        // Head turn: a 3D face turned 15° (22° without yaw: this nose is shallow, so h moves less) proves depth; the same face flat (a photo) turned 30° does not, even when
        // Vision reports the yaw. Eyes, brows, lips (fit) and nose (probe), eye distance 1, seen from 8 eye
        // distances at 800 px focal length with ±1.7 px jitter, over 10 seeds.
        typealias P3 = (x: Double, y: Double, z: Double)
        func ring(_ cx: Double, _ cy: Double, _ rx: Double, _ ry: Double, _ n: Int, _ z: Double) -> [P3] {
            (0..<n).map { k -> P3 in
                let a = Double(k)*2*Double.pi/Double(n)
                return (x: cx + rx*cos(a), y: cy + ry*sin(a), z: z)
            }
        }
        let brows: [P3] = (0..<10).map { k -> P3 in
            let side: Double = k < 5 ? -1 : 1
            return (x: side*(0.25 + Double(k % 5)*0.12), y: -0.35, z: 0.05)
        }
        let fit3D: [P3] = ring(-0.5, 0, 0.18, 0.07, 8, 0) + ring(0.5, 0, 0.18, 0.07, 8, 0) + brows + ring(0, 1.15, 0.4, 0.15, 12, 0.1)
        let ridge: [P3] = (0..<6).map { k -> P3 in (x: 0, y: 0.1 + Double(k)*0.12, z: 0.2 + Double(k)*0.07) }
        let probe3D: [P3] = ridge + [(x: -0.22, y: 0.78, z: 0.22), (x: 0, y: 0.8, z: 0.3), (x: 0.22, y: 0.78, z: 0.22)]
        var seed: UInt64 = 7
        func jitter() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11)/Double(1 << 53)*3.4 - 1.7 }
        func turned(flat: Bool, degrees: Double, yaw: Bool) -> Liveness {
            var l = Liveness()
            for i in 0..<15 {
                let angle = degrees*Double(i)/14*Double.pi/180
                func project(_ p: [P3]) -> [FacePoint] {
                    p.map { p -> FacePoint in
                        let z = flat ? 0 : p.z, x = p.x*cos(angle) + z*sin(angle), d = 8 + p.x*sin(angle) - z*cos(angle)
                        return FacePoint(x: 800*x/d + jitter(), y: 800*p.y/d + jitter())
                    }
                }
                let fit = project(fit3D), probe = project(probe3D)
                func mean(_ p: ArraySlice<FacePoint>) -> FacePoint { .init(x: p.map(\.x).reduce(0, +)/8, y: p.map(\.y).reduce(0, +)/8) }
                let points = [mean(fit[0..<8]), mean(fit[8..<16]), probe[7], fit[26 + 6], fit[26]]
                l.add(eye: nil, h: FaceMath.pose(points).h,
                      shape: FaceShape(fit: fit, probe: probe, eyeCount: 16, eyeDistance: hypot(points[1].x - points[0].x, points[1].y - points[0].y),
                                       yaw: yaw ? angle : nil))
            }
            return l
        }
        let runs = (0..<10).map { _ in (real: turned(flat: false, degrees: 15, yaw: true), noYaw: turned(flat: false, degrees: 22, yaw: false),
                                         flat: turned(flat: true, degrees: 30, yaw: true), flatNoYaw: turned(flat: true, degrees: 30, yaw: false)) }
        check(runs.allSatisfy { $0.real.headTurned && !$0.real.blink }, "liveness-head-turn-3d")
        check(runs.allSatisfy { $0.noYaw.headTurned }, "liveness-head-turn-3d-without-yaw")
        check(runs.allSatisfy { !$0.flat.headTurned && !$0.flatNoYaw.headTurned }, "liveness-flat-turn-no-depth")
        var noShape = Liveness()
        for i in 0..<10 { noShape.add(eye: nil, h: Double(i)*0.02) }
        check(!noShape.headTurned, "liveness-head-turn-needs-landmarks")

        // Decision
        var p = MatchPolicy()
        for _ in 0..<3 { p.spoof.add(glare: false, device: false) }
        check(!p.add(0.5) && !p.add(0.2) && !p.add(0.46) && !p.add(0.9) && p.add(0.8), "policy-three-continuous-hits")
        check(!p.accepted && p.decision(cancelled: false) == .nomatch, "policy-match-needs-liveness")
        var photo = p; _ = photo.add(0.9)
        check(photo.decision(cancelled: false) == .nomatch, "policy-still-match-counts-as-nomatch")
        p.liveness = blink
        check(p.accepted && p.decision(cancelled: false) == .match, "policy-match-live")
        check(p.decision(cancelled: true) == .unavailable, "cancelled-match-never-accepted")
        var switched = p; switched.resetFace()
        check(!switched.matched && !switched.liveness.live && !switched.accepted, "switch-clears-identity-and-liveness")
        var interrupted = p; _ = interrupted.add(0.1)
        check(!interrupted.accepted && !interrupted.liveness.live, "identity-gap-resets-liveness")
        var q = MatchPolicy()
        for _ in 0..<5 { _ = q.add(0.3) }
        check(q.decision(cancelled: false) == .nomatch && q.decision(cancelled: true) == .unavailable, "policy-nomatch")
        var r = MatchPolicy(); _ = r.add(0.9)
        check(r.decision(cancelled: false) == .unavailable, "policy-too-few")

        // Spoof cues: either on 3 frames fails the scan, even after a live match.
        var spoofed = p
        spoofed.spoof.add(glare: true, device: false); spoofed.spoof.add(glare: true, device: false)
        check(!spoofed.accepted && spoofed.spoof.denied == nil, "pending-screen-evidence-blocks-early-match")
        var replay = p; replay.spoof.add(glare: false, device: true); _ = replay.add(0.9)
        for _ in 0..<3 { replay.spoof.add(glare: false, device: false); _ = replay.add(0.9) }
        check(!replay.accepted && replay.matched && !replay.liveness.live, "screen-cue-requires-fresh-liveness")
        spoofed.spoof.add(glare: true, device: false)
        check(!spoofed.accepted && spoofed.spoof.denied == "glare" && spoofed.decision(cancelled: true) == .nomatch, "spoof-glare-denies")
        var held = SpoofCues()
        for _ in 0..<3 { held.add(glare: false, device: true) }
        check(held.denied == "device", "spoof-device-denies")
        let main = CGRect(x: 0.4, y: 0.3, width: 0.2, height: 0.3)
        check(FaceMath.overlap(main, main.offsetBy(dx: 0.02, dy: 0.01)) > 0.5, "main-face-moving-stays")
        check(FaceMath.overlap(main, main.offsetBy(dx: 0.3, dy: 0)) == 0, "main-face-switch-is-apart")
        let face = CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.25)
        check(SpoofCues.device(face: face, rectangles: [CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.55)]), "spoof-phone-around-face")
        check(!SpoofCues.device(face: face, rectangles: [CGRect(x: 0, y: 0, width: 1, height: 1)]), "spoof-ignores-room-sized-rectangle")
        check(!SpoofCues.device(face: face, rectangles: [CGRect(x: 0.55, y: 0.1, width: 0.4, height: 0.5)]), "spoof-ignores-rectangle-beside-face")
        check(!SpoofCues.device(face: face, rectangles: []), "spoof-no-rectangle")
        // Glare: one clipped sheet on the cheek fires; scattered specks and glasses glare in the eye band do not.
        func crop(_ white: (Int, Int) -> Bool) -> [Float] {
            var t = [Float](repeating: 0.2, count: 3*112*112)
            for row in 0..<112 { for column in 0..<112 where white(row, column) { for c in 0..<3 { t[c*112*112 + row*112 + column] = 1 } } }
            return t
        }
        check(SpoofCues.glare(crop { (66..<86).contains($0) && (20..<50).contains($1) }), "glare-sheet")
        check(!SpoofCues.glare(crop { $0 % 5 < 2 && $1 % 5 < 2 }), "glare-scattered-shine")
        check(!SpoofCues.glare(crop { row, _ in (40..<62).contains(row) }), "glare-ignores-eye-band")
        check(!SpoofCues.glare(crop { _, _ in false }), "glare-none")
        var moired = SpoofCues()
        for _ in 0..<3 { moired.add(glare: false, moire: 9, device: false) }
        check(moired.denied == nil && moired.summary == "moire=9.0/9.0", "spoof-moire-logged-not-denied")
        // Moiré: a fine screen grating on skin texture stands out of its ring; skin texture and a lighting gradient do not.
        func moire(grating: Bool, face: CGRect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)) -> Double {
            let side = 128
            var bytes = [UInt8](repeating: 255, count: side*side*4)
            var seed: UInt32 = 7
            for y in 0..<side {
                for x in 0..<side {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    var v = 120 + Double(x)*0.3 + Double(seed >> 28) - 8 // gradient plus ±8 of texture
                    if grating { v += 12*sin(2*Double.pi*(Double(x)*0.23 + Double(y)*0.17)) }
                    for c in 0..<3 { bytes[(y*side + x)*4 + c] = UInt8(max(0, min(255, v))) }
                }
            }
            return bytes.withUnsafeBytes { SpoofCues.moire(bgra: $0, width: side, height: side, rowBytes: side*4, face: face) }
        }
        let skinMoire = moire(grating: false), screenMoire = moire(grating: true)
        check(screenMoire > 3*skinMoire, "moire-grating-stands-out")
        check(moire(grating: true, face: CGRect(x: 0.9, y: 0.4, width: 0.2, height: 0.2)) == 0, "moire-face-at-edge-is-zero")
        check(FaceMath.best(vector(0), gallery: [vector(1), vector(0, noise: 0.1)]) > 0.99, "gallery-best")

        // Episode policy
        let s = SessionSnapshot(uid: 501, audit: 100, onConsole: true, locked: true)
        let window = EpisodePolicy().window
        var ep = EpisodePolicy()
        check(ep.lock(now: 0, session: s, armed: true) == 1 && ep.active, "episode-start")
        check(ep.recognized(true, episode: 1, now: 1) && ep.preflight(episode: 1, now: 2, current: s), "episode-preflight")
        check(!ep.preflight(episode: 1, now: 3, current: s), "episode-single-candidate")
        ep.unlocked(); check(ep.state == .unlockObserved && !ep.active, "episode-unlock-observed")
        ep = EpisodePolicy(); _ = ep.lock(now: 0, session: s, armed: true)
        check(!ep.recognized(false, episode: 1, now: 1) && ep.state == .mismatch && !ep.preflight(episode: 1, now: 2, current: s), "episode-mismatch")
        ep = EpisodePolicy(); _ = ep.lock(now: 0, session: s, armed: true)
        check(!ep.recognized(true, episode: 1, now: window + 1) && ep.state == .expired, "episode-expired")
        ep = EpisodePolicy()
        check(ep.lock(now: 0, session: s, armed: false) == nil && ep.state == .refused, "episode-not-armed")
        check(ep.lock(now: 0, session: SessionSnapshot(uid: 501, audit: 100, onConsole: true, locked: false), armed: true) == nil, "episode-not-locked")
        ep = EpisodePolicy(); _ = ep.lock(now: 0, session: s, armed: true); _ = ep.recognized(true, episode: 1, now: 1)
        check(!ep.preflight(episode: 1, now: 2, current: SessionSnapshot(uid: 501, audit: 101, onConsole: true, locked: true)), "episode-session-changed")
        ep = EpisodePolicy(); _ = ep.lock(now: 0, session: s, armed: true); _ = ep.recognized(true, episode: 1, now: 1)
        check(!ep.preflight(episode: 1, now: 2, current: SessionSnapshot(uid: 501, audit: 100, onConsole: true, locked: false)), "episode-already-unlocked")
        ep = EpisodePolicy(); _ = ep.lock(now: 0, session: s, armed: true); ep.unlocked()
        check(ep.state == .cancelled && !ep.recognized(true, episode: 1, now: 1), "episode-manual-unlock-first")
        ep = EpisodePolicy(); _ = ep.lock(now: 0, session: s, armed: true); _ = ep.lock(now: 5, session: s, armed: true)
        check(!ep.recognized(true, episode: 1, now: 6) && ep.recognized(true, episode: 2, now: 6), "episode-stale-result")
        ep = EpisodePolicy(); _ = ep.lock(now: 0, session: s, armed: true); _ = ep.recognized(true, episode: 1, now: 1)
        _ = ep.preflight(episode: 1, now: 2, current: s); ep.submissionTimedOut(episode: 1); ep.cancel()
        check(ep.state == .unlockNotObserved, "episode-unlock-not-observed")
        ep = EpisodePolicy(); _ = ep.lock(now: 0, session: s, armed: true); ep.unavailable(episode: 1)
        check(ep.state == .unavailable && !ep.active && !ep.recognized(true, episode: 1, now: 1), "episode-unavailable")

        // Delivery stops at the first refused check: nothing after it, and never Return.
        let keys = KeyDelivery.keys("aé😀")
        check(keys.count == 6 && keys[0].command && keys[0].code == 124 && keys[1].command && keys[1].code == 51
              && keys[2].text == [97] && keys[3].text == [0xE9] && keys[4].text.count == 2 && !keys[4].command
              && keys[5].code == 36 && keys[5].text.isEmpty, "delivery-keys-clear-then-password")
        var pressed: [KeyDelivery.Key] = [], checks = 0
        var stopped = KeyDelivery.deliver(keys, allowed: { checks += 1; return checks == 4 ? "not_locked" : nil }) { pressed.append($0); return true }
        check(stopped.outcome == .refused("not_locked", at: 3) && pressed == Array(keys.prefix(3)) && !pressed.contains { $0.code == 36 }, "delivery-stops-mid-password")
        pressed = []
        var pauses = 0
        stopped = KeyDelivery.deliver(keys, allowed: { "owner_typing" }, pause: { pauses += 1 }) { pressed.append($0); return true }
        check(stopped.outcome == .refused("owner_typing", at: 0) && pressed.isEmpty && pauses == KeyDelivery.typingWaits, "delivery-waits-while-owner-types")
        pauses = 0
        stopped = KeyDelivery.deliver(keys, allowed: { "not_locked" }, pause: { pauses += 1 }) { pressed.append($0); return true }
        check(stopped.outcome == .refused("not_locked", at: 0) && pauses == 0 && pressed.isEmpty, "delivery-no-wait-when-unlocked")
        // The field wait happens once, before the first password key, and never blocks typing.
        var readyChecks = 0
        stopped = KeyDelivery.deliver(keys, allowed: { nil }, ready: { readyChecks += 1; return readyChecks > 3 }, pause: { pauses += 1 }) {
            pressed.append($0); return true }
        check(stopped == (.sent, true) && pauses == 3 && pressed == keys, "delivery-waits-for-field")
        pressed = []; pauses = 0
        stopped = KeyDelivery.deliver(keys, allowed: { nil }, ready: { false }, pause: { pauses += 1 }) { pressed.append($0); return true }
        check(stopped == (.sent, false) && pauses == KeyDelivery.fieldWaits && pressed == keys, "delivery-types-without-field-ready")
        pressed = []; pauses = 0; checks = 0
        stopped = KeyDelivery.deliver(keys, allowed: { checks += 1; return checks > 4 ? "not_locked" : nil }, ready: { false }, pause: { pauses += 1 }) {
            pressed.append($0); return true }
        check(stopped.outcome == .refused("not_locked", at: 2) && pressed == Array(keys.prefix(2)), "delivery-field-wait-stops-on-unlock")
        pressed = []
        check(KeyDelivery.deliver(keys, allowed: { nil }) { pressed.append($0); return true }.outcome == .sent && pressed == keys, "delivery-all-keys")
        check(KeyDelivery.loginWindow() != nil, "delivery-loginwindow-found")
        let unlocked = SessionSnapshot(uid: s.uid, audit: s.audit, onConsole: true, locked: false)
        let changed = SessionSnapshot(uid: s.uid, audit: s.audit + 1, onConsole: true, locked: true)
        check(KeyDelivery.lockScreenCheck(s, current: unlocked) == "not_locked", "delivery-refused-while-unlocked")
        check(KeyDelivery.lockScreenCheck(s, current: changed) == "session_changed", "delivery-refused-after-session-change")
        check(KeyDelivery.lockScreenCheck(s, current: nil) == "session_changed", "delivery-refused-without-snapshot")
        check(KeyDelivery.lockScreenCheck(s, current: s) == nil, "delivery-same-session-still-locked")

        check(!SecretStore.password.exists() && SecretStore.password.read().status == errSecNotAvailable, "vault-absent-outside-bundle")

        // Failure limit
        var g = UnlockGuard()
        g.mismatch(); g.mismatch()
        check(g.paused == nil && g.failures == 2, "guard-two-mismatches")
        g.faceUnlocked(); g.mismatch(); g.mismatch()
        check(g.paused == nil, "guard-face-unlock-resets")
        g.mismatch()
        check(g.paused == .failures, "guard-three-mismatches")
        g.manualUnlock()
        check(g.paused == nil && g.failures == 0, "guard-manual-unlock-clears")
        g.restarted(); g.faceUnlocked()
        check(g.paused == .restart, "guard-restart-needs-password")
        g.submissionFailed()
        let decoded = (try? JSONEncoder().encode(g)).flatMap { try? JSONDecoder().decode(UnlockGuard.self, from: $0) }
        check(decoded == g && decoded?.paused == .submissionFailed, "guard-codable")

        // Gallery bytes
        let gallery = [vector(0, noise: 0.3), vector(5, noise: 0.1)]
        let encoded = GalleryCodec.encode(gallery)
        check(encoded.count == 8 + 2*512*4 && GalleryCodec.decode(encoded) == gallery, "gallery-roundtrip")
        check(GalleryCodec.decode(encoded.dropLast()) == nil && GalleryCodec.decode(Data()) == nil, "gallery-truncated")
        check(GalleryCodec.decode(GalleryCodec.encode([[Float](repeating: 0.1, count: 128)])) == nil, "gallery-wrong-dimension")
        var nan = gallery; nan[1][3] = .nan
        check(GalleryCodec.decode(GalleryCodec.encode(nan)) == nil, "gallery-nan")

        // Overlay: a face on the camera's left half appears on the right of the mirrored preview.
        let o = CameraPreviewView.overlayRect(CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.3), image: CGSize(width: 16, height: 9),
                                               in: CGRect(x: 0, y: 0, width: 160, height: 190))
        check(abs(o.minX - 112) < 1e-6 && abs(o.width - 32) < 1e-6 && abs(o.minY - (50 + 45)) < 1e-6 && abs(o.height - 27) < 1e-6, "overlay-mirror-fit")
        check(bootTime() != nil && idleSeconds() != nil, "boot-and-idle-readable")

        // Model: the 047 fixture must reproduce its PyTorch reference embedding.
        if let modelPath, let fixtures {
            do {
                let model = try FaceModel(url: URL(fileURLWithPath: modelPath))
                func floats(_ name: String) throws -> [Float] {
                    let data = try Data(contentsOf: URL(fileURLWithPath: fixtures).appendingPathComponent(name))
                    return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                }
                for i in 0..<8 {
                    let input = try floats("input-\(i).f32"), reference = FaceMath.normalized(try floats("reference-\(i).f32"))
                    let output = try model.embed(input)
                    check(output.map { FaceMath.cosine($0, reference ?? []) > 0.9999 } ?? false, "model-fixture-\(i)-agreement")
                }
            } catch { check(false, "model-load \(error)") }
        } else { check(false, "model-path-missing") }

        print(failed == 0 ? "CAMFACE_SELFTEST_PASS assertions=\(passed)" : "CAMFACE_SELFTEST_FAIL failed=\(failed)")
        return failed == 0
    }
}
