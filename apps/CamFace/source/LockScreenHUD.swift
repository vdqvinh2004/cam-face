import AppKit
import SwiftUI

// A Face ID badge at the top centre of the Lock Screen, just below the notch, while CamFace scans.
// It stays a separate badge (not part of the notch) so the notch stays free.
// macOS has no public API for drawing above the Lock Screen: the window is moved into a private
// SkyLight space at the "notification centre at screen lock" level, as lock-screen widgets do.
// shortcut: private SkyLight API, unverified on macOS 27; if it fails, the badge simply stays hidden
// behind the Lock Screen and unlocking is unaffected.

enum BadgeState: Equatable, Sendable {
    case scanning, guidance(ScanGuidance.Hint), matched, failed(String)
}

struct LockScreenBadge: View {
    let state: BadgeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var symbol: String { state == .matched ? "checkmark.circle" : "faceid" }
    private var tint: Color {
        switch state {
        case .scanning, .guidance: .white
        case .matched: .green
        case .failed: .red
        }
    }
    private var label: String {
        switch state {
        case .scanning, .guidance(.scanning): tr("Scanning")
        case .guidance(.lighting): tr("Adjust lighting")
        case .guidance(.center): tr("Face the camera")
        case .guidance(.closer): tr("Move closer")
        case .guidance(.blink): tr("Blink or turn")
        case .matched: tr("Recognized")
        case .failed(let text): text
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(tint)
                .symbolEffect(.pulse, options: .repeating, isActive: (state == .scanning || state == .guidance(.scanning)) && !reduceMotion)
                .contentTransition(.symbolEffect(.replace))
            Text(label)
                .multilineTextAlignment(.center)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
        }
        .frame(width: LockScreenHUD.size.width, height: LockScreenHUD.size.height)
        // Solid backing: behind-window materials cannot sample the Lock Screen of another process. Reduce Transparency
        // makes it opaque and Increase Contrast outlines it (CamKit DESIGN.md, Apple standards).
        .background(Color.black.opacity(reduceTransparency ? 1 : 0.45), in: .rect(cornerRadius: 20))
        .overlay {
            if contrast == .increased { RoundedRectangle(cornerRadius: 20).strokeBorder(Color.white.opacity(0.7), lineWidth: 1) }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: state)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("CamFace: \(label)")
    }
}

/// Never key or main, ignores the mouse: keystrokes at the Lock Screen must keep going to its password field.
private final class BadgePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor final class LockScreenHUD {
    nonisolated static let size = CGSize(width: 136, height: 100)
    /// Gap between the bottom of the notch (or the top edge) and the badge.
    static let gap: CGFloat = 10
    private var panel: BadgePanel?
    private var host: NSHostingView<LockScreenBadge>?
    private var hideToken = 0
    private let sky = SkyLightSpace()
    /// False when the private SkyLight space could not be created: the badge then stays behind the Lock Screen.
    var aboveLockScreen: Bool { sky != nil }

    func show(_ state: BadgeState, hideAfter seconds: Double? = nil) {
        hideToken += 1
        let panel = panel ?? makePanel()
        // The built-in display (the one with a notch) if present.
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens.first
        if let screen { panel.setFrame(Self.frame(on: screen), display: false) }
        host?.rootView = LockScreenBadge(state: state)
        panel.orderFrontRegardless()
        sky?.adopt(panel)
        if let seconds {
            let token = hideToken
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                if token == self.hideToken { self.hide() }
            }
        }
    }

    func hide() {
        hideToken += 1
        panel?.orderOut(nil)
    }

    /// Horizontally centred, just below the notch (or the menu-bar height on screens without one).
    static func frame(on screen: NSScreen) -> CGRect {
        let f = screen.frame, top = max(screen.safeAreaInsets.top, 24)
        return CGRect(x: f.midX - size.width/2, y: f.maxY - top - gap - size.height, width: size.width, height: size.height)
    }

    private func makePanel() -> BadgePanel {
        let panel = BadgePanel(contentRect: CGRect(origin: .zero, size: Self.size),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: LockScreenBadge(state: .scanning))
        host.frame = CGRect(origin: .zero, size: Self.size)
        panel.contentView = host
        self.panel = panel; self.host = host
        return panel
    }
}

/// A SkyLight space above the Lock Screen (private API, loaded at run time).
@MainActor private final class SkyLightSpace {
    private typealias Connection = @convention(c) () -> Int32
    private typealias Create = @convention(c) (Int32, Int32, UnsafeRawPointer?) -> UInt64
    private typealias SetLevel = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias Show = @convention(c) (Int32, CFArray) -> Int32
    private typealias AddWindows = @convention(c) (Int32, UInt64, CFArray, Int32) -> Int32
    /// kCGSSpaceAbsoluteLevelNotificationCenterAtScreenLock: above the Lock Screen (300).
    private static let level: Int32 = 400

    private let connection: Int32, space: UInt64
    private let addWindows: AddWindows

    init?() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW) else { return nil }
        func load<T>(_ name: String, as _: T.Type) -> T? { dlsym(handle, name).map { unsafeBitCast($0, to: T.self) } }
        guard let main = load("SLSMainConnectionID", as: Connection.self),
              let create = load("SLSSpaceCreate", as: Create.self),
              let setLevel = load("SLSSpaceSetAbsoluteLevel", as: SetLevel.self),
              let show = load("SLSShowSpaces", as: Show.self),
              let add = load("SLSSpaceAddWindowsAndRemoveFromSpaces", as: AddWindows.self) else { return nil }
        connection = main()
        space = create(connection, 1, nil)
        guard space != 0 else { return nil }
        _ = setLevel(connection, space, Self.level)
        _ = show(connection, [NSNumber(value: space)] as CFArray)
        addWindows = add
    }

    func adopt(_ window: NSWindow) {
        guard window.windowNumber > 0 else { return }
        _ = addWindows(connection, space, [NSNumber(value: window.windowNumber)] as CFArray, 7)
    }
}

/// `--hud-preview`: cycles the badge states without camera, Keychain or lock observers (visual QA).
@MainActor enum HUDPreview {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let hud = LockScreenHUD()
        Task { @MainActor in
            hud.show(.scanning); try? await Task.sleep(for: .seconds(2))
            for hint in [ScanGuidance.Hint.center, .lighting, .closer, .blink] {
                hud.show(.guidance(hint)); try? await Task.sleep(for: .seconds(2))
            }
            hud.show(.matched); try? await Task.sleep(for: .seconds(2))
            hud.show(.failed(tr("No match"))); try? await Task.sleep(for: .seconds(2))
            exit(0)
        }
        app.run()
    }
}
