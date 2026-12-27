import Foundation

/// A distinct capability. Rich message support, project checks and the ability
/// to read old proposals do not imply support for executing or reversing edits.
package enum ProjectEditProtocol {
    package static let header = "X-Aides-Project-Edit"
    package static let version = "1"
}

package enum ProjectEditMode: String, CaseIterable, Codable, Sendable {
    case readOnly, ask, direct
}

/// The native picker selects the root of the permitted subtree. Exclusions
/// are relative to that root and apply to both reads and writes.
package struct ProjectEditAccess: Codable, Equatable, Sendable {
    package let mode: ProjectEditMode
    package let recursive: Bool
    package let exclusions: [String]
    package let operations: [ProjectEditKind]

    package init(mode: ProjectEditMode, recursive: Bool, exclusions: [String] = [],
                 operations: [ProjectEditKind] = ProjectEditKind.allCases) {
        self.mode = mode
        self.recursive = recursive
        self.exclusions = exclusions
        self.operations = mode == .readOnly ? [] : operations
    }

    package func validate() throws {
        guard (mode == .readOnly) == operations.isEmpty, Set(operations).count == operations.count,
              exclusions.count <= 64, exclusions.reduce(0, { $0 + $1.utf8.count }) <= 4096,
              exclusions.allSatisfy(Self.isRelative),
              Set(exclusions.map(Self.fold)).count == exclusions.count else {
            throw ChatAttachmentFileError.invalidPath
        }
    }

    /// Directory and file identity still have to be verified at the executor.
    package func includes(_ path: String) -> Bool {
        guard recursive || !path.contains("/"), Self.isRelative(path) else { return false }
        let key = Self.fold(path)
        return !exclusions.contains { excluded in
            let prefix = Self.fold(excluded)
            return key == prefix || key.hasPrefix(prefix + "/")
        }
    }

    package func allows(_ kind: ProjectEditKind, path: String, destination: String? = nil) -> Bool {
        guard mode != .readOnly, operations.contains(kind), includes(path),
              (kind == .move) == (destination != nil) else { return false }
        return destination.map(includes) ?? true
    }

    private static func fold(_ path: String) -> String {
        path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    private static func isRelative(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count < 4096 else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.allSatisfy { part in
            let name = String(part)
            return (try? ComponentFilePin.validate(name)) != nil && Self.fold(name) != "check.sh" &&
                !name.unicodeScalars.contains { "⁄∕⧸⧵／＼﹨".unicodeScalars.contains($0) }
        }
    }
}

/// The paired-client projection contains a display leaf, never the absolute
/// path, directory identity, bookmark or the selector's native ticket.
package struct ProjectEditBinding: Codable, Equatable, Sendable {
    package static let currentVersion = 1
    package let version: Int
    package let revision: UUID
    package let target: UUID
    package let folder: String
    package let access: ProjectEditAccess

    package init(revision: UUID, target: UUID, folder: String, access: ProjectEditAccess) {
        version = Self.currentVersion
        self.revision = revision
        self.target = target
        self.folder = folder
        self.access = access
    }
}
