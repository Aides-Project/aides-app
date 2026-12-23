#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension ComponentTranslationSessionTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_TRANSLATION_FIXTURE"] != nil))
    func nativeTranslationPackage() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath:try #require(env["AIDES_TRANSLATION_FIXTURE"]))
        for tag in ["en","zh-Hans"] {
            let fixture = try Fixture(package:root,language:tag)
            let session = await fixture.session()
            fixture.client.componentPreferences = [tag]
            try await checkNativeLoad(fixture)
            #expect(fixture.client.usesTranslation(fixture.binding))
            #expect(session.page.sources.isEmpty && session.page.content.items("actions").count == (session.hasEnginePicker ? 12 : 9))
            #expect(session.page.content.items("actions").allSatisfy { session.permits($0.fieldID) })
            #expect(session.label("retry") == (tag == "en" ? "Retry failed segments" : "重试失败段落"))
            let keys = try #require(session.page.copy.tables["en"]?.objectValue?.keys)
            let localized = try #require(session.page.copy.tables[tag]?.objectValue)
            #expect(keys.contains("ui.translator.scope"))
            #expect(keys.filter { $0.hasPrefix("ui.translator.") }.allSatisfy { localized[$0] != nil })
            #expect(session.draft.model == fixture.app.models.first?.id)
            #expect(fixture.replies.isEmpty)
            try await capture(session,tag:tag,state:"compose")
            #expect(fixture.replies.isEmpty)
            session.translate()
            try await waitFor { session.waiting != nil }
            session.decide(try #require(session.waiting),allow:true)
            try await waitFor { !session.busy }
            #expect(session.result?.plain == "早上好\n晚上好")
            #expect(!fixture.modelInput.text("text").contains("private"))
            session.outputName = "Greeting"
            try await capture(session,tag:tag,state:"compare")
            let fileSession = await fixture.session()
            fileSession.browse(0)
            try await waitFor { !fileSession.busy }
            try #require(fileSession.files.count == 1)
            fileSession.draft.file = fileSession.files[0]
            fileSession.draft.pages = "2"
            fileSession.inspect()
            try await waitFor { !fileSession.busy }
            #expect(fileSession.draft.segments.map(\.id) == ["p2.0","p2.1"])
            fileSession.draft.selected = ["p2.1"]
            fileSession.translate()
            try await waitFor { fileSession.waiting != nil }
            #expect(fixture.modelInput["text"] == nil && fixture.modelInput.text("handle") == fixture.pin)
            #expect(fixture.modelInput.text("format") == "pdf" && fixture.modelInput.strings("selection") == ["p2.1"])
            fileSession.decide(try #require(fileSession.waiting),allow:true)
            try await waitFor { !fileSession.busy }
            #expect(fileSession.result?.plain == "[p2.1] 晚上好")
            try await capture(fileSession,tag:tag,state:"pdf")
            fileSession.close()
            let retry = await fixture.session()
            fixture.partial = true
            retry.translate()
            try await waitFor { retry.waiting != nil }
            retry.decide(try #require(retry.waiting),allow:true)
            try await waitFor { !retry.busy }
            try await capture(retry,tag:tag,state:"retry")
            retry.close()
            if session.hasEnginePicker {
                let apple = await fixture.session()
                apple.choose(.apple)
                apple.draft.source = "en"
                fixture.languageStatus = "supported"
                apple.checkLanguages()
                try await waitFor { !apple.busy }
                #expect(apple.availability == .supported)
                #expect(apple.label("appleCheck") != "—" && apple.label("appleSource") != "—")
                try await capture(apple, tag: tag, state: "apple-download")
                apple.checkLanguages(download: true)
                try await waitFor { apple.waiting != nil }
                apple.decide(try #require(apple.waiting), allow: true)
                try await waitFor { !apple.busy }
                #expect(apple.availability == .installed)
                apple.translate()
                try await waitFor { !apple.busy }
                #expect(apple.result?.plain == "早上好\n晚上好")
                try await capture(apple, tag: tag, state: "apple-review")
                apple.close()
            }
            fixture.client.invalidate()
            #expect(!session.current)
            session.close()
            #expect(session.draft.text.isEmpty && session.result == nil && session.outputName.isEmpty)
        }
    }

    private func checkNativeLoad(_ fixture:Fixture) async throws {
        let workspace = Workspace()
        workspace.isConnected = true
        workspace.deviceID = UUID()
        workspace.state = fixture.app
        let panel = ComponentTranslationPanel(workspace:workspace,client:fixture.client,
            binding:fixture.binding,alias:fixture.page.title,selectedText:"Selected passage")
        let view = NSHostingView(rootView:ScrollView { panel }.frame(width:620,height:700))
        let window = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),
            styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await waitFor { fixture.pageReads == 1 }
        try await Task.sleep(for:.milliseconds(120))
        view.layoutSubtreeIfNeeded()
        func editor(_ node:NSView) -> NSTextView? {
            if let text = node as? NSTextView { return text }
            return node.subviews.lazy.compactMap { editor($0) }.first
        }
        #expect(editor(view)?.string == "Selected passage")
        #expect(fixture.replies.isEmpty)
        workspace.isConnected = false
        try await Task.sleep(for:.milliseconds(120))
        view.layoutSubtreeIfNeeded()
        #expect(editor(view) == nil)
        workspace.isConnected = true
        try await waitFor { fixture.pageReads == 2 }
        try await Task.sleep(for: .milliseconds(120))
        view.layoutSubtreeIfNeeded()
        #expect(editor(view)?.string == "")
        #expect(fixture.replies.isEmpty)
    }

    private func capture(_ session:TranslationSession, tag:String, state:String) async throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_TRANSLATION_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        for narrow in [false,true] {
            let dark = narrow == (tag == "zh-Hans")
            let typography = DesktopTypography(ui:narrow ? 18 : 14, content:narrow ? 21 : 16)
            let width: CGFloat = narrow ? 372 : 800
            let content = VStack(alignment:.leading,spacing:14) {
                Text(verbatim:session.page.title).desktopUIFont(.title2,weight:.semibold)
                ComponentTranslationForm(session:session, target: "Studio")
            }.padding(18).frame(width:width,alignment:.leading)
                .background(Color(nsColor:.windowBackgroundColor))
                .environment(\.desktopTypography,typography)
                .environment(\.desktopAccent,DesktopAccent(narrow ? .orange : .blue))
                .environment(\.colorScheme,dark ? .dark : .light).font(typography.uiFont(.body))
            let view = NSHostingView(rootView:content)
            let window = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),
                styleMask:[.titled],backing:.buffered,defer:false)
            window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for:.milliseconds(150))
            window.setContentSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            #expect(abs(view.bounds.width - width) < 1)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
            view.cacheDisplay(in:view.bounds,to:image)
            let data = try #require(image.representation(using:.png,properties:[:]))
            try data.write(to:directory.appending(path:"\(state)-\(tag)-\(Int(width)).png"))
        }
    }
}
#endif
