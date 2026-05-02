import Foundation

/// Daily background job that regenerates the user persona at
/// `~/CanonBrain/Profile/persona.md` using the last 24h of whisper activity
/// + feedback + the prior persona file. Per PRD §10 (F-1/F-2).
@MainActor
final class PersonaRegenerator {
    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private let model = "claude-sonnet-4-6"
    private let maxBackups = 7
    private let staleThreshold: TimeInterval = 20 * 60 * 60 // 20 hours

    private var timer: DispatchSourceTimer?

    // MARK: - Scheduling

    /// Schedules a daily fire at 03:00 local time. Also fires once immediately
    /// on launch if the persona is older than 20 hours (or missing).
    func start() {
        scheduleDailyTimer()

        if shouldRegenerateOnLaunch() {
            Logger.info("PersonaRegenerator: persona is stale on launch — regenerating now")
            Task { [weak self] in
                do { try await self?.regenerateNow() }
                catch { Logger.error("PersonaRegenerator launch run failed: \(error)") }
            }
        }
    }

    private func shouldRegenerateOnLaunch() -> Bool {
        let url = CanonBrain.personaFile
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let modDate = attrs[.modificationDate] as? Date else {
            return true
        }
        return Date().timeIntervalSince(modDate) > staleThreshold
    }

