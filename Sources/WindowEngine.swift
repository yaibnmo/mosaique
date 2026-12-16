import AppKit
import ApplicationServices
import Carbon
import Combine
import ServiceManagement

/// The window server's Space calls (SkyLight, formerly CoreGraphics Services), resolved at run time.
/// Missing: every screen is in Space 0 and nothing is full screen.
private enum Spaces {
    private typealias Connection = @convention(c) () -> Int32
    private typealias CurrentSpace = @convention(c) (Int32, CFString) -> UInt64
    private typealias SpaceType = @convention(c) (Int32, UInt64) -> Int32
    private static let connection = privateSymbol(["SLSMainConnectionID", "CGSMainConnectionID"], as: Connection.self)
    private static let currentSpace = privateSymbol(["SLSManagedDisplayGetCurrentSpace", "CGSManagedDisplayGetCurrentSpace"], as: CurrentSpace.self)
    private static let spaceType = privateSymbol(["SLSSpaceGetType", "CGSSpaceGetType"], as: SpaceType.self)
    static func current(_ uuid: String) -> UInt64 {
        guard let connection, let currentSpace else { return 0 }
        return currentSpace(connection(), uuid as CFString)
    }
    /// Type 4 is a full-screen app's Space.
    static func isFullScreen(_ space: UInt64) -> Bool {
        guard space != 0, let connection, let spaceType else { return false }
        return spaceType(connection(), space) == 4
    }
}

/// A screen in the macOS Space currently shown on it. Layout choices and sizes belong to this pair.
struct DisplayOption: Identifiable, Equatable {
    let id: String
    let uuid: String
    let space: UInt64
    let name: String
    /// Usable area (below the menu bar, beside the Dock), in Accessibility coordinates.
    let frame: CGRect
    /// A full-screen app's Space: nothing is tiled there and no overlay may cover it.
    var fullScreen = false
}

struct WindowRow: Identifiable {
    let id: Int
    let app: String
    let title: String
    let minimized: Bool
    let floating: Bool
    let waiting: Bool
    let screen: String
    let screenID: String
    let frame: CGRect
    let icon: NSImage?
    let pid: pid_t
}

struct PreviewPane: Identifiable {
    let id: Int
    /// Position inside the screen, from 0 to 1.
    let unit: CGRect
    let app: String
    let icon: NSImage?
    let active: Bool
    let stackCount: Int
    let focus: Bool
}

struct ShortcutInfo: Identifiable {
    let id: String
    let category: String
    let action: String
    let keys: [String]
}

struct MinimumRow: Identifiable, Equatable {
    let id: String
    let name: String
    let width: Double
    let height: Double
}

struct ActivityStats: Codable, Equatable {
    var weekStart = ActivityStats.currentWeek()
    var placed = 0
    var keyboard = 0.0
    var mouse = 0.0
    var features: [String: Int] = [:]
    static func currentWeek() -> Date { Calendar(identifier: .iso8601).dateInterval(of: .weekOfYear, for: Date())?.start ?? Date() }
    /// The reference estimate: 4 s per window placed, 2 s per shortcut or mouse move.
    var secondsSaved: Double { Double(placed) * 4 + (keyboard + mouse) * 2 }
}

enum StatusKind { case active, paused, off, attention }

final class WindowEngine: ObservableObject {
    // MARK: Settings (saved)
    @Published private(set) var autoStart = true
    @Published var setupDone = false { didSet { persist(); updateHotkeys() } }
    @Published var gap: Double = 8 { didSet { if oldValue != gap { persist(); arrange() } } }
    @Published var defaultKind: LayoutKind = .grid { didSet { persist(); arrange() } }
    @Published var defaultCapacity = 3 { didSet { persist(); arrange() } }
    @Published var whenFull = "stack" { didSet { persist(); arrange() } }
    @Published var moveIntoFull = "swap" { didSet { persist() } }
    /// A plain drag of a tiled window onto another tile swaps them (⌥ stacks). Off: only ⌘ (or ⌃) drags rearrange.
    @Published var dragSwaps = true { didSet { persist() } }
    @Published var hoverFocus = false { didSet { persist() } }
    @Published var quickActions = true { didSet { persist(); updateDecorations() } }
    @Published var floatRules: [FloatRule] = [] { didSet { catalog.floatRules = floatRules; persist(); arrange() } }
    @Published var borderWidth = 3.0 { didSet { persist(); arrange() } }
    @Published var highlight = "none" { didSet { persist(); arrange(); updateDecorations() } }
    @Published var tintName = "accent" { didSet { persist(); updateDecorations() } }
    @Published var customColor = NSColor.systemTeal { didSet { persist(); updateDecorations() } }
    @Published var dimAmount = 0.5 { didSet { persist(); updateDecorations() } }
    @Published var blurOthers = true { didSet { persist(); updateDecorations() } }
    @Published var cleanBackground = "graphite" { didSet { persist(); cleanPanel.color(cleanColor) } }
    @Published var iconStyle = "washi" { didSet { persist() } }
    @Published var shortcutsEnabled = true { didSet { persist(); installHotkeys() } }
    @Published var exclusions: Set<String> = [] { didSet { applyExclusions(); persist() } }
    @Published var removedDefaults: Set<String> = [] { didSet { applyExclusions(); persist() } }
    @Published var roomCardMuted: Set<String> = [] { didSet { persist() } }
    @Published var countActivity = true { didSet { persist() } }
    @Published var activity = ActivityStats()
    @Published var displaySettings: [String: DisplaySettings] = [:]
    /// When each screen-in-a-Space was last shown: the stalest per-Space settings go first when they pile up.
    private var displaySeen: [String: Date] = [:]

    // MARK: State
    @Published var enabled = false { didSet { if oldValue != enabled { updateHotkeys() } } }
    @Published var trusted = AXIsProcessTrusted() { didSet { if oldValue != trusted { updateHotkeys() } } }
    @Published var message = ""
    @Published var shortcutIssue = ""
    @Published var unavailableShortcuts: [String] = []
    @Published var secureInput = false
    @Published var focusActive = false
    @Published var noPeek = false { didSet { updateDecorations() } }
    @Published private(set) var cleanSpace = false
    @Published var displays: [DisplayOption] = []
    @Published var selectedDisplay = ""
    @Published var windowRows: [WindowRow] = []
    @Published var pendingRule: FloatRule?
    @Published var loginMessage = ""
    @Published var minimumRows: [MinimumRow] = []
    @Published var testReport = ""

    var showSettings: ((String?) -> Void)?
    var showOverview: (() -> Void)?
    var overviewStep: ((Int) -> Void)?
    var didUpdate: (() -> Void)?

    let catalog = WindowCatalog()
    let qaMode = ProcessInfo.processInfo.arguments.contains("--qa-mode")

    static let defaultExclusions: [(bundle: String, name: String)] = [
        ("com.apple.ScreenContinuity", "Recopie de l’iPhone"), ("com.apple.iphonesimulator", "Simulator"), ("com.apple.calculator", "Calculette"),
        ("com.apple.systempreferences", "Réglages Système"), ("com.apple.Stickies", "Stickies"), ("com.apple.clock", "Horloge"),
        ("com.apple.PhotoBooth", "Photo Booth"), ("com.apple.QuickTimePlayerX", "QuickTime Player"), ("com.apple.Magnifier", "Loupe"),
        ("com.apple.DeskView", "Vue du bureau"), ("com.apple.DigitalColorMeter", "Colorimètre numérique"), ("com.apple.screenshot.launcher", "Capture d’écran"),
        ("com.apple.archiveutility", "Utilitaire d’archive"), ("com.apple.installer", "Programme d’installation"), ("com.apple.iOSAppInstaller", "Installation d’apps iOS"),
        ("com.apple.MigrateAssistant", "Assistant migration"), ("com.apple.CaptiveNetworkAssistant", "Connexion au Wi‑Fi"), ("com.apple.ProblemReporter", "Rapport « quitter inopinément »")]
    static let defaultExcludedNames: Set<String> = ["Desk View", "Vue du bureau", "Magnifier", "Loupe", "iOS App Installer"]

    private static let baseCatalog: [ShortcutInfo] = [
        ShortcutInfo(id: "left", category: "Déplacer", action: "Échanger avec la fenêtre à gauche", keys: ["⌃", "⌥", "←"]),
        ShortcutInfo(id: "right", category: "Déplacer", action: "Échanger avec la fenêtre à droite", keys: ["⌃", "⌥", "→"]),
        ShortcutInfo(id: "up", category: "Déplacer", action: "Échanger avec la fenêtre au-dessus", keys: ["⌃", "⌥", "↑"]),
        ShortcutInfo(id: "down", category: "Déplacer", action: "Échanger avec la fenêtre en dessous", keys: ["⌃", "⌥", "↓"]),
        ShortcutInfo(id: "primary", category: "Activer", action: "Rendre la fenêtre active principale", keys: ["⌃", "⌥", "↩"]),
        ShortcutInfo(id: "next", category: "Activer", action: "Activer la fenêtre suivante", keys: ["⌃", "⌥", "]"]),
        ShortcutInfo(id: "previous", category: "Activer", action: "Activer la fenêtre précédente", keys: ["⌃", "⌥", "["]),
        ShortcutInfo(id: "focusLeft", category: "Activer", action: "Activer la fenêtre à gauche", keys: ["⌃", "⌥", "⌘", "←"]),
        ShortcutInfo(id: "focusRight", category: "Activer", action: "Activer la fenêtre à droite", keys: ["⌃", "⌥", "⌘", "→"]),
        ShortcutInfo(id: "focusUp", category: "Activer", action: "Activer la fenêtre au-dessus", keys: ["⌃", "⌥", "⌘", "↑"]),
        ShortcutInfo(id: "focusDown", category: "Activer", action: "Activer la fenêtre en dessous", keys: ["⌃", "⌥", "⌘", "↓"]),
        ShortcutInfo(id: "stackNext", category: "Activer", action: "Afficher la fenêtre suivante de cette case", keys: ["⌃", "⌥", "`"]),
        ShortcutInfo(id: "stackPrevious", category: "Activer", action: "Afficher la fenêtre précédente de cette case", keys: ["⌃", "⌥", "⇧", "`"]),
        ShortcutInfo(id: "tabView", category: "Activer", action: "Voir toutes les fenêtres par écran et en choisir une", keys: ["⌥", "⇥"]),
        ShortcutInfo(id: "tabViewBack", category: "Activer", action: "Tab View, en arrière", keys: ["⌥", "⇧", "⇥"]),
        ShortcutInfo(id: "bigger", category: "Taille", action: "Agrandir la fenêtre active", keys: ["⌃", "⌥", "="]),
        ShortcutInfo(id: "smaller", category: "Taille", action: "Réduire la fenêtre active", keys: ["⌃", "⌥", "-"]),
        ShortcutInfo(id: "reset", category: "Taille", action: "Rétablir les tailles sur cet écran", keys: ["⌃", "⌥", "0"]),
        ShortcutInfo(id: "float", category: "Plus", action: "Faire flotter la fenêtre active, ou la ranger à nouveau", keys: ["⌃", "⌥", "F"]),
        ShortcutInfo(id: "alwaysFloat", category: "Plus", action: "Toujours faire flotter les fenêtres comme celle-ci", keys: ["⌃", "⌥", "⇧", "F"]),
        ShortcutInfo(id: "focus", category: "Plus", action: "Remplir l’écran avec la fenêtre active, ou la remettre", keys: ["⌃", "⌥", "Z"]),
        ShortcutInfo(id: "noPeek", category: "Plus", action: "Mode No peek", keys: ["⌃", "⌥", "D"]),
        ShortcutInfo(id: "clean", category: "Plus", action: "Rendre cet écran uni pour partager ou présenter", keys: ["⌃", "⌥", "P"]),
        ShortcutInfo(id: "count", category: "Plus", action: "Ranger 1 à 4 fenêtres sur cet écran", keys: ["⌃", "⌥", "⌘", "1–4"])]

    /// Shortcut list with the keys as printed on the current keyboard.
    static var shortcutCatalog: [ShortcutInfo] { baseCatalog.map(localized) }
    /// The keys of one shortcut as registered for the current keyboard ("⌃⌥@" for ⌃⌥` on a French layout); empty if unknown.
    static func shortcutKeys(_ catalogID: String) -> [String] { baseCatalog.first { $0.id == catalogID }.map(localized)?.keys ?? [] }
    private static func localized(_ info: ShortcutInfo) -> ShortcutInfo {
        guard let entry = hotkeyTable.first(where: { $0.catalog == info.id }), entry.char != nil, let last = info.keys.last else { return info }
        let code = KeyboardLayout.resolve(entry.char, fallback: entry.code)
        return ShortcutInfo(id: info.id, category: info.category, action: info.action, keys: info.keys.dropLast() + [KeyboardLayout.label(for: code, default: last)])
    }
    /// The printed keys the shortcuts are written with, and their US key codes (for labels inside texts).
    static var typedKeys: [(char: String, code: Int)] { hotkeyTable.compactMap { entry in entry.char.map { ($0, entry.code) } } }

    // MARK: Private state
    private var states: [String: StackLayout] = [:]
    private var plans: [String: TilePlan] = [:]
    private var windows: [TrackedWindow] = []
    private var originals: [Int: CGRect] = [:]
    /// Focus mode belongs to one screen in one Space (`screen`, a display id): only that pair is frozen.
    private struct FocusState { let window: TrackedWindow; let frame: CGRect; let screen: String; let uuid: String; let area: CGRect }
    private var focusSnapshot: FocusState?
    private var grips: [String: StackGrip] = [:]
    private let hud = StackHUD()
    private var hudPending: DispatchWorkItem?
    private var decorations: [String: DecorationPanel] = [:]
    private let glow = GlowPanel()
    private let cleanPanel = CleanSpacePanel()
    private let dropHighlight = DropHighlight()
    /// Clean Space covers one screen in one Space: `cleanDisplay` is that display id, `cleanUUID` its screen.
    private var cleanDisplay: String?
    private var cleanUUID: String?
    /// The window the Clean Space hole shows, and the hole last drawn (AX coordinates).
    private var cleanHoleID: Int?
    private var cleanHole: CGRect?
    /// The window Clean Space itself zoomed into Focus: only that Focus ends with it.
    private var cleanFocusID: Int?
    /// Windows that floated last layout because they could not fit: the same one gives way again on a tie.
    private var evicted: Set<Int> = []
    /// Last non-zero Space id seen per screen uuid (a 0 from the window server is a glitch, not a new Space).
    private var lastSpace: [String: UInt64] = [:]
    private var persistWork: DispatchWorkItem?
    private var refusalWork: DispatchWorkItem?
    private var decorationsPending = false
    private var lastTiled: Int?
    /// Order of windows in a stack's bar and for ⌃⌥`; set by dragging chips, otherwise the order they joined.
    private var stackRank: [Int: Int] = [:]
    private func barOrder(_ ids: [Int]) -> [Int] {
        ids.sorted { (stackRank[$0] ?? 1_000_000 + $0) < (stackRank[$1] ?? 1_000_000 + $1) }
    }
    private var lastExternalPID: pid_t?
    private var learned: [String: [Double]] = [:]
    private var roomCardShown: [String: Date] = [:]
    private var overflowNoticed: Set<Int> = []
    private var stackNoticeSeen = false
    /// Notices Mosaïque shows by itself give way to the one a user action just showed (one notice per action).
    private var lastNotice = Date.distantPast
    private var plainDragNoticed = false
    /// The active window found by the last refresh, for checks that run at every tick (no Accessibility round trip).
    private var lastActiveID: Int?
    /// No peek holes found by the last decoration pass (AX coordinates), reused while a window is dragged.
    private var peekCache: [CGRect] = []
    private var lastLiveVeil = Date.distantPast
    /// Screens and their full frames: only a change there (not the Dock or the menu bar) holds the layout.
    private var screenKey = ""
    private var loading = true
    private var testing = false
    private var dirty = true
    private var running = false
    private var lastScan = Date.distantPast
    private var lastSignature = ""
    private var knownIDs: [String: Set<Int>] = [:]
    /// A full Accessibility scan is asked for (notification, command); otherwise only when the window list changed.
    private var scanNeeded = true
    private var lastFullScan = Date.distantPast
    /// After wake or a display change, macOS moves windows around for a moment: layout waits until then.
    private var holdUntil = Date.distantPast
    private var holdWork: DispatchWorkItem?
    /// Stage Manager, read once per refresh (it is another app's preference).
    private var stageOn = false
    private var hotkeysLive = false
    /// The active window, resolved once per refresh or decoration pass instead of once per use.
    private var passActive: TrackedWindow??
    private var rowsKey: [String] = []
    private var timer: Timer?
    private var dragTimer: Timer?
    private var deferred: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var flagsMonitor: Any?
    private var hotkeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var heldHotkey: UInt32?
    private var heldSince = Date.distantPast
    // Mouse and drag tracking
    private var mouseWasDown = false
    /// The button went down in one of Mosaïque's own windows (hover bar, grip, menu bar panel): no window drag.
    private var ownPress = false
    private var mouseMonitors: [Any] = []
    /// `tiled`: the window had a tile at mouse-down. `back`: where a plain drop puts it (its tile, or where Focus took it from).
    /// `pointer`: where the button went down (AX coordinates); only the pointer's own movement makes a drag.
    /// `settling`: the window was still landing, `start` follows it until the pointer moves. `resume`: the move
    /// stopped when the window was grabbed, finished again if the gesture turns out not to be a drag.
    private struct DragState {
        let window: TrackedWindow; var start: CGRect; let screen: String; let tiled: Bool; var back: CGRect?; var fromFocus = false
        let pointer: CGPoint; var pointerMoved = false; var settling = false; var resume: CGRect?
    }
    private var drag: DragState?
    private var dragKind: DragKind = .none
    private var lastMouse = NSEvent.mouseLocation
    private var hoverCandidate: (Int, Date)?
    private var lastKeyAge: Double = 0
    private var hoverArmed = false
    /// Hover focus waits a moment after a Space switch or an app coming forward.
    private var hoverQuietUntil = Date.distantPast
    private enum DragKind { case none, move, resize }

