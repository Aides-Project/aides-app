import AidesCore
import Darwin
import Foundation

/// A bounded, owner-only copy containing no executable Git configuration,
/// hooks, alternate object stores, linked worktrees or filesystem links.
/// Git never receives the path or a descriptor for the original repository.
struct GitSnapshot: Sendable {
    let root: URL
    var stamps = [String: String]()
    var directories = [String: String]()
    var sizes = [String: Int]()
    var policy = GitPolicy()
    private var count = 0
    private var bytes = 0
    private let deadline = ContinuousClock.now + .seconds(12)

    static func capture(_ folder: URL, identity: String,
                        check: @escaping @Sendable () async throws -> Void) async throws -> Self {
        try await check()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "aides-git-" + UUID().uuidString)
        guard mkdir(temporary.path, 0o700) == 0 else { throw ComponentAdapterError.unavailable }
        var copy = Self(root: temporary)
        do {
            let fd = try ChatAttachmentFiles.withDirectory(in: folder) { dup($0) }
            guard fd >= 0 else { throw ComponentAdapterError.denied }
            defer { close(fd) }
            guard try ComponentFilePin.directoryID(fd) == identity else { throw ComponentAdapterError.conflict }
            try await copy.walk(fd, "", depth: 0, check: check)
            guard copy.directories[".git"] != nil, copy.directories[".git/refs"] != nil,
                  copy.directories[".git/objects"] != nil, copy.stamps[".git/config"] != nil,
                  copy.stamps[".git/HEAD"] != nil else { throw ComponentAdapterError.denied }
            try Data(copy.policy.configuration.utf8).write(to: temporary.appending(path: ".git/config"),
                                                           options: .withoutOverwriting)
            try await check()
            return copy
        } catch {
            copy.remove()
            throw error
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    private mutating func walk(_ fd: Int32, _ parent: String, depth: Int,
                               check: @escaping @Sendable () async throws -> Void) async throws {
        guard depth < 64 else { throw ComponentAdapterError.limit }
        directories[parent] = try ComponentFilePin.directoryID(fd)
        for leaf in try Self.names(fd) {
            count += 1
            guard count <= 16_384, ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
            if count % 64 == 0 { try await check() }
            let path = parent.isEmpty ? leaf : parent + "/" + leaf
            guard path.utf8.count <= 900, !leaf.contains("/"), !leaf.contains("\0"),
                  leaf.lowercased() != ".git" || path == ".git",
                  leaf.lowercased() != ".gitmodules",
                  ![".git/modules", ".git/worktrees", ".git/commondir", ".git/objects/info/alternates",
                    ".git/objects/info/http-alternates", ".git/refs/replace", ".git/info/grafts"].contains(path.lowercased())
            else { throw ComponentAdapterError.denied }
            if path.hasPrefix(".git/") {
                if path.hasSuffix(".lock") { throw ComponentAdapterError.conflict }
                if parent == ".git/hooks" {
                    if !leaf.hasSuffix(".sample") { policy.restricted = true }
                    continue
                }
                if parent == ".git" && !["config", "HEAD", "refs", "objects", "index", "packed-refs",
                                            "shallow", "hooks", "info"].contains(leaf) {
                    if !["logs","ORIG_HEAD","COMMIT_EDITMSG","FETCH_HEAD","description"].contains(leaf) {
                        policy.restricted = true
                    }
                    continue
                }
                if parent == ".git/info" && leaf != "exclude" {
                    policy.restricted = true
                    continue
                }
            }
            if leaf.lowercased() == ".gitattributes" { policy.restricted = true }
            // The private copy needs only a redacted path marker. Do not
            // open a local token file or descend into a credentials folder.
            if !path.hasPrefix(".git/"), GitQuery.sensitive(path) {
                var info = stat()
                guard fstatat(fd, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT) else { throw ComponentAdapterError.denied }
                try Data().write(to: root.appending(path: path), options: .withoutOverwriting)
                continue
            }
            let file = openat(fd, leaf, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
            guard file >= 0 else { throw ComponentAdapterError.denied }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0 else { throw ComponentAdapterError.conflict }
            let destination = root.appending(path: path)
            if info.st_mode & S_IFMT == S_IFDIR {
                guard mkdir(destination.path, 0o700) == 0 else { throw ComponentAdapterError.conflict }
                try await walk(file, path, depth: depth+1, check: check)
            } else {
                guard path != ".git", path != ".git/hooks" else { throw ComponentAdapterError.denied }
                bytes += Int(info.st_size)
                guard bytes <= 256 << 20 else { throw ComponentAdapterError.limit }
                let (data, stamp) = try Self.contents(file)
                stamps[path] = stamp
                sizes[path] = data.count
                if path == ".git/config" {
                    try policy.parse(data)
                } else {
                    try data.write(to: destination, options: .withoutOverwriting)
                    if info.st_mode & 0o100 != 0 && !path.hasPrefix(".git/") {
                        guard chmod(destination.path, 0o700) == 0 else { throw ComponentAdapterError.failed }
                    }
                }
            }
        }
    }

    static func names(_ fd: Int32) throws -> [String] {
        let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw ComponentAdapterError.conflict }
        guard let dir = fdopendir(copy) else { close(copy); throw ComponentAdapterError.conflict }
        defer { closedir(dir) }
        var entries: [String] = []
        while true {
            errno = 0
            guard var entry = readdir(dir)?.pointee else {
                if errno != 0 { throw ComponentAdapterError.conflict }
                return entries
            }
            let data = withUnsafeBytes(of: &entry.d_name) { Data($0.prefix(Int(entry.d_namlen))) }
            guard let name = String(data: data, encoding: .utf8) else { throw ComponentAdapterError.denied }
            if name != "." && name != ".." { entries.append(name) }
            guard entries.count <= 16_384 else { throw ComponentAdapterError.limit }
        }
    }

    static func metadataStamp(_ s: stat) -> String {
        "\(s.st_dev):\(s.st_ino):\(s.st_gen):\(s.st_mode):\(s.st_ctimespec.tv_sec):\(s.st_ctimespec.tv_nsec)"
    }

    static func contents(_ fd: Int32) throws -> (Data, String) {
        func version() throws -> (Int, String) {
            var s = stat()
            guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1 else {
                throw ComponentAdapterError.denied
            }
            guard s.st_size >= 0, s.st_size <= 64 << 20 else { throw ComponentAdapterError.limit }
            let stamp = metadataStamp(s)
            return (Int(s.st_size), stamp)
        }
        let before = try version()
        let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: before.0+1) ?? Data()
        guard bytes.count == before.0, try version() == before else { throw ComponentAdapterError.conflict }
        return (bytes, before.1 + ":" + LocalImport.digest(bytes))
    }
}

