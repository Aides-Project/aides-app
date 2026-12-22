import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ComponentFilePreviewTests {
    private func metadata(_ body:ComponentJSON) -> ComponentJSON {
        .object(["name":.string("Sample.csv"),"size":.number(90),"kind":.string("external"),"preview":body])
    }

    private var table: ComponentJSON {
        .object(["type":.string("table"),"rows":.array([
            .array([.string("SKU"),.string("产品"),.string("Quantity")]),
            .array([.string("001"),.string("签字笔"),.string("24")]),
            .array([.string("002"),.string("笔记本"),.string("12")])
        ])])
    }

    @Test func liveCatalogAndExplicitSelectionRequired() async throws {
        let area = UUID()
        let fixture = #"""
        {"revision":1,"installations":[{"id":"one","connectors":{"source":{"operations":[
            {"id":"show","execution":{"adapter":"host","capability":"file","action":"preview","version":1}},
            {"id":"fake","execution":{"adapter":"host","capability":"service","action":"read","version":1}}
        ]}}}],"bindings":[
          {"id":"page","kind":"view","entry":"panel","enabled":true,"area":"\#(area.uuidString)","connector":"c","connectorVersion":1,"installation":"one"},
          {"id":"c","kind":"connector","entry":"source","enabled":true,"area":"\#(area.uuidString)","version":1,"installation":"one","operations":["show","fake"]}
        ]}
        """#
        let catalog = try JSONDecoder().decode(ComponentJSON.self,from:Data(fixture.utf8))
        let client = ComponentClient(area:area) { _ in catalog }
        await client.refresh()
        let page = try #require(client.pages("view").first)
        let action = ComponentJSON.object(["operation":.string("show"),"input":.object(["handle":.string("$state.chosen")])])
        #expect(client.nativeFileAction(action,page:page) == "preview")
        #expect(client.nativeFileAction(action.updating("operation",.string("fake")),page:page) == nil)
        #expect(client.nativeFileAction(action,page:page.updating("installation",.string("two"))) == nil)
        let node = ComponentJSON.object(["type":.string("picker"),"source":.string("files"),
            "fields":.array([.string("handle"),.string("name")])])
        let definition = try ComponentPage(.object(["title":.string("Files"),
            "layout":.array([.object(["type":.string("text"),"text":.string("Select")])])]))
        let token = String(repeating:"a",count:64)
        let listing = ComponentJSON.object(["items":.array([.object(["handle":.string(token),"name":.string("Report")])])])
        let options = PageField.options(node,page:definition,data:["files":listing],documents:[])
        #expect(options.first?.1 == "Report")
        #expect(PageField.valid(node,value:.string(token),choices:options.map(\.0)))
        #expect(!PageField.valid(node,value:.string(token),choices:[]))
        let args = try ComponentPage.parameters(action,state:.object(["chosen":.string(token)]),row:.null)
        #expect(args["handle"] == .string(token))
        client.invalidate()
        #expect(client.nativeFileAction(action,page:page) == nil)
    }

    @Test func stagedResultIsOneObjectNotAStringOrNestedExpression() throws {
        let staged = ComponentJSON.object(["handle":.string(String(repeating:"a",count:64)),
                                           "kind":.string("staged"),"name":.string("Report.pdf")])
        var form = ComponentActionForm()
        let action = ComponentJSON.object(["id":.string("show"),"input":.object(["handle":.string("$result.file")])])
        form.result = .object(["file":staged])
        let nested = action.updating("input",.object(["handle":.string("$result.file.handle")]))
        #expect(!ComponentActionForm.ready(nested,result:form.result))
        #expect(try form.begin(action,row:.null,data:[:]) == .object(["handle":staged]))
        #expect(form.result == nil)
        #expect(throws:ComponentPage.Invalid.self) { try form.begin(action,row:.null,data:[:]) }
    }

    @Test func rejectsUntrustedProjectionAndUnsafeTransfer() throws {
        let pixel = ComponentJSON.object(["type":.string("bitmap"),"rgbx":.string("/////w=="),
            "width":.number(1),"height":.number(1),"page":.number(1),"pages":.number(1)])
        let item = try ComponentFilePreview(metadata(pixel),action:"preview",epoch:UUID())
        guard case let .thumbnail(image,_,_) = item.content else { Issue.record(); return }
        #expect(image.width == 1 && image.height == 1)
        for value in [pixel.updating("width",.number(289)),pixel.updating("height",.number(2)),
                      pixel.updating("page",.number(2)),pixel.updating("rgbx",.string("https://invalid.example")),
                      table.updating("rows",.array([.string("not cells")])),
                      table.updating("rows",.array(Array(repeating:.array([.string("value")]),count:101))),
                      .object(["type":.string("text"),"text":.string("abc\u{202e}")])] {
            #expect(throws:ServerError.self) { try ComponentFilePreview(metadata(value),action:"preview",epoch:UUID()) }
        }
        let token = ComponentJSON.string(String(repeating:"a",count:64))
        let transfer = metadata(table).updating("preview",nil).updating("transfer",token).updating("digest",token)
        _ = try ComponentFilePreview(transfer,action:"read",epoch:UUID())
        for value in [transfer.updating("size",.number(4_194_305)),transfer.updating("name",.string("bad.pdf")),
                      transfer.updating("preview",table)] {
            #expect(throws:ServerError.self) { try ComponentFilePreview(value,action:"read",epoch:UUID()) }
        }
    }

    @Test func boundedTextOnlyAfterCompleteTransfer() async throws {
        let buffer = ComponentPreviewBuffer()
        var bytes = Data(repeating:65,count:ComponentFilePreview.textLimit-1)
        bytes.append(contentsOf:"中文".utf8)
        bytes.append(Data(repeating:66,count:400_000))
        let data = bytes
        let metadata = ComponentJSON.object(["size":.number(Double(data.count)),
            "transfer":.string(String(repeating:"a",count:64)),"digest":.string(LocalImport.digest(data))])
        try await ServerClient.receiveComponentFile(metadata,limit:ComponentFilePreview.transferLimit,
            fetch:{ query,count in
                let start = try #require(query["offset"]?.intValue)
                return data.subdata(in:start..<(start+count))
            },consume:{ try await buffer.consume($0) },progress:{ _,_ in })
        #expect(try await buffer.finish(expected:data.count) == String(repeating:"A",count:ComponentFilePreview.textLimit-1))
        try await buffer.consume(Data([0]))
        await #expect(throws:ServerError.self) { try await buffer.finish(expected:1) }
        try await buffer.consume(Data([65]))
        await #expect(throws:ServerError.self) { try await buffer.finish(expected:2) }
        #expect(try await buffer.finish(expected:0) == "")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FILE_PREVIEW_EVIDENCE"] != nil))
    func nativePreviewEvidence() throws {
        let directory = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_FILE_PREVIEW_EVIDENCE"]))
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let suite = "aides.preview." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        try DesktopLocalization.$shared.withValue(local) {
            for dark in [false,true] {
                local.language = dark ? .simplifiedChinese : .english
                let width:CGFloat = dark ? 366 : 490
                let preview = try ComponentFilePreview(metadata(table),action:"preview",epoch:UUID())
                let content = ComponentFilePreviewSheet(item:preview,host:"Studio · " + L10n.text("Workspace host"),active:true,server:nil)
                let view = NSHostingView(rootView:content.frame(width:width,height:340)
                    .background(Color(nsColor:.windowBackgroundColor))
                    .environment(\.desktopTypography,DesktopTypography(ui:dark ? 18 : 13))
                    .environment(\.colorScheme,dark ? .dark : .light))
                let window = NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:340),
                    styleMask:.borderless,backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                view.cacheDisplay(in:view.bounds,to:image)
                let data = try #require(image.representation(using:.png,properties:[:]))
                try data.write(to:directory.appending(path:dark ? "zh-narrow-dark.png" : "en-light.png"))
                window.close()
            }
        }
    }
}
