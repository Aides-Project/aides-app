import Darwin
import Foundation

/// Only verified, public network responses can be persisted. A file's presence
/// is never evidence of authorization. All I/O runs away from the main actor.
actor ImageStore {
    private let directory: URL?
    private let bundleRoot: URL?
    private let byteLimit: Int

    init(directory: URL? = ImageStore.defaultDirectory, bundleRoot: URL? = nil, byteLimit: Int = 64 << 20) {
        self.directory = directory
        self.bundleRoot = bundleRoot
        self.byteLimit = byteLimit
    }

    private static var defaultDirectory: URL? {
        // Tests that need persistence inject a temporary directory explicitly.
        let executable = ProcessInfo.processInfo.processName
        guard executable != "xctest", executable != "swiftpm-testing-helper",
              !executable.hasSuffix(".xctest") else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(component: "dev.aides.images-v1", directoryHint: .isDirectory)
    }

    func disk(_ reference: ImageReference, source: any ImageSource) async -> Data? {
        guard reference.policy == .publicCache, reference.bytes <= byteLimit,
              await source.permits(reference), !Task.isCancelled, let parent = cache(create: false) else { return nil }
        defer { close(parent) }
        let file = openat(parent, reference.cacheKey, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard file >= 0 else { return nil }
        defer { close(file) }
        guard let data = read(file, for: reference, cached: true),
              await source.permits(reference), !Task.isCancelled, reference.isCurrent else { return nil }
        // Use mtime, independent of whether the volume records access times.
        _ = futimes(file, nil)
        return data
    }

    func bundled(_ reference: ImageReference, source: any ImageSource) async -> Data? {
        guard reference.policy != .memoryOnly, await source.permits(reference), !Task.isCancelled,
              let url = source.bundledImage(for: reference), let path = Self.localPath(url),
              let root = bundleRoot ?? DesktopResources.root, let base = Self.localPath(root),
              path.utf8.starts(with: (base + "/").utf8) else { return nil }
        let file = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard file >= 0 else { return nil }
        defer { close(file) }
        guard let data = read(file, for: reference, cached: false),
              await source.permits(reference), !Task.isCancelled, reference.isCurrent else { return nil }
        return data
    }

    /// Called by the pipeline only after a successful strict decode. Stage in
    /// the same directory so cancellation, revocation and ENOSPC leave the
    /// previous verified version intact.
    func save(_ data: Data, for reference: ImageReference, source: any ImageSource) async {
        guard reference.policy == .publicCache, reference.bytes <= byteLimit, directory != nil,
              await source.permits(reference), !Task.isCancelled, reference.matches(data),
              let parent = cache(create: true) else { return }
        defer { close(parent) }
        let name = ".pending-" + UUID().uuidString
        let file = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return }
        defer { close(file); unlinkat(parent, name, 0) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        do { try handle.write(contentsOf: data) } catch { return }
        var entry = stat(), staged = stat()
        guard await source.permits(reference), !Task.isCancelled,
              fstat(file, &staged) == 0, staged.st_size == data.count, staged.st_nlink == 1,
              fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_dev == staged.st_dev, entry.st_ino == staged.st_ino, reference.isCurrent,
              renameat(parent, name, parent, reference.cacheKey) == 0 else { return }
        trim(parent)
    }

    private func read(_ file: Int32, for reference: ImageReference, cached: Bool) -> Data? {
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              !cached || (info.st_uid == geteuid() && info.st_mode & 0o077 == 0),
              info.st_size == reference.bytes else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: reference.bytes + 1),
              reference.matches(data) else { return nil }
        return data
    }

    private static func localPath(_ url: URL) -> String? {
        let path = url.path
        guard url.isFileURL, url.host().map({ $0.isEmpty }) ?? true,
              path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { return nil }
        // Darwin aliases. Do not resolve symlinks provided by a caller.
        return path.hasPrefix("/tmp/") || path.hasPrefix("/var/") ? "/private" + path : path
    }

    private func cache(create: Bool) -> Int32? {
        guard let directory, let path = Self.localPath(directory) else { return nil }
        let parent = open((path as NSString).deletingLastPathComponent,
                          O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        let leaf = (path as NSString).lastPathComponent
        if create, mkdirat(parent, leaf, 0o700) != 0, errno != EEXIST { return nil }
        let folder = openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard folder >= 0 else { return nil }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(folder)
            return nil
        }
        return folder
    }

    private func trim(_ parent: Int32) {
        let copy = dup(parent)
        guard copy >= 0 else { return }
        guard let stream = fdopendir(copy) else { close(copy); return }
        defer { closedir(stream) }
        var entries = [(name: String, bytes: Int, used: timespec)]()
        let stale = time(nil) - 3600
        while let item = readdir(stream) {
            let length = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: item.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid() else { continue }
            if name.wholeMatch(of: /[0-9a-f]{64}/) != nil {
                entries.append((name, Int(info.st_size), info.st_mtimespec))
            } else if name.hasPrefix(".pending-"), UUID(uuidString: String(name.dropFirst(9))) != nil,
                      info.st_mtimespec.tv_sec < stale {
                unlinkat(parent, name, 0)
            }
        }
        entries.sort { ($0.used.tv_sec, $0.used.tv_nsec) > ($1.used.tv_sec, $1.used.tv_nsec) }
        var remaining = byteLimit
        for (index, entry) in entries.enumerated() {
            remaining -= entry.bytes
            if remaining < 0 || index >= 512 {
                remaining = 0
                unlinkat(parent, entry.name, 0)
            }
        }
    }
}
