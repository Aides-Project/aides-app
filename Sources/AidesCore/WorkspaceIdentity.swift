import Foundation

/// A directory selector is a location, never the logical ID of a database.
package struct WorkspaceIdentity: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let path: String
    package let volume: Int32
    package let directory: UInt64
    package let database: UInt64
    package init(id: UUID, path: String, volume: Int32, directory: UInt64, database: UInt64) {
        self.id = id
        self.path = path
        self.volume = volume
        self.directory = directory
        self.database = database
    }

    package var proof: String {
        [id.uuidString,String(volume),String(directory),String(database)].joined(separator: ":")
    }
}
