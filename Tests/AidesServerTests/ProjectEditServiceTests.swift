import AidesCore
import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ProjectEditServiceTests {
    private func completedTurn(_ f: OperationFixture) async throws -> UUID {
        let input = NewMessage(text: "Review changes", modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let answer = CallResult(id: UUID(), output: .init(text: "Ready", inputTokens: 4, outputTokens: 1))
        try await f.service.store.update { state in
            try state.reserveCall(answer.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[answer.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: f.model, result: answer, trace: .init())
        }
        return claim.run.id
    }

    private func prepare(_ f: OperationFixture, run: UUID, items: [ProjectEditInput]) async throws -> ProjectEditPlan {
        let state = await f.service.store.snapshot()
        let binding = try #require(state.checkFolders?[f.project.id]?.binding.id)
        let choice = ProjectEditChoice(run: run, binding: binding, device: f.owner, folder: f.folder, items: items)
        let ticket = try choice.stage(in: f.service.host.directory)
        return try await f.service.prepareProjectEdits(run, request: .init(ticket: ticket), device: f.owner)
    }

    private func decision(_ plan: ProjectEditPlan, _ selected: [UUID]) -> ProjectEditDecision {
        .init(id: plan.id, fingerprint: plan.fingerprint, sequence: plan.sequence, selected: selected)
    }

    @Test func pairedReviewIsSingleUseAndUndoRequiresAnIndependentDecision() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let run = try await completedTurn(f)
        let inputs: [ProjectEditInput] = [
            .init(kind: .modify, name: "one.txt", text: "after"),
            .init(kind: .create, name: "two.md", text: "new"),
            .init(kind: .delete, name: "three.txt"),
            .init(kind: .move, name: "four.md", destination: "renamed.md"),
            .init(kind: .delete, name: "untouched.txt")
        ]
        let before = Data("synthetic-private-before\r\n".utf8)
        for item in inputs where item.kind != .create {
            try before.write(to: f.folder.appending(path: item.name))
        }
        let proposal = try await prepare(f, run: run, items: inputs)
        let reviews = try await f.service.projectEditHistory(run, device: f.peer)
        #expect(reviews.plans == [proposal])
        #expect(try Data(contentsOf: f.folder.appending(path: "one.txt")) == before)
        let approve = decision(proposal, inputs.dropLast().map(\.id))
        await #expect(throws: (any Error).self) {
            try await f.service.decideProjectEdits(UUID(), decision: approve, device: f.peer)
        }
        async let a = try? f.service.decideProjectEdits(run, decision: approve, device: f.peer)
        async let b = try? f.service.decideProjectEdits(run, decision: approve, device: f.owner)
        let attempts = await [a, b].compactMap { $0 }
        try #require(attempts.count == 1)
        #expect(attempts[0].items.map(\.status) == [.verified, .verified, .verified, .verified, .denied])
        #expect(try Data(contentsOf: f.folder.appending(path: "one.txt")) == Data("after".utf8))
        #expect(try Data(contentsOf: f.folder.appending(path: "untouched.txt")) == before)
        #expect(try Data(contentsOf: f.folder.appending(path: "renamed.md")) == before)
        let reopened = try await AidesService(host: f.service.host)
        #expect(try await reopened.projectEditHistory(run, device: f.peer).plans == attempts)
        let state = await reopened.store.snapshot()
        #expect(try AppJSON.encoder().encode(state.chatState).range(of: before) == nil)
        for name in ["aides.sqlite3", "aides.sqlite3-wal"] {
            let file = f.service.host.directory.appending(path: name)
            if let data = try? Data(contentsOf: file) {
                #expect(data.range(of: Data("synthetic-private-before".utf8)) == nil)
            }
        }
        let reverse = try await reopened.undoProjectEdits(run, operation: proposal.id, device: f.peer)
        #expect(reverse.undoOf == proposal.id && reverse.id != proposal.id)
        #expect(try await reopened.undoProjectEdits(run, operation: proposal.id, device: f.owner) == reverse)
        #expect(try Data(contentsOf: f.folder.appending(path: "one.txt")) == Data("after".utf8))
        let restored = try await reopened.decideProjectEdits(run, decision: decision(reverse, reverse.items.map(\.id)),
                                                              device: f.owner)
        #expect(restored.items.map(\.status) == [.verified, .verified, .verified, .verified])
        for item in inputs where item.kind != .create {
            #expect(try Data(contentsOf: f.folder.appending(path: item.name)) == before)
        }
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "two.md").path))
        await #expect(throws: (any Error).self) {
            try await reopened.undoProjectEdits(run, operation: proposal.id, device: f.peer)
        }
        _ = try await reopened.revoke(f.peer, deviceID: f.owner)
        await #expect(throws: (any Error).self) { try await reopened.projectEditHistory(run, device: f.peer) }
    }

    @Test func lostReceiptDoesNotReplayOrResumeRemainingWrites() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let run = try await completedTurn(f)
        let items = ["first", "second"].map { ProjectEditInput(kind: .create, name: $0 + ".txt", text: "proposal") }
        let proposal = try await prepare(f, run: run, items: items)
        let state = await f.service.store.snapshot()
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let workspace = try #require(state.workspaceID)
        let approval = decision(proposal, items.map(\.id))
        let executed = try ProjectEditJournal.access(directory: f.service.host.directory, workspace: workspace, create: false) { journal in
            var record = try #require(try journal.history(run).first)
            try gateway.decideEdits(approval, record: &record, device: f.peer, state: state)
            let permit = try gateway.dispatchEdit(items[0].id, record: &record, state: state)
            try journal.save(record)
            // Simulate process loss after installation but before recording its receipt.
            return try gateway.applyEdit(permit, state: state).status
        }
        try #require(executed == .verified)
        let reopened = try await AidesService(host: f.service.host)
        let history = try await reopened.projectEditHistory(run, device: f.owner)
        #expect(history.plans.first?.items.map(\.status) == [.unknown, .skipped])
        await #expect(throws: (any Error).self) {
            try await reopened.decideProjectEdits(run, decision: approval, device: f.peer)
        }
        #expect(try await reopened.projectEditHistory(run, device: f.peer) == history)
        #expect(try Data(contentsOf: f.folder.appending(path: "first.txt")) == Data("proposal".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "second.txt").path))
    }

    @Test func partialUndoExcludesCompletedAndExternallyChangedItems() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let run = try await completedTurn(f)
        let items = ["a", "b", "c"].map { ProjectEditInput(kind: .create, name: $0 + ".txt", text: "new") }
        let plan = try await prepare(f, run: run, items: items)
        _ = try await f.service.decideProjectEdits(run, decision: decision(plan, items.map(\.id)), device: f.peer)
        let first = try await f.service.undoProjectEdits(run, operation: plan.id, device: f.owner)
        let restored = try await f.service.decideProjectEdits(run, decision: decision(first, [items[0].id]), device: f.peer)
        #expect(restored.items.map(\.status) == [.denied, .denied, .verified])
        let handEdited = f.folder.appending(path: "b.txt")
        try Data("hand edit".utf8).write(to: handEdited)
        let next = try await f.service.undoProjectEdits(run, operation: plan.id, device: f.owner)
        #expect(next.id != first.id)
        #expect(next.items.map(\.status) == [.pending, .unavailable, .unavailable])
        _ = try await f.service.decideProjectEdits(run, decision: decision(next, [items[2].id]), device: f.peer)
        #expect(try Data(contentsOf: handEdited) == Data("hand edit".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).sorted() == ["b.txt", "check.sh"])
    }
}

