import AidesCore
import Foundation
import Network

/// Only the execution Mac queries the provider. These dependencies let tests
/// exercise placeholder transitions without accessing a person's cloud drive.
struct DeviceFileProvider: Sendable {
    var inspect: @Sendable (URL, Bool) throws -> DeviceFileSnapshot = DeviceFileSnapshot.inspect
    var capacity: @Sendable (URL) throws -> Int64 = { url in
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values = try fresh.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        guard let bytes = values.volumeAvailableCapacity else { throw AppleFailure.unavailable }
        return Int64(bytes)
    }
    var start: @Sendable (URL) throws -> Void = { url in
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
    }
    var online: @Sendable () async -> Bool = {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        for await path in monitor { return path.status != .unsatisfied }
        return false
    }
}

struct DeviceFileCoordinator: Sendable {
    let iCloud: Bool
    let expires: Date
    let provider: DeviceFileProvider
    let progress: @Sendable (DeviceFileMetadata) async -> Void
    let check: @Sendable () async throws -> Void

    init(iCloud: Bool = false, expires: Date = Date().addingTimeInterval(45),
         provider: DeviceFileProvider = .init(),
         progress: @escaping @Sendable (DeviceFileMetadata) async -> Void = { _ in },
         check: @escaping @Sendable () async throws -> Void) {
        self.iCloud = iCloud
        self.expires = expires
        self.provider = provider
        self.progress = progress
        self.check = check
    }

    static func metadata(_ url: URL, iCloud: Bool = false) throws -> DeviceFileMetadata {
        try DeviceFileSnapshot.inspect(url, iCloud: iCloud).metadata
    }

    func validate() async throws {
        guard !Task.isCancelled else { throw AppleFailure.cancelled }
        guard expires > Date() else { throw AppleFailure.timeout }
        do { try await check() }
        catch let error as AppleFailure { throw error }
        catch is CancellationError { throw AppleFailure.cancelled }
        catch { throw AppleFailure.revoked }
        guard !Task.isCancelled else { throw AppleFailure.cancelled }
        guard expires > Date() else { throw AppleFailure.timeout }
    }

    func requireSpace(_ bytes: Int, at url: URL) throws {
        guard bytes >= 0, let remaining = try? provider.capacity(url) else { throw AppleFailure.unavailable }
        guard remaining >= Int64(bytes) else { throw AppleFailure.tooLarge }
    }

    static func failure(_ issue: String?) -> AppleFailure {
        switch issue {
        case "noSpace": .tooLarge
        case "offline": .offline
        case "permission", "signIn": .unauthorized
        default: .unavailable
        }
    }

    /// A regular read never initiates hydration without explicit intent. After
    /// cancelling, macOS may keep its shared download. Evicting it would remove
    /// another client's local copy and is not a cancellation mechanism.
    func prepareContent(_ url: URL, revision: String, allowDownload: Bool, maxBytes: Int) async throws -> DeviceFileMetadata {
        try await validate()
        let initial = try provider.inspect(url, iCloud).requiringAccess()
        let file = initial.metadata
        guard file.revision == revision else { throw AppleFailure.conflict }
        guard !file.isDirectory || file.isPackage else { throw AppleFailure.unsupported }
        guard maxBytes >= 0, (file.byteCount ?? 0) <= maxBytes else { throw AppleFailure.tooLarge }
        guard file.state != .conflict else { throw AppleFailure.conflict }
        if file.isLocal {
            try await validate()
            let verified = try provider.inspect(url, iCloud).requiringAccess().metadata
            guard verified.revision == revision, verified.state != .conflict, verified.isLocal,
                  verified.isUbiquitous == file.isUbiquitous else { throw AppleFailure.conflict }
            return verified
        }
        guard file.isUbiquitous, allowDownload else { throw Self.failure(file.issue) }
        guard let size = file.byteCount else { throw AppleFailure.unavailable }
        guard file.state == .cloudOnly || file.state == .downloading ||
              (file.state == .error && ["retry", "offline", "noSpace"].contains(file.issue))
        else { throw Self.failure(file.issue) }
        guard await provider.online() else { throw AppleFailure.offline }
        try await validate()
        try requireSpace(size, at: url)
        let current = try provider.inspect(url, iCloud).requiringAccess().metadata
        guard current.revision == revision, current.isUbiquitous, current.state != .conflict else {
            throw AppleFailure.conflict
        }
        if !current.isLocal && current.state != .downloading {
            guard current.state == file.state && current.issue == file.issue else { throw AppleFailure.conflict }
            do { try provider.start(url) }
            catch { throw Self.failure(DeviceFileCloud.reason(error)) }
        }

        var last: DeviceFileState?
        while true {
            try await validate()
            let snapshot = try provider.inspect(url, iCloud).requiringAccess()
            let status = snapshot.metadata
            guard snapshot.contentStamp == initial.contentStamp, status.isUbiquitous,
                  status.byteCount == size, status.state != .conflict else { throw AppleFailure.conflict }
            if status.state != last {
                last = status.state
                await progress(status)
            }
            if status.isLocal {
                try await validate()
                let verified = try provider.inspect(url, iCloud).requiringAccess().metadata
                guard verified.revision == status.revision, verified.isUbiquitous,
                      verified.isLocal, verified.state != .conflict else { throw AppleFailure.conflict }
                return verified
            }
            if status.state == .error { throw Self.failure(status.issue) }
            guard await provider.online() else { throw AppleFailure.offline }
            let remaining = expires.timeIntervalSinceNow
            guard remaining > 0 else { throw AppleFailure.timeout }
            do { try await Task.sleep(for: .seconds(min(0.4, remaining))) }
            catch { throw AppleFailure.cancelled }
        }
    }
}
