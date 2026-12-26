import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension AnalyticsNativeSessionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_VIEW"] != nil &&
                       ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_RENDER"] == "1"))
    func renderAnalytics() async throws {
        _ = NSApplication.shared
        let folder = ProcessInfo.processInfo.environment["AIDES_ANALYTICS_SCREENSHOTS"]
        for source in [AnalyticsNativeSource.ga4,.searchconsole] {
            for language in ["en","zh-Hans"] {
                let host = try Host(source,language:language)
                let session = try await host.start(AnalyticsNativeTests().fields(source))
                if source == .ga4 {
                    let item = J.object(["date":.string("2026-03-06"),"sessions":.number(4),
                        "sourceMedium":.string("google / organic"),"engagementRate":.number(0.256789)])
                    host.answer = host.answer.updating("items",.array([item]))
                    session.read("report")
                } else {
                    let row = J.object(["keyword":.string("Aides"),"landingPage":.string("https://example.org/Case/"),
                                       "date":.string("2026-03-06"),"clicks":.number(3),"impressions":.number(30),
                                       "ctr":.number(0.1),"position":.number(4.6)])
                    session.set("keyword",to:"Aides")
                    host.answer = host.answer.updating("topRowsOnly",.bool(true)).updating("keyword",.string("Aides"))
                        .updating("page",.number(1)).updating("items",.array([row]))
                    session.read("details")
                }
                try await settle(session)
                try #require(session.receipt != nil && host.requests.count == 1)
                for dark in [false,true] {
                    let width: CGFloat = dark ? 340 : 640
                    let type = DesktopTypography(ui:dark ? 18 : 14)
                    let controls = AnalyticsNativeControls(session:session) { _ in Issue.record("Unexpected review") }
                        .padding(14).frame(width:width,alignment:.leading)
                        .fixedSize(horizontal:false,vertical:true)
                        .background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography,type)
                        .environment(\.colorScheme,dark ? .dark:.light)
                        .font(type.uiFont(.body))
                    let view = NSHostingView(rootView:controls)
                    let size = view.fittingSize
                    #expect(size.width == width && size.height > 400)
                    let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled],
                                          backing:.buffered,defer:false)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.appearance = NSAppearance(named:dark ? .darkAqua:.aqua)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for:.milliseconds(100))
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                    view.cacheDisplay(in:view.bounds,to:image)
                    let png = try #require(image.representation(using:.png,properties:[:]))
                    #expect(host.requests.count == 1)
                    if let folder {
                        let name = source.rawValue+"-"+language+(dark ? "-dark.png" : "-light.png")
                        try png.write(to:URL(fileURLWithPath:folder).appending(path:name))
                        print(name,size)
                    }
                }
            }
        }
    }
}
