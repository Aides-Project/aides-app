import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension GroupJiraFieldsTests {
    private func action(_ name: String) -> J {
        let keys = JiraFieldsAccess.inputs[name] ?? []
        let mappings = Dictionary(uniqueKeysWithValues: keys.map { ($0, J.string("$state." + $0)) })
        return .object(["id":.string(name), "operation":.string(name), "input":.object(mappings)])
    }

    @Test func onlyReviewedRowCanSupplyParameters() throws {
        let request = try #require(JiraFields.Read.types(resource).choices(output([type])).first)
        let response = screen([field("description", "text")])
        let editor = try #require(JiraFields(response, for:request))
        var form = ComponentActionForm(fields:.object(["resource": .string(resource), "title": .string("forged"),
                                                      "type": .string("9"), "formVersion": .string("stale")]))
        let read = try #require(ProjectNativeAction.selected(action("fields"), row:request.input, fields:form.fields))
        #expect(try form.begin(read,row:request.input,data:[:]) == request.input)
        form.result = response
        #expect(request.matches(form))
        let row = try #require(editor.submission(title:"$state.title",values:["description":"$state.type"]))
        let write = try #require(ProjectNativeAction.selected(action("create"), row:row, fields:form.fields))
        #expect(try form.begin(write,row:row,data:[:]) == row)
        #expect(form.result == nil && !request.matches(form))
        #expect(form.fields["title"] == .string("forged"))
        #expect(ProjectNativeAction.selected(action("create"),row:row.updating("resource",.string("different")),fields:form.fields) == nil)
        #expect(ProjectNativeAction.selected(action("create"),row:row.updating("typeName",nil),fields:form.fields) == nil)
        #expect(ProjectNativeAction.selected(action("create"),row:row.updating("project",.string("100")),fields:form.fields) == nil)
        _ = try form.begin(read,row:request.input,data:[:])
        form.result = response
        form.fields = form.fields.updating("page",.string("2"))
        #expect(!request.matches(form) && form.result == nil)
    }

    @Test func rejectForeignActionAndIncompletePresentation() {
        let fields = J.array(["id","title","kind","required","choices"].map(J.string))
        let result = J.object(["itemsKey":.string("items"), "type": .string("result"),"action": .string("fields"),"fields": fields])
        let reference = action("fields")
        #expect(JiraFieldsAccess.accepts(reference,result:result))
        #expect(!JiraFieldsAccess.accepts(reference.updating("operation",.string("create")),result:result))
        #expect(!JiraFieldsAccess.accepts(reference.updating("input",.object(["resource":.string("$state.resource"),
                                                                             "type":.string("$state.title")])),result:result))
        #expect(!JiraFieldsAccess.accepts(reference,result:result.updating("fields",.array([.string("id")]))))
        #expect(!JiraFieldsAccess.accepts(reference,result:result.updating("itemsKey",.string("other"))))
    }

    @Test func verifyReportedChange() {
        let created = issue.updating("type",.string("23"))
        let verified = output([created]).updating("verified",.bool(true))
        let input = J.object(["title": .string("Review"), "resource": .string(resource), "type": .string("23")])
        #expect(JiraFields.verified(verified,action:"create",submitted:input)?.key == "PROJ-1")
        #expect(JiraFields.verified(verified.updating("verified",nil),action:"create",submitted:input) == nil)
        #expect(JiraFields.verified(verified,action:"create",submitted:input.updating("type",.string("24"))) == nil)
        let change = J.object(["to": .string("Done"),"resource": .string(resource),
                               "id": .string("100"),"version": .string(hash)])
        let done = output([issue.updating("state",.string("Done"))]).updating("verified",.bool(true))
        #expect(JiraFields.verified(done,action:"transition",submitted:change)?.state == "Done")
        #expect(JiraFields.verified(verified,action:"transition",submitted:change) == nil)
        #expect(JiraFields.verified(done,action:"transition",submitted:change.updating("id",.string("101"))) == nil)
        #expect(JiraFields.verified(done,action:"transition",submitted:change.updating("version",issue["version"])) == nil)
    }

    @MainActor
    @Test(arguments: ["valid","readOnly","disabled","expired","disconnected","wrongAccount","wrongOrigin",
                      "otherSite","hidden","operationOff","wrongProfile","wrongSlot","wrongAction","oldBinding","widget","areaOff","otherArea","notMember","otherConnector"])
    func boundGrant(_ change: String) async throws {
        let area = UUID(), accountID = UUID().uuidString
        let names = J.array([.string("create")]), display = J.array([.string("display")])
        let view = J.object(["id":.string("issues"),"kind":.string(change == "widget" ? "widget" : "view"),
            "entry":.string("jira"),"installation":.string("package"),"area":.string(area.uuidString),
            "enabled":.bool(true),"version":.number(1),"connector":.string("source"),"connectorVersion":.number(3)])
        let source = J.object(["id":.string("source"),"kind":.string("connector"),"entry":.string("jira"),
            "installation":.string("package"),"area":.string(area.uuidString),"enabled":.bool(change != "disabled"),
            "version":.number(change == "oldBinding" ? 4 : 3),"connection":.string(accountID),"operations":names,
            "resources":.array([.string(resource)]),"expires":.number(change == "expired" ? 1 : 4_102_444_800),
            "resourcePurposes":.object([resource:change == "hidden" ? .array([]) : display])])
        let account = J.object(["id":.string(accountID),"entry":.string("jira"),"installation":.string("package"),
            "method":.string("oauth"),"declaration":.string(change == "wrongAccount" ? "confluence" : "jira"),
            "origin":.string(change == "wrongOrigin" ? "https://example.org" : "https://api.atlassian.com"),
            "scopes":.array((change == "readOnly" ? ["read"] : ["read","write"]).map(J.string)),
            "serviceOperations":change == "operationOff" ? .array([]) : names])
        let operation = J.object(["id":.string("create"),"availability":.array([.string("view")]),"connection":.string("jira"),
            "resources":.array([.string(change == "wrongSlot" ? "board" : "project")]),
            "execution":.object(["adapter":.string("host"),"version":.number(1),
                "action":.string(change == "wrongAction" ? "read" : "create"),"capability":.string("service"),
                "profile":.object(["id":.string(change == "wrongProfile" ? "asana" : "jira")])])])
        let definition = J.object(["operations":.array([operation]),"purposeUses":.object(["create":display])])
        let requires = J.array([.string(change == "otherConnector" ? "connector:trello" : "connector:jira")])
        let manifest = J.object(["views":.array([.object(["id":.string("jira"),"requires":requires])])])
        let members = J.array(change == "notMember" ? [] : [.string(area.uuidString)])
        let item = J.object(["id":.string("package"),"manifest":manifest,"memberAreas":members,"generation":.string(UUID().uuidString),"connectors":.object(["jira":definition])])
        let catalog = J.object(["memberships":.bool(true),"areaEnabled":.bool(change != "areaOff"),"workspaceID":.string(UUID().uuidString),"revision":.number(1),"installations":.array([item]),
            "bindings":.array([view,source]),"connections":.array([account]),
            "accountAccess":.object([accountID:.object(["status":.string(change == "disconnected" ? "disconnected" : "active")])])])
        let client = ComponentClient(area:change == "otherArea" ? UUID() : area) { request in
            guard request["action"] == .string("catalog") else { throw ServerError.invalidResponse }
            return catalog
        }
        await client.refresh(force:true)
        let result = J.object(["itemsKey":.string("items"), "type":.string("result"),"action":.string("create"),
                               "fields":.array(["id","key","title","state"].map(J.string))])
        let page = try ComponentPage(.object(["presentationVersion":.number(2),"title":.string("Jira"),
            "actions":.array([action("create")]),"layout":.array([result])]))
        let fields = J.object(["resource":.string(change == "otherSite" ?
            "jira.aaaaaaaa-1234-1234-abcd-123456789012.50" : resource)])
        let grant = JiraFieldsAccess(client,binding:view,page:page,fields:fields)
        #expect((grant?.operations.contains("create") == true) == (change == "valid"))
    }
}
