import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct IWorkDiskTests {
    @Test func onlyDedicatedKeynoteCoordinatorAcceptsVerifiedDeck() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let deck = try IWorkArchive.store(SyntheticKeynote.members().map { ($0.key, $0.value) })
        let files = DeviceFileCoordinator(check: {})
        let output = sample.root.appending(path: "Demo.key")
        let rootRevision = try DeviceFileCoordinator.metadata(sample.root).revision
        await #expect(throws: AppleFailure.invalid) {
            try await files.saveCopy(deck, to: sample.root, revision: rootRevision, name: "Demo.key")
        }
        let result = try await files.saveKeynote(deck, to: sample.root, revision: rootRevision, name: "Demo.key")
        #expect(result.state == .local)
        #expect(try await files.readKeynote(output, revision: result.revision) == deck)
        #expect(throws: (any Error).self) { try ComponentFilePin.choose(output, directory: false) }
        #expect(throws: (any Error).self) { try ChatAttachmentFiles.validate(name: "Demo.key") }
        #expect(throws: AppleFailure.invalid) { try DeviceFileCoordinator.metadata(output) }
        let revision = try DeviceFileCoordinator.metadata(sample.root).revision
        await #expect(throws: AppleFailure.conflict) {
            try await files.saveKeynote(deck, to: sample.root, revision: revision, name: "DEMO.key")
        }
        #expect(try Data(contentsOf: output) == deck)
        for bad in ["../Demo.key", "id_rsa.key", "secrets.key", ".env.key", "secret.pem.key", "Demo.txt"] {
            #expect(throws: (any Error).self) { try KeynoteDestination(bad) }
        }
    }

    @Test func badKeyAndStaleRevisionsNeverReachStage() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let files = DeviceFileCoordinator(check: {})
        let item = sample.root.appending(path: "Demo.key")
        let key = Data("synthetic non-presentation".utf8)
        let revision = try DeviceFileCoordinator.metadata(sample.root).revision
        await #expect(throws: AppleFailure.invalid) {
            try await files.saveKeynote(key, to: sample.root, revision: revision, name: "Demo.key")
        }
        #expect(!FileManager.default.fileExists(atPath: item.path))
        try key.write(to: item)
        let current = try DeviceFileSnapshot.inspectKeynote(item, iCloud: false).metadata
        await #expect(throws: AppleFailure.invalid) { try await files.readKeynote(item, revision: current.revision) }
        try Data("new".utf8).write(to: item)
        await #expect(throws: AppleFailure.conflict) { try await files.readKeynote(item, revision: current.revision) }
        let link = sample.root.appending(path: "Hard.key")
        try FileManager.default.linkItem(at: item, to: link)
        #expect(throws: AppleFailure.unauthorized) { try DeviceFileSnapshot.inspectKeynote(link, iCloud: false) }
    }
}
