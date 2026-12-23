import AidesCore
import Foundation

/// The staging layer validates the native archive and pins these exact bytes
/// for publication. This capability is host-local and cannot cross the wire.
final class AutomationVerification: Sendable, Equatable {
    let verify: @Sendable (Data) throws -> Void

    init(_ verify: @escaping @Sendable (Data) throws -> Void) { self.verify = verify }
    static func == (lhs: AutomationVerification, rhs: AutomationVerification) -> Bool { lhs === rhs }
}

/// A private, flat file whose revision must survive the entire close/open
/// sequence. Pin both identity and revision, including in-place edits.
struct AutomationCopy {
    let url: URL
    private let pins: AutomationFiles
    private let target: AutomationTarget
    private let revision: stat

    init(_ url: URL, target: AutomationTarget) throws {
        self.url = url
        self.target = target
        pins = try AutomationFiles([.document(url)], target: target)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid() else { throw AppleFailure.conflict }
        revision = info
        try requireUnchanged()
    }

    private func matches(_ info: stat) -> Bool {
        info.st_dev == revision.st_dev && info.st_ino == revision.st_ino &&
        info.st_uid == revision.st_uid && info.st_nlink == 1 && info.st_size == revision.st_size &&
        info.st_mtimespec.tv_sec == revision.st_mtimespec.tv_sec &&
        info.st_mtimespec.tv_nsec == revision.st_mtimespec.tv_nsec &&
        info.st_ctimespec.tv_sec == revision.st_ctimespec.tv_sec &&
        info.st_ctimespec.tv_nsec == revision.st_ctimespec.tv_nsec
    }

    func requireUnchanged() throws {
        try pins.require(.document(url), target: target)
        var current = stat()
        guard lstat(url.path, &current) == 0, matches(current) else { throw AppleFailure.conflict }
    }

    func bytes() throws -> Data {
        // Foundation canonicalizes /private/var back to /var. Resolve only the
        // trusted temporary root, never follow links in the staged suffix.
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard url.path.hasPrefix(root + "/"), let canonical = realpath(root, nil) else {
            throw AppleFailure.conflict
        }
        defer { free(canonical) }
        let path = String(cString: canonical) + url.path.dropFirst(root.count)
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw AppleFailure.conflict }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, matches(info) else { throw AppleFailure.conflict }
        guard info.st_size <= 128 << 20 else { throw AppleFailure.tooLarge }
        guard let bytes = try file.read(upToCount: Int(info.st_size) + 1),
              bytes.count == info.st_size, fstat(fd, &info) == 0, matches(info) else {
            throw AppleFailure.conflict
        }
        try requireUnchanged()
        return bytes
    }
}
