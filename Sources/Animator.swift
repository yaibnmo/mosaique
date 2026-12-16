import AppKit
import QuartzCore

/// Moves other apps' windows smoothly by writing intermediate frames through Accessibility.
/// Each app gets one stepping loop that moves all its animating windows together, frame by frame;
/// apps never share a loop, so a slow app never holds back the others.
final class WindowAnimator {
    static let shared = WindowAnimator()
    /// Seconds for a full move, from the reference spring (bounce 0.16, 0.62 s). Zero disables animation.
    var duration: TimeInterval = Easing.springDuration
    private let lock = NSLock()
    /// The token of the animation that owns each window; only windows with a pending animation or completion are listed.
    private var generation: [Int: Int] = [:]
    private var lastToken = 0
    /// One lane per app with animations in flight; removed when its loop ends.
    private var lanes: [pid_t: Lane] = [:]

    private final class Lane {
        let queue: DispatchQueue
        /// The latest animation of each window; replaced on retarget, read by the loop under the lock.
        var jobs: [Int: Job] = [:]
        init(pid: pid_t) { queue = DispatchQueue(label: "io.github.yaibnmo.mosaique.animate.\(pid)", qos: .userInteractive) }
    }
    private final class Job {
        let id: Int, token: Int
        let element: AXUIElement
        let fallback: CGRect, to: CGRect
        /// Seconds the move lasts, or zero to jump (reduced motion, animation off).
        let duration: TimeInterval
        let completion: (FrameWrite) -> Void
        // Set by the loop on the first frame; touched only by the lane's queue.
        var start: CFTimeInterval?
        var from = CGRect.zero, last = CGRect.zero
        var length: TimeInterval = 0
        /// Consecutive frames whose writes timed out; two in a row skip to the final write.
        var stalls = 0
        init(id: Int, token: Int, element: AXUIElement, from: CGRect, to: CGRect, duration: TimeInterval, completion: @escaping (FrameWrite) -> Void) {
            self.id = id; self.token = token; self.element = element; self.fallback = from; self.to = to; self.duration = duration; self.completion = completion
        }
    }

    var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Starts (or retargets) the animation of one window. `completion` runs on the main thread
    /// with the final write, and is skipped when a newer animation replaced this one.
    /// `from` is only a fallback: the move starts from the window's live frame, read when it begins.
    func animate(id: Int, element: AXUIElement, from: CGRect, to: CGRect, completion: @escaping (FrameWrite) -> Void) {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let length = reduceMotion ? 0 : max(0, duration)
        lock.lock()
        lastToken += 1
        let token = lastToken
        generation[id] = token
        // A retargeted window moves to the lane of its (possibly new) pid; the old job is dropped as stale.
        let job = Job(id: id, token: token, element: element, from: from, to: to, duration: length, completion: completion)
        let lane: Lane, idle: Bool
        if let existing = lanes[pid] { lane = existing; idle = false } else { lane = Lane(pid: pid); lanes[pid] = lane; idle = true }
        lane.jobs[id] = job
        lock.unlock()
        if idle { lane.queue.async { [weak self] in self?.run(lane, pid: pid) } }
    }
    /// Stops a window's animation at the next frame; its completion is skipped.
    func cancel(_ id: Int) {
        lock.lock(); generation.removeValue(forKey: id); lock.unlock()
    }

    /// The stepping loop of one app: about 60 frames a second, each writing every active window of the app.
    /// A slow app simply gets fewer, larger steps.
    private func run(_ lane: Lane, pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        // A hung app must not hold the loop (and the engine's `animatingTo`) for the default 6 s per call.
        AXUIElementSetMessagingTimeout(app, 0.25)
        // AXEnhancedUserInterface (set by assistive tools) makes apps animate their own frame changes;
        // it is switched off once for the whole loop and restored exactly once when the last window lands.
        var enhancedOff = false
        func restoreEnhanced() {
            if enhancedOff { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue); enhancedOff = false }
        }
        var enhancedChecked = false
        let origin = CACurrentMediaTime()
        while true {
            lock.lock()
            // Cancelled or replaced animations leave at the next frame.
            for (id, job) in lane.jobs where generation[id] != job.token { lane.jobs.removeValue(forKey: id) }
            var jobs = Array(lane.jobs.values)
            if jobs.isEmpty {
                lock.unlock()
                restoreEnhanced(); enhancedChecked = false
                lock.lock()
                // A window may have started meanwhile: keep going on this lane rather than racing a new one.
                if lane.jobs.isEmpty {
                    if lanes[pid] === lane { lanes.removeValue(forKey: pid) }
                    lock.unlock()
                    return
                }
                jobs = Array(lane.jobs.values)
            }
            lock.unlock()

            let now = CACurrentMediaTime()
            for job in jobs {
                guard isCurrent(job) else { continue }
                if job.start == nil {
                    job.start = now
                    // The live frame, not the engine's last scan: a retargeted window continues from where it is.
                    job.from = axFrame(job.element) ?? job.fallback
                    job.last = job.from
                    let a = job.from, b = job.to
                    let distance = max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height))
                    job.length = distance < 4 ? 0 : job.duration
                    if job.length > 0 && !enhancedChecked {
                        enhancedChecked = true
                        if axAttribute(app, "AXEnhancedUserInterface") as? Bool == true {
                            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse); enhancedOff = true
                        }
                    }
                }
                let elapsed = now - (job.start ?? now)
                // An app that stopped answering gets the final write at once, which reports the failure.
                if job.length <= 0 || elapsed >= job.length || job.stalls >= 2 { finish(job, in: lane); continue }
                let frame = step(job.from, job.to, Easing.windowMove(elapsed))
                guard frame != job.last else { continue }
                job.stalls = write(job.element, frame, previous: job.last) ? job.stalls + 1 : 0
                job.last = frame
            }
            let next = origin + (floor((CACurrentMediaTime() - origin) * 60) + 1) / 60
            let wait = next - CACurrentMediaTime()
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        }
    }

    private func finish(_ job: Job, in lane: Lane) {
        lock.lock()
        if lane.jobs[job.id] === job { lane.jobs.removeValue(forKey: job.id) }
        let current = generation[job.id] == job.token
        lock.unlock()
        guard current else { return }
        let result = axSetFrame(job.element, job.to)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let still = self.generation[job.id] == job.token
            if still { self.generation.removeValue(forKey: job.id) }
            self.lock.unlock()
            if still { job.completion(result) }
        }
    }

    private func isCurrent(_ job: Job) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation[job.id] == job.token
    }

    /// Many apps relayout on every size write: a step that only moves the window writes only its position.
    /// Returns true when a write timed out (`.cannotComplete`).
    private func write(_ element: AXUIElement, _ frame: CGRect, previous: CGRect) -> Bool {
        var stalled = false
        if frame.origin != previous.origin {
            var origin = frame.origin
            if let value = AXValueCreate(.cgPoint, &origin) { stalled = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .cannotComplete }
        }
        if frame.size != previous.size, !stalled {
            var size = frame.size
            if let value = AXValueCreate(.cgSize, &size) { stalled = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .cannotComplete }
        }
        return stalled
    }

    /// Like `interpolate`, but origin and size are rounded separately, so a pure move keeps its size exactly.
    private func step(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: (a.minX + (b.minX - a.minX) * t).rounded(), y: (a.minY + (b.minY - a.minY) * t).rounded(),
               width: (a.width + (b.width - a.width) * t).rounded(), height: (a.height + (b.height - a.height) * t).rounded())
    }
}

func interpolate(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
    CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
           width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t).integral
}
