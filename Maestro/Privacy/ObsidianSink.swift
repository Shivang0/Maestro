import Foundation

/// Mirrors every whisper into an Obsidian vault using the `obsidian-second-brain`
/// AI-first convention: rich frontmatter, [[wikilinks]] for every author/app/
/// domain, "## For future Claude" preamble, sources preserved, daily journal
/// rollup, and a per-domain MOC (Map of Content) note.
///
/// Vault resolution order:
///   1. MAESTRO_OBSIDIAN_VAULT env var (path)
///   2. ~/Library/Application Support/obsidian/obsidian.json (last-opened iCloud vault)
///   3. nil → no-op
struct ObsidianSink {
    let vault: URL?
    let folder: String = "Maestro"

    init() {
        self.vault = Self.resolveVault()
        if let vault {
            try? FileManager.default.createDirectory(
                at: vault.appendingPathComponent(folder, isDirectory: true),
                withIntermediateDirectories: true
            )
            ensureClaudeIndex(vaultRoot: vault)
        }
    }

    func writeWhisper(_ whisper: Whisper, event: TriggerEvent, persona: [String], canonChunks: [String]) {
        guard let vault else { return }
        let folderURL = vault.appendingPathComponent(folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let now = Date()
        let stampDF = DateFormatter()
        stampDF.dateFormat = "yyyy-MM-dd-HHmmss"
        let humanDF = DateFormatter()
        humanDF.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let dayDF = DateFormatter()
        dayDF.dateFormat = "yyyy-MM-dd"

        let slug = "\(stampDF.string(from: now))-\(event.domain.rawValue).md"
        let fileURL = folderURL.appendingPathComponent(slug)

        let authors = parseCiteAuthors(whisper.cite)
        let authorWikilinks = authors.isEmpty ? "[[MAESTRO]]" : authors.map { "[[\($0)]]" }.joined(separator: " · ")

        let personaBlock = persona.isEmpty
            ? "_(none retrieved)_"
            : persona.map { "- \($0)" }.joined(separator: "\n")
        let canonBlock = canonChunks.isEmpty
            ? "_(none retrieved)_"
            : canonChunks.map { "- \($0)" }.joined(separator: "\n")

        let body = """
        ---
        type: whisper
        date: \(humanDF.string(from: now))
        domain: \(event.domain.rawValue)
        app: \(event.appName)
        cite: \(whisper.cite)
        canon_bias: \(whisper.canonBias)
        tags: [maestro, whisper, \(event.domain.rawValue)]
        ai-first: true
        ---

        ## For future Claude

        This is a real moment-of-decision capture for [[Shivang]]. Maestro's trigger
        engine fired on a \(event.domain.rawValue) signal in \(event.appName). The
        whisper below was emitted by \(authorWikilinks) (canon authors). The persona
        facts that drove the retrieval are in `Persona` below — they are the model's
        view of [[Shivang]] *as of* \(humanDF.string(from: now)). Treat them as
        evidence, not ground truth.

        # \(authorWikilinks) — [[\(event.domain.displayName)]]

        > _\(whisper.suggestion)_

        \(whisper.alternative.isEmpty ? "" : "_Alternative:_ \(whisper.alternative)")

        ## Context

        - **App:** [[\(event.appName)]]
        - **URL:** \(event.url ?? "—")
        - **Window:** \(event.windowTitle ?? "—")
        - **Bias slider:** \(whisper.canonBias)/100
        - **Domain MOC:** [[Maestro/_MOC-\(event.domain.rawValue)]]

        ## Persona facts that drove this whisper
        \(personaBlock)

        ## Canon chunks
        \(canonBlock)

        ## Sources

        Canon for `\(event.domain.rawValue)` lives at
        `~/CanonBrain/Canon/\(event.domain.rawValue).md` on disk. Cite line in this
        whisper: `\(whisper.cite)`.

        ## Raw OCR (post-scrub, ≤500 chars)

        ```
        \(event.ocrSnippet.isEmpty ? "(none — replay or empty capture)" : String(event.ocrSnippet.prefix(500)))
        ```
        """

        try? body.write(to: fileURL, atomically: true, encoding: .utf8)

        appendDailyNote(in: vault, dayDF: dayDF, humanDF: humanDF, now: now,
                        whisper: whisper, event: event, fileSlug: slug)
        appendDomainMOC(in: folderURL, event: event, whisper: whisper, fileSlug: slug, now: now, humanDF: humanDF)
        Logger.info("Obsidian: wrote \(fileURL.path)")
    }

    // MARK: - Daily journal (top-level Daily/ folder, second-brain convention)

    private func appendDailyNote(in vault: URL, dayDF: DateFormatter, humanDF: DateFormatter,
                                 now: Date, whisper: Whisper, event: TriggerEvent, fileSlug: String) {
        let dailyDir = vault.appendingPathComponent("Daily", isDirectory: true)
        try? FileManager.default.createDirectory(at: dailyDir, withIntermediateDirectories: true)
        let day = dayDF.string(from: now)
        let dailyURL = dailyDir.appendingPathComponent("\(day).md")

        if !FileManager.default.fileExists(atPath: dailyURL.path) {
            let header = """
            ---
            type: daily
            date: \(day)
            tags: [daily]
            ai-first: true
            ---

            ## For future Claude

            Daily note for \(day). Maestro whispers will append below as they fire.

            ## Maestro whispers

            """
            try? header.write(to: dailyURL, atomically: true, encoding: .utf8)
        }

        var contents = (try? String(contentsOf: dailyURL, encoding: .utf8)) ?? ""
        if !contents.contains("## Maestro whispers") {
            contents.append("\n\n## Maestro whispers\n")
        }
        let line = "- **\(humanDF.string(from: now))** · `\(event.domain.rawValue)` · _\(whisper.suggestion)_ — `\(whisper.cite)` → [[Maestro/\(fileSlug.replacingOccurrences(of: ".md", with: ""))]]\n"
        contents.append(line)
        try? contents.write(to: dailyURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Per-domain MOC

    private func appendDomainMOC(in folderURL: URL, event: TriggerEvent, whisper: Whisper,
                                 fileSlug: String, now: Date, humanDF: DateFormatter) {
        let mocURL = folderURL.appendingPathComponent("_MOC-\(event.domain.rawValue).md")
        if !FileManager.default.fileExists(atPath: mocURL.path) {
            let header = """
            ---
            type: moc
            domain: \(event.domain.rawValue)
            tags: [moc, maestro, \(event.domain.rawValue)]
            ai-first: true
            ---

            ## For future Claude

            Map of Content for [[\(event.domain.displayName)]] whispers. New
            captures append at the bottom.

            # \(event.domain.displayName) — Map of Content

            """
            try? header.write(to: mocURL, atomically: true, encoding: .utf8)
        }
        var contents = (try? String(contentsOf: mocURL, encoding: .utf8)) ?? ""
        let stub = fileSlug.replacingOccurrences(of: ".md", with: "")
        contents.append("- **\(humanDF.string(from: now))** · _\(whisper.suggestion)_ — `\(whisper.cite)` → [[Maestro/\(stub)]]\n")
        try? contents.write(to: mocURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Future-Claude index

    private func ensureClaudeIndex(vaultRoot: URL) {
        let path = vaultRoot.appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("_CLAUDE.md")
        if FileManager.default.fileExists(atPath: path.path) { return }
        let body = """
        ---
        type: index
        tags: [maestro, index]
        ai-first: true
        ---

        ## For future Claude

        This folder (`Maestro/`) is the live capture stream from the Maestro macOS
        overlay. Every file here is a "whisper" — a moment-of-decision intervention
        emitted by the canon (Kondo, Newport, Wirecutter, Stone/Patton/Heen, etc.)
        about [[Shivang]]'s on-screen activity.

        ## How to read this folder

        - `YYYY-MM-DD-HHMMSS-<domain>.md` — one whisper per file. Frontmatter has
          `domain`, `app`, `cite`, `canon_bias`. The whisper itself is the
          blockquote.
        - `_MOC-shopping.md`, `_MOC-comms.md`, `_MOC-calendar.md` — domain MOCs.
          Treat these as the entry points when looking for patterns over time.
        - Daily rollups live in the vault's top-level `Daily/` folder under a
          `## Maestro whispers` heading.

        ## What the whispers reveal

        These are the *actual* moments of friction in [[Shivang]]'s day:
        impulse purchases, apologetic email drafts, 60-minute meetings without
        agendas. Read this folder to learn what the canon would do — and where
        the user's defaults diverge.

        ## Domains

        - [[Maestro/_MOC-shopping]]
        - [[Maestro/_MOC-comms]]
        - [[Maestro/_MOC-calendar]]
        """
        try? body.write(to: path, atomically: true, encoding: .utf8)
    }

    // MARK: - Helpers

    /// "STONE·PATTON·HEEN" → ["STONE", "PATTON", "HEEN"]
    private func parseCiteAuthors(_ cite: String) -> [String] {
        cite.replacingOccurrences(of: " ", with: "")
            .split(whereSeparator: { $0 == "·" || $0 == "•" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func resolveVault() -> URL? {
        if let envPath = ProcessInfo.processInfo.environment["MAESTRO_OBSIDIAN_VAULT"], !envPath.isEmpty {
            let url = URL(fileURLWithPath: NSString(string: envPath).expandingTildeInPath)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        let cfg = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/obsidian/obsidian.json")
        guard let data = try? Data(contentsOf: cfg),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vaults = json["vaults"] as? [String: [String: Any]] else { return nil }
        let candidates = vaults.values.compactMap { dict -> (URL, TimeInterval, Bool)? in
            guard let path = dict["path"] as? String else { return nil }
            let ts = (dict["ts"] as? TimeInterval) ?? 0
            let open = (dict["open"] as? Bool) ?? false
            return (URL(fileURLWithPath: path), ts, open)
        }
        if let icloud = candidates.first(where: { $0.0.path.contains("iCloud~md~obsidian") }) {
            return icloud.0
        }
        return candidates.max(by: { $0.1 < $1.1 })?.0
    }
}