    // MARK: Lifecycle
    init() {
        // Process-wide default for every Accessibility call (window elements included): a hung app costs at most
        // 1 s, not 6. Elements with their own timeout (app elements: 0.08 s, 0.25 s) keep theirs.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        let d = UserDefaults.standard
        migrateDefaults(d)
        autoStart = d.object(forKey: "autoStart") as? Bool ?? true
        setupDone = d.object(forKey: "setupDone") as? Bool ?? false
        gap = max(0, min(24, d.object(forKey: "gap") as? Double ?? 8))
        defaultKind = LayoutKind(rawValue: d.string(forKey: "defaultKind") ?? "") ?? .grid
        defaultCapacity = min(4, max(1, d.object(forKey: "defaultCapacity") as? Int ?? 3))
        whenFull = d.string(forKey: "whenFull") ?? "stack"
        moveIntoFull = d.string(forKey: "moveIntoFull") ?? "swap"
        dragSwaps = d.object(forKey: "dragSwaps") as? Bool ?? true
        hoverFocus = d.bool(forKey: "hoverFocus")
        quickActions = d.object(forKey: "quickActions") as? Bool ?? true
        shortcutsEnabled = d.object(forKey: "shortcutsEnabled") as? Bool ?? true
        borderWidth = min(6, max(2, d.object(forKey: "borderWidth") as? Double ?? 3))
        highlight = d.string(forKey: "highlight") ?? "none"
        tintName = d.string(forKey: "tintName") ?? "accent"
        if let rgb = d.array(forKey: "customColor") as? [Double], rgb.count == 3 { customColor = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1) }
        dimAmount = min(0.9, max(0.1, d.object(forKey: "dimAmount") as? Double ?? 0.5))
        blurOthers = d.object(forKey: "blurOthers") as? Bool ?? true
        cleanBackground = d.string(forKey: "cleanBackground") ?? "graphite"
        iconStyle = d.string(forKey: "iconStyle") ?? "washi"
        exclusions = Set(d.stringArray(forKey: "exclusions") ?? [])
        removedDefaults = Set(d.stringArray(forKey: "removedDefaults") ?? [])
        roomCardMuted = Set(d.stringArray(forKey: "roomCardMuted") ?? [])
        roomCardShown = d.dictionary(forKey: "roomCardShown") as? [String: Date] ?? [:]
        countActivity = d.object(forKey: "countActivity") as? Bool ?? true
        if let data = d.data(forKey: "activity"), let stats = try? JSONDecoder().decode(ActivityStats.self, from: data) { activity = stats }
        stackNoticeSeen = d.bool(forKey: "stackNoticeSeen")
        if let data = d.data(forKey: "floatRules"), let rules = try? JSONDecoder().decode([FloatRule].self, from: data) { floatRules = rules }
        if let data = d.data(forKey: "displaySettings"), let settings = try? JSONDecoder().decode([String: DisplaySettings].self, from: data) { displaySettings = settings }
        displaySeen = d.dictionary(forKey: "displaySeen") as? [String: Date] ?? [:]
        learned = d.dictionary(forKey: "learnedMinimums") as? [String: [Double]] ?? [:]
        applyExclusions()
        catalog.floatRules = floatRules; catalog.testOnly = qaMode
        catalog.onChange = { [weak self] in self?.scheduleScan() }
        hud.onScroll = { [weak self] step in self?.cycleStack(step, notify: false) }
        hud.onChipDrag = { [weak self] id, point, ended in self?.chipDragged(id, to: point, ended: ended) }
        hud.onChipDragCancel = { [weak self] _ in self?.dropHighlight.hide() }
        hud.onReorder = { [weak self] ids in
            guard let self else { return }
            for (rank, id) in ids.enumerated() { self.stackRank[id] = rank }
            self.updateDecorations()
        }
        lastExternalPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didWakeNotification, NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                if name == NSWorkspace.didActivateApplicationNotification {
                    self.hoverQuietUntil = Date().addingTimeInterval(0.3)
                    if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                       app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                        self.lastExternalPID = app.processIdentifier; self.hoverArmed = false
                        // A chip being dragged out of the bar keeps it: the drop still has to land.
                        if self.hud.draggedChip == nil { self.hud.dismiss() }
                    }
                }
                if [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification].contains(name) {
                    self.endCleanSpace(); self.flushPersist()
                }
                // Focus and Clean Space stay with their own Space: leaving it freezes them, coming back finds them as they were.
                if name == NSWorkspace.activeSpaceDidChangeNotification { self.hoverQuietUntil = Date().addingTimeInterval(0.3); self.hoverCandidate = nil; self.clearDecorations() }
                if name == NSWorkspace.didWakeNotification { self.holdLayout() }
                // Only what changes the set of windows or where they are lays out again; an app coming forward
                // (every click in another app) only needs a scan.
                if Self.layoutNotifications.contains(name) { self.dirty = true }
                self.scheduleScan()
            })
        }
        // Settings written later are flushed when Mosaïque's own windows lose the focus (and at quit).
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.flushPersist()
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.updateScreens()
            if self.cleanSpace, !self.displays.contains(where: { $0.uuid == self.cleanUUID }) { self.endCleanSpace() }
            // Screens added, removed or resized: macOS moves windows around for a moment. The Dock or the menu bar
            // changing the usable area only: laid out at once.
            let key = Self.screenKey()
            if key != self.screenKey { self.screenKey = key; self.holdLayout() }
            self.dirty = true; self.scheduleScan()
        })
        // Shortcuts follow the keyboard layout; register them again when it changes.
        observers.append(DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"), object: nil, queue: .main) { [weak self] _ in
            self?.installHotkeys(); self?.objectWillChange.send()
        })
        // Holding ⌥ turns Float into Always float in the hover bar; nothing to redraw while it is closed.
        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] _ in
            guard let self else { return }
            if self.hud.isVisible { self.updateDecorations() }
            // ⌥ pressed or released mid-drag changes the drop (swap or stack) at once.
            if self.dragKind == .move, let window = self.drag?.window { self.updateDropTarget(for: window) }
        }
        // Mouse-down and -up at the moment they happen (the tick polls only as a fallback): the drag starts from the
        // frame the window had when grabbed. A press in Mosaïque's own windows reaches the local monitor only.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp], handler: { [weak self] event in
            self?.mouseChanged(down: event.type == .leftMouseDown, own: false)
        }) { mouseMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp], handler: { [weak self] event in
            self?.mouseChanged(down: event.type == .leftMouseDown, own: true); return event
        }) { mouseMonitors.append(local) }
        screenKey = Self.screenKey()
        loading = false
        stageOn = stageManager
        updateScreens()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
        // Windows tidied at launch are not something the user just did: no notice about them.
        if trusted && autoStart && setupDone && !qaMode { enabled = true; lastNotice = Date(); arrange() }
        // Property observers did run above, but shortcuts, layout and saving all waited for `loading`: register
        // the shortcuts for the state reached here.
        installHotkeys()
        updateStatus()
    }
    deinit {
        timer?.invalidate(); dragTimer?.invalidate(); deferred?.cancel()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0); NotificationCenter.default.removeObserver($0) }
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        mouseMonitors.forEach(NSEvent.removeMonitor)
        hotkeys.forEach { UnregisterEventHotKey($0) }; if let handler { RemoveEventHandler(handler) }
    }

    /// Earlier versions saved their own defaults (gap 10, teal border). Version 2 follows the reference defaults once.
    private func migrateDefaults(_ d: UserDefaults) {
        guard d.integer(forKey: "defaultsVersion") < 2 else { return }
        let existing = d.object(forKey: "gap") != nil || d.object(forKey: "autoStart") != nil
        for key in ["gap", "highlight", "tintName", "dimAmount", "displaySettings", "stackOverflow"] { d.removeObject(forKey: key) }
        // Excluded apps that are defaults now live in the default list.
        if let old = d.stringArray(forKey: "exclusions") {
            let defaults = Set(Self.defaultExclusions.map(\.bundle))
            d.set(old.filter { !defaults.contains($0) }, forKey: "exclusions")
        }
        if existing { d.set(true, forKey: "setupDone") }
        d.set(2, forKey: "defaultsVersion")
    }

    private static let layoutNotifications: Set<NSNotification.Name> = [
        NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didHideApplicationNotification,
        NSWorkspace.didUnhideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification]

    /// Saving is coalesced: every action and every placed window asks for it, one write follows a second later.
    private func persist() {
        guard !loading, persistWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flushPersist() }
        persistWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }
    /// Writes a pending save now (quit, sleep, Mosaïque leaving the front).
    func flushPersist() {
        guard let work = persistWork else { return }
        work.cancel(); persistWork = nil
        persistNow()
    }
    private func persistNow() {
        guard !loading else { return }
        pruneDisplaySettings()
        let d = UserDefaults.standard
        d.set(autoStart, forKey: "autoStart"); d.set(setupDone, forKey: "setupDone")
        d.set(gap, forKey: "gap"); d.set(defaultKind.rawValue, forKey: "defaultKind"); d.set(defaultCapacity, forKey: "defaultCapacity")
        d.set(whenFull, forKey: "whenFull"); d.set(moveIntoFull, forKey: "moveIntoFull"); d.set(dragSwaps, forKey: "dragSwaps")
        d.set(hoverFocus, forKey: "hoverFocus"); d.set(quickActions, forKey: "quickActions")
        d.set(try? JSONEncoder().encode(floatRules), forKey: "floatRules")
        d.set(borderWidth, forKey: "borderWidth"); d.set(highlight, forKey: "highlight"); d.set(tintName, forKey: "tintName")
        if let color = customColor.usingColorSpace(.sRGB) { d.set([color.redComponent, color.greenComponent, color.blueComponent], forKey: "customColor") }
        d.set(dimAmount, forKey: "dimAmount"); d.set(blurOthers, forKey: "blurOthers")
        d.set(cleanBackground, forKey: "cleanBackground"); d.set(iconStyle, forKey: "iconStyle")
        d.set(shortcutsEnabled, forKey: "shortcutsEnabled")
        d.set(Array(exclusions).sorted(), forKey: "exclusions"); d.set(Array(removedDefaults).sorted(), forKey: "removedDefaults")
        d.set(Array(roomCardMuted).sorted(), forKey: "roomCardMuted"); d.set(roomCardShown, forKey: "roomCardShown")
        d.set(countActivity, forKey: "countActivity"); d.set(try? JSONEncoder().encode(activity), forKey: "activity")
        d.set(stackNoticeSeen, forKey: "stackNoticeSeen")
        d.set(try? JSONEncoder().encode(displaySettings), forKey: "displaySettings"); d.set(displaySeen, forKey: "displaySeen")
        d.set(learned, forKey: "learnedMinimums")
    }
    /// One "uuid#space" entry is added per Space ever used. Per screen, the 12 Spaces shown most recently keep
    /// theirs (and every Space showing now); older ones fall back to the screen's last pick. Entries equal to that
    /// fallback are kept on purpose: the fallback changes with the next pick on another Space of the screen.
    private func pruneDisplaySettings() {
        let showing = Set(displays.map(\.id))
        var byScreen: [String: [String]] = [:]
        for key in displaySettings.keys { if let hash = key.firstIndex(of: "#") { byScreen[String(key[..<hash]), default: []].append(key) } }
        var pruned = displaySettings
        for keys in byScreen.values where keys.count > 12 {
            let ranked = keys.sorted { (displaySeen[$0] ?? .distantPast, $0) > (displaySeen[$1] ?? .distantPast, $1) }
            for key in ranked.dropFirst(12) where !showing.contains(key) { pruned[key] = nil }
        }
        if pruned != displaySettings { displaySettings = pruned }
        displaySeen = displaySeen.filter { displaySettings[$0.key] != nil || showing.contains($0.key) }
    }

    // MARK: Derived values
    var tint: NSColor {
        switch tintName {
        case "custom": return customColor
        case "purple": return NSColor(hex: 0xA550F5)
        case "pink": return NSColor(hex: 0xF7418F)
        case "orange": return NSColor(hex: 0xFF9500)
        case "green": return NSColor(hex: 0x34C759)
        case "graphite": return NSColor(hex: 0x8E8E93)
        default: return .controlAccentColor
        }
    }
    var cleanColor: NSColor {
        switch cleanBackground { case "mist": return NSColor(hex: 0xD9D8D4); case "stone": return NSColor(hex: 0x6E6C68); default: return NSColor(hex: 0x2A2A2D) }
    }
    /// The space grows to fit a border, and to 4 pt for the glow.
    var effectiveGap: Double {
        switch highlight { case "active", "all": return max(gap, borderWidth); case "glow": return max(gap, 4); default: return gap }
    }
    var stageManager: Bool { CFPreferencesCopyAppValue("GloballyEnabled" as CFString, "com.apple.WindowManager" as CFString) as? Bool == true }
    var effectiveExclusions: Set<String> { Set(Self.defaultExclusions.map(\.bundle)).subtracting(removedDefaults).union(exclusions) }
    private func applyExclusions() {
        let before = catalog.exclusions
        catalog.exclusions = effectiveExclusions
        catalog.excludedNames = Self.defaultExcludedNames.filter { name in !removedDefaults.contains(name) }
        // Tiling off, paused or not set up: nothing was tiled, nothing is moved.
        guard operating else { return }
        // An app that leaves the layout goes back to its own size, centred; the rest reflow.
        let added = catalog.exclusions.subtracting(before)
        // Only windows showing now: the ones on other Spaces are not moved from here.
        for window in catalog.known where window.visible && added.contains(window.bundle) {
            guard let screen = display(for: window) else { continue }
            let size = CGSize(width: min(window.original.width, screen.frame.width - 40), height: min(window.original.height, screen.frame.height - 40))
            place(window, target: CGRect(x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2, width: size.width, height: size.height).integral)
        }
        arrange()
    }

    /// The focused window of the front app (or of the last other app while Mosaïque is in front), managed or not.
    /// Use it to activate or to show; commands that move or resize use `activeManaged`.
    var activeWindow: TrackedWindow? {
        if let cached = passActive { return cached }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return catalog.focused(pid: front == ProcessInfo.processInfo.processIdentifier ? lastExternalPID : front)
    }
    /// The active window when Mosaïque manages it: eligible (not excluded, full screen, modal or float rule) and showing.
    var activeManaged: TrackedWindow? {
        activeWindow.flatMap { active in windows.first { $0.id == active.id } }
    }
    /// Resolves the active window once for the duration of `body`.
    private func withActive<T>(_ body: (TrackedWindow?) -> T) -> T {
        if let cached = passActive { return body(cached) }
        let active = activeWindow
        passActive = .some(active); defer { passActive = nil }
        return body(active)
    }
    var frontApp: NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier == ProcessInfo.processInfo.processIdentifier { return lastExternalPID.flatMap { NSRunningApplication(processIdentifier: $0) } }
        return front
    }
    func isTiled(bundle: String) -> Bool { !effectiveExclusions.contains(bundle) }
    func setTiled(bundle: String, _ tiled: Bool) {
        let isDefault = Self.defaultExclusions.contains { $0.bundle == bundle }
        if tiled { exclusions.remove(bundle); if isDefault { removedDefaults.insert(bundle) } }
        else { if isDefault { removedDefaults.remove(bundle) } else { exclusions.insert(bundle) } }
    }

    /// Settings for a screen in its current Space: its own choice, else the last pick on that screen, else the defaults.
    func config(for screen: DisplayOption) -> DisplaySettings {
        displaySettings[screen.id] ?? displaySettings[screen.uuid] ?? DisplaySettings(kind: defaultKind, capacity: defaultCapacity)
    }
    private func setConfig(_ value: DisplaySettings, for screen: DisplayOption, save: Bool = true) {
        displaySettings[screen.id] = value; displaySettings[screen.uuid] = value
        if save { persist() }
    }
    var selected: DisplayOption? { displays.first { $0.id == selectedDisplay } ?? displays.first }
    var settings: DisplaySettings { selected.map(config) ?? DisplaySettings(kind: defaultKind, capacity: defaultCapacity) }
    func changeSettings(for screen: DisplayOption? = nil, notify: Bool = false, _ edit: (inout DisplaySettings) -> Void) {
        guard let screen = screen ?? selected else { return }
        var value = config(for: screen)
        let before = value
        edit(&value); value.capacity = min(4, max(1, value.capacity))
        if value.kind != before.kind { value.ratios = [] }
        setConfig(value, for: screen)
        // A new layout for the focused screen ends Focus there (its window takes its new tile); other screens keep theirs.
        endFocus(on: screen.id, restore: false); arrange()
        guard notify else { return }
        if value.capacity != before.capacity {
            let cap = TileLayout.capacity(value, bounds: screen.frame, gap: effectiveGap)
            let style = TileLayout.style(value.kind, bounds: screen.frame)
            self.notify(Notice(title: value.capacity == 1 ? "1 fenêtre" : "Jusqu’à \(value.capacity) fenêtres",
                               message: style == .columns ? "En colonnes sur cet écran (jusqu’à \(cap))." : "Sur cet écran, dans ce Space.",
                               symbol: "rectangle.split.2x2"), on: screen)
        } else if value.kind != before.kind {
            let cap = TileLayout.maxColumns(in: screen.frame, gap: effectiveGap)
            self.notify(value.kind == .grid ? Notice(title: "Grille", message: "Une grande fenêtre, les autres à côté, sur cet écran.", symbol: "rectangle.split.2x1")
                        : Notice(title: "Colonnes", message: "Côte à côte. Cet écran tient \(cap) colonnes.", symbol: "rectangle.split.3x1"), on: screen)
        }
    }
    func hasCustomSizes(_ screen: DisplayOption) -> Bool { config(for: screen).customSizes }
    func columnCapacity(_ screen: DisplayOption) -> Int { TileLayout.maxColumns(in: screen.frame, gap: effectiveGap) }

    var pointerDisplay: DisplayOption? {
        let p = ScreenSpace.axPoint(NSEvent.mouseLocation)
        return displays.first { $0.frame.insetBy(dx: -1, dy: -40).contains(p) } ?? displays.first
    }

    var statusKind: StatusKind {
        if !trusted { return .attention }
        if !setupDone { return .paused }
        if !enabled { return .off }
        if stageManager { return .paused }
        return .active
    }
    var statusLine: String {
        if !trusted { return "A besoin de l’accès Accessibilité" }
        if !setupDone { return "En attente de la fin de la configuration" }
        if !enabled { return "Le rangement automatique est désactivé" }
        if stageManager { return "En pause pendant Stage Manager" }
        let count = windows.filter { !$0.floated }.count
        let text = count == 1 ? "Range 1 fenêtre" : "Range \(count) fenêtres"
        // Focus freezes one screen only: said while that screen shows it.
        return isFocused(screen: focusSnapshot?.screen) ? "Mode Focus · \(count) fenêtre\(count == 1 ? "" : "s")" : text
    }
    private func updateStatus() { if message != statusLine { message = statusLine } }
    /// True when Focus mode holds this display id (a screen in its current Space) and it is showing.
    func isFocused(screen id: String?) -> Bool { id != nil && focusSnapshot?.screen == id && displays.contains { $0.id == id } }
    /// Clean Space is on and its screen shows the Space it was turned on in: only then does it hide anything.
    var cleanShowing: Bool { cleanSpace && displays.contains { $0.id == cleanDisplay } }
    private func isClean(_ screenID: String?) -> Bool { cleanShowing && screenID == cleanDisplay }
    /// Tiling is really at work: on, allowed, set up, not paused by Stage Manager. Anything that moves windows checks this.
    private var operating: Bool { enabled && trusted && setupDone && !stageOn && !loading }
    /// Drags also wait while macOS puts windows back after wake or a display change.
    private var dragAllowed: Bool { operating && Date() >= holdUntil }
    /// A screen that can take a window sent or dropped there: not a full-screen app's Space, not the Clean Space screen.
    private func canReceive(_ screen: DisplayOption) -> Bool { !screen.fullScreen && !isClean(screen.id) }

    // MARK: Switches
    func requestAccess() {
        guard !AXIsProcessTrusted() else { trusted = true; return }
        trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    func openAccessibility() {
        // System Settings since macOS 13; the older pane address still works on some versions.
        if !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }
    func setAutomaticTiling(_ on: Bool) {
        autoStart = on; persist()
        trusted = AXIsProcessTrusted()
        guard trusted, setupDone else { return }
        if on && !enabled {
            enabled = true; lastNotice = Date(); arrange(); playTidy(chime: true)
        } else if !on && enabled {
            // Every window keeps its current frame (a focused one goes back to its tile); every mode and overlay ends.
            stopModes(restore: true)
            enabled = false
        }
        updateStatus()
    }
    /// Tiling stops (switched off, access lost): Focus, Clean Space, No peek, a drag or a held layout in progress
    /// and every overlay go away. Shortcuts are released by `enabled` itself.
    private func stopModes(restore: Bool) {
        endFocus(restore: restore)
        endCleanSpace()
        noPeek = false
        holdWork?.cancel(); holdWork = nil; holdUntil = .distantPast
        dragTimer?.invalidate(); dragTimer = nil; drag = nil; dragKind = .none
        hoverCandidate = nil; hudPending?.cancel(); hudPending = nil
        FocusTag.shared.hide(); clearDecorations()
    }
    func toggle() { setAutomaticTiling(!enabled) }
    /// "Ranger mon espace": the end of the welcome tour, or "Ranger" in the panel.
    func completeSetup() {
        setupDone = true; autoStart = true; persist()
        guard AXIsProcessTrusted() else { trusted = false; return }
        trusted = true; enabled = true; lastNotice = Date()
        arrange(); playTidy(chime: true); Haptic.tap()
        updateStatus()
    }
    func retile() {
        guard enabled else { return }
        // The user asks for a clean slate: earlier settled frames and correction attempts are forgotten too.
        for window in windows { window.lastTarget = nil; window.settled = nil; window.drift.reset() }
        arrange()
        if let screen = pointerDisplay { notify(Notice(title: "Rangé à nouveau", symbol: "checkmark"), on: screen) }
        record("retile", .mouse)
    }
    func toggleBorders() { highlight = highlight == "all" ? "none" : "all" }
    func toggleNoPeek(notify: Bool = false) {
        guard enabled, trusted else { return }
        noPeek.toggle()
        if notify, let screen = activeWindow.flatMap(display(for:)) ?? pointerDisplay {
            self.notify(noPeek ? Notice(title: "No peek activé", message: "Les autres fenêtres s’effacent. ⌃⌥D pour arrêter.", symbol: "circle.lefthalf.filled")
                        : Notice(title: "No peek désactivé", message: "⌃⌥D pour le réactiver.", symbol: "circle.lefthalf.filled"), on: screen)
        }
    }
    /// Shows a notice on a screen. `automatic` ones (Mosaïque explaining something by itself) give way to a notice
    /// shown in the last 2 s, so one action never shows two. Returns whether it was shown.
    @discardableResult private func notify(_ notice: Notice, on screen: DisplayOption, automatic: Bool = false) -> Bool {
        guard !testing, !(automatic && Date().timeIntervalSince(lastNotice) < 2) else { return false }
        lastNotice = Date()
        NoticeCenter.shared.show(notice, on: ScreenSpace.cocoa(screen.frame))
        return true
    }
    private func playTidy(chime: Bool) {
        let color = tint
        for screen in displays {
            let frames = (plans[screen.id]?.frames ?? []).map(ScreenSpace.cocoa)
            TidySweep.shared.play(screen: ScreenSpace.cocoa(screen.frame), tiles: frames, color: color)
        }
        if chime { Chime.play() }
    }

    // MARK: Main loop
    /// No-op during `init`: setting each saved value there runs its observer, and each would scan and lay out.
    func arrange() { guard !loading else { return }; dirty = true; scanNeeded = true; refresh() }
    private func scheduleScan() {
        scanNeeded = true
        guard !testing, deferred == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.deferred = nil; self?.refresh() }
        deferred = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }
    private func tick() {
        guard !testing else { return }
        let value = AXIsProcessTrusted()
        if value != trusted {
            trusted = value; dirty = true
            // Access lost: nothing can be moved any more, so Focus ends without putting its window back.
            if !value { stopModes(restore: false); enabled = false }
            else { Haptic.tap(); if autoStart && setupDone && !enabled && !qaMode { enabled = true; lastNotice = Date() } }
        }
        let secure = IsSecureEventInputEnabled()
        if secure != secureInput { secureInput = secure }
        let down = syncMouse()
        if !down && Date().timeIntervalSince(lastScan) > 0.8 { refresh() }
        if operating && !down { trackHover() }
        if Date().timeIntervalSince(lastScan) > 5 { updateStatus() }
    }
    /// Follows the left button (drag start and end); returns true while it is physically down. The event monitors
    /// normally report the change first; this poll only catches one they missed.
    @discardableResult private func syncMouse() -> Bool {
        let down = NSEvent.pressedMouseButtons & 1 != 0
        if down != mouseWasDown { mouseChanged(down: down, own: down && pointerOverOwnWindow()) }
        return down
    }
    private func mouseChanged(down: Bool, own: Bool) {
        guard down != mouseWasDown else { return }
        mouseWasDown = down
        if down { ownPress = own; if !own { beginDrag() } }
        else { ownPress = false; finishDrag() }
    }
    /// One of Mosaïque's windows that takes clicks (not the veil, borders or highlights) is under the pointer.
    private func pointerOverOwnWindow() -> Bool {
        topWindow(at: ScreenSpace.axPoint(NSEvent.mouseLocation))?.pid == ProcessInfo.processInfo.processIdentifier
    }
    /// The window really on top at `p` (AX coordinates), front to back across every layer above the desktop.
    /// Mosaïque's own see-through overlays (veil, borders, highlights) are skipped: clicks go through them.
    private func topWindow(at p: CGPoint) -> (number: CGWindowID, pid: pid_t)? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let own = ProcessInfo.processInfo.processIdentifier
        let passThrough = Set(NSApp.windows.filter { $0.ignoresMouseEvents }.map { CGWindowID($0.windowNumber) })
        for row in info {
            guard let layer = row[kCGWindowLayer as String] as? Int, layer >= 0,
                  let number = (row[kCGWindowNumber as String] as? Int).map({ CGWindowID($0) }),
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.contains(p), (row[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { continue }
            if pid == own && passThrough.contains(number) { continue }
            return (number, pid)
        }
        return nil
    }
    private static func screenKey() -> String {
        NSScreen.screens.map { "\($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 ?? 0):\($0.frame)" }.joined(separator: ",")
    }
    /// After wake or a display change macOS first gathers the windows on one screen, then puts them back:
    /// layout waits 2.5 s after the last such event (scanning goes on), then runs once.
    private func holdLayout() {
        holdUntil = Date().addingTimeInterval(2.5)
        holdWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.holdWork = nil; self.holdUntil = .distantPast
            self.dirty = true; self.scanNeeded = true; self.refresh()
        }
        holdWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }
    private func updateScreens() {
        let top = ScreenSpace.top
        let next = NSScreen.screens.map { screen -> DisplayOption in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 ?? 0
            let uuid = CGDisplayCreateUUIDFromDisplayID(number).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? String(number)
            // A 0 between two real ids would re-key the whole layout of that screen for one scan: the last one stays.
            var space = Spaces.current(uuid)
            if space == 0 { space = lastSpace[uuid] ?? 0 } else { lastSpace[uuid] = space }
            let frame = screen.visibleFrame
            return DisplayOption(id: uuid + "#\(space)", uuid: uuid, space: space, name: screen.localizedName,
                                 frame: CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height),
                                 fullScreen: Spaces.isFullScreen(space))
        }
        if next != displays {
            displays = next; dirty = true
            let now = Date(); for screen in next { displaySeen[screen.id] = now }
        }
        if !displays.contains(where: { $0.id == selectedDisplay }) { selectedDisplay = displays.first?.id ?? "" }
    }
    func display(for window: TrackedWindow) -> DisplayOption? {
        TileLayout.screenIndex(for: window.target, screens: displays.map(\.frame)).map { displays[$0] }
    }

    func refresh() {
        guard !running, trusted, !loading else { return }
        // The live button, not the tick's copy: a click in Mosaïque's own interface acts at once,
        // and nothing is laid out while the button is physically down.
        guard !syncMouse() else { return }
        running = true; defer { running = false }
        let now = Date()
        lastScan = now
        let stage = stageManager
        if stage != stageOn {
            stageOn = stage; dirty = true; updateHotkeys()
            // Stage Manager takes the windows over: Focus and Clean Space end where they are (their tiles are stale),
            // a drag in progress is dropped, every overlay goes.
            if stage {
                endFocus(restore: false); endCleanSpace(restore: false)
                dragTimer?.invalidate(); dragTimer = nil; drag = nil; dragKind = .none
                hoverCandidate = nil; hudPending?.cancel(); hudPending = nil
                FocusTag.shared.hide(); clearDecorations()
            }
        }
        updateScreens()
        // The full Accessibility scan only when something may have changed; a safety net every 3 s.
        let drifting = windows.contains { $0.drift.misses > 0 }
        guard scanNeeded || dirty || drifting || now.timeIntervalSince(lastFullScan) > 3 || catalog.changedSinceScan() else {
            // Nothing moved: the status (switches, Stage Manager) still reaches the menu bar at the usual pace.
            updateStatus(); didUpdate?(); return
        }
        scanNeeded = false; lastFullScan = now
        windows = catalog.scan()
        defer { pruneForgotten() }
        withActive { pass($0) }
    }
    private func pass(_ active: TrackedWindow?) {
        lastActiveID = active?.id
        if let window = active {
            for key in states.keys { states[key]?.activate(window.id) }
            if let screen = display(for: window), states[screen.id]?.tile(of: window.id) != nil { lastTiled = window.id }
        }
        updateRows()
        guard enabled, setupDone else { clearDecorations(); updateStatus(); didUpdate?(); return }
        guard !stageOn else { clearDecorations(); updateStatus(); dirty = true; didUpdate?(); return }
        guard Date() >= holdUntil else { clearDecorations(); updateStatus(); didUpdate?(); return }
        let signature = windows.map { "\($0.id):\(display(for: $0)?.id ?? ""):\($0.floated)" }.joined(separator: ",") + displays.map { "\($0.id):\($0.frame)" }.joined()
        if signature != lastSignature { dirty = true; lastSignature = signature }
        checkFocus(active: active)
        if dirty { dirty = false; layoutAll(active: active) } else { correctDrift() }
        updateRows(); updateDecorations(); updateStatus(); didUpdate?()
    }
    /// Every way out of Focus mode that a scan can see. The focused Space not showing is not one: it stays frozen.
    private func checkFocus(active: TrackedWindow?) {
        guard var focus = focusSnapshot else { return }
        // Its screen was unplugged: the window lands on another screen and is laid out there.
        guard let screen = displays.first(where: { $0.uuid == focus.uuid }) else { endFocus(restore: false); return }
        // Showing in another Space or on another screen (moved there with Mission Control): Focus has nothing left to hold.
        if windows.contains(focus.window), display(for: focus.window)?.id != focus.screen { endFocus(restore: false); return }
        guard screen.id == focus.screen else { return }
        // Another native tab of the focused window was chosen: the tab that shows now keeps the Focus.
        if !windows.contains(focus.window), let heir = focusHeir(focus) { focus = adoptFocus(focus, heir: heir) }
        // The usable area changed (resolution, Dock): the zoomed frame and the saved tile no longer fit.
        if screen.frame != focus.area { endFocus(restore: false); return }
        // Closed, minimised, hidden, full screen, floated by a rule, excluded, sent to another Space or screen.
        guard windows.contains(focus.window), display(for: focus.window)?.id == focus.screen else { endFocus(restore: false); return }
        // Activating another tiled window on that screen ends Focus mode.
        if let window = active, window.id != focus.window.id, !window.floated, display(for: window)?.id == focus.screen { endFocus(); return }
        // So does a window opening on (or arriving at) the focused screen.
        let ids = Set(windows.filter { display(for: $0)?.id == focus.screen && !$0.floated }.map(\.id))
        if !ids.subtracting(knownIDs[focus.screen] ?? []).isEmpty { endFocus() }
    }
    /// The tab that replaced the focused window: it vanished without closing for good (hidden tab, or a tab closed),
    /// and a new window of the same app now stands at its zoomed frame on the focused screen.
    private func focusHeir(_ focus: FocusState) -> TrackedWindow? {
        let old = focus.window
        let vanished = catalog.known.first(where: { $0.id == old.id }).map { !$0.visible && !$0.minimized && $0.eligible }
            ?? catalog.departed.contains { $0.id == old.id }
        guard vanished else { return nil }
        let known = knownIDs[focus.screen] ?? []
        let appeared = windows.filter { !known.contains($0.id) && !$0.floated && display(for: $0)?.id == focus.screen }
        let pairs = StackLayout.heirs(appeared: appeared.map { SlotWindow(id: $0.id, pid: $0.pid, frame: $0.frame) },
                                      vanished: [SlotWindow(id: old.id, pid: old.pid, frame: old.frame)])
        return pairs.first.flatMap { pair in windows.first { $0.id == pair.new } }
    }
    private func adoptFocus(_ focus: FocusState, heir: TrackedWindow) -> FocusState {
        let old = focus.window.id
        let next = FocusState(window: heir, frame: focus.frame, screen: focus.screen, uuid: focus.uuid, area: focus.area)
        focusSnapshot = next
        heir.lastTarget = focus.window.lastTarget
        states[focus.screen]?.inherit([(old: old, new: heir.id)])
        if let rank = stackRank[old] { stackRank[heir.id] = rank }
        knownIDs[focus.screen]?.remove(old); knownIDs[focus.screen]?.insert(heir.id)
        if cleanHoleID == old { cleanHoleID = heir.id }
        if cleanFocusID == old { cleanFocusID = heir.id }
        return next
    }
    /// Forgets every trace of windows that no longer exist (closed, or their app quit).
    private var aliveIDs: Set<Int> = []
    private func pruneForgotten() {
        let alive = Set(catalog.known.map(\.id))
        guard alive != aliveIDs else { return }
        aliveIDs = alive
        originals = originals.filter { alive.contains($0.key) }
        stackRank = stackRank.filter { alive.contains($0.key) }
        overflowNoticed.formIntersection(alive); evicted.formIntersection(alive)
        for key in Array(knownIDs.keys) { knownIDs[key]?.formIntersection(alive) }
        for key in Array(states.keys) { states[key]?.prune(keeping: alive) }
        if let id = lastTiled, !alive.contains(id) { lastTiled = nil }
    }
    /// Puts back a tiled window that something else moved or resized (the app itself, another tool, a write that
    /// timed out): after two scans off its tile, twice at most per tile. Never fights an app that settles elsewhere.
    private func correctDrift() {
        guard drag == nil, dragKind == .none, !testing else { windows.forEach { $0.drift.pause() }; return }
        // Windows outside any tile (floating, overflow) have nothing to come back to.
        let tiled = Set(displays.flatMap { states[$0.id]?.groups.flatMap { $0 } ?? [] })
        for window in windows where !tiled.contains(window.id) { window.drift.pause() }
        // A full-screen app's Space is never tiled: nothing there is put back.
        for screen in displays where !screen.fullScreen {
            guard let groups = states[screen.id]?.groups else { continue }
            for window in windows where groups.contains(where: { $0.contains(window.id) }) {
                guard !window.floated, let target = window.lastTarget, window.animatingTo == nil, display(for: window)?.id == screen.id else { window.drift.pause(); continue }
                if window.isSettled(for: target), let settled = window.settled, !settled.centred {
                    // Smaller than its tile, confirmed by this scan: centred in it, once.
                    window.settled?.centred = true
                    let centred = DriftTracker.centred(settled.actual.size, in: target)
                    if DriftTracker.isSmaller(settled.actual.size, than: target), !approximatelyEqual(centred, settled.actual, tolerance: 2),
                       let moved = axSetPosition(window.element, centred.origin) {
                        window.frame = moved; window.settled = (target, moved, true)
                    }
                }
                let placed = approximatelyEqual(window.frame, target) || window.isSettled(for: target)
                if window.drift.step(target: target, placed: placed) { place(window, target: target) }
            }
        }
    }

    private func layoutAll(active: TrackedWindow?) {
        var overflowIDs = Set<Int>()
        var fullNotice: DisplayOption?
        // The focused screen is frozen until Focus ends; every other screen and Space keeps tiling, except a
        // full-screen app's Space (a window shown over it is left alone).
        for screen in displays where screen.id != focusSnapshot?.screen && !screen.fullScreen {
            let group = windows.filter { display(for: $0)?.id == screen.id && !$0.floated }
            let config = config(for: screen)
            let capacity = TileLayout.capacity(config, bounds: screen.frame, gap: effectiveGap)
            var state = states[screen.id] ?? StackLayout()
            let previous = knownIDs[screen.id] ?? []
            let inherited = inheritTabs(group: group, previous: previous, state: &state)
            // Front-to-back order: on a fresh layout the windows in use get their own tiles and older ones stack.
            let ordered = group.sorted { catalog.depth[$0.id, default: .max] < catalog.depth[$1.id, default: .max] }
            let activeID = active.flatMap { window in state.tile(of: window.id) != nil ? window.id : nil }
            state.reconcile(ids: ordered.map(\.id), capacity: capacity, preferred: activeID ?? lastTiled, stack: whenFull == "stack")
            let newIDs = Set(group.map(\.id)).subtracting(previous).subtracting(inherited)
            knownIDs[screen.id] = Set(group.map(\.id))
            var groups = state.groups
            var plan: TilePlan?
            var overflow = group.filter { !groups.flatMap({ $0 }).contains($0.id) }
            var noRoom: [TrackedWindow] = []
            while !groups.isEmpty {
                if let result = TileLayout.plan(in: screen.frame, minimums: tileMinimums(groups), settings: config, gap: effectiveGap) { plan = result; break }
                // Windows are never reordered to make one fit: the single window that cannot fit floats,
                // and its stack mates keep the tile.
                let candidates = group.filter { w in groups.contains { $0.contains(w.id) } }
                // Ties go by a stable key, never by z-order (two windows of one app would trade places at each
                // click): the window that gave way last time, then the newest.
                func key(_ w: TrackedWindow) -> (CGFloat, Int, Int) { (max(120, w.minimum.width) * max(100, w.minimum.height), evicted.contains(w.id) ? 1 : 0, w.id) }
                guard let biggest = candidates.max(by: { key($0) < key($1) }) else { break }
                groups = groups.map { $0.filter { $0 != biggest.id } }.filter { !$0.isEmpty }
                noRoom.append(biggest)
            }
            evicted.subtract(group.map(\.id)); evicted.formUnion(noRoom.map(\.id))
            states[screen.id] = state
            states[screen.id]?.groups = groups
            plans[screen.id] = plan
            for (index, ids) in groups.enumerated() {
                guard let target = plan?.frames[index] else { continue }
                for window in group where ids.contains(window.id) {
                    if originals[window.id] == nil { originals[window.id] = window.frame; if !testing { record(nil, .none, placed: true) } }
                    // Drift correction gave up on this very tile (the app keeps moving it back): not animated again
                    // at each layout. A new tile, or "Ranger à nouveau", tries again.
                    if window.lastTarget.map({ DriftTracker.same($0, target) }) == true, window.drift.exhausted(for: target) { continue }
                    place(window, target: target)
                }
                // First time a window waits behind another one: explain the stack once.
                if ids.count > 1, let top = ids.last, newIDs.contains(top), !stackNoticeSeen,
                   notify(Notice(title: "Empilée dans cette case", message: KeyboardLayout.localized("Appuie sur ⌃⌥` ou clique sur la poignée au-dessus de la fenêtre pour changer."), symbol: "square.3.layers.3d"), on: screen, automatic: true) {
                    stackNoticeSeen = true; persist()
                }
            }
            overflow += noRoom
            overflowIDs.formUnion(overflow.map(\.id))
            for window in overflow {
                if originals[window.id] == nil { originals[window.id] = window.frame }
                // Floats in the middle once, at its own size within the screen, then stays where the user puts it.
                let size = CGSize(width: min(max(window.minimum.width, window.original.width), screen.frame.width - 40),
                                  height: min(max(window.minimum.height, window.original.height), screen.frame.height - 40))
                let target = CGRect(x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2, width: size.width, height: size.height).integral
                guard !overflowNoticed.contains(window.id) else { continue }
                overflowNoticed.insert(window.id)
                place(window, target: target)
                if testing { continue }
                if noRoom.contains(where: { $0.id == window.id }) { offerRoom(for: window, on: screen, capacity: capacity) }
                else { fullNotice = screen }
            }
        }
        // One notice however many windows overflowed, and only if nothing the user did was just announced.
        if let screen = fullNotice {
            // A window in excess only joins the layout by ⌘-drag (a plain drag just moves it).
            let message = "⌘-glisse la fenêtre en trop sur une case pour l’y ranger, ⌘⌥ pour l’empiler."
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.notify(Notice(title: "Ce Space est plein", message: message, symbol: "square.grid.2x2"), on: screen, automatic: true)
            }
        }
        // Once for all screens (per screen, each one wiped the others' entries and their windows snapped back to the
        // middle at every layout). A window away (another Space, minimised) keeps its entry until it is closed.
        // The frozen focused screen and full-screen Spaces keep their entries too.
        let skipped = Set(displays.filter { $0.id == focusSnapshot?.screen || $0.fullScreen }.map(\.id))
        let showing = Set(windows.filter { !skipped.contains(display(for: $0)?.id ?? "") }.map(\.id))
        overflowNoticed = overflowNoticed.filter { overflowIDs.contains($0) || !showing.contains($0) }
        if UserDefaults.standard.bool(forKey: "debugDump") { dumpState() }
    }
    /// Native tabs are separate windows: when a tab shows, the window of the tab that just hid (same app, same
    /// frame) leaves. The new one takes exactly its place instead of arriving as a new window. Returns the heirs.
    private func inheritTabs(group: [TrackedWindow], previous: Set<Int>, state: inout StackLayout) -> Set<Int> {
        let appeared = group.filter { !previous.contains($0.id) && state.tile(of: $0.id) == nil }
        guard !appeared.isEmpty else { return [] }
        let current = Set(group.map(\.id))
        let vanished = previous.subtracting(current).compactMap { id -> TrackedWindow? in
            // Still existing but not showing (a background tab), or closed in this very scan (closing a tab).
            if let window = catalog.known.first(where: { $0.id == id }) {
                return !window.visible && !window.minimized && window.eligible && !window.floated ? window : nil
            }
            return catalog.departed.first { $0.id == id }
        }.filter { state.tile(of: $0.id) != nil }
        guard !vanished.isEmpty else { return [] }
        let pairs = StackLayout.heirs(appeared: appeared.map { SlotWindow(id: $0.id, pid: $0.pid, frame: $0.frame) },
                                      vanished: vanished.map { SlotWindow(id: $0.id, pid: $0.pid, frame: $0.frame) })
        state.inherit(pairs)
        for pair in pairs { if let rank = stackRank[pair.old] { stackRank[pair.new] = rank } }
        return Set(pairs.map(\.new))
    }
    /// Diagnostic snapshot for testing (enabled with `defaults write io.github.yaibnmo.mosaique debugDump -bool true`).
    private func dumpState() {
        var lines = ["\(Date())"]
        for screen in displays {
            lines.append("screen \(screen.name) \(screen.id) frame \(screen.frame) config \(config(for: screen))")
            for (index, ids) in (states[screen.id]?.groups ?? []).enumerated() {
                let names = ids.map { id in catalog.known.first { $0.id == id }.map { "\($0.appName)#\(id) frame=\($0.frame) target=\(String(describing: $0.lastTarget)) min=\($0.minimum)" } ?? "?\(id)" }
                lines.append("  tile \(index) \(plans[screen.id]?.frames[safe: index].map { "\($0)" } ?? "-"): " + names.joined(separator: " | "))
            }
        }
        lines.append("floating/overflow: " + windows.filter { w in !states.values.contains { $0.tile(of: w.id) != nil } }.map { "\($0.appName)#\($0.id) floated=\($0.floated) frame=\($0.frame)" }.joined(separator: ", "))
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Mosaïque")
        try? lines.joined(separator: "\n").write(to: root.appendingPathComponent("state.txt"), atomically: true, encoding: .utf8)
    }

    /// Moves a window, with the reference spring unless `animated` is false. Learns minimum sizes from refusals.
    @discardableResult func place(_ window: TrackedWindow, target: CGRect, animated: Bool = true) -> Bool {
        window.lastTarget = target
        if window.animatingTo.map({ approximatelyEqual($0, target, tolerance: 1) }) == true { return true }
        // Already there, or where the app settled for this very target (a grid-snapping or size-limited window
        // would otherwise be animated again at every layout).
        if window.animatingTo == nil && (approximatelyEqual(window.frame, target) || window.isSettled(for: target)) { return true }
        guard animated, !testing, WindowAnimator.shared.duration > 0 else {
            WindowAnimator.shared.cancel(window.id); window.animatingTo = nil
            let result = axSetFrame(window.element, target)
            return handlePlacement(window, target: target, result: result)
        }
        window.animatingTo = target
        WindowAnimator.shared.animate(id: window.id, element: window.element, from: window.frame, to: target) { [weak self, weak window] result in
            guard let self, let window else { return }
            window.animatingTo = nil
            self.handlePlacement(window, target: target, result: result)
            self.scheduleDecorations()
        }
        return true
    }
    /// Windows landing together (a whole layout) redraw the overlays once, on the next run-loop turn.
    private func scheduleDecorations() {
        guard !decorationsPending else { return }
        decorationsPending = true
        DispatchQueue.main.async { [weak self] in self?.decorationsPending = false; self?.updateDecorations() }
    }
    @discardableResult private func handlePlacement(_ window: TrackedWindow, target: CGRect, result: FrameWrite) -> Bool {
        if let actual = result.actual { window.frame = actual }
        guard !result.accepted else { window.refusal = nil; window.refusalRounds = 0; window.settled = nil; return true }
        // A transport error (busy app) leaves nothing to learn: drift correction tries again after two scans.
        // Nor is one opening animation a minimum: the refusal must repeat after a moment.
        if result.error == .success, let actual = result.actual, actual.width > target.width + 3 || actual.height > target.height + 3 {
            let now = Date.timeIntervalSinceReferenceDate
            window.refusalRounds += 1
            let confirmed = window.refusal.map { prior in approximatelyEqual(prior.target, target) && now - prior.time > 0.35
                && abs(prior.actual.width - actual.width) < 3 && abs(prior.actual.height - actual.height) < 3 } ?? false
            // Confirmed, or refused 3 times in a row (the target kept changing): that size is the minimum on the
            // refused axis. Each round raises it, so the retries below always end.
            if confirmed || window.refusalRounds >= 3 {
                window.minimum = CGSize(width: actual.width > target.width + 3 ? actual.width : window.minimum.width,
                                        height: actual.height > target.height + 3 ? actual.height : window.minimum.height)
                // A "minimum" of nearly the whole screen is never remembered for the app.
                if let screen = display(for: window), window.minimum.width < screen.frame.width * 0.9, window.minimum.height < screen.frame.height * 0.9 {
                    learned[window.bundle] = [window.minimum.width, window.minimum.height]; persist()
                }
                window.refusal = nil; window.refusalRounds = 0
            } else if window.refusal.map({ !approximatelyEqual($0.target, target) }) ?? true {
                // A refusal for another target says nothing about this one: this one is checked from now.
                window.refusal = (target, actual.size, now)
            }
            // One delayed layout for every refusal of this moment.
            if refusalWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.refusalWork = nil
                    if !self.testing { self.arrange() }
                }
                refusalWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            }
        } else if let actual = result.actual, let known = learned[window.bundle], known.count == 2,
                  actual.width + 3 < known[0] || actual.height + 3 < known[1] {
            // The app accepted a smaller size than remembered: the remembered size comes down by itself.
            learned[window.bundle] = [min(known[0], actual.width), min(known[1], actual.height)]; persist()
        }
        // Smaller than asked, or not moved: that is where the app stops for this target. It is not asked again
        // (no fight), and once a later scan confirms it, a smaller window is centred in its tile (correctDrift).
        if result.error == .success, let actual = result.actual, actual.width <= target.width + 3, actual.height <= target.height + 3,
           !(window.settled.map { approximatelyEqual($0.target, target, tolerance: 1) && approximatelyEqual($0.actual, actual) } ?? false) {
            window.settled = (target, actual, false)
        }
        return false
    }

    // MARK: Focus, Clean Space, floating
    /// ⌃⌥Z: the active window fills its screen; again (or on the focused screen) puts it back. Pressed for a window on
    /// another screen, Focus moves there: one screen is focused at a time.
    func toggleFocus() {
        guard enabled, trusted, !stageManager else { return }
        let window = activeManaged
        if let focus = focusSnapshot {
            endFocus(); updateDecorations(); updateStatus()
            guard let window, window.id != focus.window.id, display(for: window)?.id != focus.screen else { return }
        }
        guard let window, !window.floated, let screen = display(for: window), !screen.fullScreen else { return }
        let tile = states[screen.id]?.tile(of: window.id).flatMap { plans[screen.id]?.frames[safe: $0] }
        focusSnapshot = FocusState(window: window, frame: tile ?? window.lastTarget ?? window.frame, screen: screen.id, uuid: screen.uuid, area: screen.frame)
        knownIDs[screen.id] = Set(windows.filter { display(for: $0)?.id == screen.id && !$0.floated }.map(\.id))
        let target = screen.frame.insetBy(dx: effectiveGap, dy: effectiveGap)
        place(window, target: target)
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        focusActive = true
        if !isClean(screen.id) { FocusTag.shared.show(on: ScreenSpace.cocoa(target)) }
        hud.dismiss(); updateDecorations(); updateStatus()
        record("focus", .keyboard)
    }
    /// Ends Focus mode. With `restore`, the window goes back to its tile, but only while it still shows on its
    /// screen's Space: a window that is gone, away or elsewhere is left to the layout (`dirty`).
    /// `animated: false` writes the frame before returning (quit).
    func endFocus(restore: Bool = true, animated: Bool = true) {
        guard let focus = focusSnapshot else { return }
        focusSnapshot = nil; focusActive = false
        if cleanFocusID == focus.window.id { cleanFocusID = nil }
        FocusTag.shared.hide()
        dirty = true
        guard restore, displays.contains(where: { $0.id == focus.screen }), windows.contains(focus.window),
              display(for: focus.window)?.id == focus.screen else { return }
        let tile = states[focus.screen]?.tile(of: focus.window.id).flatMap { plans[focus.screen]?.frames[safe: $0] }
        place(focus.window, target: tile ?? focus.frame, animated: animated)
    }
    /// Ends Focus only when it holds that screen (a command acting there).
    private func endFocus(on screenID: String?, restore: Bool = true, animated: Bool = true) {
        if let screenID, focusSnapshot?.screen == screenID { endFocus(restore: restore, animated: animated) }
    }
    /// Quit: Clean Space, No peek and Focus end synchronously, without animation (the process exits right after),
    /// and pending settings are written.
    func prepareForQuit() {
        timer?.invalidate(); timer = nil; deferred?.cancel(); deferred = nil
        dragTimer?.invalidate(); dragTimer = nil; drag = nil; dragKind = .none
        noPeek = false
        endCleanSpace(animated: false)
        endFocus(animated: false)
        flushPersist()
    }
    /// ⌃⌥P: the screen of the active window turns plain around it, in this Space only. Pressed again where it shows,
    /// it ends; pressed while it waits in a Space not showing, it moves here (as Focus does).
    func toggleCleanSpace() {
        if cleanSpace {
            let elsewhere = !cleanShowing
            endCleanSpace(); updateDecorations()
            guard elsewhere else { return }
        }
        guard enabled, trusted, !stageOn else { return }
        let window = activeManaged
        guard let screen = window.flatMap(display(for:)) ?? pointerDisplay, !screen.fullScreen else { return }
        cleanDisplay = screen.id; cleanUUID = screen.uuid; cleanSpace = true
        hud.dismiss()
        var hole = CGRect(x: screen.frame.midX, y: screen.frame.midY, width: 0, height: 0)
        if let window, display(for: window)?.id == screen.id {
            if !window.floated && focusSnapshot?.window.id != window.id {
                toggleFocus()
                // Remembered so that ending Clean Space ends this Focus only, not one the user started.
                if focusSnapshot?.window.id == window.id { cleanFocusID = window.id }
            }
            hole = focusSnapshot?.window.id == window.id ? screen.frame.insetBy(dx: effectiveGap, dy: effectiveGap) : window.target
            cleanHoleID = window.id
        }
        cleanHole = hole
        cleanPanel.close(screen: ScreenSpace.cocoa(screen.frame), around: ScreenSpace.cocoa(hole), color: cleanColor)
        FocusTag.shared.hide()
        updateDecorations()
        record("cleanSpace", .keyboard)
    }
    /// Clean Space ends: the panels slide open if its Space shows, or simply go (another Space, screen unplugged,
    /// sleep) so nothing is left behind. The Focus Clean Space started itself ends with it (`restore`: back to its tile).
    func endCleanSpace(restore: Bool = true, animated: Bool = true) {
        guard cleanSpace else { return }
        let showing = cleanShowing, screen = cleanDisplay, started = cleanFocusID
        cleanSpace = false; cleanDisplay = nil; cleanUUID = nil; cleanHoleID = nil; cleanHole = nil; cleanFocusID = nil
        if showing && animated { cleanPanel.open() } else { cleanPanel.orderOut(nil) }
        if let started, focusSnapshot?.window.id == started { endFocus(on: screen, restore: restore, animated: animated) }
    }
    /// The Clean Space hole follows the window it shows: its tile, its zoomed frame, or where it floats.
    private func followClean(_ window: TrackedWindow, frame: CGRect? = nil) {
        let rect = frame ?? (window.floated ? window.frame : window.target)
        cleanHoleID = window.id
        guard cleanHole.map({ !approximatelyEqual($0, rect, tolerance: 1) }) ?? true else { return }
        cleanHole = rect
        cleanPanel.follow(window: ScreenSpace.cocoa(rect))
    }
    func toggleFloat() {
        guard enabled, let window = activeManaged, let screen = display(for: window) else { return }
        // The focused window itself is about to move anyway; another one coming back to the focused screen ends Focus there.
        if focusSnapshot?.window.id == window.id { endFocus(restore: false) } else { endFocus(on: screen.id) }
        hud.dismiss()
        window.floated.toggle()
        if window.floated {
            // Centred at 60 % × 75 % of the usable area, then left wherever the user moves it.
            let area = screen.frame.insetBy(dx: effectiveGap, dy: effectiveGap)
            let size = CGSize(width: min(area.width, max((area.width * 0.6).rounded(), window.minimum.width)),
                              height: min(area.height, max((area.height * 0.75).rounded(), window.minimum.height)))
            place(window, target: CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height).integral)
            AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
            states[screen.id]?.remove(window.id)
        }
        // A window tiled again takes back its tile when there is room (StackLayout remembers it).
        arrange()
        record("float", .keyboard)
    }
    func proposeFloatRule() {
        // A window already floating by a rule is not managed, but still gets its answer below.
        guard let window = activeManaged ?? activeWindow.flatMap({ w in floatRules.contains { $0.matches(bundle: w.bundle, title: w.title) } ? w : nil }),
              let screen = display(for: window) else { return }
        window.readTitle()
        let words = window.title.split(whereSeparator: { $0.isWhitespace }).prefix(2).joined(separator: " ")
        guard !window.title.isEmpty, !words.isEmpty else {
            notify(Notice(title: "Cette fenêtre n’a pas de titre", message: "Fais-la flotter avec ⌃⌥F à chaque fois, ou exclus l’app entière.", symbol: "questionmark.square.dashed"), on: screen); return
        }
        let rule = FloatRule(bundle: window.bundle, prefix: words)
        if floatRules.contains(rule) {
            notify(Notice(title: "Flotte déjà à chaque fois", message: "Cette fenêtre figure dans Réglages › Apps.", symbol: "checkmark"), on: screen); return
        }
        pendingRule = rule
        NSSound(named: "Tink")?.play()
        ActionCard.shared.show(title: "Toujours faire flotter les fenêtres « \(words) » ?",
                               message: "Mosaïque fera flotter les fenêtres de \(window.appName) dont le titre commence par ces mots.",
                               buttons: [("Toujours flotter", true, { [weak self] in self?.confirmFloatRule() }), ("Pas maintenant", false, { [weak self] in self?.pendingRule = nil })],
                               near: ScreenSpace.cocoa(window.frame), timeout: 12)
    }
    func confirmFloatRule() {
        guard let rule = pendingRule else { return }
        if !floatRules.contains(rule) { floatRules.append(rule) }
        pendingRule = nil
    }

    /// "Besoin de place": a card under the title bar of a window that had to float, at most once a day per app.
    private func offerRoom(for window: TrackedWindow, on screen: DisplayOption, capacity: Int) {
        guard !roomCardMuted.contains(window.bundle) else { return }
        if let last = roomCardShown[window.bundle], Date().timeIntervalSince(last) < 86_400 { return }
        roomCardShown[window.bundle] = Date(); persist()
        var buttons: [(String, Bool, () -> Void)] = []
        let others = displays.filter { other in other.id != screen.id && canReceive(other) && (states[other.id]?.groups.count ?? 0) < TileLayout.capacity(config(for: other), bounds: other.frame, gap: effectiveGap) }
        // The card stays up to 6 s: by the time a button is pressed the window may have closed, left for another
        // Space or screen, or that screen may show another Space, or tiling paused. The button then does nothing.
        let id = window.id, bundle = window.bundle
        let stillHere: (WindowEngine) -> TrackedWindow? = { engine in
            guard engine.operating else { return nil }
            return engine.windows.first { $0.id == id }.flatMap { engine.display(for: $0)?.id == screen.id ? $0 : nil }
        }
        if let other = others.first {
            buttons.append(("Déplacer vers \(other.name)", true, { [weak self] in
                guard let self, let window = stillHere(self), let target = self.displays.first(where: { $0.id == other.id }), self.canReceive(target) else { return }
                self.transfer(window, to: target)
            }))
        }
        if capacity > 1 {
            let fewer = capacity - 1
            buttons.append(("Utiliser \(fewer) fenêtre\(fewer > 1 ? "s" : "") ici", others.isEmpty, { [weak self] in
                guard let self, stillHere(self) != nil else { return }
                self.states[screen.id]?.groups.insert([id], at: 0)
                self.changeSettings(for: screen) { $0.capacity = fewer }
            }))
        }
        buttons.append(("La laisser flotter", false, {}))
        buttons.append(("Ne plus afficher pour \(window.appName)", false, { [weak self] in self?.roomCardMuted.insert(bundle) }))
        let frame = ScreenSpace.cocoa(window.lastTarget ?? window.frame)
        ActionCard.shared.show(title: "Besoin de plus de place", message: "\(window.appName) ne peut pas devenir assez petite pour sa place.",
                               buttons: buttons, near: CGRect(x: frame.minX, y: frame.maxY - 40, width: frame.width, height: 40), timeout: 6)
    }

    // MARK: Selection and stacks
    func select(_ id: Int) {
        guard trusted, let window = catalog.known.first(where: { $0.id == id }) else { return }
        // Focus is not ended here: the next scan does, if this window is another tiled one of the focused screen.
        lastActiveID = id
        if window.minimized { AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
        // Since macOS 14, activate() from a background app is only a request; Accessibility brings the app forward directly.
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid { NSRunningApplication(processIdentifier: window.pid)?.activate() }
        for key in states.keys { states[key]?.activate(id) }
        lastExternalPID = window.pid
        scheduleScan()
    }
    func cycleStack(_ step: Int = 1, notify: Bool = true) {
        guard enabled, let window = activeWindow else { return }
        guard let group = states.values.flatMap(\.groups).first(where: { $0.contains(window.id) }), group.count > 1 else {
            if notify, let screen = display(for: window) {
                self.notify(Notice(title: "Rien d’empilé ici", message: "Un écran plein empile les nouvelles fenêtres dans la case où tu travailles.", symbol: "square.3.layers.3d"), on: screen)
            }
            return
        }
        // Members are visited in the order they joined; the showing order stays most-recent-last.
        let ordered = barOrder(group)
        guard let index = ordered.firstIndex(of: window.id) else { return }
        select(ordered[(index + step + ordered.count) % ordered.count])
        record("stack", notify ? .keyboard : .mouse)
    }
    func cycleWindow(_ step: Int) {
        guard enabled else { return }
        let ids = displays.flatMap { states[$0.id]?.groups.compactMap(\.last) ?? [] }
        guard !ids.isEmpty else { return }
        let index = activeWindow.flatMap { ids.firstIndex(of: $0.id) } ?? (step > 0 ? -1 : 0)
        select(ids[(index + step + ids.count) % ids.count])
        record("cycle", .keyboard)
    }
    func primary() {
        guard enabled, let window = activeManaged, let screen = display(for: window), let primary = states[screen.id]?.groups.first?.last, primary != window.id else { return }
        endFocus(on: screen.id, restore: false); states[screen.id]?.swap(window.id, primary); arrange()
        record("primary", .keyboard)
    }
    func isPrimary(_ window: TrackedWindow) -> Bool {
        display(for: window).flatMap { states[$0.id]?.groups.first?.contains(window.id) } ?? false
    }
    func move(_ direction: Direction) {
        guard enabled, let window = activeManaged, let screen = display(for: window),
              let state = states[screen.id], let tile = state.tile(of: window.id),
              let frames = plans[screen.id]?.frames, frames.indices.contains(tile) else { return }
        endFocus(on: screen.id, restore: false)
        record("move", .keyboard)
        if let next = direction.neighbor(of: tile, in: frames), let id = state.groups[safe: next]?.last {
            states[screen.id]?.swap(window.id, id); arrange(); select(window.id); return
        }
        let screens = displays.filter { $0.id != screen.id && canReceive($0) }.compactMap { other -> (DisplayOption, CGFloat)? in direction.score(from: screen.frame, to: other.frame).map { (other, $0) } }
        if let next = screens.min(by: { $0.1 < $1.1 })?.0 { transfer(window, to: next) }
    }
    /// ⌃⌥⌘ + arrow: activates the window showing in the tile that way, else the nearest tile of the next screen
    /// that way. Nothing moves. Starts from the active window's tile, its frame if it floats, or the pointer.
    func activate(_ direction: Direction) {
        guard enabled else { return }
        let window = activeWindow.flatMap { active in windows.first { $0.id == active.id } }
        guard let screen = window.flatMap(display(for:)) ?? pointerDisplay else { return }
        let from = window.map { tileFrame(of: $0, on: screen) ?? $0.target } ?? CGRect(origin: ScreenSpace.axPoint(NSEvent.mouseLocation), size: .zero)
        // On the focused screen only the focused window shows: the next one is on another screen.
        if !isFocused(screen: screen.id), let frames = plans[screen.id]?.frames, let groups = states[screen.id]?.groups {
            let next: Int?
            if let window, let tile = states[screen.id]?.tile(of: window.id) { next = direction.neighbor(of: tile, in: frames) }
            else { next = direction.neighbor(from: from, in: frames) }
            if let next, let id = groups[safe: next]?.last { select(id); record("direction", .keyboard); return }
        }
        let screens = displays.filter { $0.id != screen.id && !$0.fullScreen }.compactMap { other -> (DisplayOption, CGFloat)? in direction.score(from: screen.frame, to: other.frame).map { (other, $0) } }
        guard let next = screens.min(by: { $0.1 < $1.1 })?.0 else { return }
        var target: Int?
        if isFocused(screen: next.id) { target = focusSnapshot?.window.id }
        else if let frames = plans[next.id]?.frames, let groups = states[next.id]?.groups, let index = direction.entry(from: from, into: frames) { target = groups[safe: index]?.last }
        if let target { select(target); record("direction", .keyboard) }
    }
    /// "Déplacer vers" / "Écran suivant": the next screen in order that can take the window.
    func nextScreen() {
        guard operating, let window = activeManaged, let screen = display(for: window), let index = displays.firstIndex(where: { $0.id == screen.id }) else { return }
        let order = displays[(index + 1)...] + displays[..<index]
        guard let next = order.first(where: canReceive) else { return }
        transfer(window, to: next)
    }
    /// Sends a window to another screen: it joins as the newest window, or when that screen is full it swaps
    /// with (or stacks on) the window it lands on, following Settings › Layout › Moving into a full screen.
    /// It moves once, straight to the tile it ends in. `source` is the screen it leaves when its frame no longer
    /// says so (dropped there by a drag).
    func transfer(_ window: TrackedWindow, to screen: DisplayOption, from source: DisplayOption? = nil, landing: CGPoint? = nil, stackOnFull: Bool? = nil) {
        guard operating, canReceive(screen), let source = source ?? display(for: window), source.id != screen.id else { return }
        if focusSnapshot?.window.id == window.id { endFocus(restore: false) }
        // Arriving on a focused screen ends Focus there; its window is laid out again with the newcomer.
        endFocus(on: screen.id, restore: false)
        let capacity = TileLayout.capacity(config(for: screen), bounds: screen.frame, gap: effectiveGap)
        let groups = states[screen.id]?.groups ?? []
        let landingTile: Int? = {
            guard let frames = plans[screen.id]?.frames, !frames.isEmpty else { return nil }
            let p = landing ?? CGPoint(x: screen.frame.minX + (window.target.midX - source.frame.minX) / source.frame.width * screen.frame.width,
                                          y: screen.frame.minY + (window.target.midY - source.frame.minY) / source.frame.height * screen.frame.height)
            return frames.indices.min { hypot(frames[$0].midX - p.x, frames[$0].midY - p.y) < hypot(frames[$1].midX - p.x, frames[$1].midY - p.y) }
        }()
        let center = CGRect(x: screen.frame.midX - window.frame.width / 2, y: screen.frame.midY - window.frame.height / 2, width: min(window.frame.width, screen.frame.width), height: min(window.frame.height, screen.frame.height))
        if groups.count < capacity || landingTile == nil {
            states[source.id]?.remove(window.id)
            // Sent on purpose: it arrives as the newest window there, not at a place it once had. Its tile is known
            // now, so it goes there directly instead of stopping in the middle first.
            var state = states[screen.id] ?? StackLayout()
            state.forget(window.id); state.insert(window.id, onTile: state.groups.count)
            states[screen.id] = state
            let plan = TileLayout.plan(in: screen.frame, minimums: tileMinimums(state.groups), settings: config(for: screen), gap: effectiveGap)
            place(window, target: plan?.frames.last ?? center)
        } else if let tile = landingTile, groups.indices.contains(tile) {
            let stack = stackOnFull ?? (moveIntoFull == "stack")
            let sourceState = states[source.id]
            states[source.id]?.remove(window.id)
            if stack {
                states[screen.id]?.insert(window.id, onTile: tile)
                place(window, target: plans[screen.id]?.frames[safe: tile] ?? center)
            } else if let otherID = groups[tile].last, let other = catalog.known.first(where: { $0.id == otherID }) {
                // Undo the removal above: the two windows trade places instead.
                let back = tileFrame(of: window, on: source) ?? window.lastTarget ?? window.frame
                states[source.id] = sourceState
                states[source.id]?.replace(window.id, with: otherID)
                states[screen.id]?.replace(otherID, with: window.id)
                place(window, target: plans[screen.id]?.frames[safe: tile] ?? center)
                place(other, target: back)
            }
        }
        arrange(); select(window.id)
    }
    /// The frame of a window's tile in the current plan of its screen.
    private func tileFrame(of window: TrackedWindow, on screen: DisplayOption? = nil) -> CGRect? {
        guard let screen = screen ?? display(for: window), let tile = states[screen.id]?.tile(of: window.id) else { return nil }
        return plans[screen.id]?.frames[safe: tile]
    }
    private func stack(_ id: Int, on target: Int, from sourceID: String? = nil) {
        guard enabled, let screen = displays.first(where: { states[$0.id]?.tile(of: target) != nil }),
              let window = catalog.known.first(where: { $0.id == id }) else { return }
        if focusSnapshot?.window.id == id { endFocus(restore: false) }
        endFocus(on: screen.id, restore: false)
        guard let tile = states[screen.id]?.tile(of: target) else { return }
        let source = sourceID ?? display(for: window)?.id
        if source != screen.id {
            states[source ?? ""]?.remove(id)
            states[screen.id]?.insert(id, onTile: tile)
            place(window, target: plans[screen.id]?.frames[safe: tile] ?? window.frame)
        } else { states[screen.id]?.move(id, to: tile) }
        arrange(); select(id)
    }
    /// A floating or overflow window ⌘-dropped on a tile joins the layout there, on this screen or another: it shows
    /// in that tile. The window it covers waits behind it when full screens stack (`whenFull`); otherwise the
    /// layout leaves that one out and it floats in the middle as the window in excess. ⌥ (stack) lands the same way.
    private func join(_ window: TrackedWindow, from sourceID: String, to screen: DisplayOption, tile: Int) {
        guard operating, canReceive(screen) else { return }
        if focusSnapshot?.window.id == window.id { endFocus(restore: false) }
        endFocus(on: screen.id, restore: false)
        window.floated = false
        overflowNoticed.remove(window.id); evicted.remove(window.id)
        states[sourceID]?.remove(window.id)
        states[screen.id]?.insert(window.id, onTile: tile)
        place(window, target: plans[screen.id]?.frames[safe: tile] ?? window.frame)
        arrange(); select(window.id)
    }

    // MARK: Resizing
    func resize(_ step: Double) {
        guard enabled, let window = activeManaged, let screen = display(for: window), let tile = states[screen.id]?.tile(of: window.id) else { return }
        endFocus(on: screen.id, restore: false)
        let count = states[screen.id]?.groups.count ?? 0
        guard count > 1 else { sizeLimit(grow: step > 0, on: screen); return }
        var config = config(for: screen)
        let style = TileLayout.style(config.kind, bounds: screen.frame)
        let old = TileLayout.fullRatios(config, style, count: count)
        let wanted = TileLayout.grow(config, tile: tile, count: count, bounds: screen.frame, step: step)
        let mins = minimums(on: screen)
        let fitted = TileLayout.bisect(old: old, new: wanted) { ratios in
            var test = config; test.ratios = ratios
            guard let plan = TileLayout.plan(in: screen.frame, minimums: mins, settings: test, gap: self.effectiveGap) else { return false }
            return zip(plan.frames, mins).allSatisfy { $0.width + 0.5 >= $1.width && $0.height + 0.5 >= $1.height }
        }
        let moved = zip(old, fitted).contains { abs($0 - $1) > 0.002 }
        guard moved else { sizeLimit(grow: step > 0, on: screen); return }
        config.ratios = fitted
        setConfig(config, for: screen); arrange()
        record("resize", .keyboard)
    }
    /// Minimum size of each tile for layout: what its windows accept, at least 120 × 100.
    private func tileMinimums(_ groups: [[Int]]) -> [CGSize] {
        groups.map { ids in
            let members = windows.filter { ids.contains($0.id) }
            return CGSize(width: members.map { max(120, $0.minimum.width) }.max() ?? 120, height: members.map { max(100, $0.minimum.height) }.max() ?? 100)
        }
    }
    /// Minimum size of each tile: what its apps accept, and never below a usable size.
    private func minimums(on screen: DisplayOption) -> [CGSize] {
        (states[screen.id]?.groups ?? []).map { ids in
            let members = windows.filter { ids.contains($0.id) }
            return CGSize(width: max(TileLayout.usableSize.width, members.map(\.minimum.width).max() ?? 0),
                          height: max(TileLayout.usableSize.height, members.map(\.minimum.height).max() ?? 0))
        }
    }
    private func sizeLimit(grow: Bool, on screen: DisplayOption) {
        notify(Notice(title: grow ? "Taille maximale atteinte" : "Taille minimale atteinte", symbol: grow ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left", sound: true), on: screen)
    }
    func resetSizes(for screen: DisplayOption? = nil) {
        guard let screen = screen ?? activeWindow.flatMap(display(for:)) ?? selected else { return }
        changeSettings(for: screen) { $0.ratios = [] }
    }

    // MARK: Drag: a drop on another tile swaps (⌘ or, with `dragSwaps`, a plain drag), ⌥ stacks, edges resize live
    private func beginDrag() {
        guard dragAllowed else { drag = nil; return }
        // The window under the pointer, frontmost first: at mouse-down its app may not be active yet. A window still
        // landing is hit where it is drawn now or where it is going.
        let p = ScreenSpace.axPoint(NSEvent.mouseLocation)
        let under = windows.filter { w in [w.frame, w.animatingTo].contains { $0?.insetBy(dx: -6, dy: -6).contains(p) == true } }
            .min { catalog.depth[$0.id, default: .max] < catalog.depth[$1.id, default: .max] }
        guard let window = under ?? activeWindow.flatMap({ w in windows.first { $0.id == w.id } }), let screen = display(for: window) else { drag = nil; return }
        let tiled = states[screen.id]?.tile(of: window.id) != nil
        // A still window is read once, now; one still landing is read again at each tick until the pointer moves.
        let settling = window.animatingTo != nil
        drag = DragState(window: window, start: settling ? window.frame : axFrame(window.element) ?? window.frame, screen: screen.id, tiled: tiled,
                         back: tiled ? tileFrame(of: window, on: screen) ?? window.lastTarget : nil, pointer: p, settling: settling)
        dragKind = .none
        dragTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.dragStep() }
        RunLoop.main.add(timer, forMode: .common); dragTimer = timer
    }
    /// 60 times a second while the button is down. Until the pointer itself moves 3 pt nothing is read (a click is not
    /// a drag), except the frame of a window still landing. Then the window's own change says move or resize.
    private func dragStep() {
        guard var current = drag, NSEvent.pressedMouseButtons & 1 != 0 else { return }
        let window = current.window
        if !current.pointerMoved {
            let p = ScreenSpace.axPoint(NSEvent.mouseLocation)
            guard hypot(p.x - current.pointer.x, p.y - current.pointer.y) > 3 else {
                if current.settling, let live = axFrame(window.element) {
                    drag?.start = live
                    // One last read after it landed, then nothing more.
                    if window.animatingTo == nil { drag?.settling = false }
                }
                return
            }
            current.pointerMoved = true; current.settling = false
            if let target = window.animatingTo {
                // Grabbed mid-move: the move stops here and the gesture is measured from there. Not a drag after
                // all (a jittery click, text selected): the window finishes its move at mouse-up.
                WindowAnimator.shared.cancel(window.id); window.animatingTo = nil
                current.resume = target
                if let live = axFrame(window.element) { current.start = live }
                drag = current
                return
            }
            drag = current
        }
        guard let actual = axFrame(window.element) else { return }
        let start = current.start
        if dragKind == .none {
            if abs(actual.width - start.width) > 2 || abs(actual.height - start.height) > 2 { dragKind = .resize }
            else if hypot(actual.minX - start.minX, actual.minY - start.minY) > 4 { dragKind = .move }
            guard dragKind != .none else { return }
            // A real drag: the stopped move is not resumed, the drop decides.
            hud.dismiss(); drag?.resume = nil
            // Grabbing the focused window ends Focus without touching the sizes: a plain drop or a resize puts it
            // back in its tile, a drop on another tile swaps from there.
            if let focus = focusSnapshot, focus.window.id == current.window.id {
                drag?.back = tileFrame(of: current.window) ?? focus.frame; drag?.fromFocus = true
                endFocus(restore: false)
            }
            // Grips, borders and the glow step aside while the window moves.
            updateDecorations()
        }
        followLive(current.window, frame: actual)
        switch dragKind {
        case .move: updateDropTarget(for: current.window)
        case .resize: if drag?.fromFocus == false { liveResize(current.window, actual: actual, start: start, screenID: current.screen, final: false) }
        case .none: break
        }
    }
    /// What a drop does: "swap", "stack" or nothing. ⌘ or ⌃ always rearrange (⌥ added: stack); a plain or ⌥ drag
    /// only with `dragSwaps`, and only for a tiled window (a floating or overflow one is just being moved; with ⌘ it
    /// joins the layout on the tile it is dropped on).
    private func dropMode(tiled: Bool) -> String? {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) || flags.contains(.control) { return flags.contains(.option) ? "stack" : "swap" }
        guard dragSwaps, tiled else { return nil }
        return flags.contains(.option) ? "stack" : "swap"
    }
    /// The tile under the pointer (or `point`, Cocoa coordinates) whose showing window is not the dragged one.
    /// A Clean Space screen offers none; a focused screen only the focused window's.
    private func tileUnderPointer(excluding id: Int, at point: CGPoint? = nil) -> (screen: DisplayOption, tile: Int, frame: CGRect)? {
        let p = ScreenSpace.axPoint(point ?? NSEvent.mouseLocation)
        for screen in displays where !isClean(screen.id) && !screen.fullScreen {
            guard let frames = plans[screen.id]?.frames, let groups = states[screen.id]?.groups else { continue }
            if let focus = focusSnapshot, focus.screen == screen.id {
                guard focus.window.id != id, screen.frame.contains(p), let tile = groups.firstIndex(where: { $0.contains(focus.window.id) }) else { continue }
                return (screen, tile, focus.window.target)
            }
            if let tile = frames.indices.first(where: { frames[$0].contains(p) }), groups.indices.contains(tile), !groups[tile].contains(id) {
                return (screen, tile, frames[tile])
            }
        }
        return nil
    }
    private func updateDropTarget(for window: TrackedWindow) {
        guard let mode = dropMode(tiled: drag?.tiled ?? false), let target = tileUnderPointer(excluding: window.id) else { dropHighlight.hide(); return }
        dropHighlight.show(ScreenSpace.cocoa(target.frame), text: mode == "stack" ? "Ajouter à la pile" : nil, color: tint)
    }
    /// The No peek and Clean Space holes follow the window being dragged or resized, from its live frame
    /// (at most 30 times a second; the holes of the last decoration pass are reused, no Accessibility call).
    private func followLive(_ window: TrackedWindow, frame: CGRect) {
        if cleanShowing, cleanHoleID == window.id { followClean(window, frame: frame) }
        guard noPeek, Date().timeIntervalSince(lastLiveVeil) > 1.0 / 30 else { return }
        lastLiveVeil = Date()
        let stale = drag?.start ?? window.frame
        let holes = peekCache.filter { !approximatelyEqual($0, stale, tolerance: 6) && !approximatelyEqual($0, window.frame, tolerance: 6) } + [frame]
        for screen in displays where !isClean(screen.id) && !screen.fullScreen {
            decorations[screen.id]?.render(screen: ScreenSpace.cocoa(screen.frame), holes: holes.filter { $0.intersects(screen.frame) }.map(ScreenSpace.cocoa),
                                           dim: dimAmount, outlines: [], color: tint, width: borderWidth, blur: blurOthers)
        }
    }
    private func liveResize(_ window: TrackedWindow, actual: CGRect, start: CGRect, screenID: String, final: Bool) {
        guard operating, let screen = displays.first(where: { $0.id == screenID }), let plan = plans[screen.id],
              let tile = states[screen.id]?.tile(of: window.id) else { return }
        let g = CGFloat(effectiveGap)
        var config = config(for: screen)
        let style = TileLayout.style(config.kind, bounds: screen.frame)
        var ratios = TileLayout.fullRatios(config, style, count: plan.frames.count)
        var changed = false
        for divider in plan.dividers {
            let edgeMoved: CGFloat?
            if divider.first.contains(tile) {
                let old = divider.vertical ? start.maxX : start.maxY, new = divider.vertical ? actual.maxX : actual.maxY
                edgeMoved = abs(new - old) > 1 ? new + g / 2 : nil
            } else if divider.second.contains(tile) {
                let old = divider.vertical ? start.minX : start.minY, new = divider.vertical ? actual.minX : actual.minY
                edgeMoved = abs(new - old) > 1 ? new - g / 2 : nil
            } else { edgeMoved = nil }
            // Only the edges shared with another window move; outside edges do nothing.
            guard let position = edgeMoved, ratios.indices.contains(divider.ratioIndex) else { continue }
            ratios[divider.ratioIndex] = divider.ratio(forPosition: position, gap: g); changed = true
        }
        guard changed else { return }
        config.ratios = ratios
        setConfig(config, for: screen, save: final)
        // Live: loose minimums so the edges follow the pointer. Release: the very plan the next layout computes,
        // so every window lands in one move (no second correction).
        let groups = states[screen.id]?.groups ?? []
        let mins = final ? tileMinimums(groups) : minimums(on: screen).map { CGSize(width: min($0.width, 200), height: min($0.height, 150)) }
        guard let next = TileLayout.plan(in: screen.frame, minimums: mins, settings: config, gap: effectiveGap) else { return }
        plans[screen.id] = next
        // Neighbours follow the pointer one to one, only the window showing in each tile (one write per tile and
        // tick; the ones waiting behind follow at release). The dragged window stays the user's until release.
        for (index, ids) in groups.enumerated() where next.frames.indices.contains(index) {
            for member in windows where ids.contains(member.id) && (final || (member.id == ids.last && member.id != window.id)) {
                place(member, target: next.frames[index], animated: final)
            }
        }
    }
    private func finishDrag() {
        dragTimer?.invalidate(); dragTimer = nil
        dropHighlight.hide()
        let kind = dragKind
        // Only a real drag lays out again; a click leaves every window where it is.
        defer { drag = nil; dragKind = .none; if kind != .none { dirty = true; scheduleScan() } }
        guard let drag else { return }
        let window = drag.window
        // Not a drag: a move stopped by the press goes on to where it was heading.
        guard kind != .none else { if let resume = drag.resume { place(window, target: resume) }; return }
        guard dragAllowed, let actual = axFrame(window.element) else { return }
        window.frame = actual
        switch kind {
        case .none: return
        case .resize:
            // The focused window was full screen: its resize says nothing about the tiles. It goes back to its tile.
            if drag.fromFocus { if let back = drag.back { place(window, target: back) }; return }
            liveResize(window, actual: actual, start: drag.start, screenID: drag.screen, final: true)
            persist(); record("resize", .mouse)
        case .move:
            let mode = dropMode(tiled: drag.tiled)
            let pointer = ScreenSpace.axPoint(NSEvent.mouseLocation)
            let targetScreen = displays.first { $0.frame.insetBy(dx: -1, dy: -40).contains(pointer) }
            let source = displays.first { $0.id == drag.screen }
            if let mode, let target = tileUnderPointer(excluding: window.id) {
                // Dropped on the focused screen: Focus ends there and the swap or stack goes on from the tiles.
                endFocus(on: target.screen.id, restore: false)
                guard let otherID = states[target.screen.id]?.groups[safe: target.tile]?.last else { return }
                if !drag.tiled { join(window, from: drag.screen, to: target.screen, tile: target.tile) }
                else if mode == "stack" { stack(window.id, on: otherID, from: drag.screen) }
                else if target.screen.id == drag.screen { states[target.screen.id]?.swap(window.id, otherID); arrange() }
                else if let other = catalog.known.first(where: { $0.id == otherID }) {
                    // Across screens: the two windows trade places.
                    let back = drag.back ?? drag.start
                    states[drag.screen]?.replace(window.id, with: otherID)
                    states[target.screen.id]?.replace(otherID, with: window.id)
                    place(window, target: target.frame); place(other, target: back)
                    arrange()
                } else if let back = drag.back { place(window, target: back) }
                activity.keyboard += 0.5; activity.mouse += 0.5; record("swap", .none)
            } else if let targetScreen, targetScreen.id != drag.screen, drag.tiled, canReceive(targetScreen), let source {
                // A tiled window dropped on another screen joins it as its newest window; a full screen takes it on the
                // tile under the pointer, swapping or stacking as Settings › Layout › Moving into a full screen says.
                // A floating or overflow window just stays where it was dropped.
                transfer(window, to: targetScreen, from: source, landing: pointer)
                record("moveScreen", .mouse)
            } else if drag.tiled, let back = drag.back {
                // Dropped on its own tile or on no tile: it goes back to its place, silently.
                place(window, target: back)
                if !dragSwaps && !drag.fromFocus && !plainDragNoticed, let source, tileUnderPointer(excluding: window.id) != nil {
                    // Swapping by plain drag is off: explain ⌘ once per launch, when the drop was over another tile.
                    plainDragNoticed = true
                    notify(Notice(title: "Un simple glisser ne réorganise pas.", message: "Maintiens ⌘ pour échanger, ou active « Glisser pour échanger » dans Réglages › Disposition.", symbol: "hand.draw"), on: source)
                }
            }
        }
    }
    private func chipDragged(_ id: Int, to point: CGPoint, ended: Bool) {
        // The bar reports a drag inside itself (a reorder) with a point far off screen: no tile is a target then.
        let target = point.x <= -1e5 ? nil : tileUnderPointer(excluding: id, at: point)
        guard ended else {
            if let target { dropHighlight.show(ScreenSpace.cocoa(target.frame), text: "Déplacer ici", color: tint) } else { dropHighlight.hide() }
            return
        }
        dropHighlight.hide()
        guard let target, let otherID = states[target.screen.id]?.groups[safe: target.tile]?.last else { return }
        stack(id, on: otherID)
        record("chip", .mouse)
    }

    // MARK: Hover focus
    private func trackHover() {
        let point = NSEvent.mouseLocation
        let keyAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        if keyAge < lastKeyAge { hoverArmed = false; hoverCandidate = nil }
        lastKeyAge = keyAge
        if point != lastMouse { hoverArmed = true; lastMouse = point }
        guard hoverFocus, hoverArmed, !hud.isVisible, NSEvent.pressedMouseButtons == 0, Date() >= hoverQuietUntil,
              !NSApp.windows.contains(where: { $0 is TabViewWindow && $0.isVisible }) else { hoverCandidate = nil; return }
        let p = ScreenSpace.axPoint(point)
        // Not on a frozen screen (Focus), a plain one (Clean Space) or a full-screen app.
        guard let screen = displays.first(where: { $0.frame.contains(p) }), !isFocused(screen: screen.id), !isClean(screen.id), !screen.fullScreen,
              let showing = states[screen.id]?.groups.compactMap(\.last) else { hoverCandidate = nil; return }
        guard let target = windows.first(where: { showing.contains($0.id) && ($0.lastTarget ?? $0.frame).contains(p) }), target.id != lastActiveID else { hoverCandidate = nil; return }
        if hoverCandidate?.0 != target.id { hoverCandidate = (target.id, Date()) }
        else if let time = hoverCandidate?.1, Date().timeIntervalSince(time) >= 0.15 {
            hoverArmed = false; hoverCandidate = nil
            // Only the window the pointer really rests on: a floating window, a menu, a popover, the Dock or a panel
            // on top of the tile keeps the focus where it is (until the pointer moves again).
            guard let top = topWindow(at: p), top.pid == target.pid, target.number.map({ $0 == top.number }) ?? true else { return }
            select(target.id)
        }
    }

    // MARK: Overlays
    private func clearDecorations() {
        grips.values.forEach { $0.close() }; grips.removeAll(); hud.dismiss(animated: false)
        decorations.values.forEach { $0.close() }; decorations.removeAll()
        glow.hide(); dropHighlight.hide()
    }
    private func tabs(_ ids: [Int]) -> [StackTab] {
        let showing = ids.last
        let members = ids.compactMap { id in catalog.known.first(where: { $0.id == id }) }
        return barOrder(ids).compactMap { id -> StackTab? in
            guard let member = members.first(where: { $0.id == id }) else { return nil }
            // App names, until one app has two windows in the tile; then their titles tell them apart.
            let shared = members.filter { $0.pid == member.pid }.count > 1
            return StackTab(id: id, title: shared && !member.title.isEmpty ? member.title : member.appName,
                            icon: NSRunningApplication(processIdentifier: member.pid)?.icon, selected: showing == id,
                            action: { [weak self] in self?.select(id) })
        }
    }
    private func barActions(for window: TrackedWindow) -> [BarAction] {
        let floating = window.floated
        let focused = focusSnapshot?.window.id == window.id
        var list = [BarAction(title: "Principale", symbol: "sidebar.left", keys: ["⌃", "⌥", "↩"], enabled: !floating && !isPrimary(window), action: { [weak self] in self?.primary() }),
                    BarAction(title: focused ? "Quitter Focus" : "Focus", symbol: focused ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                              keys: ["⌃", "⌥", "Z"], enabled: !floating, action: { [weak self] in self?.toggleFocus() })]
        if displays.count > 1 {
            list.append(BarAction(title: displays.count > 2 ? "Déplacer vers" : "Écran suivant", symbol: "display", keys: ["⌃", "⌥", "→"], action: { [weak self] in self?.nextScreen() }))
        }
        if NSEvent.modifierFlags.contains(.option) && !floating {
            list.append(BarAction(title: "Toujours flotter", symbol: "pin", keys: ["⌃", "⌥", "⇧", "F"], action: { [weak self] in self?.proposeFloatRule() }))
        } else {
            list.append(BarAction(title: floating ? "Ranger" : "Flotter", symbol: floating ? "rectangle.split.2x1" : "square.on.square", keys: ["⌃", "⌥", "F"], action: { [weak self] in self?.toggleFloat() }))
        }
        return list
    }
    func updateDecorations() {
        guard enabled, trusted, setupDone, !stageOn, !loading else { clearDecorations(); return }
        withActive { decorate($0) }
    }
    private func decorate(_ focused: TrackedWindow?) {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let ownFront = front == ProcessInfo.processInfo.processIdentifier
        let tracked = focused.flatMap { f in windows.first { $0.id == f.id } }
        let dragging = dragKind != .none
        let trackedScreen = tracked.flatMap(display(for:))
        // Clean Space, Focus and full-screen Spaces act on their own screen only.
        let bare = { (screen: DisplayOption) in self.isClean(screen.id) || screen.fullScreen }
        var live = Set<String>()
        if !dragging && (ownFront || tracked != nil) {
            for screen in displays where !bare(screen) {
                guard let state = states[screen.id] else { continue }
                let frozen = focusSnapshot?.screen == screen.id
                for (index, ids) in state.groups.enumerated() {
                    let isActiveTile = ids.contains(tracked?.id ?? -1)
                    if frozen && !isActiveTile { continue }
                    guard let window = windows.first(where: { $0.id == ids.last }), window.animatingTo == nil else { continue }
                    let frame = window.lastTarget ?? window.frame
                    let key = screen.id + ":\(index)"
                    if isActiveTile && quickActions {
                        live.insert(key)
                        let grip = grips[key] ?? StackGrip(); grips[key] = grip
                        let center = ScreenSpace.cocoa(CGRect(x: frame.midX, y: frame.minY - CGFloat(effectiveGap) / 2, width: 0, height: 0)).origin
                        grip.update(center: center, tabs: tabs(ids), kind: .active)
                        let area = ScreenSpace.cocoa(screen.frame)
                        grip.onEnter = { [weak self, weak grip] in
                            guard let self, let grip else { return }
                            self.hud.cancelClose(); self.hudPending?.cancel()
                            let work = DispatchWorkItem { [weak self, weak grip] in
                                guard let self, let grip, grip.isVisible else { return }
                                self.hud.show(key: key, center: CGPoint(x: grip.frame.midX, y: grip.frame.midY), area: area, tabs: self.tabs(ids), actions: self.barActions(for: window))
                            }
                            self.hudPending = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
                        }
                        grip.onExit = { [weak self] in self?.hudPending?.cancel(); if self?.hud.isVisible == true { self?.hud.scheduleClose() } }
                        hud.refresh(key: key, center: CGPoint(x: grip.frame.midX, y: grip.frame.midY), area: area, tabs: tabs(ids), actions: barActions(for: window))
                    } else if ids.count > 1 && !isActiveTile && !frozen {
                        live.insert(key)
                        let grip = grips[key] ?? StackGrip(); grips[key] = grip
                        let center = ScreenSpace.cocoa(CGRect(x: frame.midX, y: frame.minY - CGFloat(effectiveGap) / 2, width: 0, height: 0)).origin
                        grip.update(center: center, tabs: tabs(ids), kind: .dots)
                        grip.onEnter = nil; grip.onExit = nil
                    }
                }
            }
            // A floating active window has its grip 5.5 pt above its top edge.
            if quickActions, let window = tracked, window.floated, let screen = trackedScreen, !bare(screen) {
                let key = "float:\(window.id)"; live.insert(key)
                let grip = grips[key] ?? StackGrip(); grips[key] = grip
                let center = ScreenSpace.cocoa(CGRect(x: window.frame.midX, y: window.frame.minY - 5.5, width: 0, height: 0)).origin
                let tab = StackTab(id: window.id, title: window.appName, icon: nil, selected: true, action: {})
                grip.update(center: center, tabs: [tab], kind: .active)
                let area = ScreenSpace.cocoa(screen.frame)
                grip.onEnter = { [weak self, weak grip] in
                    guard let self, let grip else { return }
                    self.hud.cancelClose(); self.hudPending?.cancel()
                    let work = DispatchWorkItem { [weak self, weak grip] in
                        guard let self, let grip else { return }
                        self.hud.show(key: key, center: CGPoint(x: grip.frame.midX, y: grip.frame.midY), area: area, tabs: [], actions: self.barActions(for: window))
                    }
                    self.hudPending = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
                }
                grip.onExit = { [weak self] in self?.hudPending?.cancel(); if self?.hud.isVisible == true { self?.hud.scheduleClose() } }
            }
        }
        for key in Array(grips.keys) where !live.contains(key) { grips.removeValue(forKey: key)?.close() }
        if let key = hud.anchorKey, !live.contains(key), hud.draggedChip == nil { hud.dismiss() }

        // Glow on active.
        if highlight == "glow", let window = tracked, !window.floated, window.animatingTo == nil, !dragging, let screen = trackedScreen, !bare(screen) {
            glow.show(above: ScreenSpace.cocoa(window.lastTarget ?? window.frame), gap: CGFloat(effectiveGap), color: tint)
        } else { glow.hide() }

        // The Clean Space hole follows the active window of its screen (switched, floated and moved, zoomed or not).
        if let window = tracked, let screen = trackedScreen, isClean(screen.id), !dragging { followClean(window) }

        // No peek: holes for what the user is working in, found once for every screen.
        let holes = noPeek ? peekHoles(tracked: tracked, ownFront: ownFront) : []
        peekCache = holes
        var decorationKeys = Set<String>()
        for screen in displays {
            let key = screen.id; decorationKeys.insert(key)
            let panel = decorations[key] ?? DecorationPanel(); decorations[key] = panel
            var outlines: [CGRect] = []
            if !bare(screen) && !dragging {
                if highlight == "all" {
                    let showing = Set(states[key]?.groups.compactMap(\.last) ?? [])
                    // A focused screen shows only its focused window.
                    outlines = windows.filter { showing.contains($0.id) && $0.animatingTo == nil && (focusSnapshot?.screen != key || focusSnapshot?.window.id == $0.id) }.map { ScreenSpace.cocoa($0.frame) }
                }
                else if highlight == "active", let window = tracked, !window.floated, window.animatingTo == nil, trackedScreen?.id == key { outlines = [ScreenSpace.cocoa(window.frame)] }
            }
            let veiled = noPeek && !bare(screen)
            panel.render(screen: ScreenSpace.cocoa(screen.frame), holes: holes.filter { $0.intersects(screen.frame) }.map(ScreenSpace.cocoa),
                         dim: veiled ? dimAmount : 0, outlines: outlines, color: tint, width: borderWidth, blur: veiled && blurOthers)
        }
        for key in Array(decorations.keys) where !decorationKeys.contains(key) { decorations.removeValue(forKey: key)?.close() }
    }
    /// No peek holes, in AX coordinates: the active window (at its target while it animates), the front app's focused
    /// window even when it is not tiled (fixed-size apps, excluded apps), its dialogs, sheets and panels, the popovers
    /// and menus it shows above the normal layer, and Mosaïque's own windows (Settings, the tour) while it is in front.
    /// One Accessibility pass on one app, with a short timeout.
    private func peekHoles(tracked: TrackedWindow?, ownFront: Bool) -> [CGRect] {
        var holes: [CGRect] = []
        if let tracked { holes.append(tracked.animatingTo ?? tracked.frame) }
        if ownFront {
            holes += NSApp.windows.filter { $0.isVisible && $0.isOnActiveSpace && $0.alphaValue > 0 && !($0 is OverlayPanel) && $0.level.rawValue <= NSWindow.Level.floating.rawValue }
                .map { ScreenSpace.ax($0.frame) }
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let pid = ownFront ? lastExternalPID : front else { return holes }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var hasFocused = tracked != nil
        if tracked == nil, let value = axAttribute(app, kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
            let element = value as! AXUIElement
            if axAttribute(element, kAXMinimizedAttribute) as? Bool != true, let frame = axFrame(element) { holes.append(frame); hasFocused = true }
        }
        if let elements = axAttribute(app, kAXWindowsAttribute) as? [AXUIElement] {
            holes += elements.filter { axAttribute($0, kAXSubroleAttribute) as? String != kAXStandardWindowSubrole }.compactMap { axFrame($0) }
                .filter { frame in !holes.contains { approximatelyEqual($0, frame) } && frame.width > 1 && frame.height > 1 }
        }
        // Popovers, menus and Spotlight-like panels sit above layer 0 and are often missing from Accessibility;
        // an app with no focused window at all shows whatever it has on screen.
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for row in info where row[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard let layer = row[kCGWindowLayer as String] as? Int, layer > 0 || (layer == 0 && !hasFocused), (row[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 1, rect.height > 1 else { continue }
            holes.append(rect)
        }
        return holes
    }

    // MARK: Rows and previews for the interface
    private func updateRows() {
        for window in catalog.known where window.minimum == .zero {
            if let size = learned[window.bundle], size.count == 2 { window.minimum = CGSize(width: size[0], height: size[1]) }
        }
        let waiting = Set(states.values.flatMap { $0.groups.flatMap { $0.dropLast() } })
        let tiled = Set(states.values.flatMap { $0.groups.flatMap { $0 } })
        // Where a window is meant to be, not where it is mid-move: a tiled window at its tile, a moving one at its
        // destination. Rows are not republished at each scan of an animation (Tab View maps these frames).
        func shown(_ window: TrackedWindow) -> CGRect { window.animatingTo ?? (tiled.contains(window.id) ? window.lastTarget : nil) ?? window.frame }
        let listed = catalog.known.filter { $0.eligible && ($0.visible || $0.minimized) }.map { ($0, display(for: $0)) }
        // Published only when something shown changed: each assignment redraws SwiftUI and Tab View.
        let key = listed.map { window, screen in "\(window.id)|\(window.title)|\(window.minimized)|\(window.floated)|\(waiting.contains(window.id))|\(screen?.id ?? "")|\(screen?.name ?? "")|\(shown(window))" }
        if key != rowsKey {
            rowsKey = key
            windowRows = listed.map { window, screen in
                WindowRow(id: window.id, app: window.appName, title: window.title, minimized: window.minimized, floating: window.floated,
                          waiting: waiting.contains(window.id), screen: screen?.name ?? "Écran", screenID: screen?.id ?? "", frame: shown(window),
                          icon: NSRunningApplication(processIdentifier: window.pid)?.icon, pid: window.pid)
            }
        }
        let sizes = learned.filter { $0.value.count == 2 }
        let names = sizes.isEmpty ? [:] : Dictionary(NSWorkspace.shared.runningApplications.compactMap { app in app.bundleIdentifier.map { ($0, app.localizedName ?? $0) } }, uniquingKeysWith: { a, _ in a })
        let minimums = sizes.keys.sorted().compactMap { id in sizes[id].map { MinimumRow(id: id, name: names[id] ?? id, width: $0[0], height: $0[1]) } }
        if minimums != minimumRows { minimumRows = minimums }
    }
    /// The panes of a screen for the menu bar preview, positioned from 0 to 1 inside the usable area.
    func preview(for screen: DisplayOption) -> [PreviewPane] {
        guard let plan = plans[screen.id], let groups = states[screen.id]?.groups else { return [] }
        let active = activeWindow?.id
        return groups.enumerated().compactMap { index, ids in
            guard plan.frames.indices.contains(index), let top = ids.last, let window = catalog.known.first(where: { $0.id == top }) else { return nil }
            let f = plan.frames[index]
            let unit = CGRect(x: (f.minX - screen.frame.minX) / screen.frame.width, y: (f.minY - screen.frame.minY) / screen.frame.height,
                              width: f.width / screen.frame.width, height: f.height / screen.frame.height)
            return PreviewPane(id: index, unit: unit, app: window.appName, icon: NSRunningApplication(processIdentifier: window.pid)?.icon,
                               active: ids.contains(active ?? -1), stackCount: ids.count, focus: focusSnapshot?.screen == screen.id && focusSnapshot?.window.id == top)
        }
    }
    /// Windows for Tab View: tiled ones in layout order, then waiting ones, then minimized ones (newest first).
    func tabViewOrder(for screenID: String) -> [Int] {
        let groups = states[screenID]?.groups ?? []
        let tiled = groups.compactMap(\.last)
        let waiting = groups.flatMap { $0.dropLast().reversed() }
        let minimized = windowRows.filter { $0.minimized && $0.screenID == screenID }.map(\.id).reversed()
        return tiled + waiting + Array(minimized)
    }
    func forget(minimum bundle: String) {
        learned.removeValue(forKey: bundle); catalog.known.filter { $0.bundle == bundle }.forEach { $0.minimum = .zero; $0.refusal = nil; $0.refusalRounds = 0 }
        persist(); updateRows(); arrange()
    }
    func forgetMinimums() { learned.removeAll(); catalog.known.forEach { $0.minimum = .zero; $0.refusal = nil; $0.refusalRounds = 0 }; persist(); updateRows(); arrange() }

    // MARK: Activity
    enum Via { case keyboard, mouse, none }
    func record(_ feature: String?, _ via: Via, placed: Bool = false) {
        guard countActivity else { return }
        if activity.weekStart != ActivityStats.currentWeek() { activity = ActivityStats() }
        if placed { activity.placed += 1 }
        switch via { case .keyboard: activity.keyboard += 1; case .mouse: activity.mouse += 1; case .none: break }
        if let feature { activity.features[feature, default: 0] += 1 }
        persist()
    }
    func resetActivity() { activity = ActivityStats(); persist() }

    // MARK: Login item
    func setLogin(_ enabled: Bool) {
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; loginMessage = SMAppService.mainApp.status == .requiresApproval ? "À approuver dans Réglages Système › Général › Ouverture et extensions." : "" }
        catch { loginMessage = error.localizedDescription }
        objectWillChange.send()
    }
    var loginEnabled: Bool { SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval }
    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
    func apps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    // MARK: Keyboard shortcuts
    /// `char` is the printed key to look up in the current layout; nil keeps the fixed key code.
    private static let hotkeyTable: [(id: UInt32, code: Int, char: String?, mods: Int, catalog: String)] = [
        (1, kVK_ANSI_1, nil, controlKey | optionKey | cmdKey, "count"), (2, kVK_ANSI_2, nil, controlKey | optionKey | cmdKey, "count"),
        (3, kVK_ANSI_3, nil, controlKey | optionKey | cmdKey, "count"), (4, kVK_ANSI_4, nil, controlKey | optionKey | cmdKey, "count"),
        (5, kVK_ANSI_Z, "z", controlKey | optionKey, "focus"),
        (8, kVK_ANSI_Grave, "`", controlKey | optionKey, "stackNext"), (9, kVK_ANSI_Grave, "`", controlKey | optionKey | shiftKey, "stackPrevious"),
        (10, kVK_LeftArrow, nil, controlKey | optionKey, "left"), (11, kVK_RightArrow, nil, controlKey | optionKey, "right"),
        (12, kVK_UpArrow, nil, controlKey | optionKey, "up"), (13, kVK_DownArrow, nil, controlKey | optionKey, "down"),
        (14, kVK_Return, nil, controlKey | optionKey, "primary"), (15, kVK_ANSI_F, "f", controlKey | optionKey, "float"),
        (16, kVK_ANSI_D, "d", controlKey | optionKey, "noPeek"), (17, kVK_ANSI_P, "p", controlKey | optionKey, "clean"),
        (18, kVK_ANSI_RightBracket, "]", controlKey | optionKey, "next"), (19, kVK_ANSI_LeftBracket, "[", controlKey | optionKey, "previous"),
        (20, kVK_ANSI_Equal, "=", controlKey | optionKey, "bigger"), (21, kVK_ANSI_Minus, "-", controlKey | optionKey, "smaller"),
        (22, kVK_ANSI_0, nil, controlKey | optionKey, "reset"), (23, kVK_Tab, nil, optionKey, "tabView"), (24, kVK_Tab, nil, optionKey | shiftKey, "tabViewBack"),
        (25, kVK_ANSI_F, "f", controlKey | optionKey | shiftKey, "alwaysFloat"),
        (26, kVK_LeftArrow, nil, controlKey | optionKey | cmdKey, "focusLeft"), (27, kVK_RightArrow, nil, controlKey | optionKey | cmdKey, "focusRight"),
        (28, kVK_UpArrow, nil, controlKey | optionKey | cmdKey, "focusUp"), (29, kVK_DownArrow, nil, controlKey | optionKey | cmdKey, "focusDown")]

    /// Shortcuts are taken from other apps only while Mosaïque is really arranging windows.
    private var hotkeysWanted: Bool { shortcutsEnabled && enabled && trusted && setupDone && !stageOn && !loading }
    /// Registers again (keyboard layout or the shortcut switch changed).
    private func installHotkeys() { updateHotkeys(force: true) }
    private func updateHotkeys(force: Bool = false) {
        let wanted = hotkeysWanted
        guard force || wanted != hotkeysLive else { return }
        hotkeys.forEach { UnregisterEventHotKey($0) }; hotkeys.removeAll()
        if let handler { RemoveEventHandler(handler); self.handler = nil }
        hotkeysLive = false
        // Paused (off, Stage Manager…): the last conflicts found stay shown; switched off: nothing to report.
        if !shortcutsEnabled { shortcutIssue = ""; unavailableShortcuts = [] }
        guard wanted else { return }
        shortcutIssue = ""; unavailableShortcuts = []
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            let engine = Unmanaged<WindowEngine>.fromOpaque(context).takeUnretainedValue()
            if GetEventKind(event) == UInt32(kEventHotKeyReleased) { engine.heldHotkey = nil } else { engine.handleHotkey(key.id) }
            return noErr
        }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { shortcutIssue = "macOS n’a pas pu installer les raccourcis de Mosaïque. Quitte Mosaïque et rouvre-la."; return }
        var failed: [String] = []
        var taken = Set<Int>()
        for entry in Self.hotkeyTable {
            var ref: EventHotKeyRef?
            let code = KeyboardLayout.resolve(entry.char, fallback: entry.code)
            // A layout can send two printed keys to one key code (a character it cannot type falls back to its US
            // position): the first shortcut keeps the key, the other is reported as unavailable.
            guard taken.insert(code << 16 | entry.mods).inserted else { failed.append(entry.catalog); continue }
            let status = RegisterEventHotKey(UInt32(code), UInt32(entry.mods), EventHotKeyID(signature: 0x4d4f5341, id: entry.id), GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { hotkeys.append(ref) } else { failed.append(entry.catalog) }
        }
        unavailableShortcuts = Array(Set(failed))
        if !failed.isEmpty { shortcutIssue = "Une autre app utilise déjà certains raccourcis." }
        hotkeysLive = true
    }
    private func handleHotkey(_ id: UInt32) {
        // Holding a shortcut acts once (Tab View keeps stepping while ⌥ is held).
        if heldHotkey == id && id != 23 && id != 24 && Date().timeIntervalSince(heldSince) < 0.4 { return }
        heldHotkey = id; heldSince = Date()
        guard enabled, trusted, setupDone, !stageManager else { return }
        withActive { active in
        if let window = active, let screen = display(for: window) { selectedDisplay = screen.id }
        switch id {
        case 1...4:
            let screen = activeWindow.flatMap(display(for:)) ?? pointerDisplay
            changeSettings(for: screen, notify: true) { $0.capacity = Int(id) }; record("count", .keyboard)
        case 5: toggleFocus()
        case 8: cycleStack()
        case 9: cycleStack(-1)
        case 10: move(.left)
        case 11: move(.right)
        case 12: move(.up)
        case 13: move(.down)
        case 14: primary()
        case 15: toggleFloat()
        case 16: toggleNoPeek(notify: true); record("noPeek", .keyboard)
        case 17: toggleCleanSpace()
        case 18: cycleWindow(1)
        case 19: cycleWindow(-1)
        case 20: resize(TileLayout.ratioStep)
        case 21: resize(-TileLayout.ratioStep)
        case 22: resetSizes(); record("reset", .keyboard)
        case 23: overviewStep?(1); record("tabView", .keyboard)
        case 24: overviewStep?(-1)
        case 25: proposeFloatRule()
        case 26: activate(.left)
        case 27: activate(.right)
        case 28: activate(.up)
        case 29: activate(.down)
        default: break
        }
        }
    }

    // MARK: Built-in check on the demonstration windows
    func runFixtureTests() {
        guard trusted else { testReport = "BLOQUÉ : autorise cette copie dans Accessibilité avant le test réel."; return }
        guard !testing else { return }
        testing = true; deferred?.cancel(); deferred = nil
        Task { @MainActor in
            let saved = (displaySettings, exclusions, gap, whenFull, quickActions, learned, floatRules, catalog.testOnly, enabled, highlight)
            var results: [String] = []
            func check(_ name: String, _ condition: Bool) { results.append((condition ? "PASS " : "FAIL ") + name) }
            func settle() async { try? await Task.sleep(nanoseconds: 300_000_000) }
            defer {
                catalog.testOnly = saved.7
                displaySettings = saved.0; exclusions = saved.1; gap = saved.2; whenFull = saved.3; quickActions = saved.4; learned = saved.5; floatRules = saved.6; highlight = saved.9
                states.removeAll(); knownIDs.removeAll(); persist(); testing = false; enabled = saved.8
                testReport = results.joined(separator: "\n")
                let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Mosaïque")
                try? ("Mosaïque " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") + " — " + ISO8601DateFormatter().string(from: Date()) + "\n" + testReport)
                    .write(to: root.appendingPathComponent("window-tests.txt"), atomically: true, encoding: .utf8)
                arrange()
            }
            catalog.testOnly = true; floatRules = []
            windows = catalog.scan()
            guard windows.count >= 5 else { results.append("BLOQUÉ : ouvre MosaiqueFixture.app (5 fenêtres de test), puis réessaie."); return }
            guard let screen = display(for: windows[0]) else { results.append("FAIL écran de test introuvable"); return }
            let fixtures = windows
            states.removeAll(); knownIDs.removeAll(); selectedDisplay = screen.id
            gap = 8; whenFull = "stack"; quickActions = true; highlight = "none"
            setConfig(DisplaySettings(kind: .grid, capacity: 2), for: screen)
            enabled = true; dirty = true; refresh(); await settle()
            check("5 fenêtres réelles suivies", windows.count == 5)
            check("2 cases sans perte de fenêtre", states[screen.id]?.groups.count == 2 && Set(states[screen.id]?.groups.flatMap { $0 } ?? []) == Set(fixtures.map(\.id)))
            let tops = states[screen.id]?.groups.compactMap { ids in fixtures.first(where: { $0.id == ids.last }).flatMap { axFrame($0.element) } } ?? []
            check("cases disjointes", tops.count == 2 && tops[0].intersection(tops[1]).isNull)
            check("positions et dimensions réellement acceptées", fixtures.allSatisfy { w in w.lastTarget.flatMap { t in axFrame(w.element).map { approximatelyEqual($0, t) } } == true })
            if let group = states[screen.id]?.groups.first(where: { $0.count > 1 }), let first = group.first, let second = group.last,
               let a = fixtures.first(where: { $0.id == first }), let b = fixtures.first(where: { $0.id == second }) {
                select(first); await settle(); check("activation d’un onglet", catalog.focused(pid: a.pid)?.id == first)
                select(second); await settle(); check("activation d’un autre onglet de la même app", catalog.focused(pid: b.pid)?.id == second)
            } else { check("pile disponible", false) }
            select(fixtures[0].id); await settle()
            guard let before = axFrame(fixtures[0].element) else { check("cadre lisible", false); return }
            toggleFocus(); await settle()
            check("Focus remplit l’écran", axFrame(fixtures[0].element).map { approximatelyEqual($0, screen.frame.insetBy(dx: effectiveGap, dy: effectiveGap)) } == true)
            endFocus(); await settle()
            check("Focus remet la fenêtre", axFrame(fixtures[0].element).map { approximatelyEqual($0, before) } == true)
            changeSettings(for: screen) { $0.kind = .columns; $0.capacity = 3 }; await settle()
            let columns = states[screen.id]?.groups.compactMap { ids in fixtures.first(where: { $0.id == ids.last }).flatMap { axFrame($0.element) } } ?? []
            check("colonnes pleine hauteur", columns.count >= 2 && columns.allSatisfy { abs($0.height - columns[0].height) < 3 })
            changeSettings(for: screen) { $0.kind = .grid; $0.capacity = 4 }; await settle()
            check("4 cases et une pile", states[screen.id]?.groups.count == 4 && states[screen.id]?.groups.contains(where: { $0.count > 1 }) == true)
            resize(0.05); await settle()
            check("⌃⌥= agrandit la fenêtre active", config(for: screen).customSizes)
            resetSizes(for: screen); await settle()
            check("⌃⌥0 rétablit les tailles", !config(for: screen).customSizes)
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

extension Array where Element == TrackedWindow {
    func contains(_ window: TrackedWindow) -> Bool { contains { $0.id == window.id } }
}
