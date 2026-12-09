import AppKit
import CamKit
import Combine
import SwiftUI

// cam-face lives in the menu bar (Cam Design System): no Dock icon. Any click on its icon opens one short menu
// (Settings, Activity, Check for Updates, About, Quit); Settings is a native preference window with a toolbar.
// A release found by the update check adds "Update to x.y.z…" on top of the menu and a dot on the icon. With the
// icon hidden, it shows in Settings › Updates, which opening cam-face again goes to while an update waits.
// Face unlock works only while the app runs; Launch at login keeps it running after a restart.

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var settings: CamSettingsWindow?
    private var updateWatch: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.showSettings = { [weak self] in self?.showSettings($0) }
        observe()
        // UpdateController is an ObservableObject, outside the observation tracking above. @Published sends before
        // the value is set, so the render runs on the next turn.
        updateWatch = model.updates.$snapshot.removeDuplicates().sink { [weak self] snapshot in
            Task { @MainActor in
                self?.model.updateSnapshot = snapshot
                self?.renderStatusItem()
            }
        }
        // First launch, or setup not finished: show where to start. A login launch after setup shows nothing.
        if !model.setupComplete { showSettings(.unlock) }
    }

    /// Opening cam-face again (Finder, Spotlight) while it runs shows Settings, at Updates while an update waits.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings(availableUpdate != nil ? .updates : nil)
        return false
    }

    // MARK: Status item

    /// Re-renders the status item whenever a value it reads changes.
    private func observe() {
        withObservationTracking { renderStatusItem() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func renderStatusItem() {
        guard let button = statusItem.button else { return }
        let status = model.status
        // On: Face ID mark. Off: the same mark, dimmed. Paused or setup needed: a warning badge. Words go to VoiceOver.
        let symbol = model.ready && model.pauseText == nil || model.setupComplete && !model.enabled
            ? "faceid" : "person.crop.circle.badge.exclamationmark"
        let update = availableUpdate
        let label = trf("cam-face: %@", status.title) + (update.map { ", " + trf("update %@ available", $0) } ?? "")
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image?.isTemplate = true
        button.image = update != nil ? image.map(Self.withDot) : image
        button.appearsDisabled = model.setupComplete && !model.enabled
        button.toolTip = label
        button.setAccessibilityLabel(label)
        statusItem.isVisible = model.showInMenuBar
        _ = model.language   // menus and Settings labels follow a language change
        statusItem.menu = statusMenu()   // left and right click both open it
        NSApp.mainMenu = applicationMenu()
        settings?.refreshLabels()
    }

    /// The newer release the update check found, if any.
    private var availableUpdate: String? {
        let snapshot = model.updates.snapshot
        return snapshot.phase == .available ? snapshot.version : nil
    }

    /// The symbol with a dot at its top right, cut out of the mark so it reads at menu bar size. Still a template.
    private static func withDot(_ symbol: NSImage) -> NSImage {
        let size = symbol.size
        let image = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: rect)
            let d = size.width*0.30, gap = size.width*0.07
            let dot = NSRect(x: size.width - d, y: size.height - d, width: d, height: d)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -gap, dy: -gap)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = symbol.accessibilityDescription
        return image
    }

    private func statusMenu() -> NSMenu {
        let menu = NSMenu()
        if let version = availableUpdate {
            menu.addItem(item(trf("Update to %@…", version), #selector(openUpdates)))
            menu.addItem(.separator())
        }
        menu.addItem(item(tr("Settings…"), #selector(openSettings), key: ","))
        menu.addItem(item(tr("Activity…"), #selector(openActivity)))
        menu.addItem(item(tr("Check for Updates…"), #selector(checkForUpdates)))
        menu.addItem(item(tr("About cam-face"), #selector(about)))
        menu.addItem(.separator())
        menu.addItem(item(tr("Quit cam-face"), #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
        return menu
    }

    // MARK: Menus

    private func item(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        // macOS adds a symbol on its own to some items (a gear on Settings…); the owner wants the list text-only.
        if #available(macOS 27, *) { item.preferredImageVisibility = .hidden }
        return item
    }

    /// The menu bar shown while a cam-face window is active: About, Check for Updates…, Settings…, Quit, plus Edit
    /// (copy and paste in text fields) and Window.
    private func applicationMenu() -> NSMenu {
        let root = NSMenu()
        let app = NSMenu(title: "cam-face")
        app.addItem(item(tr("About cam-face"), #selector(about)))
        app.addItem(item(tr("Check for Updates…"), #selector(checkForUpdates)))
        app.addItem(.separator())
        app.addItem(item(tr("Settings…"), #selector(openSettings), key: ","))
        app.addItem(.separator())
        app.addItem(item(tr("Quit cam-face"), #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
        let edit = NSMenu(title: tr("Edit"))
        for (title, action, key) in [(tr("Undo"), Selector(("undo:")), "z"), (tr("Redo"), Selector(("redo:")), "Z"),
                                     (tr("Cut"), #selector(NSText.cut(_:)), "x"), (tr("Copy"), #selector(NSText.copy(_:)), "c"),
                                     (tr("Paste"), #selector(NSText.paste(_:)), "v"),
                                     (tr("Select All"), #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(NSMenuItem(title: title, action: action, keyEquivalent: key))   // nil target: the focused field
        }
        let window = NSMenu(title: tr("Window"))
        window.addItem(NSMenuItem(title: tr("Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        for submenu in [app, edit, window] {
            let holder = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            holder.submenu = submenu
            root.addItem(holder)
        }
        return root
    }

    @objc private func openSettings() { showSettings(nil) }
    @objc private func openActivity() { showSettings(.activity) }
    /// The Update button lives in Settings › Updates, which also asks first when a scan would be ended.
    @objc private func openUpdates() { showSettings(.updates) }
    @objc private func checkForUpdates() {
        showSettings(.updates)
        model.updates.check()
    }
    @objc private func about() {
        CamAbout.show(tagline: tr("Unlocks your own Mac with your face, on this Mac only."), link: CamAppIdentity.camFace.repositoryURL)
    }

    // MARK: Settings window

    /// Shows Settings at `pane`, or at the last pane shown. The window is CamKit's, the same as every Cam app's.
    func showSettings(_ pane: SettingsPane?) {
        let settings = self.settings ?? makeSettings()
        if let pane { settings.select(pane.rawValue) }
        bringToFront()
        settings.window.makeKeyAndOrderFront(nil)
    }

    private func makeSettings() -> CamSettingsWindow {
        let panes = SettingsPane.allCases.map { pane in CamSettingsWindow.Pane(id: pane.rawValue, symbol: pane.symbol) { pane.title } }
        let stored = UserDefaults.standard.string(forKey: "settingsPane") ?? SettingsPane.unlock.rawValue
        let settings = CamSettingsWindow(name: "cam-face", panes: panes, selected: stored) { [model] id in
            SettingsPaneView(model: model, pane: SettingsPane(rawValue: id) ?? .unlock)
        }
        // Remembers the last pane, like CamLid. Closing the window keeps cam-face running.
        settings.onClose = { UserDefaults.standard.set($0, forKey: "settingsPane") }
        self.settings = settings
        return settings
    }

    /// A menu bar app is not active by itself, and cooperative `activate()` is refused while another app is frontmost
    /// (CamLid, macOS 26), so this asks to be frontmost. The protocol call avoids the deprecation warning.
    private func bringToFront() {
        (NSApp as LegacyActivation).activate(ignoringOtherApps: true)
    }
}

@MainActor private protocol LegacyActivation { func activate(ignoringOtherApps: Bool) }
extension NSApplication: LegacyActivation {}

