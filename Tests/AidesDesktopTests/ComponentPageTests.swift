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

    @Test func editsAndFailedPreviewsInvalidatePreviouslyReviewedRecords() throws {
        let review = try json(#"{"input":{"csv":"$state.csv"}}"#)
        let save = try json(#"{"input":{"records":"$result.records","revision":"$result.revision"}}"#)
        let preview = try json(#"{"records":[{"id":"a"}],"revision":7}"#)
        var form = ComponentActionForm()
        form.fields = try json(#"{"csv":"a"}"#)
        #expect(!ComponentActionForm.ready(save, result: form.result))
        form.result = preview
        #expect(ComponentActionForm.ready(save, result: form.result))
        form.fields = try json(#"{"csv":"b"}"#)
        #expect(form.result == nil)
        #expect(throws: ComponentPage.Invalid.self) { try form.begin(save, row: .null, data: [:]) }

        form.result = preview
        let input = try form.begin(review, row: .null, data: [:])
        #expect(input["csv"] == .string("b"))
        // The second request failed and returned no replacement.
        #expect(form.result == nil)
        #expect(throws: ComponentPage.Invalid.self) { try form.begin(save, row: .null, data: [:]) }
        #expect(!ComponentActionForm.ready(save, result: preview.updating("records", .array([]))))
        form.result = preview
        let request = try form.begin(save, row: .null, data: [:])
        #expect(request == preview)
        #expect(throws: ComponentPage.Invalid.self) { try form.begin(save, row: .null, data: [:]) }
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

extension ComponentPageTests {
    @Test func signedChartUsesOneAxisAndNeverTreatsNegativeAsPositive() {
        let negative = SignedAxis([-10,-5,0])
        #expect(negative.zero == 1)
        #expect(negative.position(-10) == 0)
        #expect(negative.position(-5) == 0.5)
        let mixed = SignedAxis([-20,60])
        #expect(mixed.zero == 0.25)
        #expect(mixed.position(-20) == 0)
        #expect(mixed.position(60) == 1)
        let flat = SignedAxis([0,0,.nan])
        #expect(flat.zero == 0.5 && flat.position(0) == flat.zero)
        let extremes = SignedAxis([-Double.greatestFiniteMagnitude,Double.greatestFiniteMagnitude])
        #expect(extremes.zero == 0.5 && extremes.position(.greatestFiniteMagnitude) == 1)
    }

    @Test func displayKeepsDecimalPrecisionAndNeverInfersCurrency() throws {
        let page = try ComponentPage(json(#"""
          {"title":"Test","presentationVersion":2,"layout":[
            {"type":"table","fields":["amount","share","total","day"],"columns":{
              "amount":{"label":"Amount","format":"decimal","signed":true,"scale":2},
              "share":{"label":"Share","format":"percent","scale":1},
              "total":{"label":"Total","format":"currency","currency":"AUD"},
              "day":{"label":"Day","format":"date"}
            }}
          ]}
        """#))
        let node = try #require(page.controls.first)
        func field(_ name: String, _ source: String) -> String {
            PageColumn(name,in:node,page:page).display(.string(source),locale:Locale(identifier:"en_US"))
        }
        #expect(field("amount","-0.125") == "−0.13")
        #expect(field("amount","0") == "0.00")
        #expect(field("amount","900719925474099312345678.21") == "+900,719,925,474,099,312,345,678.21")
        #expect(field("share","0.25") == "25.0%")
        #expect(field("total","1") == "AUD 1.00")
        #expect(field("amount","19.2x") == "19.2x")
        #expect(field("day","2026-02-30") == "2026-02-30")
    }

    @Test func calendarHeaderUsesInterfaceLanguageAndIncludesBothYearsAcrossNewYear() throws {
        let start = try #require(CivilDate.parse("2026-12-28"))
        let end = try #require(CivilDate.parse("2027-01-03"))
        let chinese = CivilDate.range(from: start, through: end, locale: Locale(identifier: "zh-Hans"))
        let english = CivilDate.range(from: start, through: end, locale: Locale(identifier: "en"))
        #expect(chinese.contains("12月") && chinese.contains("1月") && !chinese.contains("Dec"))
        #expect(english.contains("Dec") && english.contains("Jan"))
        for text in [chinese, english] {
            #expect(text.contains("2026") && text.contains("2027"))
        }
        #expect(CivilDate.key(start) == "2026-12-28")
    }

    @Test func civilDatesAndDraftIdentitiesSurviveRetriesAndDaylightSaving() throws {
        let first = try #require(CivilDate.parse("2026-10-04"))
        let second = try #require(CivilDate.calendar.date(byAdding:.day,value:1,to:first))
        var draft = CalendarDraft(day:first)
        draft.title = "Example"
        let original = draft.record
        #expect(original.text("date") == "2026-10-04")
        draft.day = second
        #expect(original.fieldID == draft.record.fieldID)
        #expect(draft.record.text("date") == "2026-10-05")
        #expect(CalendarDraft(day:first).record.fieldID != original.fieldID)
        let observed = original.updating("version",.number(6))
        let moved = CalendarDraft(day:second,original:observed).record
        #expect(moved.fieldID == original.fieldID && moved["version"]?.intValue == 6)
        #expect(moved.text("date") == "2026-10-05")
    }

    @Test func changingRowsDiscardsOnlyNestedDraftFields() throws {
        let input = try json(#"{"type":"stack","children":[{"type":"input","id":"body"}]}"#)
        let old = try json(#"{"resource":"work/demo","body":"review for #1","filter":"one"}"#)
        let next = ComponentPage.reset([input],in:old,defaults:try json(#"{"body":""}"#))
        #expect(next.text("body") == "")
        #expect(next["resource"] == old["resource"] && next["filter"] == old["filter"])
        let post = try json(#"{"input":{"resource":"$state.resource","body":"$state.body","number":"$row.number"}}"#)
        let row = try json(#"{"number":2}"#)
        let sent = try ComponentPage.parameters(post,state:next,row:row)
        #expect(sent["number"]?.intValue == 2 && sent.text("body").isEmpty)
    }

    @Test func referencesRequireAnExactHostOwnedProjection() throws {
        let id = UUID()
        let item = ComponentJSON.object(["id":.string(id.uuidString),"version":.number(4),"name":.string("Sample.md")])
        let trusted = item.updating("binding",.string("here"))
        #expect(ComponentPage.documentIdentity(item,in:[trusted],binding:"here")?.id == id)
        #expect(ComponentPage.documentIdentity(item,in:[trusted],binding:"elsewhere") == nil)
        #expect(ComponentPage.documentIdentity(item.updating("version",.number(5)),in:[trusted],binding:"here") == nil)
        #expect(ComponentPage.documentIdentity(item.updating("name",.string("Other.md")),in:[trusted],binding:"here") == nil)
        #expect(ComponentPage.documentIdentity(item,in:[],binding:"here") == nil)
    }
}

extension ComponentPageTests {
    @Test func focusWaitsForEnabledFieldAndDoesNotStealOnRefresh() {
        var policy = InitialPageFocus()
        let outcomes = [(false,false), (true,true), (true,false), (false,false), (true,false)].map {
            policy.request(enabled:$0.0,cancelled:$0.1)
        }
        #expect(outcomes == [false,false,true,false,false])
    }
}
