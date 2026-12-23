#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct WeatherPanelTests {
    @Test func unqualifiedBuildHidesTheReadAndOffersNoSubstitute() async throws {
        try #require(!ApplePrivacy.permits(profile:WeatherSession.profile))
        let suite = "WeatherPanelTests." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: preferences)
        let workspace = Workspace()
        workspace.isConnected = true
        let area = UUID()
        var reads = 0
        let client = ComponentClient(area: area) { _ in
            reads += 1
            throw ServerError.invalidResponse
        }
        try await DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                let title = L10n.text("Apple Weather")
                let status = L10n.text("Apple Weather is unavailable in this build of Aides.")
                #expect(status == (language == .english ? "Apple Weather is unavailable in this build of Aides." :
                                    "当前版本的 Aides 无法使用 Apple 天气。"))
                for kind in ["view","widget"] {
                    let binding = ComponentJSON.object(["kind":.string(kind),"area":.string(area.uuidString)])
                    let narrow = kind == "widget"
                    let width: CGFloat = narrow ? 280 : 568
                    let dark = narrow == (language == .english)
                    let typography = DesktopTypography(ui:narrow ? 20 : 14)
                    let panel = ComponentWeatherPanel(workspace:workspace,client:client,binding:binding,
                                                      alias:title,navigate:{ _ in false })
                    let view = NSHostingView(rootView:panel.padding(16).frame(width:width,alignment:.leading)
                        .background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography,typography)
                        .environment(\.desktopAccent,DesktopAccent(narrow ? .orange : .blue))
                        .environment(\.colorScheme,dark ? .dark : .light).font(typography.uiFont(.body)))
                    let window = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),
                                          styleMask:[.titled],backing:.buffered,defer:false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for:.milliseconds(60))
                    window.setContentSize(view.fittingSize)
                    view.layoutSubtreeIfNeeded()
                    #expect(abs(view.bounds.width - width) < 1 && view.bounds.height > 50)
                    if let destination = ProcessInfo.processInfo.environment["AIDES_WEATHER_DISABLED_EVIDENCE"] {
                        let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                        view.cacheDisplay(in:view.bounds,to:image)
                        let data = try #require(image.representation(using:.png,properties:[:]))
                        try data.write(to:URL(filePath:destination).appending(path:"\(kind)-\(language.rawValue).png"))
                    }
                }
            }
        }
        #expect(reads == 0)
    }
}
#endif
