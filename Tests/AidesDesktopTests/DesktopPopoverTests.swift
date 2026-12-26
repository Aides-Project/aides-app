import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopPopoverTests {
    @Test func shortDisplaysReserveSpaceForTriggerAndArrow() {
        let wide = CGSize(width: 1160, height: 780)
        let normal = DesktopPopoverSize(screen: wide, preferred: 340, font: 13)
        let large = DesktopPopoverSize(screen: wide, preferred: 340, font: 20)
        #expect(normal.width == 340)
        #expect(large.width > normal.width)
        for screen in [wide, CGSize(width: 550, height: 522), CGSize(width: 320, height: 300)] {
            for font: CGFloat in [11, 13, 20] {
                let bounds = DesktopPopoverSize(screen: screen, preferred: 360, font: font)
                #expect(bounds.width > 0 && bounds.width + 32 <= screen.width)
                #expect(bounds.height > 0 && bounds.height + 42 <= screen.height / 2)
            }
        }
    }

    @Test func messageCommandsRejectReplacementArchiveAndDisconnectedClient() {
        let workspace = Workspace(preview: true)
        workspace.deviceID = UUID()
        workspace.isConnected = true
        let current = Message("Same", role: .assistant)
        let other = Message("Same", role: .assistant)
        let system = Message("Same", role: .system)
        let transient = current.displaying("Temporary", until: .now.addingTimeInterval(20))
        var chat = Chat(title: "Work", role: .task)
        chat.messages = [current, system, transient]
        workspace.state.chats = [chat]
        let target = ChatMenuTarget(chat, in: workspace)
        #expect(target.current(in: workspace, message: current))
        #expect(!target.current(in: workspace, message: other))
        #expect(!target.current(in: workspace, message: system))
        #expect(!target.current(in: workspace, message: transient))
        workspace.state.chats[0].messages = [other]
        #expect(!target.current(in: workspace, message: current))
        workspace.state.chats[0].archivedAt = .now
        #expect(!target.current(in: workspace))
        workspace.state.chats = [chat]
        workspace.isConnected = false
        #expect(!target.current(in: workspace, message: current))
    }

    @Test func detailsUseExactInstallationAndCurrentAppleGrant() async throws {
        typealias JSON = ComponentJSON
        let area = UUID(), device = UUID()
        let value = String(repeating: "Long · 名称 → ", count: 10)
        let apple: JSON = .object(["device": .string(device.uuidString), "label": .string(value),
                                   "revision": .number(4), "profile": .string("apple.photos")])
        let link: JSON = .object([
            "id": .string("source"), "area": .string(area.uuidString), "installation": .string("one"),
            "kind": .string("connector"), "enabled": .bool(true), "version": .number(4),
            "resources": .array([.string("apple")]), "operations": .array([.string("addtoalbum")]), "apple": apple
        ])
        let page: JSON = .object([
            "id": .string("first"), "name": .string("Photos"), "area": .string(area.uuidString),
            "kind": .string("view"), "enabled": .bool(true), "installation": .string("one"),
            "connector": .string("source"), "connectorVersion": .number(4)
        ])
        let other = page.updating("id", .string("second")).updating("installation", .string("two"))
            .updating("connector", nil)
        let invalid = page.updating("id", .string("third")).updating("connectorVersion", .number(3))
        let packages = ["one", "two"].map { JSON.object(["id": .string($0)]) }
        let client = ComponentClient(area: area) { payload in
            #expect(payload["action"] == .string("catalog"))
            return .object(["revision": .number(1), "installations": .array(packages),
                            "bindings": .array([link, page, other, invalid])])
        }
        await client.refresh()
        let epoch = client.epoch
        func source(_ row: JSON) -> ComponentSourceDetails? {
            ComponentSourceDetails(client: client, page: row, epoch: epoch) { $0 == device ? "Studio" : nil }
        }
        let first = try #require(source(page))
        #expect(first.apple?.contains(value) == true && first.apple?.contains("Studio") == true)
        #expect(first.explainAlbums)
        #expect(first.installation == "one" && first.binding == "first")
        #expect(source(other)?.installation == "two" && source(other)?.binding == "second")
        #expect(source(invalid) == nil)
        client.invalidate()
        await client.refresh()
        #expect(source(page) == nil)
    }

    @Test func sourceMetadataUsesInterfaceLanguage() {
        let hint = "The source album comes first. The arrow points to the receiving album."
        #expect(L10n.lookup(hint, language: .english) == hint)
        #expect(L10n.lookup(hint, language: .simplifiedChinese).contains("目标相簿"))
        #expect(L10n.lookup("Binding ID", language: .simplifiedChinese) == "绑定 ID")
        #expect(L10n.lookup("Installation ID", language: .simplifiedChinese) == "安装实例 ID")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func sidebarRejectsReusedRowsAndDisabledCommands() {
        _ = NSApplication.shared
        let scope = SidebarContextMenu.Scope(lease: nil, area: UUID())
        let target = SidebarContextMenu.MenuTarget()
        target.scope = scope
        let item = NSMenuItem(title: "New Chat", action: nil, keyEquivalent: "")
        item.identifier = .init("square")
        item.tag = 0
        item.isEnabled = true
        target.items = [.init(title: item.title, symbol: "square", action: {})]
        #expect(target.matches(item, in: scope))
        target.scope = .init(lease: nil, area: UUID())
        #expect(!target.matches(item, in: scope))
        target.scope = scope
        target.items = [.init(title: item.title, symbol: "square", action: nil)]
        #expect(!target.matches(item, in: scope))
        target.items = [.init(title: "New Area", symbol: "plus", action: {})]
        #expect(!target.matches(item, in: scope))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func reusedTextMenuPreservesNativeCommandsAndDisarmsOldSelections() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 200),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSTextView()
        window.contentView = view
        view.isSelectable = true
        view.string = "example"
        view.setSelectedRange(NSRange(location: 0, length: 7))
        let menu = NSMenu()
        menu.autoenablesItems = false
        let copy = menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        copy.isEnabled = false
        var invoked = 0
        let selection = SelectionMenu(context: nil, source: nil) { _ in invoked += 1 }
        _ = selection.menu(menu, in: view)
        let original = try #require(menu.items.compactMap { $0 as? SelectionMenuItem }.first)
        _ = selection.menu(menu, in: view)
        #expect(menu.items.first === copy && !copy.isEnabled)
        #expect(menu.items.filter { $0 is SelectionMenuItem }.count == 1)
        original.performSelection()
        #expect(invoked == 0)
        let current = try #require(menu.items.compactMap { $0 as? SelectionMenuItem }.first)
        current.performSelection()
        current.performSelection()
        #expect(invoked == 1)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        _ = selection.menu(menu, in: view)
        #expect(menu.items.count == 1 && menu.items.first === copy)
    }
}
