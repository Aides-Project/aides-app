import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ComponentContentPreviewTests {
    private var bitmap: ComponentJSON {
        .object(["type":.string("bitmap"),"page":.number(1),"pages":.number(1),"width":.number(1),
                 "height":.number(1),"rgbx":.string("/////w==")])
    }

    private func projection(_ rows: [ComponentJSON]) -> ComponentJSON {
        .object(["version":.number(1),"untrusted":.bool(true),"source":.string("news.example · 17"),
                 "blocked":.bool(true),"blocks":.array(rows)])
    }

    private func output(_ projection: ComponentJSON) -> ComponentJSON {
        .object(["title":.string("Collection"),"contentPreview":projection])
    }

    @Test func nativeProjectionIsConsumedAndRechecked() throws {
        let rows: [ComponentJSON] = [.object(["text":.string("Read me")]),.object(["item":.string("List")]),
            .object(["link":.string("https://news.example/page")]),.object(["image":bitmap])]
        var value = output(projection(rows))
        let epoch = UUID()
        let reading = try ComponentContentPreview(output:&value,epoch:epoch)
        #expect(reading.blocks.count == 4)
        #expect(reading.epoch == epoch)
        #expect(value == .object(["title":.string("Collection")]))
        let steal = ComponentJSON.object(["input":.object(["body":.string("$result.contentPreview")])])
        #expect(!ComponentActionForm.ready(steal,result:value))
        let malformed: [ComponentJSON] = [
            .object(["html":.string("<script>")]),.object(["text":.string("A\u{202e}B")]),
            .object(["item":.string("A"),"action":.string("transfer")]),
            .object(["image":bitmap.updating("width",.number(513))]),
            .object(["image":bitmap.updating("rgbx",.string("https://track.example"))]),
            .object(["link":.string("https://good.example@evil.example/")]),.object(["link":.string("aides://send")])
        ]
        for rejected in malformed.map({ projection([$0]) }) + [projection(rows).updating("untrusted",.bool(false)),
            projection(rows).updating("version",.number(2)), projection(rows).updating("source",.string("bad\norigin")),
            projection(Array(repeating:rows[0],count:513)),projection(Array(repeating:rows[3],count:9))] {
            var data = output(rejected)
            #expect(throws:ServerError.self) { try ComponentContentPreview(output:&data,epoch:epoch) }
            #expect(data["contentPreview"] == nil)
        }
    }

    @Test func separateConfirmationIsBoundToTheExactLink() throws {
        var opened = [URL]()
        func simulate(_ url: URL) -> Bool { opened.append(url); return true }
        let url = try #require(ComponentDestination("https://real.example/post?q=1"))
        let changed = try #require(ComponentDestination("https://real.example/post?q=2"))
        var review = ContentLinkReview()
        func confirm(_ destination: ComponentDestination, active: Bool) -> Bool {
            review.confirm(destination,active:active,open:simulate)
        }
        #expect(!confirm(url,active:true))
        review.select(url)
        #expect(review.pending?.domain == "real.example")
        review.cancel()
        #expect(!confirm(url,active:true))
        review.select(url)
        #expect(!confirm(changed,active:true))
        review.select(url)
        #expect(!confirm(url,active:false))
        #expect(opened.isEmpty)
        review.select(url)
        #expect(confirm(url,active:true))
        #expect(!confirm(url,active:true))
        #expect(opened == [url.url])
    }

    @Test func onlyAuthorizedHostReadOrRenderMayPresentContent() async throws {
        let area = UUID()
        let fixture = #"""
        {"revision":1,"installations":[{"id":"one","connectors":{"source":{"operations":[
            {"id":"read","execution":{"adapter":"host","capability":"service","action":"read","version":1},"output":{"properties":{"contentPreview":{"type":"object"}}}},
            {"id":"render","execution":{"adapter":"host","capability":"content","action":"render","version":1},"output":{"properties":{"contentPreview":{"type":"object"}}}},
            {"id":"write","execution":{"adapter":"host","capability":"service","action":"send","version":1},"output":{"properties":{"contentPreview":{"type":"object"}}}},
            {"id":"other","execution":{"adapter":"host","capability":"service","action":"read","version":1}}
        ]}}}],"bindings":[
          {"id":"page","kind":"view","entry":"panel","enabled":true,"area":"\#(area.uuidString)","connector":"c","connectorVersion":1,"installation":"one"},
          {"id":"c","kind":"connector","entry":"source","enabled":true,"area":"\#(area.uuidString)","version":1,"installation":"one","operations":["read","render","write","other"]}
        ]}
        """#
        let catalog = try JSONDecoder().decode(ComponentJSON.self,from:Data(fixture.utf8))
        let client = ComponentClient(area:area) { _ in catalog }
        await client.refresh()
        let page = try #require(client.pages("view").first)
        func allowed(_ name: String) -> Bool { client.nativeContentAction(.object(["operation":.string(name)]),page:page) }
        #expect(allowed("read") && allowed("render"))
        #expect(!allowed("write") && !allowed("other"))
        client.invalidate()
        #expect(!allowed("read"))
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CONTENT_EVIDENCE"] != nil))
    func nativeContentEvidence() throws {
        let directory = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_CONTENT_EVIDENCE"]))
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let suite = "aides.reading." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        try DesktopLocalization.$shared.withValue(local) {
            for dark in [false,true] {
                local.language = dark ? .simplifiedChinese : .english
                let width:CGFloat = dark ? 348 : 500
                let height:CGFloat = 390
                var data = output(projection([
                    .object(["text":.string(dark ? "读书小组本周见面。" : "This week’s reading group meets on Saturday.")]),
                    .object(["item":.string(dark ? "时间为下午三点" : "Starts at 3 pm")]),
                    .object(["item":.string(dark ? "地点为社区图书馆" : "At the public library")]),
                    .object(["link":.string("https://news.example/reading-group")])]))
                let preview = try ComponentContentPreview(output:&data,epoch:UUID())
                let content = ComponentContentSheet(item:preview,label:dark ? "阅读 · 工作区" : "Reading · Workspace") { true }
                let name = dark ? "zh-narrow-dark" : "en-light"
                let target = try #require(ComponentDestination("https://news.example/reading-group"))
                let confirm = VStack(alignment:.leading,spacing:12) { content.confirmation(target) }.padding(20).desktopUIFont(.body)
                for (screen,suffix) in [(AnyView(content),""),(AnyView(confirm),"-confirm")] {
                    let view = NSHostingView(rootView:screen.frame(width:width,height:height)
                        .background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography,DesktopTypography(ui:dark ? 18 : 13,content:dark ? 22 : 16))
                        .environment(\.colorScheme,dark ? .dark : .light))
                    let window = NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:height),
                        styleMask:.borderless,backing:.buffered,defer:false)
                    window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                    view.cacheDisplay(in:view.bounds,to:image)
                    let bytes = try #require(image.representation(using:.png,properties:[:]))
                    try bytes.write(to:directory.appending(path:name+suffix+".png"))
                    window.close()
                }
            }
        }
    }
    #endif
}
