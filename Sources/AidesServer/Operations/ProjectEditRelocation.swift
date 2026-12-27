import AidesCore
import Darwin
import Foundation

/// Called under the journal lease and file commit lock. The caller opens
/// storage from the durable reservation, rechecks the live decision and both
/// targets in validate(), then verifies the resulting inode and every byte.
enum ProjectEditRelocation {
    static func commit(item: ProjectEditItem, source: ProjectEditTarget, destination: ProjectEditTarget?,
                       grant: ProjectEditGrant, storage: Int32, slot: String,
                       validate: () throws -> Void) throws {
        guard grant.binding.access.allows(item.kind, path: item.name, destination: item.destination),
              source.path.value.utf8.elementsEqual(item.name.utf8),
              let pin = source.pin, let before = item.before, let digest = source.digest,
              pin.size == item.beforeBytes, before.utf8.count == pin.size,
              item.beforeDigest == digest, LocalImport.digest(Data(before.utf8)) == digest,
              slot == item.id.uuidString + ".txt" else { throw ComponentAdapterError.denied }

        func relocate(to parent: Int32, leaf: String) throws {
            try source.withParent(grant: grant) { from, old in
                try validate()
                // POSIX rename may succeed for read-only files. Require
                // permission on the object as well as on the two parents.
                let current = try FileSaveDisk.pinnedInfo(from, pin)
                guard current.st_uid == geteuid(), current.st_mode & 0o6000 == 0,
                      faccessat(from, old, W_OK, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw ComponentAdapterError.conflict
                }
                try ProjectEditExchange.commit(from: from, old: old, to: parent, new: leaf, swap: false)
            }
        }

        switch item.kind {
        case .move:
            guard let destination, let name = item.destination, let after = item.after,
                  destination.path.value.utf8.elementsEqual(name.utf8),
                  destination.path.key != source.path.key, destination.pin == nil, destination.digest == nil,
                  item.afterDigest == digest, item.afterBytes == pin.size, after.utf8.elementsEqual(before.utf8)
            else { throw ComponentAdapterError.denied }
            try destination.withParent(grant: grant) { parent, leaf in
                try relocate(to: parent, leaf: leaf)
            }
        case .delete:
            guard destination == nil, item.after == nil, item.afterDigest == nil, item.afterBytes == 0
            else { throw ComponentAdapterError.denied }
            try relocate(to: storage, leaf: slot)
        case .create, .modify:
            throw ComponentAdapterError.denied
        }
    }
}
