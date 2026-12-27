import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct WidgetLiveProjectionTests {
    private func json(_ text: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self, from: Data(text.utf8))
    }

    private func projection(layout: String, response: String, actions: String = "[]") throws -> WidgetLiveProjection {
        let content = try json("""
        {"presentationVersion": 2, "title": "Live", "dataSources": [{"id":"rows","operation":"read"}],
         "emptyState":"Nothing scheduled", "errorState":"Check access", "actions":\(actions),
         "layout":\(layout)}
        """)
        let page = try ComponentPage(content, preferences: ["en"])
        return WidgetLiveProjection(page: page, data: ["rows": try json(response)], fields: .object([:]))
    }

    @Test func visibleScalarColumnsAreTheOnlySourceOfBodyAndAccessibilityText() throws {
        let live = try projection(layout: #"""
        [{"type":"row","children":[
           {"type":"stack","visibleWhen":"show","children":[{"type":"stat","source":"rows","fields":["hidden"]}]},
           {"type":"stat","source":"rows","fields":["count","second"]},
           {"type":"stat","source":"rows","fields":["container"]},
           {"type":"stat","source":"rows","fields":["private"],"columns":{"private":{"label":"Hidden","detail":true}}}
         ]},{"type":"sheet","title":"More","children":[{"type":"stat","source":"rows","fields":["editor"]}]}]
        """#, response: #"""
        {"count":0,"items":[],"hidden":"secret","private":"secret","second":"secret","editor":"secret",
         "container":{"nested":"secret"},"title":"secret","undeclared":"secret"}
        """#)
        for size in WidgetGridSize.allCases {
            let face = live.model(title: "Totals", size: size)
            #expect(face.state == .normal)
            #expect(face.rows == [.init(title: "count", value: "0")])
            #expect(!face.accessibilityLabel.contains("secret"))
        }
    }

    @Test func distinctionBetweenEmptyMissingPartialAndValidZeroIsPreserved() throws {
        let layout = #"[{"type":"list","source":"rows","fields":["title"]}]"#
        let live = try projection(layout: layout, response: #"{"items":[]}"#)
        let empty = live.model(title: "Day", size: .large)
        #expect(empty.state == .empty)
        #expect(empty.message == "Nothing scheduled")
        let missing = WidgetLiveProjection(page: live.page, data: [:], fields: .object([:]))
        #expect(missing.model(title: "Day", size: .medium).state == .error)
        let partial = try projection(layout: layout, response: #"{"partial":true,"items":[]}"#)
        #expect(partial.model(title: "Day", size: .small).state != .empty)
        for amount in [0, 3] {
            let count = try projection(layout: #"[{"type":"stat","source":"rows","fields":["count"]}]"#,
                                       response: "{\"items\":[],\"count\":\(amount)}")
            #expect(count.model(title: "Day", size: .medium).rows.first?.value == String(amount))
        }
    }

    @Test func catalogLimitCannotInjectSamplesOrExposeDetailColumns() throws {
        let live = try projection(layout: #"""
        [{"type":"list","source":"rows","fields":["title","progress","account","extra"],
          "columns":{"account":{"label":"Account","detail":true}}}]
        """#, response: #"""
        {"items":[{"title":"One","progress":"50%","account":"secret","extra":["secret"]},
          {"title":"Two","progress":"25%"},{"title":"Three","progress":"76%"}]}
        """#)
        let template = try json(#"""
        {"size":"medium","widgetPresentation":{"version":1,
          "variants":{"small":{"maxRows":1},"medium":{"maxRows":2},"large":{"maxRows":3}},
          "sample":{"rows":[{"title":"@l10n:example.title","value":"@l10n:example.value"}]}}}
        """#)
        let presentation = try #require(try WidgetPresentation.parse(template))
        for (size, count) in [(WidgetGridSize.small, 1), (.medium, 2), (.large, 3)] {
            let model = live.model(title: "Reading", size: size, presentation: presentation)
            #expect(model.rows.count == count)
            #expect(model.rows.first == .init(title: "One", value: "50%"))
            #expect(!model.accessibilityLabel.contains("secret"))
            #expect(!model.accessibilityLabel.contains("example"))
        }
    }

    @Test func formattingAndRelatedUnitsSurviveOneCell() throws {
        let balance = try projection(layout: #"""
        [{"type":"stat","title":"Balance","source":"rows","fields":["sum"],
          "columns":{"sum":{"label":"Net","format":"currency","currency":"EUR","scale":2,"signed":true}}}]
        """#, response: #"{"sum":-42.75}"#)
        let amount = try #require(balance.model(title: "Ledger", size: .small).rows.first)
        #expect(amount.value.hasPrefix("−EUR 42"))
        #expect(amount.value.hasSuffix("75"))
        let weather = try projection(layout: #"""
        [{"type":"row","children":[
          {"type":"stat","title":"Temperature","source":"rows","fields":["temp"]},
          {"type":"stat","title":"Unit","source":"rows","fields":["unit"]},
          {"type":"stat","title":"Status","source":"rows","fields":["cacheState"]}]}]
        """#, response: #"{"temp":-4,"unit":"°C","cacheState":"stale"}"#)
        let face = weather.model(title: "Weather", size: .small)
        #expect(face.rows == [.init(title: "Temperature", value: "-4 °C", detail: "stale")])
    }

    @Test func onlyVisibleExplicitActionAndMatchingReceiptCanShowTitles() throws {
        let projection = try projection(layout: #"""
        [{"type":"stat","source":"rows","fields":["count"]},
         {"type":"button","action":"titles","title":"Titles"},
         {"type":"button","action":"edit","title":"Edit"},
         {"type":"button","action":"hidden","title":"Hidden","visibleWhen":"enabled"},
         {"type":"result","action":"titles","fields":["time","title"]}]
        """#, response: #"{"count":2}"#, actions: #"""
        [{"id":"titles","operation":"titles","input":{}},
         {"id":"edit","operation":"edit","input":{"id":"$row.id"}},
         {"id":"hidden","operation":"hidden"}]
        """#)
        #expect(projection.buttons.map { $0.text("action") } == ["titles"])
        let result = try json(#"{"items":[{"time":"11:00","title":"Garden","note":"secret"}]}"#)
        let wrong = projection.model(title: "Journal", size: .small, result: result, resultAction: "edit")
        #expect(wrong.rows.first?.value == "2")
        let face = projection.model(title: "Journal", size: .small, result: result, resultAction: "titles")
        #expect(face.rows == [.init(title: "Garden", value: "11:00")])
        #expect(!face.accessibilityLabel.contains("secret"))
    }

    @Test func visibleFileSizeKeepsItsLocalizedUnit() throws {
        let file = try projection(layout: #"""
        [{"type":"list","source":"rows","fields":["name","size","mediaType"],
         "columns":{"size":{"label":"字节"}}}]
        """#, response: #"{"items":[{"name":"Readme","size":512,"mediaType":"text/plain"}]}"#)
        let face = file.model(title: "Files", size: .small)
        #expect(face.rows.first?.value == "512 字节")
    }

    @Test func agendaShowsTimeAndZoneWithoutOpeningTheRow() throws {
        let projection = try projection(layout: #"""
        [{"type":"table","source":"rows","fields":["title","date","time","timeZone","allDay"],
         "columns":{"allDay":{"label":"All day"}}}]
        """#, response: #"""
        {"items":[{"title":"Piano","date":"2026-12-07","time":"14:15","timeZone":"UTC","allDay":false},
          {"title":"Holiday","date":"2026-12-08","time":"","timeZone":"","allDay":true}]}
        """#)
        let model = projection.model(title: "Week", size: .medium)
        #expect(model.rows.first == .init(title: "Piano", value: "2026-12-07 14:15", detail: "UTC"))
        #expect(model.rows.last?.value == "2026-12-08 All day")
    }
}
