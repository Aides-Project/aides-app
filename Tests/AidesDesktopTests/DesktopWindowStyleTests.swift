import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopWindowStyleTests {
    private final class Sample {
        var palette: DesktopPalette?
        var typography: DesktopTypography?
        var view: NSView?
    }

    private struct Probe: NSViewRepresentable {
        let sample: Sample

        func makeNSView(context: Context) -> NSView { NSView() }

        func updateNSView(_ view: NSView, context: Context) {
            sample.view = view
            sample.palette = context.environment.desktopPalette
            sample.typography = context.environment.desktopTypography
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WINDOW_STYLE"] == "1"))
    func hostedWindowsFollowPreferencesInPlaceAndLeaveSystemPanelsAlone() async throws {
        _ = NSApplication.shared
        let suite = "AidesDesktopTests.window.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("dark", forKey: "aides.appearance")
        defaults.set(18, forKey: DesktopTypography.uiKey)

        func makeWindow(accessory: Bool = false) -> (NSWindow, Sample) {
            let sample = Sample()
            let root = Probe(sample: sample).frame(width: 180, height: 100)
                .desktopWindowStyle(accessory: accessory)
                .defaultAppStorage(defaults)
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 180, height: 100),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            if accessory { window.appearance = NSAppearance(named: .aqua) }
            window.contentView = NSHostingView(rootView: root)
            return (window, sample)
        }

        let windows = [makeWindow(), makeWindow(), makeWindow(accessory: true)]
        defer { for (window, _) in windows { window.close() } }

        func settle() async throws {
            for _ in 0..<4 {
                for (window, _) in windows { window.contentView?.layoutSubtreeIfNeeded() }
                try await Task.sleep(for: .milliseconds(30))
            }
        }

        try await settle()
        let originalViews = try windows.map { try #require($0.1.view) }
        for (window, sample) in windows.prefix(2) {
            #expect(window.appearance?.name == .darkAqua)
            #expect(sample.palette?.dark == true)
            #expect(sample.palette?.theme == .sunlitIsle)
        }
        #expect(windows[2].0.appearance?.name == .aqua)
        #expect(windows[2].1.palette?.dark == false)

        defaults.set("light", forKey: "aides.appearance")
        defaults.set(21, forKey: DesktopTypography.contentKey)
        defaults.set(14, forKey: DesktopTypography.codeKey)
        for theme in DesktopTheme.allCases {
            defaults.set(theme.rawValue, forKey: DesktopTheme.preferenceKey)
            try await settle()
            for (index, pair) in windows.enumerated() {
                let (window, sample) = pair
                #expect(window.appearance?.name == .aqua)
                #expect(sample.palette?.dark == false)
                #expect(sample.palette?.theme == theme)
                #expect(sample.typography == DesktopTypography(ui: 18, code: 14, content: 21))
                #expect(sample.view === originalViews[index])
                #expect(!window.isVisible)
            }
        }
        defaults.set("system", forKey: "aides.appearance")
        try await settle()
        for (window, _) in windows.prefix(2) { #expect(window.appearance == nil) }
        #expect(windows[2].0.appearance?.name == .aqua)
    }
}
