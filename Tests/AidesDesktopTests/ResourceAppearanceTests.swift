#if DEBUG
import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ResourceAppearanceTests {
    @MainActor private final class Draft {
        var value: ComponentJSON = .object([:])
        var binding: Binding<ComponentJSON> {
            Binding(get: { self.value }, set: { self.value = $0 })
        }
    }

    @Test func updatedProjectRowsInvalidateAnOpenPicker() {
        let first = ComponentJSON.object(["id": .string("42"), "title": .string("Sample"), "version": .string("v1")])
        let other = first.updating("id", .string("43"))
        func response(_ rows: [ComponentJSON], action: String = "tasks") -> ProjectPickerResponse {
            ProjectPickerResponse(action: action, result: .object(["items": .array(rows)]))
        }
        let original = response([first, other])
        #expect(original == response([first, other]))
        #expect(original != response([other, first]))
        #expect(original != response([first.updating("version", .string("v2")), other]))
        #expect(original != response([first.updating("title", .string("Renamed")), other]))
        #expect(original != response([first, other], action: "members"))
    }

    @Test func driveReplacementRequiresTheCurrentVersionAndIdentity() {
        let draft = Draft()
        let first = DriveReplacementPicker.Target(id: "a", name: "Report", version: "3")
        let second = DriveReplacementPicker.Target(id: "b", name: "Report", version: "4")
        let picker = DriveReplacementPicker(targets: [first, second], state: draft.binding)
        let selection = picker.selectedTarget
        #expect(selection.wrappedValue == nil)
        selection.wrappedValue = second
        #expect(selection.wrappedValue == second)
        #expect(draft.value.text("replaceid") == "b")
        #expect(draft.value.text("replaceversion") == "4")
        let updated = DriveReplacementPicker.Target(id: "b", name: "Report", version: "5")
        let refreshed = DriveReplacementPicker(targets: [first, updated], state: draft.binding).selectedTarget
        #expect(refreshed.wrappedValue == nil)
        refreshed.wrappedValue = second
        #expect(refreshed.wrappedValue == nil)
        #expect(draft.value.text("replaceversion") == "4")
        refreshed.wrappedValue = updated
        #expect(refreshed.wrappedValue == updated)
    }

    @Test func revertingIDsDoesNotRestorePrivilegesOrCrossAnAccountChange() throws {
        let connector: ComponentJSON = .object(["operations": .array([.object([
            "id": .string("tasks"), "execution": .object(["adapter": .string("host"),
                "profile": .object(["id": .string("todoist")])])
        ])])])
        let service = try #require(ServiceResourceSelection(connector: connector, entry: "todoist", installation: "fixture"))
        let draft = Draft()
        let editor = ServiceResourceEditor(service: service, hint: nil, value: draft.binding)
        for ids: ComponentJSON? in [nil, .array([]), .array([.string("one"), .string("two")])] {
            draft.value = ComponentJSON.object([
                "connection": .string("original"), "eligible": .bool(true), "operations": .array([.string("tasks")])
            ]).updating("resources", ids)
            let revert = editor.revertResources
            draft.value = draft.value.updating("resources", .array([.string("edited")]))
                .updating("operations", .array([])).updating("eligible", .bool(false))
            revert()
            #expect(draft.value["resources"] == ids)
            #expect(draft.value["operations"] == .array([]))
            #expect(draft.value["eligible"] == .bool(false))
            draft.value = draft.value.updating("connection", .string("other"))
                .updating("resources", .array([.string("different")]))
            revert()
            #expect(draft.value.strings("resources") == ["different"])
        }
    }
}
#endif
