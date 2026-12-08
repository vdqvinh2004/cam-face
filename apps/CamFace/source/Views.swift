import AVFoundation
import AppKit
import CamKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Camera views

/// Preview layer plus face boxes; the boxes follow the mirrored, aspect-fit video.
final class CameraPreviewView: NSView {
    let preview: AVCaptureVideoPreviewLayer
    private let plain = CAShapeLayer(), matched = CAShapeLayer()
    var boxes: [FaceBox] = [] { didSet { needsLayout = true } }
    var imageSize = CGSize(width: 16, height: 9) { didSet { needsLayout = true } }

    init(session: AVCaptureSession, fill: Bool) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        layer = CALayer(); wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        preview.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        if let connection = preview.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = true
        }
        layer?.addSublayer(preview)
        for (shape, color) in [(plain, NSColor.systemYellow), (matched, NSColor.systemGreen)] {
            shape.fillColor = nil; shape.strokeColor = color.cgColor; shape.lineWidth = 2
            layer?.addSublayer(shape)
        }
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for sublayer in [preview, plain, matched] as [CALayer] { sublayer.frame = bounds }
        let a = CGMutablePath(), b = CGMutablePath()
        for box in boxes { (box.matched ? b : a).addRect(Self.overlayRect(box.rect, image: imageSize, in: bounds)) }
        plain.path = a; matched.path = b
        CATransaction.commit()
    }

    /// Normalized top-left camera rect → bottom-left layer rect in a mirrored aspect-fit video.
    nonisolated static func overlayRect(_ r: CGRect, image: CGSize, in bounds: CGRect) -> CGRect {
        guard image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width/image.width, bounds.height/image.height)
        let w = image.width*scale, h = image.height*scale
        let video = CGRect(x: bounds.midX - w/2, y: bounds.midY - h/2, width: w, height: h)
        return CGRect(x: video.minX + (1 - r.maxX)*w, y: video.minY + (1 - r.maxY)*h, width: r.width*w, height: r.height*h)
    }
}

struct PreviewView: NSViewRepresentable {
    let session: SessionBox
    let boxes: [FaceBox]
    let imageSize: CGSize
    var fill = false
    func makeNSView(context: Context) -> CameraPreviewView { CameraPreviewView(session: session.session, fill: fill) }
    func updateNSView(_ view: CameraPreviewView, context: Context) {
        if view.boxes != boxes { view.boxes = boxes }
        if view.imageSize != imageSize { view.imageSize = imageSize }
    }
}

/// Face ID-style enrollment: a round live preview inside a ring of ticks that turn green as the
/// head sweeps each direction. The brightest tick follows the current head direction.
struct FaceIDRing: View {
    let session: SessionBox
    let covered: [Bool]
    let marker: CGPoint?
    let centerCount: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var current: Int? {
        guard let marker, hypot(marker.x, marker.y) >= 0.3 else { return nil }
        let angle = atan2(marker.y, marker.x)
        return Enrollment.tick(angle < 0 ? angle + 2*Double.pi : angle)
    }

    var body: some View {
        let ticks = Enrollment.ticks, done = covered.filter { $0 }.count
        ZStack {
            PreviewView(session: session, boxes: [], imageSize: CGSize(width: 16, height: 9), fill: true)
                .frame(width: 220, height: 220)
                .clipShape(Circle())
            ForEach(0..<ticks, id: \.self) { i in
                let green = i < covered.count && covered[i]
                Capsule()
                    .fill(green ? Color.green : (i == current ? Color.primary : Color.secondary.opacity(0.35)))
                    .frame(width: 3, height: green ? 18 : 12)
                    .offset(y: -128)
                    // Tick i sits at angle i·6° counter-clockwise from the right; SwiftUI rotates clockwise from up.
                    .rotationEffect(.degrees(90 - Double(i)*360/Double(ticks)))
            }
        }
        .frame(width: 280, height: 280)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: covered)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("Face enrollment ring"))
        .accessibilityValue(centerCount < Enrollment.centerNeeded
                            ? trf("Looking straight: %lld/%lld", centerCount, Enrollment.centerNeeded)
                            : trf("%lld percent of the ring done", done*100/ticks))
    }
}


