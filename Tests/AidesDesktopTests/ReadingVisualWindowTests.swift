#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run serially in an isolated process with AIDES_READING_VISUAL pointing to
/// an empty directory. Exercises presentation only, using the B01 local inputs.
@MainActor
struct ReadingVisualWindowTests {
    private typealias Page = ReadingBaselineWindowTests.Page

    @Test func increasedContrastReadingInk() {
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark, increased: true)
                #expect(palette.text.contrast(with: palette.chat) >= 7)
                #expect(palette.secondary.contrast(with: palette.shade) >= 7)
                #expect(palette.bubble.ink.contrast(with: palette.bubble.fill) >= 7)
                #expect(palette.selection.ink.contrast(with: palette.selection.fill) >= 7)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_VISUAL"] != nil))
    func readingInBothLanguagesAcrossNativeWindowPreferences() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_READING_VISUAL"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        let contents = try FileManager.default.contentsOfDirectory(atPath: output.path)
        try #require(contents.isEmpty, "Use a fresh evidence directory")
        let app = NSApplication.shared
        let original = app.appearance
        defer { app.appearance = original }
        for english in [false, true] {
            try await ReadingBaselineWindowTests.withLanguage(english ? .english : .simplifiedChinese) {
                for page in ReadingBaselineWindowTests.pages(english: english) {
                    try await compare(page, english: english, output: output)
                }
            }
        }
    }

    private func compare(_ page: Page, english: Bool, output: URL) async throws {
        let suite = "test.reading.visual." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ModelProfile(name: "Aides", kind: .mock, endpoint: "", model: "reading-fixture")
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        workspace.state.models = [model]
        var chat = Chat(title: english ? "Reading" : "阅读", role: .task)
        chat.modelID = model.id
        let reply = Message(page.blocks.map(\.fallback).joined(separator: "\n"), role: .assistant,
                            presentation: .init(blocks: page.blocks))
        chat.messages = [Message(page.question, role: .user), reply]
        workspace.state.chats = [chat]
        // Minimum main window, navigation rail and fully extended chat sidebar.
        let minimum = floor(820 - 52 - 1 - ChatSidebarSize(windowWidth: 820).maximum)
        let width = english ? minimum : 864
        let height: CGFloat = english ? 1190 : 960
        let type = english ? DesktopTypography(ui: 16, code: 16, content: 20) : DesktopTypography()
        defaults.set(Int(type.uiSize), forKey: DesktopTypography.uiKey)
        defaults.set(Int(type.contentSize), forKey: DesktopTypography.contentKey)
        defaults.set(Int(type.codeSize), forKey: DesktopTypography.codeKey)
        let selection = SelectionContext(workspace: workspace, workspaceID: nil, client: nil, ask: nil, active: { true })
        let fixture = ChatTimelineFixture(workspace: workspace, chat: chat, width: width, height: height,
                                          selection: selection, windowPreferences: defaults)
        defer { fixture.window.close() }
        let prefix = "\(page.name)-\(english ? "en" : "zh")-\(Int(width))"
        try await fixture.settle { self.anchor(page, in: fixture) != nil }
        if page.name == "process" { try await Task.sleep(for: .milliseconds(400)) }

        for theme in DesktopTheme.allCases {
            defaults.set(theme.rawValue, forKey: DesktopTheme.preferenceKey)
            for mode in [DesktopAppearance.light, .dark] {
                defaults.set(mode.rawValue, forKey: "aides.appearance")
                let dark = mode == .dark
                let name = "\(prefix)-\(theme.rawValue)-\(mode.rawValue)"
                try await fixture.settle {
                    fixture.window.appearance?.name == (dark ? .darkAqua : .aqua)
                    && self.matches(theme.palette(dark: dark), text: self.anchor(page, in: fixture))
                }
                try await fixture.settle()
                try snapshot(fixture, name: name, output: output)
                let body = try #require(anchor(page, in: fixture))
                #expect(pointSize(body) == type.contentSize)
                if theme == .sunlitIsle && !dark {
                    try await verifyAccessibility(page, english: english, fixture: fixture)
                    if page.name == "summary" {
                        try verifySelection(body, fixture: fixture)
                        try verifySummary(body, english: english, fixture: fixture, type: type)
                    }
                }
            }
        }
        if page.name == "process" {
            let app = NSApplication.shared
            let original = app.appearance
            defer { app.appearance = original }
            defaults.set("system", forKey: "aides.appearance")
            for dark in [true, false] {
                let appearance: NSAppearance.Name = dark ? .accessibilityHighContrastDarkAqua : .aqua
                app.appearance = NSAppearance(named: appearance)
                let size = dark ? DesktopTypography(ui: 20, code: 26, content: 28)
                                : DesktopTypography(ui: 11, code: 10, content: 11)
                defaults.set(Int(size.uiSize), forKey: DesktopTypography.uiKey)
                defaults.set(Int(size.contentSize), forKey: DesktopTypography.contentKey)
                defaults.set(Int(size.codeSize), forKey: DesktopTypography.codeKey)
                try await fixture.settle {
                    fixture.window.appearance == nil
                    && fixture.window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == (dark ? .darkAqua : .aqua)
                    && self.pointSize(self.anchor(page, in: fixture)) == size.contentSize
                    && fixture.find(SelectionTextView.self).contains {
                        $0.string.contains("statistics") && self.pointSize($0) == size.codeSize
                    }
                }
                try await fixture.settle()
                print("Reading system appearance requested \(appearance), resolved \(fixture.window.effectiveAppearance.name)")
                try snapshot(fixture, name: "\(prefix)-system-\(dark ? "dark-28" : "light-11")", output: output)
                if dark && english {
                    let field = try #require(fixture.find(SelectionTextView.self).first { $0.string.contains("statistics") })
                    let original = field.string
                    let end = (original as NSString).range(of: "print(mean(minutes))")
                    try #require(end.location != NSNotFound)
                    field.scrollRangeToVisible(end)
                    try await fixture.settle { field.visibleRect.maxY >= field.bounds.maxY - 1 }
                    #expect(field.string == original)
                    try snapshot(fixture, name: "\(prefix)-system-dark-28-end", output: output)
                }
            }
        }
        if page.name == "summary" && english {
            let compact = ChatTimelineFixture(workspace: workspace, chat: chat, width: minimum, height: 522,
                                              selection: selection, windowPreferences: defaults)
            defer { compact.window.close() }
            try await compact.settle { self.anchor(page, in: compact) != nil }
            let composer = try #require(compact.find(ComposerTextView.self).first)
            let input = composer.convert(composer.bounds, to: compact.host)
            #expect(composer.font?.pointSize == type.contentSize)
            #expect(input.minX >= 0 && input.maxX <= minimum && input.maxY <= 522)
            try snapshot(compact, name: "\(prefix)-compact-522", output: output)
        }
        #expect(workspace.state.chats.first?.messages.map(\.id) == chat.messages.map(\.id))
    }

    private func anchor(_ page: Page, in fixture: ChatTimelineFixture) -> SelectionTextView? {
        fixture.find(SelectionTextView.self).first { $0.string.contains(page.anchor) }
    }

    private func pointSize(_ field: SelectionTextView?) -> CGFloat? {
        guard let storage = field?.textStorage, storage.length > 0 else { return nil }
        return (storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize
    }

    private func matches(_ palette: DesktopPalette, text: SelectionTextView?) -> Bool {
        guard let storage = text?.textStorage, storage.length > 0,
              let color = storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
              let rgb = color.usingColorSpace(.sRGB) else { return false }
        return abs(rgb.redComponent - palette.text.r) < 0.01
            && abs(rgb.greenComponent - palette.text.g) < 0.01
            && abs(rgb.blueComponent - palette.text.b) < 0.01
    }

    private func verifyAccessibility(_ page: Page, english: Bool, fixture: ChatTimelineFixture) async throws {
        let label: String
        switch page.name {
        case "math": label = english ? "Copy LaTeX" : "复制 LaTeX 源码"
        case "process": label = english ? "Copy code" : "复制代码"
        default: label = english ? "Chat options" : "对话选项"
        }
        try await fixture.waitForElement { $0.accessibilityLabel?() == label }
        guard page.name == "math" else { return }
        let texts = fixture.find(SelectionTextView.self).filter(\.hasMath)
        let expected = english ? "mean of" : "均值"
        let descriptions = texts.compactMap { text -> String? in
            guard let storage = text.textStorage, storage.length == 1,
                  let attachment = storage.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment
            else { return nil }
            text.setSelectedRange(NSRange(location: 0, length: 1))
            defer { text.setSelectedRange(NSRange(location: 0, length: 0)) }
            #expect(page.blocks.contains { $0.text == text.selectedMathSource })
            return attachment.image?.accessibilityDescription
        }
        #expect(descriptions.count >= 4)
        #expect(descriptions.contains { $0.contains(expected) })
    }

    private func verifySelection(_ body: SelectionTextView, fixture: ChatTimelineFixture) throws {
        try #require(fixture.window.makeFirstResponder(body))
        let start = (body.string as NSString).range(of: "280").location
        try #require(start != NSNotFound)
        body.setSelectedRange(NSRange(location: start, length: 0))
        let arrow = String(KeyEquivalent.rightArrow.character)
        for _ in 0..<3 {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.shift, .function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: fixture.window.windowNumber, context: nil, characters: arrow,
                charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: 124))
            fixture.window.sendEvent(event)
        }
        #expect(body.selectedRange() == NSRange(location: start, length: 3))
        // Exercise native pasteboard encoding without touching the system clipboard.
        if ProcessInfo.processInfo.environment["AIDES_READING_PASTEBOARD"] == "1" {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let written = body.writeSelection(to: board, types: body.writablePasteboardTypes)
            #expect(written)
            #expect(board.string(forType: .string) == "280")
        }
        body.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(fixture.window.makeFirstResponder(nil))
    }

    private func verifySummary(_ body: SelectionTextView, english: Bool, fixture: ChatTimelineFixture,
                               type: DesktopTypography) throws {
        let heading = try #require(fixture.find(SelectionTextView.self).first {
            $0.string == (english ? "Seven days of reading" : "一周阅读手记")
        })
        let scale = type.contentSize / 16
        #expect(pointSize(heading) == 20 * scale)
        let gap = body.convert(body.bounds, to: fixture.host).minY
            - heading.convert(heading.bounds, to: fixture.host).maxY
        #expect(abs(gap - 8 * scale) <= 2)
        if !english { #expect(abs(body.bounds.height - 26) <= 1) }
        let paragraphs = try #require(body.paragraphs)
        paragraphs.select(from: heading, offset: 0, through: body, end: body.string.utf16.count)
        #expect(paragraphs.text(in: fixture.window) == heading.string + "\n\n" + body.string)
        paragraphs.clear()
    }

    private func snapshot(_ fixture: ChatTimelineFixture, name: String, output: URL) throws {
        try fixture.capture(to: output.appending(path: name + ".png"))
        var geometry = "font\tx\ty\twidth\theight\n"
        for field in fixture.find(SelectionTextView.self) {
            let box = field.convert(field.bounds, to: fixture.host)
            geometry += "\(pointSize(field) ?? 0)\t\(box.minX)\t\(box.minY)\t\(box.width)\t\(box.height)\n"
        }
        try Data(geometry.utf8).write(to: output.appending(path: name + ".tsv"), options: .withoutOverwriting)
    }
}
#endif