extension ProjectEditServiceTests {
    @Test func expiredHistoryAndStaleTicketArePurgedWithoutFollowingALink() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let run = try await completedTurn(f)
        let items = [ProjectEditInput(kind: .create, name: "one.md", text: "private")]
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let binding = try #require(state.checkFolders?[f.project.id]?.binding.id)
        let directory = f.service.host.directory
        let choice = ProjectEditChoice(run: run, binding: binding, device: f.owner, folder: f.folder, items: items)
        let ticket = try choice.stage(in: directory)
        let file = directory.appending(path: ProjectEditChoice.directory).appending(path: ticket.uuidString)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-300)],
                                               ofItemAtPath: file.path)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: directory))
        var record = try f.editPlan(items, gateway: gateway, state: state, run: run)
        let old = record.plan
        record.plan = ProjectEditPlan(id: old.id, run: run, project: old.project, device: old.device, undoOf: nil,
            expires: .now.addingTimeInterval(-300), recoveryExpires: .now.addingTimeInterval(-10),
            sequence: 1, fingerprint: "", items: old.items)
        record.plan.fingerprint = try record.proposalSeal()
        try ProjectEditJournal.access(directory: directory, workspace: workspace, create: true) { journal in
            try journal.save(record, inserting: true)
        }
        let privateFolder = directory.appending(path: "Projects/.aides-edit-reviews").appending(path: workspace.uuidString)
        let link = privateFolder.appending(path: UUID().uuidString + ".tmp")
        let target = f.folder.appending(path: "unrelated.txt")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(try await f.service.projectEditHistory(run, device: f.peer).plans.isEmpty)
        try await f.service.store.pruneProjectEdits()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: privateFolder.path) == [link.lastPathComponent])
        #expect(try Data(contentsOf: target) == Data("untouched".utf8))
    }
}

