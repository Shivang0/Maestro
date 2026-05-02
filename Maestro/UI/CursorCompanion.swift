import AppKit
import SwiftUI
import Combine

/// Cursor-anchored surface. In its resting state it's a tiny `ƒ` glyph
/// trailing the user's mouse at 60fps. When a whisper arrives it inflates
/// into a speech bubble next to the cursor for `bubbleSeconds`, then
/// collapses back. Hovering pins it. Clicking dismisses.
@MainActor
final class CursorCompanion {
    private var dotPanel: NSPanel?
    private var bubblePanel: NSPanel?
    private var dotHost: NSHostingView<CursorGlyph>?
    private var bubbleHost: NSHostingView<CursorBubbleView>?
    private var trackingTimer: Timer?
    private var collapseTask: Task<Void, Never>?

    private let dotSize = NSSize(width: 28, height: 28)
    private let bubbleSize = NSSize(width: 400, height: 240)
    private let dotOffset = NSPoint(x: 14, y: -14)
    private let bubbleOffset = NSPoint(x: 22, y: 6)
    private let whisperSeconds: TimeInterval = 30.0
    private let postHoverSeconds: TimeInterval = 14.0
    private let thinkingSeconds: TimeInterval = 4.0

    let pulse = Pulse()
    let bubble = BubbleState()
    private var hovering: Bool = false
    private var pendingCollapseAt: Date?
    /// Authoritative "is the bubble currently meant to be on screen?" — used
    /// instead of NSPanel.alphaValue (which lies during animations).
    private var bubbleShown: Bool = false
    /// Pending delayed `orderOut` — held so we can cancel cleanly on rapid
    /// re-entry (⌃⌘Z spam). NEVER use NSAnimationContext completionHandler
    /// for orderOut: the captured block can over-release the panel during
    /// autorelease pool drain (EXC_BAD_ACCESS in -[NSWindowTransformAnimation
    /// dealloc]).
    private var orderOutTask: Task<Void, Never>?

    var onDismiss: () -> Void = {}
    /// Fires whenever the user moves the bias slider on the bubble.
    var onBiasChange: (Int) -> Void = { _ in }
    private var biasObserver: Cancellable?

    func install() {
        installDot()
        installBubble()
        startTracking()
        // Forward bias changes to the pipeline.
        biasObserver = bubble.$bias
            .removeDuplicates()
            .sink { [weak self] value in
                self?.onBiasChange(value)
            }
    }

