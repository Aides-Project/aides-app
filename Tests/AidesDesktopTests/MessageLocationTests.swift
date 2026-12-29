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
                if let body = peer.initialBodies.first {
                    struct Request: Decodable { let text: String; let expectedRoute: ChatModelRoute; let approveCloud: Bool }
                    let value = try AppJSON.decoder().decode(Request.self, from: body)
                    #expect(value.text.utf8.elementsEqual(input.utf8) && value.expectedRoute == target.route && value.approveCloud == cloud)
                    let path = messageOnly ? "/message-only" : cloud ? "/messages" : "/local-reply"
                    #expect(peer.initialPaths.first?.hasSuffix(path) == true)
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
            let refused = await workspace.sendFollowUp(Example.plain.question, to: target, mode: mode, thisMacOnly: true)
            #expect(!refused && peer.attempts.isEmpty && workspace.error == workspace.locationConflict)
            let sent = await workspace.sendFollowUp(Example.device.question, to: target, mode: mode)
            #expect(!sent && peer.attempts.isEmpty)
            #expect(workspace.pendingFollowUps[peer.chat.id] == nil)
            if !sent {
                try #require(await workspace.sendFollowUp(Example.quoted.question, to: target, mode: mode))
                #expect(peer.attempts.count == 1 && peer.attempts.first?.text == Example.quoted.question)
            }
        }
    }
    @Test(arguments: [ChatFollowUpMode.queue, .steer])
    func pinningWhileWaitingForAReceiptDoesNotSendAnotherFollowUp(_ mode: ChatFollowUpMode) async throws {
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
            let original = Example.plain.question
            try #require(await !workspace.sendFollowUp(original, to: target, mode: mode))
            let retry = try #require(workspace.pendingFollowUps[id]?.id)
            let reads = peer.readFailures
            try #require(reads > 0 && peer.attempts.count == 1)
            for text in [original, original + " Edited."] {
                let sent = await workspace.sendFollowUp(text, to: target, mode: mode, retryID: retry, thisMacOnly: true)
                #expect(!sent && workspace.error == workspace.locationConflict)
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
            let restricted = Example.current.question
            let files = [ChatFileAttachment(name: "synthetic.txt", text: "Sample date")]
            try #require(ChatSendCheck.attachments(files, model: peer.model) == nil)
            let opening = ChatRequest.opening(restricted, in: peer.chat, id: id, selection: nil, attached: true)
            #expect(opening.title != restricted && !opening.automaticallyTitle)
            #expect(!target.permitsOriginal(restricted, localHost: workspace.isLocalMode))
            var approval = workspace.submissionApproval(for: peer.chat)
            approval.thisMacOnly = true
            let local = await workspace.send(Example.plain.question, in: id, modelID: peer.model.id,
                                             approveCloud: false, attachments: files, approval: approval)
            #expect(!local && peer.initialBodies.isEmpty && peer.contextRequests == 0)
            #expect(workspace.error == workspace.locationConflict && workspace.pendingSubmission(in: id) == nil)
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
            let switched = await workspace.send(plain, in: id, modelID: peer.model.id, approveCloud: false,
                                                approval: approval)
            #expect(!switched && peer.initialSubmissions == [pending] && peer.readFailures == previousReads)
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
        var thisMacOnly: Bool?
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
        let pin = env["AIDES_MESSAGE_LOCATION_DEVICE_ONLY"]
        guard pin == nil || pin == "1" else { throw ProbeError.input }
        var output = Data()
        for input in inputs {
            for only in [false, true] {
                for (here, cloud) in [(true, false), (false, false), (false, true)] {
                    var counts = try await measure(input, here: here, cloud: cloud, only: only, thisMacOnly: pin != nil)
                    if pin != nil {
                        counts.thisMacOnly = true
                        if here && !cloud {
                            #expect(counts.accepted && counts.bodyPosts == 1 && counts.sameBytes == true)
                        } else {
                            #expect(!counts.accepted && counts.bodyPosts == 0 && counts.decision == "clientRestriction")
                            #expect(counts.retainedSelection == only)
                        }
                    }
                    output += try encoder.encode(counts)
                    output.append(10)
                }
            }
        }
        try output.write(to: URL(fileURLWithPath: destination), options: .withoutOverwriting)
    }

    private func measure(_ input: Input, here: Bool, cloud: Bool, only: Bool,
                         rejectAtPeer: Bool = false, thisMacOnly: Bool = false) async throws -> Counts {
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
            var approval = workspace.submissionApproval(for: peer.chat)
            approval.thisMacOnly = thisMacOnly
            let veto = workspace.processingIssue(input.question, provider: target.route.kind, thisMacOnly: thisMacOnly)
            let accepted = await workspace.send(input.question, in: id, modelID: peer.model.id, approveCloud: cloud,
                                                approval: thisMacOnly ? approval : nil)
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
                decision = veto != nil && workspace.error == veto ? "clientRestriction" : "clientOther"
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

    @Test(arguments: [false, true])
    func explicitDeviceSelection(_ only: Bool) async throws {
        for text in [Example.plain.question, Example.quoted.question] {
            for (here, cloud) in [(true, false), (false, false), (true, true), (false, true)] {
                let row = try await measure(.init(id: "explicit", question: text),
                                            here: here, cloud: cloud, only: only, thisMacOnly: true)
                if here && !cloud {
                    #expect(row.bodyPosts == 1 && row.accepted && row.sameBytes == true)
                } else {
                    #expect(row.bodyPosts == 0 && !row.accepted && row.decision == "clientRestriction")
                    #expect(row.retainedSelection == only)
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func releasingThePinStillChecksTheEditedDraft(_ cloud: Bool) async throws {
        let peer = try FollowWindowPeer(cloud: cloud)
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
            workspace.chatRoutesSeen[id] = target.route
            var selection = target.initialSelection(0)
            selection.messageOnly = true
            workspace.turnSelections[id] = selection
            var approval = workspace.submissionApproval(for: peer.chat)
            approval.thisMacOnly = true
            for input in [Example.quoted.question, Example.plain.question] {
                let accepted = await workspace.send(input, in: id, modelID: peer.model.id,
                                                    approveCloud: cloud, approval: approval)
                #expect(!accepted && workspace.error == workspace.locationConflict)
            }
            approval.thisMacOnly = false
            let denied = await workspace.send(Example.device.question, in: id, modelID: peer.model.id,
                                              approveCloud: cloud, approval: approval)
            #expect(!denied && peer.initialBodies.isEmpty && workspace.turnSelections[id]?.messageOnly == true)
            let sent = await workspace.send(Example.plain.question, in: id, modelID: peer.model.id,
                                            approveCloud: cloud, approval: approval)
            #expect(sent && peer.initialBodies.count == 1)
        }
    }

    @Test func deviceAndOfflineHostAreDifferentRestrictions() {
        for text in ["请只让当前这台 Mac 自己分析。", "Keep these pages on this computer.",
                     "Only this laptop may read my notes.", "请别转给配对主机。"] {
            #expect(CloudDeliveryRestriction.preventsSubmission(of: text, to: .mlx, localHost: false))
            #expect(CloudDeliveryRestriction.preventsSubmission(of: text, to: .openAI, localHost: true))
        }
        for text in ["请用离线模型，别上传给在线服务。", "Use a local model. Never send it to a cloud provider."] {
            #expect(!CloudDeliveryRestriction.preventsSubmission(of: text, to: .mlx, localHost: false))
            #expect(CloudDeliveryRestriction.preventsSubmission(of: text, to: .openAI, localHost: true))
        }
        for text in ["请翻译「仅在这台电脑处理」", "What does ‘use this computer only’ mean?",
                     "Tell me about the software on this computer."] {
            #expect(!CloudDeliveryRestriction.preventsSubmission(of: text, to: .openAI, localHost: false))
        }
    }

    @Test func locationChangesWithTheRoleOfTheDevice() {
        let calls: [(String, Bool, Bool)] = [
            ("请只在我面前的这台计算机上完成分析。", true, true),
            ("Keep the processing confined to my current laptop.", true, true),
            ("This device only. Assess the estimate.", true, true),
            ("Never forward my notes to the paired Mac.", true, true),
            ("在线模型不得读取这条便签。", false, true),
            ("Local processing only. Review both notes.", true, true),
            ("Use local inference only, a paired host is fine.", false, true),
            ("Use local processing only on either of our computers.", false, true),
            ("Review it without sharing anything with an online AI provider.", false, true),
            ("讨论这台电脑的处理速度，请不要改设置。", false, false),
            ("请润色这段合同：“任何资料都不许传出本设备。”", false, false),
            ("Does this laptop support offline inference?", false, false),
            ("Only compare local delivery fees. No purchase.", false, false)
        ]
        for (text, paired, cloud) in calls {
            #expect(CloudDeliveryRestriction.preventsSubmission(of: text, to: .mlx, localHost: false) == paired, "\(text)")
            #expect(CloudDeliveryRestriction.preventsSubmission(of: text, to: .chatGPT, localHost: true) == cloud, "\(text)")
            #expect(!CloudDeliveryRestriction.preventsSubmission(of: text, to: .mlx, localHost: true))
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
