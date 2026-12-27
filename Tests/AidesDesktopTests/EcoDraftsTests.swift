import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct EcoDraftsTests {
    @Test func retainUserEditsOnly() throws {
        let input = ComponentJSON.object(["id":.string("draft"),"type":.string("input")])
        let action = ComponentJSON.object(["id":.string("create"),"operation":.string("create")])
        let page = try ComponentPage(.object(["title":.string("Form"), "layout":.array([input]),
            "state":.object(["new":.bool(true)]), "actions":.array([action])]))
        let binding = ComponentJSON.object(["configuration":.object(["resource":.string("work")])])
        var form = ComponentActionForm()
        for (name, type) in [("draft","input"), ("file","file"), ("ticket","picker"),
                             ("prefill","input"), ("resource","input"), ("other","input")] {
            var node = input.updating("id",.string(name)).updating("type",.string(type))
            if name == "ticket" { node = node.updating("source",.string("offers")) }
            if name == "prefill" { node = node.updating("initialField",.string("title")) }
            form.fields = form.fields.updating(name,.string("typed"))
            form.userEdited(node)
        }
        form.fields = form.fields.updating("other",.string("host")).updating("token",.string("secret"))
        _ = try form.begin(action,row:.object(["handle":.string("ticket")]),data:[:])
        form.result = .object(["digest":.string("digest")])
        form.discardSubmission(on:page,binding:binding)
        #expect(form.fields == .object(["draft":.string("typed"),"new":.bool(true),"resource":.string("work")]))
        #expect(form.submittedRow == nil && form.submittedFields == nil)
        #expect(form.result == nil && form.actionID == nil)
    }
}

extension EcoDraftsTests {
    @MainActor
    private final class Host {
        let area = UUID()
        let workspace = UUID()
        let approval = ComponentJSON.string(UUID().uuidString)
        var generation = ComponentJSON.string(UUID().uuidString)
        var accountID = "work"
        var accountState = "active"
        var allowed = true
        var revision = 1
        var failedPickup = false
        var requests = [ComponentJSON]()
        let definition: ComponentJSON
        let binding: ComponentJSON
        let operations: [ComponentJSON]
        let name: String

        init(name: String = "todoist", definition: ComponentJSON? = nil) {
            self.name = name
            let execution: ComponentJSON = .object(["adapter":.string("host"),"capability":.string("service"),
                "version":.number(1),"profile":.object(["id":.string(name)])])
            let fallback: [ComponentJSON] = ["read","create"].map { operation in
                .object(["id":.string(operation),"availability":.array([.string("view")]),
                         "execution":execution.updating("action",.string(operation))])
            }
            let ops = definition?.items("operations") ?? fallback
            operations = ops
            let displays = Dictionary(uniqueKeysWithValues: ops.map { ($0.fieldID, ComponentJSON.array([.string("display")])) })
            self.definition = (definition ?? .object(["operations":.array(ops)])).updating("purposeUses",.object(displays))
            binding = .object(["id":.string("form"),"area":.string(area.uuidString),"enabled":.bool(true),
                "kind":.string("view"),"entry":.string("form"),"installation":.string("app"),
                "version":.number(1),"connector":.string("source"),"connectorVersion":.number(3),
                "configuration":.object(["resource":.string("team")])])
        }

