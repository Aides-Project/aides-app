import AidesCore
import CryptoKit
import Darwin
import Foundation
import Synchronization

/// One NSFileCoordinator per access. The coordinator is used only on the
/// worker thread, except for cancel(), which Foundation allows on any thread.
private final class DeviceFileAccess: @unchecked Sendable {
    private let coordinator = NSFileCoordinator(filePresenter: nil)
    private let interruption = Mutex<AppleFailure?>(nil)
    private let files: DeviceFileCoordinator

    init(_ files: DeviceFileCoordinator) { self.files = files }

    private func stop(_ reason: AppleFailure) {
        interruption.withLock { $0 = $0 ?? reason }
        coordinator.cancel()
    }

    func check() throws {
        if let reason = interruption.withLock({ $0 }) { throw reason }
        if files.expires <= .now { throw AppleFailure.timeout }
    }

    /// Foundation requires the accessor to stay on its thread and finish all
    /// work before returning. Wait only on a GCD worker, never on the main
    /// actor or Swift's cooperative pool. Recheck after the coordination wait.
    func reauthorize() throws {
        try check()
        let signal = DispatchSemaphore(value: 0)
        let failure = Mutex<AppleFailure?>(nil)
        let task = Task.detached { [files] in
            defer { signal.signal() }
            do { try await files.validate() }
            catch { failure.withLock { $0 = error as? AppleFailure ?? .revoked } }
        }
        defer { task.cancel() }
        while signal.wait(timeout: .now() + .milliseconds(75)) == .timedOut { try check() }
        if let reason = failure.withLock({ $0 }) { throw reason }
        try check()
    }

