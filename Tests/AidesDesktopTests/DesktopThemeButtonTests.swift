import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopThemeButtonTests {
    /// Native automatic buttons in accessory views use the second foreground
    /// style for their bezel. Test the actual rendered label against its own
    /// background, not two swatches derived from the Aides button style.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WINDOW_STYLE"] == "1"))
    func automaticButtonKeepsContrastInEveryTheme() async throws {
        _ = NSApplication.shared
        let suite = "AidesDesktopTests.button.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        for theme in DesktopTheme.allCases {
            defaults.set(theme.rawValue, forKey: DesktopTheme.preferenceKey)
            for dark in [false, true] {
                let size = CGSize(width: 200, height: 50)
                let root = Button("Review access") {}
                    .buttonStyle(.automatic)
                    .font(.system(size: 15))
                    .frame(width: size.width, height: size.height)
                    .background(theme.palette(dark: dark).surface.color)
                    .desktopColors()
                    .defaultAppStorage(defaults)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let window = NSWindow(contentRect: .init(origin: .zero, size: size),
                                      styleMask: .titled, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let host = NSHostingView(rootView: root)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(60))
                host.layoutSubtreeIfNeeded()
                let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)

                // Ignore the bezel edge, shadow and outer surface. The center
                // 70 x 12 pt includes solid glyph pixels and gaps inside the title.
                let cx = image.pixelsWide / 2, cy = image.pixelsHigh / 2
                let dx = image.pixelsWide * 35 / 200, dy = image.pixelsHigh * 6 / 50
                var low = 21.0, high = 1.0
                for y in (cy - dy)..<(cy + dy) {
                    for x in (cx - dx)..<(cx + dx) {
                        guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        let color = DesktopPalette.RGB(c.redComponent, c.greenComponent, c.blueComponent)
                        let luminanceRatio = color.contrast(with: .init(0, 0, 0))
                        low = min(low, luminanceRatio)
                        high = max(high, luminanceRatio)
                    }
                }
                print("Native button contrast", theme.rawValue, dark ? "dark" : "light", high / low)
                #expect(high / low >= 4.5, "Native button in \(theme.rawValue), dark = \(dark)")
            }
        }
    }
}
