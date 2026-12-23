import AidesCore
import Testing
@testable import AidesDesktop

struct PagesContractTests {
    private typealias Input = [String: ComponentJSON]
    private let source: Input = ["version": .string("rev"), "name": .string("月报.pages")]

    @Test func exactRoutesAndScopedFiles() throws {
        let cases: [String: Input] = [
            "templates": ["offset": .number(20)], "inspect": ["part": .string("body")],
            "open": ["version": .string("rev")], "create": ["name": .string("新建.pages")],
            "savecopy": [:], "page": [:], "section": [:],
            "export": ["name": .string("report.docx"), "format": .string("word")],
            "paragraph": ["index": .number(1), "text": .string("Next")],
            "replace": ["part": .string("placeholder"), "index": .number(2), "tag": .string("月"), "whole": .bool(true), "text": .string("")],
            "style": ["part": .string("item"), "index": .number(1), "size": .number(24)],
            "table": ["page": .number(1), "rows": .string("Year\t预算\n2026\t100")],
            "image": ["page": .number(2), "x": .number(10), "y": .number(20), "width": .number(100), "height": .number(80)]
        ]
        #expect(Set(cases.keys) == Set(AppleRoute.all.filter { $0.profile == "apple.pages" }.map(\.operation)))
        for (op, fields) in cases {
            let values = ["templates","inspect","open","create"].contains(op) ? fields : source.merging(fields) { _, v in v }
            let plan = try PagesPlan(operation: op, input: .object(values))
            #expect(plan.requiresSource == !["templates","create"].contains(op))
            #expect(plan.version == values["version"]?.stringValue)
            #expect(plan.name == values["name"]?.stringValue)
            for key in ["path", "script", "url", "device", "selector", "payload", "bookmark", "file"] {
                #expect(throws: AppleFailure.invalid) {
                    try PagesPlan(operation: op, input: .object(values.merging([key: .string("x")]) { _, v in v }))
                }
            }
        }
    }

    @Test func noEmptyOrMissingMatchMayEscalateToReplacingTheEntireBody() throws {
        let target = source.merging(["part": .string("body"), "text": .string("January")]) { _, b in b }
        func plan(_ parameters: Input) throws -> PagesPlan {
            try PagesPlan(operation: "replace", input: .object(target.merging(parameters) { _, b in b }))
        }
        for fields: Input in [[:], ["find": .string("")], ["whole": .bool(false)], ["whole": .string("true")],
                              ["whole": .bool(true), "find": .string("December")],
                              ["whole": .bool(true), "find": .string("")]] {
            #expect(throws: AppleFailure.invalid) { try plan(fields) }
        }
        _ = try plan(["find": .string("December")])
        _ = try plan(["whole": .bool(true)])
    }

    @Test func rejectsScopeAndFormatAmbiguity() {
        let cases: [(String, Input)] = [
            ("open", [:]), ("open", ["version": .null]), ("savecopy", ["name": .string("a.pages")]),
            ("create", ["name": .string("../a.pages")]), ("create", ["name": .string("~x.pages")]),
            ("create", ["name": .string("a.pages\u{0}")]), ("create", ["name": .string("z:other.pages")]),
            ("export", source.merging(["format": .string("pdf")]) { a,_ in a }),
            ("inspect", ["part": .string("body"), "index": .number(2)]),
            ("templates", ["offset": .number(-1)]), ("templates", ["offset": .number(0.5)]),
            ("create", source), ("open", source), ("inspect", ["part": .string("document")])
        ]
        for (op, fields) in cases {
            #expect(throws: AppleFailure.invalid) { try PagesPlan(operation: op, input: .object(fields)) }
        }
    }

    @Test func rejectsInvalidEditsBeforeLaunchingPages() {
        var cases: [(String, Input)] = [
            ("style", ["part": .string("item"), "index": .number(1)]),
            ("style", ["part": .string("paragraph"), "index": .number(1), "size": .number(145)]),
            ("replace", ["part": .string("body"), "tag": .string("other"), "text": .string("x")]),
            ("replace", ["part": .string("item"), "text": .string("undefined item")]),
            ("paragraph", ["index": .number(1), "text": .string("a\u{2029}b")]),
            ("image", ["page": .number(0), "x": .number(1), "y": .number(1), "width": .number(1), "height": .number(1)])
        ]
        for rows in ["a\tb\nc", "A\t=1", "x\n \u{ff1d}1", "x\n  +4", "a\n@cmd", "a\t", String(repeating: "x", count: 257)] {
            cases.append(("table", ["page": .number(1), "rows": .string(rows)]))
        }
        for (op, edit) in cases {
            let fields = source.merging(edit) { _, new in new }
            #expect(throws: AppleFailure.invalid) { try PagesPlan(operation: op, input: .object(fields)) }
        }
    }
}
