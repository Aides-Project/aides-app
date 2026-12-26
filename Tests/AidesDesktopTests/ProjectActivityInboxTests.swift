import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectActivityInboxTests {
    @MainActor
    final class Fixture {
        typealias JSON = ComponentJSON
        let area = UUID(), project = UUID(), sibling = UUID(), page = UUID(), connector = UUID()
        let workspace = UUID(), key = UUID()
        let laptop = PairedDevice(name:"Laptop"), desktop = PairedDevice(name:"Desktop")
        var origin: UUID { laptop.id }
        var target: UUID { desktop.id }
        let proof = String(repeating:"b", count:64)
        var status = "waiting"
        var requests: [ComponentClient.Payload] = []
        var modern = true
        var enabled = true
        var scope: JSON { .string(project.uuidString) }
        lazy var client = ComponentClient(area:area, project:project) { [unowned self] fields in
            try self.reply(fields)
        }

        var catalog: JSON {
            let common: [String:JSON] = ["area":.string(area.uuidString),"installation":.string("fixture"),
                "version":.number(1),"enabled":.bool(enabled),"projects":.array([scope,.string(sibling.uuidString)])]
            let source = JSON.object(common).updating("kind",.string("connector")).updating("id",.string(connector.uuidString))
            let view = JSON.object(common).updating("kind",.string("view")).updating("id",.string(page.uuidString))
                .updating("connector",.string(connector.uuidString)).updating("connectorVersion",.number(1))
                .updating("name",.string("Meetings"))
            return .object(["projectActivity":.bool(modern),"activity":.bool(true),"revision":.number(enabled ? 1 : 2),
                "workspaceID":.string(workspace.uuidString),"bindings":.array([view,source]),"installations":.array([])])
        }

        func reply(_ fields: ComponentClient.Payload) throws -> JSON {
            requests.append(fields)
            #expect(fields["area"] == .string(area.uuidString))
            #expect(fields["project"] == scope)
            let item: JSON = .object(["id":.string(key.uuidString),"area":.string(area.uuidString),"project":scope,
                "binding":.string(page.uuidString),"version":.number(1),"operation":.string("create"),
                "status":.string(status),"summary":.string("create"),"originDevice":.string(origin.uuidString),
                "executionDevice":.string(target.uuidString),"needsReview":.bool(true),
                "expires":.number(Date.now.addingTimeInterval(250).timeIntervalSince1970.rounded())])
            switch fields["action"] {
            case .string("catalog"): return catalog
            case .string("activity"):
                let invalid = [item.updating("project",nil),item.updating("project",.string(sibling.uuidString)),
                               item.updating("version",.number(2))].map { $0.updating("id",.string(UUID().uuidString)) }
                let entries = [item] + invalid
                return .object(["items":.array(status == "waiting" ? entries : []),
                                "recent":.array(status == "waiting" ? [] : entries)])
            case .string("approve"):
                #expect(fields["workspaceID"] == .string(workspace.uuidString))
                #expect(fields["approval"] == item["id"] && fields["binding"] == item["binding"])
                #expect(fields["version"] == item["version"] && fields["input"] == nil && fields["pickup"] == nil)
                if fields["inspect"] == .bool(true) {
                    #expect(fields["allow"] == nil && fields["reviewDigest"] == nil)
                    let detail: JSON = .object(["operation":.string("create"),"target":.string("Calendar"),
                        "effects":.array([.string("create")]),"account":.string(""),"arguments":.string("{}")])
                    return item.updating("review",detail).updating("reviewDigest",.string(proof))
                        .updating("summary",.string("create\ncreate\nCalendar\n\n\n{}"))
                }
                #expect(fields["reviewDigest"] == .string(proof))
                status = fields["allow"] == .bool(true) ? "ok" : "denied"
                return .object(["status":.string(status)])
            default: throw ServerError.invalidResponse
            }
        }

        func open() async -> ComponentReceiptInbox {
            await client.refresh()
            let inbox = ComponentReceiptInbox(client:client)
            await inbox.reload()
            return inbox
        }
    }

    @Test(arguments: [false,true])
    func projectReviewIsBoundToScopeAndInspection(_ allow:Bool) async throws {
        let host = Fixture()
        let inbox = await host.open()
        #expect(inbox.items.count == 1 && inbox.history.isEmpty)
        let row = try #require(inbox.items.first)
        #expect(row.needsReview && row.detail == nil)
        await inbox.decide(row,allow:allow)
        #expect(host.requests.count == 2)
        await inbox.inspect(row)
        let review = try #require(inbox.reviewing)
        await inbox.decide(row,allow:allow,review:review)
        #expect(inbox.items.isEmpty && inbox.history.count == 1)
        #expect(host.requests.filter { $0["allow"] != nil }.count == 1)
        let outcome = await host.client.confirmedStatus(of:.string(host.key.uuidString),for:row.binding)
        #expect(outcome == (allow ? "ok" : "denied"))
    }

    @Test func olderServerAndRevocationCannotFallBackToArea() async throws {
        let legacy = Fixture()
        legacy.modern = false
        let unavailable = await legacy.open()
        #expect(unavailable.message != nil && legacy.requests.count == 1)
        let host = Fixture()
        let inbox = await host.open()
        let row = try #require(inbox.items.first)
        await inbox.inspect(row)
        let review = try #require(inbox.reviewing)
        host.enabled = false
        await host.client.refresh(force:true)
        #expect(inbox.reviewing == nil && inbox.items.isEmpty)
        await inbox.decide(row,allow:true,review:review)
        #expect(host.requests.allSatisfy { $0["allow"] == nil })
    }

    @Test func projectAndAreaTasksOpenOnlyInTheirOwnFeed() {
        let workspace = Workspace(preview:true)
        let area = UUID(), project = Project(name:"Twin",areaID:area), sibling = Project(name:"Twin",areaID:area)
        workspace.state.projects = [project,sibling]
        workspace.state.chats = [nil,project.id,sibling.id].map { Chat(title:"Same",role:.task,projectID:$0,areaID:area) }
        workspace.state.tasks = workspace.state.chats.map {
            var task = RunSummary(title:"Same",chatID:$0.id)
            task.status = .waiting
            return task
        }
        let feed = AreaRunFeed(workspace:workspace,area:area,project:project.id)
        #expect(feed.pending == 1 && feed.rows.first?.chat.id == workspace.state.chats[1].id)
        let areaFeed = AreaRunFeed(workspace:workspace,area:area)
        #expect(areaFeed.pending == 1 && areaFeed.rows.first?.chat.id == workspace.state.chats[0].id)
        workspace.state.projects[0].areaID = UUID()
        #expect(AreaRunFeed(workspace:workspace,area:area,project:project.id).rows.isEmpty)
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension ProjectActivityInboxTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PROJECT_ACTIVITY_PREVIEWS"] != nil))
    func reviewFromProjectActivityWindow() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_PROJECT_ACTIVITY_PREVIEWS"])
        let folder = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let suite = "test.project.activity." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let language = DesktopLocalization(preferences:defaults)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(language) {
            for dark in [false,true] {
                language.language = dark ? .simplifiedChinese : .english
                let fixture = Fixture()
                let inbox = await fixture.open()
                let workspace = Workspace(preview:true)
                workspace.state = AppState()
                workspace.state.projects = [Project(name:"Planning",areaID:fixture.area,id:fixture.project)]
                workspace.state.devices = [fixture.laptop,fixture.desktop]
                let feed = AreaRunFeed(workspace:workspace,area:fixture.area,project:fixture.project)
                let root = ComponentReceipts(workspace:workspace,inbox:inbox,feed:feed) { _ in
                    Issue.record("Unexpected chat navigation")
                }
                .padding(20).frame(width:dark ? 480 : 650,height:510)
                .background(Color(nsColor:.windowBackgroundColor))
                .environment(\.desktopTypography, DesktopTypography(ui:dark ? 17 : 14))
                .environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView:root)
                let window = NSWindow(contentRect:.init(origin:.zero,size:host.fittingSize),
                                      styleMask:[.titled,.closable],backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.ignoresMouseEvents = true
                window.alphaValue = 0
                defer { window.close() }
                window.orderBack(nil)
                @MainActor func capture(_ view:NSView, _ name:String) throws {
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                    view.cacheDisplay(in:view.bounds,to:image)
                    let data = try #require(image.representation(using:.png,properties:[:]))
                    try data.write(to:folder.appending(path:name + (dark ? "-dark.png" : "-light.png")))
                }
                @MainActor func press(_ owner:NSWindow, _ identifier:String) async throws {
                    let view = try #require(owner.contentView)
                    let deadline = ContinuousClock.now.advanced(by:.seconds(4))
                    repeat {
                        try await Task.sleep(for:.milliseconds(70))
                        view.layoutSubtreeIfNeeded()
                        _ = AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&windows)
                        _ = view.accessibilityHitTest(owner.convertPoint(toScreen:.init(x:20,y:20)))
                        var pending: [AnyObject] = [view]
                        var seen = Set<ObjectIdentifier>()
                        while let node = pending.popLast(), seen.count < 600 {
                            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                            if node.accessibilityIdentifier?() == identifier,
                               node.accessibilityPerformPress?() == true { return }
                            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                    } while ContinuousClock.now < deadline
                    Issue.record("Missing control \(identifier)")
                    throw ServerError.invalidResponse
                }
                try await Task.sleep(for:.milliseconds(250))
                try capture(host,"activity")
                try await press(window,"review-component-request")
                try await Task.sleep(for:.milliseconds(450))
                let sheet = try #require(window.attachedSheet)
                try capture(try #require(sheet.contentView),"review")
                #expect(fixture.requests.allSatisfy { $0["allow"] == nil })
                try await press(sheet,dark ? "component-review-deny" : "component-review-allow")
                try await Task.sleep(for:.milliseconds(450))
                #expect(fixture.requests.filter { $0["allow"] != nil }.count == 1)
                #expect(inbox.history.first?.text("status") == (dark ? "denied" : "ok"))
                try capture(host,"receipt")
            }
        }
    }
}
#endif
