import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditPrivateJournalTests {
    @Test func dataHelpersKeepTheLeaseAndCheckExpectedContent() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        try ProjectEditJournal.access(directory: directory, workspace: id, create: true) { journal in
            let bytes = Data("verified".utf8), name = "test.batch"
            try journal.saveData(bytes, name: name, inserting: true)
            #expect(try journal.readData(name) == bytes)
            #expect(try journal.dataNames() == [name])
            #expect(throws: (any Error).self) { try journal.saveData(bytes, name: "../test", inserting: true) }
            #expect(throws: (any Error).self) { try journal.readData(name, limit: bytes.count - 1) }
            #expect(throws: (any Error).self) { try journal.removeData(name, matching: Data()) }
            #expect(throws: (any Error).self) { try journal.saveData(bytes, name: name, inserting: true) }
            #expect(throws: (any Error).self) {
                try ProjectEditJournal.access(directory: directory, workspace: id, create: false) { _ in true }
            }
            try journal.removeData(name, matching: bytes)
            #expect(try journal.readData(name) == nil)
        }
    }
}
