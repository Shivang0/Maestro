import Foundation
import AppKit

/// Coarse health label for the daily Anthropic spend budget.
enum BudgetState: String {
    case healthy   // <80% of cap
    case warning   // 80–100% of cap
    case exceeded  // >100% of cap
}

/// Tracks Anthropic API spend by appending one JSONL row per call to
/// `~/CanonBrain/.audit/spend.jsonl`. Daily totals are computed by streaming
/// today's lines (cheap; the file rotates implicitly by date filtering).
///
/// Costs are encoded as approximations — keep them in sync with Anthropic's
/// public pricing page when models change.
@MainActor
final class SpendTracker {

    // MARK: - Pricing constants (USD, approximate — verify against Anthropic pricing page)
    // claude-haiku-4-5
    private static let haikuInputUSDPerMTok:  Double = 0.80   // $0.80 / 1M input tokens
    private static let haikuOutputUSDPerMTok: Double = 4.00   // $4.00 / 1M output tokens
    // Image cost: $1.20 per 1M "pixel-equivalent" units. We approximate
    // pixel-equivalents from raw image bytes (1 byte ≈ 1 pixel-equivalent),
    // which over-estimates slightly for compressed JPEGs (safe-side).
    private static let haikuImageUSDPerMUnit: Double = 1.20

    // claude-sonnet-4-6 (approx; not currently used for vision in Maestro,
    // but included so callers can switch models without changing this file).
    private static let sonnetInputUSDPerMTok:  Double = 3.00
    private static let sonnetOutputUSDPerMTok: Double = 15.00

    // MARK: - Defaults
    private static let dailyBudgetKey = "maestro.dailyBudgetUSD"
    private static let defaultDailyBudgetUSD: Double = 5.00

    // MARK: - Storage
    private let spendFile: URL = CanonBrain.audit.appendingPathComponent("spend.jsonl")
    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init() {
        CanonBrain.ensureDirectories()
    }

    // MARK: - Public API

    /// Record a single API call. Computes USD cost from the per-model rates and
    /// appends one JSONL line to `spend.jsonl`.
    func record(model: String, inputTokens: Int, outputTokens: Int, imageBytes: Int) {
        let usd = Self.cost(
            model: model,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            imageBytes: imageBytes
        )
        let ts = isoFormatter.string(from: Date())
        // Hand-roll the JSON to keep output stable and human-greppable.
        let line = #"{"ts":"\#(ts)","model":"\#(Self.jsonEscape(model))","in_tok":\#(inputTokens),"out_tok":\#(outputTokens),"img_bytes":\#(imageBytes),"usd":\#(Self.formatUSD(usd))}"# + "\n"
        append(line: line)
    }

    /// Sum of `usd` values for all rows whose `ts` falls on today's local date.
    func todaySpendUSD() -> Double {
        guard let data = try? Data(contentsOf: spendFile),
              let text = String(data: data, encoding: .utf8) else {
            return 0.0
        }
        let today = dayFormatter.string(from: Date())
        var total = 0.0
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let ts  = obj["ts"] as? String,
                  let usd = obj["usd"] as? Double else { continue }
            // Match by local-day prefix of the ISO timestamp (UTC stored, but
            // the day prefix comparison is approximate; close enough for a
            // daily budget that resets at local midnight).
            guard let date = isoFormatter.date(from: ts) else { continue }
            if dayFormatter.string(from: date) == today {
                total += usd
            }
        }
        return total
    }

    /// Configured daily cap (UserDefaults override or default $5.00).
    func dailyBudgetUSD() -> Double {
        let configured = UserDefaults.standard.double(forKey: Self.dailyBudgetKey)
        return configured > 0 ? configured : Self.defaultDailyBudgetUSD
    }

    /// Bucketed health relative to the daily cap.
    func budgetState() -> BudgetState {
        let cap = dailyBudgetUSD()
        guard cap > 0 else { return .exceeded }
        let ratio = todaySpendUSD() / cap
        switch ratio {
        case ..<0.80: return .healthy
        case 0.80...1.0: return .warning
        default:
            Logger.info("SpendTracker: daily budget exceeded (cap=$\(cap), spent=$\(todaySpendUSD()))")
            return .exceeded
        }
    }

    // MARK: - Cost model

    private static func cost(model: String, inputTokens: Int, outputTokens: Int, imageBytes: Int) -> Double {
        let m = model.lowercased()
        let inRate:  Double
        let outRate: Double
        let imgRate: Double
        if m.contains("sonnet") {
            inRate  = sonnetInputUSDPerMTok
            outRate = sonnetOutputUSDPerMTok
            // No published per-image rate distinct from haiku here; use haiku's
            // figure as a stand-in (vision pricing is roughly comparable).
            imgRate = haikuImageUSDPerMUnit
        } else {
            // Default: haiku (Maestro's vision live model).
            inRate  = haikuInputUSDPerMTok
            outRate = haikuOutputUSDPerMTok
            imgRate = haikuImageUSDPerMUnit
        }
        let perMillion = 1_000_000.0
        let inputCost  = Double(inputTokens)  / perMillion * inRate
        let outputCost = Double(outputTokens) / perMillion * outRate
        let imageCost  = Double(imageBytes)   / perMillion * imgRate
        return inputCost + outputCost + imageCost
    }

    // MARK: - File I/O

    private func append(line: String) {
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: spendFile.path) {
            try? data.write(to: spendFile, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: spendFile) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    // MARK: - Formatting helpers

    private static func formatUSD(_ v: Double) -> String {
        // Six decimal places — single-call costs can be tiny.
        return String(format: "%.6f", v)
    }

    private static func jsonEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for c in s {
            switch c {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:   out.append(c)
            }
        }
        return out
    }
}