    private func installDot() {
        let view = CursorGlyph(pulse: pulse, bubble: bubble)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: dotSize)
        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: dotSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.hasShadow = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.contentView = host
        p.orderFrontRegardless()
        self.dotPanel = p
        self.dotHost = host
    }

    private func installBubble() {
        let view = CursorBubbleView(
            state: bubble,
            onDismiss: { [weak self] in
                self?.collapseBubble()
                self?.onDismiss()
            },
            onHover: { [weak self] hovering in
                self?.hovering = hovering
                if hovering {
                    self?.collapseTask?.cancel()
                    self?.pendingCollapseAt = nil
                } else if self?.bubble.kind == .whisper {
                    self?.scheduleCollapse(after: 14.0)
                }
            },
            onThumbsUp: { [weak self] in
                self?.recordFeedback(vote: 1)
            },
            onThumbsDown: { [weak self] in
                self?.recordFeedback(vote: -1)
            }
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: bubbleSize)
        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: bubbleSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.hasShadow = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.ignoresMouseEvents = false
        p.hidesOnDeactivate = false
        p.contentView = host
        p.alphaValue = 0
        p.orderOut(nil)
        self.bubblePanel = p
        self.bubbleHost = host
    }

    private func startTracking() {
        trackingTimer?.invalidate()
        trackingTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.follow() }
        }
    }

    private func follow() {
        let mouse = NSEvent.mouseLocation
        if let dot = dotPanel {
            let origin = NSPoint(
                x: mouse.x + dotOffset.x,
                y: mouse.y + dotOffset.y - dotSize.height / 2
            )
            dot.setFrameOrigin(origin)
        }
        if let bub = bubblePanel, bub.isVisible {
            let screenFrame = NSScreen.main?.visibleFrame ?? .zero
            var x = mouse.x + bubbleOffset.x
            var y = mouse.y + bubbleOffset.y - bubbleSize.height
            // Clamp to active screen.
            if x + bubbleSize.width > screenFrame.maxX - 8 {
                x = mouse.x - bubbleOffset.x - bubbleSize.width
            }
            if y < screenFrame.minY + 8 {
                y = mouse.y + bubbleOffset.y + 12
            }
            bub.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }

    /// Briefly pulse the dot — used as "I'm thinking" or "I just spoke."
    func flash() { pulse.kick() }

    /// Show a whisper as a speech bubble next to the cursor.
    func showWhisper(_ whisper: Whisper, domain: String = "") {
        bubble.suggestion = whisper.suggestion
        bubble.alternative = whisper.alternative
        bubble.cite = whisper.cite.uppercased()
        bubble.lastWhisperText = whisper.suggestion
        bubble.lastWhisperDomain = domain
        bubble.kind = .whisper
        showBubble(for: whisperSeconds)
        pulse.kick()
    }

    private func recordFeedback(vote: Int) {
        let entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "vote": vote,
            "whisper": bubble.lastWhisperText,
            "domain": bubble.lastWhisperDomain,
            "cite": bubble.cite
        ]
        let url = CanonBrain.audit.appendingPathComponent("feedback.jsonl")
        CanonBrain.ensureDirectories()
        guard let data = try? JSONSerialization.data(withJSONObject: entry) else { return }
        var line = data
        line.append(0x0A)
        if FileManager.default.fileExists(atPath: url.path),
           let h = try? FileHandle(forWritingTo: url) {
            try? h.seekToEnd()
            try? h.write(contentsOf: line)
            try? h.close()
        } else {
            try? line.write(to: url)
        }
        Logger.info("Feedback \(vote > 0 ? "👍" : "👎"): \(bubble.cite)")
        // Soft confirmation: pulse the dot, fade the bubble after 0.5s.
        pulse.kick()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            await MainActor.run { self?.collapseBubble() }
        }
    }

    /// Cursor-dot pulse for thinking — no bubble noise.
    func showThinking() {
        pulse.kick()
    }

    /// Partial whisper streaming in. Updates the bubble live as tokens
    /// arrive. Throttled to ~10 fps so we don't churn SwiftUI on every byte
    /// and don't run the fade-in animation more than once per appearance.
    private var lastPartialAt: Date = .distantPast
    func showPartial(_ text: String) {
        let now = Date()
        let isFirstShow = !bubbleShown
        // Always render the first chunk so the user sees something fast.
        // After that, throttle to one update every ~100ms.
        if !isFirstShow && now.timeIntervalSince(lastPartialAt) < 0.10 { return }
        lastPartialAt = now
        bubble.suggestion = text
        if isFirstShow {
            bubble.alternative = ""
            bubble.cite = "MAESTRO · ƒ"
            bubble.kind = .whisper
        }
        showBubble(for: whisperSeconds)
    }

    /// Immediately fade the bubble (used on app/URL transitions so the old
    /// whisper isn't lingering while we analyze the new screen).
    func dismissNow() {
        collapseBubble()
    }

    /// One-time noop notice — only show if Claude said something interesting
    /// (we don't surface every quiet tick or we recreate the original problem).
    func showNoopIfNotable(_ reason: String) {
        Logger.debug("Noop (not surfaced): \(reason)")
        // Collapse any lingering "Looking…" so the user isn't stuck on it.
        if bubble.kind == .thinking { collapseBubble() }
    }

    /// Surface a hard failure — permission denied, network down, etc. — so
    /// the user knows why nothing's happening.
    func showError(_ message: String, action: String = "") {
        bubble.suggestion = message
        bubble.alternative = action
        bubble.cite = "MAESTRO · ⚠"
        bubble.kind = .whisper
        showBubble(for: 14.0)
    }

    private func showBubble(for seconds: TimeInterval) {
        guard let p = bubblePanel else { return }
        if !bubbleShown {
            orderOutTask?.cancel()
            follow()
            // Panel goes fully visible; the SwiftUI content fades via
            // bubble.visible (CoreAnimation under the hood, no NSAnimation).
            p.alphaValue = 1.0
            p.orderFrontRegardless()
            bubbleShown = true
            bubble.visible = true
        }
        scheduleCollapse(after: seconds)
    }

    private func scheduleCollapse(after seconds: TimeInterval) {
        collapseTask?.cancel()
        let target = Date().addingTimeInterval(seconds)
        pendingCollapseAt = target
        collapseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self else { return }
            await MainActor.run {
                if self.hovering { return }
                self.collapseBubble()
            }
        }
    }

    private func collapseBubble() {
        bubbleShown = false
        collapseTask?.cancel()
        // SwiftUI fades the content via bubble.visible. After the fade
        // completes we orderOut the (now-invisible) panel.
        bubble.visible = false
        orderOutTask?.cancel()
        orderOutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 240_000_000)
            guard let self, !self.bubbleShown, let panel = self.bubblePanel else { return }
            panel.orderOut(nil)
        }
    }
}

@MainActor
final class Pulse: ObservableObject {
    @Published var hot: Bool = false
    private var resetTask: Task<Void, Never>?
    func kick() {
        hot = true
        resetTask?.cancel()
        resetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            await MainActor.run { self?.hot = false }
        }
    }
}

