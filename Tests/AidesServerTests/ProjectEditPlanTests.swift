import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension OperationFixture {
    func editContext() async throws -> (OperationGateway, ServerState, UUID) {
        var state = await service.store.snapshot()
        let input = Message("Review my project changes", role: .user)
        var run = Run(chatID: chat.id, input: input, modelID: model.id)
        run.status = .completed
        state.runs.append(run)
        let index = try #require(state.app.chats.firstIndex { $0.id == chat.id })
        state.app.chats[index].messages += [input, Message("Ready", role: .assistant, id: run.id)]
        return (OperationGateway(registry: ComponentRegistry(workspace: service.host.directory)), state, run.id)
    }

    func editPlan(_ items: [ProjectEditInput], gateway: OperationGateway, state: ServerState,
                  run: UUID) throws -> ProjectEditRecord {
        let binding = try #require(state.checkFolders?[project.id]?.binding.id)
        let choice = ProjectEditChoice(run: run, binding: binding, device: owner, folder: folder, items: items)
        let ticket = try choice.stage(in: service.host.directory)
        return try gateway.prepareEdits(run: run, request: .init(ticket: ticket), device: owner, state: state)
    }
}

struct ProjectEditPlanTests {
    @Test func onlyTypedNativeChoicesCanNameFiles() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let invalid: [[ProjectEditInput]] = [
            [], [.init(kind: .modify, name: "check.sh", text: "not allowed")],
            [.init(kind: .move, name: "a.txt", destination: "../other.txt")],
            [.init(kind: .create, name: ".env", text: "fake")],
            [.init(kind: .delete, name: "a.txt", text: "unexpected")],
            [.init(kind: .delete, name: "a.txt", model: true)],
            [.init(kind: .move, name: "a.txt", destination: "b.sh")],
            [.init(kind: .move, name: "a.txt", destination: "b.txt"), .init(kind: .delete, name: "B.txt")],
            [.init(kind: .create, name: "a.txt", text: String(repeating: "a", count: 65_537))],
            [.init(kind: .create, name: "a.txt", text: "model override", model: true)]
        ]
        for items in invalid {
            #expect(throws: (any Error).self) { try f.editPlan(items, gateway: gateway, state: state, run: run) }
        }
        let request = #"{"ticket":"00000000-0000-0000-0000-000000000001","path":"/etc"}"#
        #expect(throws: (any Error).self) {
            try AppJSON.decoder().decode(ProjectEditRequest.self, from: Data(request.utf8))
        }
        let workspace = f.service.host.directory
        let privatePin = try ComponentFilePin.choose(workspace, directory: true)
        #expect(throws: (any Error).self) {
            try ProjectEditScope.outsideWorkspace(privatePin, workspace: workspace)
        }
    }

    @Test func ticketCannotBeStolenReusedOrAppliedToADifferentTurn() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let binding = try #require(state.checkFolders?[f.project.id]?.binding.id)
        let choice = ProjectEditChoice(run: run, binding: binding, device: f.owner, folder: f.folder,
                                       items: [.init(kind: .create, name: "new.txt", text: "preview")])
        let ticket = try choice.stage(in: f.service.host.directory)
        let ticketURL = f.service.host.directory.appending(path: ProjectEditChoice.directory)
            .appending(path: ticket.uuidString)
        #expect(FileManager.default.fileExists(atPath: ticketURL.path))
        #expect(throws: (any Error).self) { try ComponentFilePin.choose(ticketURL, directory: false) }
        #expect(throws: (any Error).self) { try LocalImport.read(ticketURL, limit: 2 << 20) }
        func preview(_ task: UUID, _ device: UUID) throws -> ProjectEditRecord {
            try gateway.prepareEdits(run: task, request: .init(ticket: ticket), device: device, state: state)
        }
        #expect(throws: (any Error).self) { try preview(UUID(), f.owner) }
        #expect(throws: (any Error).self) { try preview(run, f.peer) }
        let record = try preview(run, f.owner)
        #expect(throws: (any Error).self) { try preview(run, f.owner) }
        let plan = try gateway.reviewEdits(record, device: f.peer, state: state)
        #expect(plan.items.first?.after == "preview")
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "new.txt").path))
        let wire = String(decoding: try AppJSON.encoder().encode(plan), as: UTF8.self)
        #expect(!wire.contains(f.folder.path))
        #expect(!wire.contains(record.root.identity))
    }

    @Test func blockedEntriesStayMetadataOnlyAndCannotBeSelected() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let link = f.folder.appending(path: "alias.txt")
        let original = f.folder.appending(path: "original.txt")
        try Data("secret".utf8).write(to: original)
        try FileManager.default.linkItem(at: original, to: link)
        try FileManager.default.createSymbolicLink(at: f.folder.appending(path: "symlink.txt"),
                                                    withDestinationURL: original)
        try Data([0, 1, 2, 3]).write(to: f.folder.appending(path: "binary.txt"))
        try Data(repeating: 65, count: 65_537).write(to: f.folder.appending(path: "large.txt"))
        try Data().write(to: f.folder.appending(path: "same.txt"))
        let readOnly = f.folder.appending(path: "read-only.txt")
        try Data("read only".utf8).write(to: readOnly)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: readOnly.path)
        let items = ["alias.txt", "symlink.txt", "binary.txt", "large.txt", "same.txt", "read-only.txt"].map {
            ProjectEditInput(kind: .modify, name: $0, text: "")
        } + [.init(kind: .create, name: "same-name.txt", text: "allowed")]
        var record = try f.editPlan(items, gateway: gateway, state: state, run: run)
        let blocked = record.plan.items.dropLast()
        #expect(blocked.allSatisfy { $0.status == .unavailable && $0.before == nil && $0.after == nil })
        #expect(blocked.map(\.reason) == ["unreadable", "unreadable", "binary", "limit", "unchanged", "unreadable"])
        let bad = ProjectEditDecision(id: record.plan.id, fingerprint: record.plan.fingerprint, sequence: 1,
                                      selected: items.map(\.id))
        #expect(throws: (any Error).self) {
            try gateway.decideEdits(bad, record: &record, device: f.peer, state: state)
        }
        #expect(record.decision == nil)
    }

    @Test func exactDecisionBindsScopeVersionAndSelectionAcrossReload() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let items: [ProjectEditInput] = [
            .init(kind: .create, name: "start.txt", text: "A"),
            .init(kind: .modify, name: "edit.txt", text: "你好\n"),
            .init(kind: .move, name: "rename.txt", destination: "target.txt"),
            .init(kind: .delete, name: "keep.txt")
        ]
        for item in items.dropFirst() { try Data("old\r\n".utf8).write(to: f.folder.appending(path: item.name)) }
        let record = try f.editPlan(items, gateway: gateway, state: state, run: run)
        let plan = record.plan
        #expect(plan.items.map(\.before) == [nil, "old\r\n", "old\r\n", "old\r\n"])
        #expect(plan.items.map(\.after) == ["A", "你好\n", "old\r\n", nil])
        var saved = try JSONDecoder().decode(ProjectEditRecord.self, from: JSONEncoder().encode(record))
        let selected = items.dropLast().map(\.id)
        let decision = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: selected)
        for bad in [ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: 2, selected: selected),
                    .init(id: plan.id, fingerprint: "wrong", sequence: 1, selected: selected),
                    .init(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: selected + selected)] {
            #expect(throws: (any Error).self) {
                try gateway.decideEdits(bad, record: &saved, device: f.peer, state: state)
            }
        }
        try gateway.decideEdits(decision, record: &saved, device: f.peer, state: state)
        #expect(saved.plan.fingerprint != plan.fingerprint)
        #expect(saved.plan.items.last?.status == .denied)
        #expect(throws: (any Error).self) {
            try gateway.decideEdits(decision, record: &saved, device: f.owner, state: state)
        }
        var copy = try JSONDecoder().decode(ProjectEditRecord.self, from: JSONEncoder().encode(saved))
        #expect(try gateway.reviewEdits(copy, device: f.owner, state: state) == saved.plan)
        var revoked = state
        revoked.app.devices.removeAll { $0.id == f.peer }
        #expect(throws: (any Error).self) {
            try gateway.dispatchEdit(selected[0], record: &copy, state: revoked)
        }
        var rebound = state
        rebound.checkFolders = nil
        #expect(throws: (any Error).self) {
            try gateway.reviewEdits(copy, device: f.owner, state: rebound)
        }
        copy.decision = .init(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: items.map(\.id))
        #expect(throws: (any Error).self) {
            try gateway.dispatchEdit(selected[0], record: &copy, state: state)
        }
        #expect(try Data(contentsOf: f.folder.appending(path: "keep.txt")) == Data("old\r\n".utf8))
    }

    @Test func identicalReplacementsAndExpiredApprovalsAreRejected() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let item = ProjectEditInput(kind: .modify, name: "work.txt", text: "after")
        let path = f.folder.appending(path: item.name)
        let bytes = Data("before".utf8)
        try bytes.write(to: path)
        var record = try f.editPlan([item], gateway: gateway, state: state, run: run)
        let plan = record.plan
        var expired = record
        expired.plan = ProjectEditPlan(id: plan.id, run: plan.run, project: plan.project, device: plan.device,
            undoOf: nil, expires: .now.addingTimeInterval(-1), recoveryExpires: plan.recoveryExpires,
            sequence: 1, fingerprint: "", items: plan.items)
        expired.plan.fingerprint = try expired.proposalSeal()
        #expect(throws: (any Error).self) {
            try gateway.decideEdits(.init(id: plan.id, fingerprint: expired.plan.fingerprint,
                                          sequence: 1, selected: [item.id]), record: &expired,
                                    device: f.owner, state: state)
        }
        try bytes.write(to: path, options: .atomic)
        #expect(throws: (any Error).self) {
            try gateway.decideEdits(.init(id: plan.id, fingerprint: plan.fingerprint,
                                          sequence: 1, selected: [item.id]), record: &record,
                                    device: f.peer, state: state)
        }
        #expect(record.decision == nil)
        #expect(try Data(contentsOf: path) == bytes)
    }
}
