#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH03ReportTests {
    private static let route = ServiceRoute(profile: "fixture.report", operation: "report", action: "read",
        origin: "", endpoint: .anonymous, methods: [], scopes: [], callers: ["view"], inputs: ["resource"],
        uses: Set(DataPurpose.allCases))

    private static func fixture() throws -> (ServerState, CJ, [ComponentBinding]) {
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"fixture","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"traffic","name":"Traffic","entry":"connector/traffic.json"},
                       {"id":"clicks","name":"Clicks","entry":"connector/clicks.json"}]}
        """#.utf8))
        let definition = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"resources":[{"id":"property","type":"resource"}],"operations":[
            {"id":"report","name":"Report","effects":["read","outbound"],"availability":["view"],
             "resources":["property"],"input":{"type":"object","additionalProperties":false},
             "output":{"type":"object","additionalProperties":true},"execution":{
             "adapter":"host","capability":"service","action":"read","profile":{"id":"fixture.report"},"version":1}}]}
        """#.utf8))
        let operation = try #require(definition["operations"]?.arrayValue?.first)
        let package = InstalledComponent(manifest: manifest, source: "sample", hashes: [:], installation: UUID(),
            definitions: ["connector/traffic.json": definition, "connector/clicks.json": definition])
        let area = Area(name: "Web", icon: .book, sortOrder: 0)
        let other = Area(name: "Other", icon: .book, sortOrder: 1)
        var state = ServerState()
        state.workspaceID = UUID()
        state.app.areas = [area, other]
        state.installed = [package.storageKey: package]
        state.components.areaMembers = [area.id: [package.storageKey], other.id: [package.storageKey]]
        var bindings = [ComponentBinding]()
        for (index, entry) in ["traffic", "clicks", "clicks"].enumerated() {
            var binding = ComponentBinding(area: index == 2 ? other.id : area.id,
                component: package.storageKey, kind: .connector, entry: entry)
            binding.generation = UUID()
            let purposes = index == 0 ? DataPurpose.allCases : [.display]
            state.components.settings[binding.id] = .object([
                "operations": .array([.string("report")]), "resources": .array([.string("same-name")]),
                "dataPurposes": .array(purposes.map { .string($0.rawValue) }),
                "expires": .int(Int(Date.now.timeIntervalSince1970) + 600 - index * 60)
            ])
            bindings.append(binding)
        }
        state.bindings = bindings
        return (state, operation, bindings)
    }

    @Test func mixedReportsCannotCrossAreasOrSurviveLossOfOneGrant() throws {
        try DataPurposePolicy.$fixtureRoutes.withValue([Self.route]) {
            var (state, operation, bindings) = try Self.fixture()
            let uses = try bindings.map {
                try ServiceDisplayUse(operation, binding: $0, input: .object(["resource": .string("same-name")]), in: state)
            }
            let report = try ServiceDisplayReport([uses[0], uses[1]], in: state)
            #expect(report.grant.allowed == [.display])
            #expect(report.grant.sources.count == 2)
            #expect(report.grant.expiresAt == uses[1].grant.expiresAt)
            #expect(report.valid(in: state))
            #expect(throws: ComponentAdapterError.denied) { try ServiceDisplayReport([], in: state) }
            #expect(throws: ComponentAdapterError.denied) { try ServiceDisplayReport(uses, in: state) }
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceDisplayReport([uses[0]], in: state, project: UUID())
            }
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceDisplayReport(Array(repeating: uses[0], count: 33), in: state)
            }
            var resumed = state
            resumed.components.areaEpochs = [bindings[0].area: UUID()]
            #expect(!report.valid(in: resumed))
            state.bindings?[1].generation = UUID()
            #expect(!report.valid(in: state))
            #expect(uses[0].valid(in: state))
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceDisplayReport([uses[0], uses[1]], in: state)
            }
            #expect(try ServiceDisplayReport([uses[0]], in: state).valid(in: state))
        }
    }

    @Test func revokePreviewsWithoutDeletingOtherSourcesOrSerializingResults() throws {
        try DataPurposePolicy.$fixtureRoutes.withValue([Self.route]) {
            var (state, operation, bindings) = try Self.fixture()
            let input = CJ.object(["resource": .string("same-name")])
            let source = try ServiceDisplayUse(operation, binding: bindings[0], input: input, in: state)
            let other = try ServiceDisplayUse(operation, binding: bindings[1], input: input, in: state)
            let device = UUID(), first = UUID(), second = UUID()
            let payload = "private-service-preview"
            for (id, display) in [(first, source), (second, other)] {
                state.components.receipts[id] = .object(["status": .string("ok"), "serviceView": .bool(true)])
                state.context.serviceLinks[id] = ServiceLinkPermit(display: display, expires: .distantFuture,
                    origin: device, approver: device, remaining: [payload])
                state.context.pageResults[id] = PageDecisionResult(data: .string(payload), device: device,
                    expires: .distantFuture, serviceView: display)
                state.context.comparisonExports[id] = ComparisonExport(display: display, digest: payload, expires: .distantFuture)
            }
            state.pruneServicePreviews()
            #expect(state.context.comparisonExports[first] != nil)
            #expect(state.context.comparisonExports[second] == nil)
            #expect(state.context.serviceLinks.count == 2)
            #expect(state.context.pageResults.count == 2)
            let bytes = Data(payload.utf8)
            #expect(try state.workspaceSnapshot().range(of: bytes) == nil)
            #expect(try state.workspaceRows().values.allSatisfy { $0.range(of: bytes) == nil })
            var settings = try #require(state.components.settings[bindings[0].id]?.objectValue)
            settings["dataPurposes"] = .array([])
            state.components.settings[bindings[0].id] = .object(settings)
            state.pruneServicePreviews()
            #expect(!source.valid(in: state))
            #expect(other.valid(in: state))
            #expect(state.context.comparisonExports.isEmpty)
            #expect(state.context.serviceLinks[first] == nil)
            #expect(state.context.pageResults[first] == nil)
            #expect(state.context.serviceLinks[second] != nil)
            #expect(state.context.pageResults[second] != nil)
        }
    }
}
#endif
