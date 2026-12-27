import AidesCore
import Darwin
import Foundation

/// Private, expiring review material. No preimages, names or decisions go into
/// the synchronized workspace snapshot, task events, provider context or WAL.
struct ProjectEditJournal {
    private let folder: Int32
    let workspace: UUID

    enum Section: String {
        case reviews = ".aides-edit-reviews"
        case recovery = ".aides-edit-versions"
    }
    private static let failure = StorageError("Project edit history is unavailable.")
    private static let maxBytes = 4 << 20

    /// One host owns a workspace. Hold an additional exclusive lease through
    /// every dispatch and readback, including across independently opened stores.
    static func access<T>(directory: URL, workspace: UUID, create: Bool, section: Section = .reviews,
                          _ body: (Self) throws -> T) throws -> T? {
        guard let journal = try acquire(directory: directory, workspace: workspace, create: create, section: section)
        else { return nil }
        defer { close(journal.folder) }
        return try body(journal)
    }

    /// Keep the nonblocking publication lease across item boundaries so a
    /// second reader cannot mistake a running batch for a crashed publisher.
    /// Other host requests suspend outside the actor; cancellation, revocation
    /// and unrelated store operations do not use this lease.
    static func withHostLease<T: Sendable>(directory: URL, workspace: UUID, create: Bool,
                                            isolation: isolated (any Actor)? = #isolation,
                                            _ body: (Self) async throws -> T) async throws -> T? {
        let deadline = ContinuousClock.now + .seconds(12)
        while true {
            try Task.checkCancellation()
            let acquired: Self?
            do {
                acquired = try acquire(directory: directory, workspace: workspace, create: create,
                                       section: .reviews, reportContention: true)
            } catch is Busy {
                guard ContinuousClock.now < deadline else { throw failure }
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            guard let journal = acquired else { return nil }
            defer { close(journal.folder) }
            return try await body(journal)
        }
    }

    private struct Busy: Error {}

    private static func acquire(directory: URL, workspace: UUID, create: Bool, section: Section,
                                reportContention: Bool = false) throws -> Self? {
        var path = directory.path
        guard directory.isFileURL, path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { throw failure }
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        var fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw failure }
        defer { if fd >= 0 { close(fd) } }
        var root = stat()
        guard fstat(fd, &root) == 0, root.st_uid == geteuid(), root.st_mode & 0o022 == 0 else { throw failure }

        // HostWorkspace erases Projects only after verifying workspace identity.
        for name in ["Projects", section.rawValue, workspace.uuidString] {
            if create {
                if mkdirat(fd, name, 0o700) == 0 {
                    guard fsync(fd) == 0 else { throw failure }
                } else if errno != EEXIST { throw failure }
            }
            let child = openat(fd, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            if child < 0 && errno == ENOENT && !create { return nil }
            guard child >= 0 else { throw failure }
            close(fd)
            fd = child
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == root.st_dev, info.st_uid == root.st_uid,
                  info.st_mode & 0o077 == 0 else { throw failure }
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if reportContention && errno == EWOULDBLOCK { throw Busy() }
            throw failure
        }
        let journal = Self(folder: fd, workspace: workspace)
        fd = -1
        return journal
    }

    private struct Entry {
        let name: String
        let run: UUID
        let id: UUID
        let expiry: Int64

        init(_ record: ProjectEditRecord) {
            run = record.plan.run
            id = record.plan.id
            expiry = Int64(record.plan.recoveryExpires.timeIntervalSince1970)
            name = "\(run.uuidString).\(id.uuidString).\(expiry).review"
        }

        init?(_ name: String) {
            let parts = name.split(separator: ".")
            guard parts.count == 4, parts[3] == "review", let run = UUID(uuidString: String(parts[0])),
                  let id = UUID(uuidString: String(parts[1])), let expiry = Int64(parts[2]),
                  name == "\(run.uuidString).\(id.uuidString).\(expiry).review" else { return nil }
            self.name = name
            self.run = run
            self.id = id
            self.expiry = expiry
        }
    }

    private func entries() throws -> [Entry] {
        try dataNames().compactMap(Entry.init)
    }

    private static func validLeaf(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, name != ".", name != ".." else { return false }
        return name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
            $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    func dataNames() throws -> [String] {
        let copy = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw Self.failure }
        guard let stream = fdopendir(copy) else { close(copy); throw Self.failure }
        defer { closedir(stream) }
        var result = [String]()
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw Self.failure }
                return result
            }
            let count = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: item.pointee.d_name) { String(decoding: $0.prefix(count), as: UTF8.self) }
            if Self.validLeaf(name) { result.append(name) }
            // The exclusive lease excludes any active publisher.
            if let id = UUID(uuidString: String(name.prefix(36))), name == id.uuidString + ".tmp",
               (try? metadata(name)) != nil { _ = unlinkat(folder, name, 0) }
        }
    }

    private func metadata(_ name: String) throws -> stat {
        var info = stat(), parent = stat()
        guard fstat(folder, &parent) == 0, fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_dev == parent.st_dev, info.st_mode & 0o077 == 0 else { throw Self.failure }
        return info
    }

    private func read(_ entry: Entry) throws -> ProjectEditRecord {
        guard let bytes = try readData(entry.name, limit: Self.maxBytes),
              let record = try? JSONDecoder().decode(ProjectEditRecord.self, from: bytes),
              record.workspace == workspace, Self.validDeadline(record), Entry(record).name == entry.name else { throw Self.failure }
        return record
    }

    func readData(_ name: String, limit: Int = 32 << 20) throws -> Data? {
        guard Self.validLeaf(name), (1...(32 << 20)).contains(limit) else { throw Self.failure }
        var check = stat()
        if fstatat(folder, name, &check, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return nil }
        let info = try metadata(name)
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Self.failure }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(file, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_size > 0, opened.st_size <= limit,
              let bytes = try handle.read(upToCount: Int(opened.st_size) + 1), bytes.count == opened.st_size,
              try Self.sameFile(metadata(name), opened) else { throw Self.failure }
        return bytes
    }

    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_gen == b.st_gen &&
        a.st_size == b.st_size && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec &&
        a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
    }

    func removeData(_ name: String, matching data: Data) throws {
        guard Self.validLeaf(name) else { throw Self.failure }
        let info = try metadata(name)
        guard try readData(name) == data else { throw Self.failure }
        let discard = UUID().uuidString + ".discard"
        guard renameatx_np(folder, name, folder, discard, UInt32(RENAME_EXCL)) == 0 else { throw Self.failure }
        guard let moved = try? metadata(discard), Self.sameFile(moved, info),
              unlinkat(folder, discard, 0) == 0 else {
            _ = renameatx_np(folder, discard, folder, name, UInt32(RENAME_EXCL))
            throw Self.failure
        }
        guard fsync(folder) == 0 else { throw Self.failure }
    }

    private static func validDeadline(_ record: ProjectEditRecord) -> Bool {
        (0...Date.distantFuture.timeIntervalSince1970).contains(record.plan.recoveryExpires.timeIntervalSince1970)
    }

    func history(_ run: UUID) throws -> [ProjectEditRecord] {
        let now = Date.now
        let names = try entries().filter { $0.run == run && $0.expiry >= Int64(now.timeIntervalSince1970) }
        guard names.count <= 24 else { throw Self.failure }
        return try names.map(read).filter { $0.plan.recoveryExpires > .now }.sorted { $0.plan.expires < $1.plan.expires }
    }

    /// Old single-directory reviews share this lease and retain their
    /// original recovery deadline. Inspect one at a time and never project
    /// their pins or text into a different project's review.
    func visitUnresolvedReviews(_ visit: (ProjectEditFootprint) throws -> Void) throws {
        let now = Date.now
        for entry in try entries() where entry.expiry >= Int64(now.timeIntervalSince1970) {
            let record = try read(entry)
            guard record.plan.recoveryExpires > now, record.plan.items.contains(where: ProjectEditFootprint.unresolved)
            else { continue }
            try visit(ProjectEditFootprint(record, matching: ProjectEditFootprint.unresolved))
        }
    }

    func save(_ record: ProjectEditRecord, inserting: Bool = false) throws {
        guard record.workspace == workspace, Self.validDeadline(record) else { throw Self.failure }
        let entry = Entry(record)
        let name = entry.name
        if inserting {
            try rejectUnresolvedOverlap(ProjectEditFootprint(record) { $0.status == .pending })
        } else if let decision = record.decision, !decision.selected.isEmpty, try read(entry).decision == nil {
            let ids = Set(decision.selected)
            try rejectUnresolvedOverlap(ProjectEditFootprint(record) { ids.contains($0.id) })
        }
        let bytes = try JSONEncoder().encode(record)
        try saveData(bytes, name: name, inserting: inserting, limit: Self.maxBytes)
    }

    func saveData(_ bytes: Data, name: String, inserting: Bool, limit: Int = 32 << 20) throws {
        guard Self.validLeaf(name), (1...(32 << 20)).contains(limit),
              !bytes.isEmpty, bytes.count <= limit else { throw Self.failure }
        let temp = UUID().uuidString + ".tmp"
        let file = openat(folder, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw Self.failure }
        defer {
            var created = stat()
            if fstat(file, &created) == 0, let entry = try? metadata(temp), Self.sameFile(created, entry) {
                _ = unlinkat(folder, temp, 0)
            }
            close(file)
        }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(file, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Self.failure }
                offset += count
            }
        }
        if !inserting { _ = try metadata(name) }
        var stamp = stat()
        guard fsync(file) == 0, fstat(file, &stamp) == 0, try metadata(temp).st_ino == stamp.st_ino,
              renameatx_np(folder, temp, folder, name, inserting ? UInt32(RENAME_EXCL) : 0) == 0,
              fsync(folder) == 0, try metadata(name).st_ino == stamp.st_ino else { throw Self.failure }
    }

    func purgeExpired(using gateway: OperationGateway) throws {
        let now = Date.now
        for entry in try entries() where entry.expiry <= Int64(now.timeIntervalSince1970) {
            guard let record = try? read(entry), record.plan.recoveryExpires <= now else { continue }
            // The recovery owner may retain an unverified object. Never infer
            // permission to delete a project file from a journal filename.
            do {
                try gateway.purgeEditRecovery(record)
                _ = try metadata(entry.name)
                _ = unlinkat(folder, entry.name, 0)
            } catch { continue }
        }
        // The same exclusive lease protects reconciliation, inverse swaps
        // and both expiry indexes. A failed dispatch-ledger read must never
        // look like an empty set of in-flight operations.
        let vault = ProjectEditRecovery(directory: gateway.registry.workspace, workspace: workspace)
        try vault.purgeExpired(now: now, holding: unresolvedEditItems())
        try purgeBatches(now: now)
        try purgeRemoteEditIndex(now: now)
    }
}