extension ProjectEditServiceTests {
    @Test func hostAndPeerUseNegotiatedRoutesAndRejectForgedDecisions() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let host = try await f.service.pair(code: f.service.host.createInvite(), name: "Review host")
        let peer = try await f.service.pair(code: f.service.host.createInvite(), name: "Review client")
        let state = await f.service.store.snapshot()
        let prior = try #require(state.checkFolders?[f.project.id]?.binding.id)
        let area = try #require(f.project.areaID)
        let choice = ProjectFolderChoice(project: f.project.id, area: area, device: host.deviceID,
                                         folder: f.folder, platform: .trustedMac, canReport: false, previous: prior)
        let ticket = try choice.stage(in: f.service.host.directory)
        let appState = try await f.service.setFolder(f.project.id, change: .init(ticket: ticket), device: host.deviceID)
        let binding = try #require(appState.projects.first?.checkBinding?.id)
        let run = try await completedTurn(f)
        let item = ProjectEditInput(kind: .create, name: "peer.md", text: "paired")
        let staged = try ProjectEditChoice(run: run, binding: binding, device: host.deviceID,
            folder: f.folder, items: [item]).stage(in: f.service.host.directory)
        let body = try JSONEncoder().encode(ProjectEditRequest(ticket: staged))
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            func call(_ token: String, _ suffix: String = "", _ payload: Data? = nil,
                      negotiated: Bool = true) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: token)
                if negotiated { headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version) }
                let uri = URI(string: "/api/v1/tasks/\(run.uuidString)/edits" + suffix)
                let request = Request(application: app, method: payload == nil ? .GET : .POST, url: uri,
                                      headers: headers, collectedBody: payload.map { ByteBuffer(bytes: $0) },
                                      on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            #expect(try await call(Host.token()).status == .unauthorized)
            #expect(try await call(peer.token, negotiated: false).status == .forbidden)
            #expect(try await call(peer.token, "", body).status == .conflict)
            let result = try await call(host.token, "", body)
            try #require(result.status == .ok)
            #expect(result.headers.first(name: .cacheControl) == "no-store")
            let plan = try AppJSON.decoder().decode(ProjectEditPlan.self, from: #require(result.body.data))
            let history = try await call(peer.token)
            let list = try AppJSON.decoder().decode(ProjectEditHistory.self, from: #require(history.body.data))
            #expect(list.plans == [plan])
            let approve = try JSONEncoder().encode(decision(plan, [item.id]))
            let duplicate = Data("{\"selected\":[],".utf8) + approve.dropFirst()
            #expect(try await call(peer.token, "/decision", duplicate).status == .badRequest)
            let file = f.folder.appending(path: item.name)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try await call(peer.token, "/decision", approve).status == .ok)
            #expect(try Data(contentsOf: file) == Data("paired".utf8))
            #expect(try await call(host.token, "/decision", approve).status == .conflict)
            let inverse = try await call(peer.token, "/\(plan.id.uuidString)/undo", Data("{}".utf8))
            try #require(inverse.status == .ok)
            let undo = try AppJSON.decoder().decode(ProjectEditPlan.self, from: #require(inverse.body.data))
            #expect(try Data(contentsOf: file) == Data("paired".utf8))
            let confirm = try JSONEncoder().encode(decision(undo, [item.id]))
            #expect(try await call(host.token, "/decision", confirm).status == .ok)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            _ = try await f.service.revoke(peer.deviceID, deviceID: host.deviceID)
            #expect(try await call(peer.token).status == .unauthorized)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
