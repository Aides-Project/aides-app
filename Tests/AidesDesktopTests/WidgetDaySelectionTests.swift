import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetDaySelectionTests {
    typealias JSON = ComponentJSON
    private let area = UUID()
    private let row = JSON.object(["id":.string("walk"),"dayKey":.string("walk.2026-03-09"),
                                   "date":.string("2026-03-09"),"remaining":.number(2)])
    private var connector: JSON {
        .object(["id":.string("link"),"kind":.string("connector"),"entry":.string("habits"),
                 "area":.string(area.uuidString),"installation":.string("install"),"enabled":.bool(true),"version":.number(3)])
    }
    private var view: JSON {
        connector.updating("kind",.string("view")).updating("id",.string("view1"))
            .updating("connector",connector["id"]).updating("connectorVersion",connector["version"])
    }
    private var widget: JSON {
        view.updating("kind",.string("widget")).updating("id",.string("widget1")).updating("entry",.string("remaining"))
    }
    private func page(_ id: String) -> JSON {
        let op = id == "remaining" ? id : "overview"
        return .object(["title":.string("Demo"),"target":.string("habits"),"layout":.array([
            .object(["type":.string("list"),"source":.string(id),"fields":.array([.string("title")])])]),
            "dataSources":.array([.object(["id":.string(id),"operation":.string(op),
                                          "input":.object(["section":.string(id)])])])])
    }

    private func client(_ bindings:[JSON], allowed:Bool = true, enabled:Bool = true) async -> ComponentClient {
        let client = ComponentClient(area:area) { payload in
            if payload["action"] == .string("catalog") {
                return .object(["revision":.number(1),"bindings":.array(bindings),"areaEnabled":.bool(enabled),
                    "installations":.array([.object(["id":.string("install")])])])
            }
            #expect(payload["action"] == .string("page"))
            #expect(payload["binding"] == widget["id"] && payload["area"] == widget["area"])
            #expect(payload["version"] == widget["version"] && payload["input"] == nil)
            guard allowed else { throw CancellationError() }
            return .object(["page":page("remaining")])
        }
        await client.refresh()
        return client
    }

    private func open(_ client:ComponentClient, rows:[JSON]? = nil) async throws -> WidgetDaySelection? {
        try await WidgetDaySelection.open(row,in:.object(["items":.array(rows ?? [row])]),
                                         widget:widget,target:"habits",client:client)
    }

    @Test func uniqueSameDayOnFreshReadOrNoSelection() async throws {
        let client = await client([connector,widget,view])
        let selected = try #require(try await open(client))
        let page = try ComponentPage(page("today"))
        #expect(selected.view == view)
        let record = row.updating("state",.string("active"))
        func matches(_ items:[JSON], partial:Bool = false, revision:Int = 12, failures:[String] = []) -> Bool {
            let batch = PageReadBatch(data:[
                "today":.object(["revision":.number(12),"items":.array(items),"partial":.bool(partial)]),
                "plans":.object(["revision":.number(Double(revision)),"items":.array([record])])],failures:failures)
            return selected.matches(batch,page:page,client:client)
        }
        let other = record.updating("id",.string("run")).updating("dayKey",.string("run.2026-03-09"))
        #expect(matches([other,record.updating("remaining",.number(1))]))
        #expect(matches(Array(repeating:other,count:49) + [record]))
        #expect(!matches(Array(repeating:other,count:500) + [record]))
        #expect(!matches([record],revision:13))
        #expect(!matches([record],partial:true))
        #expect(!matches([record],failures:["Conflict"]))
        #expect(!matches([record,record]))
        #expect(!matches([]))
        #expect(!matches([record.updating("state",.string("paused"))]))
        #expect(!matches([record.updating("remaining",.number(0))]))
        #expect(!matches([record.updating("date",.string("2026-03-10")).updating("dayKey",.string("walk.2026-03-10"))]))
        #expect(!matches([record.updating("dayKey",.string("other.2026-03-09"))]))
        #expect(try await open(client,rows:[row,row]) == nil)
        client.invalidate()
        await client.refresh()
        #expect(!matches([record]))
    }

    @Test func pinnedWidgetAndUniqueAuthorizedDestinationRequired() async throws {
        for destination in [view.updating("area",.string(UUID().uuidString)),view.updating("installation",.string("fork")),
                            view.updating("connector",.string("different")),view.updating("connectorVersion",.number(4)),
                            view.updating("enabled",.bool(false)),view.updating("projects",.array([.string("only")]))] {
            let client = await client([connector,widget,destination])
            #expect(try await open(client) == nil)
        }
        let ambiguous = await client([connector,widget,view,view.updating("id",.string("view2"))])
        #expect(try await open(ambiguous) == nil)
        let disabled = await client([connector,widget,view],enabled:false)
        #expect(try await open(disabled) == nil)
        let hidden = await client([connector,widget.updating("widgetLayout",.object(["hidden":.bool(true)])),view])
        #expect(try await open(hidden) == nil)
        let denied = await client([connector,widget,view],allowed:false)
        await #expect(throws:CancellationError.self) { try await open(denied) }
        #expect(!WidgetDaySelection.supports(page("other")))
        #expect(!WidgetDaySelection.supports(page("remaining").updating("actions",.array([.object([:])]))))
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension WidgetDaySelectionTests {
    private final class PreviewWindow: NSPanel {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }
    }

    private func button(in window: NSWindow, matching predicate: (AnyObject) -> Bool) async throws -> AnyObject? {
        let root = try #require(window.contentView)
        for _ in 0..<10 {
            root.layoutSubtreeIfNeeded()
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = root.accessibilityHitTest(window.convertPoint(toScreen: .zero))
            try await Task.sleep(for: .milliseconds(60))
            var pending = [root as AnyObject]
            var seen = Set<ObjectIdentifier>()
            while let item = pending.popLast(), seen.count < 500 {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityRole?() == .button, item.isAccessibilityEnabled?() != false,
                   item.accessibilityFrame?().isEmpty == false, predicate(item) { return item }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
        }
        return nil
    }

    /// Use only the opted-in package's preview fixture. No installed workspace,
    /// global input events, network transport or notification centre is involved.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HABITS_FIXTURE"] != nil))
    func mountedWidgetOpensFreshPage() async throws {
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_HABITS_FIXTURE"])
        func read(_ name: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self,from:Data(contentsOf:URL(fileURLWithPath:root).appending(path:name)))
        }
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: root).appending(path: "component"))
        let manifest = unpacked.manifest
        let tables = try ["en":read("component/locales/en.json"),"zh-Hans":read("component/locales/zh-Hans.json")]
        let package = JSON.object(["id":.string("install"),"manifest":manifest,"locales":.object(tables)])
        let card = try unpacked.liveWidget("remaining")
        let detail = try read("component/views/habits.json")
        let fixture = try read("test/fixtures/preview.json")
        let today = try #require(fixture["today"]?.items("items").first)
        let other = (0..<47).map { index in
            today.updating("id",.string("other-\(index)")).updating("title",.string("Other \(index)"))
        }
        let remaining = try #require(fixture["remaining"]?.items("items").first)
        let run = remaining.updating("id",.string("run")).updating("dayKey",.string("run." + remaining.text("date")))
            .updating("title",.string("Run"))
        let details = fixture.updating("today",fixture["today"]?.updating("items",.array(other + [today])))
        let catalog = JSON.object(["revision":.number(1),"bindings":.array([connector,view,widget]),
                                   "installations":.array([package])])
        for (tag, multiple) in [("en", false), ("zh-Hans", false), ("en", true), ("zh-Hans", true)] {
            let defaults = UserDefaults.standard
            let original = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            defer { defaults.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
            var arguments = original
            arguments["aides.language"] = (tag == "en" ? AppLanguage.english : .simplifiedChinese).rawValue
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            let data = multiple ? details.updating("remaining",fixture["remaining"]?.updating("items",.array([run, remaining]))) : details
            var reads = [String]()
            let client = ComponentClient(area:area) { payload in
                if payload["action"] == .string("catalog") { return catalog }
                if payload["action"] == .string("page") {
                    reads.append(payload["binding"]?.stringValue ?? "")
                    return .object(["page":payload["binding"] == widget["id"] ? card : detail])
                }
                try #require(payload["action"] == .string("invoke") && payload["readOnly"] == .bool(true))
                let key = try #require(payload["source"]?.stringValue)
                reads.append(key)
                return .object(["status":.string("ok"),"data":try #require(data[key])])
            }
            client.componentPreferences = [tag]
            await client.refresh()
            let workspace = Workspace(preview:true)
            var selection: WidgetDaySelection?
            var opened = [String]()
            let binding = Binding<WidgetDaySelection?>(get:{selection},set:{selection = $0})
            let dark = tag != "en"
            let type = DesktopTypography(ui:dark ? 18 : 14)
            let rect = NSRect(x:0,y:0,width:390,height:480)
            let window = PreviewWindow(contentRect:rect,styleMask:[.titled,.nonactivatingPanel],backing:.buffered,defer:false)
            window.ignoresMouseEvents = true
            window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.alphaValue = 0
            func mount(_ item:JSON) async throws {
                let screen = ScrollViewReader { proxy in
                    ScrollView {
                        ComponentPanel(workspace:workspace,client:client,binding:item,alias:"",label:"Synthetic",inbox:nil,
                            scroll:proxy,navigate:{ opened.append($0); return true },daySelection:binding).padding(16)
                    }
                }.frame(width:rect.width,height:rect.height)
                    .background(Color(nsColor:.windowBackgroundColor))
                    .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
                    .font(type.uiFont(.body))
                let hosting = NSHostingView(rootView:screen)
                window.contentView = hosting
                window.orderBack(nil)
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(600))
                hosting.layoutSubtreeIfNeeded()
                if let output = ProcessInfo.processInfo.environment["AIDES_HABITS_SCREENS"] {
                    let image = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
                    hosting.cacheDisplay(in:hosting.bounds,to:image)
                    let png = try #require(image.representation(using:.png,properties:[:]))
                    let name = item.fieldID + "-" + tag + (multiple ? "-multiple" : "")
                    try png.write(to:URL(fileURLWithPath:output).appending(path:name+".png"))
                }
            }
            try await mount(widget)
            try #require(reads == ["widget1","remaining"])
            let found = try await button(in: window) { $0.accessibilityIdentifier?() == "widget-open-record" }
            let trigger = try #require(found)
            #expect(trigger.accessibilityLabel?() == (tag == "en" ? "Open record" : "打开记录"))
            try #require(trigger.accessibilityPerformPress?() == true)
            if multiple {
                try await Task.sleep(for:.milliseconds(100))
                let menu = try #require(window.childWindows?.compactMap { $0 as? DesktopActionMenuPanel }.first)
                let option = try await button(in: menu) { $0.accessibilityLabel?()?.hasPrefix(remaining.text("title")) == true }
                let choice = try #require(option)
                #expect(reads == ["widget1","remaining"] && opened.isEmpty && selection == nil)
                try #require(choice.accessibilityPerformPress?() == true)
            }
            for _ in 0..<20 where selection == nil { try await Task.sleep(for:.milliseconds(50)) }
            #expect(window.childWindows?.contains { $0 is DesktopActionMenuPanel } != true)
            #expect(reads == ["widget1","remaining","widget1"])
            #expect(selection?.id == remaining.fieldID && selection?.view == view)
            try #require(opened == ["habits"] && selection?.dayKey == today.text("dayKey"))
            try await mount(view)
            #expect(selection == nil)
            // A matching fresh read expands the requested record beyond the
            // initial viewport. Verify its action is exposed, never invoke it.
            let check = try #require(tables[tag]?["check"]?.stringValue)
            let recordAction = try await button(in: window) { $0.accessibilityLabel?() == check }
            #expect(recordAction != nil)
            #expect(reads == ["widget1","remaining","widget1","view1","today","plans","calendar","notices"])
        }
    }
}
#endif
