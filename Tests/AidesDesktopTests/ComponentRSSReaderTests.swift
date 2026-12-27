import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentRSSReaderTests {
    typealias JSON = ComponentJSON
    let source = "https://bulletin.test/feed.xml"
    let id = String(repeating:"a",count:64)
    let version = String(repeating:"b",count:64)
    var row: JSON {
        .object(["id":.string(id),"version":.string(version),"title":.string("Signals from the Pacific"),
            "summary":.string("A new research expedition sets out to study the ocean at night."),
            "link":.string("https://bulletin.test/pacific"),"date":.string("2026-12-15T08:45:00Z")])
    }
    var cache: JSON {
        .object(["source":.string(source),"items":.array([row,row.updating("id",.string(version))
            .updating("title",.string("Winter observing guide")).updating("date",.string(""))
            .updating("summary",.string("How to recognize the planet rising in the east."))
            .updating("link",.string("https://bulletin.test/winter"))]),
            "status":.string("ok"),"stale":.bool(false),"asOf":.string("2026-12-15T09:30:00Z")])
    }
    var marked: JSON {
        .object(["source":.string(source),"id":.string(id),"version":.number(3),"read":.bool(true),"favorite":.bool(true)])
    }
    var feed: JSON {
        .object(["source":.string(source),"id":.string(UUID().uuidString),"version":.number(2),
                 "group":.string("Science"),"retain":.bool(true)])
    }
    func list(_ rows:[JSON]) -> JSON {
        .object(["revision":.number(11),"total":.number(Double(rows.count)),"partial":.bool(false),"items":.array(rows)])
    }

    private func fixture(widget:Bool = false, enabled:Bool = true, actual:String? = nil,
                         language:String = "en", grouped:Bool = false) async throws -> (RSSReader,ComponentPage) {
        let area = UUID()
        let definition: JSON, page: ComponentPage
        if let actual {
            func read(_ path:String) throws -> JSON {
                try JSONDecoder().decode(JSON.self,from:Data(contentsOf:URL(fileURLWithPath:actual).appending(path:path)))
            }
            let unpacked = try UnpackedComponentFixture(at: URL(filePath: actual))
            let manifest = unpacked.manifest
            let entry = try #require(manifest.items(widget ? "widgets" : "views").first)
            let json = try widget ? unpacked.liveWidget(entry.fieldID) : read(entry.text("entry"))
            let tables = try ["en":read("locales/en.json"),"zh-Hans":read("locales/zh-Hans.json")]
            page = try ComponentPage(json,tables:tables,preferences:[language])
            definition = try unpacked.connector(#require(manifest.items("connectors").first?.fieldID))
            #expect(page.copy.message("ui.action.article") == (language == "en" ? "Read article" : "阅读文章"))
        } else {
            let reads = widget ? ["cached","marks"] : ["cached","marks","feeds"]
            let actions = widget ? [] : ["timeline","article","save-feed","save-mark","delete-feed","delete-mark"]
            let ops = (reads+actions).map { name -> JSON in
                var exec: JSON
                let effects: [String]
                if ["cached","timeline","article"].contains(name) {
                    exec = .object(["adapter":.string("host"),"version":.number(1),"profile":.object(["id":.string("rss")]),
                        "capability":.string("service"),"action":.string("read")])
                    effects = ["read","outbound"]
                } else {
                    let mode = name.contains("-") ? name.hasPrefix("save") ? "commit" : "delete" : "list"
                    exec = .object(["adapter":.string("storage"),"slot":.string("reading"),"action":.string(mode),
                        "collection":.string(name.contains("mark") ? "marks" : "feeds")])
                    effects = mode == "list" ? ["read"] : mode == "commit" ? ["create","update"] : ["delete"]
                }
                let preview = JSON.object(["properties":.object(["contentPreview":.object(["type":.string("object")])])])
                return .object(["id":.string(name),"effects":.array(effects.map(JSON.string)),"execution":exec,
                    "availability":.array([.string("widget"),.string("view")]),"output":name == "article" ? preview : .null])
            }
            definition = .object(["operations":.array(ops)])
            func refs(_ values:[String]) -> JSON {
                .array(values.map { .object(["id":.string($0),"operation":.string($0)]) })
            }
            page = try ComponentPage(.object(["title":.string("Feed"),"dataSources":refs(reads),"actions":refs(actions),
                "layout":.array([.object(["type":.string("text"),"text":.string("Feed")])])]))
        }
        let link = JSON.object(["area":.string(area.uuidString),"installation":.string("installed"),"kind":.string("connector"),
            "entry":.string("feed"),"id":.string("link"),"enabled":.bool(true),"version":.number(2),
            "resources":.array([.string(source)]),"operations":.array(definition.items("operations").map { .string($0.fieldID) }),
            "slots":.object(["reading":.object(["permissions":.array([.string("read"),.string("manage")])])])])
        let binding = JSON.object(["area":.string(area.uuidString),"installation":.string("installed"),"enabled":.bool(enabled),
            "kind":.string(widget ? "widget" : "view"),"id":.string("panel"),"connector":.string("link"),
            "entry":.string(widget ? "unread" : "reader"),"connectorVersion":.number(2),"version":.number(1)])
        let app = JSON.object(["id":.string("installed"),"connectors":.object(["feed":definition])])
        let other = "https://journal.test/feed"
        let next = link.updating("id",.string("link2")).updating("resources",.array([.string(other)]))
        let second = binding.updating("id",.string("panel2")).updating("connector",next["id"])
        let disabled = binding.updating("id",.string("off")).updating("enabled",.bool(false))
        let fork = binding.updating("id",.string("fork")).updating("installation",.string("foreign"))
        let rows = grouped ? [link,binding,next,second,disabled,fork] : [link,binding]
        var calls = [String]()
        let client = ComponentClient(area:area) { request in
            switch request["action"]?.stringValue {
            case "catalog":
                return .object(["revision":.number(5),"bindings":.array(rows),"installations":.array([app])])
            case "page":
                return .object(["page":page.content])
            case "invoke":
                #expect(request["operation"] == .string("feeds"))
                #expect(request["readOnly"] == .bool(true))
                let selected = request["binding"] == binding["id"] ? source : other
                #expect(request["input"]?["filter"]?["source"] == .string(selected))
                calls.append(selected)
                return .object(["status":.string("ok"),"data":list([feed.updating("source",.string(selected))])])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        if !widget && enabled {
            #expect(client.nativeContentAction(try #require(page.action("article")),page:binding))
        }
        let reader = try RSSReader(client:client,binding:binding,page:page)
        if grouped {
            #expect(calls.isEmpty)
            let index = try await RSSGroupIndex.load(client,from:binding)
            #expect(calls == [source,other])
            #expect(index.entries.map(\.group) == ["Science","Science"])
            let target = try #require(index.entries.last)
            #expect(target.binding == second)
            #expect(index.valid(target,in:client,from:binding))
            client.invalidate()
            #expect(!index.valid(target,in:client,from:binding))
        }
        return (reader,page)
    }

    private func load(_ reader:RSSReader) async throws -> RSSSnapshot {
        var names = [String]()
        let info = feed
        let snapshot = try await reader.load { operation, input in
            names.append(operation)
            if operation == "cached" {
                #expect(input == .object(["resource":.string(source)]))
                if reader.widget {
                    return cache.updating("items",.array(cache.items("items").map { $0.updating("summary",nil) }))
                }
                return cache
            }
            #expect(input["filter"]?["source"] == .string(source))
            if operation == "marks" {
                #expect(input.strings("ids") == [id,version])
                return list([marked])
            }
            #expect(input["revision"] == .number(11))
            return list([info])
        }
        #expect(names == (reader.widget ? ["cached","marks"] : ["cached","marks","feeds"]))
        #expect(snapshot.unread == 1)
        #expect(snapshot.filtered("observing",unread:true,favorites:false).first?.fieldID == version)
        #expect(snapshot.filtered("",unread:false,favorites:true) == [snapshot.rows[0]])
        return snapshot
    }

    @Test func explicitGroupBrowserReadsEachVisibleSourceWithItsOwnGrant() async throws {
        _ = try await fixture(grouped:true)
    }

    @Test func readsOnlySelectedRowsAndWritesWithBothVersions() async throws {
        let (reader,_) = try await fixture()
        let snapshot = try await load(reader)
        let open = try snapshot.input("article",selection:row)
        #expect(open == .object(["resource":.string(source),"id":.string(id),"version":.string(version)]))
        #expect(throws:(any Error).self) { try snapshot.input("article",selection:row.updating("version",.string("old"))) }
        let change = try snapshot.input("save-mark",selection:row.updating("toggle",.string("read")))
        #expect(change["revision"] == .number(11))
        #expect(change.items("records") == [marked.updating("read",.bool(false))])
        let insert = try snapshot.input("save-mark",selection:snapshot.rows[1].updating("toggle",.string("favorite")))
        #expect(insert.items("records").first?["version"] == nil)
        #expect(insert.items("records").first?["favorite"] == .bool(true))
        let group = try snapshot.input("save-feed",selection:.object(["group":.string("Field"),"retain":.bool(false)]))
        #expect(group.items("records").first?.fieldID == snapshot.feed?.fieldID)
        #expect(group.items("records").first?["version"] == .number(2))
        #expect(try snapshot.input("delete-feed",selection:.null)["id"] == snapshot.feed?["id"])
        #expect(try snapshot.input("delete-mark",selection:row)["version"] == .number(3))
        #expect(throws:(any Error).self) { try snapshot.input("delete-mark",selection:snapshot.rows[1]) }
    }

    @Test func noMixedSourcesPartialCountsOrImplicitWidgetReads() async throws {
        let (reader,_) = try await fixture(widget:true)
        let snapshot = try await load(reader)
        for action in ["article","timeline","save-feed","save-mark"] {
            #expect(throws:(any Error).self) { try snapshot.input(action,selection:row) }
        }
        #expect(throws:(any Error).self) { try RSSSnapshot(reader:reader,cache:cache) }
        let (view,_) = try await fixture()
        let missing = cache.updating("status",.string("unavailable")).updating("items",.array([])).updating("asOf",.string(""))
        #expect(try RSSSnapshot(reader:view,cache:missing).unread == nil)
        #expect(throws:(any Error).self) { try RSSSnapshot(reader:view,cache:cache.updating("source",.string("https://other.test/feed"))) }
        var fresh = try RSSSnapshot(reader:view,cache:cache)
        #expect(fresh.unread == nil)
        for bad in [list([marked,marked]),list([marked.updating("source",.string("other"))]),list([marked]).updating("partial",.bool(true))] {
            #expect(throws:(any Error).self) { try fresh.merge(bad,collection:"marks") }
        }
        try fresh.merge(list([marked]),collection:"marks")
        #expect(throws:(any Error).self) { try fresh.merge(list([feed]).updating("revision",.number(12)),collection:"feeds") }
        await #expect(throws:(any Error).self) { _ = try await fixture(enabled:false) }
    }

    #if DEBUG
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_RSS_PACKAGE"] != nil))
    func nativeComponentsAndPackageMessages() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["AIDES_RSS_PACKAGE"])
        let suite = "aides.rss.preview." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        try await DesktopLocalization.$shared.withValue(local) {
            for lang in ["en","zh-Hans"] {
                local.language = lang == "en" ? .english : .simplifiedChinese
                for widget in [false,true] {
                    let (reader,page) = try await fixture(widget:widget,actual:folder,language:lang)
                    let snapshot = try await load(reader)
                    var dispatched = [String]()
                    let content = RSSContent(page:page,snapshot:snapshot,result:nil,perform:{ action,row in
                        if (try? snapshot.input(action,selection:row)) != nil { dispatched.append(action) }
                    })
                    try await capture(content,name:widget ? "widget" : "reader",lang:lang,width:widget ? 270 : lang == "en" ? 510 : 342)
                    if !widget {
                        if ProcessInfo.processInfo.environment["AIDES_RSS_CAPTURE"] != nil {
                            #expect(dispatched == ["timeline","article","save-mark","save-mark"])
                        }
                        var draft = BindingDraft(existing:reader.connector)
                        draft.selectRSS(source)
                        let form = Form { RSSBindingPicker(draft:.constant(draft)) }.formStyle(.grouped).frame(height:315)
                        try await capture(form,name:"binding",lang:lang,width:470)
                        var output = JSON.object(["contentPreview":.object(["version":.number(1),"untrusted":.bool(true),
                            "blocked":.bool(true),"source":.string(source),"blocks":.array([.object(["text":.string(row.text("summary"))]),
                            .object(["link":.string(row.text("link"))])])])])
                        let item = try ComponentContentPreview(output:&output,epoch:UUID())
                        #expect(output["contentPreview"] == nil)
                        let sheet = ComponentContentSheet(item:item,label:page.title,isActive:{ true })
                        try await capture(sheet.frame(height:430),name:"article",lang:lang,width:455)
                    }
                }
            }
        }
    }

    private func capture(_ view:some View,name:String,lang:String,width:CGFloat) async throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_RSS_CAPTURE"] else { return }
        let folder = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let dark = lang != "en", type = DesktopTypography(ui:lang == "en" ? 14 : 18)
        let body = view.padding(16).frame(width:width,alignment:.leading)
            .background(Color(nsColor:.windowBackgroundColor)).tint(dark ? .orange : .blue)
            .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
            .font(type.uiFont(.body))
        let hosting = NSHostingView(rootView:body)
        let window = NSWindow(contentRect:NSRect(origin:.zero,size:hosting.fittingSize),
                              styleMask:[.titled],backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        window.alphaValue = 0
        window.orderBack(nil)
        try await Task.sleep(for:.milliseconds(120))
        hosting.layoutSubtreeIfNeeded()
        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
        hosting.cacheDisplay(in:hosting.bounds,to:image)
        let bytes = try #require(image.representation(using:.png,properties:[:]))
        try bytes.write(to:folder.appending(path:name+"-"+lang+".png"))
        if name == "reader" {
            // Synthetic events are scoped to this transparent, process-local
            // test window. Resolve actual controls for each typography, width and language.
            let app = AXUIElementCreateApplication(getpid())
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = hosting.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x:20, y:20)))
            for identifier in ["rss-refresh", "rss-open-" + id, "rss-read-" + id, "rss-favorite-" + id, "rss-query"] {
                var nodes = [hosting as AnyObject]
                var seen = Set<ObjectIdentifier>()
                var target: NSRect?
                while let node = nodes.popLast(), seen.count < 500 {
                    guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                    if node.accessibilityIdentifier?() == identifier,
                       let rect = node.accessibilityFrame?(), !rect.isEmpty {
                        target = rect
                        break
                    }
                    nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                let rect = try #require(target, "Missing RSS control \(identifier)")
                let point = window.convertPoint(fromScreen: NSPoint(x:rect.midX, y:rect.midY))
                for action in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with:action,location:point,modifierFlags:[],
                        timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                        context:nil,eventNumber:1,clickCount:1,pressure:1))
                    window.sendEvent(event)
                }
                try await Task.sleep(for:.milliseconds(30))
            }
            let editor = try #require(window.firstResponder as? NSTextView)
            #expect(editor.window === window)
            for (letter,code) in zip("winter",[UInt16(13),34,45,17,14,15]) {
                let event = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],
                    timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                    context:nil,characters:String(letter),charactersIgnoringModifiers:String(letter),
                    isARepeat:false,keyCode:code))
                editor.keyDown(with:event)
            }
            try await Task.sleep(for:.milliseconds(80))
            #expect(editor.string == "winter")
            hosting.layoutSubtreeIfNeeded()
            let search = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
            hosting.cacheDisplay(in:hosting.bounds,to:search)
            let filtered = try #require(search.representation(using:.png,properties:[:]))
            try filtered.write(to:folder.appending(path:"search-"+lang+".png"))
        }
    }
    #endif
}
