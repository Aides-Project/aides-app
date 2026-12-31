#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

actor DecisionPeer {
    private let port: Int
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(port: Int) throws {
        self.port = port
        child.executableURL = URL(filePath:"/usr/bin/python3")
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/decisions.py")
        child.arguments = ["-I",script.path]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        stopLoopbackServer(child)
    }

    func send(_ path:String, _ body:CJ? = nil, method:String? = nil) throws -> CJ {
        var request: [String:CJ] = ["port":.int(port),"path":.string(path),
                                  "method":.string(method ?? (body == nil ? "GET" : "POST"))]
        request["body"] = body
        var bytes = try JSONEncoder().encode(request)
        bytes.append(10)
        try input.fileHandleForWriting.write(contentsOf:bytes)
        var reply = Data()
        repeat {
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty, reply.count < 2 << 20 else { throw ComponentAdapterError.invalid }
            reply.append(chunk)
        } while reply.last != 10
        return try JSONDecoder().decode(CJ.self,from:reply)
    }

    func pair(_ service:AidesService, _ name:String) throws -> UUID {
        let result = try send("pair",.object(["code":.string(service.host.createInvite()),"name":.string(name)]))
        return try #require(result["value"]?["deviceID"]?.uuid)
    }
}

struct PairedDecisionHTTPTests {
    func exchange(_ service:AidesService, body:(DecisionPeer,DecisionPeer,UUID,UUID) async throws -> Void) async throws {
        let app = try await Application.make(.testing)
        configureRoutes(app,service:service)
        do {
            try await app.server.start(address:.hostname("127.0.0.1",port:0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let left = try DecisionPeer(port:port), right = try DecisionPeer(port:port)
            do {
                let first = try await left.pair(service,"Left")
                let second = try await right.pair(service,"Right")
                #expect(first != second)
                try await body(left,right,first,second)
            } catch {
                await left.stop()
                await right.stop()
                throw error
            }
            await left.stop()
            await right.stop()
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        await app.server.shutdown()
        try await app.asyncShutdown()
    }

    @Test func lossOfTargetDoesNotInvalidateTheCallersSession() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        try await exchange(f.service) { left, right, first, _ in
            let choice = try CJ.object(await f.projectChoice())
            let path = "resource-choices"
            #expect(try await left.send(path, choice)["status"] == .int(200))
            let before = await f.service.store.snapshot()
            let revision = try #require(before.devices?.profiles.first { $0.id == f.owner }?.folderRevision)
            var edit = DeviceCall(.access, workspace: try #require(before.workspaceID))
            edit.edit = DeviceFolderEdit(.requestFolder, target: f.owner, revision: revision, chat: f.chat)
            #expect(try await right.send("devices/" + f.owner.uuidString, method: "DELETE")["status"] == .int(200))
            #expect(try await left.send(path, choice)["status"] == .int(409))
            #expect(try await left.send("device-files", .encoding(edit))["status"] == .int(409))

            let message: [String:CJ] = ["text": .string("Synthetic"), "modelID": .id(f.model.id)]
            var target = message
            target["targetDevice"] = .id(f.owner)
            let route = "/" + f.chat.id.uuidString + "/messages"
            #expect(try await left.send("chats" + route, .object(target))["status"] == .int(409))
            var project = message
            project["operation"] = .object(["binding": try #require(choice["previous"]), "runCheck": .bool(true)])
            #expect(try await left.send("threads" + route, .object(project))["status"] == .int(409))
            let snapshot = await f.service.store.snapshot()
            #expect(snapshot.context.resourceChoices.isEmpty)
            #expect(snapshot.runs.isEmpty && snapshot.app.chats.first?.messages.isEmpty == true)
            #expect(try await left.send("state")["status"] == .int(200))
            #expect(try await right.send("devices/" + first.uuidString, method: "DELETE")["status"] == .int(200))
            #expect(try await left.send(path, choice)["status"] == .int(401))
            #expect(try await left.send("state")["status"] == .int(401))
            #expect(try await right.send("state")["status"] == .int(200))
        }
    }

    @Test func revokedRuleApproverCannotInvalidateAnotherDevicesSession() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        try await exchange(f.service) { left, right, first, second in
            let path = "components/manage"
            let id = try await f.service.store.update { state in
                try state.editAutomation(.object(f.request), device: first)
                let id = try #require(state.components.rules.keys.first)
                try state.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(id),
                                                  "enabled": .bool(false)]), device: first)
                try state.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(id),
                                                  "enabled": .bool(true)]), device: second)
                return id
            }
            let run = CJ.object(["action": .string("runRule"), "rule": .id(id), "requestID": .id(UUID())])
            #expect(try await left.send("devices/" + second.uuidString, method: "DELETE")["status"] == .int(200))
            #expect(try await left.send(path, run)["status"] == .int(409))
            #expect(try await left.send("state")["status"] == .int(200))
            #expect(try await right.send(path, run)["status"] == .int(401))
            let snapshot = await f.service.store.snapshot()
            let rule = try snapshot.automation(#require(snapshot.components.rules[id]))
            #expect(rule.device == first && rule.approvedBy == second)
            #expect(rule.status == .revoked && rule.events.isEmpty)
        }
    }

    @Test func revokedNotificationRecipientDoesNotSignOutTheRuleEditor() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        try await exchange(f.service) { left, right, _, second in
            let path = "components/manage"
            #expect(try await left.send("devices/" + second.uuidString, method: "DELETE")["status"] == .int(200))
            let revision = try await left.send(path, .object(["action": .string("revision")]))
            var rule = f.record
            rule["revision"] = try #require(revision["value"]?["revision"])
            rule["hostCapabilities"] = HostCapability.advertisement
            rule["target"] = .id(second)
            #expect(try await left.send(path, .object(rule))["status"] == .int(409))
            #expect(await f.service.store.snapshot().components.rules.isEmpty)
            #expect(try await right.send(path, .object(rule))["status"] == .int(401))
            rule["target"] = .id(f.manager.id)
            #expect(try await left.send(path, .object(rule))["status"] == .int(200))
            #expect(await f.service.store.snapshot().components.rules.count == 1)
        }
    }

    @Test func providerRejectionAndCallerRevocationDuringDiscoveryAreDistinct() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "data").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        // The fixture provider can revoke the caller after authentication,
        // before the original request publishes a credential.
        let hooks = AsyncStream<@Sendable () async throws -> Void>.makeStream()
        let service = try await AidesService(host: host, cloudCatalog: { _, key in
            if key == "invalid" { throw ModelExecutionError.unauthorized }
            var iterator = hooks.stream.makeAsyncIterator()
            guard let revoke = await iterator.next() else { throw CancellationError() }
            try await revoke()
            return [CloudModel(id: "fixture", name: "Synthetic")]
        })
        try await exchange(service) { (left, right, first, _) async throws in
            let path = "models/cloud/" + CloudConnectionMethod.openAIKey.rawValue + "/key"
            let invalid = CJ.object(["apiKey": .string("invalid")])
            #expect(try await left.send(path, invalid)["status"] == .int(422))
            #expect(try await left.send("state")["status"] == .int(200))
            hooks.continuation.yield {
                let revoked = try await right.send("devices/" + first.uuidString, method: "DELETE")
                try #require(revoked["status"] == .int(200))
            }
            hooks.continuation.finish()
            #expect(try await left.send(path, .object(["apiKey": .string("fixture")]))["status"] == .int(401))
            #expect(try await left.send("state")["status"] == .int(401))
            #expect(try await right.send("state")["status"] == .int(200))
            let state = await service.store.snapshot()
            #expect(state.app.cloudConnections?.isEmpty != false && state.cloudCredentialIDs?.isEmpty != false)
        }
    }

    @Test func taskAndServiceDecisionsUseAuthenticatedResponders() async throws {
        let f = try await ActionFixture(cloud:false)
        defer { f.base.cleanup() }
        try await exchange(f.service) { left,right,first,second in
            try await f.proposeChange()
            let request = f.request.taskID
            let path = "tasks/" + request.uuidString + "/operations"
            let legacy = try await right.send(path)
            #expect(legacy["value"]?["componentReview"] == nil)
            let summary = try await right.send(path + "?pending=1")
            #expect(summary["value"]?["componentReview"] == nil)
            #expect(summary["value"]?["originDevice"]?.uuid == f.base.owner)
            let review = try await right.send(path + "?review=1")
            let operation = try #require(review["value"]?["componentReview"])
            #expect(operation["review"]?["arguments"]?.text.contains("Study") == true)
            let vote = try await f.review(allow:true)
            let yes = try CJ.encoding(vote), no = try CJ.encoding(await f.review(allow:false))
            let decide = path + "/decision"
            async let accept = right.send(decide,yes)
            async let reject = left.send(decide,no)
            let (a,b) = try await (accept,reject)
            #expect([a,b].compactMap { $0["status"]?.intValue }.sorted() == [200,409])
            let after = try await right.send(path + "?pending=1")
            #expect(after["value"]?["approver"]?.uuid == (a["status"] == .int(200) ? second : first))
            #expect(try await left.send(decide,yes)["status"] == .int(409))

            let task = UUID(), id = UUID()
            let service = "tasks/" + task.uuidString + "/service-approval"
            let prompt = ServiceApprovalPrompt(id:UUID(),operationID:id,provider:"Synthetic",account:"Test",
                tool:"read",message:"private",question:"Proceed?",choices:[
                    .init(id:"allow",label:"Once",persistent:false,denies:false),
                    .init(id:"deny",label:"No",persistent:false,denies:true)],expiresAt:.now.addingTimeInterval(30))
            let store = f.service.store
            try await store.update { state in
                state.components.receipts[id] = .object(["status":.string("dispatching"),"task":.id(task),
                    "device":.id(first),"executionDevice":.id(first),"approver":.id(first)])
            }
            let address = ServiceApprovals.Address(store,task:task,device:first)
            let pending = Task { try await ServiceApprovals.shared.ask(prompt,at:address,check:{}) }
            defer { pending.cancel() }
            for _ in 0..<100 {
                if await ServiceApprovals.shared.prompt(at:address) != nil { break }
                try await Task.sleep(for:.milliseconds(10))
            }
            #expect(try await left.send(service)["value"]?["prompt"]?["id"]?.uuid == prompt.id)
            #expect(try await right.send(service)["value"]?["prompt"] == nil)
            let card = try await right.send(service + "?pending=1")
            #expect(card["value"]?["promptID"]?.uuid == prompt.id && card["value"]?["prompt"] == nil)
            #expect(try await right.send(service + "?promptID=" + UUID().uuidString)["value"]?["prompt"] == nil)
            let details = try await right.send(service + "?promptID=" + prompt.id.uuidString)
            #expect(details["value"]?["prompt"]?["message"] == .string("private"))
            let reply = try CJ.encoding(ServiceApprovalAnswer(id:prompt.id,operationID:id,choice:"allow"))
            let forged = CJ.object((reply.objectValue ?? [:]).merging(["device":.id(first)]) { _,v in v })
            #expect(try await right.send(service,forged)["status"] == .int(400))
            #expect(try await right.send(service,reply)["status"] == .int(200))
            #expect(try await pending.value?.device == second)
            #expect(try await left.send(service,reply)["status"] == .int(409))
            #expect(try await left.send("devices/" + second.uuidString,method:"DELETE")["status"] == .int(200))
            #expect(try await right.send(path + "?review=1")["status"] == .int(401))
            #expect(try await right.send(service,reply)["status"] == .int(401))
        }
    }
    @Test func onlyInitiatorCollectsPeerApprovedTranslation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await ModelHostTests.Fixture(root)
        let model = ModelProfile(name:"Demo",kind:.mock,endpoint:"",model:"translation-fixture")
        try await f.service.store.update { $0.app.models.append(model) }
        try await exchange(f.service) { left,right,first,second in
            let path = "components/manage", key = UUID()
            let common: [String:CJ] = ["area":.id(f.page.area),"binding":.id(f.page.id),
                "version":.int(f.page.version),"hostCapabilities":HostCapability.advertisement]
            let input: CJ = .object(["model":.id(model.id),"destination":.string("local"),
                "source":.string("en"),"target":.string("zh-Hans"),"tone":.string("neutral"),"maxOutputTokens":.int(256),
                "text":.string("Welcome {{person}}"),"selection":.array([.string("t0")]),
                "glossary":.array([.object(["source":.string("Welcome"),"target":.string("欢迎")])])])
            let invoke = common.merging(["action":.string("invoke"),"requestID":.id(key),
                 "operation":.string("translate"),"readOnly":.bool(false),"input":input]) { _,v in v }
            let pending = try await left.send(path,.object(invoke))
            #expect(pending["value"]?["status"] == .string("waiting"))
            func action(_ fields:[String:CJ]) -> CJ {
                var message = common
                message["action"] = .string("approve")
                message["approval"] = .id(key)
                return .object(message.merging(fields) { _,v in v })
            }
            let pickup = action(["pickup":.bool(true)])
            let details = try await right.send(path,action(["inspect":.bool(true)]))
            let digest = try #require(details["value"]?["reviewDigest"])
            let approved = try await right.send(path,action(["allow":.bool(true),"reviewDigest":digest]))
            #expect(approved["value"]?["status"] == .string("ok") && approved["value"]?["data"] == nil)
            #expect(try await right.send(path,pickup)["status"] == .int(403))
            let collected = try await left.send(path,pickup)
            #expect(collected["value"]?["data"]?["items"]?.list.first?["text"] == .string("欢迎 {{person}}"))
            #expect(try await left.send(path,pickup)["value"]?["data"] == nil)
            let state = await f.service.store.snapshot()
            #expect(state.components.receipts[key]?["device"]?.uuid == first)
            #expect(state.components.receipts[key]?["approver"]?.uuid == second)
            #expect(state.app.metrics.requests == 1)

            // A receipt can outlive its initiator. It must not invalidate the
            // reviewer session or expose the result when revisited.
            #expect(try await right.send("devices/" + first.uuidString, method: "DELETE")["status"] == .int(200))
            let stale = try await right.send(path, action(["inspect": .bool(true)]))
            #expect(stale["status"] == .int(409))
            #expect(stale["value"]?["data"] == nil && stale["value"]?["review"] == nil)
            #expect(try await left.send(path, pickup)["status"] == .int(401))
            #expect(try await right.send("state")["status"] == .int(200))
            #expect(await f.service.store.snapshot().app.metrics.requests == 1)
        }
    }

}
#endif
