import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopInputTests {
    private enum Sample: CaseIterable, View {
        case name, secure, vertical, multiline, composite, center

        @ViewBuilder var body: some View {
            switch self {
            case .name:
                TextField("", text: .constant("名称")).desktopInput(.name)
            case .secure:
                SecureField("", text: .constant("123")).desktopInput()
            case .vertical:
                TextField("", text: .constant("一\n二"), axis: .vertical)
                    .lineLimit(2...5).desktopInput(.multiline)
            case .multiline:
                TextEditor(text: .constant("Notes")).frame(height: 65).desktopInput(.multiline)
            case .composite:
                HStack {
                    Image(systemName: "magnifyingglass")
                    TextField("", text: .constant("Find")).desktopInput()
                }.desktopInput(.search)
            case .center:
                CenterSearchEditor(text: "", label: "Search", placeholder: "搜索", request: 0,
                                   change: { _ in }, submit: {}, escape: {})
                    .frame(maxWidth: .infinity).desktopInput(.search)
            }
        }
    }

    private func editor(in view: NSView) -> NSView? {
        if let field = view as? NSTextField, field.isEditable { return field }
        if let text = view as? NSTextView, text.isEditable { return text }
        for child in view.subviews {
            if let result = editor(in: child) { return result }
        }
        return nil
    }

    // Read across a straight edge. The first 10 pt are outside the input.
    // Include inner padding to detect a second outline or a changing fill.
    private func edge(in host: NSView) throws -> [NSColor] {
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        return try (0..<Int(16 * scale)).map { x in
            try #require(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func focusChangesOnlyOnePointOfTheRenderedOutline() async throws {
        _ = NSApplication.shared
        for sample in Sample.allCases {
            for dark in [false, true] {
                let type = DesktopTypography(ui: dark ? 20 : 13)
                let content = sample.desktopUIFont(.body)
                    .environment(\.desktopTypography, type)
                    .environment(\.desktopAccent, DesktopAccent(theme: dark ? .study : .blueprint))
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .padding(10).frame(width: 300)
                let host = NSHostingView(rootView: content)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                      styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = host
                try #require(window.makeFirstResponder(nil))
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
                let field = try #require(editor(in: host))
                if let text = field as? NSTextField {
                    #expect(!text.isBordered && text.focusRingType == .none)
                    if sample == .center {
                        #expect(text.font?.pointSize == type.pointSize(for: .sidebar))
                    }
                }
                if sample == .composite {
                    #expect(host.bounds.height == type.controlHeight(28) + 20)
                }
                let idle = try edge(in: host)
                let bounds = host.bounds
                try #require(window.makeFirstResponder(field))
                try await Task.sleep(for: .milliseconds(80))
                host.layoutSubtreeIfNeeded()
                #expect(host.bounds == bounds)
                let active = try edge(in: host)
                let scale = idle.count / 16
                let changed = idle.indices.filter { idle[$0] != active[$0] }
                #expect(changed == Array(10 * scale ..< 11 * scale), "sample=\(sample), dark=\(dark)")
                #expect(!window.isVisible)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func oldBoundaryCannotDismissAJustFocusedNeighbor() async throws {
        _ = NSApplication.shared
        func content(theme: DesktopTheme, ui: Int) -> some View {
            VStack(spacing: 12) {
                Sample.name
                Sample.center
            }
            .environment(\.desktopAccent, DesktopAccent(theme: theme))
            .environment(\.desktopTypography, DesktopTypography(ui: ui))
            .padding(12).frame(width: 300)
        }
        let host = NSHostingView(rootView: content(theme: .sunlitIsle, ui: 13))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        func findFields(_ view: NSView) -> [NSTextField] {
            if let field = view as? NSTextField, field.isEditable { return [field] }
            return view.subviews.flatMap { findFields($0) }
        }
        func click(_ point: NSPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: point,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                NSApplication.shared.sendEvent(event)
            }
        }

        let fields = findFields(host)
        let center = try #require(fields.first { $0.accessibilityIdentifier() == "component-center-search" })
        let name = try #require(fields.first { $0 !== center })
        try #require(window.makeFirstResponder(name))
        try await Task.sleep(for: .milliseconds(80))
        try #require(window.makeFirstResponder(center))
        let text = try #require(center.currentEditor() as? NSTextView)
        text.setMarkedText("xin", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: text.selectedRange())
        // Press in the new field's padding before the old SwiftUI focus state settles.
        let rect = center.convert(center.bounds, to: nil)
        try click(NSPoint(x: rect.minX - 3, y: rect.midY))
        try await Task.sleep(for: .milliseconds(80))
        #expect(center.currentEditor() === text && text.hasMarkedText())
        let selection = text.selectedRange()
        host.rootView = content(theme: .study, ui: 18)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        try #require(center.currentEditor() === text && text.hasMarkedText())
        #expect(text.string == "xin" && text.selectedRange() == selection)
        #expect(center.font?.pointSize == DesktopTypography(ui: 18).pointSize(for: .sidebar))
        text.insertText("新", replacementRange: text.markedRange())
        try click(NSPoint(x: 4, y: 4))
        #expect(center.currentEditor() == nil)
        #expect(!window.isVisible)
    }
}
