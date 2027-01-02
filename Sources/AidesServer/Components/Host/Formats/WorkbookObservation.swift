import AidesCore
import Darwin
import Foundation

/// A displayed cell is approved for one exact file version. Observe that inode,
/// never follow a replacement, and never read a cell from an event callback.
enum WorkbookObservation {
    /// Both sources are active before publication. Their cancel handlers are
    /// the sole owners of the descriptors and close them exactly once.
    private final class Lease: @unchecked Sendable {
        let file: DispatchSourceFileSystemObject
        let folder: DispatchSourceFileSystemObject

        init(file: DispatchSourceFileSystemObject, folder: DispatchSourceFileSystemObject) {
            self.file = file
            self.folder = folder
        }

        deinit {
            file.cancel()
            folder.cancel()
        }
    }

    static func observe(_ pin: ComponentFilePin, connector: ComponentBinding,
                        store: StateStore<ServerState>) async throws {
        let key = connector.id
        let initial = await store.snapshot()
        guard let settings = initial.components.settings[key],
              let host = initial.devices?.host,
              try WorkbookMetric.selected(connector, settings: settings, target: host).pin == pin,
              let name = pin.name else { throw ComponentAdapterError.denied }
        let prior = initial.context.widgetSignals[key]
        // This predicate is used on real commits. Inspect only the existing
        // grant and visibility, never the file, worksheet or a new catalog.
        @Sendable func current(_ state: ServerState) -> Bool {
            guard state.context.widgetSignals[key] == prior, state.devices?.host == host,
                  state.components.settings[key] == settings,
                  let live = state.bindings?.first(where: { $0.id == key }), live.enabled,
                  live.generation == connector.generation, live.version == connector.version else { return false }
            return state.bindings?.contains { page in
                page.kind == .widget && page.enabled && page.projects.isEmpty &&
                    state.components.settings[page.id]?["connector"] == .id(key) &&
                    state.components.widgetLayout?[page.id]?["hidden"] != .bool(true)
            } == true
        }
        guard current(initial) else { throw ComponentAdapterError.denied }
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
                    Task {
                        guard (try? pin.withParent { _ in true }) == nil else { return }
                        try? await store.update { state in
                            guard current(state) else { throw ComponentAdapterError.denied }
                            state.context.widgetSignals[key] = UUID()
                        }
                    }
                }
                source.activate()
                return source
            }
            return Lease(file: watch(fd, [.write, .extend, .attrib, .link, .rename, .delete, .revoke]),
                         folder: watch(directory, [.rename, .delete, .revoke, .attrib]))
        }
        // Close the read-to-watch race. The store owns at most one lease per
        // binding, including when three different sizes display the same cell.
        guard await store.retainObservation(key, while: { state in
            withExtendedLifetime(lease) { current(state) }
        }) else { throw ComponentAdapterError.denied }
        try pin.withParent { _ in }
    }
}
