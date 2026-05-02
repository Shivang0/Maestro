import Foundation

struct RetrievedContext {
    let personaFacts: [String]   // top-3
    let canonChunks: [String]    // top-2
    let canonRaw: String          // full canon block (≤800 tokens)
}

/// Reads on-disk persona + canon. Embeds and ranks at trigger time. Cached
/// embeddings for canon, recomputed on file mtime change.
@MainActor
final class RetrievalService {
    private struct CanonCache {
        let mtime: Date
        let chunks: [String]
        let vectors: [[Float]]
        let raw: String
    }

    private var canonCaches: [Domain: CanonCache] = [:]

    // F-3: lazy sqlite-vec hybrid store. Built on first hybridRetrieve() call,
    // then reused. Loading is idempotent (VecStore upsert keys on body hash).
    private var vecStore: VecStore?
    private var vecSeeded: Bool = false

    func retrieve(for event: TriggerEvent) -> RetrievedContext {
        let queryText = [event.windowTitle, event.url, event.ocrSnippet]
            .compactMap { $0 }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let queryVec = Embedding.shared.vector(for: queryText.isEmpty ? event.domain.rawValue : queryText)

        let persona = personaFacts(top: 3, queryVec: queryVec)
        let canon = canonChunks(domain: event.domain, top: 2, queryVec: queryVec)
        let raw = canonCaches[event.domain]?.raw ?? loadCanon(event.domain).raw
        return RetrievedContext(personaFacts: persona, canonChunks: canon, canonRaw: raw)
    }

    // MARK: - Persona

    private func personaFacts(top k: Int, queryVec: [Float]) -> [String] {
        let url = CanonBrain.personaFile
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let bullets = text.split(whereSeparator: { $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") }
            .map { String($0.dropFirst(2)) }
        guard !bullets.isEmpty else { return [] }
        let scored: [(String, Float)] = bullets.map { fact in
            let v = Embedding.shared.vector(for: fact)
            return (fact, Embedding.cosine(queryVec, v))
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(k).map { $0.0 }
    }

    // MARK: - Canon

    private func canonChunks(domain: Domain, top k: Int, queryVec: [Float]) -> [String] {
        let cache = loadCanon(domain)
        guard !cache.chunks.isEmpty else { return [] }
        var scored: [(String, Float)] = []
        for (chunk, vec) in zip(cache.chunks, cache.vectors) {
            scored.append((chunk, Embedding.cosine(queryVec, vec)))
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(k).map { $0.0 }
    }

    /// The full canon block for a domain (≤800 tokens), used in vision prompts.
    func fullCanon(for domain: Domain) -> String {
        loadCanon(domain).raw
    }

    /// All synthesized per-domain canon files that aren't one of the three
    /// first-class domains. Returned as `(domain, body)` pairs so the prompt
    /// assembler can inline them.
    func synthesizedCanons() -> [(domain: String, canon: String)] {
        let firstClass: Set<String> = ["shopping.md", "comms.md", "calendar.md", "general.md"]
        let dir = CanonBrain.canon
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        var results: [(String, String)] = []
        for url in entries where url.pathExtension == "md" && !firstClass.contains(url.lastPathComponent) {
            let domain = url.deletingPathExtension().lastPathComponent
            if let body = try? String(contentsOf: url, encoding: .utf8), !body.isEmpty {
                results.append((domain, body))
            }
        }
        return results
    }

    // MARK: - F-3 Hybrid retrieval (sqlite-vec + FTS5)

    /// SQLite-backed hybrid retrieval. Lazily seeds canon files + persona
    /// facts into a `VecStore` on first call. Returns top-5 hits. Operates in
    /// FTS5-only fallback mode if the sqlite-vec extension is not installed.
    func hybridRetrieve(query: String) -> [(body: String, kind: String)] {
        let store: VecStore
        if let s = vecStore {
            store = s
        } else {
            let s = VecStore()
            vecStore = s
            store = s
        }

        if !vecSeeded {
            seedVecStore(store)
            vecSeeded = true
        }

        let qVec = Embedding.shared.vector(for: query)
        // VecStore expects 512-dim. NLEmbedding usually returns 512 for English
        // sentence embeddings, but pad/truncate defensively to keep the schema
        // happy even if the model dim drifts.
        let padded = padOrTruncate(qVec, to: 512)
        let hits = store.hybridSearch(query: query, queryVector: padded, k: 5)
        return hits.map { ($0.body, $0.kind) }
    }

    private func seedVecStore(_ store: VecStore) {
        // Canon files (per-domain) — split into bullet/heading chunks like the
        // legacy in-memory path.
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(at: CanonBrain.canon, includingPropertiesForKeys: nil) {
            for url in entries where url.pathExtension == "md" {
                let domain = url.deletingPathExtension().lastPathComponent
                guard let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
                for chunk in chunkify(raw) {
                    let v = padOrTruncate(Embedding.shared.vector(for: chunk), to: 512)
                    store.upsert(kind: "canon", domain: domain, body: chunk, vector: v)
                }
            }
        }

        // Persona facts.
        if let text = try? String(contentsOf: CanonBrain.personaFile, encoding: .utf8) {
            let bullets = text.split(whereSeparator: { $0 == "\n" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("- ") }
                .map { String($0.dropFirst(2)) }
            for fact in bullets where !fact.isEmpty {
                let v = padOrTruncate(Embedding.shared.vector(for: fact), to: 512)
                store.upsert(kind: "persona", domain: nil, body: fact, vector: v)
            }
        }
    }

    private func chunkify(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") || $0.hasPrefix("**") || $0.hasPrefix("#") }
            .map { $0.replacingOccurrences(of: "- ", with: "") }
            .filter { !$0.isEmpty }
    }

    private func padOrTruncate(_ v: [Float], to dim: Int) -> [Float] {
        if v.count == dim { return v }
        if v.count > dim { return Array(v.prefix(dim)) }
        return v + [Float](repeating: 0, count: dim - v.count)
    }

    private func loadCanon(_ domain: Domain) -> CanonCache {
        let url = CanonBrain.canonFile(for: domain)
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
        if let cached = canonCaches[domain], cached.mtime == mtime {
            return cached
        }
        let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let chunks = raw
            .split(whereSeparator: { $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") || $0.hasPrefix("**") }
            .map { $0.replacingOccurrences(of: "- ", with: "") }
            .filter { !$0.isEmpty }
        let vectors = chunks.map { Embedding.shared.vector(for: $0) }
        let cache = CanonCache(mtime: mtime, chunks: chunks, vectors: vectors, raw: raw)
        canonCaches[domain] = cache
        return cache
    }
}
