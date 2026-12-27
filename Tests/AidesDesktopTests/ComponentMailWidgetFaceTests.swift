import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentMailWidgetFaceTests {
    private func fixture() throws -> ComponentPage {
        try ComponentPage(.object([
            "title": .string("Inbox"), "emptyState": .string("No saved count"),
            "errorState": .string("Cannot read count"), "layout": .array([
                .object(["type": .string("stat"), "title": .string("Messages")]),
                .object(["type": .string("text"), "text": .string("First 50 messages")])
            ])
        ]))
    }

    private func content(_ page: ComponentPage, _ counter: MailWidgetCounter,
                         status: String?, count: ComponentJSON = .number(738), stale: Bool = false) -> MailWidgetContent {
        let response = status.map { state in
            ComponentJSON.object([
                "status": .string(state), "updated": .string("2026-12-02T08:00:00Z"),
                "unread": counter == .snapshot ? count : .number(111),
                "count": counter == .snapshot ? .number(111) : count,
                "stale": .bool(stale), "subject": .string("not-a-display-field")
            ])
        }
        return MailWidgetContent(counter: counter, account: .object(["name": .string("raw-name")]),
                                 page: page, response: response, accountLabel: "Studio")
    }

    private func check(_ page: ComponentPage, counter: MailWidgetCounter, presentation: WidgetPresentation?) {
        let states: [(String?, WidgetFaceState)] = [
            ("ok", .normal), ("partial", .normal), ("empty", .empty), ("restricted", .denied),
            ("denied", .denied), ("error", .error), ("expired", .expired), ("offline", .offline),
            ("signInRequired", .setup), (nil, .loading)
        ]
        for size in WidgetGridSize.allCases {
            for (status, state) in states {
                let panel = content(page, counter, status: status, stale: status == "partial")
                let model = panel.face(title: "Alias", size: size, presentation: presentation)
                #expect(model.title == "Alias")
                #expect(model.state == state)
                #expect(model.size == size)
                #expect(!model.accessibilityLabel.contains("raw-name"))
                #expect(!model.accessibilityLabel.contains("not-a-display-field"))
                if state == .normal {
                    let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
                    #expect(model.rows.count == min(3, limit))
                    #expect(model.rows.first?.value == "738")
                    #expect(model.accessibilityLabel.contains("Studio"))
                    #expect((model.message != nil) == (status == "partial"))
                } else {
                    #expect(model.rows.isEmpty)
                    #expect(model.message != nil)
                    #expect(!model.accessibilityLabel.contains("738"))
                    #expect(!model.accessibilityLabel.contains("Studio"))
                }
            }
        }
    }

    @Test func liveCountsAndFailuresStayWithinTheirAccount() throws {
        let page = try fixture()
        for counter in MailWidgetCounter.allCases {
            check(page, counter: counter, presentation: nil)
            let zero = content(page, counter, status: "ok", count: .number(0), stale: true)
                .face(title: page.title, size: .small, presentation: nil)
            #expect(zero.rows.first?.value == "0")
            #expect(zero.accessibilityLabel.contains("First 50 messages"))
            #expect(zero.message == ccText("May be stale", "可能已过时"))
            for value in [ComponentJSON.null, .number(-1), .number(1.5), .string("3")] {
                let invalid = content(page, counter, status: "ok", count: value)
                    .face(title: page.title, size: .large, presentation: nil)
                #expect(invalid.state == .error)
                #expect(invalid.rows.isEmpty)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MAIL_WIDGET_PACKAGE"] != nil))
    func packagePagesMatchTheirLocalizedPresentation() throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_MAIL_WIDGET_PACKAGE"])
        func read(_ name: String) throws -> ComponentJSON {
            let url = URL(fileURLWithPath: path).appending(path: name)
            return try JSONDecoder().decode(ComponentJSON.self, from: Data(contentsOf: url))
        }
        let tables = try ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json")]
        let entries = try read("component.json").items("widgets")
        #expect(entries.count == 16)
        for entry in entries {
            let widget = try read(entry.text("entry"))
            let presentation = try WidgetPresentation.parse(widget)
            for language in ["en", "zh-Hans"] {
                let page = try ComponentPage(NativePresentation.livePage(widget), tables: tables, preferences: [language])
                let counter = try #require(MailWidgetCounter(rawValue: page.sources.first?.fieldID ?? ""))
                check(page, counter: counter, presentation: presentation)
                if let presentation {
                    let model = content(page, counter, status: "ok")
                        .face(title: page.title, size: .large, presentation: presentation)
                    #expect(model.rows.map(\.title) == presentation.rows.map { page.localize($0.title) })
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func nativeContentFitsBelowTheReservedHeader() throws {
        let page = try fixture()
        let geometry = WidgetGridGeometry(width: 384)
        for size in WidgetGridSize.allCases {
            let frame = geometry.size(for: size)
            for status in ["ok", "empty", "error", "denied", "partial"] {
                let view = content(page, .pending, status: status, stale: status == "partial")
                    .environment(\.dashboardWidgetSize, size)
                    .environment(\.desktopTypography, DesktopTypography(ui: 20))
                    .frame(width: frame.width - 28, height: frame.height - 60)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 1
                let image = try #require(renderer.cgImage)
                #expect(image.width == Int(frame.width) - 28)
                #expect(image.height == Int(frame.height) - 60)
            }
        }
    }
}
