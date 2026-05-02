// Standalone smoke test: exercises ObsidianSink with three canned whispers
// and prints the resulting file paths. Run via:
//   xcrun swift Scripts/obsidian-smoke.swift
import Foundation

// --- Inlined minimal copies of the Maestro types we need ---

enum Domain: String {
    case shopping, comms, calendar
    var displayName: String {
        switch self {
        case .shopping: return "Shopping"
        case .comms: return "Communications"
        case .calendar: return "Calendar"
        }
    }
}

struct TriggerEvent {
    let domain: Domain
    let appName: String
    let url: String?
    let windowTitle: String?
    let ocrSnippet: String
}

struct Whisper: Codable {
    let suggestion: String
    let alternative: String
    let canonBias: Int
    let cite: String
    enum CodingKeys: String, CodingKey {
        case suggestion, alternative
        case canonBias = "canon_bias"
        case cite
    }
}

// --- Minimal ObsidianSink (mirrors Maestro/Privacy/ObsidianSink.swift) ---

func resolveVault() -> URL? {
    let cfg = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/obsidian/obsidian.json")
    guard let data = try? Data(contentsOf: cfg),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let vaults = json["vaults"] as? [String: [String: Any]] else { return nil }
    let candidates = vaults.values.compactMap { dict -> (URL, TimeInterval)? in
        guard let path = dict["path"] as? String else { return nil }
        let ts = (dict["ts"] as? TimeInterval) ?? 0
        return (URL(fileURLWithPath: path), ts)
    }
    if let icloud = candidates.first(where: { $0.0.path.contains("iCloud~md~obsidian") }) {
        return icloud.0
    }
    return candidates.max(by: { $0.1 < $1.1 })?.0
}

