#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// A receipt acknowledges submission in the original chat. No receiving
/// Area, model or component executes the requested change in this fixture.
@MainActor @Suite(.serialized)
struct AreaChangeSendTests {
    private func isolated(cloud: Bool = false,
                          _ run: @MainActor (ChangePeer, ChatTurnTarget) async throws -> Void) async throws {
        let peer = try ChangePeer(cloud: cloud)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChangeTransport.self]
        config.timeoutIntervalForRequest = 2
        config.urlCache = nil
        let session = URLSession(configuration: config)
        ChangeTransport.peer = peer
        let workspace = peer.workspace
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer {
            workspace.stopTestPeer()
            ChangeTransport.peer = nil
            session.invalidateAndCancel()
        }
        try await ServerClient.$testSession.withValue(session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device, local: !cloud)
            workspace.files.stop()
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            workspace.chatRoutesSeen[peer.chat.id] = target.route
            try await run(peer, target)
            for probe in peer.probes {
                let checked = try AppJSON.decoder().decode(OptionsRequest.self, from: probe)
                #expect(checked.id == peer.chat.id && checked.area == peer.chat.areaID && checked.project == peer.chat.projectID)
                let fields = try #require(try JSONSerialization.jsonObject(with: probe) as? [String: Any])
                #expect(Set(fields.keys).isSubset(of: ["id", "area", "project", "locale"]))
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func onlyTheReviewedRouteReceivesTheMessage(_ cloud: Bool, inbox: Bool) async throws {
        try await isolated(cloud: cloud) { peer, target in
            let offer: (WorkspaceSourceKind, HandoffNotice.Action, AreaChange)
            switch (cloud, inbox) {
            case (false, false): offer = (.file, .rename, .rename(name: "Notes-2.txt"))
            case (false, true): offer = (.record, .shiftEvent, .shiftEvent(minutes: -720))
            case (true, false): offer = (.rule, .pauseRule, .pauseRule)
            case (true, true): offer = (.external, .markRead, .markRead)
            }
            let hit = peer.hit(offer.0, offer.1)
            let destination: AreaChangeDestination = inbox ? .inbox : .chat(peer.ownerChat.id)
            let workspace = peer.workspace
            let id = peer.chat.id
            try #require(workspace.stageAreaChange(hit: hit, action: offer.2, destination: destination,
                                                   target: target, options: peer.options))
            let approval = workspace.submissionApproval(for: peer.chat)
            let staged = try #require(workspace.turnSelections[id])
            #expect(peer.posts.isEmpty && staged.areaChange == offer.2)
            try #require(await peer.send(approval))
            try #require(peer.posts == [peer.optionsPath, peer.submitPath])
            #expect(peer.probes.count == 1)
            let data = try #require(peer.bodies.first)
            let body = try AppJSON.decoder().decode(ChangePeer.Submission.self, from: data)
            #expect(body.text.utf8.elementsEqual(peer.message.utf8))
            #expect(body.expectedRoute == target.route && body.approveCloud == cloud)
            #expect(body.selection.areaChange == offer.2 && body.selection.workspaceSources == [hit.source])
            #expect(body.selection.handoffChatID == (inbox ? nil : peer.ownerChat.id))
            #expect(!String(decoding: data, as: UTF8.self).contains(hit.excerpt))
            let receipt = ChatSubmission.messageID(device: peer.device, chat: id, request: body.requestID)
            #expect(workspace.state.chats.first { $0.id == id }?.messages.last?.id == receipt)
            #expect(workspace.turnSelections[id] == nil && workspace.pendingSubmission(in: id) == nil)
        }
    }

    @Test func invalidOrConflictingOffersCannotBeStaged() async throws {
        try await isolated { peer, target in
            let workspace = peer.workspace
            let id = peer.chat.id
            let rule = peer.hit(.rule, .pauseRule)
            @MainActor func stage(_ hit: WorkspaceSearchHit, _ action: AreaChange, _ options: ContextOptions) -> Bool {
                workspace.stageAreaChange(hit: hit, action: action, destination: .inbox, target: target, options: options)
            }
            for version in [nil, 0, 2] as [Int?] {
                var old = peer.options
                old.areaChangeVersion = version
                #expect(!stage(rule, .pauseRule, old))
            }
            var noSearch = ContextOptions(revision: peer.options.revision, items: [])
            noSearch.areaChangeVersion = 1
            #expect(!stage(rule, .pauseRule, noSearch))
            #expect(!stage(peer.hit(.rule, nil), .pauseRule, peer.options))
            #expect(!stage(peer.hit(.file, .pauseRule), .pauseRule, peer.options))
            #expect(!stage(rule, .markRead, peer.options))
            #expect(!stage(peer.hit(.file, .rename), .rename(name: "../other"), peer.options))
            for minutes in [-721, 0, 721] {
                #expect(!stage(peer.hit(.record, .shiftEvent), .shiftEvent(minutes: minutes), peer.options))
            }
            #expect(workspace.turnSelections[id] == nil)
            var other = target.initialSelection(peer.options.revision)
            other.documents = [UUID()]
            other.approved = other.documents
            workspace.turnSelections[id] = other
            #expect(!stage(rule, .pauseRule, peer.options))
            #expect(ChatReviewBaseline(other).matches(workspace.turnSelections[id]) && peer.posts.isEmpty)
        }
    }

    @Test func droppedChangeFieldsDoNotReleaseAReferenceOrAnOldSendButton() async throws {
        try await isolated { peer, target in
            let id = peer.chat.id
            let workspace = peer.workspace
            try #require(peer.stageRule(target))
            let first = workspace.submissionApproval(for: peer.chat)
            workspace.turnSelections[id]?.areaChange = nil
            workspace.turnSelections[id]?.handoffChatID = nil
            #expect(workspace.currentChange(in: id) == nil && workspace.hasChange(in: id))
            #expect(await !peer.send(first))
            workspace.removeChange(in: id)
            #expect(workspace.turnSelections[id] == nil && !workspace.hasChange(in: id))
            try #require(peer.stageRule(target))
            #expect(await !peer.send(first))
            #expect(workspace.hasChange(in: id) && peer.probes.isEmpty && peer.posts.isEmpty)
        }
    }

    enum Invalidated: CaseIterable {
        case missingApproval, earlyApproval, emptyText, lostVersion, newRevision, removedChat, otherSource, otherChat
    }

    @Test(arguments: Invalidated.allCases)
    func revalidateBeforeReleasingText(_ change: Invalidated) async throws {
        try await isolated { peer, target in
            let workspace = peer.workspace
            let id = peer.chat.id
            let earlier = workspace.submissionApproval(for: peer.chat)
            try #require(peer.stageRule(target))
            var approval: ChatSubmissionApproval? = workspace.submissionApproval(for: peer.chat)
            switch change {
            case .missingApproval: approval = nil
            case .earlyApproval: approval = earlier
            case .emptyText: peer.message = " \n "
            case .lostVersion: peer.options.areaChangeVersion = nil
            case .newRevision:
                peer.options = ContextOptions(revision: peer.options.revision + 1, items: [], supportsWorkspaceSearch: true)
                peer.options.areaChangeVersion = 1
            case .removedChat, .otherSource, .otherChat:
                // Simulate another window changing a live choice while
                // awaiting the host's options, without a timing dependency.
                let changed = peer.hit(.rule, .pauseRule).source
                let owner = peer.ownerChat.id
                peer.beforeOptionsReply = {
                    switch change {
                    case .removedChat: workspace.state.chats.removeAll { $0.id == owner }
                    case .otherSource: workspace.turnSelections[id]?.workspaceSources = [changed]
                    case .otherChat: workspace.turnSelections[id]?.handoffChatID = nil
                    default: break
                    }
                }
            }
            #expect(await !peer.send(approval))
            #expect(peer.posts.allSatisfy { $0 == peer.optionsPath })
            #expect(workspace.pendingSubmission(in: id) == nil)
            switch change {
            case .missingApproval, .earlyApproval, .emptyText: break
            default: #expect(peer.posts == [peer.optionsPath])
            }
        }
    }

    enum Failure: CaseIterable { case missingRoute, noReceipt, otherDevice, otherRole, otherChat }

    @Test(arguments: Failure.allCases)
    func noFallbackOrFalseReceipt(_ failure: Failure) async throws {
        try await isolated(cloud: true) { peer, target in
            peer.failure = failure
            try #require(peer.stageRule(target))
            let id = peer.chat.id
            let baseline = ChatReviewBaseline(peer.workspace.turnSelections[id])
            let approval = peer.workspace.submissionApproval(for: peer.chat)
            #expect(await !peer.send(approval))
            #expect(peer.posts == [peer.optionsPath, peer.submitPath])
            #expect(peer.workspace.pendingSubmission(in: id)?.receipt == nil)
            #expect(baseline.matches(peer.workspace.turnSelections[id]))
            #expect(peer.workspace.error != nil)
        }
    }
}

