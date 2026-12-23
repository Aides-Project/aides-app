import AidesCore
import AppKit
import Darwin

/// The application and Apple Events only ever receive single-use copies.
struct IWorkScratch: Sendable {
    let root: URL
    private let directory: ComponentFilePin

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(component: "Aides-iWork-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(root.path, 0o700) == 0 else { throw AppleFailure.unavailable }
        do { directory = try ComponentFilePin.choose(root, directory: true) }
        catch { _ = rmdir(root.path); throw AppleFailure.unavailable }
    }

    func file(_ name: String) -> URL { root.appending(component: name, directoryHint: .notDirectory) }

    func check() throws {
        do {
            try directory.withParent { parent in
                var info = stat()
                guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                    throw AppleFailure.unauthorized
                }
            }
        } catch { throw AppleFailure.conflict }
    }

    func write(_ data: Data, to url: URL) throws {
        try check()
        try directory.withParent { parent in
            let fd = openat(parent, url.lastPathComponent, O_CREAT | O_EXCL | O_CLOEXEC | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw AppleFailure.conflict }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            try file.write(contentsOf: data)
            try file.synchronize()
            var info = stat(), leaf = stat()
            guard fstat(fd, &info) == 0, info.st_size == data.count, info.st_nlink == 1,
                  fstatat(parent, url.lastPathComponent, &leaf, AT_SYMLINK_NOFOLLOW) == 0,
                  leaf.st_ino == info.st_ino, leaf.st_dev == info.st_dev else { throw AppleFailure.conflict }
        }
    }

    func output(_ url: URL, suffix: String, target: AutomationTarget) throws -> (Data, Int) {
        try check()
        if suffix == target.nativeExtension {
            let data = try AutomationCopy(url, target: target).bytes()
            try IWorkFormat.native(data, target: target)
            return (data, 1)
        }
        if suffix == "zip" {
            guard target == .keynote else { throw AppleFailure.invalid }
            let folder = try ComponentFilePin.choose(url, directory: true)
            let entries = try folder.withParent { parent in
                let names = try Self.images(parent).sorted { $0.compare($1, options: .numeric) == .orderedAscending }
                guard !names.isEmpty else { throw AppleFailure.invalid }
                var result: [(String, Data)] = [], total = 0
                for (index, name) in names.enumerated() {
                    try Task.checkCancellation()
                    let image = try folder.child(name, at: parent)
                    let bytes = try Self.read(image, max: IWorkFormat.imageLimit)
                    let clean = try IWorkFormat.png(bytes, suffix: "png")
                    total += clean.count
                    guard total <= 120 << 20 else { throw AppleFailure.tooLarge }
                    result.append((String(format: "%04d.png", index + 1), clean))
                }
                return result
            }
            let data = try IWorkArchive.store(entries)
            guard try IWorkArchive(data).members.count == entries.count else { throw AppleFailure.invalid }
            try check()
            return (data, entries.count)
        }
        let data = try directory.withParent { parent in
            try Self.read(directory.child(url.lastPathComponent, at: parent), max: IWorkFormat.documentLimit)
        }
        try IWorkFormat.exported(data, suffix: suffix)
        return (data, 1)
    }

    private static func read(_ file: ComponentFilePin, max: Int) throws -> Data {
        guard file.size > 0, file.size <= max else { throw AppleFailure.tooLarge }
        var result = Data()
        while result.count < file.size {
            try Task.checkCancellation()
            result += try file.chunk(result.count..<min(file.size, result.count + (256 << 10)))
        }
        return result
    }

    private static func images(_ parent: Int32) throws -> [String] {
        let fd = openat(parent, ".", O_DIRECTORY | O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw AppleFailure.unavailable }
        guard let stream = fdopendir(fd) else { close(fd); throw AppleFailure.unavailable }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw AppleFailure.unavailable }
                return names
            }
            let bytes = withUnsafeBytes(of: item.pointee.d_name) { Array($0.prefix { $0 != 0 }) }
            guard let name = String(bytes: bytes, encoding: .utf8) else { throw AppleFailure.invalid }
            if name == "." || name == ".." { continue }
            guard names.count < 512, name.lowercased().hasSuffix(".png"), FileAction.leaf(name) else {
                throw AppleFailure.invalid
            }
            names.append(name)
        }
    }

    /// Never recursively delete a substituted directory or close a window.
    /// If an app could still be editing a copy, let it keep the document
    /// until the owning process exits. Exported data and insertions are transient.
    func cleanup(target: AutomationTarget, preserve: Bool, output: URL?) {
        let docs = ["Input", "Output"].map { $0 + "." + (target.nativeExtension ?? "") }
        try? directory.withParent { parent in
            _ = unlinkat(parent, "Insertion.png", 0)
            if let output, output.pathExtension != target.nativeExtension {
                let name = output.lastPathComponent
                if output.pathExtension.isEmpty {
                    let fd = openat(parent, name, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                    if fd >= 0 {
                        defer { close(fd) }
                        for image in (try? Self.images(fd)) ?? [] { _ = unlinkat(fd, image, 0) }
                        _ = unlinkat(parent, name, AT_REMOVEDIR)
                    }
                } else { _ = unlinkat(parent, name, 0) }
            }
        }
        if preserve {
            Task.detached {
                while target.identifiers.contains(where: {
                    !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
                }) {
                    try? await Task.sleep(for: .seconds(20))
                }
                remove(docs)
            }
        } else { remove(docs) }
    }

    private func remove(_ names: [String]) {
        try? directory.withParent { parent in
            for name in names { _ = unlinkat(parent, name, 0) }
            _ = rmdir(root.path)
        }
    }
}
