import AidesCore
import Darwin
import Foundation
import Synchronization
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
}