    private func scheduleDailyTimer() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .background))
        let firstFire = nextThreeAM(after: Date())
        let interval: DispatchTimeInterval = .seconds(24 * 60 * 60)
        let leeway: DispatchTimeInterval = .seconds(60)
        let wallDeadline = DispatchWallTime.now() + .nanoseconds(Int(firstFire.timeIntervalSinceNow * 1_000_000_000))
        t.schedule(wallDeadline: wallDeadline, repeating: interval, leeway: leeway)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                do { try await self.regenerateNow() }
                catch { Logger.error("PersonaRegenerator daily run failed: \(error)") }
            }
        }
        t.resume()
        timer = t
        Logger.info("PersonaRegenerator: daily timer scheduled, first fire at \(ISO8601DateFormatter().string(from: firstFire))")
    }

    private func nextThreeAM(after date: Date) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        var comps = cal.dateComponents([.year, .month, .day], from: date)
        comps.hour = 3
        comps.minute = 0
        comps.second = 0
        guard let candidate = cal.date(from: comps) else {
            return date.addingTimeInterval(60 * 60)
        }
        if candidate > date { return candidate }
        return candidate.addingTimeInterval(24 * 60 * 60)
    }

    // MARK: - Regeneration

    func regenerateNow() async throws {
        CanonBrain.ensureDirectories()

        let priorPersona = readPriorPersona()
        let whispers = readRecentWhispers()
        let feedback = readRecentFeedback()

        let systemPrompt = Self.systemPrompt
        let userPrompt = composeUserPrompt(prior: priorPersona, whispers: whispers, feedback: feedback)

        Logger.info("PersonaRegenerator: calling \(model) with \(whispers.count) whispers + \(feedback.count) feedback signals")

        let updated = try await callSonnet(system: systemPrompt, user: userPrompt)
        let cleaned = updated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw NSError(domain: "PersonaRegenerator", code: 1, userInfo: [NSLocalizedDescriptionKey: "Empty model response"])
        }

        backupCurrentPersona()
        try writePersonaAtomically(cleaned)
        pruneOldBackups()
        Logger.info("PersonaRegenerator: persona.md updated (\(cleaned.count) chars)")
    }

    // MARK: - Reading inputs

    private func readPriorPersona() -> String {
        let url = CanonBrain.personaFile
        if let data = try? Data(contentsOf: url), let s = String(data: data, encoding: .utf8) {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "(no prior persona on file)"
    }

    private struct WhisperRecord {
        let ts: String
        let domain: String
        let suggestion: String
        let cite: String
    }

    private func readRecentWhispers() -> [WhisperRecord] {
        let url = CanonBrain.audit.appendingPathComponent("prompts.jsonl")
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }

        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        let iso = ISO8601DateFormatter()
        var out: [WhisperRecord] = []

        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            guard let tsStr = obj["ts"] as? String,
                  let ts = iso.date(from: tsStr),
                  ts >= cutoff else { continue }
            guard let response = obj["response"] as? [String: Any] else { continue }
            let domain = (obj["domain"] as? String) ?? "general"
            let suggestion = (response["suggestion"] as? String) ?? ""
            let cite = (response["cite"] as? String) ?? ""
            guard !suggestion.isEmpty else { continue }
            out.append(WhisperRecord(ts: tsStr, domain: domain, suggestion: suggestion, cite: cite))
        }
        return out
    }

    private struct FeedbackRecord {
        let ts: String
        let whisper: String
        let vote: String
        let domain: String
    }

    private func readRecentFeedback() -> [FeedbackRecord] {
        let url = CanonBrain.audit.appendingPathComponent("feedback.jsonl")
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }

        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        let iso = ISO8601DateFormatter()
        var out: [FeedbackRecord] = []

        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            guard let tsStr = obj["ts"] as? String,
                  let ts = iso.date(from: tsStr),
                  ts >= cutoff else { continue }
            let vote = (obj["vote"] as? String) ?? ""
            let whisper = (obj["whisper"] as? String) ?? ""
            let domain = (obj["domain"] as? String) ?? "general"
            out.append(FeedbackRecord(ts: tsStr, whisper: whisper, vote: vote, domain: domain))
        }
        return out
    }

    // MARK: - Prompt composition

    private static let systemPrompt: String = """
    You are updating a 5-fact persona for the user of MAESTRO, an always-on macOS overlay that whispers expert advice on whatever they're doing on screen.

    Generate exactly 5 bullets summarizing this user. Each bullet:
    - One sentence, ≤25 words.
    - Concrete and specific. No vague platitudes.
    - Reference observed behavior — what they actually did, not what they said.
    - Forms the basis for future whispers, so include patterns Claude can act on (e.g. "drafts apologetic emails 4 of 5 times" — actionable).

    Output ONLY the 5 bullets in markdown, one per line, prefixed with "- ". No preface, no commentary.
    """

    private func composeUserPrompt(prior: String, whispers: [WhisperRecord], feedback: [FeedbackRecord]) -> String {
        var whisperBlock: String
        if whispers.isEmpty {
            whisperBlock = "- (no whispers in last 24h)"
        } else {
            whisperBlock = whispers.map { w in
                let cite = w.cite.isEmpty ? "" : " [\(w.cite)]"
                return "- [\(w.ts)] [\(w.domain)]\(cite): \(w.suggestion)"
            }.joined(separator: "\n")
        }

        var feedbackBlock: String
        if feedback.isEmpty {
            feedbackBlock = "- (no feedback in last 24h)"
        } else {
            feedbackBlock = feedback.map { f in
                let icon = f.vote.lowercased() == "down" || f.vote == "👎" ? "👎" : "👍"
                return "- \(icon) [\(f.domain)] \(f.whisper)"
            }.joined(separator: "\n")
        }

        return """
        PRIOR PERSONA (regenerate, don't just copy):
        \(prior)

        WHISPERS MAESTRO EMITTED IN THE LAST 24 HOURS:
        \(whisperBlock)

        USER FEEDBACK SIGNALS (👍 = liked, 👎 = disliked):
        \(feedbackBlock)

        Update the 5-fact persona. Preserve facts that still match the evidence; replace facts that don't. Output exactly 5 markdown bullets.
        """
    }

    // MARK: - Anthropic call

    private func callSonnet(system: String, user: String) async throws -> String {
        guard let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !key.isEmpty else {
            throw AnthropicError.missingAPIKey
        }

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 600,
            "temperature": 0.4,
            "system": system,
            "messages": [
                ["role": "user", "content": user]
            ]
        ]

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.timeoutInterval = 90
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw AnthropicError.http(-1, "Invalid response")
        }
        guard (200...299).contains(http.statusCode) else {
            let snippet = String(data: data, encoding: .utf8) ?? ""
            throw AnthropicError.http(http.statusCode, snippet)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else {
            throw AnthropicError.decode("malformed root")
        }
        var text = ""
        for block in content {
            if let type = block["type"] as? String, type == "text",
               let t = block["text"] as? String {
                text += t
            }
        }
        return text
    }

    // MARK: - File ops

    private func backupCurrentPersona() {
        let fm = FileManager.default
        let src = CanonBrain.personaFile
        guard fm.fileExists(atPath: src.path) else { return }

        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.current
        df.dateFormat = "yyyy-MM-dd"
        let stamp = df.string(from: Date())

        let dst = CanonBrain.profile.appendingPathComponent("persona-\(stamp).md")
        if fm.fileExists(atPath: dst.path) {
            try? fm.removeItem(at: dst)
        }
        try? fm.copyItem(at: src, to: dst)
    }

    private func writePersonaAtomically(_ contents: String) throws {
        let url = CanonBrain.personaFile
        let data = Data(contents.utf8)
        try data.write(to: url, options: [.atomic])
    }

    private func pruneOldBackups() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: CanonBrain.profile,
                                                        includingPropertiesForKeys: [.contentModificationDateKey],
                                                        options: [.skipsHiddenFiles]) else { return }
        let backups = entries.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("persona-") && name.hasSuffix(".md")
        }
        guard backups.count > maxBackups else { return }
        let sorted = backups.sorted { a, b in
            let aDate = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let bDate = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return aDate > bDate
        }
        for old in sorted.dropFirst(maxBackups) {
            try? fm.removeItem(at: old)
        }
    }
}
