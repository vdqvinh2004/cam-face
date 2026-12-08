import AppKit
import CamKit
import SwiftUI

// cam-face lives in the menu bar, like CamLid (Cam Design System): no Dock icon. Left-click shows the dashboard,
// right-click or Control-click shows the menu, and Settings is a native preference window with a toolbar.
// Face unlock works only while the app runs; Launch at login keeps it running after a restart.

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var settings: CamSettingsWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        popover.behavior = .transient
        let dashboard = NSHostingController(rootView: DashboardView(model: model, updates: model.updates) { [weak self] in
            self?.showSettings($0)
        })
        dashboard.sizingOptions = .preferredContentSize
        popover.contentViewController = dashboard
        model.showSettings = { [weak self] in self?.showSettings($0) }
        observe()
        // First launch, or setup not finished: show where to start. A login launch after setup shows nothing.
        if !model.setupComplete { showSettings(.unlock) }
    }

    /// Opening cam-face again (Finder, Spotlight) while it runs shows Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings(nil)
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
        let label = trf("cam-face: %@", status.title)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = model.setupComplete && !model.enabled
        button.toolTip = label
        button.setAccessibilityLabel(label)
        statusItem.isVisible = model.showInMenuBar
        if !model.showInMenuBar { popover.performClose(nil) }
        _ = model.language   // menus and Settings labels follow a language change
        NSApp.mainMenu = applicationMenu()
        settings?.refreshLabels()
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            let wasShown = popover.isShown
            popover.performClose(nil)
            // Closing the dashboard hands focus back to another app, and that switch would close a menu opened at
            // once (CamLid, 2026-12-04), so the menu waits a moment.
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasShown ? 0.3 : 0)) { [weak self] in
                MainActor.assumeIsolated { self?.popUpStatusMenu() }
            }
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            model.refresh()
            bringToFront()   // the dashboard takes keyboard focus only while cam-face is active
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func popUpStatusMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()
        let unlock = item(tr("Unlock with Your Face"), #selector(toggleUnlock))
        unlock.state = model.enabled ? .on : .off
        unlock.isEnabled = model.setupComplete
        menu.addItem(unlock)
        let lock = item(tr("Lock Screen to Try"), #selector(lockNow))
        lock.isEnabled = model.ready && model.limits.paused == nil
        menu.addItem(lock)
        menu.addItem(.separator())
        menu.addItem(item(tr("Settings…"), #selector(openSettings), key: ","))
        menu.addItem(item(tr("Activity…"), #selector(openActivity)))
        menu.addItem(item(tr("Check for Updates…"), #selector(checkForUpdates)))
        menu.addItem(item(tr("About cam-face"), #selector(about)))
        menu.addItem(.separator())
        menu.addItem(item(tr("Quit cam-face"), #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
    }

    // MARK: Menus

    private func item(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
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

    @objc private func toggleUnlock() { model.enabled.toggle() }
    @objc private func lockNow() { model.lockNow() }
    @objc private func openSettings() { showSettings(nil) }
    @objc private func openActivity() { showSettings(.activity) }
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
        popover.performClose(nil)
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

