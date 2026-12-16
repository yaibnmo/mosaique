import AppKit
import ApplicationServices

func axAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func axFrame(_ element: AXUIElement) -> CGRect? {
    guard let p = axAttribute(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
          let s = axAttribute(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var origin = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

func approximatelyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 3) -> Bool {
    abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance
        && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
}

struct FrameWrite {
    let requested: CGRect
    let actual: CGRect?
    let error: AXError
    var accepted: Bool { error == .success && actual.map { approximatelyEqual($0, requested) } == true }
}

/// A private function looked up at run time: a symbol removed by a macOS update leaves nil instead of
/// stopping Mosaïque at launch (a link-time reference would fail in dyld). The first name found wins.
func privateSymbol<T>(_ names: [String], as type: T.Type) -> T? {
    let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
    for name in names { if let pointer = dlsym(handle, name) { return unsafeBitCast(pointer, to: type) } }
    return nil
}

// Private but long-stable API used by yabai, Rectangle and AltTab to map an AX window to its CGWindowID.
private typealias AXGetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
private let axGetWindow = privateSymbol(["_AXUIElementGetWindow"], as: AXGetWindow.self)

func axWindowID(_ element: AXUIElement) -> CGWindowID? {
    guard let axGetWindow else { return nil }
    var id: CGWindowID = 0
    return axGetWindow(element, &id) == .success && id != 0 ? id : nil
}

/// One intermediate animation step: no read-back, no Enhanced UI toggling.
func axWriteFrame(_ element: AXUIElement, _ frame: CGRect) {
    var origin = frame.origin, size = frame.size
    guard let position = AXValueCreate(.cgPoint, &origin), let value = AXValueCreate(.cgSize, &size) else { return }
    AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
    AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
}

@discardableResult
func axSetFrame(_ element: AXUIElement, _ frame: CGRect) -> FrameWrite {
    guard frame.width > 0, frame.height > 0, frame.origin.x.isFinite, frame.origin.y.isFinite else {
        return FrameWrite(requested: frame, actual: axFrame(element), error: .illegalArgument)
    }
    var origin = frame.origin, size = frame.size
    guard let position = AXValueCreate(.cgPoint, &origin), let value = AXValueCreate(.cgSize, &size) else {
        return FrameWrite(requested: frame, actual: nil, error: .failure)
    }
    // AXEnhancedUserInterface (set by assistive tools) makes apps animate or drop frame writes.
    // Window managers such as Rectangle and yabai turn it off for the write, then restore it.
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    let enhanced = axAttribute(app, "AXEnhancedUserInterface") as? Bool == true
    if enhanced { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
    defer { if enhanced { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) } }
    // Some apps constrain size according to the current screen. Repeat after moving.
    AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    let move = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
    let resize = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    return FrameWrite(requested: frame, actual: axFrame(element), error: move == .success ? resize : move)
}


/// Moves a window without touching its size; returns the frame it ended at.
@discardableResult
func axSetPosition(_ element: AXUIElement, _ point: CGPoint) -> CGRect? {
    var origin = point
    guard let position = AXValueCreate(.cgPoint, &origin) else { return nil }
    AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
    return axFrame(element)
}

final class TrackedWindow {
    let id: Int
    /// Replaced only when the app hands out a new element for the same window number.
    fileprivate(set) var element: AXUIElement
    let pid: pid_t
    let bundle: String
    let appName: String
    let original: CGRect
    var frame: CGRect
    var visible = false
    var minimized = false
    var eligible = true
    var minimum = CGSize.zero
    var lastTarget: CGRect?
    var refusal: (target: CGRect, actual: CGSize, time: TimeInterval)?
    /// Refusals since the last accepted write: after 3 the size reached is taken as the minimum (no endless retry).
    var refusalRounds = 0
    var floated = false
    /// Final frame of a move in progress; the screen and the overlays follow this rather than the moving frame.
    var animatingTo: CGRect?
    var target: CGRect { animatingTo ?? frame }
    /// CGWindowID: survives Space switches, while the AX list only holds the windows of the Spaces showing.
    fileprivate(set) var number: CGWindowID?
    /// Read at each scan: an Accessibility round trip per read is too slow for the interface.
    fileprivate(set) var title: String
    /// Where the app really stopped when asked for `target` (grid snapping, maximum size, aspect ratio);
    /// `centred` once it was moved to the middle of its tile.
    var settled: (target: CGRect, actual: CGRect, centred: Bool)?
    var drift = DriftTracker()
    init(id: Int, element: AXUIElement, app: NSRunningApplication, frame: CGRect) {
        self.id = id; self.element = element; pid = app.processIdentifier
        bundle = app.bundleIdentifier ?? ""; appName = app.localizedName ?? "Application"
        original = frame; self.frame = frame; title = appName
    }
    /// Reads the title again now (before using it for a rule).
    @discardableResult func readTitle() -> String {
        title = axAttribute(element, kAXTitleAttribute) as? String ?? appName
        return title
    }
    /// True when the window stands where the app settled the last time it was asked for this target.
    func isSettled(for target: CGRect) -> Bool {
        settled.map { approximatelyEqual($0.target, target, tolerance: 1) && approximatelyEqual($0.actual, frame) } == true
    }
}

final class WindowCatalog {
    private(set) var known: [TrackedWindow] = []
    /// Front-to-back position of each tracked window at the last scan (0 is frontmost).
    private(set) var depth: [Int: Int] = [:]
    /// Windows forgotten by the last scan (closed, or their app quit), for tab hand-over.
    private(set) var departed: [TrackedWindow] = []
    private var nextID = 1
    private var observers: [pid_t: AXObserver] = [:]
    /// Elements already registered with the observer, so each costs its IPC calls once.
    private var watched: [pid_t: [AXUIElement]] = [:]
    private var watchedApps: Set<pid_t> = []
    private var lastFingerprint: Int?
    var onChange: (() -> Void)?
    var exclusions: Set<String> = []
    /// Apps left out by name when their bundle identifier varies between macOS versions.
    var excludedNames: Set<String> = []
    var testOnly = false
    var floatRules: [FloatRule] = []

    private static func onScreenInfo() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }
    /// Normal windows on screen, their frames and their order: any change means a scan is worth it.
    private static func fingerprint(_ info: [[String: Any]]) -> Int {
        var hasher = Hasher()
        for row in info where row[kCGWindowLayer as String] as? Int == 0 {
            hasher.combine(row[kCGWindowNumber as String] as? Int ?? 0)
            if let bounds = row[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds) {
                hasher.combine(rect.minX); hasher.combine(rect.minY); hasher.combine(rect.width); hasher.combine(rect.height)
            }
        }
        return hasher.finalize()
    }
    /// Cheap check (one window-server call, no Accessibility) for changes since the last scan.
    func changedSinceScan() -> Bool { Self.fingerprint(Self.onScreenInfo()) != lastFingerprint }

    func scan() -> [TrackedWindow] {
        let info = Self.onScreenInfo()
        lastFingerprint = Self.fingerprint(info)
        departed = []
        var visible: [pid_t: [CGRect]] = [:]
        var onScreen = Set<CGWindowID>()
        var stacking: [CGWindowID: Int] = [:]
        for row in info {
            if row[kCGWindowLayer as String] as? Int == 0, let number = row[kCGWindowNumber as String] as? Int { onScreen.insert(CGWindowID(number)); stacking[CGWindowID(number)] = stacking.count }
            guard let pid = row[kCGWindowOwnerPID as String] as? Int32,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { continue }
            visible[pid, default: []].append(rect)
        }
        // Which of these window numbers still exist, on any Space: only the missing ones are looked up,
        // not the whole `.optionAll` list. The array holds raw CGWindowIDs as pointers, not CFNumbers.
        func existing(_ numbers: [CGWindowID]) -> Set<CGWindowID> {
            guard !numbers.isEmpty else { return [] }
            var pointers = numbers.map { UnsafeRawPointer(bitPattern: UInt($0)) }
            guard let array = CFArrayCreate(nil, &pointers, pointers.count, nil),
                  let rows = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]] else { return [] }
            return Set(rows.compactMap { ($0[kCGWindowNumber as String] as? Int).map { CGWindowID($0) } })
        }
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                && (!testOnly || $0.bundleIdentifier == "io.github.yaibnmo.mosaique.fixture")
        }
        let livePIDs = Set(apps.map(\.processIdentifier))
        departed += known.filter { !livePIDs.contains($0.pid) }
        known.removeAll { !livePIDs.contains($0.pid) }
        for pid in Array(observers.keys) where !livePIDs.contains(pid) {
            if let observer = observers.removeValue(forKey: pid) { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
            watched[pid] = nil; watchedApps.remove(pid)
        }
        for app in apps {
            let pid = app.processIdentifier
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.08)
            // A busy app can miss the timeout. Its windows keep their last state instead of leaving
            // the layout for one scan, which used to reshuffle every tile.
            guard let elements = axAttribute(application, kAXWindowsAttribute) as? [AXUIElement] else {
                for window in known where window.pid == pid && app.isHidden { window.visible = false }
                continue
            }
            for window in known where window.pid == pid { window.visible = false }
            // The list only holds the windows of the Spaces showing. A window missing from it (another Space,
            // a background tab, full screen elsewhere) keeps its identity while its window number exists.
            let missing = known.filter { window in window.pid == pid && !elements.contains(where: { CFEqual(window.element, $0) }) }
            let alive = existing(missing.compactMap(\.number))
            let gone = missing.filter { !($0.number.map(alive.contains) ?? false) }
            if !gone.isEmpty {
                let ids = Set(gone.map(\.id))
                departed += gone; known.removeAll { ids.contains($0.id) }
            }
            observe(app: application, pid: pid, elements: elements)
            for element in elements {
                guard axAttribute(element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                      let frame = axFrame(element), frame.width > 1, frame.height > 1 else { continue }
                var position: DarwinBoolean = false, size: DarwinBoolean = false
                AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &position)
                AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &size)
                guard position.boolValue && size.boolValue else { continue }
                let number = axWindowID(element)
                let window: TrackedWindow
                if let old = known.first(where: { $0.pid == pid && CFEqual($0.element, element) }) { window = old }
                else if let number, let old = known.first(where: { $0.pid == pid && $0.number == number }) { window = old; window.element = element }
                else { window = TrackedWindow(id: nextID, element: element, app: app, frame: frame); nextID += 1; known.append(window) }
                if let number { window.number = number }
                window.frame = frame
                window.readTitle()
                window.minimized = axAttribute(element, kAXMinimizedAttribute) as? Bool == true
                window.eligible = !exclusions.contains(window.bundle) && !excludedNames.contains(window.appName)
                    && axAttribute(element, "AXFullScreen") as? Bool != true && axAttribute(element, kAXModalAttribute) as? Bool != true
                    && !floatRules.contains(where: { $0.matches(bundle: window.bundle, title: window.title) })
                // Match by window number: a window that is animating or being resized still counts as shown.
                if let number, let position = stacking[number] { depth[window.id] = position } else { depth[window.id] = nil }
                let shown = number.map { onScreen.contains($0) }
                    ?? (visible[pid]?.contains(where: { approximatelyEqual($0, frame, tolerance: 5) }) ?? false)
                window.visible = !app.isHidden && !window.minimized && shown
            }
        }
        let ids = Set(known.filter(\.visible).map(\.id))
        depth = depth.filter { ids.contains($0.key) }
        return known.filter { $0.visible && $0.eligible }
    }

    func focused(pid: pid_t?) -> TrackedWindow? {
        guard let pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let element = axAttribute(app, kAXFocusedWindowAttribute) else { return nil }
        return known.first { $0.pid == pid && CFEqual($0.element, element) }
    }

    /// Registers each app and each window once; a failed registration (busy app) is tried again at the next scan.
    private func observe(app: AXUIElement, pid: pid_t, elements: [AXUIElement]) {
        let observer: AXObserver
        if let existing = observers[pid] { observer = existing }
        else {
            var created: AXObserver?
            guard AXObserverCreate(pid, { _, _, _, context in
                guard let context else { return }
                Unmanaged<WindowCatalog>.fromOpaque(context).takeUnretainedValue().onChange?()
            }, &created) == .success, let created else { return }
            observer = created; observers[pid] = observer
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Watched only once every name is registered: a half-registered window would miss its moves or its
        // destruction for good. Retrying the whole set is harmless (registered names answer `AlreadyRegistered`). An unsupported
        // name can never succeed, so it does not hold the element back.
        func add(_ element: AXUIElement, _ names: [String]) -> Bool {
            let done: Set<AXError> = [.success, .notificationAlreadyRegistered, .notificationUnsupported]
            return names.map { AXObserverAddNotification(observer, element, $0 as CFString, context) }.allSatisfy(done.contains)
        }
        if !watchedApps.contains(pid), add(app, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification]) { watchedApps.insert(pid) }
        // Kept: the elements listed now and the known windows away on another Space. The rest are gone.
        var list = (watched[pid] ?? []).filter { element in
            elements.contains { CFEqual($0, element) } || known.contains { $0.pid == pid && CFEqual($0.element, element) }
        }
        for element in elements where !list.contains(where: { CFEqual($0, element) }) {
            if add(element, [kAXUIElementDestroyedNotification, kAXMovedNotification, kAXResizedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification]) {
                list.append(element)
            }
        }
        watched[pid] = list
    }

    deinit {
        for observer in observers.values { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
    }
}
