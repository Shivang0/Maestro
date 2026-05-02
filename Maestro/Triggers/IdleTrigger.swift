import Foundation
import AppKit
import Combine

/// Transition-driven trigger.
///
/// Fires when:
///   1. The frontmost app changes (e.g. user switches Cmd-Tab into Gmail).
///   2. The browser URL changes (Safari/Chrome/Arc/Brave AppleScript probe).
///   3. The user just stopped active interaction (typing/clicking) and the
///      cursor has been still for `postActivityIdle` seconds — i.e. they
///      just landed somewhere and are looking at it.
///   4. Heartbeat backstop: `heartbeatSeconds` since last fire (default 60s).
///
/// Hard floor: `cooldownSeconds` between any two fires.
@MainActor
final class IdleTrigger {
    let events = PassthroughSubject<String, Never>()
    /// Fires the moment a context change is *detected* (app, URL, window
    /// title), independent of whether the API tick actually fires. Lets the
    /// UI fade a stale bubble immediately even during cooldown windows.
    let contextChanges = PassthroughSubject<String, Never>()
    private(set) var isPaused: Bool = false

    var postActivityIdle: TimeInterval = 2.0
    var heartbeatSeconds: TimeInterval = 90.0
    var cooldownSeconds: TimeInterval = 6.0
    /// Longer floor after a whisper landed — the user is reading it.
    var postWhisperCooldown: TimeInterval = 30.0
    var firstFireDelay: TimeInterval = 3.0

    private var pollTimer: Timer?
    private var lastFiredAt: Date = .distantPast
    private var lastApp: String = ""
    private var lastURL: String = ""
    private var lastWindowTitle: String = ""
    private var lastFrontWindowID: CGWindowID = 0
    /// A candidate new window we've seen ONCE — promoted to lastFrontWindowID
    /// only after we've seen it for `windowDebounceTicks` consecutive polls.
    /// Filters Amazon-style hover-tooltip/popup window churn.
    private var pendingWindowID: CGWindowID = 0
    private var pendingWindowSeenCount: Int = 0
    private let windowDebounceTicks: Int = 3   // ~1.5s at 0.5s poll
    private var lastMouse: NSPoint = .zero
    private var lastMovedAt: Date = .distantPast
    private var lastActivityAt: Date = .distantPast
    private var lastClickAt: Date = .distantPast
    private var lastKeyAt: Date = .distantPast
    private var scrollAccum: CGFloat = 0
    /// Scroll budget before treating accumulated scroll as a context change.
    /// 1800pt ≈ 4–5 deliberate trackpad swipes; protects long-form reading.
    private let scrollThreshold: CGFloat = 1800
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?

    func start() {
        pollTimer?.invalidate()
        // Stagger first heartbeat-driven fire to firstFireDelay.
        lastFiredAt = Date().addingTimeInterval(-(heartbeatSeconds - firstFireDelay))
        lastMouse = NSEvent.mouseLocation
        lastMovedAt = Date()

        // Click/key/scroll observers — instant signals, no polling.
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            Task { @MainActor in self?.recordActivity(event: event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            Task { @MainActor in self?.recordActivity(event: event) }
            return event
        }

        // EVENT-DRIVEN app activation — instant fade+fire instead of waiting
        // for the 500ms poll. NSWorkspace posts this within ~10ms of Cmd-Tab.
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleAppActivation(note: note) }
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        Logger.info("TransitionTrigger started (postActivityIdle=\(postActivityIdle)s, heartbeat=\(heartbeatSeconds)s, cooldown=\(cooldownSeconds)s, scroll=\(scrollThreshold)pt)")
    }

    private func handleAppActivation(note: Notification) {
        guard !isPaused else { return }
        let app = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
            .localizedName ?? ""
        guard !app.isEmpty, app != lastApp else { return }
        let prev = lastApp
        lastApp = app
        contextChanges.send("app:\(prev)→\(app)")
        // Bypass transitionFloor for event-driven app changes — they're never
        // spurious. Only respect the bare cooldown.
        if Date().timeIntervalSince(lastFiredAt) >= 0.4 {
            fire("app-transition:\(prev)→\(app)")
        }
    }

    func pause()  { isPaused = true; Logger.info("Triggers paused") }
    func resume() { isPaused = false; Logger.info("Triggers resumed") }

    func fireNow(reason: String) {
        guard !isPaused else { return }
        lastFiredAt = Date()
        events.send(reason)
    }

