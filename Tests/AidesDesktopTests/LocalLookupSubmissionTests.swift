#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

// FollowWindowPeer checks the actual outer packet before exposing its
// payload. A successful submission only acknowledges the local host stub.
extension MessageLocationTests {
    enum LocalLookupChoice: CaseIterable {
        case untouched, lookup, noTeamSupport, disableTeam, disableLookup, messageOnly, leaveMessageOnly
    }

    @Test(arguments: LocalLookupChoice.allCases, ["请查找资料，再请两位助手核对。", "不要查找，也不用助手。", "诊断编译失败，说明检查报告。"])
    func localLookupSubmission(_ choice: LocalLookupChoice, text: String) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        peer.state.models = [peer.model]
        peer.state.chats[0].modelID = peer.model.id
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        peer.state.inputPolicyVersion = AppState.currentInputPolicy
        peer.state.supportsLocalSolo = true
        var options = ContextOptions(revision: 8, items: [], supportsMessageOnly: true)
        if choice != .noTeamSupport {
            options.subagentVersion = 1
            options.sharedSubagentVersion = 1
        }
        peer.contextOptions = options
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device, local: true)
            workspace.files.stop()
            let id = peer.chat.id
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            try #require(workspace.isLocalMode && target.route.kind == .mlx)
            workspace.chatRoutesSeen[id] = target.route
            let base = target.initialSelection(options.revision)
            #expect(!base.lookup && !base.hasChoices && base.grantingSubagents(local: true) == nil)
            var staged = base
            if choice != .untouched { staged.setLookup(true) }
            switch choice {
            case .untouched, .lookup: break
            case .noTeamSupport:
                #expect(!target.supportsSubagents(in: options))
            case .disableTeam, .disableLookup, .messageOnly, .leaveMessageOnly:
                staged = try #require(staged.grantingSubagents(local: true))
                let reviewed = staged.lookup && staged.subagents == true && target.accepts(staged, in: options)
                try #require(reviewed)
                switch choice {
                case .disableTeam: staged.clearSubagentConsent()
                case .disableLookup: staged.setLookup(false)
                default:
                    staged = target.messageOnlySelection(options.revision)
                    let exclusive = !staged.lookup && staged.subagents != true && staged.compatibleWithMessageOnly
                    #expect(exclusive)
                    if choice == .leaveMessageOnly { staged = target.initialSelection(options.revision) }
                }
            }
            let lookup = choice == .lookup || choice == .disableTeam || choice == .noTeamSupport
            let valid = staged.lookup == lookup && staged.subagents != true && target.accepts(staged, in: options)
            let expectedChoices = lookup || choice == .messageOnly
            try #require(valid)
            try #require(staged.hasChoices == expectedChoices)
            workspace.turnSelections[id] = staged.hasChoices ? staged : nil
            if choice == .lookup {
                // Losing input-policy support never substitutes plain text
                // or silently clears an explicitly staged lookup.
                for version in Self.incompatibleInputPolicies {
                    workspace.state.inputPolicyVersion = version
                    peer.state.inputPolicyVersion = version
                    #expect(await !workspace.send(text, in: id, modelID: peer.model.id, approveCloud: false))
                    #expect(peer.initialBodies.isEmpty && workspace.pendingSubmission(in: id) == nil)
                    #expect(ChatReviewBaseline(staged).matches(workspace.turnSelections[id]))
                }
                workspace.state.inputPolicyVersion = AppState.currentInputPolicy
                peer.state.inputPolicyVersion = AppState.currentInputPolicy
            }
            try #require(await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: false))
            let path = lookup ? "messages" : choice == .messageOnly ? "message-only" : "local-reply"
            #expect(peer.initialPaths == ["/api/v1/chats/\(id.uuidString)/\(path)"])
            try #require(peer.initialBodies.count == 1 && peer.contextRequests == 0 && peer.attempts.isEmpty)
            let data = peer.initialBodies[0]
            struct Body: Decodable {
                let inputPolicyVersion: Int
                let requestID: UUID
                let text: String
                let expectedRoute: ChatModelRoute
                let approveCloud: Bool
                let selection: TurnSelection?
            }
            let body = try AppJSON.decoder().decode(Body.self, from: data)
            #expect(body.inputPolicyVersion == AppState.currentInputPolicy && body.text.utf8.elementsEqual(text.utf8))
            #expect(body.expectedRoute == target.route && !body.approveCloud)
            if lookup {
                var expected = base
                expected.lookup = true
                expected.subagents = false
                #expect(ChatReviewBaseline(expected).matches(body.selection))
            } else if choice == .messageOnly {
                #expect(ChatReviewBaseline(target.messageOnlySelection(options.revision)).matches(body.selection))
            } else {
                #expect(body.selection == nil)
            }
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(Set(fields.keys).isDisjoint(with: ["agentToolProof", "cloudPreferenceRevision", "operation",
                                                       "attachments", "sensitiveReply", "targetDevice"]))
            let receipt = ChatSubmission.messageID(device: peer.device, chat: id, request: body.requestID)
            #expect(workspace.state.chats.first?.messages.last?.id == receipt)
            #expect(workspace.turnSelections[id] == nil && workspace.pendingSubmission(in: id) == nil)
        }
    }
}
#endif