@MainActor private final class ChangePeer {
    struct Submission: Decodable {
        let requestID: UUID
        let text: String
        let expectedRoute: ChatModelRoute
        let approveCloud: Bool
        let selection: TurnSelection
    }
    let workspace = Workspace()
    let device = UUID()
    let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
    let model: ModelProfile
    var state: AppState
    var chat: Chat { state.chats[0] }
    var ownerChat: Chat { state.chats[1] }
    var options = ContextOptions(revision: 7, items: [], supportsWorkspaceSearch: true)
    var beforeOptionsReply: (() -> Void)?
    var failure: AreaChangeSendTests.Failure?
    var message = "请对方核对。 Review the attached request."
    let optionsPath = "/api/v1/context/options"
    var submitPath: String { "/api/v1/chats/\(chat.id.uuidString)/area-change-v1" }
    var posts = [String]()
    var probes = [Data]()
    var bodies = [Data]()

    init(cloud: Bool) throws {
        var initial = AppState()
        initial.inputPolicyVersion = AppState.currentInputPolicy
        if cloud {
            let account = CloudPreviewData.save(.openAIKey, to: &initial)
            try #require(initial.enableCloudConnection(account) == true)
            model = try #require(initial.chatModels.first { $0.kind == .openAI })
        } else {
            model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            initial.models = [model]
            initial.supportsLocalSolo = true
        }
        state = initial
        let here = Area(name: "Planning", icon: .folder, sortOrder: 0)
        let owner = Area(name: "Other", icon: .briefcase, sortOrder: 1)
        state.areas = [here, owner]
        state.chats = [Chat(title: "Original", role: .task, areaID: here.id),
                       Chat(title: "Inventory", role: .task, areaID: owner.id)]
        state.chats[0].modelID = model.id
        options.areaChangeVersion = 1
    }

