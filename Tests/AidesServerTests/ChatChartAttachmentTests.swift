import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatChartAttachmentTests {
    private let trend: [String: ComponentJSON] = [
        "kind": .string("area"), "title": .string("Practice"), "unit": .string("min"),
        "sample": .bool(true), "points": .array([.object(["label": .string("Mon"), "y": .number(20)]),
                                                 .object(["label": .string("Tue")])])
    ]

    @Test func exampleRoundTripPreservesItsProvenanceAndGaps() throws {
        let result = try #require(ReplyAttachment.exampleChart(.object(trend)))
        #expect(result.source == .generated && result.format == .chart)
        #expect(result.replacing == nil && result.expiresAt == nil)
        let chart = try ChatChart.decode(result.data)
        #expect(chart.sample && chart.points.map(\.y) == [20, nil])
    }

    @Test func rejectBogusSourcesAndMalformedExamples() {
        for value: ComponentJSON? in [nil, .bool(false), .number(1), .string("true"), .null] {
            var fields = trend
            fields["sample"] = value
            #expect(ReplyAttachment.exampleChart(.object(fields)) == nil)
        }
        for key in ["file", "source", "sampling", "operation", "verified", "model", "url"] {
            var fields = trend
            fields[key] = .string("user-selected")
            #expect(ReplyAttachment.exampleChart(.object(fields)) == nil)
        }
    }

    @Test func hostSamplesNeverShipExpressionProposals() throws {
        var fields: [String: ComponentJSON] = [
            "kind": .string("function"), "sample": .bool(true), "title": .string("Wave"),
            "sampling": .object(["y": .string("sin(x)"), "lower": .number(-1),
                                 "upper": .number(1), "count": .number(101)])
        ]
        let result = try #require(ReplyAttachment.exampleChart(.object(fields)))
        let chart = try ChatChart.decode(result.data)
        #expect(chart.kind == .function && chart.sample)
        #expect(chart.points.count == 101)
        #expect(chart.points[50].x == 0 && chart.points[50].y == 0)
        let json = String(decoding: result.data, as: UTF8.self)
        #expect(!json.contains("sampling") && !json.contains("sin(x)"))
        fields["points"] = .array([.object(["x": .number(0), "y": .number(100)])])
        #expect(ReplyAttachment.exampleChart(.object(fields)) == nil)
        fields["points"] = nil
        fields["sample"] = .bool(false)
        #expect(ReplyAttachment.exampleChart(.object(fields)) == nil)
        fields["sample"] = .bool(true)
        fields["sampling"] = .object(["y": .string("alert(x)"), "lower": .number(-1),
                                      "upper": .number(1), "count": .number(101)])
        #expect(ReplyAttachment.exampleChart(.object(fields)) == nil)
    }

    @Test func negotiatedCurveSurvivesAHostFileRoundTripWithoutItsFormula() throws {
        let offer = PresentationOffer(kinds: ["markdown", "chart"])
        let answer = """
        \(offer.header)
        {"summary":"A gap at zero.","blocks":[
          {"kind":"markdown","text":"A gap at zero."},
          {"kind":"chart","fallback":"Two branches.","payload":{
            "kind":"function","sample":true,"title":"Two branches",
            "sampling":{"y":"1/x","lower":-1,"upper":1,"count":5}
          }}
        ]}
        """
        let proposal = PresentationProposal.parse(answer, offer: offer)
        #expect(proposal.blocks.map(\.kind) == ["markdown", "chart"])
        let block = try #require(proposal.blocks.last)
        #expect(block.source == nil)
        let payload = try #require(block.payload)
        let reply = try #require(ReplyAttachment.exampleChart(payload))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ArtifactFiles(directory: directory)
        let prepared = try files.prepare(data: reply.data, format: reply.format, workspaceID: UUID(),
                                         chatID: UUID(), messageID: UUID(), areaID: nil, projectID: nil, source: reply.source)
        var index = [UUID: ArtifactRecord]()
        try prepared.insert(into: &index)
        let record = try #require(index[prepared.record.blobID])
        let data = try files.read(record)
        #expect(!String(decoding: data, as: UTF8.self).contains("1/x"))
        let chart = try ChatChart.decode(data)
        #expect(chart.points.map(\.y) == [-1, -2, 2, 1])
        #expect(chart.points[2].move == true)
    }
}
