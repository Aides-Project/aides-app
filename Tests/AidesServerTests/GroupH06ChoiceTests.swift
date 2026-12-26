import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH06ChoiceTests {
    private let workspace = UUID(), installation = UUID(), connection = UUID()
    private var query: [String:CJ] {
        ["action":.string("catalog"),"workspaceID":.id(workspace),"area":.id(UUID()),"revision":.int(7),
         "installation":.id(installation),"connection":.id(connection),"mastodonChoice":.string("display")]
    }

    @Test func selectorOnlyForApprovedActiveIdentityAndPurpose() throws {
        let request = query
        let choice = try MastodonBindingChoice(.object(request))
        let row: [String:CJ] = [
            "id":.id(connection), "generation":.id(UUID()), "workspace":.id(workspace), "owner":.id(UUID()),
            "installation":.id(installation), "entry":.string("mastodon"), "declaration":.string("mastodon"),
            "origin":.string("https://mastodon.invalid"), "name":.string("Private label"),
            "subject":.string("social.example.org:12"), "method":.string("oauth"),
            "endpoint":.string("https://social.example.org"), "privateNetwork":.bool(false),
            "permissions":.array([.string("profile")])]
        let account = try HostAccount.decode(.object(row))
        let result = try choice.projection(account:account,permitted:["preview"])
        #expect(result["resource"] == .string("mastodon.social.example.org.12"))
        #expect(Set(result.objectValue?.keys.map { $0 } ?? []) == ["area","workspaceID","revision","installation","connection","resource"])
        #expect(account.projection["resource"] == nil)
        #expect(throws:ComponentAdapterError.denied) { try choice.projection(account:account, permitted:[]) }
        let mismatches: [String:CJ] = ["workspace":.id(UUID()),"installation":.id(UUID()),"id":.id(UUID()),
            "subject":.string("oauth"), "endpoint":.string("https://other.example.org"), "privateNetwork":.bool(true),
            "permissions":.array([]),"entry":.string("other"),"expiresAt":.int(1)]
        for (key,value) in mismatches {
            var changed = row
            changed[key] = value
            let other = try HostAccount.decode(.object(changed))
            #expect(throws:ComponentAdapterError.denied) { try choice.projection(account:other,permitted:["preview"]) }
        }
        for (key,value) in ["project":CJ.id(UUID()),"action":.string("page"),"mastodonChoice":.string("storage")] {
            var changed = request
            changed[key] = value
            #expect(throws:ComponentAdapterError.denied) { try MastodonBindingChoice(.object(changed)) }
        }
    }
}
