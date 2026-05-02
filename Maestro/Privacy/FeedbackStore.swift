import Foundation

/// Reads `~/CanonBrain/.audit/feedback.jsonl` and surfaces recently-disliked
/// domains so the prompt assembler can ask Claude not to repeat the same
/// angle. Closes the 👎 → next-tick feedback loop.
struct FeedbackStore {
    private let path: URL = CanonBrain.audit.appendingPathComponent("feedback.jsonl")

    /// Returns domains where the user pressed 👎 within the given window.
    /// Repeats are deduplicated; ordered by recency (most-recent first).
    func recentlyDownvotedDomains(within seconds: TimeInterval = 30 * 60) -> [String] {
        guard let text = try? String(contentsOf: path, encoding: .utf8), !text.isEmpty else {
            return []
        }
        let cutoff = Date().addingTimeInterval(-seconds)
        let isoFormatter = ISO8601DateFormatter()
        var seen = Set<String>()
        var ordered: [String] = []
        for line in text.split(separator: "\n").reversed() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let vote = obj["vote"] as? Int, vote < 0,
                  let domain = obj["domain"] as? String, !domain.isEmpty,
                  let tsString = obj["ts"] as? String,
                  let ts = isoFormatter.date(from: tsString),
                  ts >= cutoff else { continue }
            if seen.insert(domain).inserted {
                ordered.append(domain)
            }
        }
        return ordered
    }

    /// Returns whisper texts the user pressed 👎 on within the window — used
    /// so the prompt can tell Claude "don't say things like X again."
    func recentlyDownvotedWhispers(within seconds: TimeInterval = 30 * 60, max: Int = 5) -> [String] {
        guard let text = try? String(contentsOf: path, encoding: .utf8), !text.isEmpty else {
            return []
        }
        let cutoff = Date().addingTimeInterval(-seconds)
        let isoFormatter = ISO8601DateFormatter()
        var out: [String] = []
        for line in text.split(separator: "\n").reversed() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let vote = obj["vote"] as? Int, vote < 0,
                  let whisper = obj["whisper"] as? String, !whisper.isEmpty,
                  let tsString = obj["ts"] as? String,
                  let ts = isoFormatter.date(from: tsString),
                  ts >= cutoff else { continue }
            out.append(whisper)
            if out.count >= max { break }
        }
        return out
    }
}
