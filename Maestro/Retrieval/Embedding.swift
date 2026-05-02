import Foundation
import NaturalLanguage

/// Apple NLEmbedding wrapper. On-device, free, deterministic.
final class Embedding {
    static let shared = Embedding()
    private let embedding: NLEmbedding?

    init() {
        // Sentence embedding model gives better semantic matches than word.
        self.embedding = NLEmbedding.sentenceEmbedding(for: .english)
    }

    /// Returns a unit-normalized vector. Falls back to a deterministic hash
    /// vector if NLEmbedding is unavailable on this OS.
    func vector(for text: String) -> [Float] {
        if let emb = embedding,
           let raw = emb.vector(for: text.lowercased()) {
            let v = raw.map { Float($0) }
            return Self.normalize(v)
        }
        return Self.hashVector(text, dim: 256)
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var dot: Float = 0
        for i in 0..<n { dot += a[i] * b[i] }
        return dot
    }

    private static func normalize(_ v: [Float]) -> [Float] {
        var sum: Float = 0
        for x in v { sum += x * x }
        let n = sqrtf(sum)
        guard n > 0 else { return v }
        return v.map { $0 / n }
    }

    private static func hashVector(_ text: String, dim: Int) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        for token in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
            var hash: UInt64 = 1469598103934665603
            for byte in token.utf8 { hash ^= UInt64(byte); hash &*= 1099511628211 }
            let idx = Int(hash % UInt64(dim))
            v[idx] += 1
        }
        return normalize(v)
    }
}