/// Only inert values are reconstructed in the snapshot. Unknown policies
/// disable writes even when a read is still safe. Never follow includes.
struct GitPolicy: Sendable {
    var restricted = false
    var name = ""
    var email = ""
    var sha256 = false
    var configuration = ""
    var identity: String? {
        guard !name.isEmpty, email.contains("@"), !email.contains(" ") else { return nil }
        return name + " <" + email + ">"
    }

    mutating func parse(_ bytes: Data) throws {
        guard bytes.count <= 128 << 10, let text = String(data: bytes, encoding: .utf8),
              !text.contains("\0") else { throw ComponentAdapterError.denied }
        var section = ""
        var safe = [String]()
        var seen = Set<String>()
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = line.dropFirst().dropLast().lowercased()
                continue
            }
            let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[1].contains("\\") else { restricted = true; continue }
            let key = section + "." + pair[0].lowercased()
            let value = pair[1]
            if !seen.insert(key).inserted { restricted = true }
            switch key {
            case "core.repositoryformatversion":
                guard ["0","1"].contains(value) else { throw ComponentAdapterError.denied }
            case "extensions.objectformat":
                guard ["sha1","sha256"].contains(value) else { throw ComponentAdapterError.denied }
                sha256 = value == "sha256"
            case "core.bare":
                guard value == "false" else { throw ComponentAdapterError.denied }
            case "core.worktree", "extensions.worktreeconfig", "extensions.refstorage":
                throw ComponentAdapterError.denied
            case "core.filemode", "core.ignorecase", "core.precomposeunicode", "core.logallrefupdates":
                guard ["true","false"].contains(value) else { restricted = true; continue }
                safe.append(pair[0].lowercased() + " = " + value)
            case "user.name", "user.email":
                guard value.utf8.count <= 200, !value.isEmpty, value.first != ".", value.last != ".",
                      !value.contains(where: { "<>\";#".contains($0) }),
                      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                else { restricted = true; continue }
                if key == "user.name" { name = value } else { email = value }
            default:
                if !section.hasPrefix("remote \"") && !section.hasPrefix("branch \"") { restricted = true }
            }
        }
        configuration = "[core]\nrepositoryformatversion = " + (sha256 ? "1" : "0") + "\nbare = false\n"
            + safe.joined(separator: "\n") + "\n"
        if sha256 { configuration += "[extensions]\nobjectformat = sha256\n" }
        if identity != nil { configuration += "[user]\nname = " + name + "\nemail = " + email + "\n" }
    }
}
