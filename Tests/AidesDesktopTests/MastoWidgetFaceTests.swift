import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct MastoWidgetFaceTests {
    private let now = Date(timeIntervalSince1970: 1_767_135_600)

    @Test func localEventsInBothLanguagesAtEverySize() throws {
        let event = MastoTileState.Event("ok", at: now)
        let current = MastoTileState(event: event, canRead: true, pending: 1, now: now)
        let unchecked = MastoTileState(event: nil, canRead: true, pending: nil, now: now)
        let failed = MastoTileState(event: .init("private remote message", at: now),
                                    canRead: true, pending: nil, now: now)
        for size in WidgetGridSize.allCases {
            for language in [AppLanguage.english, .simplifiedChinese] {
                let chinese = language == .simplifiedChinese
                let face = MastoTileFace(title: "Alias", size: size, presentation: nil,
                                         locale: language.resolved.locale, language: language)
                func model(_ state: MastoTileState?, online: Bool = true, active: Bool = true,
                           error: Bool = false) -> WidgetFaceModel {
                    face.model(state, online: online, active: active, couldNotOpen: error, now: now)
                }
                let stale = MastoTileState(event: .init("stale", at: now), canRead: true, pending: nil, now: now)
                #expect(model(stale).message == (chinese
                    ? "收藏可能已变化\n本机草稿数暂不可用"
                    : "Bookmarks may be stale\nDrafts unavailable"))
                let normal = model(current)
                #expect(normal.rows.first?.title == (chinese ? "已查看收藏" : "Bookmarks checked"))
                #expect(normal.rows.count == (size == .small ? 1 : 2))
                if size != .small { #expect(normal.rows.last?.value == "1") }
                let cases: [(WidgetFaceModel, WidgetFaceState)] = [
                    (normal, .normal), (model(unchecked), .empty), (model(failed), .error),
                    (model(nil), .denied), (model(current, online: false), .offline),
                    (model(current, active: false), .denied), (model(current, error: true), .error)
                ]
                for (result, expected) in cases {
                    #expect(result.state == expected && result.title == "Alias" && result.size == size)
                    #expect(!result.accessibilityLabel.contains("private remote"))
                    if expected != .normal {
                        #expect(result.rows.isEmpty && result.trend.isEmpty && result.message != nil)
                    }
                    if ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1" {
                        let frame = WidgetGridGeometry(width: 384).size(for: size)
                        let card = WidgetFace(model: result, open: { Issue.record("Unexpected navigation") }) {
                            Button("Source", systemImage: "info.circle") { Issue.record("Unexpected source request") }
                        }.frame(width: frame.width, height: frame.height)
                        let renderer = ImageRenderer(content: card)
                        renderer.scale = 1
                        let image = try #require(renderer.cgImage)
                        #expect(image.width == (size == .small ? 184 : 384))
                        #expect(image.height == (size == .large ? 384 : 184))
                    }
                }
            }
        }
    }

    @Test func expiryAndDraftPermissionsStayIndependent() throws {
        let event = MastoTileState.Event("ok", at: now)
        let bookmarks = MastoTileState(event: event, canRead: true, pending: nil, now: now)
        let drafts = MastoTileState(event: event, canRead: false, pending: 1, now: now)
        let template = try JSONDecoder().decode(ComponentJSON.self, from: Data("""
        {"size":"small","widgetPresentation":{"version":1,"sample":{"rows":[
          {"title":"@l10n:sample.title","value":"@l10n:sample.value"}]},
          "variants":{"small":{"maxRows":1},"medium":{"maxRows":1},"large":{"maxRows":1}}}}
        """.utf8))
        let declaration = try #require(try WidgetPresentation.parse(template))
        for size in WidgetGridSize.allCases {
            let face = MastoTileFace(title: "Alias", size: size, presentation: declaration,
                                     locale: Locale(identifier: "en"), language: .english)
            func model(_ state: MastoTileState, _ time: Date) -> WidgetFaceModel {
                face.model(state, online: true, active: true, couldNotOpen: false, now: time)
            }
            let valid = model(bookmarks, event.expiry.addingTimeInterval(-1))
            #expect(valid.rows.count == 1 && valid.rows.first?.title == "Bookmarks checked")
            let date = try #require(valid.rows.first?.value)
            for time in [event.expiry, now.addingTimeInterval(-1)] {
                let expired = model(bookmarks, time)
                #expect(expired.state == .expired && expired.rows.isEmpty)
                #expect(!expired.accessibilityLabel.contains(date))
                #expect(!expired.accessibilityLabel.contains("sample."))
            }
            let restricted = model(drafts, now)
            #expect(restricted.rows == [WidgetFaceRow(title: "Drafts on this Mac", value: "1")])
            #expect(!restricted.accessibilityLabel.contains(date))
        }
    }
}
