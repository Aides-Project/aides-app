import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesDesktop

struct DeviceFileCoordinatorTests {
    typealias Files = DeviceFileCoordinator
    let item = URL(filePath: "/private/tmp/synthetic-cloud-item.txt", directoryHint: .notDirectory)

    @Test func cloudSignalsDoNotConflateLocalWithUploaded() {
        var cloud = DeviceFileCloud()
        #expect(cloud.state(expectCloud: false).0 == .local)
        #expect(cloud.state(expectCloud: true).0 == .unknown)
        cloud.dataless = true
        #expect(!cloud.local)
        #expect(cloud.state(expectCloud: false).0 == .unknown)
        cloud.ubiquitous = true
        cloud.status = .notDownloaded
        #expect(cloud.state(expectCloud: true).0 == .cloudOnly)
        cloud.downloading = true
        #expect(cloud.state(expectCloud: true).0 == .downloading)
        cloud.downloading = false
        cloud.dataless = false
        cloud.status = .downloaded
        cloud.uploaded = true
        #expect(cloud.local)
        #expect(cloud.state(expectCloud: true).0 == .local)
        cloud.status = .current
        #expect(cloud.state(expectCloud: true).0 == .unknown)
        cloud.conflicts = false
        #expect(cloud.state(expectCloud: true).0 == .synced)
        cloud.excluded = true
        #expect(cloud.state(expectCloud: true).0 == .unknown)
        cloud.excluded = false
        cloud.uploading = true
        #expect(cloud.state(expectCloud: true).0 == .pendingUpload)
        cloud.uploading = false
        cloud.uploaded = false
        #expect(cloud.state(expectCloud: true).0 == .pendingUpload)
        cloud.issue = "noSpace"
        #expect(cloud.state(expectCloud: true).0 == .error)
        #expect(cloud.local)
        cloud.conflicts = true
        #expect(cloud.state(expectCloud: true).0 == .conflict)
        #expect(DeviceFileCloud.reason(CocoaError(.fileReadNoPermission)) == "permission")
        #expect(DeviceFileCloud.reason(URLError(.userAuthenticationRequired)) == "signIn")
        #expect(DeviceFileCloud.reason(POSIXError(.ENOSPC)) == "noSpace")
        #expect(DeviceFileCloud.reason(URLError(.notConnectedToInternet)) == "offline")
        #expect(DeviceFileCloud.reason(CocoaError(.ubiquitousFileUnavailable)) == "iCloudUnavailable")
    }

    private final class Placeholder: Sendable {
        let active = Mutex(false)
        let states = Mutex<[DeviceFileState]>([])
        let checks = Mutex(0)
        let network = Mutex(true)
        let current = Mutex<DeviceFileState>(.cloudOnly)
        let stamp = Mutex("selected")

        func coordinator(capacity: Int64 = 10, expires: Date = Date().addingTimeInterval(5),
                         onProgress: @escaping @Sendable (DeviceFileState) -> Void = { _ in },
                         check: @escaping @Sendable () throws -> Void = {}) -> Files {
            let provider = DeviceFileProvider(inspect: { [self] _, _ in
                let state = current.withLock { $0 }
                let local = [.local, .pendingUpload, .synced].contains(state)
                let metadata = DeviceFileMetadata(state: state, revision: local ? "after" : "before",
                                                 byteCount: 10, isDirectory: false, isPackage: false,
                                                 isLocal: local, isUbiquitous: true, issue: nil)
                return DeviceFileSnapshot(metadata: metadata, contentStamp: stamp.withLock { $0 })
            }, capacity: { _ in capacity }, start: { [self] _ in
                active.withLock { $0 = true }
                current.withLock { $0 = .downloading }
            }, online: { [self] in network.withLock { $0 } })
            return Files(iCloud: true, expires: expires, provider: provider, progress: { [self] file in
                states.withLock { $0.append(file.state) }
                onProgress(file.state)
            }, check: { [self] in checks.withLock { $0 += 1 }; try check() })
        }
    }

