#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Keep the undo regression runnable even without a component runner or
/// Books checkout. This separate test does not stand in for the full turn.
struct ReadingIntegratedRecovery {
    @Test func restoringAnOriginallyEmptyTemplateNeedsNoSecondDecision() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let data: [ReadingIntegratedTests.Change] = try ReadingIntegratedTests.read("edits")
        let template = try #require(data.first { $0.before.isEmpty })
        let file = f.folder.appending(path: template.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, [template.path]))
        let plan = try #require(try await tool.execute([tool.edit(template.path, template.after)]))
        try #require(plan.items.first?.status == .verified)
        let current = try await f.service.store.routedEditResult(plan.run, device: f.owner).summary
        let original = try #require(current.files.first)
        try #require(original.canUndo && !original.undone)
        let undo = ProjectEditReverseRequest(id: UUID(), revision: current.revision, action: .undo, selected: [original.id])
        let restored = try await f.service.store.routedEditResult(plan.run, device: f.owner, command: .reverse(undo)).summary
        try #require(restored.reviews.isEmpty && restored.files.first?.undone == true)
        #expect(try Data(contentsOf: file).isEmpty)
        let redo = ProjectEditReverseRequest(id: UUID(), revision: restored.revision, action: .redo, selected: [original.id])
        let reapplied = try await f.service.store.routedEditResult(plan.run, device: f.peer, command: .reverse(redo)).summary
        #expect(reapplied.reviews.isEmpty && reapplied.files.first?.canUndo == true)
        #expect(try Data(contentsOf: file) == Data(template.after.utf8))
    }
}

extension ReadingIntegratedTests {
    static func verifyReversals(_ service: AidesService, f: OperationFixture, edits: ProjectEditResults,
                                changes: [Change]) async throws {
        let single = try #require(edits.files.first { $0.name == "reading/weekly.py" })
        let batch = edits.files.map(\.id)
        let store = service.store
        var receipt = edits
        for selected in [[single.id], batch] {
            for direction in [ProjectEditDirection.undo, .redo] {
                let device = direction == .undo ? f.owner : f.peer
                let other = device == f.owner ? f.peer : f.owner
                let request = ProjectEditReverseRequest(id: UUID(), revision: receipt.revision,
                                                       action: direction, selected: selected)
                let changed = try await store.routedEditResult(edits.run, device: device, command: .reverse(request)).summary
                try #require(changed.reviews.isEmpty && changed.revision > receipt.revision)
                receipt = try await store.routedEditResult(edits.run, device: other).summary
                #expect(receipt == changed)
                #expect(receipt.files.filter(\.undone).count == (direction == .undo ? selected.count : 0))
                for row in edits.files {
                    let change = try #require(changes.first { $0.path == row.name })
                    let expected = direction == .undo && selected.contains(row.id) ? change.before : change.after
                    #expect(try Data(contentsOf: f.folder.appending(path: row.name)) == Data(expected.utf8))
                }
            }
        }
    }
}
#endif