    /// Tell the trigger a whisper was just shown — extends the cooldown so
    /// the user has time to read it before the next tick fires.
    func noteWhisperShown() {
        lastFiredAt = Date().addingTimeInterval(postWhisperCooldown - cooldownSeconds)
    }

    private func recordActivity(event: NSEvent) {
        let now = Date()
        lastActivityAt = now
        switch event.type {
        case .keyDown: lastKeyAt = now
        case .leftMouseDown, .rightMouseDown: lastClickAt = now
        case .scrollWheel:
            // Accumulate scroll distance. When the user scrolls "a lot" we
            // treat it as a context change — the on-screen viewport is
            // materially different and prior advice is stale.
            scrollAccum += abs(event.scrollingDeltaY) + abs(event.scrollingDeltaX)
            if scrollAccum >= scrollThreshold {
                let total = Int(scrollAccum)
                scrollAccum = 0
                contextChanges.send("scroll:\(total)pt")
                if Date().timeIntervalSince(lastFiredAt) >= cooldownSeconds {
                    fire("scroll:\(total)pt")
                }
            }
        default: break
        }
    }

    private func tick() {
        guard !isPaused else { return }
        let now = Date()

        // Track mouse movement for the post-activity dwell rule.
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - lastMouse.x
        let dy = mouse.y - lastMouse.y
        if sqrt(dx * dx + dy * dy) > 1.5 {
            lastMovedAt = now
            lastMouse = mouse
            lastActivityAt = now
        }

        let sinceFire = now.timeIntervalSince(lastFiredAt)
        let transitionFloor: TimeInterval = 0.8

        // Detect transitions and announce them immediately, separately from
        // the fire decision. The bubble dismisses on context change even if
        // the tick is suppressed by cooldown.
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let (frontWinID, frontWinTitle) = frontmostWindowInfo(bundleID: bundleID)
        let title = frontWinTitle
        let url = browserURL(forBundle: bundleID) ?? ""

        var pendingFire: String?

        if !app.isEmpty && app != lastApp {
            let prev = lastApp
            lastApp = app
            if !prev.isEmpty {
                contextChanges.send("app:\(prev)→\(app)")
                if sinceFire >= transitionFloor { pendingFire = "app-transition:\(prev)→\(app)" }
            }
        }

        // Window-within-app: terminal tab, Slack channel, Linear ticket, etc.
        // Same app stays frontmost but a different window comes forward.
        // DEBOUNCED — the new window must be observed for `windowDebounceTicks`
        // consecutive polls before we count it as a real switch. Filters
        // hover-tooltip/popup churn (Amazon image carousels, dropdown menus,
        // Chrome's transient overlays) that fire windowID changes every 200ms.
        if frontWinID == 0 {
            // No window info — ignore.
        } else if app != lastApp {
            // App changed; window will be re-baselined by the app-transition arm.
            lastFrontWindowID = frontWinID
            pendingWindowID = 0
            pendingWindowSeenCount = 0
        } else if frontWinID == lastFrontWindowID {
            // Stable window — clear any pending candidate.
            pendingWindowID = 0
            pendingWindowSeenCount = 0
        } else if frontWinID == pendingWindowID {
            pendingWindowSeenCount += 1
            if pendingWindowSeenCount >= windowDebounceTicks {
                let prev = lastFrontWindowID
                lastFrontWindowID = frontWinID
                pendingWindowID = 0
                pendingWindowSeenCount = 0
                if prev != 0 {
                    contextChanges.send("window:\(app)#\(frontWinID)")
                    if sinceFire >= transitionFloor && pendingFire == nil {
                        pendingFire = "window-transition:\(app)"
                    }
                }
            }
        } else {
            // New candidate — start the debounce counter.
            pendingWindowID = frontWinID
            pendingWindowSeenCount = 1
        }

        if !url.isEmpty && url != lastURL {
            let prev = lastURL
            lastURL = url
            if !prev.isEmpty {
                contextChanges.send("url:\(shortHost(url))")
                if sinceFire >= transitionFloor && pendingFire == nil {
                    pendingFire = "url-transition:\(shortHost(url))"
                }
            }
        }

        // Window-title fallback — used ONLY to potentially trigger a fire
        // when URL probe is blocked. NOT used to dismiss the bubble: titles
        // change constantly (notification counts, progress, etc.) and would
        // make the bubble flicker out for no real reason.
        if !title.isEmpty && title != lastWindowTitle {
            let prev = lastWindowTitle
            lastWindowTitle = title
            if !prev.isEmpty && url.isEmpty
                && titleIsSignificantChange(prev: prev, next: title)
                && sinceFire >= transitionFloor
                && pendingFire == nil {
                pendingFire = "title-transition:\(title.prefix(40))"
            }
        }

        if let reason = pendingFire {
            fire(reason)
            return
        }

        guard sinceFire >= cooldownSeconds else { return }

        // Rule 3: post-activity dwell. The user just clicked or typed, has now
        // stopped, and the cursor has been still for `postActivityIdle`.
        let sinceActivity = now.timeIntervalSince(lastActivityAt)
        let recentlyActive = now.timeIntervalSince(max(lastClickAt, lastKeyAt)) < 8.0
        let cursorIdle = now.timeIntervalSince(lastMovedAt)
        if recentlyActive && cursorIdle >= postActivityIdle && sinceActivity >= postActivityIdle {
            lastActivityAt = now
            fire("post-activity-dwell:\(Int(cursorIdle))s")
            return
        }

        // Rule 4: heartbeat.
        if sinceFire >= heartbeatSeconds {
            fire("heartbeat:\(Int(sinceFire))s")
        }
    }