// MARK: - Shared rows

/// A setup step: done or not, in words and with a symbol (never by colour alone).
struct StatusRow: View {
    let title: String
    let ok: Bool
    var detail: String? = nil
    var body: some View {
        LabeledContent {
            Text(detail ?? (ok ? tr("Done") : tr("Not done"))).foregroundStyle(.secondary)
        } label: {
            CamStatusLabel(title, systemImage: ok ? "checkmark.circle.fill" : "circle", tone: ok ? .success : .neutral, font: .body)
        }
    }
}

// MARK: - State in words

extension AppModel {
    var pauseText: String? {
        switch limits.paused {
        case .failures: trf("Paused after %lld failed matches. Unlock once with your password to turn it back on.", UnlockGuard.maximumFailures)
        case .restart: tr("Paused because the Mac restarted. Unlock once with your password to turn it back on.")
        case .submissionFailed: tr("Paused because the typed password didn’t unlock the Mac. Unlock once with your password to turn it back on.")
        case nil: nil
        }
    }

    /// One line of state for the menu bar, the dashboard and Settings › Unlock: words, a symbol and a tone.
    var status: (title: String, symbol: String, tone: CamTone) {
        if ready { return pauseText == nil ? (tr("Ready"), "faceid", .success) : (tr("Paused"), "pause.circle", .warning) }
        return setupComplete ? (tr("Off"), "lock", .neutral) : (tr("Setup needed"), "exclamationmark.triangle", .warning)
    }

    /// The latest lock episode in words (`EpisodePolicy.State`); the log keeps the raw state.
    var attemptText: String {
        switch EpisodePolicy.State(rawValue: episodeText) {
        case .idle, nil: tr("None yet")
        case .recognizing: tr("Scanning")
        case .ready, .submitting: tr("Recognized, typing the password")
        case .unlockObserved: tr("Unlocked")
        case .unlockNotObserved: tr("Password typed, Mac still locked")
        case .mismatch: tr("No match")
        case .unavailable: tr("No face seen")
        case .expired: tr("Timed out")
        case .cancelled: tr("Cancelled")
        case .refused: tr("Not started")
        }
    }
}

// MARK: - Dashboard (menu bar)

/// The menu bar dashboard in CamKit's layout (CamLid is the reference).
struct DashboardView: View {
    @Bindable var model: AppModel
    @ObservedObject var updates: UpdateController
    let open: (SettingsPane) -> Void

    var body: some View {
        CamDashboard {
            CamDashboardHeader(model.status.title, systemImage: model.status.symbol) { open(.activity) }
            if updates.snapshot.phase == .available, let version = updates.snapshot.version {
                Button { open(.updates) } label: {
                    Label(trf("cam-face %@ is available", version), systemImage: "arrow.down.circle.fill").font(.caption)
                }
                .buttonStyle(.link)
            }
            CamDashboardDetail(trf("Last attempt: %@", model.attemptText))
            if let pause = model.pauseText {
                CamNoticeCard(tone: .warning, systemImage: "pause.circle", title: pause)
            } else if !model.setupComplete {
                CamNoticeCard(tone: .warning, systemImage: "checklist", title: tr("Finish setting up face unlock"),
                              message: tr("Allow the camera and Accessibility, enroll your face and save your password."),
                              actionTitle: tr("Continue Setup…"), onAction: { open(.unlock) })
            }
            HStack(spacing: 5) {
                CamActionPill(tr("Face Unlock"), systemImage: "faceid", selected: model.enabled) { model.enabled.toggle() }
                    .disabled(!model.setupComplete)
                    .accessibilityValue(model.enabled ? tr("On") : tr("Off"))
                    .help(tr("Unlock with your face"))
                CamActionPill(tr("Lock Screen to Try"), systemImage: "lock") { model.lockNow() }
                    .disabled(!model.ready || model.limits.paused != nil)
            }
            HStack(spacing: 6) {
                CamMetricChip(value: "\(model.limits.failures)/\(UnlockGuard.maximumFailures)", systemImage: "xmark.circle",
                              detail: trf("Failed matches in a row: %lld of %lld", model.limits.failures, UnlockGuard.maximumFailures),
                              attention: model.limits.failures > 0)
                CamMetricChip(value: trf("%lld s", model.scanSeconds), systemImage: "timer",
                              detail: trf("Face scan time: %lld seconds", model.scanSeconds), widest: [trf("%lld s", 30)])
                CamMetricChip(value: model.enrolled ? "\(model.sampleCount)" : "–", systemImage: "faceid",
                              detail: model.enrolled ? trf("%lld face samples", model.sampleCount) : tr("Not enrolled"))
            }
        }
    }
}

