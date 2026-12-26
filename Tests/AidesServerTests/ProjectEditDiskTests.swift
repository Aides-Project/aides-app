import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditDiskTests {
    @Test func selectedEditsKeepExactBytesAndRecoveryObjects() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let entries: [ProjectEditInput] = [
            .init(kind: .create, name: "empty.txt", text: ""),
            .init(kind: .modify, name: "notes.txt", text: "你好\n"),
            .init(kind: .move, name: "one.txt", destination: "two.txt"),
            .init(kind: .delete, name: "retired.md"),
            .init(kind: .modify, name: "keep.txt", text: "denied")
        ]
        let before = Data("mine\r\n".utf8)
        for input in entries.dropFirst() {
            try before.write(to: f.folder.appending(path: input.name))
        }
        var record = try f.editPlan(entries, gateway: gateway, state: state, run: run)
        let ids = entries.dropLast().map(\.id)
        try approve(ids, &record, f, gateway, state)
        for id in ids {
            let permit = try gateway.dispatchEdit(id, record: &record, state: state)
            let result = try gateway.applyEdit(permit, state: state)
            try gateway.finishEdit(id, result: result, record: &record)
            #expect(result.status == .verified)
            // A stale permit can neither install a second copy nor replace
            // the recovery slot, even if its in-memory expiry is still live.
            #expect(try gateway.applyEdit(permit, state: state).status == .conflict)
        }
        #expect(record.plan.items.map(\.status) == [.verified, .verified, .verified, .verified, .denied])
        for i in [1, 3] {
            let recovery = try #require(record.results[ids[i]]?.recovery)
            #expect(try recovery.chunk(0..<recovery.size, recovery: true) == before)
            #expect(recovery.identity != record.root.identity)
            #expect(recovery.name == ids[i].uuidString + ".txt")
        }
        for (i, name, expected) in [(0, "empty.txt", Data()), (1, "notes.txt", Data("你好\n".utf8)), (2, "two.txt", before)] {
            let pin = try #require(record.results[ids[i]]?.pin)
            #expect(pin.name == name)
            #expect(try pin.chunk(0..<pin.size) == expected)
            #expect(try Data(contentsOf: f.folder.appending(path: name)) == expected)
        }
        #expect(try Data(contentsOf: f.folder.appending(path: "keep.txt")) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).sorted() ==
                ["check.sh", "empty.txt", "keep.txt", "notes.txt", "two.txt"])
    }

    @Test func diskRejectsSecondRenameAndStopsBatch() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let entries = (1...3).map { ProjectEditInput(kind: .create, name: "\($0).txt", text: "item \($0)") }
        var record = try f.editPlan(entries, gateway: gateway, state: state, run: run)
        try approve(entries.map(\.id), &record, f, gateway, state)
        let first = try gateway.dispatchEdit(entries[0].id, record: &record, state: state)
        let installed = try gateway.applyEdit(first, state: state)
        try gateway.finishEdit(entries[0].id, result: installed, record: &record)
        let second = try gateway.dispatchEdit(entries[1].id, record: &record, state: state)
        // Staging remains writable on the same volume, but the final atomic
        // rename to this synthetic directory must fail.
        try #require(chmod(f.folder.path, 0o500) == 0)
        defer { _ = chmod(f.folder.path, 0o700) }
        let rejected = try gateway.applyEdit(second, state: state)
        try gateway.finishEdit(entries[1].id, result: rejected, record: &record)
        #expect(record.plan.items.map(\.status) == [.verified, .failed, .skipped])
        #expect(try Data(contentsOf: f.folder.appending(path: "1.txt")) == Data("item 1".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).sorted() == ["1.txt", "check.sh"])
        let recovery = try gateway.editRecoveryRoot(record)
        #expect(try FileManager.default.contentsOfDirectory(atPath: recovery.root.path).isEmpty)
        #expect(throws: (any Error).self) {
            try gateway.dispatchEdit(entries[2].id, record: &record, state: state)
        }
    }

    enum Change: CaseIterable, Sendable { case identicalReplacement, hardLink, symbolicLink, directory, readOnly }

    @Test(arguments: Change.allCases)
    func selectionIsRecheckedAfterDispatch(_ change: Change) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let input = ProjectEditInput(kind: .modify, name: "item.txt", text: "proposal")
        let original = f.folder.appending(path: input.name)
        let copy = f.folder.appending(path: "kept.txt")
        let data = Data("before".utf8)
        try data.write(to: original)
        var record = try f.editPlan([input], gateway: gateway, state: state, run: run)
        try approve([input.id], &record, f, gateway, state)
        let permit = try gateway.dispatchEdit(input.id, record: &record, state: state)
        let fm = FileManager.default
        switch change {
        case .readOnly: try #require(chmod(original.path, 0o400) == 0)
        case .identicalReplacement: try data.write(to: original, options: .atomic)
        case .hardLink: try fm.linkItem(at: original, to: copy)
        case .symbolicLink:
            try fm.moveItem(at: original, to: copy)
            try fm.createSymbolicLink(at: original, withDestinationURL: copy)
        case .directory:
            try fm.moveItem(at: f.folder, to: f.root.appending(path: "previous"))
            try fm.createDirectory(at: f.folder, withIntermediateDirectories: false)
            try data.write(to: original)
        }
        let result = try gateway.applyEdit(permit, state: state)
        #expect(result.status == .conflict)
        #expect(try Data(contentsOf: original) == data)
        #expect(result.pin == nil && result.recovery == nil)
    }

    private func approve(_ ids: [UUID], _ record: inout ProjectEditRecord, _ fixture: OperationFixture,
                         _ gateway: OperationGateway, _ state: ServerState) throws {
        let plan = record.plan
        let decision = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint,
                                           sequence: plan.sequence, selected: ids)
        try gateway.decideEdits(decision, record: &record, device: fixture.peer, state: state)
    }
}
