#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Isolated, off-screen native windows. No app session, account or operations.
@MainActor struct PlotWindowTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_PLOT_EVIDENCE"] != nil))
    func nativeChartWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_PLOT_EVIDENCE"])
        let destination = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:destination,withIntermediateDirectories:true)
        let suite = "aides.plot." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let raw = #"""
        {"title":"Aides","presentationVersion":4,"state":{"a":1},
         "actions":[{"id":"go","operation":"draw","input":{"a":"$state.a"}}],
         "layout":[{"type":"slider","title":"@l10n:a","id":"a","range":[-2,2,0.1]},
                   {"type":"button","title":"@l10n:go","action":"go"},
                   {"type":"formula","title":"@l10n:f","action":"go","fields":["latex"]},
                   {"type":"plot","title":"@l10n:graph","action":"go","fields":["graph"]}]}
        """#
        let layout = try JSONDecoder().decode(ComponentJSON.self,from:Data(raw.utf8))
        let labels = [
            "en":["a":"Amplitude","go":"Calculate","f":"Formula","graph":"Function values"],
            "zh-Hans":["a":"振幅","go":"计算","f":"公式","graph":"函数值"]
        ].mapValues { ComponentJSON.object($0.mapValues(ComponentJSON.string)) }
        let fixture = #"""
        {"latex":"f(x) = a \\cdot x^{2}","graph":{"series":[{"name":"f(x)","style":"curve","points":[
          {"x":-2,"y":4},{"x":-1,"y":1},{"x":0,"y":0},{"x":1,"y":1},{"x":2,"y":4}]},
          {"name":"y = 1","style":"line","points":[{"x":-2,"y":1},{"x":2,"y":1}]}],
          "intersections":[{"x":-1,"y":1},{"x":1,"y":1}]}}
        """#
        let result = try JSONDecoder().decode(ComponentJSON.self,from:Data(fixture.utf8))
        try await DesktopLocalization.$shared.withValue(local) {
            for dark in [false,true] {
                local.language = dark ? .simplifiedChinese : .english
                let page = try ComponentPage(layout,tables:labels,preferences:[local.language.rawValue])
                let font = DesktopTypography(ui:dark ? 20 : 14,content:dark ? 28 : 16)
                let width: CGFloat = dark ? 318 : 630
                let renderer = ComponentRenderer(page:page,data:[:],state:.constant(layout["state"] ?? .null),
                    result:result,resultAction:"go",perform:{ _,_ in Issue.record("Unexpected action") },
                    navigate:{ _ in Issue.record("Unexpected navigation") })
                let host = NSHostingView(rootView:renderer.padding(16).frame(width:width,alignment:.leading)
                    .background(Color(nsColor:.windowBackgroundColor)).environment(\.desktopTypography,font)
                    .environment(\.colorScheme,dark ? .dark : .light).font(font.uiFont(.body)))
                let window = NSWindow(contentRect:NSRect(origin:.zero,size:host.fittingSize),
                    styleMask:.borderless,backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(150))
                window.setContentSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                let image = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds))
                host.cacheDisplay(in:host.bounds,to:image)
                let png = try #require(image.representation(using:.png,properties:[:]))
                #expect(host.bounds.width == width && host.bounds.height > 400)
                try png.write(to:destination.appending(path:"plot-" + local.language.rawValue + ".png"))
            }
        }
    }
}
#endif
