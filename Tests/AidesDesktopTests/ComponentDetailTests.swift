import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentDetailTests {
    private let source = ComponentJSON.object(["id": .string("agenda"), "name": .string("Agenda")])
    private var item: ComponentJSON {
        .object(["id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
            "manifest": .object(["id": .string("calendar"), "name": .string("Calendar"),
                                 "connectors": .array([source]), "skills": .array([source]), "widgets": .array([source])])])
    }

    @Test func selectingOneOfManyIdenticalTitlesNeverExpandsAllOrRebinds() throws {
        let rows = (0..<800).map { _ in item }
        let picked = rows[398]
        let target = try #require(ComponentSetupTarget(picked, device: UUID(), reset: 0))
        let selection = try #require(ComponentDetailSelection(installation: picked.fieldID, target: target))
        #expect(selection.resolve(rows) == picked)
        #expect(selection.resolve(rows + [picked]) == nil)
        #expect(selection.resolve([picked.updating("generation", .string(UUID().uuidString))]) == nil)
        #expect(selection.resolve([picked.updating("invalid", .bool(true))]) == nil)
        #expect(ComponentDetailSelection(installation: rows[0].fieldID, target: target) == nil)
        #expect(ComponentDetailSelection(installation: nil, target: nil) == nil)
        let selected = try #require(selection.resolve(rows))
        #expect(Set(ComponentSettingsEntry.list(in: selected).map(\.id)).count == 3)
    }

    @Test func olderAmbiguousSchemasAreHiddenAndTypedSchemasStayDistinct() {
        let form = ComponentJSON.object(["configuration": .string("old")])
        let legacy = item.updating("pages", .object(["agenda": form]))
        #expect(ComponentSettingsEntry.configuration(legacy, kind: "widget", entry: "agenda") == nil)
        let unique = legacy.updating("manifest", legacy["manifest"]?.updating("skills", nil))
        #expect(ComponentSettingsEntry.configuration(unique, kind: "widget", entry: "agenda") == .string("old"))
        let typed = legacy.updating("entryConfigurations", .object(["skill.agenda": .string("skill"),
                                                                     "widget.agenda": .string("widget")]))
        for kind in ["widget", "skill"] {
            #expect(ComponentSettingsEntry.configuration(typed, kind: kind, entry: "agenda") == .string(kind))
        }
    }

    @Test func defaultsCannotChooseACredentialOrSmuggleFreeTextViaAnArray() {
        let ref = ComponentJSON.object(["format": .string("credential"), "type": .string("string"), "default": .string("a")])
        let schema = ComponentJSON.object(["required": .array([.string("token")]), "properties": .object([
            "token": ref, "list": .object(["type": .string("array"), "items": ref, "default": .array([.string("a")])]),
            "title": .object(["type": .string("string"), "default": .string("Example")])])])
        let initial = ComponentConfiguration.applyingDefaults(schema, to: .object([:]))
        #expect(initial == .object(["title": .string("Example")]))
        let chosen = initial.updating("token", .string("a"))
        let row = ComponentJSON.object(["id": .string("a"), "name": .string("Sample")])
        let choices = [row, row.updating("id", .string("b"))]
        func valid(_ value: ComponentJSON, _ rows: [ComponentJSON]) -> Bool {
            ComponentConfiguration.validReferences(schema: schema, value: value, references: ["credential": rows])
        }
        #expect(!valid(initial, choices))
        #expect(valid(chosen, choices))
        #expect(!valid(chosen, []))
        #expect(!valid(chosen, choices + [row]))
        #expect(!valid(chosen, [row.updating("quarantined", .bool(true))]))
        #expect(!valid(chosen.updating("list", .array([.string("free text")])), choices))
        #expect(valid(chosen.updating("list", .array([.string("b")])), choices))
        #expect(Set(choices.map { ComponentConfiguration.choiceLabel($0, in: choices) }).count == 2)
    }

    @Test func revisionRefreshRetainsDraftWhileRemovalInvalidatesIt() async throws {
        let area = UUID()
        let picked = item.updating("memberAreas", .array([.string(area.uuidString)]))
        let row = ComponentJSON.object(["area": .string(area.uuidString), "installation": .string(picked.fieldID),
            "entry": source["id"]!, "kind": .string("connector"), "id": .string(UUID().uuidString),
            "version": .number(1), "enabled": .bool(true), "name": .string("Agenda")])
        let sibling = row.updating("id", .string(UUID().uuidString))
        final class Fixture { var value: ComponentJSON = .null }
        let snapshot = Fixture()
        snapshot.value = ComponentJSON.object(["workspaceID": .string(UUID().uuidString), "revision": .number(1),
            "memberships": .bool(true), "areaEnabled": .bool(true), "installations": .array([picked]),
            "bindings": .array([row, sibling])])
        let client = ComponentClient(area: area) { _ in snapshot.value }
        await client.refresh(force: true)
        let editor = try #require(ComponentBindingSession(client: client, revision: 1, item: picked,
                                                         entry: source, kind: "connector", existing: sibling))
        #expect(editor.draft.value.fieldID == sibling.fieldID)
        #expect(ComponentBindingSession(client: client, revision: 1, item: picked, entry: source,
                                        kind: "skill", existing: sibling) == nil)
        snapshot.value = snapshot.value.updating("revision", .number(2))
        await client.refresh(force: true)
        #expect(editor.isVisible(in: client))
        #expect(editor.revision != client.revision)
        await #expect(throws: (any Error).self) { try await client.change("bind", [:], at: editor.revision) }
        snapshot.value = snapshot.value.updating("bindings", .array([row]))
        await client.refresh(force: true)
        #expect(!editor.isVisible(in: client))
        snapshot.value = snapshot.value.updating("bindings", .array([row, sibling])).updating("workspaceID", .string(UUID().uuidString))
        await client.refresh(force: true)
        #expect(!editor.isVisible(in: client))
    }

    @Test func nativeDetailLabelsAreLocalized() {
        for key in ["Sources and actions", "Advanced setup", "Add another source…", "Remove unavailable references"] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }
}

