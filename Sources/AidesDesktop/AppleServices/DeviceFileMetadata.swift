import AidesCore
import CryptoKit
import Darwin
import FileProvider
import Foundation

enum DeviceFileState: String, Sendable {
    case local, cloudOnly, downloading, pendingUpload, synced, conflict, error, unknown
}

/// Only these non-path fields may be projected to the Files page. Locality is
/// independent of upload status, and a downloaded copy can be stale.
struct DeviceFileMetadata: Sendable {
    let state: DeviceFileState
    let revision: String
    let byteCount: Int?
    let isDirectory: Bool
    let isPackage: Bool
    let isLocal: Bool
    let isUbiquitous: Bool
    let issue: String?

    /// This inference applies only to a freshly verified local write, never to
    /// directory listings or API copies outside the selected iCloud account.
    func offlineReceipt() -> Self {
        guard isUbiquitous, isLocal, state != .conflict, state != .error else { return self }
        return Self(state: .pendingUpload, revision: revision, byteCount: byteCount,
                    isDirectory: isDirectory, isPackage: isPackage, isLocal: true,
                    isUbiquitous: true, issue: "offline")
    }
}

struct DeviceFileCloud: Sendable {
    var ubiquitous = false
    var dataless = false
    var status: URLUbiquitousItemDownloadingStatus?
    var conflicts: Bool?
    var downloading = false
    var uploading = false
    var uploaded: Bool?
    var issue: String?
    var excluded = false

    var local: Bool {
        !dataless && (!ubiquitous || status == .current || status == .downloaded)
    }

    func state(expectCloud: Bool) -> (DeviceFileState, String?) {
        if conflicts == true { return (.conflict, "refresh") }
        if let issue { return (.error, issue) }
        if excluded { return (.unknown, "iCloudUnavailable") }
        if !ubiquitous {
            if expectCloud { return (.unknown, "iCloudUnavailable") }
            // A third-party File Provider can also have unmaterialized items.
            if dataless { return (.unknown, "download") }
            return (.local, nil)
        }
        if downloading { return (.downloading, nil) }
        if status == .notDownloaded { return (.cloudOnly, "download") }
        if !local { return (.unknown, "refresh") }
        if uploading || uploaded == false { return (.pendingUpload, nil) }
        if status == .downloaded { return (.local, "refresh") }
        if status == .current && uploaded == true && conflicts == false { return (.synced, nil) }
        return (.unknown, "refresh")
    }

    static func reason(_ error: Error) -> String {
        switch error {
        case NSFileProviderError.notAuthenticated, URLError.userAuthenticationRequired: "signIn"
        case CocoaError.fileReadNoPermission, CocoaError.fileWriteNoPermission,
             POSIXError.EACCES, POSIXError.EPERM: "permission"
        case CocoaError.fileWriteOutOfSpace, CocoaError.ubiquitousFileNotUploadedDueToQuota,
             POSIXError.ENOSPC, NSFileProviderError.insufficientQuota: "noSpace"
        case URLError.notConnectedToInternet, URLError.networkConnectionLost,
             POSIXError.ENETDOWN, POSIXError.ENETUNREACH: "offline"
        case CocoaError.ubiquitousFileUbiquityServerNotAvailable,
             CocoaError.ubiquitousFileUnavailable, NSFileProviderError.serverUnreachable: "iCloudUnavailable"
        default: "retry"
        }
    }
}

/// Descriptor checks bracket resource-value lookup. Do not open the leaf, ask
/// NSFileVersion for additional versions or coordinate content just to list it.
struct DeviceFileSnapshot: Sendable {
    let metadata: DeviceFileMetadata
    let contentStamp: String

