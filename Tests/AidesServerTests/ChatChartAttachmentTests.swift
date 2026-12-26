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
}
