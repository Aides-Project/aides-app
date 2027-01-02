import Foundation

/// Per-device invalidations carried by the existing workspace journal. These
/// stamps confer no access and contain no records, account names or tokens.
public struct ComponentPublication: Codable, Sendable, Equatable {
    package struct Source: Codable, Sendable, Equatable {
        package let access: String
        package let content: String
        package let calendar: Bool
        package let shareable: Bool
        package let timeZone: String?

        /// For sources with only an ephemeral native projection. Absence
        /// means this hint does not apply to the source.
        package let snapshotAvailable: Bool?

        package init(access: String, content: String, calendar: Bool, shareable: Bool, timeZone: String? = nil,
                     snapshotAvailable: Bool? = nil) {
            self.snapshotAvailable = snapshotAvailable
            self.access = access
            self.content = content
            self.calendar = calendar
            self.shareable = shareable
            self.timeZone = timeZone
        }
    }

    package let revision: Int
    package let widgetRevision: Int
    package let sources: [String: Source]

    package init(revision: Int, widgetRevision: Int, sources: [String: Source]) {
        self.revision = revision
        self.widgetRevision = widgetRevision
        self.sources = sources
    }
}