extension ComponentDetailTests {
    @Test func legacyCommunityInstallationDoesNotUseOfficialActivation() {
        let original = item.updating("source", .string("github"))
        #expect(!ComponentDetailSelection.canActivate(original))
        #expect(ComponentDetailSelection.canActivate(original.updating("official", .bool(true))))
        #expect(!ComponentDetailSelection.canActivate(original.updating("official", .bool(true)).updating("invalid", .bool(true))))
    }

    @Test func discardConfirmationIsBoundToExactlyOnePageAndRevision() {
        let page = ComponentJSON.object(["title": .string("Meeting")])
        let draft = ComponentJSON.object(["time": .string("10:00")])
        let binding = ComponentJSON.object(["id": .string("a"), "version": .number(1)])
        let pending = ComponentRenderer.Replacement(action: nil, row: .null, fields: draft, binding: binding, page: page)
        #expect(pending.current(fields: draft, binding: binding, page: page))
        #expect(!pending.current(fields: draft.updating("time", .string("11:00")), binding: binding, page: page))
        #expect(!pending.current(fields: draft, binding: binding.updating("version", .number(2)), page: page))
        #expect(!pending.current(fields: draft, binding: nil, page: page))
        #expect(!pending.current(fields: draft, binding: binding, page: .null))
    }
}

extension ComponentDetailTests {
    @Test func returningFromSignInCannotChooseAnAccountByItsName() {
        let id = UUID()
        let account = ComponentJSON.object(["name": .string("Personal"), "installation": .string("selected"),
                                            "entry": .string("agenda"), "id": .string(id.uuidString)])
        let other = account.updating("id", .string(UUID().uuidString))
        func match(_ choices: [ComponentJSON]) -> ComponentJSON? {
            ComponentSettingsEntry.connection(id, in: choices, installation: "selected", entry: "agenda")
        }
        #expect(match([other, account]) == account)
        #expect(match([other]) == nil)
        #expect(match([account.updating("entry", .string("another"))]) == nil)
        #expect(match([account.updating("installation", .string("another"))]) == nil)
        #expect(match([account, account]) == nil)
    }
}
