import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectRowSelectionTests {
    typealias Selection = ProjectRowSelection
    let version = ComponentJSON.string(String(repeating: "a", count: 64))
    let jira = "jira.10000000-0000-0000-0000-000000000001.12"
    let trello = "trello.000000000000000000000001.000000000000000000000002"

    func view(_ profile: String) -> ComponentJSON {
        .object(["kind":.string("view"),"entry":.string(profile),"enabled":.bool(true)])
    }

    func action(_ name: String, _ keys: [String]) -> ComponentJSON {
        let input = Dictionary(uniqueKeysWithValues: keys.map { ($0,ComponentJSON.string("$state." + $0)) })
        return .object(["id":.string(name),"operation":.string(name),"input":.object(input)])
    }

    func sample(_ profile: String) throws -> (ComponentActionForm,ComponentJSON,ComponentJSON) {
        let resource = profile == "asana" ? "asana.1.2" : profile == "jira" ? jira : trello
        var keys = ["resource","zone","member","through","page","period"]
        if profile != "jira" { keys.append("section") }
        if profile == "asana" { keys.append("also") }
        let list = action(try #require(Selection.lists[profile]), keys)
        var fields = ComponentJSON.object(Dictionary(uniqueKeysWithValues: keys.map { ($0,ComponentJSON.string("")) }))
        fields = fields.updating("resource",.string(resource)).updating("selected",.bool(false))
            .updating("previous",.string("")).updating("version",.string("")).updating("id",.string(""))
            .updating("message",.string("old")).updating("targetMember",.string("old"))
        if profile == "asana" { fields = fields.updating("also",.string("3")) }
        var form = ComponentActionForm(fields: fields)
        _ = try form.begin(list,row:.null,data:[:])
        let id = profile == "trello" ? "000000000000000000000003" : "9"
        var row = ComponentJSON.object(["id":.string(id),"version":version,"title":.string("$state.message")])
        if profile == "asana" { row = row.updating("projectResource",.string("asana.1.3")) }
        form.result = .object(["resource":.string(resource),"status":.string("partial"),"items":.array([row])])
        return (form,list,row)
    }

    @Test(arguments: ["asana","jira","trello"])
    func explicitSelectionAndInvalidation(_ profile: String) throws {
        let (original,list,row) = try sample(profile)
        let binding = view(profile)
        var form = original
        let granted = try #require(Selection.resources(profile:profile,fields:form.fields))
        let chosen = Selection.fill(&form,binding:binding,action:list,granted:granted,index:0,row:row)
        #expect(chosen && form.fields.flag("selected"))
        #expect(form.fields["id"] == row["id"] && form.fields["version"] == version)
        #expect(form.fields.text("previous") == "$state.message")
        #expect(form.fields.text("message").isEmpty && form.fields.text("targetMember").isEmpty)
        #expect(form.edited.isEmpty && form.actionID == nil && form.result == nil && form.submittedFields == nil)
        if profile == "asana" {
            #expect(form.fields.text("resource") == "asana.1.3" && form.fields.text("projectResource") == "asana.1.3")
            #expect(form.fields.text("also").isEmpty)
        }
        let approved = Selection.permits("comment",binding:binding,form:&form)
        #expect(approved)
        let edited = form.fields.updating("message",.string("private"))
        let forged = edited.updating("id",.string("17")).updating("version",.string("invalid"))
        #expect(Selection.edit(forged,previous:edited,binding:binding) == edited)
        for key in ["period","resource","zone","member","through","page","section","also"] {
            let next = Selection.edit(edited.updating(key,.string("changed")),previous:edited,binding:binding)
            #expect(!next.flag("selected") && next.fieldID.isEmpty && next.text("previous").isEmpty)
            #expect(next.text("message").isEmpty && next.text("version").isEmpty)
        }
        var refreshed = form
        let allowed = Selection.permits(list.fieldID,binding:binding,form:&refreshed)
        #expect(allowed && !refreshed.fields.flag("selected"))
        _ = try form.begin(action("comment",["id","previous","version"]),row:.null,data:[:])
        Selection.received(&form,binding:binding)
        let repeated = Selection.permits("comment",binding:binding,form:&form)
        #expect(!repeated && form.fields.text("version").isEmpty)
    }

    @Test(arguments: ["revoked","otherSource","otherSite","alias","expired","duplicate","changed","retarget","forged","row"])
    func cannotReuse(_ change: String) throws {
        var (form,list,row) = try sample("jira")
        var granted: Set<String> = [jira]
        var binding = view("jira")
        switch change {
        case "revoked": granted.removeAll()
        case "otherSource": binding = view("asana")
        case "otherSite": form.result = form.result?.updating("resource",.string("jira.20000000-0000-0000-0000-000000000001.12"))
        case "alias": list = list.updating("operation",.string("comments"))
        case "expired": Selection.reset(&form,binding:binding)
        case "duplicate": form.result = form.result?.updating("items",.array([row,row]))
        case "changed": row = row.updating("title",.string("stale"))
        case "retarget": list = list.updating("input",.object(["resource":.string(jira)]))
        case "forged": form.result = form.result?.updating("status",.string("offline"))
        case "row":
            let output = form.result
            _ = try form.begin(list,row:row,data:[:])
            form.result = output
        default: break
        }
        let before = form.fields
        let chosen = Selection.fill(&form,binding:binding,action:list,granted:granted,index:0,row:row)
        #expect(!chosen && form.fields == before)
    }

    @Test func independentAsanaGrantsAndCreateScope() throws {
        var (form,list,row) = try sample("asana")
        let binding = view("asana")
        let granted: Set<String> = ["asana.1.2","asana.1.3","asana.2.3"]
        let denied = Selection.fill(&form,binding:binding,action:list,granted:["asana.1.2"],index:0,row:row)
        #expect(!denied)
        row = row.updating("projectResource",.string("asana.2.3"))
        form.result = form.result?.updating("items",.array([row])).updating("projectVersion",version)
        let crossWorkspace = Selection.fill(&form,binding:binding,action:list,granted:granted,index:0,row:row)
        #expect(!crossWorkspace)
        for id in ["sections","create","move"] {
            let allowed = Selection.permits(id,binding:binding,form:&form)
            #expect(!allowed)
        }
    }

    @Test func explicitMemberAndSectionUsePairedNames() throws {
        for name in ["members","sections"] {
            let (original,_,_) = try sample("trello")
            var form = original
            form.fields = form.fields.updating("selected",.bool(true)).updating("composing",.bool(true))
            let request = action(name,["resource"])
            _ = try form.begin(request,row:.null,data:[:])
            let row = ComponentJSON.object(["id":.string("000000000000000000000004"),"title":.string("Same name")])
            form.result = .object(["resource":.string(trello),"status":.string("ok"),"items":.array([row])])
            let chosen = Selection.fill(&form,binding:view("trello"),action:request,granted:[trello],index:0,row:row)
            let target = name == "members" ? "targetMember" : "targetSection"
            #expect(chosen && form.fields[target] == row["id"] && form.fields[target + "Name"] == row["title"])
            #expect(form.result == nil)
        }
    }
}

extension ProjectRowSelectionTests {
    @MainActor private final class Catalog {
        var state: ComponentJSON = .null
        var otherRequests = 0
        let area = UUID()
        lazy var client = ComponentClient(area:area) { [unowned self] payload in
            guard payload["action"] == .string("catalog") else {
                self.otherRequests += 1
                throw ServerError.invalidResponse
            }
            return self.state
        }
    }

    /// Run against an unpacked project-management component, not a second
    /// hardcoded copy of the package's templates, result columns and locales.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PROJECT_MANAGEMENT"] != nil),
          arguments: ["asana","trello","jira"])
    func packagedViewsAndLease(_ profile: String) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_PROJECT_MANAGEMENT"])
        func json(_ file: String) throws -> ComponentJSON {
            let data = try Data(contentsOf: URL(fileURLWithPath:path).appending(path:file + ".json"))
            return try JSONDecoder().decode(ComponentJSON.self,from:data)
        }
        let tables = try ["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")]
        let page = try ComponentPage(json("views/" + profile),tables:tables,preferences:["zh-Hans"])
        let connector = try UnpackedComponentFixture(at: URL(filePath: path)).connector(profile)
        let names = connector.items("operations").map(\.fieldID)
        let purposes = Dictionary(uniqueKeysWithValues:names.map { ($0,ComponentJSON.array([.string("display")])) })
        let actions = ComponentJSON.array(names.map(ComponentJSON.string))
        let (sample,_,row) = try sample(profile)
        let resources = try #require(Selection.resources(profile:profile,fields:sample.fields))
        let host = Catalog()
        let area = ComponentJSON.string(host.area.uuidString)
        let accountID = UUID().uuidString
        let scopes = profile == "asana" ? ["users.read","projects.read","workspaces.read","tasks.read"] : ["read","users"]
        let account = ComponentJSON.object(["id":.string(accountID),"name":.string("Shared name"),
            "entry":.string(profile),"declaration":.string(profile),"installation":.string("app"),
            "origin":.string(connector.items("connections").first?.text("origin") ?? ""),
            "method":.string(profile == "trello" ? "token" : "oauth"),
            "scopes":.array(scopes.map(ComponentJSON.string)),"serviceOperations":actions])
        let source = ComponentJSON.object(["id":.string("source"),"area":area,"entry":.string(profile),
            "kind":.string("connector"),"enabled":.bool(true),"version":.number(2),"operations":actions,
            "installation":.string("app"),"connection":.string(accountID),
            "resources":.array(resources.sorted().map(ComponentJSON.string))])
        let binding = view(profile).updating("area",area).updating("connector",.string("source"))
            .updating("connectorVersion",.number(2)).updating("installation",.string("app")).updating("id",.string("view"))
        let package = ComponentJSON.object(["id":.string("app"),"generation":.string(UUID().uuidString),
            "manifest":try json("component"),"connectors":.object([profile:connector.updating("purposeUses",.object(purposes))])])
        let catalog = ComponentJSON.object(["workspaceID":.string(UUID().uuidString),"revision":.number(1),
            "installations":.array([package]),"connections":.array([account]),"bindings":.array([binding,source]),
            "accountAccess":.object([accountID:.object(["status":.string("active")])])])
        host.state = catalog
        await host.client.refresh(force:true)
        let lease = try #require(ComponentServiceDraft(host.client,binding:binding,page:page))
        let id = try #require(Selection.lists[profile])
        let action = try #require(page.action(id))
        let granted = Selection.grants(action,binding:binding,page:page,client:host.client,lease:lease)
        #expect(granted == resources)
        for name in ["detail","members","sections"] {
            if let request = page.action(name) {
                #expect(Selection.grants(request,binding:binding,page:page,client:host.client,lease:lease) == resources)
            }
        }
        var fields = try #require(page.content["state"])
        fields = fields.updating("resource",sample.fields["resource"])
        if profile == "asana" { fields = fields.updating("also",sample.fields["also"]) }
        var form = ComponentActionForm(fields:fields)
        _ = try form.begin(action,row:.null,data:[:],page:page)
        form.result = sample.result
        #expect(Selection.preservesResult(form,binding:binding,client:host.client,page:page))
        let filled = Selection.fill(&form,binding:binding,action:action,granted:granted,index:0,row:row)
        #expect(filled)
        let detail = try #require(page.action("detail"))
        let input = try form.begin(detail,row:.null,data:[:],page:page)
        #expect(input["id"] == row["id"] && input["resource"] == (row["projectResource"] ?? fields["resource"]))
        #expect(!lease.current(host.client,binding:binding,page:page,online:false))
        let other = account.updating("id",.string(UUID().uuidString))
        let swaps = [
            catalog.updating("workspaceID",.string(UUID().uuidString)),
            catalog.updating("connections",.array([other]))
                .updating("bindings",.array([binding,source.updating("connection",other["id"])]))
                .updating("accountAccess",.object([other.fieldID:.object(["status":.string("active")])])),
            catalog.updating("accountAccess",.object([accountID:.object(["status":.string("disconnected")])])),
            catalog.updating("connections",.array([account.updating("serviceOperations",.array([]))])),
            catalog.updating("bindings",.array([binding,source.updating("resources",.array([]))])),
            catalog.updating("bindings",.array([binding,source.updating("dataPurposes",.array([]))])),
            catalog.updating("installations",.array([package.updating("generation",.string(UUID().uuidString))])),
            catalog.updating("revision",.number(2))
        ]
        for state in swaps {
            host.state = state
            await host.client.refresh(force:true)
            #expect(!lease.current(host.client,binding:binding,page:page,online:true))
            #expect(Selection.grants(action,binding:binding,page:page,client:host.client,lease:lease).isEmpty)
        }
        #expect(host.otherRequests == 0)
    }
}
