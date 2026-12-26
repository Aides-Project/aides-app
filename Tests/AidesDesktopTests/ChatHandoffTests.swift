import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatHandoffTests {
    @Test func jumpingRequiresTheExactLiveConversationAndMessage() {
        let owner = Area(name: "Home office", icon: .book, sortOrder: 0)
        let project = Project(name: "Synthetic", areaID: owner.id)
        var chat = Chat(title: "From other Areas", role: .task, projectID: project.id, areaID: owner.id)
        let message = Message("Aides handoff", role: .user)
        chat.messages = [message, Message("Another request", role: .user)]
        let link = HandoffNotice.Destination(chat: chat.id, message: message.id)
        var state = AppState()
        state.areas = [owner]
        state.chats = [chat]
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
        state.projects = [project]
        #expect(ChatMessageNavigation.resolve(link, in: state) == .area(owner.id))
        #expect(ChatMessageNavigation.resolve(.init(chat: chat.id, message: UUID()), in: state) == nil)
        state.chats[0].messages.append(message)
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
        state.chats[0].messages.removeLast()
        state.chats[0].archivedAt = .now
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
        state.chats = [chat, chat]
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
        state.chats = [chat]
        state.areas = []
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
    }

    @Test func onlyActiveAuthorizedTargetsExposeTaskApproval() {
        let link = HandoffNotice.Destination(chat: UUID(), message: UUID())
        let statuses: [HandoffNotice.Status] = [.needsModel, .needsAuthorization, .delivered, .processing,
            .awaitingApproval, .failed, .unknown, .interrupted, .cancelled, .declined, .completed]
        for status in statuses {
            let incoming = HandoffNotice(status: status, incoming: true, destination: link, action: .pauseRule)
            #expect(incoming.showsTask == [.delivered, .processing, .awaitingApproval].contains(status))
            #expect(!HandoffNotice(status: status, incoming: false, destination: link).showsTask)
            let revoked = HandoffNotice(status: status, incoming: true)
            #expect(!revoked.showsTask && revoked.actionLabel == nil)
            #expect(!revoked.progressLabel.isEmpty)
        }
        let labels = statuses.map { HandoffNotice(status: $0, incoming: true).progressLabel }
        #expect(Set(labels).count == statuses.count)
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension ChatHandoffTests {
    @MainActor private final class Probe {
        var visited: [HandoffNotice.Destination] = []
    }

    private struct Conversation: View {
        let workspace: Workspace
        let probe: Probe
        @ViewState var selected: UUID
        @ViewState private var jump: ChatMessageJump?
        @ViewState private var draft = ""
        @ViewState private var files = [ChatFileAttachment]()

        var body: some View {
            if let chat = workspace.state.chats.first(where: { $0.id == selected }) {
                ChatView(workspace: workspace, chat: chat, draft: $draft, draftAttachments: $files,
                         composition: nil, chatJump: $jump)
                    .id(chat.id)
                    .environment(\.chatMessageNavigation, ChatMessageNavigation { link in
                        guard ChatMessageNavigation.resolve(link, in: workspace.state) != nil else { return }
                        probe.visited.append(link)
                        selected = link.chat
                        jump = ChatMessageJump(link: link)
                    })
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HANDOFF_EVIDENCE"] != nil))
    func nativeRoundTripToOriginalMessage() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_HANDOFF_EVIDENCE"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let suite = "synthetic.handoff." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        try await DesktopLocalization.$shared.withValue(language) {
            for locale in [AppLanguage.english, .simplifiedChinese] {
                language.language = locale
                let dark = locale == .simplifiedChinese
                let type = DesktopTypography(ui: dark ? 20 : 14)
                let size = NSSize(width: dark ? 490 : 820, height: 650)
                let workspace = Workspace(preview: true)
                let probe = Probe()
                let owner = Area(name: dark ? "工作" : "Work", icon: .book, sortOrder: 0)
                var home = Chat(title: dark ? "计划" : "Plans", role: .task)
                var target = Chat(title: dark ? "来自其他领域" : "From other Areas", role: .task, areaID: owner.id)
                home.modelID = workspace.state.chatModels.first?.id
                target.modelID = home.modelID
                let origin = Message(dark ? "暂停工作领域的每日提醒" : "Pause daily reminders in Work", role: .user)
                var receipt = Message("Delivered", role: .assistant)
                var request = Message("Handoff", role: .user)
                let outbound = HandoffNotice.Destination(chat: target.id, message: request.id)
                let inbound = HandoffNotice.Destination(chat: home.id, message: origin.id)
                receipt.handoff = .init(status: .completed, incoming: false, destination: outbound)
                request.handoff = .init(status: .completed, incoming: true, destination: inbound, action: .pauseRule)
                home.messages = [origin, receipt]
                target.messages = [request] + (1...24).map { Message("Follow-up \($0)", role: .user) }
                workspace.state.areas = [owner]
                workspace.state.chats = [home, target]
                workspace.state.tasks = []
                let root = Conversation(workspace: workspace, probe: probe, selected: home.id)
                    .frame(width: size.width, height: size.height)
                    .background(DesktopSurface.chat(in: dark ? .dark : .light))
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .font(type.uiFont(.body))
                    .defaultAppStorage(preferences)
                let host = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .titled,
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.orderBack(nil)
                defer { window.close() }

                @MainActor func press(_ stage: String) async throws {
                    let deadline = ContinuousClock.now + .seconds(5)
                    repeat {
                        try await Task.sleep(for: .milliseconds(200))
                        host.layoutSubtreeIfNeeded()
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var pending = [host as AnyObject]
                        var seen = Set<ObjectIdentifier>()
                        while let node = pending.popLast(), seen.count < 800 {
                            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                            if node.accessibilityIdentifier?() == "handoff-open-message",
                               let frame = node.accessibilityFrame?(), window.frame.intersects(frame) {
                                let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                                host.cacheDisplay(in: host.bounds, to: image)
                                let bytes = try #require(image.representation(using: .png, properties: [:]))
                                try bytes.write(to: folder.appending(path: "\(stage)-\(locale.rawValue).png"))
                                if node.accessibilityPerformPress?() == true { return }
                            }
                            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                    } while ContinuousClock.now < deadline
                    throw ServerError.invalidResponse
                }
                try await press("receipt")
                try await press("request")
                try await Task.sleep(for: .milliseconds(120))
                #expect(probe.visited == [outbound, inbound])
            }
        }
    }
}
#endif
