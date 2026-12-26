import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

private final class ArtifactFixture: Sendable {
    let workspaceID = UUID()
    let chatID = UUID()
    let areaID = UUID()
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var files: ArtifactFiles { ArtifactFiles(directory: directory) }
    var folder: URL { directory.appending(path: ArtifactFiles.folderName).appending(path: workspaceID.uuidString) }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func prepare(_ text: String, base: ArtifactRecord? = nil, expires: Date? = nil) throws -> PreparedArtifact {
        try files.prepare(data: Data(text.utf8), format: .text, workspaceID: workspaceID,
                          chatID: chatID, messageID: UUID(), areaID: areaID, projectID: nil,
                          source: .generated, expiresAt: expires, replacing: base)
    }

    func leaf(_ record: ArtifactRecord) -> URL { folder.appending(path: record.blobID.uuidString + ".blob") }

    func makeStore() throws -> StateStore<ServerState> {
        var state = ServerState()
        state.workspaceID = workspaceID
        return try StateStore(directory: directory, defaultState: state)
    }
}

private actor RevisionIndex {
    var rows = [UUID: ArtifactRecord]()
    func commit(_ item: PreparedArtifact) throws { try item.insert(into: &rows) }
}

@Test func artifactConcurrentEditsHaveOneWinnerAndPreserveOldVersions() async throws {
    let fixture = try ArtifactFixture()
    let index = RevisionIndex()
    let original = try fixture.prepare("v1")
    try await index.commit(original)
    let base = original.record
    let results = try await withThrowingTaskGroup(of: ArtifactRecord?.self) { group in
        for i in 0..<8 {
            group.addTask {
                let edit = try fixture.prepare("edit \(i)", base: base)
                do { try await index.commit(edit); return edit.record }
                catch ArtifactFileError.conflict { return nil }
            }
        }
        var winners = [ArtifactRecord]()
        for try await value in group {
            if let value { winners.append(value) }
        }
        return winners
    }
    #expect(results.count == 1)
    let latest = try #require(results.first)
    #expect(latest.ref == ArtifactRef(id: base.ref.id, revision: 2))
    #expect(latest.blobID != base.blobID)
    #expect(try fixture.files.read(base) == Data("v1".utf8))
    let restored = try fixture.prepare("v1", base: latest)
    try await index.commit(restored)
    #expect(restored.record.ref == ArtifactRef(id: base.ref.id, revision: 3))
    #expect(try fixture.files.read(restored.record) == fixture.files.read(base))
    #expect(try fixture.files.read(latest) != fixture.files.read(base))
    #expect(await index.rows.count == 3)
}

@Test func artifactEditingCannotChangeScopeOrExtendLifetime() throws {
    let fixture = try ArtifactFixture()
    let deadline = Date.now.addingTimeInterval(600)
    let base = try fixture.prepare("one", expires: deadline).record
    #expect(throws: ArtifactFileError.conflict) {
        try fixture.files.prepare(data: Data("two".utf8), format: .text, workspaceID: fixture.workspaceID,
                                  chatID: UUID(), messageID: UUID(), areaID: fixture.areaID,
                                  projectID: nil, source: .generated, replacing: base)
    }
    #expect(throws: ArtifactFileError.conflict) {
        try fixture.prepare("two", base: base, expires: deadline.addingTimeInterval(600))
    }
    #expect(try fixture.prepare("two", base: base).record.expiresAt == deadline)
    #expect(throws: ArtifactFileError.expired) { try fixture.prepare("old", expires: .distantPast) }
}

@Test func artifactChangedAfterPreparationIsNotCommittedOrRead() throws {
    let fixture = try ArtifactFixture()
    let pending = try fixture.prepare("one")
    let file = fixture.leaf(pending.record)
    var index = [UUID: ArtifactRecord]()
    try Data("two".utf8).write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    #expect(throws: ArtifactFileError.self) { try pending.insert(into: &index) }
    #expect(index.isEmpty)
    #expect(throws: ArtifactFileError.invalid) { try fixture.files.read(pending.record) }
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: fixture.directory)
    #expect(throws: ArtifactFileError.unavailable) { try fixture.files.read(pending.record) }
}

