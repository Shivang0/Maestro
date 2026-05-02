import Foundation

/// Reads .env from the working directory or app bundle parent at launch and
/// lifts entries into the process environment via setenv. Hackathon-grade.
enum DotEnv {
    static func loadIfPresent() {
        let candidates: [URL] = [
            URL(fileURLWithPath: ".env"),
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(".env"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("CanonBrain/.env"),
        ]
        for url in candidates {
            guard FileManager.default.fileExists(atPath: url.path),
                  let contents = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in contents.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                guard let eq = trimmed.firstIndex(of: "=") else { continue }
                let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                var value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\"") && value.hasSuffix("\"") {
                    value = String(value.dropFirst().dropLast())
                }
                setenv(key, value, 1)
            }
            Logger.info("Loaded env from \(url.path)")
            return
        }
        Logger.info("No .env found; relying on shell env.")
    }
}