// MARK: - Settings panes

struct UnlockPane: View {
    @Bindable var model: AppModel

    var body: some View {
        CamSettingsPane {
            Section {
                CamStatusLabel(model.status.title, systemImage: model.status.symbol, tone: model.status.tone, font: .title3.weight(.semibold))
                Text(tr("After the Mac locks, open the lid, tap Shift or move the mouse, then look at the camera. Your face must match in the centre of the frame, and you blink or turn your head a little. A still photo is blocked at a basic level; a video or a mask can get through."))
                    .foregroundStyle(.secondary)
                if let pauseText = model.pauseText { CamNoticeCard(tone: .warning, systemImage: "pause.circle", title: pauseText) }
            }

            Section(tr("Setup")) {
                StatusRow(title: tr("Camera"), ok: model.cameraAllowed, detail: model.cameraAllowed ? tr("Allowed") : tr("Not allowed"))
                if !model.cameraAllowed {
                    Button(model.camera == .notDetermined ? tr("Allow Camera") : tr("Open Camera Settings")) {
                        if model.camera == .notDetermined { model.requestCamera() } else { openPrivacy("Privacy_Camera") }
                    }
                }
                StatusRow(title: tr("Accessibility (typing the password)"), ok: model.trusted,
                          detail: model.trusted ? tr("Allowed") : tr("Not allowed"))
                if !model.trusted {
                    HStack {
                        Button(tr("Request Accessibility")) { model.requestTrust() }
                        Button(tr("Check Again")) { model.refresh() }
                    }
                    Text(tr("After you turn on cam-face in System Settings › Privacy & Security › Accessibility, you may need to quit and reopen the app."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                StatusRow(title: tr("Face model"), ok: model.modelReady, detail: model.modelReady ? tr("Installed") : tr("Not installed"))
                StatusRow(title: tr("Face"), ok: model.enrolled,
                          detail: model.enrolled ? trf("%lld samples", model.sampleCount) : tr("Not enrolled"))
                StatusRow(title: tr("Login password"), ok: model.passwordSaved, detail: model.passwordSaved ? tr("Saved") : tr("Not saved"))
                StatusRow(title: tr("Launch at login"), ok: model.loginItem == .enabled,
                          detail: model.loginItem == .enabled ? tr("On") : tr("Off"))
                if !model.modelReady || !model.enrolled {
                    Button(tr("Set Up Face…")) { model.showSettings(.face) }
                } else if !model.passwordSaved {
                    Button(tr("Save Password…")) { model.showSettings(.password) }
                } else if model.loginItem != .enabled {
                    Button(tr("Turn On Launch at Login")) { model.setLoginItem(true) }
                    Text(tr("cam-face unlocks only while it runs. Opening it at login keeps face unlock ready after a restart."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(tr("Unlock with your face"), isOn: $model.enabled).disabled(!model.setupComplete)
                    .accessibilityLabel(tr("Unlock with your face"))
                Picker(tr("Face scan time"), selection: $model.scanSeconds) {
                    ForEach(AppModel.scanChoices, id: \.self) { Text(trf("%lld seconds", $0)).tag($0) }
                }
                LabeledContent(tr("Failed matches in a row"), value: "\(model.limits.failures)/\(UnlockGuard.maximumFailures)")
                LabeledContent(tr("Last attempt"), value: model.attemptText)
                Button(tr("Lock Screen to Try")) { model.lockNow() }
                    .disabled(!model.ready || model.limits.paused != nil)
            } header: {
                Text(tr("Unlock"))
            } footer: {
                Text(tr("The camera scans by itself when you open the lid or the Lock Screen lights up again. After you lock the Mac yourself, tap a key or move the mouse to start a scan."))
            }
        }
    }

    private func openPrivacy(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(url) }
    }
}

struct FacePane: View {
    @Bindable var model: AppModel
    @State private var choosingModel = false

    var body: some View {
        CamSettingsPane {
            if !model.modelReady {
                Section(tr("Face model")) {
                    CamNoticeCard(tone: .warning, systemImage: "arrow.down.circle",
                                  title: tr("The face model isn’t installed"),
                                  message: tr("cam-face needs the FaceLiVTv2-S model (18 MB, CC BY-SA 4.0). It is downloaded from the project’s GitHub release and checked against pinned hashes before use."),
                                  actionTitle: model.modelBusy ? nil : tr("Download"), onAction: model.downloadModel)
                    HStack {
                        if model.modelBusy { ProgressView().controlSize(.small).accessibilityLabel(tr("Downloading the face model")) }
                        Spacer()
                        Button(tr("Choose File…")) { choosingModel = true }.disabled(model.modelBusy)
                    }
                    if let note = model.modelMessage { Text(note).foregroundStyle(.secondary) }
                }
            }

            Section(tr("Face")) {
                StatusRow(title: tr("Face samples"), ok: model.enrolled,
                          detail: model.enrolled ? trf("%lld samples in the Keychain", model.sampleCount) : tr("Not enrolled"))
                if let session = model.session, model.activity != .unlocking {
                    if model.activity == .enrolling {
                        FaceIDRing(session: session, covered: model.covered, marker: model.marker, centerCount: model.centerCount)
                            .frame(maxWidth: .infinity)
                    } else {
                        PreviewView(session: session, boxes: model.boxes, imageSize: model.imageSize)
                            .frame(minHeight: 240).clipShape(.rect(cornerRadius: 8))
                            .accessibilityLabel(tr("Camera preview"))
                    }
                }
                if model.activity == .testing, let score = model.score {
                    LabeledContent(tr("Latest frame score"), value: trf("%@ (threshold %@)", String(format: "%.2f", score), String(format: "%.2f", MatchPolicy.threshold)))
                }
                Text(model.message)
                    .font(model.activity == .enrolling ? .title3.weight(.semibold) : .body)
                    .foregroundStyle(model.activity == .enrolling ? .primary : .secondary)
                    .frame(maxWidth: .infinity, alignment: model.activity == .enrolling ? .center : .leading)
                    .multilineTextAlignment(model.activity == .enrolling ? .center : .leading)
                HStack {
                    Button(model.enrolled ? tr("Enroll Again") : tr("Enroll Face")) { model.enroll() }
                        .disabled(model.busy || !model.cameraAllowed || !model.modelReady)
                    Button(tr("Test Recognition")) { model.test() }
                        .disabled(model.busy || !model.enrolled || !model.cameraAllowed || !model.modelReady)
                    Button(tr("Stop")) { model.stop() }.disabled(model.activity != .enrolling && model.activity != .testing)
                    Spacer()
                    Button(tr("Remove Samples"), role: .destructive) { model.forget() }.disabled(!model.enrolled || model.busy)
                }
            }
        }
        .fileImporter(isPresented: $choosingModel, allowedContentTypes: [.zip, .folder]) { result in
            if case .success(let url) = result {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                model.importModel(url)
            }
        }
    }
}

struct PasswordPane: View {
    @Bindable var model: AppModel
    @State private var password = ""

    var body: some View {
        CamSettingsPane {
            Section {
                StatusRow(title: trf("Password of %@", NSUserName()), ok: model.passwordSaved,
                          detail: model.passwordSaved ? tr("Saved in the Keychain") : tr("Not saved"))
                HStack {
                    SecureField(tr("Mac login password"), text: $password, prompt: Text(tr("Enter password")))
                        .onSubmit(save)
                    Button(tr("Check and Save"), action: save).disabled(password.isEmpty)
                }
                if let note = model.passwordMessage { Text(note).foregroundStyle(.secondary) }
                Button(tr("Remove Saved Password"), role: .destructive) { model.removePassword() }.disabled(!model.passwordSaved)
            } header: {
                Text(tr("Login password"))
            } footer: {
                Text(tr("The password is checked against your account before it is saved, stored in the login Keychain and typed at the Lock Screen only after your face matches."))
            }
        }
    }

    private func save() {
        guard !password.isEmpty else { return }
        model.savePassword(password)
        password = ""
    }
}

struct ActivityPane: View {
    let model: AppModel
    private let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/cam-face.log")

    var body: some View {
        VStack(spacing: 0) {
            if model.entries.isEmpty {
                CamEmptyState(systemImage: "list.bullet.rectangle", title: tr("No events yet"),
                              message: tr("The log holds events, counts and scores only: no images, vectors or passwords."))
            } else {
                List(model.entries.suffix(200).reversed()) { entry in
                    Text(entry.text).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            Divider()
            HStack {
                Text(tr("No images, vectors or passwords are logged.")).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Show Log in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([logURL]) }
            }
            .padding(12)
        }
    }
}

// MARK: - Settings

/// Settings panes, General first and Updates last (Cam Design System).
enum SettingsPane: String, CaseIterable {
    case general, unlock, face, password, activity, updates
    var title: String {
        switch self {
        case .general: tr("General")
        case .unlock: tr("Unlock")
        case .face: tr("Face")
        case .password: tr("Password")
        case .activity: tr("Activity")
        case .updates: tr("Updates")
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .unlock: "faceid"
        case .face: "person.crop.circle"
        case .password: "key"
        case .activity: "list.bullet.rectangle"
        case .updates: "arrow.down.circle"
        }
    }
}

/// One Settings pane, rebuilt when the language changes so every string follows it.
struct SettingsPaneView: View {
    @Bindable var model: AppModel
    let pane: SettingsPane

    var body: some View {
        Group {
            switch pane {
            case .general: GeneralSettings(model: model)
            case .unlock: UnlockPane(model: model)
            case .face: FacePane(model: model)
            case .password: PasswordPane(model: model)
            case .activity: ActivityPane(model: model)
            case .updates: UpdateSettings(model: model, updates: model.updates)
            }
        }
        .id(model.language)
        .frame(minWidth: CamSettings.minimumSize.width, maxWidth: .infinity, minHeight: CamSettings.minimumSize.height, maxHeight: .infinity)
    }
}

struct GeneralSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        CamSettingsPane {
            CamAppSection(language: $model.language,
                          launchAtLogin: Binding(get: { model.loginItem == .enabled }, set: { model.setLoginItem($0) }),
                          launchHelp: tr("Open cam-face at login so face unlock is ready after a restart"),
                          showInMenuBar: ("cam-face", $model.showInMenuBar)) {
                if model.loginItem == .requiresApproval {
                    Text(tr("Allow cam-face in System Settings › General › Login Items.")).font(.caption).foregroundStyle(.secondary)
                }
            }
            CamQuitSection(appName: "cam-face",
                           note: tr("cam-face runs in the background. Closing this window keeps face unlock working. After you quit, only your password unlocks the Mac until you open cam-face again."),
                           quit: { NSApp.terminate(nil) })
        }
    }
}

struct UpdateSettings: View {
    let model: AppModel
    @ObservedObject var updates: UpdateController

    var body: some View {
        CamSettingsPane {
            CamUpdatesSettings(automaticChecks: Binding(get: { updates.automaticChecks }, set: { updates.setAutomaticChecks($0) })) {
                CamUpdatesView(identity: .camFace, snapshot: updates.snapshot, canCheck: updates.canCheck,
                               canInstall: updates.canInstall,
                               describe: { reason, _ in reason == "cameraBusy" ? tr("Installing waits until the camera stops scanning or enrolling.") : nil },
                               onCheck: updates.check, onInstall: { updates.installAvailable(consented: $0) })
            }
        }
    }
}
