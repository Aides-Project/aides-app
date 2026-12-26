import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentDataPurposeSelectionTests {
    typealias Selection = ComponentDataPurposeSelection
    private let definition = ComponentJSON.object([
        "operations": .array(["read", "refresh", "private", "legacy"].map { .object(["id": .string($0)]) }),
        "purposeUses": .object([
            "read": .array([.string("display"), .string("localModel"), .string("index")]),
            "refresh": .array([.string("storage"), .string("automation"), .string("vector")]),
            "private": .array([]),
            "invented": .array([.string("cloudModel")])
        ])
    ])
    private let source = ComponentJSON.object([
        "kind": .string("connector"), "entry": .string("example"), "connection": .string("a"),
        "operations": .array([.string("read")]), "resources": .array([.string("folder"), .string("file")])
    ])

    @Test func selectedOperationsOnlyAndNoImplicitModelAccess() throws {
        #expect(Selection(connector: definition.updating("purposeUses", nil), draft: source) == nil)
        #expect(Selection(connector: definition, draft: source.updating("kind", .string("view"))) == nil)
        let initial = try #require(Selection(connector: definition, draft: source))
        #expect(initial.selected == [.display])
        #expect(initial.available == [.display, .localModel, .index])
        #expect(initial.setting(.cloudModel, enabled: true) == source)
        #expect(initial.setting(.storage, enabled: true) == source)
        let blocked = source.updating("operations", .array([.string("invented"), .string("private")]))
        let unavailable = try #require(Selection(connector: definition, draft: blocked))
        #expect(unavailable.available.isEmpty)
        #expect(unavailable.operations.map(\.fieldID) == ["private"])
        let invalid = definition.updating("purposeUses", .object(["read": .array([.string("cloudModel"), .null])]))
        #expect(Selection(connector: invalid, draft: source)?.available.isEmpty == true)
    }

    @Test func individualSwitchesRoundTripAndRevokeWithoutReauthorization() throws {
        let all = Selection.Use.allCases
        #expect(all.count == 7)
        let allows = definition.updating("purposeUses", .object(["read": .array(all.map { .string($0.rawValue) })]))
        for use in all {
            let empty = source.updating("dataPurposes", .array([]))
            let initial = try #require(Selection(connector: allows, draft: empty))
            let chosen = initial.setting(use, enabled: true)
            #expect(chosen.strings("dataPurposes") == [use.rawValue])
            #expect(!chosen.flag("eligible"))
            let readback = try JSONDecoder().decode(ComponentJSON.self, from: JSONEncoder().encode(chosen))
            let revoked = try #require(Selection(connector: allows, draft: readback))
            #expect(revoked.setting(use, enabled: false)["dataPurposes"] == .array([]))
        }
        let broad = source.updating("dataPurposes", .array(all.map { .string($0.rawValue) }))
            .updating("eligible", .bool(true))
        let old = try #require(Selection(connector: definition, draft: broad))
        #expect(!old.setting(.cloudModel, enabled: false).flag("eligible"))
        let revoked = old.revokingAll()
        #expect(!revoked.flag("eligible"))
        #expect(revoked["dataPurposes"] == .array([]))
        #expect(revoked["connection"] == source["connection"])
        #expect(revoked["operations"] == source["operations"])
    }

    @Test func resourceRestrictionsNeverReopenWhenConnectorUseReturns() throws {
        let initial = try #require(Selection(connector: definition, draft: source))
        let scoped = try #require(Selection(connector: definition, draft: initial.scope(true)))
        #expect(scoped.choices(for: "folder") == [.display])
        #expect(scoped.setting(.index, enabled: true, resource: "folder") == scoped.draft)
        #expect(scoped.setting(.display, enabled: true, resource: "missing") == scoped.draft)
        let limited = try #require(Selection(connector: definition,
            draft: scoped.setting(.display, enabled: false, resource: "folder")))
        #expect(limited.choices(for: "folder").isEmpty)
        #expect(limited.choices(for: "file") == [.display])
        let none = try #require(Selection(connector: definition, draft: limited.setting(.display, enabled: false)))
        let again = try #require(Selection(connector: definition, draft: none.setting(.display, enabled: true)))
        #expect(again.choices(for: "folder").isEmpty && again.choices(for: "file").isEmpty)
        #expect(again.scope(false)["resourcePurposes"] == .null)
        #expect(again.revokingAll()["resourcePurposes"] == .object([:]))
    }

    @Test func editorInvalidatesGrantsOnSourceOrScopeChange() throws {
        let granted = source.updating("dataPurposes", .array([.string("localModel")]))
            .updating("resourcePurposes", .object(["folder": .array([.string("localModel")])]))
            .updating("eligible", .bool(true))
        for (field, value) in [
            ("connection", ComponentJSON.string("b")),
            ("operations", .array([.string("read"), .string("refresh")])),
            ("resources", .array([.string("folder"), .string("another")]))
        ] {
            var draft = BindingDraft(existing: granted)
            draft.value = draft.value.updating(field, value)
            #expect(draft.value["dataPurposes"] == .array([]))
            #expect(!draft.value.flag("eligible"))
            #expect(draft.value["resourcePurposes"]?.strings("folder").isEmpty == true)
        }
        let narrowed = source.updating("resources", .array([.string("file")]))
        #expect(Selection.restrictAfterChange(from: source, to: narrowed) == narrowed)
        let legacySource = source.updating("connection", .string("other"))
        #expect(Selection.restrictAfterChange(from: source, to: legacySource) == legacySource)
    }

    @Test func canonicallyEquivalentRootsDoNotInheritEachOthersPermissions() throws {
        let first = "caf\u{e9}", second = "cafe\u{301}"
        let granted = source.updating("resources", .array([.string(first)]))
            .updating("dataPurposes", .array([.string("localModel")]))
            .updating("resourcePurposes", .object([first: .array([.string("localModel")])]))
        let changed = granted.updating("resources", .array([.string(second)]))
        let stripped = Selection.restrictAfterChange(from: granted, to: changed)
        #expect(stripped["dataPurposes"] == .array([]))
        #expect(stripped["resourcePurposes"] == .object([:]))
        let scoped = try #require(Selection(connector: definition, draft: granted))
        #expect(scoped.choices(for: second).isEmpty)
        let both = source.updating("resources", .array([.string(first), .string(second)]))
        let ambiguous = try #require(Selection(connector: definition, draft: both))
        #expect(!ambiguous.canScopeResources)
        #expect(ambiguous.scope(true) == both)
    }
}
