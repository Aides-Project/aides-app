import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ObservationReplyTests {
    enum Scenario: CaseIterable, Sendable {
        case histogram, boxPlot, scatter, timeline, gantt, calendarHeatmap
        case missingValue, missingSource, invalidOffset, forgedPoint, wrongSource, removedFile, revoked

        var chartKind: String {
            switch self {
            case .histogram: "histogram"
            case .boxPlot: "boxPlot"
            case .timeline, .invalidOffset: "timeline"
            case .gantt: "gantt"
            case .calendarHeatmap: "calendarHeatmap"
            default: "scatter"
            }
        }
        var question: String {
            switch self {
            case .histogram: "Show the selected CSV as a histogram."
            case .boxPlot: "请画所选 CSV 的箱线图。"
            case .timeline, .invalidOffset: "请画所选 CSV 的时间线。"
            case .gantt: "Show the selected CSV as a Gantt chart."
            case .calendarHeatmap: "用所选 CSV 绘制日历热力图。"
            case .removedFile: "Show the selected chart."
            default: "Show the selected CSV as a scatter plot."
            }
        }
        var csv: String {
            switch self {
            case .gantt, .timeline:
                "label,start,end,timeZone\nShift,2025-03-09T01:30-08:00,2025-03-09T03:30-07:00,America/Los_Angeles"
            case .invalidOffset: "label,start\nShift,2025-03-09T01:30"
            case .calendarHeatmap: "start,y,timeZone\n2025-03-09T01:30-08:00,2,America/Los_Angeles"
            case .missingValue: "label,x,y\nA,1,3\nB,2,"
            default: "label,x,y,series,note\nA,1,3,X,hidden\nB,2,3,X,hidden\nC,5,4,X,hidden"
            }
        }
    }

    /// Submit the real selected document through planning, artifact preparation
    /// and reply commit. Only the final model text and file data are synthetic.
    @Test(arguments: Scenario.allCases)
    func verifiesProposalsBeforeCommit(_ scenario: Scenario) async throws {
        try await check(scenario, plain: false)
    }

    @Test(arguments: Scenario.allCases.filter { ![.forgedPoint, .wrongSource, .removedFile].contains($0) })
    func plainRepliesDoNotCreateCharts(_ scenario: Scenario) async throws {
        try await check(scenario, plain: true)
    }

    private func check(_ scenario: Scenario, plain: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try LookupFixture(root, question: scenario.question, file: "Private.csv",
                                        contents: scenario.csv, chooseBoth: scenario != .missingSource)
        var turn = try await fixture.session()
        var plan = try turn.plan(.reply, model: fixture.model)
        plan.selectPresentation(for: fixture.model)
        if scenario == .missingSource {
            #expect(plan.presentationOffer?.sources.isEmpty != false)
            #expect(plan.presentationOffer?.kinds.contains("file") != true)
            return
        }
        let offer = try #require(plan.presentationOffer)
        let key = try #require(plan.trace.sources.first { $0.location.id == fixture.first.id }?.id)
        #expect(offer.kinds.contains("chart") && offer.sources.contains(key))
        let owner = AttemptToken(workspaceID: fixture.pin.scope.workspaceID, taskID: fixture.pin.taskID,
                                 attemptID: try #require(fixture.pin.attemptID))
        let claim = ClaimedReply(owner: owner, run: fixture.work, reviewModelID: nil)
        let kind = scenario.chartKind
        let token = scenario == .wrongSource ? "R999" : key
        let injection = scenario == .forgedPoint ? #","points":[{"x":999,"y":999}]"# : ""
        let block = #"""
        {"summary":"Summary","blocks":[{"kind":"chart","source":"\#(token)","fallback":"Fake result",
        "payload":{"kind":"\#(kind)","title":"Fake title"\#(injection)}}]}
        """#
        let answer = plain ? "Summary" : offer.header + "\n" + block
        let result = CallResult(id: UUID(), output: .init(text: answer, inputTokens: 12, outputTokens: 8))
        var state = fixture.state
        try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: fixture.model.id)
        state.context.calls[result.id]?.dispatchedAt = .now
        try plan.dependencies.validate(fixture.pin, state: state, registry: fixture.registry)
        let reads = fixture.audit.physicalReads
        let prepared = state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
        defer { withExtendedLifetime(prepared) {} }
        if scenario == .removedFile { state.documents?.removeAll { $0.id == fixture.first.id } }
        if scenario == .revoked { state.bindings?.removeAll { $0.id == fixture.first.binding } }
        try state.completeReply(claim, model: fixture.model, result: result, trace: plan.trace, prepared: prepared)
        #expect(fixture.audit.physicalReads == reads)
        if scenario == .revoked || scenario == .removedFile {
            #expect(state.artifacts.isEmpty && state.app.chats[0].messages.last?.presentation == nil)
            return
        }
        let blocks = try #require(state.app.chats[0].messages.last?.presentation?.blocks)
        let wire = String(decoding: try JSONEncoder().encode(blocks), as: UTF8.self)
        for forbidden in ["Fake", "Shift", "Private.csv", "hidden", "2025-03-09"] {
            #expect(!wire.contains(forbidden))
        }
        #expect(blocks.last?.kind == "citation")
        if plain || scenario == .wrongSource {
            #expect(!blocks.contains { $0.kind == "chart" } && state.artifacts.isEmpty)
            return
        }
        let blockChart = try #require(blocks.first { $0.kind == "chart" })
        if [.missingValue, .invalidOffset, .forgedPoint].contains(scenario) {
            #expect(blockChart.artifact == nil && state.artifacts.isEmpty)
            #expect(blockChart.fallback.contains(scenario == .invalidOffset ? "所选 CSV" : "selected CSV"))
            return
        }
        let record = try #require(state.artifacts.values.first)
        #expect(state.artifacts.count == 1 && record.ref == blockChart.artifact && record.format == .chart)
        #expect(record.source == .document(documentID: fixture.first.id, version: fixture.first.version))
        let data = try ArtifactFiles(directory: root).read(record)
        let chart = try ChatChart.decode(data)
        #expect(!chart.sample && chart.kind.rawValue == scenario.chartKind)
        #expect(!String(decoding: data, as: UTF8.self).contains("hidden"))
        switch scenario {
        case .timeline, .gantt, .calendarHeatmap:
            #expect(chart.timeZone == "America/Los_Angeles" && chart.points.count == 1)
            #expect(chart.points.first?.start == "2025-03-09T01:30-08:00")
        default:
            #expect(chart.points.map(\.y) == [3, 3, 4])
            #expect(chart.points.map(\.series) == ["X", "X", "X"])
        }
        let device = PairedDevice(name: "Second")
        state.app.devices.append(device)
        let access = ArtifactAccess(workspaceID: record.workspaceID, areaID: record.areaID, chatID: record.chatID,
                                    messageID: record.messageID, reference: record.ref, purpose: .display)
        #expect(try state.requireArtifact(access, deviceID: device.id) == record)
        state.bindings?.removeAll { $0.id == fixture.first.binding }
        #expect(throws: (any Error).self) { try state.requireArtifact(access, deviceID: device.id) }
    }
}
