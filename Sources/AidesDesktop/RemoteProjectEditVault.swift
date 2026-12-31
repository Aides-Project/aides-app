import AidesCore
import Darwin
import Foundation
import Security

/// The picker is the only source of authority on a resource Mac. Workspace
/// jobs may narrow these rights, but never supply a root or a new bookmark.
actor RemoteProjectEditVault {
    struct Scope: Equatable, Sendable {
        let workspace, target: UUID
        let support: URL
        let protected: [String]
        var index: String { "aides.projectEdit.\(workspace).\(target)" }
        func account(_ id: UUID) -> String { index + "." + id.uuidString }
        var privatePaths: [String] { protected + [support.appending(path: "Aides Desktop").path] }

        /// Use the same workspace root for every project on this device, so
        /// concurrent jobs and recovery see the same private journal and lock.
        func directory() throws -> URL {
            try ChatAttachmentFiles.withDirectory(in: support) { parent in
                var info = stat()
                guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
                else { throw ServerError.invalidResponse }
                var path = support, chain = [Int32]()
                defer { for fd in chain { close(fd) } }
                for part in ["Aides Desktop", "Project Edits", workspace.uuidString, target.uuidString] {
                    let base = chain.last ?? parent
                    if mkdirat(base, part, 0o700) == 0 {
                        guard fsync(base) == 0 else { throw ServerError.invalidResponse }
                    } else if errno != EEXIST { throw ServerError.invalidResponse }
                    let fd = openat(base, part, O_CLOEXEC | O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    guard fd >= 0 else { throw ServerError.invalidResponse }
                    chain.append(fd)
                    var item = stat()
                    guard fstat(fd, &item) == 0, item.st_uid == info.st_uid, item.st_dev == info.st_dev,
                          item.st_mode & (chain.count == 1 ? 0o022 : 0o077) == 0
                    else { throw ServerError.invalidResponse }
                    path.append(component: part, directoryHint: .isDirectory)
                }
                return path
            }
        }
    }

    struct Inventory: Sendable {
        fileprivate let scope: Scope
        let known, available: [UUID]
    }

    struct Lease: Sendable {
        let request: RemoteEditDiskRequest
        fileprivate let scopeURL: URL?
        func close() { scopeURL?.stopAccessingSecurityScopedResource() }
    }

    private struct Record: Codable {
        let workspace, target, area, project, selection: UUID
        let root: ComponentFilePin
        let identity: AppleFileIdentity
        let access: ProjectEditAccess
        let scoped: Bool
        let bookmark: Data

        // macOS bookmarks may expand /var and /tmp to /private/... .
        // Recognize only the same system aliases as withDirectory, never
        // resolve a user-supplied link or follow a moved bookmark.
        private func physicalPath(_ url: URL) -> String {
            let path = url.path
            if ["/var/", "/tmp/", "/etc/"].contains(where: path.hasPrefix) { return "/private" + path }
            return path
        }

        func open(_ scope: Scope, selection: UUID) throws -> URL? {
            guard self.selection == selection, workspace == scope.workspace, target == scope.target
            else { throw ServerError.invalidResponse }
            var stale = false
            var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            if scoped { options.insert(.withSecurityScope) }
            let url = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil,
                              bookmarkDataIsStale: &stale)
            guard !stale, physicalPath(url).utf8.elementsEqual(physicalPath(root.root).utf8),
                  !scoped || url.startAccessingSecurityScopedResource() else { throw ServerError.invalidResponse }
            do {
                let chain = try AppleFileChain(root: url, protected: scope.privatePaths)
                guard chain.identity == identity, identity.kind == .folder,
                      try ComponentFilePin.choose(root.root, directory: true) == root else {
                    throw ServerError.invalidResponse
                }
                return scoped ? url : nil
            } catch {
                if scoped { url.stopAccessingSecurityScopedResource() }
                throw error
            }
        }
    }

    static let shared: RemoteProjectEditVault = {
        let keys = LocalKeychain(service: "org.typogalaxy.aides.project-edit-roots")
        return RemoteProjectEditVault(read: { try keys.read(account: $0) },
            write: { try keys.save($0, account: $1) }, delete: { try keys.delete(account: $0) })
    }()

    private let read: @Sendable (String) throws -> Data?
    private let write: @Sendable (Data, String) throws -> Void
    private let delete: @Sendable (String) throws -> Void

    init(read: @escaping @Sendable (String) throws -> Data?,
         write: @escaping @Sendable (Data, String) throws -> Void,
         delete: @escaping @Sendable (String) throws -> Void) {
        self.read = read
        self.write = write
        self.delete = delete
    }

    private func index(_ scope: Scope) throws -> [UUID] {
        guard let data = try read(scope.index) else { return [] }
        return try JSONDecoder().decode([UUID].self, from: data)
    }

    private func record(_ scope: Scope, _ selection: UUID) throws -> Record {
        guard let data = try read(scope.account(selection)) else { throw ServerError.invalidResponse }
        return try JSONDecoder().decode(Record.self, from: data)
    }

    func save(_ url: URL, prompt: ResourcePrompt, expected: ComponentFilePin, scope: Scope) throws -> String {
        guard prompt.target == scope.target, prompt.row.text("purpose") == "projectEditFolder",
              let project = UUID(uuidString: prompt.row.text("project")),
              let area = UUID(uuidString: prompt.row.text("area")),
              url.pathComponents.count > 2, url.path.utf8.count < 4096,
              try ProjectRelativePath(url.lastPathComponent).components.count == 1,
              let task = SecTaskCreateFromSelf(nil) else { throw ServerError.invalidResponse }
        let access = try ProjectEditAccess.selection(prompt.row["access"])
        let chain = try AppleFileChain(root: url, protected: scope.privatePaths)
        guard chain.identity.kind == .folder else { throw ServerError.invalidResponse }
        let pin = try ComponentFilePin.choose(url, directory: true)
        guard pin == expected else { throw ServerError.invalidResponse }
        let scoped = SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
        var options = URL.BookmarkCreationOptions()
        if scoped {
            options.insert(.withSecurityScope)
            if access.mode == .readOnly { options.insert(.securityScopeAllowOnlyReadAccess) }
        }
        let record = Record(workspace: scope.workspace, target: scope.target, area: area, project: project,
                            selection: prompt.id, root: pin, identity: chain.identity, access: access,
                            scoped: scoped, bookmark: try url.bookmarkData(options: options))
        try record.open(scope, selection: prompt.id)?.stopAccessingSecurityScopedResource()
        _ = try scope.directory()
        try Task.checkCancellation()
        let known = try index(scope)
        guard known.count < 512, !known.contains(prompt.id) else { throw ServerError.invalidResponse }
        // Index first so an interruption can never orphan a usable secret.
        try write(JSONEncoder().encode(known + [prompt.id]), scope.index)
        do { try write(JSONEncoder().encode(record), scope.account(prompt.id)) }
        catch {
            try write(JSONEncoder().encode(known), scope.index)
            throw error
        }
        return url.lastPathComponent
    }

    func inventory(_ scope: Scope) throws -> Inventory {
        try Task.checkCancellation()
        let known = try index(scope)
        var available = [UUID]()
        for id in known {
            try Task.checkCancellation()
            do {
                try record(scope, id).open(scope, selection: id)?.stopAccessingSecurityScopedResource()
                available.append(id)
            } catch { continue } // Missing volume or stale bookmark, not evidence of revocation.
        }
        return Inventory(scope: scope, known: known, available: available)
    }

    func revoke(_ ids: [UUID], from snapshot: Inventory, scope: Scope) throws {
        try Task.checkCancellation()
        let revoked = Set(ids)
        guard scope == snapshot.scope, !revoked.isEmpty, revoked.isSubset(of: snapshot.known)
        else { throw ServerError.invalidResponse }
        let known = try index(scope)
        for id in known where revoked.contains(id) { try delete(scope.account(id)) }
        try write(JSONEncoder().encode(known.filter { !revoked.contains($0) }), scope.index)
    }

    func lease(_ job: RemoteEditJob, scope: Scope) throws -> Lease {
        guard job.workspace == scope.workspace, job.binding.target == scope.target,
              job.binding.version == ProjectEditBinding.currentVersion,
              try index(scope).contains(job.selection) else { throw ServerError.invalidResponse }
        let saved = try record(scope, job.selection)
        guard saved.area == job.area, saved.project == job.project,
              saved.root.root.lastPathComponent.utf8.elementsEqual(job.binding.folder.utf8),
              saved.access.permits(job.binding.access) else { throw ServerError.invalidResponse }
        let directory = try scope.directory()
        let url = try saved.open(scope, selection: job.selection)
        let request = RemoteEditDiskRequest(job: job, directory: directory, workspace: saved.workspace,
            area: saved.area, project: saved.project, target: saved.target, selection: saved.selection,
            root: saved.root, access: saved.access)
        return Lease(request: request, scopeURL: url)
    }
}
