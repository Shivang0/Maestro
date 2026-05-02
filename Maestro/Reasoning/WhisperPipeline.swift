import Foundation
import AppKit

/// Vision-driven pipeline.
/// Cursor-pause / hotkey → capture all screens as JPEG → retrieve persona +
/// canon → call Claude Haiku 4.5 with vision + 2-tool choice → either render
/// a whisper (and persist to Obsidian/audit) or stay quiet.
@MainActor
final class WhisperPipeline {
    private let retrieval: RetrievalService
    private let audit: AuditLog
    private let obsidian: ObsidianSink
    private let client: AnthropicClient
    private let streamingClient = StreamingAnthropicClient()
    private let assembler = PromptAssembler()
    private let synthesizer = CanonSynthesizer()
    private let feedback = FeedbackStore()
    /// Set by the coordinator. Called as tokens stream in so the bubble can
    /// render a placeholder with partial text.
    var onPartial: @MainActor (String) -> Void = { _ in }

    /// Bias slider value (0–100). Mutated live by the panel.
    var bias: Int = 70

    /// Per-domain dismissal cooldown — Claude is told about these in the user
    /// message so it doesn't re-whisper the same thing in a row.
    private var recentDismissals: [Domain: Date] = [:]

    init(retrieval: RetrievalService, audit: AuditLog, obsidian: ObsidianSink, client: AnthropicClient) {
        self.retrieval = retrieval
        self.audit = audit
        self.obsidian = obsidian
        self.client = client
    }

    /// Last reason Claude gave for staying quiet — surfaced in the panel UI.
    private(set) var lastNoopReason: String = ""
    /// Last domain Claude returned with a whisper — used by feedback log.
    private(set) var lastDomain: Domain = .other("general")

    /// Run a vision tick. Returns nil if Claude chose `stay_quiet`.
    func runTick(reason: String) async throws -> Whisper? {
        let screens = try await ScreenCaptureUtility.captureCursorScreenAsJPEG()
        try Task.checkCancellation()
        Logger.info("Pipeline: captured \(screens.count) screen(s) — reason=\(reason)")

        // Retrieve persona facts using the cursor screen's label as the query.
        let cursorLabel = screens.first(where: { $0.isCursorScreen })?.label ?? "screen"
        let synthesizedEvent = TriggerEvent(
            domain: .comms, // placeholder; overwritten by Claude's response
            appName: NSWorkspace.shared.frontmostApplication?.localizedName ?? "Unknown",
            url: nil,
            windowTitle: cursorLabel,
            ocrSnippet: ""
        )
        let context = retrieval.retrieve(for: synthesizedEvent)
        let canonShop = retrieval.fullCanon(for: .shopping)
        let canonComms = retrieval.fullCanon(for: .comms)
        let canonCal = retrieval.fullCanon(for: .calendar)

        // Pull any synthesized domain canons that already exist on disk.
        let extraCanons = retrieval.synthesizedCanons()

        let system = assembler.system(
            persona: context.personaFacts,
            shoppingCanon: canonShop,
            commsCanon: canonComms,
            calendarCanon: canonCal,
            biasSlider: bias,
            knownDomainCanons: extraCanons
        )
        let isExpertHotkey = reason == "hotkey-expert"
        // Closed-loop: anything the user pressed 👎 on in the last 30 min
        // gets surfaced so the model varies its angle.
        var dismissals = dismissalSummary()
        dismissals.append(contentsOf: feedback.recentlyDownvotedDomains())
        let downvoted = feedback.recentlyDownvotedWhispers()
        let userMsg = assembler.user(
            persistedDismissals: Array(Set(dismissals)),
            recentlyDownvoted: downvoted,
            expertMode: isExpertHotkey
        )

        let payload = screens.map { (data: $0.imageData, label: $0.label) }
        let partialHandler = self.onPartial
        let result = try await streamingClient.analyzeScreens(
            screens: payload,
            system: system,
            user: userMsg,
            onPartial: { partial in
                if !partial.suggestion.isEmpty {
                    partialHandler(partial.suggestion)
                }
            }
        )

        switch result {
        case .whisper(let whisper, let domain):
            let event = TriggerEvent(
                domain: domain,
                appName: synthesizedEvent.appName,
                url: nil,
                windowTitle: cursorLabel,
                ocrSnippet: "(vision: \(reason))"
            )
            Logger.info("Whisper [\(domain.rawValue)] \(whisper.cite): \(whisper.suggestion)")
            self.lastDomain = domain
            audit.append(domain: domain, system: system, user: userMsg, response: whisper)
            obsidian.writeWhisper(whisper, event: event,
                                  persona: context.personaFacts, canonChunks: context.canonChunks)
            // Background-synthesize a real canon for this domain if we don't
            // have one yet, so the next tick on the same activity has grounded
            // master principles to draw from.
            synthesizer.synthesizeIfMissing(for: domain)
            return whisper
        case .noop(let reason):
            Logger.info("Pipeline noop: \(reason)")
            self.lastNoopReason = reason
            audit.appendNoop(system: system, user: userMsg, reason: reason)
            return nil
        }
    }

    func recordDismissal(_ domain: Domain) {
        recentDismissals[domain] = Date()
    }

    /// Used by Replay Mode.
    func recordReplay(_ whisper: Whisper, domain: Domain) {
        let event = TriggerEvent(
            domain: domain,
            appName: "Maestro Replay",
            url: nil, windowTitle: "Replay", ocrSnippet: ""
        )
        audit.append(domain: domain, system: "(replay)", user: "(canned whisper)", response: whisper)
        obsidian.writeWhisper(whisper, event: event, persona: [], canonChunks: [])
    }

    private func dismissalSummary() -> [String] {
        let now = Date()
        return recentDismissals
            .filter { now.timeIntervalSince($0.value) < 30 * 60 }
            .map { $0.key.rawValue }
    }
}
