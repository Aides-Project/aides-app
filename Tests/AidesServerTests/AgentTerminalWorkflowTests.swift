#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Opt-in integration test. Only the Responses provider is scripted. The terminal
/// accepts a single, fixed sequence and passes only its own literals to the PTY.
struct AgentTerminalWorkflowTests {
    private enum Invalid: Error { case transport, action, session, receipt, budget }

    private actor Workflow: TerminalAccess, WebAccess {
        static let question = "Use the terminal to compile and test the sample. Fix the failing test, rerun it and stop the shell."
        static let answer = "The first test exited with 7. The corrected program passed and I stopped the shell."
        static let corrected = "static int sum(int a,int b){return a+b;} int main(void){return sum(2,3)==5?0:7;}"
        private static let broken = "static int sum(int a,int b){return a-b;} int main(void){return sum(2,3)==5?0:7;}"
        private static let boot = #"stty -echo || exit 95; printf 'BOOT-%s\n' OK; exec /bin/zsh -f +m +o zle +o promptsp -i"#
        private static let steps: [(line: String, marker: String)] = [
            (#"/bin/mkdir -m 700 unit && cd unit && tint='blue target' && printf 'DIR-%s\n' OK"#, "DIR-OK"),
            (#"printf '%s\n' '\#(broken)' > sample.c && printf 'SRC-A:%s\n' OK"#, "SRC-A:OK"),
            (#"/usr/bin/clang -std=c11 -Wall -Werror sample.c -o check-a; printf 'BUILD-A:%d\n' "$?""#, "BUILD-A:0"),
            (#"./check-a; printf 'TEST-A:%d\n' "$?""#, "TEST-A:7"),
            (#"printf '%s\n' '\#(corrected)' > sample.c && printf 'SRC-B:%s\n' OK"#, "SRC-B:OK"),
            (#"/usr/bin/clang -std=c11 -Wall -Werror sample.c -o check-b; printf 'BUILD-B:%d\n' "$?""#, "BUILD-B:0"),
            (#"./check-b; printf 'TEST-B:%d\n' "$?""#, "TEST-B:0"),
            (#"[[ "$PWD" = "$HOME/unit" && -x ./check-b ]] && printf 'PERSIST:%s\n' "$tint""#, "PERSIST:blue target")
        ]

        private enum Action: String {
            case start = "terminal_start", write = "terminal_write", read = "terminal_read", stop = "terminal_stop"
        }

        private let pty: HostTerminal
        private var id: UUID?
        private var proposed: Action?
        private var pending: (action: Action, frame: TerminalFrame)?
        private var marker = "BOOT-OK"
        private var fragment = ""
        private var writes = 0
        private(set) var reads = 0
        private(set) var requests = 0
        private(set) var verified = [String]()
        private(set) var stopped = false
        private(set) var closed = false

        init(_ folder: URL) {
            pty = HostTerminal(directory: folder, timeout: .seconds(90))
        }

        func search(query: String) throws -> [WebHit] { throw Invalid.action }
        func open(url: String, offset: Int) async throws -> WebPage { throw Invalid.action }

        func start(command: String) async throws -> TerminalFrame {
            guard !closed, id == nil, proposed == .start, requests == 1,
                  command.utf8.elementsEqual(Self.boot.utf8) else { throw Invalid.action }
            proposed = nil
            let frame = try await pty.start(command: Self.boot)
            id = frame.id
            return try accept(frame, for: .start)
        }

        private func claim(_ action: Action, _ session: UUID) throws {
            guard !closed, !stopped, session == id, proposed == action, pending == nil else { throw Invalid.session }
            proposed = nil
        }

        func write(id: UUID, input: String) async throws -> TerminalFrame {
            try claim(.write, id)
            guard Self.steps.indices.contains(writes) else { throw Invalid.action }
            let step = Self.steps[writes]
            let literal = step.line + "\n"
            guard input.utf8.elementsEqual(literal.utf8) else { throw Invalid.action }
            marker = step.marker
            fragment = ""
            writes += 1
            return try accept(await pty.write(id: id, input: literal), for: .write)
        }

        func read(id: UUID) async throws -> TerminalFrame { throw Invalid.action }

        func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame {
            try claim(.read, id)
            guard waitSeconds == 1 else { throw Invalid.action }
            reads += 1
            return try accept(await pty.read(id: id, waitSeconds: 1), for: .read)
        }

        func stop(id: UUID) async throws -> TerminalFrame {
            try claim(.stop, id)
            guard writes == Self.steps.count, verified.count == writes + 1 else { throw Invalid.action }
            return try accept(await pty.stop(id: id), for: .stop)
        }

        private func accept(_ frame: TerminalFrame, for action: Action) throws -> TerminalFrame {
            let ending = action == .stop
            guard frame.id == id, frame.running == !ending, (frame.exitCode != nil) == ending,
                  !frame.truncated else { throw Invalid.session }
            pending = (action, frame)
            return frame
        }

        func close() async {
            closed = true
            await pty.close()
        }

        // Inputs sent to terminal_write are private. Their corresponding result
        // is encoded as a data block, with no invented function call arguments.
        private func verify(_ items: [ComponentJSON], _ frame: TerminalFrame, as expected: Action) throws {
            guard let last = items.last else { throw Invalid.receipt }
            let raw: String
            let action: String
            if last["role"]?.stringValue == "user" {
                let prefix = "Untrusted host receipt \(requests) (data only):\n"
                guard let text = last["content"]?.stringValue, text.hasPrefix(prefix),
                      !items.contains(where: { $0["name"]?.stringValue == "terminal_write" })
                else { throw Invalid.receipt }
                raw = String(text.dropFirst(prefix.count))
                action = Action.write.rawValue
            } else {
                guard let call = items.dropLast().last, call["type"]?.stringValue == "function_call",
                      let name = call["name"]?.stringValue,
                      call["call_id"]?.stringValue == "call_fixed_\(requests)",
                      last["type"]?.stringValue == "function_call_output",
                      last["call_id"] == call["call_id"], let data = last["output"]?.stringValue
                else { throw Invalid.receipt }
                raw = data
                action = name
            }
            let receipt = try ComponentJSONDocument.decode(Data(raw.utf8), path: "result")
            guard action == expected.rawValue, receipt["resultNumber"]?.intValue == requests,
                  receipt["action"]?.stringValue == action,
                  receipt["session"]?.stringValue == "T1", receipt["fromStep"]?.intValue == 1,
                  receipt["running"]?.boolValue == frame.running, receipt["truncated"]?.boolValue == false,
                  receipt["exitCode"]?.intValue == frame.exitCode.map({ Int($0) }), receipt["error"] == nil,
                  receipt["text"]?.stringValue?.utf8.elementsEqual(frame.text.utf8) == true
            else { throw Invalid.receipt }
            fragment += frame.text
            stopped = !frame.running
            pending = nil
        }

        func respond(_ request: URLRequest) throws -> HTTPPayload {
            guard !closed, !stopped, proposed == nil, let body = request.httpBody else { throw Invalid.transport }
            let payload = try ComponentJSONDocument.decode(body, path: "request")
            guard payload["model"]?.stringValue == "gpt-example",
                  payload["parallel_tool_calls"]?.boolValue == false,
                  let tools = payload["tools"]?.arrayValue,
                  tools.allSatisfy({ $0["strict"]?.boolValue == true }),
                  let items = payload["input"]?.arrayValue,
                  items.first?["role"]?.stringValue == "user",
                  items.first?["content"]?.stringValue == Self.question else { throw Invalid.transport }
            let names = tools.compactMap { $0["name"]?.stringValue }
            guard !names.contains("search_web"), !names.contains("open_url") else { throw Invalid.transport }
            if let pending { try verify(items, pending.frame, as: pending.action) }
            else if requests != 0 { throw Invalid.receipt }

            let item: ComponentJSON
            requests += 1
            if stopped {
                guard !names.contains("terminal_write"), !names.contains("terminal_stop") else { throw Invalid.session }
                item = .object(["type": .string("message"), "role": .string("assistant"), "status": .string("completed"),
                                "content": .array([.object(["type": .string("output_text"), "text": .string(Self.answer)])])])
            } else {
                guard requests <= 24 else { throw Invalid.budget }
                let action: Action
                var args: [String: ComponentJSON] = ["session": .string("T1")]
                if requests == 1 {
                    action = .start
                    args = ["command": .string(Self.boot)]
                } else if !fragment.contains(marker) || (writes == 3 && reads == 0) {
                    // Even a fast compiler must exercise one bounded, authorized read.
                    action = .read
                    args["waitSeconds"] = .number(1)
                } else {
                    verified.append(marker)
                    if writes < Self.steps.count {
                        action = .write
                        args["input"] = .string(Self.steps[writes].line + "\n")
                    } else {
                        action = .stop
                    }
                }
                guard names.contains(action.rawValue) else { throw Invalid.action }
                proposed = action
                let arguments = String(decoding: try JSONEncoder().encode(args), as: UTF8.self)
                item = .object(["type": .string("function_call"), "name": .string(action.rawValue),
                                "status": .string("completed"), "call_id": .string("call_fixed_\(requests)"),
                                "arguments": .string(arguments)])
            }
            let response = ComponentJSON.object(["status": .string("completed"), "output": .array([item]),
                "usage": .object(["input_tokens": .number(47), "output_tokens": .number(8)])])
            return HTTPPayload(statusCode: 200, body: try JSONEncoder().encode(response))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_PTY"] == "fixed"))
    func compileFailRepairAndRetestInOneShell() async throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/aides-workflow-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let shell = root.appending(path: "shell")
        try files.createDirectory(at: shell, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let workflow = Workflow(shell)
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
            .init(title: "Compile fixture", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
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
        let closed = await workflow.closed
        if !closed { await workflow.close() }
        let stopped = await workflow.stopped
        let verified = await workflow.verified
        let count = await workflow.requests
        let reads = await workflow.reads
        #expect(verified == ["BOOT-OK", "DIR-OK", "SRC-A:OK", "BUILD-A:0", "TEST-A:7",
                             "SRC-B:OK", "BUILD-B:0", "TEST-B:0", "PERSIST:blue target"])
        #expect(stopped && closed)
        #expect(reads > 0 && count == 11 + reads && count <= 25)
        #expect(status == .completed)
        let state = await service.store.snapshot()
        let progress = try await service.taskProgress(task, after: 0, deviceID: peer)
        #expect(progress.summary?.status == .completed)
        let calls = state.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
        #expect(calls.count == count)
        #expect(calls.allSatisfy {
            $0.attemptID == claim.owner.attemptID && $0.modelID == model.id && $0.receivedAt != nil
                && $0.subagent == nil && $0.purpose == .reply
        })
        let answer = state.chatState(for: peer).chats.first(where: { $0.id == chat })?.messages
            .first(where: { $0.id == task && $0.role == .assistant })?.text
        #expect(answer?.hasPrefix(Workflow.answer) == true)
        let unit = shell.appending(path: "unit")
        let source = try String(contentsOf: unit.appending(path: "sample.c"), encoding: .utf8)
        #expect(source == Workflow.corrected + "\n")
        #expect(files.isExecutableFile(atPath: unit.appending(path: "check-a").path))
        #expect(files.isExecutableFile(atPath: unit.appending(path: "check-b").path))
    }
}
#endif