@Test func artifactSymlinksAndHardLinksAreNotFollowed() async throws {
    let fixture = try ArtifactFixture()
    let root = fixture.directory.appending(path: ArtifactFiles.folderName)
    try FileManager.default.createSymbolicLink(at: root, withDestinationURL: fixture.directory)
    #expect(throws: ArtifactFileError.unavailable) { try fixture.prepare("never") }
    try FileManager.default.removeItem(at: root)
    let record = try fixture.prepare("one").record
    let file = fixture.leaf(record)
    let alternate = fixture.directory.appending(path: "other")
    try FileManager.default.linkItem(at: file, to: alternate)
    #expect(throws: ArtifactFileError.unavailable) { try fixture.files.read(record) }
    let store = try fixture.makeStore()
    #expect(try await store.collectArtifactFiles(directory: fixture.directory) == 0)
    #expect(FileManager.default.fileExists(atPath: file.path))
}

@Test func artifactGCProtectsLiveWritersAndSweepsRolledBackFiles() async throws {
    let fixture = try ArtifactFixture()
    let store = try fixture.makeStore()
    func failedTransaction() async throws {
        let item = try fixture.prepare("uncommitted")
        #expect(try await store.collectArtifactFiles(directory: fixture.directory) == 0)
        #expect(try fixture.files.read(item.record) == Data("uncommitted".utf8))
        do {
            try await store.update { state -> Void in
                try item.insert(into: &state.artifacts)
                throw CancellationError()
            }
            Issue.record("Unfinished index mutation unexpectedly committed")
        } catch is CancellationError {}
    }
    try await failedTransaction()
    #expect(await store.snapshot().artifacts.isEmpty)
    let stale = fixture.folder.appending(path: UUID().uuidString + ".tmp")
    let unknown = fixture.folder.appending(path: "keep")
    for url in [stale, unknown] {
        #expect(FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8),
                                               attributes: [.posixPermissions: 0o600]))
    }
    let restarted = try fixture.makeStore()
    #expect(try await restarted.collectArtifactFiles(directory: fixture.directory) == 2)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path) == ["keep"])
    #expect(try await restarted.collectArtifactFiles(directory: fixture.directory) == 0)
}

@Test func artifactCommittedWithArchivedMessageSurvivesReopenAndCollection() async throws {
    let fixture = try ArtifactFixture()
    func saveMessage() async throws -> UUID {
        let store = try fixture.makeStore()
        let prepared = try fixture.files.prepare(data: Data("durable".utf8), format: .text,
                                                 workspaceID: fixture.workspaceID, chatID: fixture.chatID,
                                                 messageID: UUID(), areaID: nil, projectID: nil, source: .generated)
        try await store.update { state in
            var chat = Chat(title: "Test", role: .secretary, id: fixture.chatID)
            let block = MessageBlock(id: "file", kind: "file", fallback: "Summary", artifact: prepared.record.ref)
            chat.messages = [Message("Summary", role: .assistant, id: prepared.record.messageID,
                                     presentation: .init(blocks: [block]))]
            chat.archivedAt = .now
            state.app.chats.append(chat)
            try prepared.insert(into: &state.artifacts)
            state.revise()
        }
        return prepared.record.blobID
    }
    let stale = try fixture.makeStore()
    let blobID = try await saveMessage()
    #expect(try await stale.collectArtifactFiles(directory: fixture.directory) == 0)
    let reopened = try fixture.makeStore()
    let restored = await reopened.snapshot()
    let record = try #require(restored.artifacts[blobID])
    #expect(try await reopened.collectArtifactFiles(directory: fixture.directory) == 0)
    #expect(try fixture.files.read(record) == Data("durable".utf8))
    try await reopened.update { state in
        state.app.chats.removeAll { $0.id == fixture.chatID }
        state.revise()
    }
    #expect(try await reopened.collectArtifactFiles(directory: fixture.directory) == 1)
    #expect(throws: ArtifactFileError.unavailable) { try fixture.files.read(record) }
}
