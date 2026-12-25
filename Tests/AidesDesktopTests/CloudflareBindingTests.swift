import AidesCore
import XCTest
@testable import AidesDesktop

@MainActor
final class CloudflareBindingTests: XCTestCase {
    private let id = String(repeating:"a",count:32)
    private let zone = String(repeating:"b",count:32)
    private let entry = CloudflareConnection.entry

    private func operation(_ key: String) -> ComponentJSON {
        let capability = key == "status" ? "account" : key == "refresh" ? "sync" : "service"
        let action = ["status":"status","refresh":"refresh","dnscreate":"create","dnsupdate":"update",
                      "dnsdelete":"delete","purge":"update"][key] ?? "read"
        return .object(["id":.string(key),"connection":.string(entry),"execution":.object([
            "adapter":.string("host"),"version":.number(1),"capability":.string(capability),
            "action":.string(action),"profile":.object(["id":.string(entry)])])])
    }

    private func permitted(_ target: String, _ scopes: [String], method: String = "token",
                           official: Bool = true, installation: String = "demo") -> Set<String> {
        let keys = ["status","zones","zone","settings","certificates","dns","traffic","security","workerstats",
                    "workers","versions","deployments","pages","pagedeployments","buckets","usage","refresh",
                    "dnscreate","dnsupdate","dnsdelete","purge","unknown"]
        let definition = ComponentJSON.object(["connections":.array([.object([
            "id":.string(entry),"origin":.string(CloudflareConnection.origin)])]),
            "operations":.array(keys.map(operation))])
        let binding = ComponentJSON.object(["connection":.string("account"),"installation":.string("demo"),
            "entry":.string(entry),"resources":.array([.string(target)])])
        let row = ComponentJSON.object(["id":.string("account"),"method":.string(method),"entry":.string(entry),
            "declaration":.string(entry),"origin":.string(CloudflareConnection.origin),
            "installation":.string(installation),"scopes":.array(scopes.map(ComponentJSON.string))])
        return CloudflareBinding.permitted(definition,binding:binding,account:row,official:official)
    }

    func testReadOnlyNeverOffersChangesOrUnrelatedServices() {
        let target = id + "/" + zone
        let read = ["account.read","zone.read","dns.read"]
        XCTAssertEqual(permitted(id,read,method:"oauth"),["status","zones"])
        XCTAssertEqual(permitted(target,read,method:"oauth"),["zone","dns"])
        XCTAssertEqual(permitted(target,["zone.read"]),["zone"])
        XCTAssertEqual(permitted(target,["zone.read","dns.read"]),["zone","dns"])
        XCTAssertEqual(permitted(target,read + ["dns.write"]),["zone","dns","dnscreate","dnsupdate","dnsdelete"])
        XCTAssertTrue(permitted(target,read + ["dns.write"],method:"oauth").isEmpty)
        XCTAssertTrue(permitted(target,read,method:"oauth",official:false).isEmpty)
        XCTAssertTrue(permitted(target,read,installation:"another").isEmpty)
        XCTAssertTrue(permitted(id + "/worker/demo",read,method:"oauth").isEmpty)
    }

    func testAdvancedTokenTargetsAndInvalidSelectors() {
        let all = CloudflareConnection.permissions
        XCTAssertEqual(permitted(id,all),["status","zones","workers","pages","buckets"])
        XCTAssertEqual(permitted(id + "/worker/demo",all),["workerstats","refresh","versions","deployments"])
        XCTAssertEqual(permitted(id + "/pages/demo",all),["pagedeployments"])
        XCTAssertEqual(permitted(id + "/r2/example",all),["usage"])
        XCTAssertEqual(permitted(id + "/" + zone,all),["zone","settings","certificates","dns","traffic","security",
            "refresh","dnscreate","dnsupdate","dnsdelete","purge"])
        for invalid in ["",id.uppercased(),id + "/",id + "/r2/../name",id + "/bad/name",id + "/worker/é"] {
            XCTAssertTrue(permitted(invalid,all).isEmpty)
        }
        XCTAssertNil(CloudflareBinding.Target(resources:[id,zone]))
        let op = operation("dns")
        XCTAssertFalse(CloudflareBinding.declared(op.updating("execution",op["execution"]?.updating("action",.string("update")))))
    }

    func testSwitchClearsGrantsAndResource() {
        var draft = BindingDraft(existing:.object(["connection":.string("old"),"operations":.array([.string("dns")]),
            "eligible":.bool(true),"resources":.array([.string(id)])]))
        draft.selectCloudflareAccount("old")
        XCTAssertTrue(draft.value.flag("eligible"))
        draft.selectCloudflareAccount("new")
        XCTAssertFalse(draft.value.flag("eligible"))
        XCTAssertTrue(draft.value.strings("resources").isEmpty)
        XCTAssertTrue(draft.value.strings("operations").isEmpty)
    }
}

extension CloudflareBindingTests {
    func testOnlyHostSummaryAndCredentialStatusUseLabels() throws {
        let source = ComponentJSON.object(["id":.string("info"),"operation":.string("status")])
        let text = ComponentJSON.object(["type":.string("text"),"source":.string("info"),"fields":.array([.string("status")])])
        let action = ComponentJSON.object(["id":.string("load"),"operation":.string("zones")])
        let summary = ComponentJSON.object(["type":.string("result"),"action":.string("load"),"itemsKey":.string("summary"),
                                            "fields":.array([.string("status")])])
        let spec = ComponentJSON.object(["presentationVersion":.number(4),"title":.string("Cloudflare"),
            "dataSources":.array([source]),"actions":.array([action]),"layout":.array([text,summary])])
        let en = ComponentJSON.object(["ui.status.connected":.string("Credential available"),"ui.status.partial":.string("Partial results")])
        let zh = ComponentJSON.object(["ui.status.connected":.string("本地凭据可用")])
        let page = try ComponentPage(spec,tables:["en":en,"zh-Hans":zh],preferences:["zh-Hans"])
        func display(_ node: ComponentJSON, _ value: String) -> String {
            let labels = CloudflareBinding.labels(node,page:page,action:"load",operations:["status","zones"])
            return PageColumn("status",in:node,page:page,resultLabels:labels ?? [:]).display(.string(value))
        }
        XCTAssertEqual(display(text,"connected"),"本地凭据可用")
        XCTAssertEqual(display(summary,"partial"),"Partial results")
        XCTAssertEqual(display(summary.updating("itemsKey",.string("items")),"partial"),"partial")
        XCTAssertEqual(display(text,"partial"),"partial")
        XCTAssertNil(CloudflareBinding.labels(text,page:page,action:nil,operations:["zones"]))
        XCTAssertNil(CloudflareBinding.labels(summary,page:page,action:"other",operations:["zones"]))
    }
}
