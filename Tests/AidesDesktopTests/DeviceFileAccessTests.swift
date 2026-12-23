import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesDesktop

struct DeviceFileAccessTests {
    typealias Files = DeviceFileCoordinator
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let original = Data("Only this synthetic document. 合成文档".utf8)

    private func setup() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appending(path: "report.txt", directoryHint: .notDirectory)
        try original.write(to: file)
        return file
    }

    private func cleanup() throws { try FileManager.default.removeItem(at: directory) }

    @Test func metadataAndCoordinatedReadsCannotImplicitlyHydrateEvictedFiles() throws {
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(kind, scope)
        #expect(throws: AppleFailure.conflict) {
            try DeviceFileSnapshot.withoutHydration {
                #expect(getiopolicy_np(kind, scope) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
                try DeviceFileSnapshot.withoutHydration {
                    #expect(getiopolicy_np(kind, scope) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
                }
                throw AppleFailure.conflict
            }
        }
        #expect(getiopolicy_np(kind, scope) == previous)
    }

    @Test func localReadAndExclusiveCopyReopenTheActualContents() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let files = Files(check: {})
        let source = try Files.metadata(file)
        #expect(source.state == .local)
        #expect(source.byteCount == original.count)
        #expect(source.revision.count == 64)
        let bytes = try await files.read(file, revision: source.revision, allowDownload: false, maxBytes: 100)
        let folder = try Files.metadata(directory)
        let receipt = try await files.saveCopy(bytes, to: directory, revision: folder.revision, name: "Copy 文档.txt")
        let output = directory.appending(path: "Copy 文档.txt")
        #expect(receipt.state == .local)
        #expect(receipt.revision == (try Files.metadata(output)).revision)
        #expect(try Data(contentsOf: output) == original)
        #expect(try Data(contentsOf: file) == original)
        #expect(try Files.metadata(file).revision == source.revision)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
    }

    @Test func staleReferencesAndCaseCollisionsPreserveBothDocuments() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let files = Files(check: {})
        let old = try Files.metadata(file)
        let folder = try Files.metadata(directory)
        let edited = Data("edited elsewhere".utf8)
        try edited.write(to: file, options: .atomic)
        await #expect(throws: AppleFailure.conflict) {
            try await files.read(file, revision: old.revision, allowDownload: false, maxBytes: 100)
        }
        await #expect(throws: AppleFailure.conflict) {
            try await files.saveCopy(original, to: directory, revision: folder.revision, name: "other.txt")
        }
        for name in ["report.txt", "REPORT.txt"] {
            await #expect(throws: AppleFailure.conflict) {
                try await files.saveCopy(original, to: directory, revision: Files.metadata(directory).revision, name: name)
            }
        }
        #expect(try Data(contentsOf: file) == edited)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["report.txt"])
    }

    @Test func refusesLinksPathsAndPackagesAsByteStreams() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let files = Files(check: {})
        let package = directory.appending(path: "Example.pages", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        let info = try Files.metadata(package)
        #expect(info.isPackage && info.isDirectory)
        let ready = try await files.prepareContent(package, revision: info.revision, allowDownload: false, maxBytes: 100)
        #expect(ready.isPackage && ready.byteCount == nil)
        await #expect(throws: AppleFailure.unsupported) {
            try await files.read(package, revision: info.revision, allowDownload: false, maxBytes: 100)
        }
        await #expect(throws: AppleFailure.unsupported) {
            try await files.saveCopy(original, to: package, revision: info.revision, name: "inside.txt")
        }
        let alias = directory.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        #expect(throws: AppleFailure.unauthorized) { try Files.metadata(alias) }
        let hard = directory.appending(path: "hard")
        try FileManager.default.linkItem(at: file, to: hard)
        #expect(throws: AppleFailure.unauthorized) { try Files.metadata(hard) }
        for name in ["../escape.txt", "a/b", ".aides-save-test", "secrets", "unsafe.key"] {
            await #expect(throws: AppleFailure.invalid) {
                try await files.saveCopy(original, to: directory, revision: Files.metadata(directory).revision, name: name)
            }
        }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func midWriteRevocationDiscardsOnlyTheDraft() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let files = Files(check: {
            let items = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            if items.contains(where: { $0.hasPrefix(".aides-save-") }) { throw AppleFailure.revoked }
        })
        await #expect(throws: AppleFailure.revoked) {
            try await files.saveCopy(original, to: directory, revision: Files.metadata(directory).revision, name: "copy.txt")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["report.txt"])
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func providerRevocationWhileStagingRemovesOnlyTheDraft() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let provider = DeviceFileProvider(inspect: { url, _ in
            let snapshot = try DeviceFileSnapshot.inspect(url, iCloud: false)
            let info = snapshot.metadata
            guard info.isDirectory,
                  try FileManager.default.contentsOfDirectory(atPath: url.path).contains(where: { $0.hasPrefix(".aides-save-") })
            else { return snapshot }
            let denied = DeviceFileMetadata(state: .error, revision: info.revision, byteCount: nil,
                isDirectory: true, isPackage: false, isLocal: true, isUbiquitous: true, issue: "permission")
            return DeviceFileSnapshot(metadata: denied, contentStamp: snapshot.contentStamp)
        })
        let files = Files(provider: provider, check: {})
        await #expect(throws: AppleFailure.unauthorized) {
            try await files.saveCopy(original, to: directory, revision: Files.metadata(directory).revision, name: "copy.txt")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["report.txt"])
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func lostLeaseAfterRenameIsUnknownAndNeverReplayed() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let target = directory.appending(path: "copy.txt")
        let files = Files(check: {
            if FileManager.default.fileExists(atPath: target.path) { throw AppleFailure.offline }
        })
        await #expect(throws: AppleFailure.unknown) {
            try await files.saveCopy(original, to: directory, revision: Files.metadata(directory).revision, name: "copy.txt")
        }
        #expect(try Data(contentsOf: target) == original)
        #expect(try Data(contentsOf: file) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
    }

    @Test func changedDestinationBeforeReadbackSurvivesUncertainReceipt() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let target = directory.appending(path: "review.txt")
        let external = Data("Other device's new revision".utf8)
        let files = Files(check: {
            if FileManager.default.fileExists(atPath: target.path) {
                try external.write(to: target, options: .atomic)
            }
        })
        await #expect(throws: AppleFailure.unknown) {
            try await files.saveCopy(original, to: directory, revision: Files.metadata(directory).revision, name: "review.txt")
        }
        #expect(try Data(contentsOf: target) == external)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func competingCopiesNeverReplaceTheWinner() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let destination = directory.appending(path: "race.txt")
        let revision = try Files.metadata(directory).revision
        let winner = try await withThrowingTaskGroup(of: Data?.self) { group in
            for data in [Data("left".utf8), Data("right".utf8)] {
                group.addTask {
                    do {
                        _ = try await Files(check: {}).saveCopy(data, to: directory, revision: revision, name: "race.txt")
                        return data
                    } catch AppleFailure.conflict { return nil }
                }
            }
            var writes = [Data]()
            for try await result in group { if let result { writes.append(result) } }
            #expect(writes.count == 1)
            return try #require(writes.first)
        }
        #expect(try Data(contentsOf: destination) == winner)
        #expect(try Data(contentsOf: file) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
    }

    @Test func offlineReceiptRequiresAPositiveICloudSignal() async throws {
        let file = try setup()
        defer { try? cleanup() }
        let local = try Files.metadata(file)
        #expect(local.offlineReceipt().state == .local)
        let unknown = try Files.metadata(file, iCloud: true)
        #expect(unknown.state == .unknown && unknown.offlineReceipt().state == .unknown)
        // Keep normal local metadata for the byte comparison. Inject a stale
        // cloud confirmation only at receipt time for the newly saved file.
        let provider = DeviceFileProvider(inspect: { url, expected in
            let snapshot = try DeviceFileSnapshot.inspect(url, iCloud: false)
            let value = snapshot.metadata
            let parent = value.isDirectory
            guard parent || expected else { return snapshot }
            let cloud = DeviceFileMetadata(state: .synced, revision: value.revision, byteCount: value.byteCount,
                                           isDirectory: parent, isPackage: false, isLocal: true,
                                           isUbiquitous: true, issue: nil)
            return DeviceFileSnapshot(metadata: cloud, contentStamp: snapshot.contentStamp)
        }, online: { false })
        let receipt = try await Files(provider: provider, check: {})
            .saveCopy(original, to: directory, revision: Files.metadata(directory).revision, name: "offline.txt")
        #expect(receipt.isLocal)
        #expect(receipt.state == .pendingUpload && receipt.issue == "offline")
    }
}
