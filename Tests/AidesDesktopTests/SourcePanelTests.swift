#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct SourcePanelTests {
    @Test func requireExplicitUniqueChoiceAndLiveRequest() async {
        let list = SourceList(title: "Choose", explanation: "Local", options: ["Studio › Demo", "Work › Demo", "Work › Demo", " "])
        #expect(!list.unique(-1))
        #expect(list.unique(0))
        #expect(!list.unique(1))
        #expect(!list.unique(2))
        #expect(!list.unique(3))
        #expect(!list.unique(4))
        let panel = SourceListPanel()
        await #expect(throws: AppleFailure.timeout) { try await panel.present(list, expires: .distantPast) }
        let empty = SourceList(title: "Choose", explanation: "Local", options: [])
        await #expect(throws: AppleFailure.unavailable) { try await panel.present(empty) }
    }

    @Test func nativeSelectionRequiresExactPendingRequest() throws {
        let fixture = ResourceChoiceTests()
        let scope = ResourceScope(target: fixture.host, binding: fixture.binding, purpose: "source",
                                  folder: false, actions: ["read"])
        let row = fixture.row(scope).updating("status", .string("pending")).updating("name", nil)
        let prompt = try #require(ResourcePrompt(row, host: fixture.host))
        func snapshot(_ items: ComponentJSON...) -> ComponentJSON { .object(["items": .array(items)]) }
        #expect(prompt.isPending(in: snapshot(row)))
        #expect(!prompt.isPending(in: snapshot()))
        #expect(!prompt.isPending(in: snapshot(row, row)))
        for key in ["requester", "area", "target", "installation", "id", "connection"] {
            #expect(!prompt.isPending(in: snapshot(row.updating(key, .string(UUID().uuidString)))))
        }
        for state in ["ready", "cancelled", "rejected", "expired"] {
            #expect(!prompt.isPending(in: snapshot(row.updating("status", .string(state)))))
        }
        #expect(!prompt.isPending(in: snapshot(row.updating("actions", .array([.string("update")])))))
    }

    @Test func interruptedOrUnrelatedCopiesDoNotReportSuccess() {
        let workspace = UUID(), id = UUID()
        let status = FileCopyRequest.status(workspace: workspace, id: id)
        let cancel = FileCopyRequest.cancel(workspace: workspace, id: id)
        let approval = FileCopyRequest.approve(workspace: workspace, id: id, approval: "fixture")
        for request in [status, cancel, approval] {
            #expect(request.matchesReceipt(.init(.unknown, id: id)))
            #expect(!request.matchesReceipt(.init(.verified, id: UUID())))
            #expect(!request.matchesReceipt(.init(.verified)))
            #expect(!request.matchesReceipt(.init(.writing)))
        }
        #expect(status.matchesReceipt(.init(.verified, id: id)))
        let inbox = FileCopyRequest.pending(workspace: workspace, area: UUID(), project: nil)
        #expect(inbox.matchesReceipt(.init(.waiting, pending: [id])))
        #expect(!inbox.matchesReceipt(.init(.verified, id: id)))
        let location = FileLocationReference(workspace: workspace, area: UUID(), page: UUID(), binding: UUID(), revision: "demo")
        let prepare = FileCopyRequest.prepare(.init(source: location, item: "fixture", target: location, name: "copy.txt"))
        #expect(!prepare.matchesReceipt(.init(.verified, id: id)))
        #expect(!prepare.matchesReceipt(.init(.waiting, id: id)))
    }

    @Test func reviewLabelsAreBilingual() {
        for key in ["Choose a folder on this workspace host. Review access before saving the connection.",
                    "These sources look identical. Rename one in the original app and try again.",
                    "Choose a source on this Mac. Review file access before saving the connection.",
                    "Enter latitude from −90 to 90 and longitude from −180 to 180.",
                    "Review the Google Drive item", "Use this item", "Choose one file in your browser."] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }

    /// Synthetic lists only. No Calendar, Photos, Contacts or TCC interaction.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SOURCE_PANEL_EVIDENCE"] != nil))
    func nativeFormsFitCompactAndStandardWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_SOURCE_PANEL_EVIDENCE"])
        let root = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "test.source-panel." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: defaults)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(local) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                local.language = language
                for compact in [false, true] {
                    let dark = compact == (language == .english)
                    defaults.set((dark ? DesktopAppearance.dark : .light).rawValue, forKey: "aides.appearance")
                    let size = compact ? CGSize(width: 320, height: 300) : CGSize(width: 480, height: 320)
                    defaults.set(compact ? 20 : 13, forKey: DesktopTypography.uiKey)
                    let list = SourceList(title: L10n.lookup("Choose a calendar"),
                        explanation: compact
                            ? L10n.lookup("macOS chooses the calendar. Aides can add events but cannot read them back.")
                            : L10n.lookup("Only this account and calendar will be available for the selected actions."),
                        options: compact ? [ccText("Add to the system calendar only", "仅向系统日历添加日程")] : ["Work › Team", "Home › Team"],
                        confirm: L10n.lookup("Use this calendar"), locked: compact)
                    var replies = [Int?]()
                    let form = SourceListForm(list: list) { replies.append($0) }
                        .defaultAppStorage(defaults)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.locale, Locale(identifier: language.rawValue))
                        .frame(width: size.width, height: size.height)
                        .background(Color(nsColor: .windowBackgroundColor))
                    let view = NSHostingView(rootView: form)
                    let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                         styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.alphaValue = 0
                    window.ignoresMouseEvents = true
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = view
                    defer { window.close() }
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(150))
                    view.layoutSubtreeIfNeeded()
                    #expect(!window.isVisible && view.bounds.size == size)
                    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let image = try #require(bitmap.representation(using: .png, properties: [:]))
                    try image.write(to: root.appending(path: "source-\(language.rawValue)-\(Int(size.width)).png"))
                    // AX actions are limited to this test's synthetic panel.
                    // Never activate the app or post physical input.
                    window.orderBack(nil)
                    let wanted = compact ? "source-list-confirm" : "source-list-cancel"
                    let deadline = ContinuousClock.now + .seconds(3)
                    var pressed = false
                    repeat {
                        try await Task.sleep(for: .milliseconds(90))
                        view.layoutSubtreeIfNeeded()
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var nodes: [AnyObject] = [view]
                        var visited = Set<ObjectIdentifier>()
                        while let node = nodes.popLast(), visited.count < 500 {
                            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                            if node.accessibilityIdentifier?() == wanted,
                               node.accessibilityPerformPress?() == true {
                                pressed = true
                                break
                            }
                            nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                    } while !pressed && ContinuousClock.now < deadline
                    try #require(pressed)
                    try await Task.sleep(for: .milliseconds(100))
                    let expected: [Int?] = compact ? [0] : [nil]
                    #expect(replies == expected)
                }
            }
        }
    }
}
#endif
