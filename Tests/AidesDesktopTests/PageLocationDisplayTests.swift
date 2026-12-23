#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct PageLocationDisplayTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_PAGE_PICKER_WINDOWS"] != nil))
    func nativePickerSheets() async throws {
        let output = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_PAGE_PICKER_WINDOWS"]))
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let suite = "aides.tests.picker." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let language = DesktopLocalization(preferences:defaults)
        let shared = UserDefaults.standard
        let original = shared.volatileDomain(forName:UserDefaults.argumentDomain)
        defer { shared.setVolatileDomain(original,forName:UserDefaults.argumentDomain) }
        try await DesktopLocalization.$shared.withValue(language) {
            for narrow in [false,true] {
                let target: AppLanguage = narrow ? .simplifiedChinese : .english
                var overrides = original
                overrides["aides.language"] = target.rawValue
                shared.setVolatileDomain(overrides,forName:UserDefaults.argumentDomain)
                language.language = target
                #expect(L10n.text("Choose file") == (narrow ? "选择文件" : "Choose file"))
                let fixture = PageLocationPickerTests.Fixture()
                let picker = fixture.picker()
                await picker.load()
                let size = NSSize(width:narrow ? 350 : 510,height:458)
                let typography = DesktopTypography(ui:narrow ? 19 : 14)
                let root = PageLocationSheet(model:picker,host:"Mac Studio",title:narrow ? "第一份 PDF" : "First PDF") { _ in }
                    .frame(width:size.width,height:size.height)
                    .background(Color(nsColor:.windowBackgroundColor))
                    .environment(\.desktopTypography,typography)
                    .environment(\.desktopAccent,DesktopAccent(narrow ? .orange : .blue))
                    .environment(\.colorScheme,narrow ? .dark : .light)
                let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.closable,.resizable],
                                      backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:narrow ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let hosting = NSHostingView(rootView:root)
                window.contentView = hosting
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(300))
                hosting.layoutSubtreeIfNeeded()
                #expect(picker.visible == [fixture.item])
                let image = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
                hosting.cacheDisplay(in:hosting.bounds,to:image)
                let png = try #require(image.representation(using:.png,properties:[:]))
                try png.write(to:output.appending(path:narrow ? "picker-zh-dark.png" : "picker-en-light.png"))
            }
        }
    }
}
#endif
