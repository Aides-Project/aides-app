#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Explicitly selected public targets only. The Responses transport is a local
/// handoff. The sole permitted HTTP call uses the production anonymous GET.
struct AgentPublicFrameTests {
    private enum Invalid: Error { case launch, transport, session, receipt, proposal }
    private enum Mode: String, Sendable { case live, synthetic, invalid, revoke }
    private enum Target: String, Sendable {
        case mwmbl, example
        static let query = "open source search engine"
        static let page = "https://example.org/"
        var name: String { self == .mwmbl ? "search_web" : "open_url" }
        var endpoint: String {
            self == .mwmbl ? "https://api.mwmbl.org/api/v2/search/?q=open%20source%20search%20engine" : Self.page
        }
        var arguments: String {
            self == .mwmbl ? #"{"query":"open source search engine"}"# : #"{"offset":0,"url":"https://example.org/"}"#
        }
        var question: String {
            let ask = self == .mwmbl
                ? "Search once for open source search engine. Summarize the returned snippets. Do not open links."
                : "Open https://example.org/ once from the beginning and summarize the actual page. Do not search."
            return ask + " Use \(name) with exactly these compact JSON arguments: \(arguments). Then answer without another call."
        }
    }

    private struct Report: Codable, Sendable {
        var frames = [String]()
        var responses = [String]()
        var proposed = false
        var exactCall = false
        var revoked = false
        var blocked = false
        var toolEntries = 0
        var actions = 0
        var fetches = 0
        var writeApprovals = 0
        var httpStatus: Int?
        var stage = "notRequested"
        var fixedResponse = false
        var receipt: ComponentJSON?
        var status = ""
        var calls = 0
        var received = 0
        var inputTokens = 0
        var outputTokens = 0
        var answer: String?
    }

