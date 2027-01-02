import AidesCore
import Darwin
import Foundation

/// A displayed cell is approved for one exact file version. Observe that inode,
/// never follow a replacement, and never read a cell from an event callback.
actor WorkbookObservation {
    static let shared = WorkbookObservation()

    private struct Key: Hashable {
        let store: ObjectIdentifier
        let connector: UUID
    }
    private struct Lease {
        let id: UUID
        let file: DispatchSourceFileSystemObject
        let folder: DispatchSourceFileSystemObject
        func cancel() {
            file.cancel()
            folder.cancel()
        }
    }
    private var leases = [Key: Lease]()

    func observe(_ pin: ComponentFilePin, connector: UUID, store: StateStore<ServerState>) throws {
        let key = Key(store: ObjectIdentifier(store), connector: connector)
        let id = UUID()
        guard let name = pin.name else { throw ComponentAdapterError.denied }
        let lease = try pin.withParent { parent -> Lease in
            let fd = openat(parent, name, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw ComponentAdapterError.denied }
            let directory = fcntl(parent, F_DUPFD_CLOEXEC, 0)
            guard directory >= 0 else {
                close(fd)
                throw ComponentAdapterError.denied
            }
            func watch(_ descriptor: Int32, _ mask: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject {
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                    eventMask: mask, queue: .global(qos: .userInitiated))
                source.setCancelHandler { close(descriptor) }
                source.setEventHandler { [weak store] in
                    guard let store else { return }
                    Task { await self.changed(key, id: id, pin: pin, store: store) }
                }
                source.activate()
                return source
            }
            return Lease(id: id, file: watch(fd, [.write, .extend, .attrib, .link, .rename, .delete, .revoke]),
                         folder: watch(directory, [.rename, .delete, .revoke, .attrib]))
        }
        // Install first, then verify again to close the read-to-watch race.
        do { try pin.withParent { _ in } }
        catch { lease.cancel(); throw error }
        leases.updateValue(lease, forKey: key)?.cancel()
        // The desktop's five-second fail-closed lease remains independent.
        // Bound descriptor lifetime even when a client vanishes mid-delivery.
        Task {
            try? await Task.sleep(for: .seconds(10))
            retire(key, id: id)
        }
    }

    private func retire(_ key: Key, id: UUID) {
        if leases[key]?.id == id { leases.removeValue(forKey: key)?.cancel() }
    }

    private func changed(_ key: Key, id: UUID, pin: ComponentFilePin, store: StateStore<ServerState>) async {
        guard leases[key]?.id == id, (try? pin.withParent { _ in true }) == nil else { return }
        retire(key, id: id)
        try? await store.update { state in
            guard let settings = state.components.settings[key.connector],
                  try HostFileSelection.grants(settings)["source"]?.pin == pin else {
                throw ComponentAdapterError.denied
            }
            state.context.widgetSignals[key.connector] = id
        }
    }
}
