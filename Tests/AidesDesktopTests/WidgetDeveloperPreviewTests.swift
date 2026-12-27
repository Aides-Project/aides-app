import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct WidgetDeveloperPreviewTests {
    private func files(_ verify: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["component/widgets", "component/views", "component/locales"] {
            try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true)
        }
        try verify(folder)
    }

    @Test func standaloneLegacyWidgetsAndViews() throws {
        try files { root in
            let widget = root.appending(path: "component/widgets/total.json")
            let view = root.appending(path: "component/views/list.json")
            let body = Data(#"{"title":"Totals","layout":[{"type":"text","text":"Offline"}]}"#.utf8)
            try body.write(to: widget)
            try body.write(to: view)
            let args = ["--component-preview", widget.path]
            let legacy = try #require(ComponentPreview.Fixture(arguments: args).widget)
            #expect(legacy.size == .medium)
            #expect(legacy.state == .normal)
            #expect(!legacy.rows.isEmpty)
            let large = try #require(ComponentPreview.Fixture(arguments: args + ["--widget-size", "large"]).widget)
            #expect(large.size == .large)
            for invalid in [["--widget-size"], ["--widget-size", "tall"], ["--widget-size", "Small"],
                            ["--widget-size", "small", "--widget-size", "large"], ["--state", "loading"]] {
                #expect(throws: ComponentPage.Invalid.self) {
                    try ComponentPreview.Fixture(arguments: args + invalid)
                }
            }
            let page = ["--component-preview", view.path]
            let preview = try ComponentPreview.Fixture(arguments: page)
            #expect(preview.widget == nil)
            #expect(throws: ComponentPage.Invalid.self) {
                try ComponentPreview.Fixture(arguments: page + ["--widget-size", "medium"])
            }
        }
    }

    #if DEBUG
    @Test func validatedSampleOverridesAndFixtures() throws {
        try files { root in
            func write(_ name: String, _ content: String) throws {
                try Data(content.utf8).write(to: root.appending(path: name))
            }
            try write("component/component.json", #"""
            {"id":"demo","minAidesVersion":"0.8.6","widgets":[{"id":"stats","entry":"widgets/total.json"}]}
            """#)
            let body = #"""
            {"presentationVersion":4,"title":"@l10n:title","emptyState":"@l10n:empty","errorState":"@l10n:error",
             "dataSources":[{"id":"summary","operation":"total","input":{}}],
             "layout":[{"type":"stat","source":"summary","fields":["sum"]}],
             "size":"small","widgetPresentation":{"version":1,
               "variants":{"small":{"maxRows":1},"medium":{"maxRows":2},"large":{"maxRows":3}},
               "sample":{"rows":[{"title":"@l10n:label","value":"@l10n:sample"},{"title":"@l10n:label","value":"@l10n:more"}]}}}
            """#
            try write("component/widgets/total.json", body)
            try write("component/locales/en.json", #"""
            {"title":"Observations","label":"Total","sample":"45 pts","more":"31 pts","empty":"No totals","error":"Unavailable"}
            """#)
            try write("component/locales/zh-Hans.json", #"""
            {"title":"观察","label":"合计","sample":"45 分","empty":"暂无合计","error":"无法显示"}
            """#)
            let args = ["--component-preview", root.appending(path: "component/widgets/total.json").path,
                        "--component-language", "zh-Hans"]
            let baseline = try #require(ComponentPreview.Fixture(arguments: args).widget)
            #expect(baseline.title == "观察")
            #expect(baseline.size == .small)
            #expect(baseline.rows.map(\.value) == ["45 分"])
            for size in WidgetGridSize.allCases {
                let options = args + ["--widget-size", size.rawValue]
                let normal = try #require(ComponentPreview.Fixture(arguments: options).widget)
                #expect(normal.size == size)
                #expect(normal.rows.map(\.value) == (size == .small ? ["45 分"] : ["45 分", "31 pts"]))
                for state in [WidgetFaceState.empty, .denied, .error] {
                    let status = try ComponentPreview.Fixture(arguments: options + ["--state", state.rawValue,
                        "--fixture", root.appending(path: "nonexistent.json").path])
                    let model = try #require(status.widget)
                    #expect(model.state == state && model.size == size)
                    #expect(model.rows.isEmpty && model.trend.isEmpty && status.data.isEmpty)
                    #expect(!model.accessibilityLabel.contains("45 分"))
                    if state == .error { #expect(model.message == "无法显示") }
                    if state == .empty { #expect(model.message == "暂无合计") }
                }
            }
            try write("fixture.json", #"{"summary":{"sum":"135","hidden":"private"}}"#)
            let supplied = args + ["--fixture", root.appending(path: "fixture.json").path]
            let model = try #require(ComponentPreview.Fixture(arguments: supplied).widget)
            #expect(model.rows.map(\.value) == ["135"])
            #expect(!model.accessibilityLabel.contains("private"))
            try write("fixture.json", "{}")
            let blank = try #require(ComponentPreview.Fixture(arguments: supplied).widget)
            #expect(blank.state == .error && blank.rows.isEmpty)
            try write("component/widgets/undeclared.json", body)
            #expect(throws: ComponentPage.Invalid.self) {
                try ComponentPreview.Fixture(arguments: ["--component-preview",
                    root.appending(path: "component/widgets/undeclared.json").path])
            }
            try write("component/locales/zh-Hans.json", #"{"sample":"$state.secret"}"#)
            #expect(throws: StorageError.self) { try ComponentPreview.Fixture(arguments: args) }
        }
    }
    #endif
}
