#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// The receiver is a URLProtocol, not a provider. Count the encoded body at
/// that boundary even when the fake host would reject it later.
@MainActor @Suite(.serialized)
struct MessageLocationTests {
    enum Example: CaseIterable {
        case device, current, deviceEnglish, retained, combined, cloudOnly, noCloudModel, quoted, plain

        var question: String {
            switch self {
            case .device: return "只在这台 Mac 上处理。请解释这行材料。"
            case .current: return "这份材料只能在当前设备处理。请提取日期。"
            case .deviceEnglish: return "Process this only on this Mac. What is the date?"
            case .retained: return "Keep these passages on this device. Compare the dates."
            case .combined: return "不要调用云模型。请只在当前设备核对日期。"
            case .cloudOnly: return "不上传云端。请解释这个日期。"
            case .noCloudModel: return "Do not send this to the cloud. Compare the dates."
            case .quoted: return "把「只在本机」四字翻译成英文。"
            case .plain: return "What is the date?"
            }
        }

        var here: Bool {
            switch self {
            case .device, .current, .deviceEnglish, .retained, .combined: true
            default: false
            }
        }
    }

    @Test(arguments: Example.allCases, [false, true])
    func ordinary(_ example: Example, messageOnly: Bool) async throws {
        for (here, cloud) in [(false, false), (true, false), (false, true)] {
            let peer = try FollowWindowPeer(cloud: cloud)
            defer { peer.close() }
            if !cloud {
                peer.model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
                peer.state.models = [peer.model]
                peer.state.supportsLocalSolo = true
            }
            peer.state.chats[0].modelID = peer.model.id
            peer.state.chats[0].messages = []
            peer.state.tasks = []
            let workspace = Workspace()
            workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
            defer { workspace.stopTestPeer() }
            try await ServerClient.$testSession.withValue(peer.session) {
                try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                               device: peer.device, local: here)
                workspace.files.stop()
                let chat = peer.chat.id
                let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
                try #require(target.route.kind == (cloud ? .openAI : .mlx) && workspace.isLocalMode == here)
                workspace.chatRoutesSeen[chat] = target.route
                if messageOnly {
                    var selection = target.initialSelection(0)
                    selection.messageOnly = true
                    workspace.turnSelections[chat] = selection
                }
                let input = example.question
                let opening = ChatRequest.opening(input, in: peer.chat, id: chat,
                                                  selection: workspace.turnSelections[chat], attached: false)
                let header = try AppJSON.encoder().encode(opening)
                #expect(!String(decoding: header, as: UTF8.self).contains(input))
                let accepted = await workspace.send(input, in: chat, modelID: peer.model.id, approveCloud: cloud)
                let allowed = cloud ? (example == .plain || example == .quoted) : (here || !example.here)
                #expect(peer.initialBodies.count == (allowed ? 1 : 0), "client sent unexpected count; local host \(here) cloud \(cloud)")
                #expect(accepted == allowed)
                if !allowed {
                    #expect(peer.initialSubmissions.isEmpty && workspace.pendingSubmission(in: chat) == nil)
                    #expect(!messageOnly || workspace.turnSelections[chat]?.messageOnly == true)
                }
                if !cloud && !messageOnly && allowed {
                    #expect(peer.initialPaths.first?.hasSuffix("/local-reply") == true)
                }
                if let body = peer.initialBodies.first {
                    struct Request: Decodable { let text: String; let expectedRoute: ChatModelRoute; let approveCloud: Bool }
                    let value = try AppJSON.decoder().decode(Request.self, from: body)
                    #expect(value.text.utf8.elementsEqual(input.utf8) && value.expectedRoute == target.route && value.approveCloud == cloud)
                    #expect(peer.initialPaths.first?.hasSuffix(messageOnly ? "/message-only" : "/messages") == true)
                }
            }
        }
    }

    @Test(arguments: [ChatFollowUpMode.queue, .steer])
    func followUp(_ mode: ChatFollowUpMode) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []), device: peer.device)
            workspace.files.stop()
            let route = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model)?.route)
            let target = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                workspaceID: workspace.currentWorkspaceID, route: route))
            try #require(target.allows(mode) && !workspace.isLocalMode && route.kind.isLocal)
            let sent = await workspace.sendFollowUp(Example.device.question, to: target, mode: mode)
            #expect(!sent && peer.attempts.isEmpty)
            #expect(workspace.pendingFollowUps[peer.chat.id] == nil)
            if !sent {
                try #require(await workspace.sendFollowUp(Example.quoted.question, to: target, mode: mode))
                #expect(peer.attempts.count == 1 && peer.attempts.first?.text == Example.quoted.question)
            }
        }
    }
    @Test(arguments: [false, true])
    func reviewFilesAndLostReceipt(_ current: Bool) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        peer.state.models = [peer.model]
        peer.state.supportsLocalSolo = current
        peer.contextOptions = ContextOptions(revision: 8, items: [], supportsMessageOnly: true)
        peer.state.chats[0].modelID = peer.model.id
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []), device: peer.device)
            workspace.files.stop()
            let id = peer.chat.id
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            workspace.chatRoutesSeen[id] = target.route
            let restricted = Example.current.question
            let files = [ChatFileAttachment(name: "synthetic.txt", text: "Sample date")]
            try #require(ChatSendCheck.attachments(files, model: peer.model) == nil)
            let opening = ChatRequest.opening(restricted, in: peer.chat, id: id, selection: nil, attached: true)
            #expect(opening.title != restricted && !opening.automaticallyTitle)
            #expect(!target.permitsOriginal(restricted, localHost: workspace.isLocalMode))
            let rejected = await workspace.send(restricted, in: id, modelID: peer.model.id, approveCloud: false,
                                                  attachments: files)
            #expect(!rejected && peer.initialBodies.isEmpty && peer.contextRequests == 0)
            #expect(workspace.pendingSubmission(in: id) == nil && workspace.error != nil)

            // A previously allowed submission is awaiting readback. A
            // restricted edit must not take its place, even with its files.
            peer.loseAcknowledgement = true
            peer.offlineReadback = true
            let plain = Example.plain.question
            let lost = await workspace.send(plain, in: id, modelID: peer.model.id, approveCloud: false)
            let pending = try #require(workspace.pendingSubmission(in: id)?.request)
            try #require(!lost && peer.initialSubmissions == [pending])
            let previousReads = peer.readFailures
            let options = peer.contextRequests
            let edited = await workspace.send(restricted, in: id, modelID: peer.model.id, approveCloud: false)
            let attached = await workspace.send(restricted, in: id, modelID: peer.model.id, approveCloud: false,
                                                 attachments: files)
            #expect(!edited && !attached && peer.initialSubmissions == [pending])
            #expect(workspace.pendingSubmission(in: id)?.request == pending)
            #expect(peer.readFailures == previousReads && peer.contextRequests == options)
            peer.offlineReadback = false
            let recovered = await workspace.send(plain, in: id, modelID: peer.model.id, approveCloud: false)
            #expect(recovered && workspace.pendingSubmission(in: id) == nil)
            #expect(peer.initialSubmissions == [pending])
        }
    }

}
#endif
