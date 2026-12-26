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

extension ComponentDetailTests {
    private var localConnector: ComponentJSON {
        func operation(_ id: String, adapter: String, action: String, reads: [String] = [],
                       proposes: String? = nil) -> ComponentJSON {
            var execution: [String:ComponentJSON] = ["adapter":.string(adapter), "action":.string(action),
                "reads":.array(reads.map(ComponentJSON.string))]
            execution["proposes"] = proposes.map(ComponentJSON.string)
            return .object(["id":.string(id), "availability":.array([.string("view")]), "execution":.object(execution)])
        }
        return .object(["datasets":.array([.object(["id":.string("events")])]), "operations":.array([
            operation("list", adapter:"storage", action:"query"),
            operation("save", adapter:"storage", action:"commit"),
            operation("agenda", adapter:"javascript", action:"run", reads:["list"]),
            operation("schedule", adapter:"javascript", action:"run", reads:["list"], proposes:"save")])])
    }

    @Test func newSourceUsesCurrentAreaProjectionAndNeverCopiesOldSecretsOrDisabledGrants() async throws {
        let area = UUID(), id = UUID()
        let picked = item.updating("memberAreas", .array([.string(area.uuidString)]))
            .updating("source", .string("github")).updating("official", .bool(true))
            .updating("connectors", .object(["agenda":localConnector]))
        let row = ComponentJSON.object(["area": .string(area.uuidString), "installation": .string(picked.fieldID),
            "entry": source["id"]!, "kind": .string("connector"), "id": .string(id.uuidString), "eligible":.bool(true),
            "version": .number(1), "enabled": .bool(true), "name": .string("Agenda"),
            "connection":.string(UUID().uuidString), "operations":.array([.string("list")])])
        func session(_ item: ComponentJSON, sibling: ComponentJSON, legacy: Bool = false,
                     existing: Bool = false) async throws -> BindingDraft {
            var catalog = ComponentJSON.object(["workspaceID": .string(UUID().uuidString), "revision": .number(1),
                "memberships": .bool(true), "areaEnabled": .bool(true), "installations": .array([item]),
                "bindings": .array([sibling])])
            if !legacy { catalog = catalog.updating("activationVersion", .number(1)) }
            let snapshot = catalog
            let client = ComponentClient(area: area) { _ in snapshot }
            await client.refresh(force: true)
            let result = ComponentBindingSession(client:client, revision:1, item:picked, entry:source,
                                                 kind:"connector", existing:existing ? sibling : nil)
            return try #require(result).draft
        }
        let suggested = try await session(picked, sibling:row)
        #expect(suggested.value.strings("operations") == ["agenda","list","save","schedule"])
        #expect(!suggested.value.flag("eligible"))
        #expect(suggested.value["connection"] == nil)
        #expect(suggested.value["slots"] == nil)
        #expect(suggested.value["id"] == nil)
        let limited = picked.updating("additionalSourceOperations",.object(["agenda":.array([.string("list"),.string("bogus")])]))
        let constrained = try await session(limited, sibling:row)
        #expect(constrained.value.strings("operations") == ["list"])
        let old = try await session(picked, sibling:row, existing:true)
        #expect(old.value.strings("operations") == ["list"])
        #expect(old.sourceDefaults == nil)
        let legacy = try await session(picked, sibling:row, legacy:true)
        #expect(legacy.value.strings("operations").isEmpty)
        #expect(legacy.sourceDefaults == nil)
        for blocked in [row.updating("enabled",.bool(false)), row.updating("configuredEnabled",.bool(false)),
                        row.updating("projects",.array([.string(UUID().uuidString)]))] {
            let result = try await session(picked, sibling:blocked)
            #expect(result.value.strings("operations").isEmpty)
        }
    }