    private func fire(_ reason: String) {
        lastFiredAt = Date()
        scrollAccum = 0
        events.send(reason)
    }

    private func browserURL(forBundle bundleID: String) -> String? {
        let script: String
        switch bundleID {
        case "com.apple.Safari":
            script = "tell application \"Safari\" to return URL of front document"
        case "com.google.Chrome":
            script = "tell application \"Google Chrome\" to return URL of active tab of front window"
        case "company.thebrowser.Browser":
            script = "tell application \"Arc\" to return URL of active tab of front window"
        case "com.brave.Browser":
            script = "tell application \"Brave Browser\" to return URL of active tab of front window"
        default:
            return nil
        }
        var error: NSDictionary?
        guard let appleScript = NSAppleScript(source: script) else { return nil }
        let result = appleScript.executeAndReturnError(&error)
        if error != nil { return nil }
        return result.stringValue
    }

    /// Filters out micro-changes like "(1) Inbox" → "(2) Inbox", terminal
    /// spinners (⠂⠐⠈⠠⠄⠆⠇⠋⠉), progress percentages, etc. Treats it as
    /// significant only if the *normalized* titles differ by more than 25%.
    private func titleIsSignificantChange(prev: String, next: String) -> Bool {
        func normalize(_ s: String) -> String {
            var out = s.lowercased()
            // Strip leading parenthesized numbers "(34) ".
            if out.hasPrefix("(") {
                if let close = out.firstIndex(of: ")") {
                    out = String(out[out.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                }
            }
            // Drop unicode block / braille spinner chars, percentages, digits.
            let drop = Set<Character>("0123456789%⠁⠂⠃⠄⠅⠆⠇⠈⠉⠊⠋⠌⠍⠎⠏⠐⠑⠒⠓⠔⠕⠖⠗⠘⠙⠚⠛⠜⠝⠞⠟⠠⠡⠢⠣⠤⠥⠦⠧⠨⠩⠪⠫⠬⠭⠮⠯⠰⠱⠲⠳⠴⠵⠶⠷⠸⠹⠺⠻⠼⠽⠾⠿▏▎▍▌▋▊▉█▏▕▎─━│┃═")
            out.removeAll { drop.contains($0) }
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let pt = normalize(prev), nt = normalize(next)
        if pt == nt { return false }
        let common = zip(pt, nt).filter { $0 == $1 }.count
        let denom = max(pt.count, nt.count, 1)
        return Double(denom - common) / Double(denom) > 0.25
    }

    /// Returns (windowID, title) of the frontmost on-screen window of the
    /// active app. windowID lets us detect within-app window switches that
    /// the title check would miss (terminal tabs, Slack channels, etc.).
    private func frontmostWindowInfo(bundleID: String) -> (CGWindowID, String) {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return (0, "") }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32, pid == frontPID
            else { continue }
            let id = (info[kCGWindowNumber as String] as? CGWindowID) ?? 0
            let title = (info[kCGWindowName as String] as? String) ?? ""
            return (id, title)
        }
        return (0, "")
    }

    private func shortHost(_ url: String) -> String {
        guard let parsed = URL(string: url), let host = parsed.host else { return url }
        return host
    }
}
