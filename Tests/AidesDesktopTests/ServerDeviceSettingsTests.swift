import AidesCore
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
            "Device permissions": "设备权限",
            "Manage device access": "管理设备权限",
            "Hide pairing code": "隐藏配对码"
        ] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) == expected)
        }
    }
}
