import Foundation
import AppKit

/// Append-only JSONL of every prompt we send to Anthropic.
struct AuditLog {
    private let url: URL = CanonBrain.audit.appendingPathComponent("prompts.jsonl")

    func append(domain: Domain, system: String, user: String, response: Whisper?) {
        CanonBrain.ensureDirectories()
        let entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "domain": domain.rawValue,
            "system": system,
            "user": user,
            "response": response.map {
                [
                    "suggestion": $0.suggestion,
                    "alternative": $0.alternative,
                    "canon_bias": $0.canonBias,
                    "cite": $0.cite,
                ] as [String: Any]
            } ?? NSNull(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: []) else { return }
        var line = data
        line.append(0x0A) // \n

        if !FileManager.default.fileExists(atPath: url.path) {
            try? line.write(to: url)
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        }
    }

    func appendNoop(system: String, user: String, reason: String) {
        CanonBrain.ensureDirectories()
        let entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "kind": "noop",
            "reason": reason,
            "system": system,
            "user": user,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: []) else { return }
        var line = data
        line.append(0x0A)
        if !FileManager.default.fileExists(atPath: url.path) { try? line.write(to: url); return }
        if let handle = try? FileHandle(forWritingTo: url) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        }
    }

    func revealInEditor() {
        CanonBrain.ensureDirectories()
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }
}
