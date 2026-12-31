import AidesCore
import AppKit
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ServerDeviceSettingsTests {
    @Test func editValidationUsesTrimmedNamesAndRemoteHTTPSOnly() {
        for name in ["", " \n", "A\nB", String(repeating: "新", count: 81),
                     String(repeating: "👨‍👧‍👧", count: 75)] {
            #expect(!ServerSettingsInput.validName(name))
        }
        #expect(ServerSettingsInput.validName("  " + String(repeating: "新", count: 80) + " "))
        #expect(ServerSettingsInput.destination("  https://desk.example.test:9443/ ") == "https://desk.example.test:9443")
        for invalid in ["http://desk.example.test", "https://localhost", "https://[::1]", "https://127.0.0.1",
                        "https://desk.example.test/path", "https://u:p@desk.example.test", "https://desk.example.test/?secret"] {
            #expect(ServerSettingsInput.destination(invalid) == nil)
        }
    }

    @Test func secondDecisionRequiresExactlyTheReviewedItemDestinationAndLease() {
        let id = UUID()
        let item = SavedWorkspace(identity: .init(id: id, path: "/Fixture/Workspace", volume: 1, directory: 2, database: 3),
                                  name: "Studio", owner: "Sample", lastUsed: .now)
        let changed = SavedWorkspace(identity: .init(id: id, path: item.identity.path, volume: 1, directory: 2, database: 4),
                                     name: item.name, owner: item.owner, lastUsed: item.lastUsed)
        let address = "https://studio.example.test"
        let request = WorkspaceSwitchReview(item: item, address: address, revision: 3)
        for choice in [WorkspaceChoice.keep, .delete(item.identity)] {
            #expect(request.allows(choice, current: item, address: address, revision: 3))
            #expect(!request.allows(choice, current: changed, address: address, revision: 3))
            #expect(!request.allows(choice, current: nil, address: address, revision: 3))
            #expect(!request.allows(choice, current: item, address: address, revision: 4))
            #expect(!request.allows(choice, current: item, address: "https://elsewhere.example.test", revision: 3))
        }
        #expect(!request.allows(.delete(changed.identity), current: item, address: address, revision: 3))
        #expect(item.deletionSummary.contains(id.uuidString) && item.deletionSummary.contains(item.identity.path))
    }

    @Test func deviceReviewCannotBeReplayedAcrossDisconnectAliasOrIdentityChanges() throws {
        let workspace = Workspace(preview: true)
        let here = PairedDevice(name: "Desk"), peer = PairedDevice(name: "Desk")
        workspace.state.devices = [here, peer]
        workspace.deviceID = here.id
        let local = try #require(DeviceRevocation(here, in: workspace))
        let other = try #require(DeviceRevocation(peer, in: workspace))
        #expect(local.requiresOwnerRecovery && !other.requiresOwnerRecovery)
        #expect(local.label != other.label && other.target == peer.id)
        #expect(other.isCurrent(in: workspace))
        workspace.connectionError = "Disconnected"
        #expect(!other.isCurrent(in: workspace))
        workspace.connectionError = nil
        workspace.files.board.aliases = [.init(peer.id, value: "Other")]
        #expect(!other.isCurrent(in: workspace))
        let renamed = try #require(DeviceRevocation(peer, in: workspace))
        workspace.state.devices = [here, PairedDevice(name: "Other")]
        #expect(!renamed.isCurrent(in: workspace))
        #expect(DeviceRevocation(peer, in: workspace) == nil)
        #if DEBUG
        workspace.previewConnection(.init(mode: .remote("https://desk.example.test")))
        let pairedSelf = try #require(DeviceRevocation(here, in: workspace))
        #expect(!pairedSelf.requiresOwnerRecovery)
        #endif
    }

    @Test func bothLanguagesCoverOwnerRecoveryServerValidationAndAliases() {
        for (key, expected) in [
            "The workspace owner must explicitly recover access for this Mac. Retry cannot restore pairing.": "需工作区所有者明确为这台 Mac 恢复访问。重试无法恢复配对。",
            "Enter a name of 1–80 characters on one line.": "名称应为 1–80 个字符，不能换行。",
            "Device alias": "设备别名",
            "Unpair device": "撤销配对",
            "Share file names": "共享文件名",
            "Hide pairing code": "隐藏配对码"
        ] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) == expected)
        }
    }

    @Test func folderApprovalExpiresAndCannotFollowAChangedScope() {
        let chat = Chat(title: "Synthetic", role: .task, projectID: UUID(), areaID: UUID())
        var profile = DeviceProfile(UUID(), alias: "")
        let now = Date()
        #expect(DeviceSession.canChoose(chat, current: chat, profile: profile, request: nil))
        profile.folderRequest = FolderRequest(requester: UUID(), chat: chat, expires: now.addingTimeInterval(60))
        let version = profile.folderRevision
        #expect(DeviceSession.canChoose(chat, current: chat, profile: profile, request: version, now: now))
        #expect(!DeviceSession.canChoose(chat, current: chat, profile: profile, request: nil, now: now))
        #expect(!DeviceSession.canChoose(chat, current: chat, profile: profile, request: version, now: now.addingTimeInterval(60)))
        var changed = chat
        changed.areaID = UUID()
        #expect(!DeviceSession.canChoose(chat, current: changed, profile: profile, request: version, now: now))
        changed = Chat(title: chat.title, role: chat.role, projectID: UUID(), areaID: chat.areaID, id: chat.id)
        #expect(!DeviceSession.canChoose(chat, current: changed, profile: profile, request: version, now: now))
        var selfRequest = profile
        selfRequest.folderRequest = FolderRequest(requester: profile.id, chat: chat)
        #expect(!DeviceSession.canChoose(chat, current: chat, profile: selfRequest, request: version, now: now))
        #expect(!DeviceSession.canChoose(chat, current: nil, profile: profile, request: version, now: now))
        profile.folderRevision = UUID()
        #expect(!DeviceSession.canChoose(chat, current: chat, profile: profile, request: version, now: now))
        profile.folderRequest = nil
        #expect(!DeviceSession.canChoose(chat, current: chat, profile: profile, request: version, now: now))
        #expect(DeviceSession.canChoose(chat, current: chat, profile: profile, request: nil))
        profile.lastSeen = now.addingTimeInterval(-300)
        #expect(!DeviceSession.canChoose(chat, current: chat, profile: profile, request: nil))
        profile.lastSeen = now
        profile.version = 0
        #expect(!DeviceSession.canChoose(chat, current: chat, profile: profile, request: nil))
    }

    @Test func chatFilePanelTracksTheActualSessionAndChatScope() {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Synthetic", role: .task, projectID: UUID(), areaID: UUID())
        workspace.deviceID = UUID()
        workspace.state.chats = [chat]
        let session = ChatSession(workspace)
        #expect(DeviceFilePanel.isCurrent(chat, session: session, in: workspace))
        workspace.state.chats[0].archivedAt = .now
        #expect(!DeviceFilePanel.isCurrent(chat, session: session, in: workspace))
        workspace.state.chats = [Chat(title: chat.title, role: .task, projectID: UUID(), areaID: chat.areaID, id: chat.id)]
        #expect(!DeviceFilePanel.isCurrent(chat, session: session, in: workspace))
        workspace.state.chats = [chat]
        workspace.deviceID = UUID()
        #expect(!DeviceFilePanel.isCurrent(chat, session: session, in: workspace))
        #expect(!DeviceFilePanel.isCurrent(chat, session: nil, in: workspace))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DEVICE_EVIDENCE"] != nil))
    func folderPanelIsDirectoryOnlyAndDescribesTheSeparateReview() {
        let panel = DeviceSession.folderPanel(scope: "Fixture · Project", replacing: true)
        #expect(panel.canChooseDirectories && !panel.canChooseFiles && !panel.canCreateDirectories)
        #expect(!panel.allowsMultipleSelection && !panel.resolvesAliases && !panel.treatsFilePackagesAsDirectories)
        #expect(panel.message.contains("Fixture · Project"))
        #expect(panel.message.contains(L10n.text("Share file names in this chat’s area and project. Reading or changing files requires a separate plan.")))
        #expect(panel.message.contains(L10n.text("Choosing another folder replaces the shared folder on this device and cancels its unfinished plans.")))
        #expect(!panel.isVisible)
    }
}
