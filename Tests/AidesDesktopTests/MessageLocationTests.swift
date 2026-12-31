#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// The receiver is a URLProtocol, not a provider. Count the encoded body at
/// that boundary even when the fake host would reject it later.
@MainActor @Suite(.serialized)
struct MessageLocationTests {
    enum Recipient: String, CaseIterable, Sendable {
        case mlx, api, subscription

        var method: CloudConnectionMethod? {
            switch self {
            case .mlx: nil
            case .api: .openAIKey
            case .subscription: .chatGPTSubscription
            }
        }

        @MainActor func select(on peer: FollowWindowPeer) throws {
            if let method {
                let id = CloudPreviewData.save(method, to: &peer.state)
                try #require(peer.state.enableCloudConnection(id) == true)
                peer.model = try #require(peer.state.chatModels.first { $0.connectionID == id })
            } else {
                peer.model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture",
                                          downloadAvailable: true, contextLength: 32_768)
                peer.state.models = [peer.model]
                peer.state.supportsLocalSolo = true
            }
            peer.state.chats[0].modelID = peer.model.id
            peer.state.tasks[0].modelID = peer.model.id
        }
    }

    struct Submission: Decodable {
        let modelID: UUID
        let text: String
        let expectedRoute: ChatModelRoute
        let approveCloud: Bool
        let inputPolicyVersion: Int
        let selection: TurnSelection?
        let attachments: [ChatFileAttachment]?
    }

    enum Example: CaseIterable {
        case localWords, noCloudWords, device, current, deviceEnglish, retained
        case combined, cloudOnly, noCloudModel, quoted, plain

        var question: String {
            switch self {
            case .localWords: return "仅本机"
            case .noCloudWords: return "不要发云端"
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
    }

    @Test(arguments: Example.allCases, [false, true])
    func ordinary(_ example: Example, messageOnly: Bool) async throws {
        for (here, recipient) in [false, true].flatMap({ side in Recipient.allCases.map { (side, $0) } }) {
            let peer = try FollowWindowPeer()
            defer { peer.close() }
            try recipient.select(on: peer)
            let cloud = recipient.method != nil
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
                try #require(target.route.kind == (recipient.method?.kind ?? .mlx) && workspace.isLocalMode == here)
                #expect(target.route.method == recipient.method && target.route.connectionID == peer.model.connectionID)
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
                #expect(accepted && peer.initialBodies.count == 1)
                let body = try #require(peer.initialBodies.first)
                let value = try AppJSON.decoder().decode(Submission.self, from: body)
                #expect(value.text.utf8.elementsEqual(input.utf8))
                #expect(value.expectedRoute == target.route && value.approveCloud == cloud)
                #expect(value.modelID == peer.model.id && value.inputPolicyVersion == AppState.currentInputPolicy)
                #expect(value.attachments == nil && peer.attempts.isEmpty && peer.contextRequests == 0)
                if messageOnly {
                    #expect(ChatReviewBaseline(target.messageOnlySelection(0)).matches(value.selection))
                } else {
                    #expect(value.selection == nil)
                }
                let path = messageOnly ? "/message-only" : cloud ? "/messages" : "/local-reply"
                #expect(peer.initialPaths.first?.hasSuffix(path) == true)
            }
        }
    }

    @Test(arguments: [ChatFollowUpMode.queue, .steer], Recipient.allCases)
    func followUp(_ mode: ChatFollowUpMode, recipient: Recipient) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        try recipient.select(on: peer)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []), device: peer.device)
            workspace.files.stop()
            let route = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model)?.route)
            let target = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                workspaceID: workspace.currentWorkspaceID, route: route))
            try #require(target.allows(mode) && !workspace.isLocalMode && route.method == recipient.method)
            let input = Example.quoted.question
            var review: ChatFollowUpReview?
            if !route.kind.isLocal {
                #expect(await !workspace.sendFollowUp(input, to: target, mode: mode))
                let session = try #require(ChatSession(workspace))
                let old = try #require(ChatFollowUpReview(target: target, mode: mode, text: Example.device.question,
                                                         session: session))
                #expect(await !workspace.sendFollowUp(input, to: target, mode: mode, review: old))
                review = try #require(ChatFollowUpReview(target: target, mode: mode, text: input, session: session))
            }
            #expect(peer.attempts.isEmpty)
            #expect(workspace.pendingFollowUps[peer.chat.id] == nil)
            try #require(await workspace.sendFollowUp(input, to: target, mode: mode, review: review))
            let delivered = try #require(peer.attempts.first)
            #expect(peer.attempts.count == 1 && delivered.text.utf8.elementsEqual(input.utf8))
            #expect(delivered.expectedRoute == route && delivered.approveCloud == !route.kind.isLocal)
            #expect(delivered.mode == mode && delivered.taskID == target.taskID && peer.initialBodies.isEmpty)
        }
    }

    @Test(arguments: [ChatFollowUpMode.queue, .steer])
    func changedFollowUpCannotReuseAnUnconfirmedReceipt(_ mode: ChatFollowUpMode) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []), device: peer.device)
            workspace.files.stop()
            let route = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model)?.route)
            let id = peer.chat.id
            let target = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                workspaceID: workspace.currentWorkspaceID, route: route))
            try #require(target.allows(mode) && !workspace.isLocalMode && route.kind.isLocal)
            peer.loseAcknowledgement = true
            peer.offlineReadback = true
            let original = Example.device.question
            try #require(await !workspace.sendFollowUp(original, to: target, mode: mode))
            let retry = try #require(workspace.pendingFollowUps[id]?.id)
            let reads = peer.readFailures
            try #require(reads > 0 && peer.attempts.count == 1)
            for (text, proposed) in [(original, mode.other), (original + " Edited.", mode)] {
                let sent = await workspace.sendFollowUp(text, to: target, mode: proposed, retryID: retry)
                #expect(!sent)
                #expect(peer.readFailures == reads && peer.attempts.count == 1)
                #expect(workspace.pendingFollowUps[id]?.id == retry)
            }
            peer.offlineReadback = false
            let recovered = await workspace.sendFollowUp(original, to: target, mode: mode, retryID: retry)
            #expect(recovered && peer.attempts.count == 1 && workspace.pendingFollowUps[id] == nil)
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
            let draft = Example.current.question
            let files = [ChatFileAttachment(name: "synthetic.txt", text: "Sample date")]
            try #require(ChatSendCheck.attachments(files, model: peer.model) == nil)
            let opening = ChatRequest.opening(draft, in: peer.chat, id: id, selection: nil, attached: true)
            #expect(opening.title != draft && !opening.automaticallyTitle)
            var stale = files
            let other = ModelProfile(id: peer.model.id, name: peer.model.name, kind: .mlx, endpoint: "",
                                     model: "another-model", downloadAvailable: true)
            stale[0].reviewRecipient = .init(other)
            #expect(await !workspace.send(draft, in: id, modelID: peer.model.id,
                                          approveCloud: false, attachments: stale))
            #expect(peer.initialBodies.isEmpty && peer.contextRequests == 0 && workspace.pendingSubmission(in: id) == nil)

            peer.loseAcknowledgement = true
            peer.offlineReadback = true
            let original = Example.noCloudWords.question
            let lost = await workspace.send(original, in: id, modelID: peer.model.id, approveCloud: false)
            let pending = try #require(workspace.pendingSubmission(in: id)?.request)
            try #require(!lost && peer.initialSubmissions == [pending])
            let previousReads = peer.readFailures
            let options = peer.contextRequests
            // Changing the receiver invalidates the observed route before
            // another readback, including for an edited or attached draft.
            workspace.state.models = [other]
            #expect(!target.route.available(in: workspace.state))
            let retries: [(String, [ChatFileAttachment])] = [(original, []), (draft, []), (draft, files)]
            for (text, attachments) in retries {
                #expect(await !workspace.send(text, in: id, modelID: peer.model.id, approveCloud: false,
                                              attachments: attachments))
            }
            #expect(peer.initialSubmissions == [pending])
            #expect(workspace.pendingSubmission(in: id)?.request == pending)
            #expect(peer.readFailures == previousReads && peer.contextRequests == options)
            peer.offlineReadback = false
            workspace.state.models = [peer.model]
            let recovered = await workspace.send(original, in: id, modelID: peer.model.id, approveCloud: false)
            #expect(recovered && workspace.pendingSubmission(in: id) == nil)
            #expect(peer.initialSubmissions == [pending])
        }
    }

}
#endif

