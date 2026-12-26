import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditUndoTests {
    @Test func freshPeerApprovalRestoresFourKindsInReverseOrderAndLeavesOtherWorkAlone() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let inputs: [ProjectEditInput] = [
            .init(kind: .create, name: "new.txt", text: ""),
            .init(kind: .modify, name: "changed.md", text: "替换\n"),
            .init(kind: .move, name: "source.txt", destination: "destination.txt"),
            .init(kind: .delete, name: "removed.txt"),
            .init(kind: .delete, name: "declined.txt")
        ]
        let original = Data("first\r\nsecond".utf8)
        for item in inputs.dropFirst() {
            let url = f.folder.appending(path: item.name)
            try original.write(to: url)
            try #require(chmod(url.path, 0o640) == 0)
        }
        let index = f.folder.appending(path: ".git/index")
        try FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: index)
        var record = try f.editPlan(inputs, gateway: gateway, state: state, run: run)
        try apply(&record, gateway, state, f.owner, ids: inputs.dropLast().map(\.id))
        let reopened = try AppJSON.decoder().decode(ProjectEditRecord.self, from: AppJSON.encoder().encode(record))
        var undo = try gateway.prepareEditUndo(reopened, device: f.peer, state: state)
        #expect(undo.plan.undoOf == record.plan.id)
        #expect(undo.plan.id != record.plan.id && undo.decision == nil && undo.approver == nil)
        #expect(undo.plan.expires <= reopened.plan.recoveryExpires)
        #expect(undo.plan.items.map(\.kind) == [.create, .move, .modify, .delete])
        #expect(undo.plan.items.map(\.id) == inputs.dropLast().reversed().map(\.id))
        #expect(undo.plan.items[1].destination == "source.txt")
        #expect(undo.plan.items[2].after == "first\r\nsecond")
        #expect(try Data(contentsOf: f.folder.appending(path: "changed.md")) == Data("替换\n".utf8))
        #expect(throws: (any Error).self) {
            try gateway.dispatchEdit(inputs[3].id, record: &undo, state: state)
        }
        let oldDecision = try #require(record.decision)
        #expect(throws: (any Error).self) {
            try gateway.decideEdits(oldDecision, record: &undo, device: f.peer, state: state)
        }
        var revoked = state
        revoked.app.devices.removeAll { $0.id == f.peer }
        #expect(throws: (any Error).self) {
            try gateway.prepareEditUndo(record, device: f.peer, state: revoked)
        }
        try apply(&undo, gateway, state, f.peer)
        #expect(undo.approver == f.peer)
        #expect(undo.plan.items.allSatisfy { $0.status == .verified })
        #expect(throws: (any Error).self) {
            try gateway.prepareEditUndo(undo, device: f.owner, state: state)
        }
        let movedAside = try #require(undo.results[inputs[0].id]?.recovery)
        #expect(try movedAside.chunk(0..<0, recovery: true) == Data())
        for item in inputs.dropFirst() {
            let url = f.folder.appending(path: item.name)
            #expect(try Data(contentsOf: url) == original)
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o640)
        }
        #expect(try Data(contentsOf: index) == original)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "destination.txt").path))
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "new.txt").path))
        try gateway.purgeEditRecovery(expired(record))
        #expect(try movedAside.chunk(0..<0, recovery: true) == Data())
        try gateway.purgeEditRecovery(expired(undo))
        try gateway.purgeEditRecovery(expired(undo))
        #expect(!FileManager.default.fileExists(atPath: movedAside.root.path))
    }

    @Test func undoExcludesDriftOccupiedNamesAndConsumedItemsWithoutLosingValidChanges() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let inputs: [ProjectEditInput] = [
            .init(kind: .modify, name: "manual.md", text: "new"),
            .init(kind: .delete, name: "taken.txt"),
            .init(kind: .move, name: "reused.md", destination: "moved.md"),
            .init(kind: .create, name: "same.txt", text: "new"),
            .init(kind: .create, name: "consumed.txt", text: "new"),
            .init(kind: .modify, name: "allowed.txt", text: "new")
        ]
        let before = Data("original".utf8), other = Data("external".utf8)
        for item in inputs where item.kind != .create {
            try before.write(to: f.folder.appending(path: item.name))
        }
        var record = try f.editPlan(inputs, gateway: gateway, state: state, run: run)
        try apply(&record, gateway, state, f.owner)
        for item in inputs.prefix(3) {
            try other.write(to: f.folder.appending(path: item.name))
        }
        try Data("new".utf8).write(to: f.folder.appending(path: "same.txt"), options: .atomic)
        var undo = try gateway.prepareEditUndo(record, device: f.peer, state: state, excluding: [inputs[4].id])
        #expect(undo.plan.items.first?.status == .pending)
        #expect(undo.plan.items.dropFirst().allSatisfy { $0.status == .unavailable && $0.reason == "conflict" })
        let forged = ProjectEditDecision(id: undo.plan.id, fingerprint: undo.plan.fingerprint,
                                         sequence: 1, selected: inputs.map(\.id))
        #expect(throws: (any Error).self) {
            try gateway.decideEdits(forged, record: &undo, device: f.peer, state: state)
        }
        try apply(&undo, gateway, state, f.peer)
        for item in inputs.prefix(3) {
            #expect(try Data(contentsOf: f.folder.appending(path: item.name)) == other)
        }
        #expect(try Data(contentsOf: f.folder.appending(path: "moved.md")) == before)
        #expect(try Data(contentsOf: f.folder.appending(path: "allowed.txt")) == before)
        for name in ["same.txt", "consumed.txt"] {
            #expect(try Data(contentsOf: f.folder.appending(path: name)) == Data("new".utf8))
        }
    }

    @Test func recoveryIsPrivateAndNeverFollowsOrPurgesReplacedLeaves() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let items = ["a.txt", "b.txt", "c.txt", "d.txt"].map { ProjectEditInput(kind: .delete, name: $0) }
        let data = Data("original".utf8)
        for item in items { try data.write(to: f.folder.appending(path: item.name)) }
        var record = try f.editPlan(items, gateway: gateway, state: state, run: run)
        try apply(&record, gateway, state, f.owner)
        let vault = try gateway.editRecoveryRoot(record)
        var info = stat()
        try #require(lstat(vault.root.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(throws: (any Error).self) { try ComponentFilePin.choose(vault.root, directory: true) }
        #expect(throws: (any Error).self) { try ChatAttachmentFiles.list(in: vault.root) }
        let protected = try #require(record.results[items[0].id]?.recovery)
        #expect(throws: (any Error).self) { try protected.chunk(0..<protected.size) }
        let slots = items.map { vault.root.appending(path: $0.id.uuidString + ".txt") }
        let other = f.folder.appending(path: "unrelated.txt")
        try data.write(to: other)
        let fm = FileManager.default
        try fm.removeItem(at: slots[0])
        try fm.createSymbolicLink(at: slots[0], withDestinationURL: other)
        try fm.linkItem(at: slots[1], to: f.folder.appending(path: "linked.txt"))
        try data.write(to: slots[2], options: .atomic)
        let preview = try gateway.prepareEditUndo(record, device: f.owner, state: state)
        #expect(preview.plan.items.dropFirst().allSatisfy { $0.status == .unavailable && $0.reason == "unreadable" })
        try gateway.purgeEditRecovery(record)
        #expect(fm.fileExists(atPath: slots[3].path))
        let past = expired(record)
        #expect(throws: (any Error).self) { try gateway.prepareEditUndo(past, device: f.peer, state: state) }
        #expect(throws: (any Error).self) { try gateway.editRecoveryRoot(past) }
        try gateway.purgeEditRecovery(past)
        #expect(!fm.fileExists(atPath: slots[3].path))
        for slot in slots.prefix(3) { #expect(try Data(contentsOf: slot) == data) }
        #expect(try Data(contentsOf: other) == data)
        let old = vault.root.deletingLastPathComponent().appending(path: "previous")
        try fm.moveItem(at: vault.root, to: old)
        try fm.createSymbolicLink(at: vault.root, withDestinationURL: f.folder)
        #expect(throws: (any Error).self) { try gateway.editRecoveryRoot(record) }
        #expect(throws: (any Error).self) { try gateway.purgeEditRecovery(past) }
        #expect(try Data(contentsOf: other) == data)
    }

    private func apply(_ record: inout ProjectEditRecord, _ gateway: OperationGateway, _ state: ServerState,
                       _ device: UUID, ids: [UUID]? = nil) throws {
        let selected = ids ?? record.plan.items.filter { $0.status == .pending }.map(\.id)
        let decision = ProjectEditDecision(id: record.plan.id, fingerprint: record.plan.fingerprint,
                                           sequence: record.plan.sequence, selected: selected)
        try gateway.decideEdits(decision, record: &record, device: device, state: state)
        for id in selected {
            let permit = try gateway.dispatchEdit(id, record: &record, state: state)
            let result = try gateway.applyEdit(permit, state: state)
            try gateway.finishEdit(id, result: result, record: &record)
            try #require(result.status == .verified)
        }
    }

    private func expired(_ record: ProjectEditRecord) -> ProjectEditRecord {
        var copy = record
        let p = record.plan
        copy.plan = ProjectEditPlan(id: p.id, run: p.run, project: p.project, device: p.device, undoOf: p.undoOf,
                                    expires: .distantPast, recoveryExpires: .distantPast, sequence: p.sequence,
                                    fingerprint: p.fingerprint, items: p.items)
        return copy
    }
}
