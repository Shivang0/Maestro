import Foundation

/// Resolves on-disk locations under ~/CanonBrain/. Creates folders on demand.
enum CanonBrain {
    static let root: URL = {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("CanonBrain", isDirectory: true)
    }()

    static let observations = root.appendingPathComponent("Observations", isDirectory: true)
    static let profile      = root.appendingPathComponent("Profile",      isDirectory: true)
    static let canon        = root.appendingPathComponent("Canon",        isDirectory: true)
    static let audit        = root.appendingPathComponent(".audit",       isDirectory: true)
    static let replay       = root.appendingPathComponent("replay.json")

    static func ensureDirectories() {
        let fm = FileManager.default
        for dir in [root, observations, profile, canon, audit] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    static func canonFile(for domain: Domain) -> URL {
        switch domain {
        case .shopping: return canon.appendingPathComponent("shopping.md")
        case .comms:    return canon.appendingPathComponent("comms.md")
        case .calendar: return canon.appendingPathComponent("calendar.md")
        case .other:    return canon.appendingPathComponent("general.md")
        }
    }

    static var generalCanonFile: URL { canon.appendingPathComponent("general.md") }

    static var personaFile: URL { profile.appendingPathComponent("persona.md") }
}
