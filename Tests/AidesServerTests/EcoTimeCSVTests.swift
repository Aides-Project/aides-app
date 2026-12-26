import AidesCore
import Foundation
import Testing

struct EcoTimeCSVTests {
    private typealias Value = ComponentJSON

    private var sample: [String: Value] {
        ["id": .string("35"), "start": .string("2026-01-01T23:45:00+08:00"),
         "stop": .string("2026-01-02T00:15:00+08:00"), "seconds": .number(1800),
         "description": .string("  ＝1+1, \"工时\"\nnext"), "tags": .string("@foo,bar"),
         "workspace": .string("200"), "project": .string("0")]
    }

    private func report(_ entries: [[String: Value]], _ resources: [String] = ["200-0"]) -> ComparisonReport? {
        ComparisonReport(source: .toggl, result: .object([
            "items": .array(entries.map(Value.object)), "source": .string("unreviewed")
        ]), resources: resources)
    }

    @Test func closedEntriesKeepOffsetsAndUnassignedProjectWithoutMergingOverlaps() throws {
        var zero = sample
        zero["id"] = .string("36")
        zero["stop"] = zero["start"]
        zero["seconds"] = .number(0)
        zero["tags"] = .string("")
        zero["description"] = .string("")
        var overlap = sample
        overlap["id"] = .string("37")
        let result = try #require(report([sample, zero, overlap]))
        #expect(result.rows.count == 3)
        #expect(result.trends(yearLabel: "Year", valueLabel: "Value").isEmpty)
        let csv = String(decoding: try #require(result.csv()), as: UTF8.self)
        let lines = csv.components(separatedBy: "\r\n")
        try #require(lines.count == 5)
        #expect(lines[0] == "id,start,stop,seconds,description,tags,workspace,project,source")
        #expect(lines[1] == "\"35\",\"2026-01-01T23:45:00+08:00\",\"2026-01-02T00:15:00+08:00\",1800,\"[text]   ＝1+1, \"\"工时\"\"\nnext\",\"[text] @foo,bar\",\"200\",\"0\",\"Toggl Track\"")
        #expect(lines[2].hasSuffix(#",0,"","","200","0","Toggl Track""#))
        #expect(lines[3].hasPrefix(#""37","#))
        #expect(!csv.contains("unreviewed"))
    }

    @Test func rejectRunningDuplicateExtraFieldsAndUnexpectedProjects() {
        #expect(report([]) == nil)
        #expect(report([sample, sample]) == nil)
        for key in sample.keys {
            var broken = sample
            broken[key] = nil
            #expect(report([broken]) == nil)
        }
        for (key, value) in [("id", Value.string("00")), ("seconds", .number(-1)), ("seconds", .number(1.5)),
                             ("stop", .string("")), ("start", .string("bad date")), ("seconds", .number(42)),
                             ("description", .string("a\0b")), ("tags", .array([])), ("project", .string("1")),
                             ("workspace", .string("201")), ("extra", .string("unapproved"))] {
            var broken = sample
            broken[key] = value
            #expect(report([broken]) == nil)
        }
        #expect(report([sample], []) == nil)
        #expect(report([sample], ["200-1", "200-0"]) == nil)
        #expect(report([sample], ["200-1"]) == nil)
        var assigned = sample
        assigned["project"] = .string("8")
        #expect(report([assigned], ["200-8"]) != nil)
    }

    @Test func onlyBoundViewReadCanUseTheNativeExport() {
        var fields: [String:Value] = [
            "id": .string("compare"), "connection": .string("toggl"),
            "resources": .array([.string("project")]), "availability": .array([.string("view")]),
            "execution": .object(["adapter": .string("host"), "version": .number(1),
                "capability": .string("service"), "action": .string("read"),
                "profile": .object(["id": .string("toggl")])])]
        #expect(ComparisonReport.Source(operation: .object(fields)) == .toggl)
        for key in fields.keys {
            var missing = fields
            missing[key] = nil
            #expect(ComparisonReport.Source(operation: .object(missing)) == nil)
        }
        fields["availability"] = .array([.string("agent"), .string("view")])
        #expect(ComparisonReport.Source(operation: .object(fields)) == nil)
    }
}
