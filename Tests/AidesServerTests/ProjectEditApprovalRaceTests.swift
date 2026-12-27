import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ProjectEditApprovalRaceTests {
    private func change(_ f: OperationFixture, previous: UUID?, follow: Bool, device: UUID) async throws -> UUID {
        let result = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.setApproval(f.chat.id, change: .init(mode: .ask, previous: previous,
                confirmed: follow, followsProjectAccess: follow), device: device)
        }
        return try #require(result.chats.first?.approval?.version)
    }

    private func message(_ f: OperationFixture, seen: UUID?, text: String = "Create next.md") -> NewMessage {
        NewMessage(text: text, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            expectedApproval: seen, requestID: UUID())
    }

    private func send(_ f: OperationFixture, _ input: NewMessage, negotiated: Bool = true) async throws {
        _ = try await ChatProjection.$projectEditEnabled.withValue(negotiated) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
    }

    private func directFolder(_ f: OperationFixture) async throws {
        try await f.registerResourceHost()
        let root = try ComponentFilePin.choose(f.folder, directory: true)
        try await f.service.store.update { state in
            try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                previous: nil, root: root, access: .init(mode: .direct, recursive: true),
                workspace: f.service.host.directory)
            state.revise()
        }
    }

    @Test func staleExplicitReviewCannotInheritAnotherDevicesNewDirectPolicy() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await directFolder(f)
        let seen = try await change(f, previous: nil, follow: false, device: f.peer)
        let live = try await change(f, previous: seen, follow: true, device: f.owner)
        for version in [seen, nil, UUID()] {
            do {
                try await send(f, message(f, seen: version))
                Issue.record("A stale project edit entered the queue")
            } catch let error as Abort {
                #expect(error.status == .conflict)
            }
        }
        let state = await f.service.store.snapshot()
        #expect(state.runs.isEmpty && state.context.requests.isEmpty && state.app.chats.first?.messages.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "next.md").path))
        try await send(f, message(f, seen: seen, text: "Explain how to edit next.md."))
        let old = message(f, seen: nil)
        try await send(f, old, negotiated: false)
        try await send(f, old) // Reconnect cannot upgrade a receipt.
        let ordinary = await f.service.store.snapshot()
        #expect(ordinary.runs.count == 2 && ordinary.runs.allSatisfy { $0.editSeal == nil })
        let fresh = message(f, seen: live)
        try await send(f, fresh)
        let accepted = await f.service.store.snapshot()
        let task = try #require(accepted.runs.last)
        #expect(accepted.context.requests[task.id]?.editIntent?.setting?.version == live)
        var changed = fresh
        changed.expectedApproval = seen
        await #expect(throws: Abort.self) { try await send(f, changed) }
        #expect(await f.service.store.snapshot().runs.count == 3)
    }

    @Test func queuedPolicyCannotReviveAfterChangeAndRestore() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await directFolder(f)
        let seen = try await change(f, previous: nil, follow: false, device: f.peer)
        let sent = message(f, seen: seen, text: "创建 next.md")
        try await send(f, sent)
        let store = f.service.store
        let initial = await store.snapshot()
        let run = try #require(initial.runs.first)
        let intent = try #require(initial.context.requests[run.id]?.editIntent)
        #expect(intent.setting?.version == seen && run.status == .queued)
        let live = try await change(f, previous: seen, follow: true, device: f.owner)
        let restored = try await change(f, previous: live, follow: false, device: f.owner)
        #expect(restored != seen)
        try await send(f, sent)
        if let claim = try await store.claimQueuedReply() {
            let state = await store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            #expect(throws: (any Error).self) {
                try intent.validate(request: pin, run: claim.run, state: state, workspace: f.service.host.directory)
            }
        }
        #expect(await store.snapshot().runs.count == 1)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "next.md").path))
    }
}
