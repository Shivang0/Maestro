import Foundation

/// A whisper domain. The three canon-backed ones are first-class enum cases
/// so retrieval has a path to a curated canon file. Anything else lands in
/// `.other("...")` and uses the general-taste canon. This lets Maestro
/// whisper on writing, code review, calendar invites, recipes, tweets,
/// reading habits, you-name-it — not just the original three.
enum Domain: Codable, Equatable, Hashable {
    case shopping
    case comms
    case calendar
    case other(String)

    var rawValue: String {
        switch self {
        case .shopping: return "shopping"
        case .comms:    return "comms"
        case .calendar: return "calendar"
        case .other(let s): return s.lowercased().replacingOccurrences(of: " ", with: "-")
        }
    }

    init?(rawValue: String) {
        switch rawValue.lowercased() {
        case "shopping": self = .shopping
        case "comms", "communications": self = .comms
        case "calendar", "scheduling": self = .calendar
        case "":      return nil
        default:      self = .other(rawValue)
        }
    }

    var displayName: String {
        switch self {
        case .shopping: return "Shopping"
        case .comms:    return "Communications"
        case .calendar: return "Calendar"
        case .other(let s): return s.capitalized
        }
    }

    /// True for the canon-backed domains; `.other` falls back to general taste.
    var hasCuratedCanon: Bool {
        switch self {
        case .shopping, .comms, .calendar: return true
        case .other: return false
        }
    }

    var debounceSeconds: TimeInterval {
        switch self {
        case .shopping: return 8
        case .comms:    return 12
        case .calendar: return 15
        case .other:    return 10
        }
    }

    // Codable
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(String.self)
        self = Domain(rawValue: raw) ?? .other("general")
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// A single firing of a trigger rule. Carries enough context for retrieval +
/// PII scrubbing + prompt assembly.
struct TriggerEvent {
    let id: UUID = UUID()
    let domain: Domain
    let timestamp: Date = Date()
    let appName: String
    let url: String?
    let windowTitle: String?
    let ocrSnippet: String
}

/// Output schema for the Anthropic emit_whisper tool call.
struct Whisper: Codable, Equatable {
    let suggestion: String
    let alternative: String
    let canonBias: Int
    let cite: String

    enum CodingKeys: String, CodingKey {
        case suggestion
        case alternative
        case canonBias = "canon_bias"
        case cite
    }

    init(suggestion: String, alternative: String, canonBias: Int, cite: String) {
        self.suggestion = suggestion
        self.alternative = alternative
        self.canonBias = canonBias
        self.cite = cite
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.suggestion  = try c.decode(String.self, forKey: .suggestion)
        self.alternative = (try? c.decodeIfPresent(String.self, forKey: .alternative)) ?? ""
        self.canonBias   = (try? c.decodeIfPresent(Int.self, forKey: .canonBias)) ?? 70
        self.cite        = (try? c.decodeIfPresent(String.self, forKey: .cite)) ?? "MAESTRO"
    }
}
