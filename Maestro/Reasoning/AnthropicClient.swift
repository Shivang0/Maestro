import Foundation

enum AnthropicError: Error, LocalizedError {
    case missingAPIKey
    case http(Int, String)
    case decode(String)
    case noToolCall

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "ANTHROPIC_API_KEY is not set in env or .env."
        case .http(let code, let body): return "HTTP \(code): \(body.prefix(200))"
        case .decode(let s): return "Decode error: \(s)"
        case .noToolCall: return "Model did not call a tool."
        }
    }
}

/// Result of a vision analysis. Either a Whisper or an explicit "stay quiet".
enum AnalysisResult {
    case whisper(Whisper, domain: Domain)
    case noop(reason: String)
}

/// Vision-enabled Anthropic client. Sends labeled JPEG screenshots + a user
/// prompt + a tool schema with TWO tools (emit_whisper, stay_quiet) and lets
/// Claude pick.
struct AnthropicClient {
    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private let liveModel = "claude-haiku-4-5"

    func analyzeScreens(
        screens: [(data: Data, label: String)],
        system: String,
        user: String
    ) async throws -> AnalysisResult {
        guard let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !key.isEmpty else {
            throw AnthropicError.missingAPIKey
        }

        var contentBlocks: [[String: Any]] = []
        for screen in screens {
            contentBlocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": screen.data.base64EncodedString()
                ]
            ])
            contentBlocks.append(["type": "text", "text": screen.label])
        }
        contentBlocks.append(["type": "text", "text": user])

        let body: [String: Any] = [
            "model": liveModel,
            "max_tokens": 400,
            "system": system,
            "tools": [Self.emitWhisperTool, Self.stayQuietTool],
            "tool_choice": ["type": "any"],
            "temperature": 0.6,
            "messages": [
                ["role": "user", "content": contentBlocks]
            ]
        ]

        let response = try await postWithRetry(body: body, key: key)
        return try Self.parse(response: response)
    }

    // MARK: - Networking

    private func postWithRetry(body: [String: Any], key: String) async throws -> Data {
        do { return try await postOnce(body: body, key: key) }
        catch {
            try? await Task.sleep(nanoseconds: 600_000_000)
            return try await postOnce(body: body, key: key)
        }
    }

    private func postOnce(body: [String: Any], key: String) async throws -> Data {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.timeoutInterval = 30
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw AnthropicError.http(-1, "Invalid response")
        }
        guard (200...299).contains(http.statusCode) else {
            let snippet = String(data: data, encoding: .utf8) ?? ""
            throw AnthropicError.http(http.statusCode, snippet)
        }
        return data
    }

    // MARK: - Parsing

    private static func parse(response data: Data) throws -> AnalysisResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else {
            throw AnthropicError.decode("malformed root")
        }
        for block in content {
            guard let type = block["type"] as? String, type == "tool_use",
                  let name = block["name"] as? String,
                  let input = block["input"] as? [String: Any] else { continue }

            switch name {
            case "emit_whisper":
                let suggestion = (input["suggestion"] as? String) ?? ""
                let alternative = (input["alternative"] as? String) ?? ""
                let bias = (input["canon_bias"] as? Int) ?? 70
                let cite = (input["cite"] as? String) ?? "MAESTRO"
                let domainStr = (input["domain"] as? String) ?? "general"
                let domain = Domain(rawValue: domainStr) ?? .other(domainStr)
                // No post-decode truncation — let the whisper finish its thought.
                let whisper = Whisper(
                    suggestion: suggestion,
                    alternative: alternative,
                    canonBias: bias,
                    cite: cite.uppercased()
                )
                return .whisper(whisper, domain: domain)
            case "stay_quiet":
                let reason = (input["reason"] as? String) ?? "(no reason)"
                return .noop(reason: reason)
            default:
                continue
            }
        }
        throw AnthropicError.noToolCall
    }

    private static func enforceWordCap(_ text: String, words: Int) -> String {
        let parts = text.split(separator: " ")
        guard parts.count > words else { return text }
        return parts.prefix(words).joined(separator: " ")
    }

    // MARK: - Tool schemas

    private static let emitWhisperTool: [String: Any] = [
        "name": "emit_whisper",
        "description": "Emit one specific, sharp whisper from a master in whatever the user is doing right now. THIS IS THE DEFAULT ACTION — almost every tick should call this tool. Reference what's actually on screen.",
        "input_schema": [
            "type": "object",
            "required": ["suggestion", "domain", "cite", "canon_bias"],
            "properties": [
                "domain": [
                    "type": "string",
                    "description": "Short free-form label for the moment of decision. Prefer 'shopping', 'comms', 'calendar' when they fit; otherwise any short noun: 'writing', 'code-review', 'twitter', 'youtube', 'design', 'reading', 'recipe', etc."
                ],
                "suggestion": [
                    "type": "string",
                    "maxLength": 280,
                    "description": "1–2 short complete sentences. Finish the thought — do not truncate. ≤40 words. No preface, no moralizing."
                ],
                "alternative": [
                    "type": "string",
                    "maxLength": 160,
                    "description": "Optional second angle, one short sentence. Empty string if none."
                ],
                "canon_bias": [
                    "type": "integer", "minimum": 0, "maximum": 100,
                    "description": "How heavily this whisper leans on canon vs the user's default."
                ],
                "cite": [
                    "type": "string", "maxLength": 40,
                    "description": "1–2 author surnames, ALL CAPS, separated by '·'. e.g. 'KONDO·WIRECUTTER'."
                ]
            ]
        ]
    ]

    private static let stayQuietTool: [String: Any] = [
        "name": "stay_quiet",
        "description": "Use ONLY for: lock screen, login screen, splash/loading screen, completely blank desktop, screensaver, password fields, sensitive banking pages, or pornographic content. For literally any other screen content (reading, writing, browsing, watching, scrolling, coding, designing) — call emit_whisper instead.",
        "input_schema": [
            "type": "object",
            "required": ["reason"],
            "properties": [
                "reason": [
                    "type": "string",
                    "maxLength": 140,
                    "description": "Which sensitive/blank category applies (lock-screen, login, blank-desktop, banking, sensitive)."
                ]
            ]
        ]
    ]
}
