import Foundation

/// Plays canned Whisper objects from ~/CanonBrain/replay.json (falls back to
/// the bundled Resources/replay.json). Round-robin. Used by ⌥⌘. for stage demo.
final class ReplayPlayer {
    private var whispers: [Whisper] = []
    private var cursor: Int = 0

    init() { reload() }

    func reload() {
        let userURL = CanonBrain.replay
        let bundleURL = Bundle.main.url(forResource: "replay", withExtension: "json")
        let url: URL? = FileManager.default.fileExists(atPath: userURL.path) ? userURL : bundleURL
        guard let url, let data = try? Data(contentsOf: url) else {
            Logger.info("ReplayPlayer: no replay.json found")
            return
        }
        do {
            self.whispers = try JSONDecoder().decode([Whisper].self, from: data)
            Logger.info("ReplayPlayer loaded \(whispers.count) canned whispers from \(url.path)")
        } catch {
            Logger.error("ReplayPlayer decode failed: \(error)")
        }
    }

    func next() -> Whisper? {
        guard !whispers.isEmpty else { return nil }
        defer { cursor = (cursor + 1) % whispers.count }
        return whispers[cursor]
    }
}