    func run<T: Sendable>(_ url: URL, writing: Bool,
                          body: @escaping @Sendable (DeviceFileAccess) throws -> T) async throws -> T {
        try await files.validate()
        let timeout = Task {
            try await Task.sleep(for: .seconds(max(0, files.expires.timeIntervalSinceNow)))
            stop(.timeout)
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    var result: Result<T, Error>?
                    var error: NSError?
                    func access(_ actual: URL) {
                        result = Result {
                            guard actual.path.utf8.elementsEqual(url.path.utf8) else { throw AppleFailure.conflict }
                            try reauthorize()
                            return try body(self)
                        }
                    }
                    do {
                        try check()
                        if writing {
                            coordinator.coordinate(writingItemAt: url, options: [], error: &error, byAccessor: access)
                        } else {
                            try DeviceFileSnapshot.withoutHydration {
                                coordinator.coordinate(readingItemAt: url, options: .withoutChanges,
                                                       error: &error, byAccessor: access)
                            }
                        }
                        if let result { continuation.resume(with: result) }
                        else {
                            try check()
                            throw DeviceFileCoordinator.failure(error.map(DeviceFileCloud.reason))
                        }
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { self.stop(.cancelled) }
    }
}

extension DeviceFileCoordinator {
    private typealias Disk = ComponentFileDisk<DeviceDiskFailure>

    func read(_ url: URL, revision: String, allowDownload: Bool, maxBytes: Int) async throws -> Data {
        let ready = try await prepareContent(url, revision: revision, allowDownload: allowDownload, maxBytes: maxBytes)
        guard !ready.isDirectory, !ready.isPackage, let size = ready.byteCount else { throw AppleFailure.unsupported }
        let data = try await DeviceFileAccess(self).run(url, writing: false) { access in
            let current = try provider.inspect(url, iCloud).requiringAccess().metadata
            guard current.revision == ready.revision, current.isLocal, current.state != .conflict,
                  current.byteCount == size, !current.isDirectory, !current.isPackage else { throw AppleFailure.conflict }
            if current.isUbiquitous, NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty != true {
                throw AppleFailure.conflict
            }
            guard let pin = try? ComponentFilePin.choose(url, directory: false), let stamp = pin.version,
                  DeviceFileSnapshot.digest(stamp) == current.revision, size == pin.size else { throw AppleFailure.conflict }
            var bytes = Data()
            while bytes.count < size {
                try access.check()
                guard let chunk = try? pin.chunk(bytes.count..<min(size, bytes.count + (256 << 10))) else {
                    throw AppleFailure.conflict
                }
                bytes.append(chunk)
            }
            let after = try provider.inspect(url, iCloud).requiringAccess().metadata
            guard after.revision == current.revision, after.isLocal, after.state != .conflict else {
                throw AppleFailure.conflict
            }
            return bytes
        }
        try await validate()
        return data
    }

    /// A dedicated opt-in for an explicitly selected Keynote presentation.
    /// The generic pin and attachment paths still reject every .key. No bytes
    /// escape this read unless the complete native archive passes validation.
    func readKeynote(_ url: URL, revision: String) async throws -> Data {
        let data = try await DeviceFileAccess(self).run(url, writing: false) { access in
            let metadata = try DeviceFileSnapshot.inspectKeynote(url, iCloud: iCloud).requiringAccess().metadata
            guard metadata.revision == revision, metadata.isLocal, metadata.state != .conflict,
                  !metadata.isDirectory, let count = metadata.byteCount, count > 0 else { throw AppleFailure.conflict }
            guard count <= IWorkFormat.documentLimit else { throw AppleFailure.tooLarge }
            if metadata.isUbiquitous, NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty != true {
                throw AppleFailure.conflict
            }
            return try ChatAttachmentFiles.withDirectory(in: url.deletingLastPathComponent()) { parent in
                let fd = openat(parent, url.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
                guard fd >= 0 else { throw AppleFailure.unauthorized }
                defer { close(fd) }
                func verify() throws {
                    try access.check()
                    var item = stat()
                    guard fstat(fd, &item) == 0, item.st_mode & S_IFMT == S_IFREG, item.st_nlink == 1,
                          DeviceFileSnapshot.revision(item) == revision else { throw AppleFailure.conflict }
                }
                try verify()
                // A .key may instead be a private key. Check only the ZIP
                // signature before allocating or reading any additional bytes.
                var signature = [UInt8](repeating: 0, count: 4)
                guard count >= 4, pread(fd, &signature, 4, 0) == 4, signature == [0x50, 0x4b, 0x03, 0x04]
                else { throw AppleFailure.invalid }
                var bytes = Data(count: count)
                try bytes.withUnsafeMutableBytes { buffer in
                    var offset = 0
                    while offset < count {
                        try access.check()
                        let n = pread(fd, buffer.baseAddress?.advanced(by: offset), min(count - offset, 256 << 10),
                                      off_t(offset))
                        guard n > 0 else { throw AppleFailure.conflict }
                        offset += n
                    }
                }
                try verify()
                let after = try DeviceFileSnapshot.inspectKeynote(url, iCloud: iCloud).requiringAccess().metadata
                guard after.revision == revision, after.isLocal, after.state != .conflict else {
                    throw AppleFailure.conflict
                }
                return bytes
            }
        }
        try await validate()
        try IWorkFormat.native(data, target: .keynote)
        try await validate()
        return data
    }

    func saveKeynote(_ data: Data, to folder: URL, revision: String, name: String) async throws -> DeviceFileMetadata {
        let keynote = try KeynoteDestination(name)
        try IWorkFormat.native(data, target: .keynote)
        return try await saveCopy(data, to: folder, revision: revision, name: name, keynote: keynote)
    }

    /// A copy is always a new leaf. Coordinate the approved destination, then
    /// verify the installed inode and reopen its bytes under a new read claim.
    func saveCopy(_ data: Data, to folder: URL, revision: String, name: String) async throws -> DeviceFileMetadata {
        guard (try? ComponentFilePin.validate(name)) != nil else { throw AppleFailure.invalid }
        return try await saveCopy(data, to: folder, revision: revision, name: name, keynote: nil)
    }

    private func saveCopy(_ data: Data, to folder: URL, revision: String, name: String,
                          keynote: KeynoteDestination?) async throws -> DeviceFileMetadata {
        try await validate()
        @Sendable func vacant(in parent: Int32) throws {
            if let keynote { try Disk.vacant(keynote, in: parent) }
            else { try Disk.vacant(name, in: parent) }
        }
        let target = folder.appending(path: name, directoryHint: .notDirectory)
        let initial = try provider.inspect(folder, iCloud).requiringAccess().metadata
        guard initial.isDirectory, !initial.isPackage else { throw AppleFailure.unsupported }
        guard initial.revision == revision, initial.state != .conflict else { throw AppleFailure.conflict }
        try requireSpace(data.count, at: folder)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let stamp: String
        do {
            // Never ask an existing document's presenter for write access,
            // even if it would later be rejected by the exclusive rename.
            try ChatAttachmentFiles.withDirectory(in: folder) { try vacant(in: $0) }
            stamp = try await DeviceFileAccess(self).run(target, writing: true) { access in
                let current = try provider.inspect(folder, iCloud).requiringAccess().metadata
                guard current.revision == revision, current.state != .conflict else { throw AppleFailure.conflict }
                let directory = try ComponentFilePin.choose(folder, directory: true)
                return try directory.withParent { parent in
                    var info = stat()
                    guard fstat(parent, &info) == 0, DeviceFileSnapshot.revision(info) == revision else {
                        throw AppleFailure.conflict
                    }
                    try vacant(in: parent)
                    let draft = try Disk.Draft(parent: parent)
                    defer { draft.discard() }
                    try draft.write(data)
                    let verified = try draft.verify(size: data.count, digest: digest)
                    // Draft creation changes the directory's mtime. Recheck
                    // the pinned directory identity and lease before rename.
                    try access.reauthorize()
                    try directory.withParent { actual in
                        guard try provider.inspect(folder, iCloud).requiringAccess().metadata.state != .conflict else {
                            throw AppleFailure.conflict
                        }
                        try access.check()
                        if let keynote {
                            try draft.install(parent: actual, keynote: keynote, verified: verified)
                        } else {
                            try draft.install(parent: actual, name: name, verified: verified, replacing: nil)
                        }
                    }
                    return verified
                }
            }
        } catch let failure as AppleFailure { throw failure }
        catch DeviceDiskFailure.unknown { throw AppleFailure.unknown }
        catch DeviceDiskFailure.conflict { throw AppleFailure.conflict }
        catch DeviceDiskFailure.limit { throw AppleFailure.tooLarge }
        catch DeviceDiskFailure.denied { throw AppleFailure.unauthorized }
        catch { throw AppleFailure.unavailable }

        // From here a missing acknowledgement cannot be treated as a failed
        // write or retried. Never roll back by deleting the destination.
        do {
            try await validate()
            let cloud = iCloud || initial.isUbiquitous
            let installed = try keynote == nil ? DeviceFileSnapshot.inspect(target, iCloud: cloud) :
                DeviceFileSnapshot.inspectKeynote(target, iCloud: cloud)
            // The new leaf may not yet have cloud attributes. Check identity
            // here, then require fresh access on the read and final receipt.
            guard installed.contentStamp == stamp else { throw AppleFailure.unknown }
            let actual: Data
            if keynote != nil {
                actual = try await readKeynote(target, revision: installed.metadata.revision)
            } else {
                actual = try await read(target, revision: installed.metadata.revision, allowDownload: false,
                                        maxBytes: data.count)
            }
            guard actual == data else { throw AppleFailure.unknown }
            let receipt = try keynote == nil ? provider.inspect(target, cloud) :
                DeviceFileSnapshot.inspectKeynote(target, iCloud: cloud)
            guard try receipt.requiringAccess().contentStamp == stamp, receipt.metadata.revision == installed.metadata.revision else {
                throw AppleFailure.unknown
            }
            if receipt.metadata.isUbiquitous, !(await provider.online()) {
                try await validate()
                return receipt.metadata.offlineReceipt()
            }
            return receipt.metadata
        } catch { throw AppleFailure.unknown }
    }
}
