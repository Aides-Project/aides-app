import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

extension SentryTileFocusTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_SENTRY_WIDGET"] != nil))
    func packageJump() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_SENTRY_WIDGET"])
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: path))
        func json(_ name: String) throws -> J {
            try JSONDecoder().decode(J.self,from:Data(contentsOf:URL(filePath:path).appending(path:name + ".json")))
        }
        for language in ["en","zh-Hans","it"] {
            let h = Host()
            h.component = unpacked.manifest
            h.connector = try unpacked.connector("sentry")
            h.tables = try ["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")]
            h.tile = try unpacked.liveWidget("sentry")
            h.client.componentPreferences = [language]
            let page = try ComponentPage(h.layout,tables:h.tables,preferences:[language])
            let table = try #require(h.tables[language == "it" ? "en" : language])
            #expect(page.title == table.text("widget.sentry.name"))
            #expect(page.copy.message("tile.check") == table.text("tile.check"))
            await h.read()
            let trend = try #require(SentryTileTrend(h.response,resource:h.resource))
            #expect(h.session.result(for:h.focus) == .received(trend))
            try #require(h.focus?.canOpen(h.client,widget:h.widget) == true)
            let view = try ComponentPage(json("views/sentry"),tables:h.tables,preferences:[language])
            try #require(SentryNativeAccess(h.client,binding:h.view,page:view)?.allowed.contains("trend") == true)
            let action = try #require(view.action("trend"))
            let fields = try #require(view.content["state"]?.updating("resource",.string(h.resource)))
            #expect(try ComponentPage.parameters(action,state:fields,row:.null) ==
                        .object(["resource":.string(h.resource),"days":.string("7")]))
            #expect(h.calls == ["page","invoke"])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_SENTRY_RENDER"] == "1"))
    func renderWeeklyTrend() throws {
        for status in ["ok","partial","empty","rateLimited","offline","forbidden","unavailable"] {
            let data = SentryTileTrendTests.data(status).updating("retryAfter",status == "rateLimited" ? .number(30) : nil)
            let trend = try #require(SentryTileTrend(data,resource:SentryTileTrendTests.resource))
            for language in [AppLanguage.english, .simplifiedChinese] {
                for scheme in [ColorScheme.light,.dark] {
                    for size in [13,20] {
                        for width in [190,380] {
                            let view = SentryTileSummary(trend:trend,language: language).frame(width:CGFloat(width))
                                .environment(\.desktopTypography,DesktopTypography(ui:size))
                                .environment(\.colorScheme,scheme)
                            let image = try #require(ImageRenderer(content:view).cgImage)
                            #expect(image.width == width && image.height > 35)
                            print("Sentry",status,language.rawValue,scheme,size,image.width,image.height)
                        }
                    }
                }
            }
        }
    }
}