    /// Local bytes can remain present after the provider revokes access.
    /// Listings may show the recovery state, but content and writes must stop.
    func requiringAccess() throws -> Self {
        switch metadata.issue {
        case "permission", "signIn", "iCloudUnavailable":
            throw DeviceFileCoordinator.failure(metadata.issue)
        default: return self
        }
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func revision(_ value: stat) -> String {
        digest(ComponentFileDisk<DeviceDiskFailure>.stamp(value) + ":\(value.st_ctimespec.tv_sec):\(value.st_ctimespec.tv_nsec)")
    }

    /// The provider can evict a file between inspecting it and opening its
    /// descriptor. Suppress implicit hydration even in that race. This block
    /// is synchronous, thread-local, and never surrounds the explicit request.
    static func withoutHydration<T>(_ body: () throws -> T) throws -> T {
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(kind, scope)
        if previous == IOPOL_MATERIALIZE_DATALESS_FILES_OFF { return try body() }
        guard previous >= 0, setiopolicy_np(kind, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw AppleFailure.unavailable }
        defer { _ = setiopolicy_np(kind, scope, previous) }
        return try body()
    }

    static func inspect(_ url: URL, iCloud: Bool) throws -> Self {
        try withoutHydration { try inspectLocal(url, iCloud: iCloud, keynote: false) }
    }

    static func inspectKeynote(_ url: URL, iCloud: Bool) throws -> Self {
        try withoutHydration { try inspectLocal(url, iCloud: iCloud, keynote: true) }
    }

    private static func inspectLocal(_ url: URL, iCloud: Bool, keynote: Bool) throws -> Self {
        guard url.isFileURL, url.host(percentEncoded: false)?.isEmpty != false, url.baseURL == nil,
              !url.pathComponents.contains(".."), !url.pathComponents.contains("."),
              !url.path.contains("\0"), keynote ? (try? KeynoteDestination(url.lastPathComponent)) != nil :
                (try? ComponentFilePin.validate(url.lastPathComponent)) != nil
        else { throw AppleFailure.invalid }
        do {
            return try ChatAttachmentFiles.withDirectory(in: url.deletingLastPathComponent()) { parent in
                var info = stat()
                guard fstatat(parent, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0
                else { throw AppleFailure.unavailable }
                let directory = info.st_mode & S_IFMT == S_IFDIR
                guard directory || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_size >= 0)
                else { throw AppleFailure.unauthorized }
                var fresh = url
                fresh.removeAllCachedResourceValues()
                let values = try fresh.resourceValues(forKeys: [
                    .isAliasFileKey, .isPackageKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
                    .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemIsDownloadingKey,
                    .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingErrorKey,
                    .ubiquitousItemUploadingErrorKey, .ubiquitousItemIsExcludedFromSyncKey
                ])
                guard values.isAliasFile != true else { throw AppleFailure.unauthorized }
                let facts = DeviceFileCloud(
                    ubiquitous: values.isUbiquitousItem == true,
                    dataless: info.st_flags & UInt32(SF_DATALESS) != 0,
                    status: values.ubiquitousItemDownloadingStatus,
                    conflicts: values.ubiquitousItemHasUnresolvedConflicts,
                    downloading: values.ubiquitousItemIsDownloading == true,
                    uploading: values.ubiquitousItemIsUploading == true,
                    uploaded: values.ubiquitousItemIsUploaded,
                    issue: (values.ubiquitousItemDownloadingError ?? values.ubiquitousItemUploadingError)
                        .map(DeviceFileCloud.reason),
                    excluded: values.ubiquitousItemIsExcludedFromSync == true
                )
                var after = stat()
                let version = revision(info)
                guard fstatat(parent, url.lastPathComponent, &after, AT_SYMLINK_NOFOLLOW) == 0,
                      revision(after) == version else { throw AppleFailure.conflict }
                let (state, issue) = facts.state(expectCloud: iCloud)
                let metadata = DeviceFileMetadata(state: state, revision: version,
                                                  byteCount: directory ? nil : Int(info.st_size),
                                                  isDirectory: directory, isPackage: values.isPackage == true,
                                                  isLocal: facts.local, isUbiquitous: facts.ubiquitous, issue: issue)
                // Hydrating a placeholder can change ctime. Identity, size and
                // modification timestamp must still match the requested file.
                return Self(metadata: metadata, contentStamp: ComponentFileDisk<DeviceDiskFailure>.stamp(info))
            }
        } catch let failure as AppleFailure { throw failure }
        catch { throw AppleFailure.unauthorized }
    }
}

enum DeviceDiskFailure: ComponentDiskFailure {
    case failed, limit, conflict, denied, unknown
}
