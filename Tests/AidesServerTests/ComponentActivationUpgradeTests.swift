#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct ComponentActivationUpgradeTests {
    private func fields(_ w: LegacyCalendarFixture, intent: [String:CJ]) async throws -> [String:CJ] {
        let state = await w.f.service.store.snapshot()
        let package = try #require(state.installed?[w.installation.uuidString])
        return ["workspaceID": .id(try #require(state.workspaceID)), "area": .id(w.area),
                "installation": .id(w.installation), "version": .string(package.manifest.version),
                "generation": .id(try #require(package.generation)), "revision": .int(state.contextRevision ?? 0),
                "activationVersion": .int(1), "hostCapabilities": HostCapability.advertisement,
                "presentationVersions": .array(NativePresentation.supported.map(CJ.int)), "intent": .object(intent)]
    }

    @Test func newAppleSourceRequiresAnExplicitDecisionAndCannotReplayOldConfirmation() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let intent: [String:CJ] = [
            "operations": .object(["calendar": .array(["list", "agenda"].map(CJ.string))]),
            "enabled": .object(["skill:agenda": .bool(false)])
        ]
        var fields = try await fields(w, intent: intent)
        let plan = try await w.call("activationPreview", fields)
        fields["digest"] = plan["digest"]
        fields["requestID"] = .id(UUID())
        try await w.call("activate", fields)
        let initial = await w.f.service.store.snapshot()
        let source = try #require(initial.bindings?.first { $0.kind == .connector })
        #expect(source.enabled && initial.components.datasets.count == 1)

        let root = try #require(ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"])
        let file = URL(fileURLWithPath: root).appending(path: "comp-calendar/dist/calendar-1.5.0.zip")
        let bytes = try Data(contentsOf: file)
        let checksum = try String(contentsOf: file.appendingPathExtension("sha256"), encoding: .utf8)
        try #require(checksum.split(separator: " ").first.map(String.init) == LocalImport.digest(bytes))
        try await w.call("install", ["zip": .string(bytes.base64EncodedString()), "installation": .id(w.installation)])
        await #expect(throws: (any Error).self) { try await w.call("activate", fields) }
        await #expect(throws: (any Error).self) { try await w.call("activationReceipt", fields) }

        let request = try await self.fields(w, intent: ["repair": .bool(true)])
        let reopened = try await AidesService(host: w.f.service.host)
        let state = await reopened.store.snapshot()
        let review = try state.activationPreview(.object(request), registry: w.registry, device: w.f.owner)
        let rows = try #require(review["entries"]?.arrayValue)
        let apple = try #require(rows.first { $0["kind"] == .string("connector") && $0["entry"] == .string("applecalendar") })
        #expect(apple["status"] == .string("disabled"))
        #expect(apple["reason"] == .string("definitionChanged"))
        #expect(apple["selected"] == .array([]))
        #expect(apple["options"]?.list.first { $0["id"] == .string("delete") }?["selected"] == .bool(false))
        let original = try #require(rows.first { $0["binding"] == .id(source.id) })
        #expect(original["selected"]?.strings.contains("commit") != true)
        #expect(rows.first { $0["kind"] == .string("skill") && $0["entry"] == .string("agenda") }?["status"] == .string("disabled"))
        #expect(Set(initial.components.datasets.keys) == Set(state.components.datasets.keys))
        #expect(state.bindings?.allSatisfy { !$0.enabled } == true)

        var optIn = request
        optIn["intent"] = .object(["repair": .bool(true), "operations": .object(["applecalendar": .array([.string("create")])])])
        let opted = try state.activationPreview(.object(optIn), registry: w.registry, device: w.f.owner)
        let pending = try #require(opted["entries"]?.list.first { $0["kind"] == .string("connector") && $0["entry"] == .string("applecalendar") })
        #expect(pending["selected"] == .array([.string("create")]))
        #expect(pending["status"] != .string("ready") && pending["operations"] == .array([]))
        #expect(state.bindings?.contains { $0.entry == "applecalendar" } == false)
    }

    @Test func replacingAProgramBehindTheSameOperationDoesNotPreselectIt() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        var state = await w.f.service.store.snapshot()
        let original = try #require(state.installed?[w.installation.uuidString])
        let source = try #require(w.connector)
        var hashes = original.hashes
        let script = "connector/scripts/schedule.js"
        try #require(hashes[script] != nil)
        hashes[script] = LocalImport.digest(Data("synthetic change".utf8))
        let next = InstalledComponent(manifest: original.manifest, source: original.source, hashes: hashes,
                                      installation: original.installation, definitions: original.definitions)
        try state.prepareActivationUpgrade(from: original, to: next)
        let selected = try #require(state.components.settings[source.id]?["operations"]?.strings)
        #expect(!selected.contains("schedule"))
        #expect(Set(selected) == Set(["list", "commit", "agenda"]))
    }
}
#endif
