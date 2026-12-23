import AidesCore
import Darwin
import Foundation

/// Only a bounded, coordinated snapshot can become a preview. Opening the
/// original independently requires a verified document handler on this Mac.
struct DevicePresentationFile: Sendable {
    let format: DevicePresentationFormat
    let data: Data

    @concurrent static func prepare(_ item: AppleFileRoot, metadata: DeviceFileMetadata,
                                    action: FileLocationAction, expires: Date) async throws -> Self {
        guard item.kind == .file, !metadata.isPackage, !metadata.isDirectory,
              let format = DevicePresentationFormat(name: item.chain.item.name),
              format.actions.contains(action) else { throw AppleFailure.unsupported }
        try await verify(item, metadata: metadata, content: true)
        let files = DeviceFileCoordinator(iCloud: item.location == .iCloud, expires: expires,
                                          check: { try await item.check() })
        let bytes = try await files.read(item.url, revision: metadata.revision, allowDownload: false,
                                         maxBytes: format.maximumBytes)
        try Task.checkCancellation()
        return try Self(format: format, data: bytes)
    }

    init(format: DevicePresentationFormat, data: Data) throws {
        guard data.count <= format.maximumBytes else { throw AppleFailure.tooLarge }
        self.format = format
        // Reject scripts and executable images even with a document suffix.
        // Grapher owns its private format. We never deserialize a .gcx.
        let prefix = data.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard !data.starts(with: "MZ".utf8),
              ![0x7f454c46, 0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe,
                0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca].contains(prefix) else {
            throw AppleFailure.unauthorized
        }
        let start = data.prefix(256).drop(while: { [9,10,13,32].contains($0) })
        guard !start.starts(with: "#!".utf8), !start.starts(with: [0xef,0xbb,0xbf,35,33]) else {
            throw AppleFailure.unauthorized
        }
        switch format {
        case .text:
            guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw AppleFailure.invalid }
        case .png, .jpeg:
            self.data = try IWorkFormat.png(data, suffix: format == .png ? "png" : "jpeg")
            return
        case .pdf:
            try IWorkFormat.exported(data, suffix: "pdf")
        case .grapher:
            guard !data.isEmpty else { throw AppleFailure.invalid }
        }
        self.data = data
    }

    /// For Finder, verify only metadata. Never read an executable or trigger
    /// hydration just to select a leaf. This route cannot call an open API.
    @concurrent static func verify(_ item: AppleFileRoot, metadata: DeviceFileMetadata, content: Bool) async throws {
        try await item.check()
        let current = try DeviceFileCoordinator.metadata(item.url, iCloud: item.location == .iCloud)
        guard current.revision == metadata.revision else { throw AppleFailure.conflict }
        guard content else { return }
        guard current.state != .conflict else { throw AppleFailure.conflict }
        guard current.isLocal, [.local, .synced, .pendingUpload].contains(current.state) else {
            throw DeviceFileCoordinator.failure(current.issue)
        }
        try DeviceFileSnapshot.withoutHydration {
            var info = stat()
            guard lstat(item.url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_mode & 0o111 == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
                  info.st_ino == item.chain.item.inode, info.st_dev == item.chain.item.volume,
                  DeviceFileSnapshot.revision(info) == metadata.revision else { throw AppleFailure.unauthorized }
        }
        try Task.checkCancellation()
    }
}
