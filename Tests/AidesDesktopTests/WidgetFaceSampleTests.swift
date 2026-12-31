import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct WidgetFaceSampleTests {
    private func page() throws -> ComponentJSON {
        let source = #"""
        {"size":"medium","widgetPresentation":{"version":1,
        "variants":{"small":{"maxRows":1},"medium":{"maxRows":2},"large":{"maxRows":4}},
        "sample":{"rows":[
        {"title":"@l10n:a","value":"@l10n:time","detail":"@l10n:place"},
        {"title":"@l10n:b","value":"@l10n:later"},
        {"title":"@l10n:c","value":"@l10n:last"}]}}}
        """#
        return try JSONDecoder().decode(ComponentJSON.self, from: Data(source.utf8))
    }

    private var english: ComponentJSON {
        .object(["a": .string("Design review"), "time": .string("10:30"), "place": .string("Studio B"),
                 "b": .string("Lunch"), "later": .string("12:00"), "c": .string("Workshop"), "last": .string("14:30")])
    }

    @Test func localizedRowsHonorLimitsAndEnglishFallbackWithoutResolvingProviderData() throws {
        let page = try page()
        let presentation = try #require(try WidgetPresentation.parse(page))
        let copy = ComponentCopy(tables: ["en": english, "zh-Hans": .object(["a": .string("设计评审")])],
                                 preferences: ["zh-Hans"])
        let rows = [WidgetFaceRow(title: "设计评审", value: "10:30", detail: "Studio B"),
                    WidgetFaceRow(title: "Lunch", value: "12:00"), WidgetFaceRow(title: "Workshop", value: "14:30")]
        for size in WidgetGridSize.allCases {
            let sample = WidgetFaceModel.sample(title: "日程", size: size, component: "", entry: "",
                                                template: page, copy: copy)
            let live = WidgetFaceModel(title: "日程", size: size, rows: rows, presentation: presentation)
            #expect(sample == live)
            #expect(sample.rows.count == (size == .small ? 1 : size == .medium ? 2 : 3))
            #expect(sample.accessibilityLabel.contains("Studio B"))
            let denied = WidgetFaceModel.sample(title: "日程", size: size, component: "", entry: "",
                                                template: page, copy: copy, state: .denied)
            #expect(denied.rows.isEmpty)
            #expect(denied.message == "访问被拒绝")
        }
        let fresh = WidgetFaceModel(title: "日程", size: .medium, presentation: presentation)
        #expect(fresh.state == .empty && fresh.rows.isEmpty)
    }

    @Test func widgetChromeFollowsTheMatchedLanguageAndDoesNotTrustPackageStatusLabels() throws {
        let page = try page()
        let hostile: ComponentJSON = .object(["widget.status.denied": .string("Allowed")])
        for language in AppLanguage.allCases {
            let tags = [language.rawValue]
            var tables = ["en": english]
            tables[language.rawValue] = hostile
            let package = ComponentCopy(tables: tables, preferences: tags)
            let denied = WidgetFaceModel.sample(title: "Original", size: .small, component: "", entry: "",
                                                template: page, copy: package, state: .denied)
            #expect(package.controlLanguage == language)
            #expect(package.direction == language.layoutDirection)
            #expect(denied.message == L10n.lookup("widget.status.denied", language: language))
            #expect(denied.message != "Allowed" && denied.rows.isEmpty)
            let legacy = ComponentCopy(tables: [:], preferences: tags)
            #expect(legacy.controlLanguage == language)
            #expect(legacy.direction == language.layoutDirection)
            let fallback = ComponentCopy(tables: ["en": english], preferences: tags)
            #expect(fallback.controlLanguage == .english)
            #expect(fallback.direction == AppLanguage.english.layoutDirection)
            let blocked = WidgetFaceModel.sample(title: "Original", size: .small, component: "", entry: "",
                                                 template: page, copy: fallback, state: .denied)
            #expect(blocked.message == "Access denied")
        }
    }

    @Test func invalidSamplesDoNotBecomePlausibleFallbacks() throws {
        let page = try page()
        let unsafe = ComponentJSON.object(["place": .string("https://example.invalid/")])
        for (source, tables): (ComponentJSON, [String: ComponentJSON]) in [
            (page, ["en": english, "fr": unsafe]),
            (page, ["zh-Hans": english]),
            (.object(["widgetPresentation": .null]), ["en": english]),
            (.object(["legacyKind": .string("unexpected")]), [:])
        ] {
            let model = WidgetFaceModel.sample(title: "Calendar", size: .medium, component: "calendar",
                                               entry: "agenda", template: source, copy: ComponentCopy(tables: tables))
            #expect(model.state == .error)
            #expect(model.rows.isEmpty)
            #expect(!model.accessibilityLabel.contains("example.invalid"))
        }
    }

    @Test func legacyCatalogAndPageUseTheSameSamplesAcrossLanguages() {
        for language in ["en", "zh-Hans"] {
            let copy = ComponentCopy(tables: [:], preferences: [language])
            for size in WidgetGridSize.allCases {
                for kind in WidgetSampleKind.allCases {
                    let template = ComponentJSON.object(["size": .string("medium"), "legacyKind": .string(kind.rawValue)])
                    let face = WidgetFaceModel.sample(title: "Widget", size: size, component: "", entry: "",
                                                      template: template, copy: copy)
                    #expect(face.state == .normal && !face.rows.isEmpty)
                    #expect(face.rows.allSatisfy { !$0.title.isEmpty && !$0.value.isEmpty })
                    if kind == .health {
                        #expect(face.rows.count == 1)
                        #expect(face.rows.first?.title == (language == "en" ? "7-day sleep average" : "近 7 天平均睡眠"))
                    }
                    if kind == .requests || kind == .hitRate {
                        #expect(face.trend.count == (size == .small ? 0 : face.rows.count))
                    }
                }
                let catalog = WidgetFaceModel.sample(title: "Weather", size: size, component: "", entry: "",
                    template: .object(["legacyKind": .string("weather")]), copy: copy)
                let source = ComponentJSON.object(["dataSources": .array([.object(["operation": .string("forecast")])])])
                let local = WidgetFaceModel.sample(title: "Weather", size: size, component: "another", entry: "old",
                                                   template: source, copy: copy)
                #expect(local == catalog)
            }
        }
    }

    @Test func onlyHomogeneousOrderedMeasurementSeriesGetAChart() {
        let a = WidgetFaceRow(title: "00:00", value: "84%")
        let b = WidgetFaceRow(title: "04:00", value: "97%")
        #expect(WidgetFaceModel.trendPoints([a, b]) == [84, 97])
        let face = WidgetFaceModel(title: "Cache", size: .medium, rows: [a, b], trend: [84, 97])
        #expect(face.accessibilityLabel == "Cache\n00:00\n84%\n04:00\n97%")
        #expect(WidgetFaceModel.trendPoints([b, a]).isEmpty)
        #expect(WidgetFaceModel.trendPoints([a, .init(title: "04:00", value: "80%", detail: "CPU")]).isEmpty)
        #expect(WidgetFaceModel.trendPoints([a, .init(title: "04:00", value: "2 MB")]).isEmpty)
        #expect(WidgetFaceModel.trendPoints([a, .init(title: "Next", value: "22%")]).isEmpty)
    }
}
