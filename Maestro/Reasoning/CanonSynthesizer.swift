import Foundation

/// Calls Claude Sonnet to generate a real, named-master canon for a freshly
/// observed domain (e.g. "research-paper", "code-review", "youtube",
/// "design"). Writes the result to ~/CanonBrain/Canon/<domain>.md so future
/// ticks load the actual canon, not a generic fallback.
///
/// Idempotent — if the file already exists, no-op.
struct CanonSynthesizer {
    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private let model = "claude-sonnet-4-6"

    func synthesizeIfMissing(for domain: Domain) {
        guard case .other(let raw) = domain else { return }
        let path = CanonBrain.canonFile(for: domain)
        if FileManager.default.fileExists(atPath: path.path) {
            // Skip if it's the shared general fallback (we want a domain-specific file).
            if path.lastPathComponent == "general.md" {
                // Force a domain-specific file alongside.
            } else {
                return
            }
        }
        let domainSlug = raw.lowercased().replacingOccurrences(of: " ", with: "-")
        let target = CanonBrain.canon.appendingPathComponent("\(domainSlug).md")
        if FileManager.default.fileExists(atPath: target.path) { return }

        Task.detached(priority: .background) {
            do {
                let canon = try await Self.fetchCanon(domain: raw, model: model, endpoint: endpoint)
                try canon.write(to: target, atomically: true, encoding: .utf8)
                Logger.info("CanonSynthesizer: wrote \(target.path)")
            } catch {
                Logger.error("CanonSynthesizer failed for \(raw): \(error.localizedDescription)")
            }
        }
    }

    private static func fetchCanon(domain: String, model: String, endpoint: URL) async throws -> String {
        guard let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !key.isEmpty else {
            throw AnthropicError.missingAPIKey
        }
        let system = """
        You are a research librarian who curates expert canons for an always-on assistant called MAESTRO. The user just encountered a new domain on their screen. Generate a concise canon of *real, named* 25-year masters of that craft, plus their *actual* principles and named moves.

        Hard rules:
        - Real people only. No invented authors. No "experts say". Use last names common readers will recognize: STRUNK, ZINSSER, ADLER, HUNT·THOMAS, RUBIN, NEWPORT, KING, etc.
        - Each principle is a one-line sharpening, attributed to a specific surname (or 1-2 surnames separated by ·).
        - Each named move is something a senior in that craft would actually say, in <14 words.
        - Match the format of the existing canon files exactly.
        - ≤800 tokens.
        """
        let user = """
        Generate the canon for the domain: `\(domain)`.

        Format your reply as plain markdown, no preface, exactly like this:

        # Canon — \(domain.capitalized)

        Short one-line description of who the masters are.

        ## Principles
        - **One-line principle.** — SURNAME
        - **Another principle.** — SURNAME · SURNAME
        - (3–5 total)

        ## Named moves
        - **Imperative move.** Short context.
        - (3–5 total)

        Output only the markdown, no commentary.
        """

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 800,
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
        req.timeoutInterval = 45
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let snippet = String(data: data, encoding: .utf8) ?? ""
            throw AnthropicError.http((resp as? HTTPURLResponse)?.statusCode ?? -1, snippet)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else {
            throw AnthropicError.decode("malformed root")
        }
        let text = content.compactMap { $0["text"] as? String }.joined()
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AnthropicError.decode("empty text")
        }
        return text
    }
}