@MainActor
final class BubbleState: ObservableObject {
    enum Kind { case whisper, thinking }
    @Published var suggestion: String = ""
    @Published var alternative: String = ""
    @Published var cite: String = "MAESTRO"
    @Published var kind: Kind = .whisper
    /// Fade flag — driven via SwiftUI's `.opacity()` so we never touch
    /// NSWindow.animator (which over-releases under rapid re-entry on
    /// macOS 26 and crashes inside _NSWindowTransformAnimation dealloc).
    @Published var visible: Bool = false
    /// Bias toward canon (0–100). Reads/writes to UserDefaults so it persists
    /// across launches. The pipeline reads this on every tick.
    @Published var bias: Int = {
        let v = UserDefaults.standard.integer(forKey: "maestro.bias")
        return v == 0 ? 70 : v
    }() {
        didSet { UserDefaults.standard.set(bias, forKey: "maestro.bias") }
    }
    /// Last whisper rendered — used by feedback callbacks.
    @Published var lastWhisperText: String = ""
    @Published var lastWhisperDomain: String = ""
}

struct CursorGlyph: View {
    @ObservedObject var pulse: Pulse
    @ObservedObject var bubble: BubbleState
    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.85))
                .overlay(Circle().strokeBorder(
                    pulse.hot ? Color.white : Color.white.opacity(0.35),
                    lineWidth: pulse.hot ? 1.4 : 0.6))
                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                .scaleEffect(pulse.hot ? 1.18 : 1.0)
                .animation(.easeOut(duration: 0.18), value: pulse.hot)
            Text("ƒ")
                .font(.system(size: 13, weight: .bold, design: .serif)).italic()
                .foregroundColor(pulse.hot ? .white : .white.opacity(0.92))
        }
        .frame(width: 22, height: 22)
        .padding(3)
    }
}

struct CursorBubbleView: View {
    @ObservedObject var state: BubbleState
    var onDismiss: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }
    var onThumbsUp: () -> Void = {}
    var onThumbsDown: () -> Void = {}

    // Pure glass — no chroma. Neutrals only.
    private let inkMuted = Color.primary.opacity(0.55)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                // Cite "pill" — outline only on transparent body.
                Text(state.cite)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .tracking(1.4)
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.85), radius: 1.5, y: 0.5)
                    .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.7)
                    )
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.primary.opacity(0.55))
                }
                .buttonStyle(.plain)
            }

            // Strong dual-shadow text halo so the suggestion stays readable
            // on any backdrop (white wallpapers, dark code editors, photos).
            Text(state.suggestion)
                .font(.system(size: 15, weight: .semibold, design: .serif)).italic()
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.9), radius: 2, y: 0.5)
                .shadow(color: .black.opacity(0.55), radius: 6, y: 1)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)

            if !state.alternative.isEmpty {
                Text(state.alternative)
                    .font(.system(size: 12, weight: .medium, design: .serif)).italic()
                    .foregroundColor(.white.opacity(0.85))
                    .shadow(color: .black.opacity(0.9), radius: 2, y: 0.5)
                    .shadow(color: .black.opacity(0.5), radius: 5, y: 1)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Toolbar — bias slider + feedback. Hidden during thinking.
            if state.kind == .whisper {
                HStack(spacing: 8) {
                    Image(systemName: "dial.low")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(inkMuted)
                    Slider(value: Binding(
                        get: { Double(state.bias) },
                        set: { state.bias = Int($0) }
                    ), in: 0...100, step: 1)
                    .tint(.primary.opacity(0.55))
                    .controlSize(.mini)
                    .frame(maxWidth: .infinity)
                    Text("ƒ\(state.bias)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.primary.opacity(0.75))
                        .frame(minWidth: 30, alignment: .trailing)
                    Divider().frame(height: 14)
                    Button(action: onThumbsUp) {
                        Image(systemName: "hand.thumbsup.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.primary.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                    .help("Useful")
                    Button(action: onThumbsDown) {
                        Image(systemName: "hand.thumbsdown")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.primary.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                    .help("Not useful — suppress this angle for 24h")
                }
                .padding(.top, 4)
            }
        }
        .padding(16)
        .background(
            ZStack {
                // 1. Outer glow ring — large, soft, white. Sits BEHIND the
                //    body so it bleeds out past the border.
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(0.55), lineWidth: 2)
                    .blur(radius: 10)
                    .padding(-4)

                // 2. ~30% black wash — neutral grey substrate. Reads on white
                //    pages (Amazon, docs) AND dark editors. Keeps white text
                //    legible everywhere without going opaque.
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.black.opacity(0.32))

                // 3. Inner bright edge — the crisp glowing stroke.
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.95),
                                Color.white.opacity(0.55),
                                Color.white.opacity(0.85)
                            ],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.0
                    )
                    .shadow(color: Color.white.opacity(0.7), radius: 6)
                    .shadow(color: Color.white.opacity(0.45), radius: 14)
            }
        )
        .compositingGroup()
        .opacity(state.visible ? (state.kind == .thinking ? 0.85 : 1.0) : 0.0)
        .animation(.easeInOut(duration: 0.20), value: state.visible)
        .onHover(perform: onHover)
    }
}
