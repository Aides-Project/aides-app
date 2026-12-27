import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct CloudResourceHierarchyTests {
    @Test func replacementNamesDoNotSubstituteForVersionedIDs() {
        let first = DriveReplacementPicker.Target(id: "id:A", name: "A · B", version: "first")
        let second = DriveReplacementPicker.Target(id: "id:B", name: "A · B", version: "second")
        let menu = DriveReplacementPicker.options([first, second])
        #expect(menu.map(\.value) == [first, second])
        #expect(menu.map(\.detail) == ["id:A", "id:B"])
        #expect(menu.map(\.title) == ["A · B", "A · B"])
        #expect(DriveReplacementPicker.options([first]).first?.detail == nil)
    }

    @Test func partialFolderListingKeepsDistinctPathsAndRejectsUnverifiedRows() throws {
        let storage = ComponentStorageContext(profile: .onedrive, account: .null,
            binding: .object(["resources": .array([.string("drive/root1")])]))
        let source = ComponentJSON.object(["id": .string("browse"), "operation": .string("browse"),
                                           "input": .object(["folder": .string("$state.folder")])])
        let fields = ComponentJSON.object(["folder": .string("parent")])
        let rows = ["one", "two"].map { id in
            ComponentJSON.object(["id": .string(id), "title": .string("Budget"), "type": .string("folder"),
                                  "path": .string("parent/" + id)])
        }
        let result = fields.updating("resource", .string("drive/root1")).updating("status", .string("partial"))
            .updating("items", .array(rows))
        let listing = try #require(ComponentStorageFolders(storage: storage, source: source, fields: fields, result: result))
        #expect(listing.partial)
        #expect(listing.children.map { listing.title(for: $0) } == ["Budget [one]", "Budget [two]"])
        #expect(listing.moving(to: "parent/Budget", fields: fields) == nil)
        #expect(listing.moving(to: "parent/two", fields: fields)?.text("folder") == "parent/two")
        #expect(ComponentStorageFolders(storage: storage, source: source, fields: fields,
                                        result: result.updating("status", .string("restricted"))) == nil)
    }
}
