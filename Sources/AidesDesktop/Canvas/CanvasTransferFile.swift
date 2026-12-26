import AidesCore
import Darwin
import Foundation

/// Only native-panel selections on this Mac reach this boundary. Neither the
/// work nor a paired host supplies the filename, directory or destination.
enum CanvasTransferFile {
    typealias Failure = CanvasTransferData.Failure
    enum Format: String {
        case package = "aidescanvas", csv, png
    }

    static func read(_ url: URL) throws -> CanvasDocument {
        guard url.isFileURL, url.pathExtension.lowercased() == Format.package.rawValue else { throw Failure.invalid }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.invalid }
        defer { close(fd) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              (1...Int64(CanvasLimits.documentBytes)).contains(before.st_size) else { throw Failure.invalid }
        var bytes = Data(count: Int(before.st_size))
        guard bytes.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, $0.count, 0) }) == before.st_size,
              fstat(fd, &after) == 0, after.st_size == before.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw Failure.invalid }
        return try CanvasTransferData.unpack(bytes)
    }
}