        var catalog: ComponentJSON {
            let names = ComponentJSON.array(operations.map { .string($0.fieldID) })
            let source = ComponentJSON.object(["id":.string("source"),"kind":.string("connector"),
                "installation":.string("app"),"entry":.string(name),"area":.string(area.uuidString),
                "enabled":.bool(true),"connection":.string(accountID),"version":.number(3),
                "operations":names,"resources":.array([.string("team")])])
            let account = ComponentJSON.object(["id":.string(accountID),"name":.string("Same name"),
                "entry":.string(name),"installation":.string("app"),"serviceOperations":allowed ? names : .array([])])
            let package = ComponentJSON.object(["id":.string("app"),"generation":generation,
                                                "connectors":.object([name:definition])])
            return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(Double(revision)),
                "installations":.array([package]),"bindings":.array([binding,source]),"connections":.array([account]),
                "accountAccess":.object([accountID:.object(["status":.string(accountState)])])])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] payload in
            if payload["action"] == .string("catalog") { return self.catalog }
            self.requests.append(.object(payload))
            guard payload["action"] == .string("approve"), payload["approval"] == self.approval,
                  payload["binding"] == self.binding["id"], payload["allow"] != .bool(true)
            else { throw ServerError.invalidResponse }
            if self.failedPickup { throw ServerError.response(status:403,message:"Revoked") }
            return .object(["status":.string("denied")])
        }
    }

    @Test(arguments: ["valid","expired","reconnect","scope","epoch","account","installation","page","project",
                      "binding","offline","edits","wrongStatus","extra","token","expiredRows","accessLost"])
    func authorizationAndExpiry(_ change: String) async throws {
        let host = Host()
        await host.client.refresh(force:true)
        let action = ComponentJSON.object(["id":.string("send"),"operation":.string("create")])
        let input = ComponentJSON.object(["id":.string("draft"),"type":.string("input")])
        let read = ComponentJSON.object(["id":.string("rows"),"operation":.string("read")])
        var page = try ComponentPage(.object(["title":.string("Draft"),"layout":.array([input]),
            "dataSources":.array([read]),"actions":.array([action])]))
        var binding = host.binding
        var now = Date.now
        let lease = try #require(ComponentServiceDraft(host.client,binding:binding,page:page,started:now))
        var form = ComponentActionForm(fields:.object(["draft":.string("private")]))
        form.userEdited(input)
        _ = try form.begin(action,row:.null,data:[:],page:page)
        var response = ComponentJSON.object(["status":.string("denied")])
        var data = ["rows":ComponentJSON.object(["items":.array([.object(["id":.string("row")])])])]
        switch change {
        case "offline": break
        case "expired": now = now.addingTimeInterval(86_400)
        case "reconnect": host.accountState = "disconnected"
        case "epoch": host.revision += 1
        case "scope": host.allowed = false
        case "account": host.accountID = "personal"
        case "installation": host.generation = .string(UUID().uuidString)
        case "page": page = try ComponentPage(page.content.updating("title",.string("Other")))
        case "project": host.client.chatProject = UUID()
        case "binding": binding = binding.updating("version",.number(2))
        case "edits": form.fields = form.fields.updating("draft",.string("new"))
        case "wrongStatus": response = response.updating("status",.string("unknown"))
        case "extra": response = response.updating("data",.string("stale"))
        case "token": data["rows"] = .object(["items":.array([.object(["handle":.string("private")])])])
        case "expiredRows": data["rows"] = .object(["expiresAt":.number(now.timeIntervalSince1970.rounded(.down))])
        case "accessLost":
            host.failedPickup = true
            let pending = ComponentJSON.object(["approval":host.approval,"pickup":.bool(true)])
            var lost = false
            let result = await host.client.pickup(pending,binding:binding,visible:{ true },interval:.zero,
                                                  accessLost:{ lost = true })
            #expect(lost && result?.text("status") == "unknown")
            #expect(host.requests.count == 1)
            return
        default: break
        }
        await host.client.refresh(force:true)
        let kept = lease.rejecting(response,client:host.client,binding:binding,page:page,online:change != "offline",
                                   form:&form,data:&data,now:now)
        #expect(kept == ["valid","token","expiredRows"].contains(change))
        #expect((form.fields["draft"] == .string("private")) == kept)
        #expect(form.result == nil && form.actionID == nil && form.submittedRow == nil && form.submittedFields == nil)
        #expect(data.isEmpty == (change != "valid"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_Q03_PACKS"] != nil))
    func fiveNativeFormsAndBothDecisionPaths() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_Q03_PACKS"])
        let examples = [("todoist","agenda","create",["new_title","new_due"]),
                        ("zoom","agenda","create",["subject","when"]), ("linear","issues","comment",["draft"]),
                        ("airtable","grid","update",["draft"]), ("dropbox","transfer","upload",["query"])]
        for (name, view, operation, fields) in examples {
            let archive = URL(filePath:root).appending(path:name+"-1.0.0.zip")
            let files = try OfficeArchive(Data(contentsOf:archive)).members
            func json(_ path: String) throws -> ComponentJSON {
                try JSONDecoder().decode(ComponentJSON.self, from:#require(files[path+".json"]))
            }
            let host = try Host(name:name,definition:UnpackedComponentFixture(files: files).connector(name))
            await host.client.refresh(force:true)
            let page = try ComponentPage(json("views/"+view),tables:["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")])
            #expect(page.editor == nil)
            let lease = try #require(ComponentServiceDraft(host.client,binding:host.binding,page:page))
            let action = try #require(page.action(operation))
            func controls(_ nodes: [ComponentJSON]) -> [ComponentJSON] {
                nodes + nodes.flatMap { controls($0.items("children")) }
            }
            let nodes = controls(page.controls)
            for paired in [false,true] {
                var form = ComponentActionForm(fields:page.content["state"] ?? .object([:]))
                form.fields = form.fields.updating("resource",.string("team"))
                for key in fields {
                    let node = try #require(nodes.first { $0.fieldID == key })
                    form.fields = form.fields.updating(key,.string("typed-"+key))
                    form.userEdited(node)
                }
                let record = ComponentJSON.object(["id":.string("record"),"version":.string("v1"),"key":.string("A-1"),
                    "priority":.number(1),"assigneeId":.string("user"),"stateId":.string("open"),"cells":.array([])])
                let local = ComponentJSON.object(["handle":.string("old"),"name":.string("report")])
                let rows = ComponentJSON.object(["items":.array([record]),"resource":.string("team"),"projectVersion":.string("p1"),
                    "schema":.string("base"),"folder":.string("path"),"version":.string("v1")])
                var data = Dictionary(uniqueKeysWithValues: page.sources.map { ($0.fieldID,rows) })
                if name == "dropbox" {
                    data["list"] = .object(["items":.array([local]),"directory":.string("old")])
                    form.result = local.updating("digest",.string(String(repeating:"a",count:64)))
                }
                let row: ComponentJSON = name == "dropbox" ? local : (operation == "create" ? .null : record)
                _ = try form.begin(action,row:row,data:data,page:page)
                let refused: ComponentJSON
                if paired {
                    let pending = ComponentJSON.object(["pickup":.bool(true),"approval":host.approval])
                    let reply = await host.client.pickup(pending,binding:host.binding,visible:{ true },interval:.zero)
                    refused = try #require(reply)
                } else {
                    refused = try await host.client.pageRequest("approve",binding:host.binding,
                        fields:["approval":host.approval,"allow":.bool(false)])
                }
                let kept = lease.rejecting(refused,client:host.client,binding:host.binding,page:page,online:true,
                                           form:&form,data:&data)
                #expect(kept)
                for key in fields { #expect(form.fields[key] == .string("typed-"+key)) }
                #expect(form.result == nil && form.actionID == nil && form.submittedRow == nil && form.submittedFields == nil)
                if name == "dropbox" {
                    #expect(data["list"] == nil)
                    #expect(!ComponentActionForm.ready(action,result:form.result,data:data))
                } else {
                    #expect(data.values.contains(rows))
                }
            }
            #expect(host.requests.count == 2)
            #expect(host.requests.first?["allow"] == .bool(false))
            #expect(host.requests.last?["pickup"] == .bool(true) && host.requests.last?["allow"] == nil)
        }
    }
}
