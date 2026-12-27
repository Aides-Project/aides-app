import AidesCore
import Foundation
import Testing

struct RemoteProjectEditTests {
    @Test func accessCanOnlyShrinkWithoutAnotherPicker() {
        let ceiling = ProjectEditAccess(mode: .ask, recursive: true, exclusions: ["Items/Private"], operations: [.modify])
        #expect(ceiling.permits(ceiling))
        #expect(ceiling.permits(.init(mode: .readOnly, recursive: true, exclusions: ["items"])))
        #expect(ceiling.permits(.init(mode: .ask, recursive: false, operations: [.modify])))
        #expect(!ceiling.permits(.init(mode: .direct, recursive: false, operations: [.modify])))
        #expect(!ceiling.permits(.init(mode: .ask, recursive: true, operations: [.modify])))
        #expect(!ceiling.permits(.init(mode: .ask, recursive: false)))
        #expect(!ceiling.permits(.init(mode: .readOnly, recursive: true, exclusions: ["items/private/x"])))
    }

    @Test func selectionDoesNotResolveOnTheWorkspaceHost() throws {
        let selection = ComponentFilePin.remoteSelection(UUID())
        #expect(!selection.root.isFileURL)
        #expect(throws: (any Error).self) { try selection.withParent { _ in } }
        #expect(throws: (any Error).self) { try selection.withParent(recovery: true) { _ in } }
        let copy = try JSONDecoder().decode(ComponentFilePin.self, from: JSONEncoder().encode(selection))
        #expect(copy == selection)
        #expect(throws: (any Error).self) { try copy.withParent { _ in } }
    }
}
