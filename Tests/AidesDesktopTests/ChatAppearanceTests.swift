import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatAppearanceTests {
    @Test func filePanelRequiresNewConsentForEverySelection() {
        let text = ChatFileAttachment(name: "draft.txt", text: "draft")
        let folder = ChatFileAttachment(name: "Folder", entries: ["a"], truncated: false)
        let image = ChatFileAttachment(name: "image.png", image: Data([1]))
        let history = ChatAttachmentHistory(supportsImages: true)
        let another = ChatAttachmentHistory(supportsImages: false)
        #expect(history.options.map(\.value) == [.names, .snapshots, .snapshotsAndImage])
        #expect(another.options.map(\.value) == [.names, .snapshots])
        var files = [text, folder, image]
        history.apply(to: &files, after: 0)
        #expect(files.allSatisfy { $0.keepSnapshot == nil && $0.showImageInReply == nil })
        history.choice = .snapshotsAndImage
        history.apply(to: &files, after: 1)
        #expect(files[0].keepSnapshot == nil && files[1].keepSnapshot == nil)
        #expect(files[2].keepSnapshot == true && files[2].showImageInReply == true)
        #expect(another.choice == .names)
        another.choice = .snapshots
        another.apply(to: &files, after: 0)
        #expect(files[0].keepSnapshot == true && files[0].showImageInReply == nil)
        #expect(files[1].keepSnapshot == nil)
    }

    @Test func standaloneDiagramAndChartExportsUseTheSelectedThemeSurface() throws {
        let layout = MermaidLayout(try MermaidDiagram.parse("graph LR;A-->B-->C"))
        let points = [ChatChart.Point(series: "x", x: 0, y: 0), ChatChart.Point(series: "x", x: 1, y: 1)]
        let chart = try ChatChartData(chart: ChatChart(kind: .function, title: "x", sample: true, points: points),
                                      sha256: "fixture")
        for dark in [false, true] {
            let scheme: ColorScheme = dark ? .dark : .light
            let accent = DesktopAccent(theme: .study)
            let paper = DesktopTheme.study.palette(dark: dark).surface
            let diagram = try #require(MermaidGraphic.png(layout, scheme: scheme, accent: accent))
            let plot = try #require(ChatChartGraphic.png(data: chart, hidden: [], language: .english,
                                                        typography: .init(), scheme: scheme, accent: accent))
            for data in [diagram, plot] {
                let bitmap = try #require(NSBitmapImageRep(data: data))
                // Avoid NSBitmapImageRep.colorAt's device-dependent color conversion.
                let patch = try #require(bitmap.cgImage?.cropping(to: CGRect(x: 2, y: 2, width: 1, height: 1)))
                let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
                let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                     space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let pixel = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
                for (index, channel) in [paper.r, paper.g, paper.b].enumerated() {
                    #expect(abs(Double(pixel[index]) / 255 - channel) < 0.01)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_COMPOSER_RENDER"] != nil))
    func composerRecolorsExistingAndNewTextWithoutInterruptingComposition() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 350, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = ComposerTextView(usingTextLayoutManager: false)
        editor.isRichText = false
        window.contentView = editor
        try #require(window.makeFirstResponder(editor))
        let draft = "草稿 📖 English"
        let range = (draft as NSString).range(of: "📖")
        editor.string = draft
        editor.setSelectedRange(range)
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark, increased: dark)
                editor.applyPalette(palette)
                #expect(editor.string == draft)
                #expect(editor.selectedRange() == range)
                #expect(window.firstResponder === editor)
                let existing = editor.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                #expect(existing == NSColor(palette.text.color))
                #expect((editor.typingAttributes[.foregroundColor] as? NSColor) == NSColor(palette.text.color))
                #expect(editor.insertionPointColor == NSColor(palette.focus))
            }
        }
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: range)
        let marked = editor.markedRange()
        try #require(editor.hasMarkedText())
        let prior = editor.textColor
        let next = DesktopTheme.blueprint.palette(dark: false)
        editor.applyPalette(next)
        #expect(editor.hasMarkedText() && editor.markedRange() == marked)
        #expect(editor.textColor == prior)
        editor.insertText("中", replacementRange: marked)
        #expect(editor.string == "草稿 中 English")
        #expect(editor.textColor == NSColor(next.text.color))
    }
}
