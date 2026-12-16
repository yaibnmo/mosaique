import SwiftUI
import AppKit
import Darwin

// All copies share a lock, including copies in Downloads. The kernel releases it on exit/crash.
final class InstanceLock {
    enum Outcome { case acquired(InstanceLock), held, unavailable }
    private let descriptor: Int32
    private init(descriptor: Int32) { self.descriptor = descriptor }
    static func acquire() -> Outcome {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Mosaïque", isDirectory: true)
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) } catch { return .unavailable }
        let descriptor = Darwin.open(root.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return .unavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(descriptor); return .held }
        return .acquired(InstanceLock(descriptor: descriptor))
    }
    deinit { flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
}

extension Notification.Name {
    /// Posted by a second copy that is about to quit: the running one shows itself instead.
    static let mosaiqueReopen = Notification.Name("io.github.yaibnmo.mosaique.reopen")
}

@main enum MosaiqueMain {
    static func main() {
        let app = NSApplication.shared
        let bundle = Bundle.main.bundleIdentifier ?? "io.github.yaibnmo.mosaique"
        let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
        let outcome = InstanceLock.acquire()
        var lock: InstanceLock?
        switch outcome {
        case .acquired(let acquired): lock = acquired
        case .held: break
        // No lock file (Application Support unwritable): run anyway unless another copy is already running.
        case .unavailable: fputs("Verrou d’instance inaccessible ; Mosaïque démarre sans.\n", stderr)
        }
        if case .held = outcome { handOff(to: other); return }
        if let other { handOff(to: other); return }
        // `pkill`, the install script or a logout: quit cleanly so Focus and Clean Space give the windows back.
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminate.setEventHandler { NSApp.terminate(nil) }
        terminate.resume()
        let delegate = AppDelegate(); app.delegate = delegate
        withExtendedLifetime((lock, delegate, terminate)) { app.run() }
    }

    /// A second launch (another copy, `open -n`): the running Mosaïque opens its window, this one quits.
    private static func handOff(to other: NSRunningApplication?) {
        if let other { NSApp.yieldActivation(to: other) }
        DistributedNotificationCenter.default().postNotificationName(.mosaiqueReopen, object: nil, userInfo: nil, deliverImmediately: true)
        fputs("Mosaïque est déjà ouverte : elle affiche ses réglages.\n", stderr)
    }
}

/// Brings Mosaïque's windows forward and, once they are all closed, gives the focus back to the app the user was in.
/// Mosaïque has no Dock icon and is not in ⌘⇥: without this the user is left in an app with no window.
enum AppFocus {
    private static var previous: NSRunningApplication?

    static func bringForward(_ window: NSWindow) {
        if !NSApp.isActive, let front = NSWorkspace.shared.frontmostApplication, front != .current { previous = front }
        if window.isMiniaturized { window.deminiaturize(nil) }
        // Activation is cooperative since macOS 14 and may be declined: the window still comes to the front.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// Call when one of Mosaïque's windows has closed or been ordered out.
    static func windowClosed(_ closing: NSWindow) {
        DispatchQueue.main.async {
            let others = NSApp.windows.contains { $0 !== closing && $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.titled) && !($0 is NSPanel) }
            guard !others else { return }
            let target = previous; previous = nil
            guard NSApp.isActive else { return }
            if let target, !target.isTerminated {
                NSApp.yieldActivation(to: target)
                if target.activate(from: .current, options: []) { return }
            }
            NSApp.deactivate()
        }
    }
}

/// Mosaïque lives in the menu bar: no Dock icon. Settings and the tour bring it forward when open.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let engine = WindowEngine()
    private var menuBar: MenuBarController!
    private var tabView: TabViewController!
    private var reopenObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMainMenu()
        IconStyles.apply(engine.iconStyle)
        menuBar = MenuBarController(engine: engine)
        menuBar.openSettings = { [weak self] page in self?.openSettings(page) }
        tabView = TabViewController(engine: engine)
        engine.showSettings = { [weak self] page in self?.openSettings(page) }
        engine.overviewStep = { [weak self] step in self?.tabView.open(step: step) }
        engine.showOverview = { [weak self] in self?.tabView.open(step: 1) }
        engine.didUpdate = { [weak self] in self?.menuBar.refresh() }
        reopenObserver = DistributedNotificationCenter.default().addObserver(forName: .mosaiqueReopen, object: nil, queue: .main) { [weak self] _ in
            self?.reopen()
        }
        // The tour runs on the first launch; nothing moves until it ends with "Ranger mon espace".
        if !engine.setupDone && !engine.qaMode { TourController.shared.show(engine: engine) }
    }
    /// Opening Mosaïque again (Finder, Spotlight, Launchpad) shows the tour until setup is done, then the settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { reopen(); return false }
    func applicationWillTerminate(_ notification: Notification) {
        if let reopenObserver { DistributedNotificationCenter.default().removeObserver(reopenObserver) }
        menuBar?.close(animated: false)
        // Synchronous: an animated restore would still be running when the process exits.
        engine.prepareForQuit()
    }
    private func reopen() {
        menuBar?.close(animated: false)
        if !engine.setupDone && !engine.qaMode { TourController.shared.show(engine: engine) } else { openSettings(nil) }
    }
    private func openSettings(_ page: String?) { SettingsWindowController.shared.show(engine: engine, page: page) }
    private func setupMainMenu() {
        let menu = NSMenu(), appMenu = NSMenu(), item = NSMenuItem()
        menu.addItem(item); item.submenu = appMenu
        let settings = NSMenuItem(title: "Réglages…", action: #selector(showSettingsMenu), keyEquivalent: ","); settings.target = self; appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Fermer la fenêtre", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Réduire", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        appMenu.addItem(withTitle: "Quitter Mosaïque", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenuItem(); let editMenu = NSMenu(title: "Édition"); edit.submenu = editMenu; menu.addItem(edit)
        editMenu.addItem(withTitle: "Annuler", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Couper", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copier", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Coller", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Tout sélectionner", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
    }
    @objc private func showSettingsMenu() { openSettings(nil) }
}
