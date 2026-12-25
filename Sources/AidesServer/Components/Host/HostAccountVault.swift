import AidesCore
import Darwin
import Foundation

/// Workspace-local, private files. A different namespace from legacy API keys.
/// The row publishes an immutable generation only after staging its secret.
/// Same-grant refresh replaces one whole file while serialized by StateStore.
struct HostAccountVault: Sendable {
    let host: Host

    private struct Envelope: Codable {
        let account: HostAccount
        let secret: HostAccountSecret
    }

    /// HTTP-only connectors predate scoped host accounts. New keys share
    /// private atomic storage without ever becoming typed or OAuth grants.
    private struct HTTPEnvelope: Codable {
        let row: CJ
        let access: String
    }

    /// Missing credential directories are equivalent to an absent file on
    /// removal only. Never swallow invalid ownership, permissions or links.
    private func directory(create: Bool = false, legacy: Bool = false) throws -> Int32? {
        var fd = open(host.directory.path,O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ComponentAdapterError.unavailable }
        for name in legacy ? ["credentials"] : ["credentials","host-accounts"] {
            if create { _ = mkdirat(fd,name,0o700) }
            let child = openat(fd,name,O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            let missing = child < 0 && errno == ENOENT
            close(fd)
            if !create && missing { return nil }
            var info = stat()
            guard child >= 0, fstat(child,&info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                if child >= 0 { close(child) }
                throw ComponentAdapterError.unavailable
            }
            fd = child
        }
        return fd
    }

    private func bytes(_ generation: UUID, legacy: Bool = false) throws -> Data {
        guard let dir = try directory(legacy:legacy) else { throw ComponentAdapterError.unavailable }
        defer { close(dir) }
        let fd = openat(dir,generation.uuidString,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ComponentAdapterError.unavailable }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0, (1...200_000).contains(info.st_size),
              let bytes = try? handle.read(upToCount:200_000), bytes.count == info.st_size
        else { throw ComponentAdapterError.unavailable }
        return bytes
    }

    func read(_ account: HostAccount) throws -> HostAccountSecret {
        guard let record = try? JSONDecoder().decode(Envelope.self,from:bytes(account.generation)),
              record.account == account else { throw ComponentAdapterError.unavailable }
        return record.secret
    }

    func httpKey(for id: UUID, in state: ServerState) throws -> String {
        try state.requireActiveConnection(id)
        guard let row = state.components.connections[id], row["id"]?.uuid == id, row["generation"] == nil,
              row["method"] == nil else { throw ComponentAdapterError.denied }
        try state.checkHTTPAccount(row)
        guard let generation = row["httpGeneration"]?.uuid else {
            // Only pre-upgrade records may use the legacy file namespace.
            guard row["httpGeneration"] == nil, row["owner"] == nil else { throw ComponentAdapterError.denied }
            guard let key = try String(data:bytes(id,legacy:true),encoding:.utf8), !key.isEmpty,
                  key.utf8.count <= 8192, !key.contains(where: \.isNewline)
            else { throw ComponentAdapterError.unavailable }
            return key
        }
        guard let envelope = try? JSONDecoder().decode(HTTPEnvelope.self,from:bytes(generation)),
              envelope.row == row else { throw ComponentAdapterError.unavailable }
        return envelope.access
    }

    func stageHTTP(_ access: String, row: CJ) throws {
        try write(HTTPEnvelope(row:row,access:access),generation:row.identifier("httpGeneration"),replacing:false)
    }

    func stage(_ secret: HostAccountSecret, for account: HostAccount) throws {
        try write(secret,for:account,replacing:false)
    }

    private func write(_ secret: HostAccountSecret, for account: HostAccount, replacing: Bool) throws {
        try write(Envelope(account:account,secret:secret),generation:account.generation,replacing:replacing)
    }

    private func write(_ record: some Encodable, generation: UUID, replacing: Bool) throws {
        guard let dir = try directory(create:true) else { throw ComponentAdapterError.unavailable }
        defer { close(dir) }
        let pending = UUID().uuidString + ".pending"
        let fd = openat(dir,pending,O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw ComponentAdapterError.unavailable }
        defer { close(fd); unlinkat(dir,pending,0) }
        let bytes = try JSONEncoder().encode(record)
        guard bytes.count <= 200_000, bytes.withUnsafeBytes({ Darwin.write(fd,$0.baseAddress,$0.count) }) == bytes.count,
              fsync(fd) == 0, renameatx_np(dir,pending,dir,generation.uuidString,replacing ? 0 : UInt32(RENAME_EXCL)) == 0
        else { throw ComponentAdapterError.unavailable }
    }

    /// Use after validating the OAuth provider reply (including exact subject
    /// and scopes). A stale refresh cannot resurrect a disconnected account.
    func replace(_ secret: HostAccountSecret, for account: HostAccount, expected: UUID,
                 store: StateStore<ServerState>,
                 validate: (@Sendable (ServerState) throws -> Void)? = nil) async throws {
        try await store.inspect { state,_ in
            try state.requireActiveConnection(account.id)
            try account.validateOwner(in:state)
            guard account.method == "oauth", state.components.connections[account.id] == (try CJ.encoding(account)),
                  try read(account).version == expected else { throw ComponentAdapterError.denied }
            try validate?(state)
            try write(secret,for:account,replacing:true)
        }
    }

    func remove(_ generation: UUID, legacy: Bool = false) throws {
        guard let dir = try directory(legacy:legacy) else { return }
        defer { close(dir) }
        guard unlinkat(dir,generation.uuidString,0) == 0 || errno == ENOENT else { throw ComponentAdapterError.unavailable }
    }

    /// Complete interrupted local cleanup without replaying any provider
    /// request. Keep failures visible and retryable after startup.
    func reconcile(_ store: StateStore<ServerState>) async throws {
        let snapshot = await store.snapshot()
        let queued = try snapshot.retirementReceipts().filter { !$0.pending.isEmpty }.map(\.id)
        // Even an idle workspace with no bound pages must run the commit
        // that redacts old disconnected JMAP subjects and retires copies.
        let legacyMail = snapshot.accounts.links.values.contains { link in
            guard let row = link.recovery?["row"], row["declaration"] == .string("fastmail"),
                  row["origin"] == .string(JMAPSession.origin), let subject = row["subject"]?.stringValue
            else { return false }
            return JMAPSession.validID(subject)
        }
        if !queued.isEmpty || legacyMail {
            try await store.update { state in
                for id in queued where state.accountRetirements?[id] != nil {
                    _ = try state.cleanRetirement(id, vault:self)
                }
            }
        }
        try reconcile(await store.snapshot())
    }

    /// Recover interruptions before publication or after disconnect. Never
    /// traverse symlinks or touch the sibling credentials of another subsystem.
    func reconcile(_ state: ServerState) throws {
        guard let dir = try? directory() else { return }
        guard let stream = fdopendir(dir) else { close(dir); throw ComponentAdapterError.unavailable }
        defer { closedir(stream) }
        let live = Set(state.components.connections.values.compactMap { $0["generation"]?.uuid ?? $0["httpGeneration"]?.uuid })
        // A known failed unlink is already inaccessible and belongs to an
        // explicit cleanup receipt. Leave it to that retry path so one bad
        // entry cannot prevent the host from starting or hide the receipt.
        let journaled = Set(try state.retirementReceipts().flatMap(\.pending).filter { !$0.legacy }.map(\.generation))
        while let item = readdir(stream) {
            let name = withUnsafePointer(to:&item.pointee.d_name) { p in
                p.withMemoryRebound(to:CChar.self,capacity:1024) { String(cString:$0) }
            }
            let pending = name.hasSuffix(".pending")
            guard let id = UUID(uuidString:pending ? String(name.dropLast(8)) : name),
                  pending || (!live.contains(id) && !journaled.contains(id)) else { continue }
            guard unlinkat(dir,name,0) == 0 || errno == ENOENT else { throw ComponentAdapterError.unavailable }
        }
    }
}
