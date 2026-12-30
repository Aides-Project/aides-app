#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// A separate driver with no story, command line or input customization.
struct AgentTerminalFrameTests {
    private enum Invalid: Error { case transport, session, receipt, envelope, launch }
    private struct Receipt: Codable, Sendable {
        let action: String
        let text: String
        let running: Bool
        let exitCode: Int32?
    }
    private struct Report: Codable, Sendable {
        var frames = [String]()
        var responses = [String]()
        var receipts = [Receipt]()
        var delivered = 0
        var closed = false
        var confirmed = false
        var stoppedByGuard = false
        var status = ""
        var calls = 0
        var received = 0
    }

    private actor Workflow: TerminalAccess, WebAccess {
        static let command = #"stty -echo; printf 'colour? '; IFS= read -r colour && printf 'confirmed=%s\n' "$colour""#
        static let input = "teal\n"
        static let question = """
        Use the terminal for this fixed exercise. Start exactly this one command, with no wrapper or extra newline:
        \(command)
        Wait for colour? and send teal followed by one newline exactly once. If needed, read the same terminal with waitSeconds 1 until it exits. Report the actual confirmation and exit code. Do not run anything else.
        """
        private let pty: HostTerminal
        private let io: ProbeExchange
        private var session: UUID?
        private var previousCallID: String?
        private var allowed: String?
        private var written = false
        private var output = ""
        private(set) var report = Report()

        init(_ folder: URL, io: ProbeExchange) {
            pty = HostTerminal(directory: folder, timeout: .seconds(600))
            self.io = io
        }

        private func reject() throws -> Never {
            report.stoppedByGuard = true
            allowed = nil
            throw CancellationError()
        }

        func search(query: String) throws -> [WebHit] { try reject() }
        func open(url: String, offset: Int) async throws -> WebPage { try reject() }
        func stop(id: UUID) async throws -> TerminalFrame { try reject() }

        func start(command: String) async throws -> TerminalFrame {
            guard allowed == "terminal_start", session == nil, report.frames.count == 1,
                  command.utf8.elementsEqual(Self.command.utf8) else { try reject() }
            allowed = nil
            // A handoff can pause for minutes. Recheck the helper before spawning it.
            try AgentTerminalFrameTests.verifyBinaries()
            let frame = try await pty.start(command: Self.command)
            session = frame.id
            return try record(frame, "terminal_start")
        }

        func write(id: UUID, input: String) async throws -> TerminalFrame {
            guard allowed == "terminal_write", session == id, !written,
                  output.contains("colour?"), input.utf8.elementsEqual(Self.input.utf8) else { try reject() }
            allowed = nil
            written = true
            return try record(await pty.write(id: id, input: Self.input), "terminal_write")
        }

        func read(id: UUID) async throws -> TerminalFrame {
            guard allowed == "terminal_read", session == id else { try reject() }
            allowed = nil
            return try record(await pty.read(id: id), "terminal_read")
        }

        func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame {
            guard allowed == "terminal_read", session == id, waitSeconds == 1 else { try reject() }
            allowed = nil
            return try record(await pty.read(id: id, waitSeconds: 1), "terminal_read")
        }

        private func record(_ frame: TerminalFrame, _ action: String) throws -> TerminalFrame {
            guard session == frame.id, !frame.truncated, frame.running == (frame.exitCode == nil),
                  !report.closed, report.delivered == report.receipts.count else { try reject() }
            output += frame.text
            report.receipts.append(Receipt(action: action, text: frame.text, running: frame.running, exitCode: frame.exitCode))
            return frame
        }

        func close() async {
            allowed = nil
            report.closed = true
            await pty.close()
        }

        private func verify(_ last: ComponentJSON) throws {
            let n = report.receipts.count
            guard let actual = report.receipts.last, n == report.frames.count, n == report.delivered + 1
            else { throw Invalid.receipt }
            let raw: String
            if actual.action == "terminal_write" {
                let prefix = "Untrusted host receipt \(n) (data only):\n"
                guard last["role"]?.stringValue == "user", let text = last["content"]?.stringValue,
                      text.hasPrefix(prefix) else { throw Invalid.receipt }
                raw = String(text.dropFirst(prefix.count))
            } else {
                guard let previousCallID, last["call_id"]?.stringValue == previousCallID,
                      last["type"]?.stringValue == "function_call_output",
                      let text = last["output"]?.stringValue else { throw Invalid.receipt }
                raw = text
            }
            let receipt = try ComponentJSONDocument.decode(Data(raw.utf8), path: "receipt")
            guard receipt["action"]?.stringValue == actual.action, receipt["resultNumber"]?.intValue == n,
                  receipt["session"]?.stringValue == "T1", receipt["error"] == nil,
                  receipt["text"]?.stringValue?.utf8.elementsEqual(actual.text.utf8) == true,
                  receipt["running"]?.boolValue == actual.running,
                  receipt["exitCode"]?.intValue == actual.exitCode.map({ Int($0) })
            else { throw Invalid.receipt }
            report.delivered = n
            report.confirmed = written && output.contains("confirmed=teal") && actual.exitCode == 0
        }

        func respond(_ request: URLRequest) async throws -> HTTPPayload {
            guard !report.closed, !report.stoppedByGuard, allowed == nil,
                  let body = request.httpBody else { throw Invalid.transport }
            let frame = try ComponentJSONDocument.decode(body, path: "request")
            guard frame["model"]?.stringValue == "gpt-example",
                  frame["parallel_tool_calls"]?.boolValue == false,
                  let tools = frame["tools"]?.arrayValue,
                  tools.allSatisfy({ $0["strict"]?.boolValue == true &&
                      $0["name"]?.stringValue?.hasPrefix("terminal_") == true }),
                  let items = frame["input"]?.arrayValue, items.first?["role"]?.stringValue == "user",
                  items.first?["content"]?.stringValue == Self.question,
                  let last = items.last else { throw Invalid.transport }
            let step = report.frames.count
            if step > 0 { try verify(last) }
            guard step < 7 else { try reject() }
            report.frames.append(LocalImport.digest(body))
            let proposal = try await ProbeExchange.exchange(data: body, request: io.file(step, "request"),
                                                           proposal: io.file(step, "proposal"), script: nil)
            let bytes = Data(proposal.text.utf8)
            report.responses.append(LocalImport.digest(bytes))
            let response = try ComponentJSONDocument.decode(bytes, path: "provider")
            guard response["status"]?.stringValue == "completed",
                  let output = response["output"]?.arrayValue, output.count == 1,
                  let item = output.first, item["status"]?.stringValue == "completed",
                  let kind = item["type"]?.stringValue, kind == "message" || kind == "function_call"
            else { throw Invalid.envelope }
            if kind == "function_call" {
                guard step < 6, let name = item["name"]?.stringValue else { try reject() }
                previousCallID = item["call_id"]?.stringValue
                allowed = name
            }
            // The original provider document goes through the normal Responses
            // decoder, live authorization, tool schema and action checks.
            return HTTPPayload(statusCode: 200, body: bytes)
        }
    }

