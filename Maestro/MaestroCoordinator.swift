import Foundation
import AppKit
import Combine

/// Owns the cursor companion (resting dot + speech bubble), menu-bar pill,
/// transition trigger, hotkeys, and the vision pipeline.
@MainActor
final class MaestroCoordinator {
    private let cursor = CursorCompanion()
    private let menuBar = MenuBarController()
    private let triggers = IdleTrigger()
    private let pipeline: WhisperPipeline
    private let replay = ReplayPlayer()
    private let hotkeys = HotkeyManager()
    private let persona = PersonaRegenerator()
    private let settings = SettingsWindow()
    private var cancellables = Set<AnyCancellable>()
    private let replayDomains: [Domain] = [.shopping, .comms, .calendar]
    private var replayCursor = 0
    private var inflightTask: Task<Void, Never>?
    private var inflightRunning: Bool = false
    private var latestWhisper: Whisper?
    private var lastWhisperShownAt: Date = .distantPast
    /// While a whisper is on-screen, suppress new ticks so we don't replace
    /// the bubble before the user has read it.
    private let readingWindow: TimeInterval = 22.0

    init() {
        CanonBrain.ensureDirectories()
        self.pipeline = WhisperPipeline(
            retrieval: RetrievalService(),
            audit: AuditLog(),
            obsidian: ObsidianSink(),
            client: AnthropicClient()
        )
    }

    func start() {
        menuBar.install()
        cursor.install()
        cursor.onBiasChange = { [weak self] value in
            self?.pipeline.bias = value
        }
        // Seed pipeline.bias from the persisted UserDefaults value.
        pipeline.bias = cursor.bubble.bias

        // F-7: stream partial tokens into the bubble for first-token speed.
        pipeline.onPartial = { [weak self] text in
            self?.cursor.showPartial(text)
        }

        // F-1/F-2: daily persona regeneration.
        persona.start()

        triggers.events
            .sink { [weak self] reason in
                self?.kickTick(reason: reason)
            }
            .store(in: &cancellables)

        // Fade the bubble the moment a context change is detected — even if
        // the actual API tick is suppressed by cooldown. Decoupled from the
        // fire decision so the UI feels responsive.
        triggers.contextChanges
            .sink { [weak self] reason in
                guard let self else { return }
                // Scroll while reading the current whisper is the user
                // engaging with the underlying content — NOT a new context.
                // Suppress dismissal until the whisper has had its time.
                let sinceWhisper = Date().timeIntervalSince(self.lastWhisperShownAt)
                if reason.hasPrefix("scroll") && sinceWhisper < self.readingWindow {
                    return
                }
                // Title-only signal during reading? Don't fade either.
                if reason.hasPrefix("title") && sinceWhisper < self.readingWindow {
                    return
                }
                Logger.info("Context changed: \(reason) — fading bubble")
                self.cursor.dismissNow()
                self.menuBar.setUnread(nil)
            }
            .store(in: &cancellables)

        triggers.start()

        hotkeys.onToggle = { [weak self] in self?.reshowLatest() }
        hotkeys.onReplay = { [weak self] in self?.fireReplay() }
        hotkeys.onSettings = { [weak self] in self?.settings.show() }
        menuBar.openSettingsAction = { [weak self] in self?.settings.show() }
        hotkeys.onLookNow = { [weak self] in self?.triggers.fireNow(reason: "hotkey") }
        hotkeys.onExpertTip = { [weak self] in self?.triggers.fireNow(reason: "hotkey-expert") }
        hotkeys.install()

        menuBar.onPause = { [weak self] in
            self?.triggers.pause()
            self?.menuBar.setPaused(true)
        }
        menuBar.onResume = { [weak self] in
            self?.triggers.resume()
            self?.menuBar.setPaused(false)
        }
        menuBar.onShowAudit = { AuditLog().revealInEditor() }
        menuBar.onQuit = { NSApp.terminate(nil) }
        menuBar.onReshowLatest = { [weak self] in self?.reshowLatest() }

        cursor.onDismiss = { [weak self] in
            self?.menuBar.setUnread(nil)
        }

        Logger.info("Maestro started (transition pipeline, bubble surface).")
    }

