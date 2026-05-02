import Foundation

/// Partial whisper update streamed during SSE response.
/// Used for live UI updates as tokens arrive from Claude.
struct PartialWhisper {
    let suggestion: String
    let domain: String?
    let cite: String?
}

/// Streaming variant of `AnthropicClient`. Same public surface, but uses
/// SSE (`stream: true`) and yields incremental `PartialWhisper` updates as
/// `input_json_delta` events arrive — letting the UI render the bubble at
/// first-token latency (~600ms) instead of waiting for the full tool call.
struct StreamingAnthropicClient {
    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private let liveModel = "claude-haiku-4-5"

    func analyzeScreens(
        screens: [(data: Data, label: String)],
        system: String,
        user: String,
        onPartial: @MainActor (PartialWhisper) -> Void = { _ in }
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
            "stream": true,
            "messages": [
                ["role": "user", "content": contentBlocks]
            ]
        ]

        return try await streamWithRetry(body: body, key: key, onPartial: onPartial)
    }

    // MARK: - Networking

    private func streamWithRetry(
        body: [String: Any],
        key: String,
        onPartial: @MainActor (PartialWhisper) -> Void
    ) async throws -> AnalysisResult {
        do {
            return try await streamOnce(body: body, key: key, onPartial: onPartial)
        } catch let err as AnthropicError {
            // Only retry on `noToolCall` (model glitch). Config errors
            // (.missingAPIKey, .decode) and HTTP 4xx/5xx are NOT transient.
            switch err {
            case .noToolCall:
                try? await Task.sleep(nanoseconds: 600_000_000)
                return try await streamOnce(body: body, key: key, onPartial: onPartial)
            default:
                throw err
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Genuine transport error (URLError network etc.). Retry once.
            try? await Task.sleep(nanoseconds: 600_000_000)
            return try await streamOnce(body: body, key: key, onPartial: onPartial)
        }
    }

    private func streamOnce(
        body: [String: Any],
        key: String,
        onPartial: @MainActor (PartialWhisper) -> Void
    ) async throws -> AnalysisResult {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.timeoutInterval = 30
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw AnthropicError.http(-1, "Invalid response")
        }
        guard (200...299).contains(http.statusCode) else {
            // Drain a snippet for the error.
            var snippet = ""
            do {
                for try await line in bytes.lines {
                    snippet += line + "\n"
                    if snippet.count > 400 { break }
                }
            } catch { /* ignore */ }
            throw AnthropicError.http(http.statusCode, snippet)
        }

        // SSE parser state.
        var currentEvent: String = ""
        var currentToolName: String? = nil
        var accumulatedJSON: String = ""
        var lastPartialEmitted: String = ""
        var finalResult: AnalysisResult? = nil
        let streamStart = Date()
        var firstPartialLogged = false

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            // SSE protocol: events are terminated by a blank line. Reset
            // currentEvent at the boundary so a stray `data:` without a
            // preceding `event:` doesn't inherit stale state.
            if rawLine.isEmpty {
                currentEvent = ""
                continue
            }
            // Comment lines start with ":" per SSE spec — skip.
            if rawLine.hasPrefix(":") { continue }
            if rawLine.hasPrefix("event:") {
                currentEvent = rawLine.dropFirst("event:".count)
                    .trimmingCharacters(in: .whitespaces)
                continue
            }
            if rawLine.hasPrefix("data:") {
                let payload = String(
                    rawLine.dropFirst("data:".count)
                ).trimmingCharacters(in: .whitespaces)
                guard !payload.isEmpty else { continue }

                switch currentEvent {
                case "content_block_start":
                    if let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                       let block = obj["content_block"] as? [String: Any],
                       let type = block["type"] as? String, type == "tool_use",
                       let name = block["name"] as? String {
                        currentToolName = name
                        accumulatedJSON = ""
                        lastPartialEmitted = ""
                    }

                case "content_block_delta":
                    if let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                       let delta = obj["delta"] as? [String: Any],
                       let type = delta["type"] as? String, type == "input_json_delta",
                       let chunk = delta["partial_json"] as? String {
                        accumulatedJSON += chunk
                        if currentToolName == "emit_whisper" {
                            if let partial = Self.extractPartial(from: accumulatedJSON),
                               partial.suggestion != lastPartialEmitted,
                               !partial.suggestion.isEmpty {
                                lastPartialEmitted = partial.suggestion
                                if !firstPartialLogged {
                                    let ms = Int(Date().timeIntervalSince(streamStart) * 1000)
                                    Logger.info("SSE first partial after \(ms)ms")
                                    firstPartialLogged = true
                                }
                                await MainActor.run { onPartial(partial) }
                            }
                        }
                    }

                case "content_block_stop":
                    if let toolName = currentToolName {
                        if let result = Self.finalize(toolName: toolName, json: accumulatedJSON) {
                            finalResult = result
                        }
                    }
                    currentToolName = nil
                    accumulatedJSON = ""

                case "message_stop":
                    // End of stream.
                    break

                case "error":
                    let msg = payload
                    throw AnthropicError.http(-1, msg)

                default:
                    break
                }
            }
        }

        if let result = finalResult { return result }
        throw AnthropicError.noToolCall
    }

    // MARK: - Partial JSON extraction
    //
    // Best-effort regex over the partial tool input JSON. We don't try to
    // build a real partial-JSON parser; we just pick out the in-flight
    // string value of `"suggestion"`, `"domain"`, and `"cite"`. This is
    // good enough to drive a streaming UI bubble.
    //
    // The regex matches `"suggestion" : "..."` where the closing quote may
    // not yet exist; we capture everything up to the next unescaped quote
    // OR end of string.

    private static func extractPartial(from json: String) -> PartialWhisper? {
        let suggestion = extractStringField("suggestion", from: json) ?? ""
        let domain = extractStringField("domain", from: json)
        let cite = extractStringField("cite", from: json)
        if suggestion.isEmpty && domain == nil && cite == nil { return nil }
        return PartialWhisper(suggestion: suggestion, domain: domain, cite: cite)
    }

    /// Extract the (possibly incomplete) string value of a JSON field by name.
    /// Handles backslash-escaped quotes inside the value.
    private static func extractStringField(_ field: String, from json: String) -> String? {
        guard let keyRange = json.range(of: "\"\(field)\"") else { return nil }
        var idx = keyRange.upperBound
        // Skip whitespace and the colon.
        while idx < json.endIndex, json[idx].isWhitespace { idx = json.index(after: idx) }
        guard idx < json.endIndex, json[idx] == ":" else { return nil }
        idx = json.index(after: idx)
        while idx < json.endIndex, json[idx].isWhitespace { idx = json.index(after: idx) }
        guard idx < json.endIndex, json[idx] == "\"" else { return nil }
        idx = json.index(after: idx)

        // Walk characters, decoding minimal JSON escapes, stopping at the
        // next unescaped `"` or end of string.
        var out = ""
        while idx < json.endIndex {
            let c = json[idx]
            if c == "\\" {
                let next = json.index(after: idx)
                if next >= json.endIndex { break } // dangling escape — stop here
                let esc = json[next]
                switch esc {
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "/":  out.append("/")
                case "n":  out.append("\n")
                case "t":  out.append("\t")
                case "r":  out.append("\r")
                case "b":  out.append("\u{08}")
                case "f":  out.append("\u{0C}")
                case "u":
                    // \uXXXX — need 4 more chars; if not yet streamed, stop.
                    let after = json.index(after: next)
                    let end = json.index(after, offsetBy: 4, limitedBy: json.endIndex)
                    guard let endIdx = end else { break }
                    let hex = String(json[after..<endIdx])
                    if let scalar = UInt32(hex, radix: 16),
                       let uni = Unicode.Scalar(scalar) {
                        out.append(Character(uni))
                    }
                    idx = endIdx
                    continue
                default:
                    out.append(esc)
                }
                idx = json.index(after: next)
                continue
            }
            if c == "\"" {
                // Closing quote — done.
                return out
            }
            out.append(c)
            idx = json.index(after: idx)
        }
        // Stream not yet finished: return whatever we have.
        return out
    }

    // MARK: - Finalize tool input

    private static func finalize(toolName: String, json: String) -> AnalysisResult? {
        guard let data = json.data(using: .utf8),
              let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        switch toolName {
        case "emit_whisper":
            let suggestion = (input["suggestion"] as? String) ?? ""
            let alternative = (input["alternative"] as? String) ?? ""
            let bias = (input["canon_bias"] as? Int) ?? 70
            let cite = (input["cite"] as? String) ?? "MAESTRO"
            let domainStr = (input["domain"] as? String) ?? "general"
            let domain = Domain(rawValue: domainStr) ?? .other(domainStr)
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
            return nil
        }
    }

    // MARK: - Tool schemas (mirror AnthropicClient)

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