func writeWhisper(_ whisper: Whisper, event: TriggerEvent, persona: [String], canonChunks: [String], in vault: URL) {
    let folder = vault.appendingPathComponent("Maestro", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let stampDF = DateFormatter()
    stampDF.dateFormat = "yyyy-MM-dd-HHmmss"
    let humanDF = DateFormatter()
    humanDF.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let dayDF = DateFormatter()
    dayDF.dateFormat = "yyyy-MM-dd"
    let now = Date()
    let slug = "\(stampDF.string(from: now))-\(event.domain.rawValue).md"
    let url = folder.appendingPathComponent(slug)

    let authors = whisper.cite.split(whereSeparator: { $0 == "·" }).map { $0.trimmingCharacters(in: .whitespaces) }
    let authorWikilinks = authors.map { "[[\($0)]]" }.joined(separator: " · ")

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

    Smoke-test capture for [[Shivang]] in [[\(event.appName)]]. Synthetic — fired
    by Scripts/obsidian-smoke.swift to validate the Maestro → Obsidian pipeline.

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
    \(persona.map { "- \($0)" }.joined(separator: "\n"))

    ## Canon chunks
    \(canonChunks.map { "- \($0)" }.joined(separator: "\n"))

    ## Raw OCR (post-scrub, ≤500 chars)

    ```
    \(event.ocrSnippet)
    ```
    """
    try? body.write(to: url, atomically: true, encoding: .utf8)
    print("✓ \(url.path)")

    // Daily journal
    let dailyDir = vault.appendingPathComponent("Daily", isDirectory: true)
    try? FileManager.default.createDirectory(at: dailyDir, withIntermediateDirectories: true)
    let dailyURL = dailyDir.appendingPathComponent("\(dayDF.string(from: now)).md")
    if !FileManager.default.fileExists(atPath: dailyURL.path) {
        let header = """
        ---
        type: daily
        date: \(dayDF.string(from: now))
        tags: [daily]
        ai-first: true
        ---

        ## For future Claude

        Daily note for \(dayDF.string(from: now)). Maestro whispers append below.

        ## Maestro whispers

        """
        try? header.write(to: dailyURL, atomically: true, encoding: .utf8)
    }
    var dc = (try? String(contentsOf: dailyURL, encoding: .utf8)) ?? ""
    let line = "- **\(humanDF.string(from: now))** · `\(event.domain.rawValue)` · _\(whisper.suggestion)_ — `\(whisper.cite)` → [[Maestro/\(slug.replacingOccurrences(of: ".md", with: ""))]]\n"
    dc.append(line)
    try? dc.write(to: dailyURL, atomically: true, encoding: .utf8)
    print("✓ \(dailyURL.path)")
}

// --- Run ---

guard let vault = resolveVault() else {
    print("✗ No Obsidian vault resolved. Check ~/Library/Application Support/obsidian/obsidian.json")
    exit(1)
}
print("✓ Vault: \(vault.path)\n")

let whispers: [(Whisper, TriggerEvent, [String], [String])] = [
    (
        Whisper(
            suggestion: "You returned a Stanley 40oz on March 14 — 'lid leaks.' Wirecutter's pick is the Hydro Flask 32oz Wide Mouth, $33. Skip this.",
            alternative: "Or: 30-day list. Revisit on May 31.",
            canonBias: 70,
            cite: "WIRECUTTER · KONDO"
        ),
        TriggerEvent(
            domain: .shopping,
            appName: "Google Chrome",
            url: "https://www.amazon.com/dp/B0CXYZSTANLEY",
            windowTitle: "Stanley 40oz Tumbler — Amazon.com",
            ocrSnippet: "Add to Cart · $45.00 · In Stock · Stanley Quencher H2.0 FlowState Tumbler, 40 oz"
        ),
        [
            "Returned a Stanley 40oz tumbler on 2026-03-14 with the note 'lid leaks'.",
            "Owns at least 6 reusable water bottles or insulated tumblers.",
            "Default purchase trigger: Amazon recommendation, not pre-decision.",
        ],
        [
            "Buy it for life or don't buy it. Cheap thrice is the most expensive option.",
            "The 30-day list. Add it to a list with the date. If you still want it on day 30, buy it.",
        ]
    ),
    (
        Whisper(
            suggestion: "Cut 'just,' 'sorry to bother,' 'no worries if not.' Open with the ask: 'Can you send the doc by Friday 5pm?'",
            alternative: "Or: deadline + an out — 'If not, I'll move ahead with X.'",
            canonBias: 75,
            cite: "STONE·PATTON·HEEN"
        ),
        TriggerEvent(
            domain: .comms,
            appName: "Google Chrome",
            url: "https://mail.google.com/mail/u/0/#inbox?compose=new",
            windowTitle: "Compose: Re: Q2 doc — Gmail",
            ocrSnippet: "Hi Sarah, just wanted to check in — sorry to bother you, but I think maybe we could chat about the Q2 doc? No worries if not."
        ),
        [
            "Drafts apologetic emails — opens 4 of 5 messages with 'just wanted to' or 'sorry to bother'.",
            "Replies fastest to messages that include a deadline.",
            "High-status colleagues read replies in the first 2 sentences only.",
        ],
        [
            "The ask is the gift. A clear ask respects the reader's time more than a soft preface.",
            "Apology preface ≠ politeness. 'Just,' 'sorry to bother,' 'no worries if not' leak status, not warmth.",
        ]
    ),
    (
        Whisper(
            suggestion: "Cap at 30, not 60. Reply: 'What decision are we making?' If no agenda by tomorrow, decline.",
            alternative: "Or: batch it against your 3pm block.",
            canonBias: 80,
            cite: "NEWPORT · FERRISS"
        ),
        TriggerEvent(
            domain: .calendar,
            appName: "Google Chrome",
            url: "https://calendar.google.com/calendar/u/0/r/eventedit",
            windowTitle: "New Event — Google Calendar",
            ocrSnippet: "Title: Sync · Time: 60 minutes · No agenda · 4 attendees"
        ),
        [
            "Default meeting length is 60 minutes; 38% of last month's accepted invites had no agenda attached.",
            "Works in 90-minute focus blocks in the morning.",
            "Meetings before 11am noticeably reduce afternoon shipping output.",
        ],
        [
            "A meeting is the most expensive way to make a decision.",
            "No agenda → no meeting. If the host can't write the decision in one sentence, it isn't a meeting.",
        ]
    ),
]

for (whisper, event, persona, canon) in whispers {
    writeWhisper(whisper, event: event, persona: persona, canonChunks: canon, in: vault)
    Thread.sleep(forTimeInterval: 1.05) // distinct timestamps
}

print("\nDone. Open Obsidian and look in Maestro/ and Daily/.")
