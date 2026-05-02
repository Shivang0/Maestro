import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#endif

/// SQLite-backed hybrid retrieval store.
///
/// Schema:
///   - `chunks`     : id, kind, domain, body, ts
///   - `chunks_fts` : FTS5 mirror of `chunks.body`
///   - `chunks_vec` : vec0 virtual table (only if sqlite-vec extension loaded)
///
/// Behaves gracefully if the `sqlite-vec` extension dylib is not installed:
/// FTS5 BM25 only, no vector search. With vec available we fuse FTS5 BM25
/// and vec0 KNN via reciprocal rank fusion (k=60).
@MainActor
final class VecStore {
    private static let SQLITE_TRANSIENT = unsafeBitCast(
        OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self
    )

    private var db: OpaquePointer?
    private(set) var vecAvailable: Bool = false
    private let dbURL: URL

    /// Opens the store at `~/CanonBrain/.vec/store.db`. Creates the directory
    /// if missing. Loads the sqlite-vec extension if a dylib is present at
    /// `/opt/homebrew/lib/vec0.dylib` or `~/CanonBrain/.vec/vec0.dylib`.
    init() {
        let dir = CanonBrain.root.appendingPathComponent(".vec", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dbURL = dir.appendingPathComponent("store.db")

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            dbURL.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        if rc != SQLITE_OK {
            Logger.error("VecStore: sqlite3_open_v2 failed rc=\(rc)")
            if let h = handle { sqlite3_close_v2(h) }
            self.db = nil
            return
        }
        self.db = handle

        loadVecExtension()
        createSchema()
    }

    deinit {
        if let db = db { sqlite3_close_v2(db) }
    }

    // MARK: - Extension loading

    // C function signatures for the optional load-extension symbols. macOS's
    // bundled libsqlite3 is built with SQLITE_OMIT_LOAD_EXTENSION, so we
    // resolve via dlsym at runtime — present only on a custom Homebrew sqlite.
    private typealias EnableLoadExtFn = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias LoadExtFn = @convention(c) (
        OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32

    private func loadVecExtension() {
        guard let db = db else { return }

        let candidates: [String] = [
            "/opt/homebrew/lib/vec0.dylib",
            CanonBrain.root.appendingPathComponent(".vec/vec0.dylib").path,
            "/opt/homebrew/lib/sqlite-vec.dylib",
            "/usr/local/lib/vec0.dylib",
        ]
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            Logger.info("VecStore: sqlite-vec extension not found — running in FTS5-only fallback mode")
            vecAvailable = false
            return
        }

        #if canImport(Darwin)
        // Resolve the load-extension symbols dynamically. macOS's stock
        // libsqlite3 typically omits these — if so, gracefully fall back.
        guard let enableSym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sqlite3_enable_load_extension"),
              let loadSym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sqlite3_load_extension") else {
            Logger.info("VecStore: system libsqlite3 lacks load-extension support — FTS5-only fallback")
            vecAvailable = false
            return
        }
        let enableFn = unsafeBitCast(enableSym, to: EnableLoadExtFn.self)
        let loadFn = unsafeBitCast(loadSym, to: LoadExtFn.self)

        let enableRc = enableFn(db, 1)
        if enableRc != SQLITE_OK {
            Logger.error("VecStore: enable_load_extension failed rc=\(enableRc) — FTS5-only fallback")
            vecAvailable = false
            return
        }

        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = path.withCString { pathPtr in
            loadFn(db, pathPtr, nil, &errMsg)
        }
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errMsg)
            Logger.error("VecStore: load_extension(\(path)) failed: \(msg) — FTS5-only fallback")
            vecAvailable = false
            return
        }
        vecAvailable = true
        Logger.info("VecStore: loaded sqlite-vec extension from \(path)")
        #else
        vecAvailable = false
        #endif
    }

    // MARK: - Schema

    private func createSchema() {
        let stmts: [String] = [
            """
            CREATE TABLE IF NOT EXISTS chunks (
                id INTEGER PRIMARY KEY,
                kind TEXT NOT NULL,
                domain TEXT,
                body TEXT NOT NULL,
                ts INTEGER NOT NULL,
                body_hash TEXT NOT NULL UNIQUE
            );
            """,
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
                body, content='chunks', content_rowid='id'
            );
            """,
            """
            CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
                INSERT INTO chunks_fts(rowid, body) VALUES (new.id, new.body);
            END;
            """,
            """
            CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
                INSERT INTO chunks_fts(chunks_fts, rowid, body) VALUES('delete', old.id, old.body);
            END;
            """,
            """
            CREATE TRIGGER IF NOT EXISTS chunks_au AFTER UPDATE ON chunks BEGIN
                INSERT INTO chunks_fts(chunks_fts, rowid, body) VALUES('delete', old.id, old.body);
                INSERT INTO chunks_fts(rowid, body) VALUES (new.id, new.body);
            END;
            """,
        ]
        for sql in stmts {
            exec(sql)
        }
        if vecAvailable {
            exec("CREATE VIRTUAL TABLE IF NOT EXISTS chunks_vec USING vec0(embedding float[512]);")
        }
    }

    // MARK: - Public API

    /// Insert a row keyed by SHA-256 of the body. Idempotent: re-inserting the
    /// same body is a no-op. Updates FTS automatically via trigger; vec table
    /// (if available) is upserted explicitly.
    func upsert(kind: String, domain: String?, body: String, vector: [Float]?) {
        guard let db = db else { return }
        guard !body.isEmpty else { return }
        let hash = sha256(body)

        // Check if we already have a row with this body hash.
        if let existingId = rowId(forBodyHash: hash) {
            // Idempotent: optionally refresh vector if vec is available.
            if vecAvailable, let v = vector {
                upsertVector(rowId: existingId, vector: v)
            }
            return
        }

        let sql = "INSERT INTO chunks (kind, domain, body, ts, body_hash) VALUES (?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        let prep = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        if prep != SQLITE_OK {
            Logger.error("VecStore.upsert prepare failed rc=\(prep): \(lastError())")
            sqlite3_finalize(stmt)
            return
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, kind, -1, Self.SQLITE_TRANSIENT)
        if let d = domain {
            sqlite3_bind_text(stmt, 2, d, -1, Self.SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        sqlite3_bind_text(stmt, 3, body, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 4, Int64(Date().timeIntervalSince1970))
        sqlite3_bind_text(stmt, 5, hash, -1, Self.SQLITE_TRANSIENT)

        let step = sqlite3_step(stmt)
        if step != SQLITE_DONE {
            Logger.error("VecStore.upsert step failed rc=\(step): \(lastError())")
            return
        }

        let newId = sqlite3_last_insert_rowid(db)
        if vecAvailable, let v = vector {
            upsertVector(rowId: newId, vector: v)
        }
    }

    /// Hybrid search. With vec available: vec KNN top-2k + FTS5 BM25 top-2k
    /// fused via RRF. Otherwise: FTS5 BM25 only.
    func hybridSearch(
        query: String,
        queryVector: [Float],
        k: Int = 5
    ) -> [(body: String, kind: String, domain: String?, score: Float)] {
        guard db != nil else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let ftsResults = ftsSearch(query: trimmed, limit: 2 * k)

        guard vecAvailable, !queryVector.isEmpty else {
            // FTS-only path: BM25 score is already a "lower-is-better" cost,
            // we negate so higher == better for the caller.
            return ftsResults.prefix(k).map { ($0.body, $0.kind, $0.domain, -$0.bm25) }
        }

        let vecResults = vecSearch(queryVector: queryVector, limit: 2 * k)
        return reciprocalRankFusion(fts: ftsResults, vec: vecResults, k: k)
    }

    // MARK: - Search internals

    private struct FTSHit {
        let id: Int64
        let body: String
        let kind: String
        let domain: String?
        let bm25: Float
    }

    private struct VecHit {
        let id: Int64
        let body: String
        let kind: String
        let domain: String?
        let distance: Float
    }

    private func ftsSearch(query: String, limit: Int) -> [FTSHit] {
        guard let db = db, !query.isEmpty else { return [] }
        // Sanitize: strip FTS5 operators by quoting tokens individually.
        let tokens = query
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { "\"\($0)\"" }
        guard !tokens.isEmpty else { return [] }
        let matchExpr = tokens.joined(separator: " OR ")

        let sql = """
        SELECT c.id, c.body, c.kind, c.domain, bm25(chunks_fts) AS rank
        FROM chunks_fts
        JOIN chunks c ON c.id = chunks_fts.rowid
        WHERE chunks_fts MATCH ?
        ORDER BY rank ASC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        let prep = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        if prep != SQLITE_OK {
            Logger.error("VecStore.fts prepare failed rc=\(prep): \(lastError())")
            sqlite3_finalize(stmt)
            return []
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, matchExpr, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var hits: [FTSHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let body = textColumn(stmt, 1) ?? ""
            let kind = textColumn(stmt, 2) ?? ""
            let domain = textColumn(stmt, 3)
            let rank = Float(sqlite3_column_double(stmt, 4))
            hits.append(FTSHit(id: id, body: body, kind: kind, domain: domain, bm25: rank))
        }
        return hits
    }

    private func vecSearch(queryVector: [Float], limit: Int) -> [VecHit] {
        guard let db = db, vecAvailable, !queryVector.isEmpty else { return [] }
        // sqlite-vec accepts vector parameters as raw float blobs.
        let sql = """
        SELECT c.id, c.body, c.kind, c.domain, v.distance
        FROM chunks_vec v
        JOIN chunks c ON c.id = v.rowid
        WHERE v.embedding MATCH ?
          AND k = ?
        ORDER BY v.distance ASC;
        """
        var stmt: OpaquePointer?
        let prep = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        if prep != SQLITE_OK {
            Logger.error("VecStore.vec prepare failed rc=\(prep): \(lastError())")
            sqlite3_finalize(stmt)
            return []
        }
        defer { sqlite3_finalize(stmt) }

        let bindRc = queryVector.withUnsafeBufferPointer { buf -> Int32 in
            let bytes = buf.count * MemoryLayout<Float>.size
            return sqlite3_bind_blob(stmt, 1, buf.baseAddress, Int32(bytes), Self.SQLITE_TRANSIENT)
        }
        if bindRc != SQLITE_OK {
            Logger.error("VecStore.vec bind blob failed rc=\(bindRc)")
            return []
        }
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var hits: [VecHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let body = textColumn(stmt, 1) ?? ""
            let kind = textColumn(stmt, 2) ?? ""
            let domain = textColumn(stmt, 3)
            let dist = Float(sqlite3_column_double(stmt, 4))
            hits.append(VecHit(id: id, body: body, kind: kind, domain: domain, distance: dist))
        }
        return hits
    }

    private func reciprocalRankFusion(
        fts: [FTSHit],
        vec: [VecHit],
        k: Int
    ) -> [(body: String, kind: String, domain: String?, score: Float)] {
        let rrfK: Float = 60
        var scores: [Int64: Float] = [:]
        var docs: [Int64: (body: String, kind: String, domain: String?)] = [:]

        for (idx, h) in fts.enumerated() {
            let rank = Float(idx + 1)
            scores[h.id, default: 0] += 1.0 / (rrfK + rank)
            docs[h.id] = (h.body, h.kind, h.domain)
        }
        for (idx, h) in vec.enumerated() {
            let rank = Float(idx + 1)
            scores[h.id, default: 0] += 1.0 / (rrfK + rank)
            if docs[h.id] == nil {
                docs[h.id] = (h.body, h.kind, h.domain)
            }
        }

        let sorted = scores.sorted { $0.value > $1.value }.prefix(k)
        return sorted.compactMap { entry in
            guard let d = docs[entry.key] else { return nil }
            return (d.body, d.kind, d.domain, entry.value)
        }
    }

    // MARK: - Vector upsert

    private func upsertVector(rowId: Int64, vector: [Float]) {
        guard let db = db, vecAvailable else { return }
        // Replace any existing row with this rowid.
        do {
            var del: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM chunks_vec WHERE rowid = ?;", -1, &del, nil) == SQLITE_OK {
                sqlite3_bind_int64(del, 1, rowId)
                _ = sqlite3_step(del)
            }
            sqlite3_finalize(del)
        }

        var stmt: OpaquePointer?
        let prep = sqlite3_prepare_v2(
            db,
            "INSERT INTO chunks_vec(rowid, embedding) VALUES (?, ?);",
            -1, &stmt, nil
        )
        if prep != SQLITE_OK {
            Logger.error("VecStore.upsertVector prepare failed rc=\(prep): \(lastError())")
            sqlite3_finalize(stmt)
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, rowId)

        let bindRc = vector.withUnsafeBufferPointer { buf -> Int32 in
            let bytes = buf.count * MemoryLayout<Float>.size
            return sqlite3_bind_blob(stmt, 2, buf.baseAddress, Int32(bytes), Self.SQLITE_TRANSIENT)
        }
        if bindRc != SQLITE_OK {
            Logger.error("VecStore.upsertVector bind blob failed rc=\(bindRc)")
            return
        }
        let step = sqlite3_step(stmt)
        if step != SQLITE_DONE {
            Logger.error("VecStore.upsertVector step failed rc=\(step): \(lastError())")
        }
    }

    private func rowId(forBodyHash hash: String) -> Int64? {
        guard let db = db else { return nil }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let prep = sqlite3_prepare_v2(db, "SELECT id FROM chunks WHERE body_hash = ? LIMIT 1;", -1, &stmt, nil)
        if prep != SQLITE_OK { return nil }
        sqlite3_bind_text(stmt, 1, hash, -1, Self.SQLITE_TRANSIENT)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int64(stmt, 0)
        }
        return nil
    }

    // MARK: - Helpers

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        guard let db = db else { return false }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errMsg)
            Logger.error("VecStore.exec failed rc=\(rc): \(msg) [sql=\(sql.prefix(80))…]")
            return false
        }
        return true
    }

    private func textColumn(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard let cstr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cstr)
    }

    private func lastError() -> String {
        guard let db = db, let cstr = sqlite3_errmsg(db) else { return "n/a" }
        return String(cString: cstr)
    }

    private func sha256(_ s: String) -> String {
        // FNV-1a 64-bit — sufficient for a content-addressed dedup key without
        // pulling in CryptoKit. Stable across runs.
        var hash: UInt64 = 1469598103934665603
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }
}