    func hit(_ kind: WorkspaceSourceKind, _ action: HandoffNotice.Action?) -> WorkspaceSearchHit {
        var source = WorkspaceSource(workspace: cursor.workspaceID, area: ownerChat.areaID, kind: kind,
                                     id: UUID(), version: 3, fingerprint: "synthetic", localOnly: false)
        source.signature = Data(repeating: 0x22, count: 32).base64EncodedString()
        var result = WorkspaceSearchHit(source: source, title: "Item", excerpt: "EXCERPT_NEVER_SUBMITTED")
        result.areaChangeAction = action
        return result
    }

    func stageRule(_ target: ChatTurnTarget) -> Bool {
        workspace.stageAreaChange(hit: hit(.rule, .pauseRule), action: .pauseRule, destination: .chat(ownerChat.id),
                                  target: target, options: options)
    }

    func send(_ approval: ChatSubmissionApproval?) async -> Bool {
        await workspace.send(message, in: chat.id, modelID: model.id, approveCloud: !model.kind.isLocal, approval: approval)
    }

    func acknowledge(_ input: Submission) {
        guard failure != .noReceipt else { return }
        let id = ChatSubmission.messageID(device: failure == .otherDevice ? UUID() : device,
                                          chat: chat.id, request: input.requestID)
        let receipt = Message(input.text, role: failure == .otherRole ? .assistant : .user, id: id)
        state.chats[failure == .otherChat ? 1 : 0].messages.append(receipt)
        state.revision += 1
    }
}

private final class ChangeTransport: URLProtocol, @unchecked Sendable {
    @MainActor static weak var peer: ChangePeer?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private struct Delivery: @unchecked Sendable {
        let owner: ChangeTransport
        @MainActor func run() {
            do { try owner.deliver() }
            catch { owner.client?.urlProtocol(owner, didFailWithError: error) }
        }
    }
    override func startLoading() {
        let delivery = Delivery(owner: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() throws {
        guard let peer = Self.peer, let url = request.url,
              url.host?.lowercased() == peer.device.uuidString.lowercased() + ".example.invalid",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic"
        else { throw ServerError.invalidAddress }
        let encoder = AppJSON.encoder()
        let data: Data
        var status = 200
        if request.httpMethod == "POST" {
            peer.posts.append(url.path)
            let body = try readBody()
            if url.path == peer.optionsPath {
                peer.probes.append(body)
                peer.beforeOptionsReply?()
                data = try encoder.encode(peer.options)
            } else if url.path == peer.submitPath, peer.failure != .missingRoute {
                let payload = try desktopMessagePayload(body, action: url.lastPathComponent)
                peer.bodies.append(payload)
                peer.acknowledge(try AppJSON.decoder().decode(ChangePeer.Submission.self, from: payload))
                data = try encoder.encode(peer.state)
            } else {
                status = 404
                data = try encoder.encode(["reason": "Unknown route"])
            }
        } else if request.httpMethod == "GET", url.path == "/api/v1/state" {
            data = try encoder.encode(peer.state)
        } else { return } // Subscription poll is cancelled at teardown.
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw ServerError.invalidResponse }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func readBody() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while data.count < 65536 {
            let count = stream.read(&bytes, maxLength: 1024)
            if count == 0 { return data }
            guard count > 0 else { break }
            data.append(contentsOf: bytes.prefix(count))
        }
        throw ServerError.invalidResponse
    }
}
#endif
