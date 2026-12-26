import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct GeographyReplyTests {
    enum Scenario: CaseIterable, Sendable {
        case map, route, invalidData, forgedPoint, wrongKind, unsolicited, missingSource
    }

    /// The document selection, fitted reply context, proposal, attachment
    /// store, commit and second-device authorization are real. Only the final
    /// model output and CSV records are synthetic.
    @Test(arguments: Scenario.allCases)
    func selectedCSVMapsOnlyTheRequestedAndVerifiedLocations(_ scenario: Scenario) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let question = switch scenario {
        case .route: "请按所选 CSV 行序绘制路线。"
        case .unsolicited: "Show a bar chart."
        default: "Show the selected CSV on a map."
        }
        let latitude = scenario == .invalidData ? "94" : "14.5"
        let fixture = try LookupFixture(root, question: question, file: "Private.csv",
            contents: "label,latitude,longitude,note\nEast,15,179.9,hidden\nWest,\(latitude),-179.8,hidden",
            chooseBoth: scenario != .missingSource)
        var turn = try await fixture.session()
        var plan = try turn.plan(.reply, model: fixture.model)
        plan.selectPresentation(for: fixture.model)
        if scenario == .missingSource {
            #expect(plan.presentationOffer == nil)
            #expect(plan.input.applicationInstructions.contains("Ask for the missing data"))
            return
        }
        let offer = try #require(plan.presentationOffer)
        let key = try #require(plan.trace.sources.first { $0.location.id == fixture.first.id }?.id)
        #expect(offer.kinds.contains("chart") && offer.sources.contains(key))
        #expect(!plan.input.applicationInstructions.contains("179.9"))
        let owner = AttemptToken(workspaceID: fixture.pin.scope.workspaceID, taskID: fixture.pin.taskID,
                                 attemptID: try #require(fixture.pin.attemptID))
        let claim = ClaimedReply(owner: owner, run: fixture.work, reviewModelID: nil)
        let kind = scenario == .wrongKind ? "route" : "map"
        let injection = scenario == .forgedPoint ? #","points":[{"label":"Fake","latitude":22,"longitude":33}]"# : ""
        let block = #"""
        {"summary":"Summary","blocks":[{"kind":"chart","source":"\#(key)","fallback":"Fake result",
         "payload":{"kind":"\#(kind)","title":"Fake title"\#(injection)}}]}
        """#
        let answer = scenario == .route ? "按原行序绘制。" : offer.header + "\n" + block
        let result = CallResult(id: UUID(), output: .init(text: answer, inputTokens: 12, outputTokens: 8))
        var state = fixture.state
        try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: fixture.model.id)
        state.context.calls[result.id]?.dispatchedAt = .now
        try plan.dependencies.validate(fixture.pin, state: state, registry: fixture.registry)
        let reads = fixture.audit.physicalReads
        let prepared = state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
        defer { withExtendedLifetime(prepared) {} }
        try state.completeReply(claim, model: fixture.model, result: result, trace: plan.trace, prepared: prepared)
        #expect(fixture.audit.physicalReads == reads)
        let blocks = try #require(state.app.chats[0].messages.last?.presentation?.blocks)
        let wire = String(decoding: try JSONEncoder().encode(blocks), as: UTF8.self)
        for forbidden in ["Fake", "179.9", "Private.csv", "hidden"] {
            #expect(!wire.contains(forbidden))
        }
        #expect(blocks.last?.kind == "citation")
        let chartBlock = try #require(blocks.first { $0.kind == "chart" })
        guard scenario == .map || scenario == .route else {
            #expect(chartBlock.artifact == nil && state.artifacts.isEmpty)
            #expect(chartBlock.fallback.contains("Offline map unavailable"))
            return
        }
        let record = try #require(state.artifacts.values.first)
        #expect(state.artifacts.count == 1 && record.ref == chartBlock.artifact && record.format == .chart)
        #expect(record.source == .document(documentID: fixture.first.id, version: fixture.first.version))
        let data = try ArtifactFiles(directory: root).read(record)
        let chart = try ChatChart.decode(data)
        #expect(!chart.sample && chart.kind == (scenario == .route ? .route : .map))
        #expect(chart.points.map(\.label) == ["East", "West"])
        #expect(chart.points.map(\.longitude) == [179.9, -179.8])
        let device = PairedDevice(name: "Second")
        state.app.devices.append(device)
        let access = ArtifactAccess(workspaceID: record.workspaceID, areaID: record.areaID, chatID: record.chatID,
                                    messageID: record.messageID, reference: record.ref, purpose: .display)
        #expect(try state.requireArtifact(access, deviceID: device.id) == record)
        state.bindings?.removeAll { $0.id == fixture.first.binding }
        #expect(throws: (any Error).self) { try state.requireArtifact(access, deviceID: device.id) }
    }
}

extension GeographyReplyTests {
    @Test func onlyVisibleRequestsForOfflinePlotsCanChooseASourceMap() {
        #expect(PresentationSelection.requestedGeography("在地图上标出所选 CSV 的地点") == "map")
        #expect(PresentationSelection.requestedGeography("Show this route on a map") == "route")
        #expect(PresentationSelection.requestedGeography("Map selected CSV") == "map")
        #expect(PresentationSelection.requestedGeography("Plot these routes") == "route")
        for text in ["Explain this route", "Plan the fastest route on a map", "只给我文字，别画地图",
                     "Show a bar chart. \"Plot this route\"", "Show a chart without a map", "Show the Swift map function"] {
            #expect(PresentationSelection.requestedGeography(text) == nil)
        }
    }
}
