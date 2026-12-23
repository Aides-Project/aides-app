import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct PagesEditsTests {
    private func apply(_ op: String, _ action: PagesPlan.Action, to f: PagesFixture,
                       change: () -> Void = {}) throws {
        try f.session(op).run { ae in
            let object = try op == "create" ? ae.make(.document) : ae.open(f.copy)
            let doc = try PagesDocument(ae, object)
            let verify = try doc.apply(action, image: f.image)
            try ae.save(object, to: f.output)
            change()
            let saved = try PagesDocument(ae, ae.reopen(object, at: f.output))
            try ae.confirm(try verify(saved))
            try ae.finishCopy(saved.doc)
        }
    }

    @Test func bodyCopyAndLayoutItems() throws {
        try apply("create", .create(nil, "月报\nAugust"), to: PagesFixture())
        try apply("savecopy", .savecopy, to: PagesFixture())
        let f = try PagesFixture()
        try apply("replace", .replace(.body, 1, tag: nil, find: "月报", text: "12月"), to: f)
        #expect(f.values["pTxt"]?.stringValue == "Monthly report\n12月")
        for part in [PagesPlan.Part.item, .shape] {
            let f = try PagesFixture()
            f.hasBody = false
            try apply("replace", .replace(part, 1, tag: nil, find: nil, text: "new"), to: f)
            #expect(f.sets == ["pDTx"])
        }
    }

    @Test func ambiguousOrChangedPlaceholderCannotPass() throws {
        let f = try PagesFixture()
        let edit = PagesPlan.Action.replace(.placeholder, 1, tag: "month", find: nil, text: "12月")
        f.overridden["cplt"] = .init(string: "year")
        #expect(throws: AppleFailure.unknown) { try apply("replace", edit, to: f) }
        #expect(f.sets.isEmpty && !f.saved)
        let next = try PagesFixture()
        try apply("replace", edit, to: next) {
            next.sizes["cpla"] = 0
            next.text = "12月"
        }
        #expect(next.sets == ["cpla"])
        for source in ["not here", "abab", "ababab"] {
            #expect(throws: AppleFailure.conflict) {
                try PagesDocument.replacement(in: source, find: "ab", text: "new")
            }
        }
        #expect(throws: AppleFailure.conflict) {
            try PagesDocument.replacement(in: "aaa", find: "aa", text: "new")
        }
    }

    @Test func targetedParagraphAndStyleReadback() throws {
        let f = try PagesFixture()
        f.text = "before\n"
        try apply("paragraph", .paragraph(1, "after"), to: f)
        #expect(f.values["cpar"]?.stringValue == "after\n")
        let style = PagesPlan.Action.style(.paragraph, 1, nil, 22)
        try apply("style", style, to: PagesFixture())
        let changed = try PagesFixture()
        #expect(throws: AppleFailure.unknown) {
            try apply("style", style, to: changed) { changed.overridden["ptsz"] = .init(int32: 11) }
        }
        #expect(throws: AppleFailure.unsupported) { try PagesDocument.checkFont("Aides-No-Such-Font-081") }
    }

    @Test func tablesStayLiteralAndMustReadBackEveryCell() throws {
        let input = PagesPlan.Action.table(1, [["日期", "Amount"], ["12-22", "00042"]])
        let f = try PagesFixture()
        try apply("table", input, to: f)
        #expect(f.values["NMCv.1.1"]?.stringValue == "日期")
        #expect(f.values["NMCv.2.2"]?.stringValue == "00042")
        #expect(f.sets == Array(repeating: ["NMCT", "NMCv"], count: 4).flatMap { $0 })
        let changed = try PagesFixture()
        #expect(throws: AppleFailure.unknown) {
            try apply("table", input, to: changed) { changed.overridden["NMCf"] = .init(string: "=1") }
        }
        let missing = try PagesFixture()
        #expect(throws: AppleFailure.unknown) {
            try apply("table", input, to: missing) { missing.values["NMCv.1.2"] = .init(string: "wrong") }
        }
    }

    @Test func imagePlacementAndStructuralEdits() throws {
        let insert = PagesPlan.Action.image(1, x: 10, y: 20, width: 120, height: 90)
        try apply("image", insert, to: PagesFixture())
        let wrong = try PagesFixture()
        #expect(throws: AppleFailure.unknown) {
            try apply("image", insert, to: wrong) { wrong.overridden["sitw"] = .init(int32: 80) }
        }
        try apply("page", .page, to: PagesFixture())
        try apply("section", .section, to: PagesFixture())
        let unavailable = try PagesFixture()
        #expect(throws: AppleFailure.unknown) {
            try apply("section", .section, to: unavailable) { unavailable.sizes["cSec"] = 1 }
        }
    }
}
