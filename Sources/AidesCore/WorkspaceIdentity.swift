import Foundation
import Darwin

/// A directory selector is a location, never the logical ID of a database.
package struct WorkspaceIdentity: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let path: String
    /// st_dev is a live mount identifier. It can change on the next boot.
    package let volume: Int32
    package let volumeUUID: UUID?
    package let directory: UInt64
    package let database: UInt64
    package init(id: UUID, path: String, volume: Int32, directory: UInt64, database: UInt64, volumeUUID: UUID? = nil) {
        self.id = id
        self.path = path
        self.volume = volume
        self.volumeUUID = volumeUUID
        self.directory = directory
        self.database = database
    }

    package var proof: String {
        var fields = [id.uuidString,String(volume),String(directory),String(database)]
        if let volumeUUID { fields.append(volumeUUID.uuidString) }
        return fields.joined(separator: ":")
    }

    /// Read from the pinned directory, without resolving its path a second time.
    /// Filesystems without a persistent UUID retain strict device-number checks.
    package static func persistentVolumeID(of descriptor: Int32) -> UUID? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_UUID)
        var result = (UInt32(0), uuid_t(0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))
        let size = MemoryLayout.size(ofValue: result)
        guard fgetattrlist(descriptor, &attributes, &result, size, 0) == 0,
              result.0 == size, withUnsafeBytes(of: result.1, { $0.contains { $0 != 0 } }) else { return nil }
        return UUID(uuid: result.1)
    }
}