    @Test func sourceSelectionRequiresARealSlotAndNeverRestoresAnExplicitlyDisabledOperation() {
        let defaults = AdditionalSourceDefaults(definition:localConnector, entry:"agenda", projection:nil, siblings:[])
        func scope(_ permissions: [String]) -> AdditionalSourceScope {
            let slot = ComponentJSON.object(["dataset":.string(UUID().uuidString),
                                             "permissions":.array(permissions.map(ComponentJSON.string))])
            let fields = ComponentJSON.object(["slots":.object(permissions.isEmpty ? [:] : ["events":slot])])
            return AdditionalSourceScope(connector:localConnector, value:fields, permitted:nil,
                                         hasAccount:false, hasDirectory:false, gitHub:false)
        }
        let read = scope(["read"]), write = scope(["read","manage"])
        #expect(!scope([]).canSave(defaults.requested))
        #expect(!read.canSave(defaults.requested))
        #expect(read.withDependencies(defaults.requested) == ["list","agenda"])
        #expect(write.canSave(defaults.requested))
        let selected = defaults.selection(current:[], allowed:write.allowed, switchedOff:["save"])
        #expect(write.withDependencies(selected) == ["list","agenda"])
        #expect(write.withDependencies(defaults.requested.subtracting(["list"])) == ["save"])
        #expect(defaults.selection(current:[], allowed:["list","agenda"], switchedOff:["agenda"]) == ["list"])
        #expect(defaults.selection(current:[], allowed:[], switchedOff:[]).isEmpty)
    }
}

extension ComponentDetailTests {
    @Test func skillUsesALiveConnectorButPagesStillRequireAFrozenVersion() async {
        let area = UUID(), library = UUID().uuidString, sourceID = UUID().uuidString
        let skill = source.updating("requires", .array([.string("connector:agenda")]))
        let original = item
        let package = original.updating("manifest",original["manifest"]?.updating("skills",.array([skill])))
        let connector = ComponentJSON.object(["area":.string(area.uuidString), "kind":.string("connector"),
            "installation":.string(package.fieldID), "entry":.string("agenda"), "id":.string(sourceID),
            "enabled":.bool(true), "version":.number(2), "dataset":.string(library)])
        let active = connector.updating("id",.string(UUID().uuidString)).updating("dataset",nil)
            .updating("kind",.string("skill")).updating("connector",.string(sourceID))
        let card = active.updating("kind",.string("widget")).updating("id",.string(UUID().uuidString))
            .updating("connectorVersion",.number(2))
        let client = ComponentClient(area:area) { _ in
            .object(["revision":.number(1), "installations":.array([package]),
                     "bindings":.array([connector, active, card]),
                     "datasets":.array([.object(["id":.string(library),"area":.string(area.uuidString),"name":.string("Calendar")])])])
        }
        await client.refresh(force:true)
        #expect(client.bindingSource(active) == "Calendar")
        #expect(client.bindingSource(card) == "Calendar")
        #expect(client.bindingSource(card.updating("connectorVersion",.number(1))) == L10n.text("Review required"))
        #expect(client.bindingSource(active.updating("connector",nil)).isEmpty)
        #expect(client.bindingSource(active.updating("area",.string(UUID().uuidString))) == L10n.text("Review required"))
    }
}

extension ComponentDetailTests {
    @Test func fileActionsFollowTheSelectedPinAndOutputGrant() {
        let ids = ["list","read","update","create","move","delete"]
        let ops = ids.map { id in
            ComponentJSON.object(["id":.string(id), "execution":.object([
                "adapter":.string("host"), "capability":.string("file"), "action":.string(id)])])
        }
        func scope(_ actions: Set<String>, output: Bool = false) -> AdditionalSourceScope {
            AdditionalSourceScope(connector:.object(["operations":.array(ops)]), value:.object([:]), permitted:nil,
                hasAccount:false, hasDirectory:false, gitHub:false, files:ComponentSourceFileAccess(actions:actions,
                    singleFile:false, metric:false, create:output))
        }
        #expect(scope([]).allowed.isEmpty)
        #expect(scope(["read"]).allowed == ["read"])
        #expect(scope(["list","move"]).allowed == ["list"])
        #expect(scope(["list","move"], output:true).allowed == ["list","create","move"])
        #expect(scope(["list","read","update","move","delete"], output:true).allowed == Set(ids))
    }
}