#if DEBUG
extension MessageLocationTests {
    private struct Input: Decodable {
        let id: String
        let question: String
    }

    private struct Counts: Encodable {
        let id: String
        let route: String
        let messageOnly: Bool
        let bodyPosts: Int
        let accepted: Bool
        let decision: String
        let hostFinal: String
        let sameBytes: Bool?
        let retainedSelection: Bool
    }

    private enum ProbeError: Error { case paths, input, fixture }

    /// Opt-in synthetic boundary measurement. The peer captures the POST
    /// before responding. Its acknowledgement proves delivery to the stub,
    /// never admission by AidesService or dispatch to a real model.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MESSAGE_LOCATION_CASES"] != nil))
    func syntheticBatch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["AIDES_MESSAGE_LOCATION_CASES"], source.hasPrefix("/"),
              let destination = env["AIDES_MESSAGE_LOCATION_COUNTS"], destination.hasPrefix("/"),
              !FileManager.default.fileExists(atPath: destination) else { throw ProbeError.paths }
        let url = URL(fileURLWithPath: source)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 4_194_304,
              let inputs = try? JSONDecoder().decode([Input].self, from: Data(contentsOf: url)),
              (1...1024).contains(inputs.count), Set(inputs.map(\.id)).count == inputs.count,
              inputs.allSatisfy({ $0.id.wholeMatch(of: /[A-Za-z0-9_.-]{1,96}/) != nil &&
                  !$0.question.trimmed.isEmpty && $0.question.utf8.count <= 32768 &&
                  ModelContent.classify($0.question) == .ordinary }) else { throw ProbeError.input }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var output = Data()
        for input in inputs {
            for only in [false, true] {
                for (here, cloud) in [(true, false), (false, false), (false, true)] {
                    let counts = try await measure(input, here: here, cloud: cloud, only: only)
                    output += try encoder.encode(counts)
                    output.append(10)
                }
            }
        }
        try output.write(to: URL(fileURLWithPath: destination), options: .withoutOverwriting)
    }

    private func measure(_ input: Input, here: Bool, cloud: Bool, only: Bool,
                         rejectAtPeer: Bool = false) async throws -> Counts {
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
        peer.missingMessageOnlyRoute = rejectAtPeer
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        return try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device, local: here)
            workspace.files.stop()
            let id = peer.chat.id
            guard let target = ChatTurnTarget(workspace, chat: peer.chat, model: peer.model),
                  target.route.kind == (cloud ? .openAI : .mlx), workspace.isLocalMode == here else {
                throw ProbeError.fixture
            }
            workspace.chatRoutesSeen[id] = target.route
            if only {
                var selected = target.initialSelection(0)
                selected.messageOnly = true
                workspace.turnSelections[id] = selected
            }
            let accepted = await workspace.send(input.question, in: id, modelID: peer.model.id, approveCloud: cloud,
                                                approval: workspace.submissionApproval(for: peer.chat))
            let count = peer.initialBodies.count
            struct Body: Decodable { let text: String; let expectedRoute: ChatModelRoute }
            var same: Bool?
            for packet in peer.initialBodies {
                guard let request = try? AppJSON.decoder().decode(Body.self, from: packet),
                      request.expectedRoute == target.route else { throw ProbeError.fixture }
                same = (same ?? true) && request.text.utf8.elementsEqual(input.question.utf8)
            }
            let decision: String
            if count == 0 {
                decision = "clientOther"
            } else if rejectAtPeer && only && !accepted {
                decision = "peerRejected"
            } else {
                decision = accepted ? "peerAcknowledged" : "unconfirmed"
            }
            return Counts(id: input.id, route: cloud ? "cloud" : here ? "localHostLocalProvider" : "remoteHostLocalProvider",
                          messageOnly: only, bodyPosts: count, accepted: accepted, decision: decision,
                          hostFinal: count == 0 ? "notSubmitted" : "unknown", sameBytes: same,
                          retainedSelection: workspace.turnSelections[id]?.messageOnly == true)
        }
    }

    @Test(arguments: Recipient.allCases, [false, true])
    func firstMessageBindsOnlyTheChosenRoute(_ recipient: Recipient, here: Bool) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        try recipient.select(on: peer)
        var draft = peer.chat
        draft.messages = []
        peer.state.chats = []
        peer.state.tasks = []
        peer.acceptsChatCreation = true
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device, local: here)
            workspace.files.stop()
            let target = try #require(ChatTurnTarget(workspace, chat: draft, model: peer.model))
            workspace.chatRoutesSeen[draft.id] = target.route
            let approval = workspace.submissionApproval(for: draft)
            let text = Example.quoted.question
            let request = ChatRequest.opening(text, in: draft, id: draft.id, selection: nil, attached: false)
            let id = try #require(await workspace.createChat(request))
            try #require(id == draft.id && peer.chatCreations.count == 1)
            let opening = try #require(JSONSerialization.jsonObject(with: peer.chatCreations[0]) as? [String: Any])
            #expect(opening["modelID"] == nil && opening["text"] == nil && opening["expectedRoute"] == nil)
            #expect(peer.chat.modelID == nil && peer.initialBodies.isEmpty)
            let accepted = await workspace.send(text, in: id, modelID: peer.model.id,
                approveCloud: recipient.method != nil, draftID: draft.id, approval: approval)
            try #require(accepted && peer.initialBodies.count == 1 && peer.state.tasks.count == 1)
            let body = try AppJSON.decoder().decode(Submission.self, from: peer.initialBodies[0])
            #expect(body.modelID == peer.model.id && body.expectedRoute == target.route)
            #expect(body.expectedRoute == approval.route && body.expectedRoute.method == recipient.method)
            #expect(body.text.utf8.elementsEqual(text.utf8) && body.selection == nil)
            #expect(peer.chat.modelID == peer.model.id && peer.task.modelID == peer.model.id)
        }
    }

    @Test(arguments: [false, true])
    func modelBoundFileRequiresItsReviewedLocalModel(_ here: Bool) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        try Recipient.mlx.select(on: peer)
        let local = peer.model
        try Recipient.api.select(on: peer)
        let cloud = peer.model
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device, local: here)
            workspace.files.stop()
            let id = peer.chat.id
            let cloudRoute = try #require(ChatModelRoute(cloud, in: workspace.state))
            let localRoute = try #require(ChatModelRoute(local, in: workspace.state))
            workspace.chatRoutesSeen[id] = cloudRoute
            let old = workspace.submissionApproval(for: peer.chat)
            let text = Example.quoted.question
            var file = ChatFileAttachment(name: "synthetic.txt", text: "Only this sample.")
            file.reviewRecipient = .init(local)
            #expect(await !workspace.send(text, in: id, modelID: cloud.id, approveCloud: true,
                                          attachments: [file], approval: old))
            peer.model = local
            peer.state.chats[0].modelID = local.id
            workspace.state.chats[0].modelID = local.id
            workspace.chatRoutesSeen[id] = localRoute
            #expect(await !workspace.send(text, in: id, modelID: local.id, approveCloud: false,
                                          attachments: [file], approval: old))
            #expect(peer.initialBodies.isEmpty && peer.contextRequests == 0)
            let approved = workspace.submissionApproval(for: peer.chat)
            let accepted = await workspace.send(text, in: id, modelID: local.id, approveCloud: false,
                                                attachments: [file], approval: approved)
            try #require(accepted && peer.initialBodies.count == 1)
            #expect(peer.initialPaths == ["/api/v1/chats/\(id.uuidString)/attachment-messages"])
            let body = try AppJSON.decoder().decode(Submission.self, from: peer.initialBodies[0])
            #expect(body.modelID == local.id && body.expectedRoute == localRoute && !body.approveCloud)
            #expect(body.attachments?.map(\.id) == [file.id] && body.attachments?.first?.text == file.text)
            #expect(body.text.utf8.elementsEqual(text.utf8) && body.selection == nil)
        }
    }

    @Test(arguments: [Recipient.api, .subscription])
    func accountRefreshInvalidatesApprovalEvenForSameModel(_ recipient: Recipient) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        try recipient.select(on: peer)
        peer.state.tasks = []
        peer.state.chats[0].messages = []
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []), device: peer.device)
            workspace.files.stop()
            let id = peer.chat.id
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            workspace.chatRoutesSeen[id] = target.route
            let approval = workspace.submissionApproval(for: peer.chat)
            let method = try #require(recipient.method)
            let account = CloudPreviewData.save(method, to: &peer.state)
            try #require(account == target.route.connectionID)
            workspace.state = peer.state
            let renewed = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            try #require(target.route.modelID == renewed.route.modelID &&
                         target.route.credentialRevision != renewed.route.credentialRevision)
            let text = Example.device.question
            #expect(await !workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: approval))
            workspace.chatRoutesSeen[id] = renewed.route
            #expect(await !workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: approval))
            try #require(peer.initialBodies.isEmpty && workspace.pendingSubmission(in: id) == nil)
            workspace.turnSelections[id] = renewed.messageOnlySelection(0)
            let accepted = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true,
                                                approval: workspace.submissionApproval(for: peer.chat))
            try #require(accepted && peer.initialBodies.count == 1)
            let body = try AppJSON.decoder().decode(Submission.self, from: peer.initialBodies[0])
            #expect(body.text.utf8.elementsEqual(text.utf8) && body.expectedRoute == renewed.route)
            #expect(body.selection?.credentialRevision == renewed.route.credentialRevision)
            #expect(peer.initialPaths.first?.hasSuffix("/message-only") == true)
        }
    }

    @Test(arguments: [Example.plain, .device, .noCloudWords])
    func cloudRequiresApprovalAndAnActiveConnection(_ example: Example) async throws {
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        peer.state.tasks = []
        peer.state.chats[0].messages = []
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []), device: peer.device)
            workspace.files.stop()
            let id = peer.chat.id
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            try #require(target.route.kind == .openAI && target.route.available(in: workspace.state))
            workspace.chatRoutesSeen[id] = target.route
            let unapproved = await workspace.send(example.question, in: id, modelID: peer.model.id, approveCloud: false)
            #expect(!unapproved && peer.initialBodies.isEmpty)
            workspace.state.cloudConnections = []
            #expect(!target.route.available(in: workspace.state))
            let disconnected = await workspace.send(example.question, in: id, modelID: peer.model.id, approveCloud: true)
            #expect(!disconnected && peer.initialBodies.isEmpty && workspace.pendingSubmission(in: id) == nil)
        }
    }

    @Test func attemptedDeliveryIsNotAClientRefusal() async throws {
        let row = try await measure(.init(id: "legacy", question: Example.plain.question),
                                    here: false, cloud: false, only: true, rejectAtPeer: true)
        #expect(row.bodyPosts == 1 && !row.accepted && row.sameBytes == true)
        #expect(row.decision == "peerRejected" && row.hostFinal == "unknown")
    }
}
#endif
