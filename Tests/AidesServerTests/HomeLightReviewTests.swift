import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeLightReviewTests {
    private let accountID = UUID(), installation = UUID(), revision = UUID()
    private let resource = "Study|light.desk=Desk@hue.dim@single.v1|light.wall=Wall@hue.power"
    private var operations: CJ { .array([.string("devices"), .string("light")]) }

    private func principal(_ generation: UUID) throws -> HostAccount {
        try HostAccount.decode(.object([
            "id": .id(accountID), "generation": .id(generation), "installation": .id(installation),
            "workspace": .id(UUID()), "owner": .id(UUID()), "subject": .id(UUID()),
            "entry": .string("homeassistant"), "declaration": .string("homeassistant"),
            "origin": .string(EcoN01.origin), "name": .string("Synthetic"),
            "endpoint": .string("https://example.invalid"), "method": .string("oauth"),
            "privateNetwork": .bool(false), "permissions": .array([.string("assist.read"), .string("assist.light")])
        ]))
    }

    @Test func onlyAnExplicitReviewCanIdentifySingleTargets() throws {
        let legacy: [String:CJ] = [
            "entry": .string("homeassistant"), "kind": .string("connector"), "enabled": .bool(true),
            "resources": .array([.string(resource)]), "connection": .id(accountID), "operations": operations
        ]
        #expect(try HomeLightReview(.object(legacy)) == nil)
        func input(_ echoes: [String], version: Int = 1) -> [String:CJ] {
            var value = legacy
            value["entry"] = nil
            value["homeLightReview"] = .object(["version": .int(version), "entry": .string("homeassistant"),
                                                 "resources": .array(echoes.map(CJ.string))])
            return value
        }
        let reviewed = input([resource])
        #expect(try HomeLightReview(.object(reviewed))?.confirmed == true)
        #expect(try HomeLightReview(.object(input([])))?.confirmed == false)
        // Old host's mandatory field fails even on an unconfirmed control edit.
        for request in [reviewed, input([])] {
            #expect(throws: (any Error).self) { try CJ.object(request).field("entry") }
        }
        for request in [
            input([resource], version: 2), input([resource, resource]),
            input([resource.replacingOccurrences(of: "dim", with: "power")]),
            reviewed.merging(["entry": .string("homeassistant")]) { _, new in new },
            reviewed.merging(["kind": .string("view")]) { _, new in new },
            reviewed.merging(["operations": .array([.string("devices")])]) { _, new in new },
            reviewed.merging(["enabled": .bool(false)]) { _, new in new }
        ] {
            #expect(throws: ComponentAdapterError.denied) { try HomeLightReview(.object(request)) }
        }
        for text in ["Study|light.desk=Desk@hue.dim", "Study|light.desk=Desk@hue.group@single.v1",
                     "Study|light.desk=Desk@single.v1@single.v1", "Study|sensor.t=Temp@single.v1"] {
            var request = input([text])
            request["resources"] = .array([.string(text)])
            #expect(throws: ComponentAdapterError.denied) { try HomeLightReview(.object(request)) }
        }
        let unicode = resource.replacingOccurrences(of: "Study", with: "Café")
        var changed = input([unicode])
        changed["resources"] = .array([.string(unicode.decomposedStringWithCanonicalMapping)])
        #expect(throws: ComponentAdapterError.denied) { try HomeLightReview(.object(changed)) }
    }

    @Test func restoringAReviewCannotChangeItsRecipientOrScope() throws {
        let account = try principal(UUID())
        var binding = ComponentBinding(area: UUID(), component: installation.uuidString,
                                       kind: .connector, entry: "homeassistant")
        binding.generation = UUID()
        binding.version = 2
        var settings: [String:CJ] = [
            "connection": .id(accountID), "operations": operations, "resources": .array([.string(resource)])
        ]
        let selected = resource
        func allowed(_ binding: ComponentBinding, _ settings: [String:CJ], _ principal: HostAccount,
                     _ installed: UUID?, _ selector: String) throws -> Set<String> {
            try HomeLightReview.room(selector, binding: binding, settings: .object(settings),
                                     account: principal, installation: installed).confirmedSingles
        }
        #expect(try allowed(binding, settings, account, revision, selected).isEmpty)
        settings[HomeLightReview.storageKey] = try HomeLightReview.pin(binding: binding, settings: settings,
                                                                     account: account, installation: revision)
        let restored = try AppJSON.decoder().decode([String:CJ].self, from: AppJSON.encoder().encode(settings))
        #expect(try allowed(binding, restored, account, revision, selected) == ["light.desk"])
        #expect(try allowed(binding, restored, account, nil, selected).isEmpty)
        #expect(try allowed(binding, restored, account, UUID(), selected).isEmpty)
        let renewed = try account.replacingGenerationForLightReview()
        #expect(try allowed(binding, restored, renewed, revision, selected).isEmpty)
        for mutate in [
            { (v: inout ComponentBinding) in v.generation = UUID() },
            { (v: inout ComponentBinding) in v.version += 1 },
            { (v: inout ComponentBinding) in v.enabled = false },
            { (v: inout ComponentBinding) in v.projects = [UUID()] }
        ] {
            var copy = binding
            mutate(&copy)
            #expect(try allowed(copy, restored, account, revision, selected).isEmpty)
        }
        for (field, value) in [("operations", CJ.array([.string("devices")])), ("connection", .id(UUID())),
                               (HomeLightReview.storageKey, .bool(true))] {
            var edited = restored
            edited[field] = value
            #expect(try allowed(binding, edited, account, revision, selected).isEmpty)
        }
        for text in [selected.replacingOccurrences(of: "dim", with: "power"),
                     selected.replacingOccurrences(of: "light.desk", with: "light.other"),
                     selected.replacingOccurrences(of: "@single.v1", with: "")] {
            var edited = restored
            edited["resources"] = .array([.string(text)])
            #expect(try allowed(binding, edited, account, revision, text).isEmpty)
            #expect(throws: ComponentAdapterError.denied) {
                try allowed(binding, edited, account, revision, selected)
            }
        }
    }
}

private extension HostAccount {
    func replacingGenerationForLightReview() throws -> HostAccount {
        var fields = try #require(CJ.encoding(self).objectValue)
        fields["generation"] = .id(UUID())
        return try HostAccount.decode(.object(fields))
    }
}