    private func kickTick(reason: String) {
        // Reading-window suppression: heartbeat AND scroll are blocked while
        // a fresh whisper is on screen. The user is engaging with the page;
        // they don't need a new whisper while reading the current one.
        let sinceWhisper = Date().timeIntervalSince(lastWhisperShownAt)
        let isHeartbeat = reason.hasPrefix("heartbeat")
        let isScroll = reason.hasPrefix("scroll")
        if (isHeartbeat || isScroll) && sinceWhisper < readingWindow {
            Logger.info("Tick \(reason) suppressed — whisper still on screen (\(Int(sinceWhisper))s ago)")
            return
        }
        let isContextChange = reason.hasPrefix("app-transition")
            || reason.hasPrefix("url-transition")
            || reason.hasPrefix("window-transition")
            || reason.hasPrefix("scroll")
            || reason.hasPrefix("post-activity-dwell")
            || reason.hasPrefix("hotkey")

        // Hotkeys are HARD intent: user explicitly asked. Cancel in-flight,
        // fade old bubble, fire fresh — no gating.
        let isHardChange = reason.hasPrefix("app-transition")
            || reason.hasPrefix("url-transition")
            || reason.hasPrefix("window-transition")
            || reason.hasPrefix("scroll")
            || reason.hasPrefix("hotkey")
        if inflightRunning {
            if isHardChange, let prior = inflightTask {
                prior.cancel()
                Logger.info("Cancelled in-flight tick for new \(reason)")
            } else {
                Logger.info("Tick \(reason) skipped — call in flight")
                return
            }
        }

        // Immediately fade the old bubble on context change. The user has
        // moved on; the previous whisper is stale evidence.
        if isContextChange {
            cursor.dismissNow()
            menuBar.setUnread(nil)
        }
        cursor.flash()

        inflightRunning = true
        inflightTask = Task { [weak self] in
            await self?.handleTick(reason: reason)
            await MainActor.run { self?.inflightRunning = false }
        }
    }

    private func handleTick(reason: String) async {
        do {
            try Task.checkCancellation()
            let whisper = try await pipeline.runTick(reason: reason)
            try Task.checkCancellation()
            if let whisper {
                latestWhisper = whisper
                lastWhisperShownAt = Date()
                cursor.showWhisper(whisper, domain: pipeline.lastDomain.rawValue)
                menuBar.setUnread(whisper)
                triggers.noteWhisperShown()
            } else {
                cursor.showNoopIfNotable(pipeline.lastNoopReason)
            }
        } catch is CancellationError {
            Logger.info("Tick cancelled (\(reason))")
        } catch {
            Logger.error("Pipeline failed: \(error)")
            let msg = error.localizedDescription
            if msg.contains("declined TCCs") || msg.contains("display capture") {
                cursor.showError(
                    "Maestro can't see your screen.",
                    action: "Grant Screen Recording in System Settings, then relaunch Maestro."
                )
                // Open settings ONCE per session, not on every tick.
                if !openedSettingsForPermission {
                    openedSettingsForPermission = true
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
                // Don't pause — keep retrying. Once the user grants, the next
                // tick will succeed without restart.
            } else {
                cursor.showError("Vision call failed.", action: msg)
            }
        }
    }

    private var openedSettingsForPermission = false

    private func reshowLatest() {
        guard let w = latestWhisper else { return }
        cursor.showWhisper(w)
    }

    private func fireReplay() {
        guard let whisper = replay.next() else { return }
        let domain = replayDomains[replayCursor % replayDomains.count]
        replayCursor += 1
        latestWhisper = whisper
        cursor.showWhisper(whisper)
        menuBar.setUnread(whisper)
        pipeline.recordReplay(whisper, domain: domain)
    }
}
