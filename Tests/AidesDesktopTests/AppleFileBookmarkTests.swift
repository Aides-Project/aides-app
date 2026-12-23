import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesDesktop

final class FileDeviceSample: Sendable {
    let storage = Mutex<[String: Data]>([:])
    let workspace = UUID()
    let target = UUID()
    let origin = UUID()
    let area = UUID()
    let installation = UUID()
    let binding = UUID()
    let generation = UUID()
    let root = URL(filePath: "/private/tmp").appending(path: UUID().uuidString)
    var device: AppleFileDevice { .init(workspace: workspace, target: target) }

    func vault() -> AppleFileVault {
        AppleFileVault(readIndex: { [self] key in storage.withLock { $0[key] } },
                       writeIndex: { [self] data, key in storage.withLock { $0[key] = data } },
                       read: { [self] key in storage.withLock { $0[key] } },
                       save: { [self] data, key in storage.withLock { $0[key] = data } },
                       remove: { [self] key in storage.withLock { $0[key] = nil } })
    }

    func call(_ operation: String, _ resource: String = "", input: ComponentJSON = .object([:]),
              target: UUID? = nil, area: UUID? = nil, generation: UUID? = nil) -> AppleInvocation {
        let mutation = ["download", "create", "open", "reveal", "preview", "grapher"].contains(operation)
        return AppleInvocation(workspace: workspace, origin: origin, host: origin, approver: mutation || operation == "read" ? origin : nil,
            target: target ?? self.target, area: area ?? self.area, project: nil, component: "sample",
            installation: installation, binding: binding, generation: generation ?? self.generation,
            resource: resource, profile: "apple.files", operation: operation, input: input, mutation: mutation,
            authorization: operation == "selectSource")
    }

    func request(actions: [String] = ["browse"]) -> AppleSourceRequest {
        .init(invocation: call("selectSource"), actions: actions, expires: Date().addingTimeInterval(60), validate: {})
    }

    func setup() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

struct AppleFileBookmarkTests {
    @Test func bookmarksAreBoundToTargetScopeAndGenerationAcrossRestart() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let record = try AppleFileBookmark(selection: sample.root, synced: false,
                                           request: sample.request(), protected: [])
        let id = record.grant.resource.uuidString
        try await sample.vault().insert(record, expires: .now)
        let afterRestart = sample.vault()
        let saved = try await afterRestart.load(sample.call("browse", id))
        let opened = try saved.open(protected: [])
        defer { opened.root.stopAccessingSecurityScopedResource() }
        #expect(opened.identity == record.identity)
        #expect(sample.origin != record.device.target)
        for unauthorized in [sample.call("browse", id, target: UUID()), sample.call("browse", id, area: UUID()),
                             sample.call("browse", id, generation: UUID()), sample.call("create", id),
                             sample.call("browse", UUID().uuidString)] {
            await #expect(throws: AppleFailure.revoked) { try await afterRestart.load(unauthorized) }
        }
        let index = try #require(sample.storage.withLock { $0[sample.device.key] })
        #expect(!String(decoding: index, as: UTF8.self).contains(sample.root.lastPathComponent))
    }

    @Test func replacementRequiresNewSelectionEvenIfURLMatches() throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let file = sample.root.appending(path: "report.txt")
        try Data("first".utf8).write(to: file)
        let old = try AppleFileBookmark(selection: file, synced: false, request: sample.request(), protected: [])
        try FileManager.default.moveItem(at: file, to: sample.root.appending(path: "moved.txt"))
        try Data("second".utf8).write(to: file)
        #expect(throws: (any Error).self) { try old.open(protected: []) }
        let fresh = try AppleFileBookmark(selection: file, synced: true, request: sample.request(), protected: [])
        #expect(fresh.grant.resource != old.grant.resource)
        #expect(fresh.location == .synced)
        let reopened = try fresh.open(protected: [])
        defer { reopened.root.stopAccessingSecurityScopedResource() }
        #expect(reopened.identity == fresh.identity)
    }

    @Test func revocationAndPendingPublicationNeverRaceAnotherSelection() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let vault = sample.vault()
        let first = try AppleFileBookmark(selection: sample.root, synced: false, request: sample.request(), protected: [])
        let second = try AppleFileBookmark(selection: sample.root, synced: false, request: sample.request(), protected: [])
        let missing = AppleFileGrantList(workspaceID: sample.workspace, grants: [])
        let present = AppleFileGrantList(workspaceID: sample.workspace, grants: [first.grant])
        try await vault.insert(first, expires: .now)
        let pending = try await vault.index(sample.device)
        try await vault.reconcile(missing, device: sample.device, snapshot: pending)
        #expect(try await vault.index(sample.device).count == 1)
        try await vault.reconcile(present, device: sample.device, snapshot: pending)
        let snapshot = try await vault.index(sample.device)
        try await vault.insert(second, expires: .now)
        let wrong = AppleFileGrantList(workspaceID: UUID(), grants: [])
        await #expect(throws: AppleFailure.invalid) {
            try await vault.reconcile(wrong, device: sample.device, snapshot: snapshot)
        }
        try await vault.reconcile(missing, device: sample.device, snapshot: snapshot, now: .distantFuture)
        #expect(try await vault.index(sample.device).map(\.grant) == [second.grant])
        let call = sample.call("browse", first.grant.resource.uuidString)
        await #expect(throws: AppleFailure.revoked) { try await vault.load(call) }
        let remaining = try await vault.index(sample.device)
        try await vault.reconcile(missing, device: sample.device, snapshot: remaining, now: .distantFuture)
        #expect(sample.storage.withLock { $0.isEmpty })
    }
}
