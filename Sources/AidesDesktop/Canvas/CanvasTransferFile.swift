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

    /// No render before an explicit export grant. Rendering can outlive it,
    /// so the exact same artifact must still be exportable before writing.
    @MainActor
    static func export(_ format: Format, to destination: ArtifactFileDestination, document: CanvasDocument,
                       frame: CanvasFrame, authorize: (ArtifactPurpose) async throws -> ArtifactDownload,
                       png: () async throws -> Data, lease: () throws -> Date?) async throws {
        let download = try await authorize(.export)
        guard download.format == .canvas, download.access.purpose == .export else { throw Failure.restricted }
        let payload = try await prepare(format, download.data, document, frame)
        let bytes: Data
        if let payload { bytes = payload } else { bytes = try await png() }
        let fresh = try await authorize(.export)
        guard fresh.format == .canvas, fresh.access == download.access, fresh.sha256 == download.sha256 else {
            throw Failure.restricted
        }
        let expires = try [lease(), download.expiresAt, fresh.expiresAt].compactMap { $0 }.min()
        try await write(destination, bytes, expires: expires)
    }

    private static func prepare(_ format: Format, _ bytes: Data,
                                _ document: CanvasDocument, _ frame: CanvasFrame) async throws -> Data? {
        try Task.checkCancellation()
        guard try CanvasDocument.decode(bytes, validators: .standard) == document else {
            throw CanvasTransferData.Failure.restricted
        }
        switch format {
        case .package: return try CanvasTransferData.package(document, frame: frame)
        case .csv: return try CanvasTransferData.csv(document, frame: frame)
        case .png: return nil
        }
    }

    private static func write(_ destination: ArtifactFileDestination,
                              _ bytes: Data, expires: Date?) async throws {
        try destination.write(bytes, expiresAt: expires)
    }
}
