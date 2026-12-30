#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct OrdinaryRecordLookupTests {
    private func activate(_ fixture: LegacyCalendarFixture, installation: UUID,
                          intent: [String:CJ] = [:]) async throws -> (ServerState, CJ) {
        let state = await fixture.f.service.store.snapshot()
        let package = try #require(state.installed?[installation.uuidString])
        var request: [String:CJ] = [
            "activationVersion": .int(1), "area": .id(fixture.area),
            "workspaceID": .id(try #require(state.workspaceID)), "installation": .id(installation),
            "generation": .id(try #require(package.generation)), "version": .string(package.manifest.version),
            "revision": .int(state.contextRevision ?? 0), "hostCapabilities": HostCapability.advertisement,
            "presentationVersions": .array(NativePresentation.supported.map(CJ.int)), "intent": .object(intent)
        ]
        let preview = try await fixture.call("activationPreview", request)
        request["digest"] = preview["digest"]
        request["requestID"] = .id(UUID())
        try await fixture.call("activate", request)
        let source = try #require(preview["entries"]?.list.first { $0["kind"] == .string("connector") })
        return (await fixture.f.service.store.snapshot(), source)
    }

    private func event(_ title: String, _ flags: [String:CJ] = [:]) -> CJ {
        var fields: [String:CJ] = ["id": .string(UUID().uuidString), "version": .int(1), "title": .string(title),
                                  "date": .string("2033-05-06"), "time": .string("14:00"), "timeZone": .string("UTC")]
        fields.merge(flags) { _, value in value }
        return .object(fields)
    }

    @Test(arguments: [false, true])
    func freshCalendarAllowsOnlyOrdinaryHostReadsAndRechecksScope(readOnly: Bool) async throws {
        let fixture = try await LegacyCalendarFixture(joined: false)
        defer { fixture.f.cleanup() }
        let intent: [String:CJ] = readOnly ? ["operations": .object(["calendar": .array([.string("list")])])] : [:]
        let (saved, source) = try await activate(fixture, installation: fixture.installation, intent: intent)
        #expect(source["resources"]?.list.first?["ordinaryRecordLookup"] == .bool(true))
        #expect(saved.bindings?.allSatisfy { !$0.eligible } == true)
        let data = try #require(saved.components.datasets.values.first)
        #expect(data.ordinaryRecordScope != nil)
        let binding = try #require(saved.bindings?.first { $0.kind == .connector })
        let settings = try #require(saved.components.settings[binding.id])
        #expect(settings["slots"]?["calendar"]?["permissions"]?.strings.contains("outbound") == false)

        let reopened = try await AidesService(host: fixture.f.service.host)
        var state = await reopened.store.snapshot()
        state.components.datasets[data.id]?.records["events"] = [
            event("Review ordinary"), event("Review 病历"), event("Review 病历 护照号：A1234567"),
            event("Review private", ["private": .bool(true)]),
            event("Review offline", ["localOnly": .bool(true)]), event("Review refused", ["eligible": .bool(false)]),
            event("Review blocked", ["outbound": .bool(false)]), event("Review password=FakeMarker")
        ]
        let lookup = try RecordDatasetSearch(data.id, in: state)
        let hits = try lookup.search("Review", local: false).hits
        #expect(hits.map(\.title) == ["Review ordinary", "Review 病历"])
        let refs = hits.map(\.source)
        let adapter = RecordWorkspaceAdapter()
        let snapshot = try adapter.freeze(in: state)
        for ref in refs {
            #expect(!ref.localOnly && ref.binding == binding.id && ref.area == fixture.area)
            #expect(adapter.allows(ref, frozen: snapshot, in: state))
        }
        for change in ["pause", "disable", "membership", "scope", "owner", "connection", "source", "oldStore", "rebind"] {
            var other = state
            switch change {
            case "pause": other.components.pausedAreas = [fixture.area]
            case "membership": other.components.areaMembers = [:]
            case "disable":
                let i = try #require(other.bindings?.firstIndex { $0.id == binding.id })
                other.bindings?[i].enabled = false
            case "scope": other.workspaceID = UUID()
            case "owner": other.components.datasets[data.id]?.manager = UUID()
            case "connection":
                var config = settings.objectValue ?? [:]
                config["connection"] = .id(UUID())
                other.components.settings[binding.id] = .object(config)
            case "source": other.components.datasets[data.id]?.source = UUID()
            case "oldStore": other.components.datasets[data.id]?.ordinaryRecordScope = nil
            default:
                var raw = settings.objectValue ?? [:]
                raw["id"] = .id(binding.id)
                raw["version"] = .int(binding.version)
                raw["area"] = .id(binding.area)
                raw["installation"] = .string(binding.component)
                raw["kind"] = .string("connector")
                raw["entry"] = .string(binding.entry)
                raw["eligible"] = .bool(false)
                _ = try other.saveBinding(.object(raw), registry: fixture.registry, device: fixture.f.owner)
            }
            let changed = try RecordDatasetSearch(data.id, in: other)
            #expect(try changed.search("Review", local: false).hits.isEmpty, "change: \(change)")
            for ref in refs {
                #expect(throws: (any Error).self) { try changed.resolve(ref) }
                #expect(!adapter.allows(ref, frozen: snapshot, in: other))
            }
        }
    }

    @Test func sameIntentCannotMakeAReusedDatasetOrLegacyRepairCloudReadable() async throws {
        for repair in [false, true] {
            let fixture = try await LegacyCalendarFixture(joined: repair)
            defer { fixture.f.cleanup() }
            var intent: [String:CJ] = ["repair": .bool(true)]
            if !repair {
                let fields: [String:CJ] = ["area": .id(fixture.area), "entry": .string("calendar"),
                                           "installation": .id(fixture.installation), "name": .string("Calendar")]
                let result = try await fixture.call("createDataset", fields)
                let selected: CJ = .object(["id": .id(try result.identifier("dataset")), "revision": .int(0)])
                intent["datasets"] = .object(["calendar": .object(["calendar": selected])])
            }
            let (saved, source) = try await activate(fixture, installation: fixture.installation, intent: intent)
            #expect(source["resources"]?.list.first?["ordinaryRecordLookup"] == nil)
            let dataset = try #require(saved.components.datasets.values.first)
            #expect(dataset.ordinaryRecordScope == nil)
            var state = saved
            state.components.datasets[dataset.id]?.records["events"] = [event("Review ordinary")]
            let lookup = try RecordDatasetSearch(dataset.id, in: state)
            #expect(try lookup.search("Review", local: false).hits.isEmpty)
            #expect(try lookup.search("Review", local: true).hits.count == 1)
        }
    }

    @Test func financeSearchPreservesLiteralTermsAndCloudEligibility() async throws {
        let fixture = try await LegacyCalendarFixture(joined: false)
        defer { fixture.f.cleanup() }
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"])
        let url = URL(fileURLWithPath: root).appending(path: "comp-finance/dist/finance-1.4.0.zip")
        let data = try Data(contentsOf: url)
        let sum = try String(contentsOf: url.appendingPathExtension("sha256"), encoding: .utf8)
        try #require(sum.split(separator: " ").first.map(String.init) == LocalImport.digest(data))
        let result = try await fixture.call("install", ["zip": .string(data.base64EncodedString())])
        let (saved, _) = try await activate(fixture, installation: result.identifier("installation"))
        let id = try #require(saved.components.datasets.values.first?.id)
        var state = saved
        func row(_ label: String, _ amount: String, restricted: Bool = false) -> CJ {
            .object(["id": .string(UUID().uuidString), "date": .string("2033-05-06"), "version": .int(1),
                     "category": .string("Airfare"), "amount": .string(amount), "description": .string(label),
                     "private": .bool(restricted)])
        }
        state.components.datasets[id]?.records["records"] = [
            row("Travel", "1.50"), row("Travel", "2.25"), row("Review", "9.60", restricted: true)
        ]
        let lookup = try RecordDatasetSearch(id, in: state)
        #expect(try lookup.search("total for Airfare", local: false).hits.isEmpty)
        let visible = try lookup.search("Airfare", local: false).hits
        #expect(visible.count == 2 && visible.allSatisfy { !$0.source.localOnly && $0.source.position.hasPrefix("row:") })
        #expect(visible.allSatisfy { !$0.excerpt.contains("9.60") })
        #expect(saved.bindings?.allSatisfy { !$0.eligible } == true)
        #expect(try lookup.search("Airfare", local: true).hits.count == 3)
        state.components.datasets[id]?.records["records"] = [
            row("total for Airfare", "1.50"), row("Travel", "2.25"), row("total for Airfare", "9.60", restricted: true)
        ]
        let changed = try RecordDatasetSearch(id, in: state)
        let exact = try changed.search("total for Airfare", local: false).hits
        #expect(exact.count == 1 && exact.first?.excerpt.contains("1.50") == true)
    }
}
#endif