    @Test func intentCapacityAndNetworkGateDownload() async throws {
        let cloud = Placeholder()
        await #expect(throws: AppleFailure.unavailable) {
            try await cloud.coordinator().prepareContent(item, revision: "before", allowDownload: false, maxBytes: 10)
        }
        await #expect(throws: AppleFailure.tooLarge) {
            try await cloud.coordinator(capacity: 9).prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10)
        }
        await #expect(throws: AppleFailure.tooLarge) {
            try await cloud.coordinator().prepareContent(item, revision: "before", allowDownload: true, maxBytes: 9)
        }
        cloud.network.withLock { $0 = false }
        await #expect(throws: AppleFailure.offline) {
            try await cloud.coordinator().prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10)
        }
        cloud.current.withLock { $0 = .pendingUpload }
        let local = try await cloud.coordinator().prepareContent(item, revision: "after", allowDownload: false, maxBytes: 10)
        #expect(local.state == .pendingUpload)
        #expect(!cloud.active.withLock { $0 })
    }

    @Test func progressAndRevalidationOnHydration() async throws {
        let cloud = Placeholder()
        let coordinator = cloud.coordinator(onProgress: { _ in cloud.current.withLock { $0 = .synced } })
        let file = try await coordinator.prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10)
        #expect(file.revision == "after")
        #expect(cloud.states.withLock { $0 } == [.downloading, .synced])
        #expect(cloud.checks.withLock { $0 } >= 4)
    }

    @Test func lostNetworkOrExpiredLeaseStopTheWait() async {
        let cloud = Placeholder()
        let download = cloud.coordinator(onProgress: { _ in cloud.network.withLock { $0 = false } })
        await #expect(throws: AppleFailure.offline) {
            try await download.prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10)
        }
        cloud.network.withLock { $0 = true }
        await #expect(throws: AppleFailure.timeout) {
            try await cloud.coordinator(expires: .now.addingTimeInterval(0.05))
                .prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10)
        }
        await #expect(throws: AppleFailure.revoked) {
            try await cloud.coordinator(check: { throw AppleFailure.revoked })
                .prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10)
        }
    }

    @Test func revokedOrModifiedOnCompletionDiscardsResult() async {
        for error in [AppleFailure.conflict, .revoked] {
            let cloud = Placeholder()
            let download = cloud.coordinator(onProgress: { _ in
                cloud.current.withLock { $0 = .local }
                if error == .conflict { cloud.stamp.withLock { $0 = "different" } }
            }, check: {
                if error == .revoked && cloud.active.withLock({ $0 }) { throw AppleFailure.revoked }
            })
            await #expect(throws: error) {
                try await download.prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10)
            }
        }
    }

    @Test func localBytesNeverOverrideAProviderAccessFailure() async throws {
        for issue in ["permission", "signIn", "iCloudUnavailable"] {
            let provider = DeviceFileProvider(inspect: { _,_ in
                let metadata = DeviceFileMetadata(state: .error, revision: "same", byteCount: 10,
                    isDirectory: false, isPackage: false, isLocal: true, isUbiquitous: true, issue: issue)
                return DeviceFileSnapshot(metadata: metadata, contentStamp: "original")
            }, start: { _ in Issue.record("Unexpected hydration") }, online: { false })
            let expected: AppleFailure = issue == "iCloudUnavailable" ? .unavailable : .unauthorized
            await #expect(throws: expected) {
                try await Files(iCloud: true, provider: provider, check: {})
                    .prepareContent(item, revision: "same", allowDownload: false, maxBytes: 10)
            }
        }
    }

    @Test func losingPermissionAtTheFinalHydrationCheckDiscardsTheResult() async {
        let stage = Mutex(0)
        let provider = DeviceFileProvider(inspect: { _,_ in
            let step = stage.withLock { $0 }
            let metadata = DeviceFileMetadata(state: step == 0 ? .cloudOnly : step == 1 ? .synced : .error,
                revision: step == 0 ? "before" : "after", byteCount: 10,
                isDirectory: false, isPackage: false, isLocal: step != 0, isUbiquitous: true,
                issue: step == 2 ? "permission" : nil)
            return DeviceFileSnapshot(metadata: metadata, contentStamp: "selected")
        }, capacity: { _ in 10 }, start: { _ in stage.withLock { $0 = 1 } }, online: { true })
        let files = Files(iCloud: true, provider: provider, progress: { _ in stage.withLock { $0 = 2 } }, check: {})
        await #expect(throws: AppleFailure.unauthorized) {
            try await files.prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10)
        }
        #expect(stage.withLock { $0 } == 2)
    }

    @Test func cancellationStopsWaitingWithoutEviction() async throws {
        let cloud = Placeholder()
        let stream = AsyncStream.makeStream(of: DeviceFileState.self)
        let download = cloud.coordinator(onProgress: { state in stream.continuation.yield(state) })
        let task = Task { try await download.prepareContent(item, revision: "before", allowDownload: true, maxBytes: 10) }
        for await state in stream.stream {
            #expect(state == .downloading)
            task.cancel()
            break
        }
        await #expect(throws: AppleFailure.cancelled) { try await task.value }
        #expect(cloud.active.withLock { $0 })
    }
}
