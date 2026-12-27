import AidesCore
import Foundation

/// Private, bounded arguments taken from the direct objects of a user's
/// imperatives. This describes neither the folder grant nor disk identities.
struct ProjectEditDirective: Codable, Sendable, Equatable {
    struct Change: Codable, Sendable, Equatable {
        let kind: ProjectEditKind
        let name: String
        var destination: String?
    }

    /// A role only permits discovery of existing files. Neither a model nor
    /// a file can choose a new pathname on the strength of a role.
    enum Role: String, Codable, Sendable {
        case template, reportTemplate, tests, readme, chart, export, weekly

        var directories: [String] {
            switch self {
            case .template, .reportTemplate: ["templates", "template"]
            case .tests: ["tests", "test"]
            default: []
            }
        }

        func matches(_ relative: String) -> Bool {
            let parts = relative.lowercased().split(separator: "/", omittingEmptySubsequences: false)
            guard let leaf = parts.last,
                  parts.count == 1 || (parts.count == 2 && directories.contains(String(parts[0]))) else {
                return false
            }
            let name = String(leaf)
            switch self {
            case .template, .reportTemplate:
                let report = name.hasPrefix("report.") || name.hasPrefix("weekly.") || name.hasPrefix("weekly_report.")
                return (self == .template || report) && (parts.count == 2 || name.hasPrefix("template.")) &&
                    name.range(of: #"\.(md|txt|html|jinja2?|tmpl|mustache)$"#, options: .regularExpression) != nil
            case .tests:
                // A suffix such as "latest.py" or "contest.py" does not
                // make a production file a test.
                guard let original = relative.split(separator: "/").last else { return false }
                return original.range(of: #"^(test_.+|.+[._-](?:tests?|spec)|.+Tests?)\.(swift|py|js|ts|rb|go|rs|java)$"#,
                                      options: .regularExpression) != nil
            case .readme: return ["readme", "readme.md", "readme.txt", "readme.rst"].contains(name)
            case .chart, .export, .weekly:
                let stems: [String] = self == .weekly ? ["weekly", "weekly_report"] : [rawValue, rawValue + "s"]
                let file = name.split(separator: ".", omittingEmptySubsequences: false)
                return file.count == 2 && stems.contains(String(file[0])) &&
                    ["py", "swift", "js", "ts", "rb", "go", "rs", "java"].contains(file[1])
            }
        }
    }

    struct Discovery: Codable, Sendable, Equatable {
        let role: Role
        let directory: String

        func contains(_ path: String) -> Bool {
            let prefix = directory.isEmpty ? "" : directory + "/"
            if path.hasSuffix("/") && prefix.hasPrefix(path) { return true }
            guard path.hasPrefix(prefix) else { return false }
            let relative = String(path.dropFirst(prefix.count))
            if path.hasSuffix("/") { return role.directories.contains(String(relative.dropLast()).lowercased()) }
            return role.matches(relative)
        }
    }

    /// Only an explicit, independent folder request can carry this scope.
    var directoryPath: String?
    var changes: [Change] = []
    var discovery: [Discovery] = []
    var requiresReview = false
    var followsProposal = false
    var paths: [String] { changes.flatMap { [$0.name, $0.destination].compactMap { $0 } } }

    func covers(_ candidates: [String]) -> Bool {
        let files = candidates.filter { !$0.hasSuffix("/") }
        return paths.allSatisfy(files.contains) && discovery.allSatisfy { role in
            let count = files.filter { role.contains($0) }.count
            switch role.role {
            case .template, .tests: return count > 0
            default: return count == 1
            }
        }
    }

    func includes(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let inScope = paths.contains { $0 == path || (path.hasSuffix("/") && $0.hasPrefix(path)) }
            || discovery.contains { $0.contains(path) }
        guard inScope else { return false }
        // Do not disclose a protected name during either local or remote
        // discovery, even if a broad role such as "tests" would match it.
        let name = path.hasSuffix("/") ? String(path.dropLast()) : path
        return ProjectEditRiskPolicy.target(name) != .blocked
    }

    func allows(_ kind: ProjectEditKind, path: String, destination: String? = nil) -> Bool {
        guard !path.hasSuffix("/"), includes(path),
              destination.map(ProjectEditRiskPolicy.target) != .blocked else { return false }
        if paths.contains(path) {
            return changes.contains { $0.kind == kind && $0.name == path && $0.destination == destination }
        }
        return kind == .modify && destination == nil && discovery.contains { $0.contains(path) }
    }
}
