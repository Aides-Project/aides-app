import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

extension StripeTileFocusTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_STRIPE_WIDGET"] != nil))
    func packageJump() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_STRIPE_WIDGET"])
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: path))
        func json(_ name: String) throws -> J {
            try JSONDecoder().decode(J.self,from:Data(contentsOf:URL(filePath:path).appending(path:name + ".json")))
        }
        for language in ["en","zh-Hans"] {
            let host = Host()
            host.component = unpacked.manifest
            host.connector = try unpacked.connector("stripe")
            host.tables = try ["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")]
            host.tile = try unpacked.liveWidget("overdue")
            host.page = try json("views/stripe")
            host.client.componentPreferences = [language]
            #expect(host.tile?["configuration"]?.strings("required") == ["resource"])
            await host.read()
            let snapshot = try #require(host.session.snapshot)
            #expect(snapshot.page.title == host.tables[language]?.text("widget.overdue.name"))
            #expect(snapshot.page.copy.message("tile.check") == host.tables[language]?.text("tile.check"))
            try #require(host.stage())
            var form = ComponentActionForm()
            try #require(try host.consume(&form))
            let view = try ComponentPage(host.layout(widget:false),tables:host.tables,preferences:[language])
            let action = try #require(view.action("invoices"))
            let input = try ComponentPage.parameters(action,state:form.fields,row:.null)
            #expect(input == .object(["resource":.string(host.resource),"from":.string("2024-02-01"),
                "to":.string("2024-03-01"),"state":.string("overdue"),"currency":.string(""),"page":.string("1")]))
            #expect(host.calls == ["page","invoke"])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_STRIPE_RENDER"] == "1"))
    func renderBalances() throws {
        let raw = StripeTileReportTests.raw
        for data in [raw,raw.updating("status",.string("partial")),
                     raw.updating("status",.string("empty")).updating("items",.array([]))] {
            let report = try #require(StripeTileReport(data))
            for chinese in [false,true] {
                for scheme in [ColorScheme.light,.dark] {
                    for size in [13,20] {
                        for width in [190,380] {
                            let view = StripeTileSummary(report: report, language: chinese ? .simplifiedChinese : .english).frame(width:CGFloat(width))
                                .environment(\.desktopTypography,DesktopTypography(ui:size))
                                .environment(\.colorScheme,scheme)
                            let image = try #require(ImageRenderer(content:view).cgImage)
                            #expect(image.width == width && image.height > 55)
                            print("Stripe",data.text("status"),chinese ? "zh-Hans" : "en",scheme,size,image.width,image.height)
                        }
                    }
                }
            }
        }
    }
}
