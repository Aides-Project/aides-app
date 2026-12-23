import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

enum KeynoteFixture {
    typealias Fields = [String: ComponentJSON]
    static let edit: Fields = ["name": .string("Target.key"), "version": .string("v1")]
    static let page: Fields = ["slide": .number(1)]
    static let text: Fields = ["part": .string("title"), "text": .string("Intro")]

    static func invocation(_ operation: String, _ fields: Fields, caller: String = "view",
                           approved: Bool = true) -> AppleInvocation {
        AppleInvocation(workspace: UUID(), origin: UUID(), host: nil, approver: approved ? UUID() : nil,
            target: UUID(), area: UUID(), project: nil, component: "presentations", installation: UUID(),
            binding: UUID(), generation: UUID(), resource: "opaque", profile: "apple.keynote", operation: operation,
            input: .object(fields), mutation: true, caller: caller)
    }
}

struct KeynoteContractTests {
    typealias F = KeynoteFixture
    let version: F.Fields = ["version": .string("v1")]
    let editPage = F.edit.merging(F.page) { $1 }
    func plan(_ operation: String, _ fields: F.Fields) throws -> KeynotePlan {
        try KeynotePlan(F.invocation(operation, fields))
    }

    @Test func everyShippedOperationUsesAnExactSchema() throws {
        func details(_ more: F.Fields) -> F.Fields { editPage.merging(more) { $1 } }
        let requests: [String: F.Fields] = [
            "templates": [:], "inspect": ["slide": .number(1), "includeNotes": .bool(true)],
            "create": ["name": .string("空白.key")], "open": version, "savecopy": F.edit,
            "export": ["name": .string("PDF.pdf"), "version": .string("1"), "format": .string("pdf")],
            "addslide": F.edit.merging(["layout": .string("Blank")]) { $1 },
            "duplicate": details(["after": .number(1)]), "reorder": details(["after": .number(3)]),
            "layout": details(["layout": .string("Title")]), "text": details(F.text),
            "image": details(["x": .number(0), "y": .number(20), "width": .number(500), "height": .number(220)]),
            "table": details(["rows": .string("Column\t2\r\nData\t1")]),
            "chart": details(["kind": .string("line"), "rows": .string("\t1\t2\nA\t-1\t2")]),
            "notes": details(["text": .string("")]), "present": version.merging(F.page) { $1 },
            "next": [:], "previous": [:], "stop": [:]
        ]
        let routes = AppleRoute.all.filter { $0.profile == "apple.keynote" }
        #expect(Set(routes.map(\.operation)) == Set(requests.keys))
        for (op, fields) in requests {
            let good = try plan(op, fields)
            #expect(good.needsImage == (op == "image"))
            #expect((good.version != nil) == (fields["version"] != nil))
            for extra in ["path", "script", "extra", "resource"] {
                #expect(throws: AppleFailure.self) { try plan(op, fields.merging([extra: .string("apple")]) { $1 }) }
            }
            #expect(throws: AppleFailure.self) { try KeynotePlan(F.invocation(op, fields, approved: false)) }
            if ["open", "present", "next", "previous", "stop"].contains(op) {
                #expect(throws: AppleFailure.self) { try KeynotePlan(F.invocation(op, fields, caller: "agent")) }
            }
        }
    }

    @Test func noTraversalWrongFormatsCoercionOrUnpinnedEdits() {
        for name in ["../a.key", "a:b.key", "/a.key", "a.exe", ".a.key", "a\u{202e}.key", "a.key\0"] {
            #expect(throws: AppleFailure.self) { try plan("create", ["name": .string(name)]) }
        }
        #expect(throws: AppleFailure.self) { try plan("export", F.edit.merging(["format": .string("pdf")]) { $1 }) }
        #expect(throws: AppleFailure.self) { try plan("savecopy", ["name": .string("a.key")]) }
        #expect(throws: AppleFailure.self) { try plan("inspect", ["includeNotes": .number(1)]) }
        for index: ComponentJSON in [.number(1.5), .number(0), .string("1"), .bool(true), .number(1e300)] {
            #expect(throws: AppleFailure.self) { try plan("inspect", ["slide": index]) }
        }
    }

    @Test func refuseFormulasRaggedTablesAndUnsafeNumbers() {
        for rows in ["a\tb\nc", " \t=1", "\n", "a\t @sum(A1)", "x\t\u{2067}y", String(repeating: "a\n", count: 15)] {
            #expect(throws: AppleFailure.self) { try plan("table", editPage.merging(["rows": .string(rows)]) { $1 }) }
        }
        for rows in ["\tX\nA\t-1", "\tX\nA\tNaN", "\tX\nA\t=1", "\tX\nA\t1e999", "\tX\nA\t1\nB\t1"] {
            let fields: F.Fields = ["kind": .string("pie"), "rows": .string(rows)]
            #expect(throws: AppleFailure.self) { try plan("chart", editPage.merging(fields) { $1 }) }
        }
    }
}
