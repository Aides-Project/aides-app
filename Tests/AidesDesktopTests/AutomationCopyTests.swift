import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AutomationCopyTests {
    @Test func onlyValidatedOutputCanBecomeAReopenCandidate() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let output = root.appendingPathComponent("new.pages")
        let payload = Data([0x50, 0x4b, 3, 4, 5])
        let check = AutomationVerification { bytes in
            guard bytes == payload else { throw AppleFailure.invalid }
        }
        let validator = AutomationFile.verification(output, check)
        let destination = AutomationFile.output(output)
        let pins = try AutomationFiles([destination, validator], target: .pages)
        let missing = try AutomationFiles([destination], target: .pages)
        let duplicate = try AutomationFiles([destination, validator, validator], target: .pages)
        let noDestination = try AutomationFiles([validator], target: .pages)
        try payload.write(to: output)
        for bad in [missing, duplicate, noDestination] {
            #expect(throws: AppleFailure.unauthorized) { try bad.savedCopy(output, target: .pages) }
        }
        let copy = try pins.savedCopy(output, target: .pages)
        #expect(try copy.bytes() == payload)
        try Data([0x50, 0x4b, 3, 4, 6]).write(to: output)
        #expect(throws: AppleFailure.conflict) { try copy.requireUnchanged() }
        #expect(throws: AppleFailure.invalid) { try pins.savedCopy(output, target: .pages) }
        try payload.write(to: output, options: .atomic)
        #expect(throws: AppleFailure.conflict) { try copy.bytes() }
    }

    @Test func replacedDirectoryCannotSupplyAnOutput() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let stage = root.appendingPathComponent("stage")
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let output = stage.appendingPathComponent("new.key")
        let pins = try AutomationFiles([.output(output), .verification(output, AutomationVerification { _ in
            Issue.record("Must not read from a replacement directory")
        })], target: .keynote)
        try fm.moveItem(at: stage, to: root.appendingPathComponent("original"))
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        try Data([0x50, 0x4b, 3, 4]).write(to: output)
        #expect(throws: AppleFailure.conflict) { try pins.savedCopy(output, target: .keynote) }
    }
}
