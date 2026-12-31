import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
@Suite(.serialized)
struct SidebarPageShortcutTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func keyboardMarkFitsInsideTheLeadingInsetEvenOverTranslucentMaterial() throws {
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                for increased in [false, true] {
                    let palette = theme.palette(dark: dark, increased: increased)
                    for selected in [false, true] {
                        for scale in [1, 2] {
                            let row = (selected ? palette.selection.background : Color.clear)
                                .frame(width: 20, height: 32)
                                .overlay(alignment: .leading) {
                                    SidebarPageFocus(palette: palette, selected: selected)
                                }
                                .environment(\.displayScale, CGFloat(scale))
                            let renderer = ImageRenderer(content: row)
                            renderer.scale = CGFloat(scale)
                            let image = try #require(renderer.cgImage)
                            try #require(image.width == 20 * scale && image.height == 32 * scale)
                            func pixel(_ x: Int, _ y: Int = 16) throws -> NSColor {
                                try desktopSample(image, x: x * scale, y: y * scale)
                            }
                            let left = try pixel(1)
                            let ink = try pixel(2)
                            let right = increased ? 6 : 5
                            #expect(left.alphaComponent == 1 && ink.alphaComponent == 1)
                            #expect(try pixel(right - 1) == ink)
                            #expect(try pixel(right) == left)
                            #expect(try pixel(7) == pixel(0))
                            // At 1× the rasterizer can cover a fraction of the pixel immediately
                            // outside a curved cap. Compare to a bare backing at the specified
                            // coordinates, independently of the marker's layout and focus ink.
                            let control = (selected ? palette.selection.background : Color.clear)
                                .frame(width: 20, height: 32)
                                .overlay(alignment: .topLeading) {
                                    if !selected {
                                        Capsule().fill(palette.sidebar.color)
                                            .frame(width: increased ? 6 : 5, height: 18)
                                            .padding(.leading, 1).padding(.top, 7)
                                    }
                                }
                                .environment(\.displayScale, CGFloat(scale))
                            let reference = ImageRenderer(content: control)
                            reference.scale = CGFloat(scale)
                            let backing = try #require(reference.cgImage)
                            for y in [7 * scale - 1, 25 * scale] {
                                let actual = try desktopSample(image, x: 3 * scale, y: y)
                                let expected = try desktopSample(backing, x: 3 * scale, y: y)
                                #expect(actual == expected, "scale \(scale), y \(y), increased \(increased), selected \(selected)")
                            }
                            #expect(try pixel(3, 6) == desktopSample(backing, x: 3 * scale, y: 6 * scale))
                            #expect(try pixel(3, 5) == pixel(0))
                            #expect(try pixel(3, 26) == pixel(0))
                            #expect(try pixel(3, 10) == ink)
                            #expect(try pixel(3, 21) == ink)
                            func rgb(_ c: NSColor) -> DesktopPalette.RGB {
                                .init(c.redComponent, c.greenComponent, c.blueComponent)
                            }
                            #expect(rgb(ink).contrast(with: rgb(left)) >= 3)
                            #expect(try pixel(0).alphaComponent == (selected ? 1 : 0))
                        }
                    }
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func mouseAndKeyboardOpenOnlyOneDestination() async throws {
        _ = NSApplication.shared
        var events = [String]()
        let shortcut = SidebarPageShortcut(title: "Manage", show: { events.append("view") },
                                           manage: { events.append("manage") })
        let row = SidebarListRow(rowActions: nil, labelHelp: "Demo", action: shortcut.show, shortcut: shortcut) {
            Label("Demo", systemImage: "rectangle.split.1x2")
        }.frame(width: 180, height: 60)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 180, height: 60),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = SidebarTestHost(rootView: row)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        func click(_ count: Int) throws {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: 60, y: 30),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: count, clickCount: count, pressure: 1))
                window.sendEvent(event)
            }
        }
        // AppKit can report zero for a hidden test process even though the
        // recognizer still uses the system double-click interval.
        let delay = Duration.seconds(max(1.0, NSEvent.doubleClickInterval + 0.3))
        try click(1)
        try await Task.sleep(for: delay)
        #expect(events == ["view"])
        try click(1)
        try click(2)
        try await Task.sleep(for: delay)
        #expect(events == ["view", "manage"])

        let target = try #require(host.nextValidKeyView)
        #expect(window.makeFirstResponder(target))
        try await Task.sleep(for: .milliseconds(80))
        func key(_ text: String, _ code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try key("\r", 36)
        try key("\r", 36, flags: .option)
        try key(" ", 49)
        try await Task.sleep(for: .milliseconds(100))
        #expect(events == ["view", "manage", "view", "manage", "view"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func calendarSelectionIsIndependentOfTabAndManagement() async throws {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        var actions = [String]()
        let pages = ["Notes", "Calendar"].map {
            AreaDestination(id: $0, title: $0, qualifier: nil, source: $0,
                            installation: ContextInstallation(id: $0, generation: "fixture"), epoch: UUID())
        }
        let area = ChatSidebarArea(id: UUID(), name: "Test", projects: [], legacyProjects: [],
            workspace: Workspace(preview: true), pages: pages, current: .component("Calendar"), show: { _ in },
            openPage: { actions.append("open-" + $0.title) }, managePage: { actions.append("manage-" + $0.title) },
            activity: SidebarActivity(receipts: [], runs: []), collapsedPages: .constant([]),
            collapsedProjects: .constant([]), openSettings: {}, newProject: {}, adoptProject: { _ in })
        let size = CGSize(width: 242, height: 280)
        func sidebar(active: Bool, dark: Bool = false) -> some View {
            VStack(alignment: .leading, spacing: 12) {
                AreaSidebar(area: area, chats: [], selection: nil, canEdit: false, newChat: { _ in },
                            archiveChat: { _ in }, openChat: { _ in })
            }
            .padding(8)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(DesktopNavigationBackground(expanded: true, reduceTransparency: true,
                palette: .init(theme: .sunlitIsle, dark: dark, active: active)))
            .environment(\.desktopAccent, DesktopAccent(theme: .sunlitIsle))
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.appearsActive, active)
        }
        let host = SidebarTestHost(rootView: sidebar(active: true))
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        func element(_ name: String) throws -> AnyObject {
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 30, y: 30)))
            var pending: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let item = pending.popLast(), seen.count < 250 {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityIdentifier?() == "component-page-" + name { return item }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            throw MissingPage()
        }
        let calendar = try element("Calendar"), notes = try element("Notes")
        #expect(calendar.isAccessibilitySelected?() == true)
        #expect(notes.isAccessibilitySelected?() != true)
        let selected = window.convertFromScreen(try #require(calendar.accessibilityFrame?()))
        let other = window.convertFromScreen(try #require(notes.accessibilityFrame?()))

        func capture(_ name: String, focused: CGRect? = nil) throws {
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let path = ProcessInfo.processInfo.environment["AIDES_DESKTOP_RESTORE_PROOF"] {
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: directory.appending(path: "calendar-" + name + ".png"))
            }
            let pixels = try #require(bitmap.cgImage)
            func pixel(_ row: CGRect, offset: CGFloat) throws -> DesktopPalette.RGB {
                let location = host.convert(CGPoint(x: row.minX + offset, y: row.midY), from: nil)
                let x = Int(location.x * CGFloat(bitmap.pixelsWide) / host.bounds.width)
                let y = Int(location.y * CGFloat(bitmap.pixelsHigh) / host.bounds.height)
                let value = try desktopSample(pixels, x: x, y: y)
                return .init(value.redComponent, value.greenComponent, value.blueComponent)
            }
            for row in [selected, other] {
                let foreground = try pixel(row, offset: 3)
                let background = try pixel(row, offset: 6.5)
                let contrast = foreground.contrast(with: background)
                #expect(focused == row ? contrast >= 3 : contrast < 1.05, "\(name) row \(row) contrast \(contrast)")
                #expect(try pixel(row, offset: -2) == pixel(row, offset: -5))
            }
            #expect(try pixel(selected, offset: 6.5) != pixel(other, offset: 6.5))
        }

        // Direct AppKit events to the invisible fixture, never the desktop.
        let point = CGPoint(x: selected.midX, y: selected.midY)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        window.sendEvent(try event(.leftMouseDown))
        window.sendEvent(try event(.leftMouseUp))
        try await Task.sleep(for: .seconds(max(1.0, NSEvent.doubleClickInterval + 0.3)))
        try #require(actions == ["open-Calendar"])
        try capture("clicked")
        func isFocused(_ row: CGRect) -> Bool {
            guard let focus = window.firstResponder as? NSView else { return false }
            let rect = focus.convert(focus.bounds, to: nil)
            return row.contains(CGPoint(x: rect.midX, y: rect.midY))
        }
        for _ in 0..<10 where !isFocused(other) {
            window.selectNextKeyView(nil)
            try await settle()
        }
        try #require(isFocused(other))
        try capture("notes", focused: other)
        window.selectNextKeyView(nil)
        try await settle()
        try #require(isFocused(selected))
        try capture("calendar", focused: selected)
        window.selectPreviousKeyView(nil)
        try await settle()
        try #require(isFocused(other))
        try capture("reverse", focused: other)
        host.rootView = sidebar(active: false)
        try await settle()
        try capture("inactive")
        host.rootView = sidebar(active: true, dark: true)
        try await settle()
        try capture("dark", focused: other)
        #expect(actions == ["open-Calendar"])

        let click = try event(.rightMouseDown)
        var candidate = host.hitTest(host.convert(point, from: nil))
        var menu: NSMenu?
        let title = AreaFeatureShortcut.title
        while let view = candidate, view.window === window {
            if let found = view.menu(for: click), found.item(withTitle: title) != nil { menu = found; break }
            if view === host { break }
            candidate = view.superview
        }
        let contextMenu = try #require(menu)
        contextMenu.performActionForItem(at: contextMenu.indexOfItem(withTitle: title))
        try await settle()
        #expect(actions == ["open-Calendar", "manage-Calendar"])
        let commands = try element("Calendar").accessibilityCustomActions?() ?? []
        let command = try #require(commands.first { $0.name == title })
        if let handler = command.handler { _ = handler() }
        else {
            let receiver = try #require(command.target)
            let selector = try #require(command.selector)
            _ = receiver.perform(selector, with: command)
        }
        try await settle()
        #expect(actions == ["open-Calendar", "manage-Calendar", "manage-Calendar"])
    }

    private struct MissingPage: Error {}
}

private final class SidebarTestHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
