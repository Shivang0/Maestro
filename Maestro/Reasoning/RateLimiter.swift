import Foundation

/// In-memory rate limiter for Anthropic vision calls. Two rolling windows:
///   * success-per-hour (default cap 30)
///   * error-per-minute (default cap 2) — triggers exponential backoff.
///
/// The limiter is intentionally non-persistent: a relaunch resets state, which
/// is acceptable for a hackathon-grade safety net layered on top of `SpendTracker`.
@MainActor
final class RateLimiter {

    // MARK: - Tunables
    private let successWindow: TimeInterval = 3600       // 1 hour
    private let errorWindow:   TimeInterval = 60         // 1 minute
    private let successCap: Int = 30
    private let errorCap:   Int = 2
    private let backoffBase:  TimeInterval = 5           // seconds
    private let backoffCeiling: TimeInterval = 5 * 60    // 5 minutes

    // MARK: - State
    private var successTimestamps: [Date] = []
    private var errorTimestamps:   [Date] = []
    /// Monotonically increasing count of consecutive errors observed since the
    /// last call to `recordSuccess()`. Drives the exponential backoff curve.
    private var errorCount: Int = 0
    /// When set, no calls (even strict ones) should fire until this date.
    private var backoffUntil: Date? = nil

    // MARK: - Public API

    /// Record a successful API call. Resets the error backoff state.
    func recordSuccess() {
        let now = Date()
        prune(now: now)
        successTimestamps.append(now)
        errorCount = 0
        backoffUntil = nil
    }

    /// Record a failed API call. May trigger exponential backoff once the
    /// per-minute error cap is exceeded.
    func recordError() {
        let now = Date()
        prune(now: now)
        errorTimestamps.append(now)
        errorCount += 1

        if errorTimestamps.count > errorCap {
            // 2^errorCount * base, capped at ceiling.
            let raw = pow(2.0, Double(errorCount)) * backoffBase
            let hold = min(raw, backoffCeiling)
            backoffUntil = now.addingTimeInterval(hold)
            Logger.info("RateLimiter: error cap exceeded — backing off for \(Int(hold))s (errorCount=\(errorCount))")
        }
    }

    /// Returns true iff a call may fire right now.
    /// - Parameter strict: when true, the caller represents a hard transition
    ///   (window switch, hotkey press) that should be allowed to bypass the
    ///   success-per-hour soft cap. Strict callers are still blocked by an
    ///   active error backoff.
    func canFire(strict: Bool) -> Bool {
        let now = Date()
        prune(now: now)

        if let until = backoffUntil, now < until {
            // Hard block during backoff — even strict callers wait.
            return false
        }

        if successTimestamps.count >= successCap {
            if !strict {
                Logger.info("RateLimiter: success cap exceeded (\(successTimestamps.count)/\(successCap)/hr) — non-strict call denied")
                return false
            }
            // Strict transition allowed even past the soft cap.
        }
        return true
    }

    /// Seconds remaining until the active backoff lifts. Zero if not in backoff.
    func backoffRemaining() -> TimeInterval {
        guard let until = backoffUntil else { return 0 }
        let remaining = until.timeIntervalSinceNow
        return remaining > 0 ? remaining : 0
    }

    // MARK: - Window maintenance

    private func prune(now: Date) {
        let successCutoff = now.addingTimeInterval(-successWindow)
        let errorCutoff   = now.addingTimeInterval(-errorWindow)
        successTimestamps.removeAll { $0 < successCutoff }
        errorTimestamps.removeAll   { $0 < errorCutoff }
        // Clear stale backoff once expired.
        if let until = backoffUntil, now >= until {
            backoffUntil = nil
        }
    }
}
