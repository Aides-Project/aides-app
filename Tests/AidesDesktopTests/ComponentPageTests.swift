import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentPageTests {
    func json(_ text: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self, from: Data(text.utf8))
    }

    @Test func rejectsInertAndActiveUnknownControlsBeforeLoadingData() throws {
        let page = try json(#"{"title":"A","layout":[{"type":"group","children":[{"type":"text"}]}]}"#)
        _ = try ComponentPage(page)
        for raw in [#"{"type":"group","children":[{"type":"web"}]}"#, #"{"type":"text","script":"go()"}"#,
                    #"{"type":"image","url":"https://example.test"}"#, #"{"type":"table","source":"unknown"}"#] {
            let control = try json(raw)
            #expect(throws: ComponentPage.Invalid.self) {
                try ComponentPage(page.updating("layout", .array([control])))
            }
        }
        #expect(throws: ComponentPage.Invalid.self) { try ComponentPage(page.updating("script", .string(""))) }
    }

    @Test func actionsMapOnlyExplicitFieldsAndDoNotEvaluateInput() throws {
        let op = try json(#"{"input":{"date":"$row.date","version":"$row.version","note":"$state.note"}}"#)
        let row = try json(#"{"date":"2026-07-01","version":7,"other":"private"}"#)
        let state = try json(#"{"note":"$row.other"}"#)
        let sent = try ComponentPage.parameters(op, state: state, row: row)
        #expect(sent == (try json(#"{"date":"2026-07-01","version":7,"note":"$row.other"}"#)))
        #expect(throws: ComponentPage.Invalid.self) { try ComponentPage.parameters(op, state: .null, row: row) }
    }

    @Test func navigationIsBoundToOneInstallationAndAccount() throws {
        let view = try json(#"{"kind":"view","enabled":true,"entry":"history","id":"v","area":"a","installation":"i","connector":"work"}"#)
        let others = [view.updating("area", .string("elsewhere")), view.updating("installation", .string("fork")),
                      view.updating("connector", .string("personal")), view.updating("enabled", .bool(false))]
        #expect(ComponentPage.destination("history", from: view, in: others) == nil)
        #expect(ComponentPage.destination("history", from: view, in: others + [view]) == "v")
        #expect(ComponentPage.destination("history", from: view, in: [view, view.updating("id", .string("v2"))]) == nil)
    }

    @Test func previewExcludesFixtureOnErrorsAndNeverFallsBackToRealWorkspace() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = directory.appending(path: "page.json")
        let data = directory.appending(path: "data.json")
        try Data(#"{"title":"Preview","layout":[{"type":"text"}]}"#.utf8).write(to: page)
        try Data(#"{"items":["example"]}"#.utf8).write(to: data)
        let arguments = ["--component-preview", page.path, "--fixture", data.path]
        let normal = try ComponentPreview.Fixture(arguments: arguments)
        #expect(normal.data.count == 1)
        for mode in ["empty","error","denied"] {
            let result = try ComponentPreview.Fixture(arguments: arguments + ["--state", mode])
            #expect(result.data.isEmpty)
        }
        #expect(throws: ComponentPage.Invalid.self) { try ComponentPreview.Fixture(arguments: ["--component-preview"]) }
    }
}