    private actor Workflow: WebAccess, TerminalAccess {
        let target: Target
        let mode: Mode
        private let io: ProbeExchange
        private var authorize: PublicWebClient.Check?
        private var revoke: PublicWebClient.Check?
        private var callID: String?
        private(set) var report = Report()

        init(_ target: Target, _ mode: Mode, _ io: ProbeExchange) {
            self.target = target
            self.mode = mode
            self.io = io
        }

        func arm(authorize: @escaping PublicWebClient.Check, revoke: @escaping PublicWebClient.Check) {
            self.authorize = authorize
            self.revoke = revoke
        }

        func close() async { authorize = nil; revoke = nil }
        func start(command: String) async throws -> TerminalFrame { throw Invalid.session }
        func read(id: UUID) async throws -> TerminalFrame { throw Invalid.session }
        func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame { throw Invalid.session }
        func write(id: UUID, input: String) async throws -> TerminalFrame { throw Invalid.session }
        func stop(id: UUID) async throws -> TerminalFrame { throw Invalid.session }

        private func reject() throws -> Never {
            report.blocked = true
            throw CancellationError()
        }

        private func client(for expected: Target) throws -> PublicWebClient {
            guard let authorize, target == expected, mode == .live || mode == .synthetic, report.exactCall,
                  !report.revoked, report.frames.count == 1, report.actions == 0 else { try reject() }
            report.actions += 1
            // Check the exact URL again at the last boundary before DNS. This
            // live branch never fabricates a response or follows a redirect.
            return PublicWebClient(testFetch: { url, limit, deadline, check in
                try await self.fetch(url, limit: limit, deadline: deadline, check: check)
            }, authorize: authorize)
        }

        private func fetch(_ url: URL, limit: Int, deadline: ContinuousClock.Instant,
                           check: @escaping PublicWebClient.Check) async throws -> ServiceResponse {
            guard report.actions == 1, report.fetches == 0,
                  url.absoluteString.utf8.elementsEqual(target.endpoint.utf8),
                  let fixed = URL(string: target.endpoint, encodingInvalidCharacters: false),
                  let authorize else { try reject() }
            if mode == .synthetic {
                report.stage = "offlineFixture"
                try await check()
                let body = target == .mwmbl ?
                    #"{"query":"open source search engine","number_of_results":1,"results":[{"url":"https://example.org/","title":"Offline sample","content":"Synthetic search sample."}]}"# :
                    "<html><head><title>Offline sample</title></head><body><p>Synthetic page sample.</p></body></html>"
                return ServiceResponse(status: 200, headers: ["content-type": target == .mwmbl ? "application/json" : "text/html"],
                                       body: Data(body.utf8))
            }
            guard mode == .live else { try reject() }
            report.fetches += 1
            report.stage = "authorizing"
            try await authorize()
            report.stage = "beforeHTTPWrite"
            let response = try await PublicWebHTTP.get(fixed, limit: limit, deadline: deadline) {
                await self.connected()
                try await check()
                try await self.beforeWrite()
            }
            report.stage = "httpResponse"
            report.httpStatus = response.status
            guard !(300...399).contains(response.status) else { throw WebAccessError.blocked }
            return response
        }

        private func connected() { report.stage = "revalidatingBeforeWrite" }

        private func beforeWrite() throws {
            guard mode == .live, authorize != nil, report.fetches == 1, report.writeApprovals == 0
            else { try reject() }
            report.writeApprovals += 1
            report.stage = "writeApproved"
        }

        func search(query: String) async throws -> [WebHit] {
            report.toolEntries += 1
            guard query.utf8.elementsEqual(Target.query.utf8) else { try reject() }
            return try await client(for: .mwmbl).search(query: Target.query)
        }

        func open(url: String, offset: Int) async throws -> WebPage {
            report.toolEntries += 1
            guard offset == 0, url.utf8.elementsEqual(Target.page.utf8) else { try reject() }
            return try await client(for: .example).open(url: Target.page, offset: 0)
        }

        // A measured HTTP handoff may also be exercised without an external model.
        // Neither the command nor its arguments come from an environment value.
        private func script(_ step: Int) throws -> String? {
            guard ProcessInfo.processInfo.environment["AIDES_FIXED_PUBLIC_REPLY"] == "fixed" else { return nil }
            report.fixedResponse = true
            let item: ComponentJSON
            if step == 0 {
                item = .object(["type": .string("function_call"), "name": .string(target.name),
                    "call_id": .string("fixed_read"), "arguments": .string(target.arguments), "status": .string("completed")])
            } else {
                item = .object(["type": .string("message"), "role": .string("assistant"), "status": .string("completed"),
                    "content": .array([.object(["type": .string("output_text"),
                                                 "text": .string("Offline receiver got the tool response.")])])])
            }
            let response = ComponentJSON.object(["status": .string("completed"), "output": .array([item]),
                "usage": .object(["input_tokens": .number(11), "output_tokens": .number(7)])])
            return String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
        }

        func respond(_ request: URLRequest) async throws -> HTTPPayload {
            let step = report.frames.count
            guard step < 2, !report.blocked, !report.revoked, let data = request.httpBody else { try reject() }
            let frame = try ComponentJSONDocument.decode(data, path: "request")
            guard frame["model"]?.stringValue == "gpt-example", frame["store"]?.boolValue == false,
                  frame["parallel_tool_calls"]?.boolValue == true,
                  let tools = frame["tools"]?.arrayValue,
                  tools.allSatisfy({ $0["strict"]?.boolValue == true }),
                  let items = frame["input"]?.arrayValue, items.first?["role"]?.stringValue == "user",
                  items.first?["content"]?.stringValue == target.question else { throw Invalid.transport }
            var expected: Set<String> = ["search_web", "open_url"]
            if step == 0 {
                guard items.count == 1 else { throw Invalid.transport }
            } else {
                guard let callID, report.actions == 1, items.count == 3,
                      items[1]["type"]?.stringValue == "function_call", items[1]["call_id"]?.stringValue == callID,
                      items[1]["name"]?.stringValue == target.name, items[1]["arguments"]?.stringValue == target.arguments,
                      items[2]["type"]?.stringValue == "function_call_output", items[2]["call_id"]?.stringValue == callID,
                      let raw = items[2]["output"]?.stringValue else { throw Invalid.receipt }
                let receipt = try ComponentJSONDocument.decode(Data(raw.utf8), path: "receipt")
                guard receipt["resultNumber"]?.intValue == 1, receipt["action"]?.stringValue == target.name
                else { throw Invalid.receipt }
                report.receipt = receipt
                if (receipt["linksRemaining"]?.intValue ?? 0) > 0 { expected.insert("read_result") }
            }
            guard tools.count == expected.count,
                  Set(tools.compactMap { $0["name"]?.stringValue }) == expected else { throw Invalid.transport }
            report.frames.append(LocalImport.digest(data))
            let proposal = try await ProbeExchange.exchange(data: data, request: io.file(step, "request"),
                                                           proposal: io.file(step, "proposal"), script: script(step))
            let bytes = Data(proposal.text.utf8)
            report.responses.append(LocalImport.digest(bytes))
            let response = try ComponentJSONDocument.decode(bytes, path: "provider")
            guard response["status"]?.stringValue == "completed", let output = response["output"]?.arrayValue,
                  output.count == 1, let item = output.first, item["status"]?.stringValue == "completed",
                  let kind = item["type"]?.stringValue, kind == "message" || kind == "function_call"
            else { throw Invalid.proposal }
            if kind == "function_call" {
                guard step == 0 else { try reject() }
                report.proposed = true
                callID = item["call_id"]?.stringValue
                // The web grant offers both functions. This fixture still
                // accepts only its one preselected operation and literal bytes.
                report.exactCall = item["name"]?.stringValue == target.name && callID != nil &&
                    item["arguments"]?.stringValue?.utf8.elementsEqual(target.arguments.utf8) == true
                guard report.exactCall else { try reject() }
                if mode == .revoke, let revoke {
                    try await revoke()
                    report.revoked = true
                }
            }
            // No message-to-command conversion. AgentRuntime still parses the
            // original body and revalidates the attempt before using WebAccess.
            return HTTPPayload(statusCode: 200, body: bytes)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FIXED_PUBLIC"] == "public-v1"))
    func fixedFrames() async throws {
        let env = ProcessInfo.processInfo.environment
        let bundle = Bundle(for: TerminalProcess.self)
        guard bundle.bundleURL.pathExtension == "xctest", let exe = bundle.executableURL,
              let expected = env["AIDES_FIXED_PUBLIC_TEST_HASH"],
              LocalImport.digest(try Data(contentsOf: exe, options: .mappedIfSafe)) == expected,
              let mode = Mode(rawValue: env["AIDES_FIXED_PUBLIC_MODE"] ?? ""),
              let target = Target(rawValue: env["AIDES_FIXED_PUBLIC_TARGET"] ?? ""),
              let path = env["AIDES_FIXED_PUBLIC_DIR"],
              path.range(of: #"\A/private/tmp/aides-fixed-public-[a-zA-Z0-9_-]{8,64}\z"#,
                         options: .regularExpression) != nil else { throw Invalid.launch }
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              try FileManager.default.contentsOfDirectory(atPath: path).isEmpty else { throw Invalid.launch }
        let io = ProbeExchange(folder: URL(fileURLWithPath: path, isDirectory: true), scripts: nil)
        let files = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/aides-public-host-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let workflow = Workflow(target, mode, io)
        let client = ModelClient(exchange: { try await workflow.respond($0) },
                                 exchangeLines: { _, _ in throw Invalid.transport })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) { "" }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let paired = await service.store.snapshot()
        let workspace = try #require(paired.workspaceID)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Studio", description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(register, device: owner)
        let saved = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                   method: .openAIKey, deviceID: owner)
        let connection = try #require(saved.cloudConnections?.first(where: { $0.method == .openAIKey }))
        let app = try await service.enableCloudConnection(connection.id, deviceID: owner)
        let model = try #require(app.chatModels.first(where: { $0.kind == .openAI && $0.model == "gpt-example" }))
        let created = try await service.createChat(
            .init(title: "Public fixture", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
        let chat = try #require(created.chats.first?.id)
        let snapshot = await service.store.snapshot()
        let route = try #require(ChatModelRoute(model, in: snapshot.app))
        let offer = try #require(snapshot.agentToolOffer(for: owner))
        let grant = AgentToolGrant(offer: offer, web: true, terminal: false)
        var selection = TurnSelection(revision: snapshot.contextRevision ?? 0)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.agentTools = grant
        var input = NewMessage(text: target.question, modelID: route.modelID, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        input.agentToolProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.message(in: chat, input: input, deviceID: owner, agentToolRoute: true)
        let queued = try await service.store.claimQueuedReply()
        let claim = try #require(queued)
        let task = claim.run.id
        let authorized = await service.store.snapshot()
        let pin = try #require(authorized.context.requests[task])
        try #require(claim.chatID == chat && claim.reviewModelID == nil)
        guard pin.deviceID == owner, pin.modelID == model.id, pin.selection?.agentTools == grant
        else { throw Invalid.session }
        await workflow.arm(authorize: { [store = service.store] in
            try Task.checkCancellation()
            try claim.validate(in: await store.snapshot(), model: model)
        }, revoke: {
            _ = try await service.revoke(owner, deviceID: peer)
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: host.directory), useLoop: true, web: workflow, terminal: workflow).run()
        await workflow.close()
        var report = await workflow.report
        let state = await service.store.snapshot()
        let calls = state.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
        guard calls.allSatisfy({ $0.attemptID == claim.owner.attemptID && $0.modelID == model.id &&
            $0.subagent == nil && $0.purpose == .reply }) else { throw Invalid.session }
        report.status = status.rawValue
        report.calls = calls.count
        report.received = calls.filter { $0.receivedAt != nil }.count
        report.inputTokens = calls.reduce(0) { $0 + ($1.inputTokens ?? 0) }
        report.outputTokens = calls.reduce(0) { $0 + ($1.outputTokens ?? 0) }
        report.answer = state.chatState(for: peer).chats.first(where: { $0.id == chat })?.messages
            .first(where: { $0.id == task && $0.role == .assistant })?.text
        if mode != .live { #expect(report.fetches == 0 && report.writeApprovals == 0) }
        if mode == .invalid || mode == .revoke { #expect(report.actions == 0) }
        try JSONEncoder().encode(report).write(to: io.folder.appending(path: "result.json"), options: .withoutOverwriting)
    }
}
#endif
