import AidesCore
import AppKit
import CoreText
import PDFKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct SelectionNativeTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func actualTextMenuDispatchesExactlyOneExcerptAndRejectsStaleMenus() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect:.init(x:0,y:0,width:380,height:260),
                              styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = SelectionTextView(usingTextLayoutManager:false)
        window.contentView = field
        field.isSelectable = true
        field.isEditable = false
        field.string = "Private title • 词语📖 • private end"
        let range = (field.string as NSString).range(of:"词语📖")
        field.setSelectedRange(range)
        let fixture = SelectionGrantTests.Fixture()
        let workspace = Workspace(preview:true)
        workspace.deviceID = UUID()
        workspace.isConnected = true
        let context = SelectionContext(workspace:workspace,workspaceID:fixture.workspace,
            client:fixture.client,ask:{ _ in Issue.record("Must not attach automatically") },active:{ true })
        var commands = [SelectionRequest]()
        let actions = SelectionMenu(context:context,source:nil,present:{ commands.append($0) })
        func item(_ id: String) throws -> SelectionMenuItem? {
            let menu = try #require(actions.menu(nil,in:field))
            #expect(menu.items.contains { $0.action == #selector(NSText.copy(_:)) })
            return menu.items.first { $0.identifier?.rawValue == "aides.selection." + id } as? SelectionMenuItem
        }
        #expect(try item("card") == nil)
        #expect(try item("lookup") != nil)
        #expect(try item("ask") != nil)
        #expect(try item("translate") == nil)
        await fixture.client.refresh()
        let flash = try #require(try item("card"))
        flash.performSelection()
        flash.performSelection()
        #expect(commands.map(\.excerpt.text) == ["词语📖"])
        #expect(fixture.requests.isEmpty)
        let stale = try #require(try item("card"))
        fixture.client.invalidate()
        stale.performSelection()
        #expect(commands.count == 1)
        let changed = try #require(try item("lookup"))
        field.setSelectedRange(NSRange(location:0,length:7))
        changed.performSelection()
        #expect(commands.count == 1)
        field.setSelectedRange(NSRange(location:0,length:0))
        #expect(actions.menu(nil,in:field) == nil)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func nativePDFTextLayerAndChatSupportSelection() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect:.init(x:0,y:0,width:350,height:420),
                              styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let workspace = Workspace(preview:true)
        let f = SelectionGrantTests.Fixture()
        workspace.deviceID = UUID()
        workspace.isConnected = true
        await f.client.refresh()
        let context = SelectionContext(workspace:workspace,workspaceID:f.workspace,client:f.client,ask:nil,active:{ true })
        let bytes = NSMutableData()
        var box = CGRect(x:0,y:0,width:540,height:320)
        let consumer = try #require(CGDataConsumer(data:bytes))
        let canvas = try #require(CGContext(consumer:consumer,mediaBox:&box,nil))
        canvas.beginPDFPage(nil)
        canvas.textPosition = CGPoint(x:22,y:190)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string:"Page 1 apple do not send this footer")),canvas)
        canvas.endPDFPage()
        canvas.closePDF()
        let pageText = try #require(PDFDocument(data:bytes as Data)?.page(at:0)?.string)
        let page = ComponentJSON.object(["title":.string("PDF"),"layout":.array([.object(["type":.string("text")])])])
        let node = ComponentJSON.object(["type":.string("result"),"action":.string("checka"),
            "itemsKey":.string("pages"),"fields":.array([.string("text")])])
        let output = ComponentJSON.object(["canCopy":.bool(true),
            "pages":.array([.object(["text":.string(pageText)])])])
        let column = PageColumn("text",in:node,page:try ComponentPage(page))
        let content = VStack {
            PresentationResult(node:node,title:"PDF",result:output,columns:[column],query:"apple",reference:nil)
            ChatMarkdownView(source:"A **bold** word and `code`.")
        }.frame(width:330).environment(\.selectionContext,context)
            .environment(\.desktopTypography,DesktopTypography(ui:18,code:22,content:24))
        let view = NSHostingView(rootView:content)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for:.milliseconds(120))
        view.layoutSubtreeIfNeeded()
        func controls(_ node:NSView) -> [SelectionTextView] {
            if let field = node as? SelectionTextView { return [field] }
            return node.subviews.flatMap { controls($0) }
        }
        let fields = controls(view)
        let pdf = try #require(fields.first { $0.string.hasPrefix("Page 1") })
        #expect(pdf.bounds.height > 30)
        #expect((pdf.textStorage?.attribute(.font,at:0,effectiveRange:nil) as? NSFont)?.pointSize == 24)
        pdf.setSelectedRange((pdf.string as NSString).range(of:"apple"))
        #expect(SelectionMenu.excerpt(pdf)?.text == "apple")
        let menu = try #require(pdf.actions?.menu(nil,in:pdf))
        #expect(menu.items.contains { $0.identifier?.rawValue == "aides.selection.lookup" })
        #expect(menu.items.contains { $0.identifier?.rawValue == "aides.selection.card" })
        let word = try #require(SelectionMenu.excerpt(pdf))
        let dictionary = ProcessInfo.processInfo.environment["AIDES_SELECTION_DICTIONARY"]
        if dictionary == "locked" {
            await #expect(throws:AppleFailure.locked) { try await AppleDictionaryAdapter.lookUpSelection(word.text) }
        } else if dictionary == "1" {
            let result = try await AppleDictionaryAdapter.lookUpSelection(word.text)
            #expect(result.term == "apple")
            #expect(result.found == !result.definition.isEmpty)
            print("P09 dictionary service accessible, found:",result.found)
        }
        let cardTarget = try #require(f.client.selectionTargets(.flashcards).first)
        let handoff = SelectionHandoff(client:f.client,source:nil,target:cardTarget,connected:{ true })
        let review = SelectionCardReview(handoff)
        var card = SelectionCard(word)
        #expect(card.question == "apple" && card.answer.isEmpty)
        card.answer = "My own example"
        f.reply = { body in
            if body["action"] == .string("page") {
                return .object(["page":.object(["actions":.array([.object([
                    "id":.string("selection-save"),"operation":.string("save")])])])])
            }
            return .object(["status":.string("waiting"),"summary":.string("Review"),"approval":body["requestID"]!])
        }
        await review.submit(card)
        #expect(review.pending != nil)
        #expect(f.requests.last?["input"] == card.input(revision:4))
        #expect(f.requests.last?["input"]?.prettyJSON.contains("footer") == false)
        #expect(!f.requests.contains { $0["action"] == .string("approve") })
        let chat = try #require(fields.first { $0.string.hasPrefix("A bold") })
        #expect(chat.string == "A bold word and code.")
        let inline = try #require(chat.textStorage?.attribute(.font, at: 16, effectiveRange: nil) as? NSFont)
        #expect(abs(inline.pointSize - 24 * 0.88) < 0.01)
    }
}

