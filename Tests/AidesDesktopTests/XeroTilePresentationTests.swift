import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

extension XeroTileFocusTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_XERO_COMPONENT"] != nil))
    func packageJump() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_XERO_COMPONENT"])
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: path))
        func json(_ name: String) throws -> J {
            try JSONDecoder().decode(J.self,from:Data(contentsOf:URL(filePath:path).appending(path:name + ".json")))
        }
        for language in ["en","zh-Hans"] {
            let host = Host()
            host.component = unpacked.manifest
            host.connector = try unpacked.connector("xero")
            host.tables = try ["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")]
            host.tile = try unpacked.liveWidget("xero")
            host.page = try json("views/xero")
            host.client.componentPreferences = [language]
            #expect(host.tile?["configuration"]?.strings("required") == ["resource"])
            await host.read()
            let snapshot = try #require(host.session.snapshot)
            #expect(!snapshot.page.title.isEmpty && snapshot.page.title != "—")
            try #require(host.stage())
            var form = ComponentActionForm()
            try #require(try host.consume(&form))
            let request = try #require(XeroNativeRequest.read("invoices").prepare(form,allowed:["invoices"],tenants:[host.tenant]))
            #expect(request.1.text("resource") == host.tenant)
            #expect(request.1.text("from") == host.response.text("from"))
            #expect(request.1.text("to") == host.response.text("to"))
            #expect(request.1.text("side") == "payable" && request.1.text("page") == "1")
            #expect(host.calls == ["page","invoke"])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_XERO_RENDER"] == "1"))
    func renderWeek() throws {
        let zero = XeroTileWeekTests.zero
        let partial = zero.updating("status",.string("partial")).updating("count",nil).updating("items",.array([]))
        for data in [zero,partial] {
            let week = try #require(XeroTileWeek(data))
            for language in [AppLanguage.english, .simplifiedChinese] {
                for scheme in [ColorScheme.light,.dark] {
                    for size in [13,20] {
                        for width in [190,380] {
                            let view = XeroTileSummary(week:week,language: language).frame(width:CGFloat(width))
                                .environment(\.desktopTypography,DesktopTypography(ui:size))
                                .environment(\.colorScheme,scheme)
                            let image = try #require(ImageRenderer(content:view).cgImage)
                            #expect(image.width == width && image.height > 55)
                            print("Xero",data.text("status"),language.rawValue,scheme,size,image.width,image.height)
                        }
                    }
                }
            }
        }
    }
}
