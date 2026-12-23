import AidesCore
import Darwin
import Foundation

/// Git reads and writes only a private tree. The host publishes immutable
/// objects first and then atomically moves one index or local branch ref.
/// A failed publication may leave unreachable objects, never a partial ref.
extension GitPlan {
    func apply(_ context: GitContext) async throws -> CJ {
        let (data, head) = try await prepare()
        let stage = query.action == .stage
        try await context.check()
        let root = try ChatAttachmentFiles.withDirectory(in: context.folder) { dup($0) }
        guard root >= 0 else { throw ComponentAdapterError.denied }
        defer { close(root) }
        let snapshot = repo.snapshot
        let git = try snapshot.directory(root, ".git")
        defer { close(git) }
        let name = "refs/heads/" + repo.branch
        let ref = name.split(separator:"/").map(String.init)
        guard let leaf = ref.last else { throw ComponentAdapterError.invalid }
        let parent = try snapshot.directory(root, ".git/" + ref.dropLast().joined(separator:"/"))
        defer { close(parent) }
        let index = try GitLock(git,"index")
        defer { index.discard() }
        let headLock = try GitLock(git,"HEAD")
        defer { headLock.discard() }
        let branch = try GitLock(parent,leaf)
        defer { branch.discard() }
        let change = stage ? index : branch
        try change.fill(data)
        let reference = ".git/" + name
        func validate() throws {
            try Task.checkCancellation()
            guard try ComponentAdapterHost.directoryID(context.folder) == context.identity,
                  index.owns(), branch.owns(), headLock.owns() else { throw ComponentAdapterError.conflict }
            for path in [".git/HEAD",".git/index",".git/config",".git/packed-refs",reference] + query.paths {
                try snapshot.validate(root, path: path)
            }
            if snapshot.directories[".git/hooks"] != nil {
                let hooks = try snapshot.directory(root, ".git/hooks")
                defer { close(hooks) }
                guard try GitSnapshot.names(hooks).allSatisfy({ $0.hasSuffix(".sample") }) else {
                    throw ComponentAdapterError.conflict
                }
            } else {
                var s = stat()
                guard fstatat(git, "hooks", &s, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT else {
                    throw ComponentAdapterError.conflict
                }
            }
        }
        try validate()
        try await snapshot.publishObjects(root, check: context.check)
        try await context.check()
        try validate()
        let replacing = snapshot.stamps[stage ? ".git/index" : reference] != nil
        try change.install(replacing: replacing)
        do { try await context.check() } catch { throw ComponentAdapterError.unknown }
        return .object(["status":.string(stage ? "staged" : "committed"),"repository":.string(repo.alias),
                        "branch":.string(repo.branch),"head":.string(head),"paths":.array(query.paths.map(CJ.string))])
    }
}

private extension GitSnapshot {
    func directory(_ root: Int32, _ path: String) throws -> Int32 {
        var fd = dup(root)
        guard fd >= 0 else { throw ComponentAdapterError.failed }
        do {
            var key = ""
            guard try ComponentFilePin.directoryID(fd) == directories[key] else { throw ComponentAdapterError.conflict }
            for part in path.split(separator:"/").map(String.init) {
                let child = openat(fd, part, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
                guard child >= 0 else { throw ComponentAdapterError.conflict }
                close(fd)
                fd = child
                key = key.isEmpty ? part : key + "/" + part
                guard try ComponentFilePin.directoryID(fd) == directories[key] else { throw ComponentAdapterError.conflict }
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    func validate(_ root: Int32, path: String) throws {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { throw ComponentAdapterError.invalid }
        let parent = parts.dropLast().joined(separator:"/")
        if directories[parent] == nil && stamps[path] == nil {
            // The entire parent disappeared in a selected deletion. Verify
            // the first absent component, never blindly traverse a new one.
            try validate(root, path: parent)
            return
        }
        let fd = try directory(root, parent)
        defer { close(fd) }
        let file = openat(fd,name,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if file < 0 {
            guard errno == ENOENT, stamps[path] == nil else { throw ComponentAdapterError.conflict }
            return
        }
        defer { close(file) }
        guard let expected = stamps[path], try Self.contents(file).1 == expected else {
            throw ComponentAdapterError.conflict
        }
    }

    func publishObjects(_ repository: Int32, check: @Sendable () async throws -> Void) async throws {
        let objects = try directory(repository, ".git/objects")
        defer { close(objects) }
        let source = root.appending(path: ".git/objects")
        let fm = FileManager.default
        for prefix in try fm.contentsOfDirectory(atPath:source.path) where prefix.wholeMatch(of: /[0-9a-f]{2}/) != nil {
            let group = source.appending(path: prefix)
            for hash in try fm.contentsOfDirectory(atPath:group.path) {
                let key = ".git/objects/" + prefix
                if stamps[key + "/" + hash] != nil { continue }
                try await check()
                guard GitQuery.objectID(prefix + hash), (prefix + hash).count == (policy.sha256 ? 64 : 40)
                else { throw ComponentAdapterError.denied }
                if directories[key] == nil, mkdirat(objects,prefix,0o700) != 0 && errno != EEXIST {
                    throw ComponentAdapterError.failed
                }
                let target = openat(objects,prefix,O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
                guard target >= 0 else { throw ComponentAdapterError.conflict }
                defer { close(target) }
                if let expected = directories[key], try ComponentFilePin.directoryID(target) != expected {
                    throw ComponentAdapterError.conflict
                }
                let file = open(group.appending(path:hash).path,O_NOFOLLOW | O_CLOEXEC | O_RDONLY | O_NONBLOCK)
                guard file >= 0 else { throw ComponentAdapterError.conflict }
                defer { close(file) }
                let draft = try GitLock(target,hash)
                defer { draft.discard() }
                try draft.fill(Self.contents(file).0)
                try draft.install(replacing:false)
            }
        }
    }
}

/// Cooperate with native Git's lockfile protocol. Never clean up a lock
/// acquired by another process, even if a path is replaced during the call.
private final class GitLock {
    private let parent: Int32
    private let leaf: String
    private let name: String
    private let handle: FileHandle
    private var expected: Data?

    init(_ parent: Int32, _ leaf: String) throws {
        self.parent = parent
        self.leaf = leaf
        name = leaf + ".lock"
        let fd = openat(parent,name,O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw ComponentAdapterError.conflict }
        handle = FileHandle(fileDescriptor:fd, closeOnDealloc:true)
    }

    func owns() -> Bool { matches(name) }
    private func matches(_ entry: String) -> Bool {
        var a = stat(), b = stat()
        return fstat(handle.fileDescriptor,&a) == 0 && a.st_nlink == 1 &&
            fstatat(parent,entry,&b,AT_SYMLINK_NOFOLLOW) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    func fill(_ bytes: Data) throws {
        try handle.write(contentsOf:bytes)
        try handle.synchronize()
        expected = bytes
    }

    func install(replacing: Bool) throws {
        try Task.checkCancellation()
        guard let expected, owns(), lseek(handle.fileDescriptor,0,SEEK_SET) == 0,
              try GitSnapshot.contents(handle.fileDescriptor).0 == expected else { throw ComponentAdapterError.conflict }
        guard renameatx_np(parent,name,parent,leaf,replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw ComponentAdapterError.conflict
        }
        guard matches(leaf), fsync(parent) == 0 else { throw ComponentAdapterError.unknown }
    }

    func discard() { if owns() { _ = unlinkat(parent,name,0) } }
}
