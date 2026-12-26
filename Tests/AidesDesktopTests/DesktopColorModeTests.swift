import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct DesktopColorModeTests {
    @Test func searchableSettingsFollowTheDisplayedOptionsInBothLanguages() {
        func pages(_ query: String) -> [SettingsPane] {
            SettingsPane.allCases.filter { $0.matches(query) }
        }
        for query in ["Language", "语言", "English", "简体中文"] {
            #expect(pages(query) == [.general])
        }
        for query in ["Component language", "组件语言"] {
            #expect(pages(query).isEmpty)
        }
        for query in ["Color mode", "  CoLoR MoDe  ", "颜色模式", "Theme", "主题", "Light", "深色",
                      "Sunlit Isle", "晴屿", "Blueprint", "蓝图", "Study", "书房", "Font sizes", "字号"] {
            #expect(pages(query) == [.appearance])
        }
        for query in ["System", "跟随系统"] {
            #expect(pages(query) == [.general, .appearance])
        }
        #expect(L10n.lookup("Color mode", language: .simplifiedChinese) == "颜色模式")
        #expect(L10n.lookup("Theme", language: .simplifiedChinese) == "主题")
    }

    @Test func colorModeKeyboardNavigationKeepsTheSamePhysicalDirectionInRTL() {
        let modes = DesktopAppearance.allCases
        #expect(modes == [.system, .light, .dark])
        for (mode, next) in zip(modes, [DesktopAppearance.light, .dark, .system]) {
            #expect(mode.destination(for: .rightArrow, direction: .leftToRight) == next)
            #expect(mode.destination(for: .leftArrow, direction: .rightToLeft) == next)
            #expect(next.destination(for: .leftArrow, direction: .leftToRight) == mode)
            #expect(next.destination(for: .rightArrow, direction: .rightToLeft) == mode)
            for direction in [LayoutDirection.leftToRight, .rightToLeft] {
                #expect(mode.destination(for: .downArrow, direction: direction) == next)
                #expect(next.destination(for: .upArrow, direction: direction) == mode)
                #expect(mode.destination(for: .home, direction: direction) == .system)
                #expect(mode.destination(for: .end, direction: direction) == .dark)
                #expect(mode.destination(for: .space, direction: direction) == mode)
                #expect(mode.destination(for: .return, direction: direction) == mode)
                #expect(mode.destination(for: .escape, direction: direction) == nil)
                #expect(mode.destination(for: .tab, direction: direction) == nil)
            }
        }
    }

    #if DEBUG
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPEARANCE"] == "1"))
    func nativeAppearancePreservesExistingModeAndResetsOnlyFonts() async throws {
        let suite = "AidesDesktopTests.appearance." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }

        try await DesktopLocalization.$shared.withValue(language) {
            for narrow in [false, true] {
                language.language = narrow ? .simplifiedChinese : .english
                let storedTheme = narrow ? DesktopTheme.study.rawValue : "future-theme"
                preferences.set(storedTheme, forKey: DesktopTheme.preferenceKey)
                preferences.set("dark", forKey: "aides.appearance")
                preferences.set(narrow ? 20 : 13, forKey: DesktopTypography.uiKey)
                preferences.set(16, forKey: DesktopTypography.codeKey)
                preferences.set(18, forKey: DesktopTypography.contentKey)
                let root = AppearanceSettingsView()
                    .frame(width: narrow ? 300 : 720, height: 700)
                    .environment(\.desktopTypography, DesktopTypography(ui: narrow ? 20 : 13, code: 16, content: 18))
                    .environment(\.colorScheme, narrow ? .dark : .light)
                    .desktopColors()
                    .defaultAppStorage(preferences)
                let host = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                defer { window.close() }
                window.orderBack(nil)

                @MainActor func controls() async throws -> [String: AnyObject] {
                    try await Task.sleep(for: .milliseconds(150))
                    host.layoutSubtreeIfNeeded()
                    _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                    _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                    var pending: [AnyObject] = [host]
                    var seen = Set<ObjectIdentifier>()
                    var result = [String: AnyObject]()
                    while let item = pending.popLast(), seen.count < 500 {
                        guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                        if let id = item.accessibilityIdentifier?(), id.hasPrefix("settings-") { result[id] = item }
                        pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                    }
                    return result
                }
                let initial = try await controls()
                let theme = try #require(initial["settings-theme"] as? DesktopPickerTrigger)
                #expect(theme.accessibilityValue() as? String == (narrow ? "书房" : "Sunlit Isle"))
                var frames = [CGRect]()
                for mode in DesktopAppearance.allCases {
                    let button = try #require(initial["settings-color-mode-" + mode.rawValue])
                    #expect(button.accessibilityLabel?() == mode.label(in: language.language))
                    #expect(button.isAccessibilitySelected?() == (mode == .dark))
                    frames.append(try #require(button.accessibilityFrame?()))
                }
                #expect(frames.allSatisfy { $0.minY == frames[0].minY && $0.width >= 60 })
                #expect(frames[0].maxX < frames[1].minX && frames[1].maxX < frames[2].minX)
                try #require(initial["settings-color-mode-light"]?.accessibilityPerformPress?() == true)
                let changed = try await controls()
                #expect(changed["settings-color-mode-light"]?.isAccessibilitySelected?() == true)
                #expect(changed["settings-color-mode-dark"]?.isAccessibilitySelected?() == false)
                #expect(preferences.integer(forKey: DesktopTypography.codeKey) == 16)
                // Deliver directly to this test window. Arrow navigation also moves focus
                // so a second key press starts from the newly selected button.
                let right = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
                for destination in ["dark", "system", "light"] {
                    let event = try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [.function], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: right,
                        charactersIgnoringModifiers: right, isARepeat: false, keyCode: 124
                    ))
                    window.sendEvent(event)
                    let moved = try await controls()
                    let target = try #require(moved["settings-color-mode-" + destination])
                    #expect(target.isAccessibilitySelected?() == true)
                    #expect(target.isAccessibilityFocused?() == true)
                    #expect(preferences.string(forKey: "aides.appearance") == destination)
                }
                let updated = try await controls()
                try #require(updated["settings-font-reset"]?.accessibilityPerformPress?() == true)
                _ = try await controls()
                let reopened = try #require(UserDefaults(suiteName: suite))
                #expect(reopened.string(forKey: "aides.appearance") == "light")
                #expect(reopened.string(forKey: DesktopTheme.preferenceKey) == storedTheme)
                #expect(reopened.integer(forKey: DesktopTypography.uiKey) == DesktopTypography.defaultUISize)
                #expect(reopened.integer(forKey: DesktopTypography.codeKey) == DesktopTypography.defaultCodeSize)
                #expect(reopened.integer(forKey: DesktopTypography.contentKey) == DesktopTypography.defaultContentSize)
            }
        }
    }
    #endif
}