extension SelectionNativeTests {
    /// Uses the unmodified component directories from the local integration
    /// build; the transport and grant identities are synthetic.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_PACKAGES"] != nil))
    func fullMenuFromInstalledPackageDeclarations() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_SELECTION_PACKAGES"]))
        let f = SelectionGrantTests.Fixture()
        let workspace = Workspace(preview:true)
        workspace.deviceID = UUID()
        let target = UUID()
        var catalog = try f.catalog()
        var packages = [ComponentJSON]()
        var bindings = [ComponentJSON]()
        var specs = [String:ComponentJSON]()
        for (name,entry,page) in [("flashcards","flashcards","flashcards"),
                                  ("dictionary","dictionary","panel"),("translator","translation","translate")] {
            func read(_ file:String) throws -> ComponentJSON {
                try JSONDecoder().decode(ComponentJSON.self, from:Data(contentsOf:root
                    .appending(path:"pkg-" + name + "/component/" + file + ".json")))
            }
            let unpacked = try UnpackedComponentFixture(at: root.appending(path: "pkg-" + name + "/component"))
            let manifest = unpacked.manifest
            let definition = try unpacked.connector(entry)
            let view = try read("views/" + page)
            let installation = name == "flashcards" ? f.package : UUID()
            let pageID = UUID().uuidString, connectorID = UUID().uuidString
            specs[pageID] = view
            let item = try #require(catalog.items("installations").first)
            packages.append(item.updating("id",.string(installation.uuidString)).updating("manifest",manifest)
                .updating("connectors",.object([entry:definition])))
            let operations = definition.items("operations").map { ComponentJSON.string($0.fieldID) }
            var connector = try #require(catalog.items("bindings").last)
            connector = connector.updating("id",.string(connectorID)).updating("entry",.string(entry))
                .updating("installation",.string(installation.uuidString)).updating("operations",.array(operations))
            if name != "flashcards" {
                connector = connector.updating("slots",nil).updating("resources",.array([.string("apple")]))
                    .updating("apple",.object(["profile":.string("apple." + entry),"device":.string(target.uuidString),
                        "revision":.number(2),"actions":.array(operations)]))
            } else {
                let spec = try #require(definition.items("datasets").first)
                let set = try #require(catalog.items("datasets").first)
                catalog = catalog.updating("datasets",.array([set.updating("definition",spec)]))
            }
            bindings.append(connector)
            bindings.append(f.page.updating("id",.string(pageID)).updating("connector",.string(connectorID))
                .updating("installation",.string(installation.uuidString)).updating("entry",.string(page)))
        }
        catalog = catalog.updating("installations",.array(packages)).updating("bindings",.array(bindings))
        let client = ComponentClient(area:f.area) { body in
            if body["action"] == .string("catalog") { return catalog }
            f.requests.append(body)
            if body["action"] == .string("page"), let spec = specs[body["binding"]?.stringValue ?? ""] {
                return .object(["page":spec])
            }
            guard body["operation"] == .string("lookup") else { throw ServerError.invalidResponse }
            return .object(["status":.string("ok"),"data":.object(["term":.string("apple"),
                "source":.string("system"),"found":.bool(true),"definition":.string("system-only"),"truncated":.bool(false)])])
        }
        await client.refresh()
        let context = SelectionContext(workspace:workspace,workspaceID:f.workspace,client:client,ask:{ _ in
            Issue.record("Unexpected attachment")
        },active:{ true })
        let field = SelectionTextView(usingTextLayoutManager:false)
        field.string = "head apple tail"
        field.setSelectedRange(NSRange(location:5,length:5))
        let menu = try #require(SelectionMenu(context:context,source:nil,present:{ _ in }).menu(nil,in:field))
        #expect(menu.items.compactMap { ($0 as? SelectionMenuItem)?.identifier?.rawValue } ==
            ["aides.selection.lookup","aides.selection.translate","aides.selection.ask","aides.selection.card"])
        #expect(f.requests.isEmpty)
        let excerpt = try #require(SelectionMenu.excerpt(field))
        for destination in [SelectionDestination.translator,.dictionary,.flashcards] {
            let grant = try #require(client.selectionTargets(destination).first)
            let lease = SelectionHandoff(client:client,source:nil,target:grant,connected:{ true })
            if destination == .dictionary {
                let (match,_) = try await lease.lookUp(excerpt)
                #expect(match.definition == "system-only")
                #expect(f.requests.last?["input"] == .object(["text":.string("apple")]))
            } else { try await lease.check() }
        }
        #expect(f.requests.filter { $0["action"] == .string("invoke") }.count == 1)
        #expect(f.requests.allSatisfy { $0["area"] == .string(f.area.uuidString) })
    }
}