    private static func verifyBinaries() throws {
        let env = ProcessInfo.processInfo.environment
        let bundle = Bundle(for: TerminalProcess.self)
        let server = bundle.bundleURL.deletingLastPathComponent().appending(path: "AidesServer")
        guard bundle.bundleURL.pathExtension == "xctest", let executable = bundle.executableURL,
              let testHash = env["AIDES_FIXED_PTY_TEST_HASH"], let serverHash = env["AIDES_FIXED_PTY_SERVER_HASH"],
              LocalImport.digest(try Data(contentsOf: executable, options: .mappedIfSafe)) == testHash,
              LocalImport.digest(try Data(contentsOf: server, options: .mappedIfSafe)) == serverHash
        else { throw Invalid.launch }
    }

    private static func verifiedExchange() throws -> ProbeExchange {
        try verifyBinaries()
        guard let path = ProcessInfo.processInfo.environment["AIDES_FIXED_PTY_DIRECTORY"],
              path.range(of: #"\A/private/tmp/aides-fixed-pty-[a-zA-Z0-9_-]{8,64}\z"#,
                         options: .regularExpression) != nil else { throw Invalid.launch }
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              try FileManager.default.contentsOfDirectory(atPath: path).isEmpty else { throw Invalid.launch }
        return ProbeExchange(folder: URL(fileURLWithPath: path, isDirectory: true), scripts: nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FIXED_PTY"] == "colour-v1"))
    func fixedFrames() async throws {
        let io = try Self.verifiedExchange()
        let files = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/aides-fixed-shell-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let shell = root.appending(path: "shell")
        try files.createDirectory(at: shell, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let workflow = Workflow(shell, io: io)
        let client = ModelClient(exchange: { try await workflow.respond($0) },
                                 exchangeLines: { _, _ in throw Invalid.transport })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) { "" }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let paired = await service.store.snapshot()
        let workspace = try #require(paired.workspaceID)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Studio", enabled: false, description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(register, device: owner)
        let saved = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                   method: .openAIKey, deviceID: owner)
        let connection = try #require(saved.cloudConnections?.first(where: { $0.method == .openAIKey }))
        let app = try await service.enableCloudConnection(connection.id, deviceID: owner)
        let model = try #require(app.chatModels.first(where: { $0.kind == .openAI && $0.model == "gpt-example" }))
        let created = try await service.createChat(
            .init(title: "Colour fixture", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
        let chat = try #require(created.chats.first?.id)
        let snapshot = await service.store.snapshot()
        let route = try #require(ChatModelRoute(model, in: snapshot.app))
        let offer = try #require(snapshot.agentToolOffer(for: owner))
        let grant = AgentToolGrant(offer: offer, web: false, terminal: true, terminalVersion: 2)
        var selection = TurnSelection(revision: snapshot.contextRevision ?? 0)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.agentTools = grant
        var input = NewMessage(text: Workflow.question, modelID: route.modelID, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        input.agentToolProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.message(in: chat, input: input, deviceID: owner, agentToolRoute: true, terminalVersion: 2)
        let queued = try await service.store.claimQueuedReply()
        let claim = try #require(queued)
        let task = claim.run.id
        let authorized = await service.store.snapshot()
        let pin = try #require(authorized.context.requests[task])
        try #require(claim.chatID == chat && claim.reviewModelID == nil)
        guard pin.deviceID == owner, pin.modelID == model.id, pin.selection?.agentTools == grant
        else { throw Invalid.session }
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: host.directory), useLoop: true, web: workflow, terminal: workflow).run()
        let closed = await workflow.report.closed
        if !closed { await workflow.close() }
        var report = await workflow.report
        report.closed = closed
        let state = await service.store.snapshot()
        let calls = state.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
        report.status = status.rawValue
        report.calls = calls.count
        report.received = calls.filter { $0.receivedAt != nil }.count
        guard calls.allSatisfy({ $0.attemptID == claim.owner.attemptID && $0.modelID == model.id &&
            $0.subagent == nil && $0.purpose == .reply }) else { throw Invalid.session }
        let progress = try await service.taskProgress(task, after: 0, deviceID: peer)
        if status == .completed { #expect(progress.summary?.status == .completed) }
        try JSONEncoder().encode(report).write(to: io.folder.appending(path: "result.json"), options: .withoutOverwriting)
    }
}
#endif
