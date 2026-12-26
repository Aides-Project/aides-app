import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ServiceAccountFormTests {
    private func choice(_ source: ComponentServiceSource) -> ComponentJSON {
        .object(["id":.string(source.id),"origin":.string(source.origin)])
    }

    @Test func manualGrantRequiresHostScopeAndExactService() throws {
        for id in ["zotero","toggl","wordpress","homehistory","paperless","immich","reader","readwise","raindrop",
                   "openalex","pubmed","usda","aeroapi","tmdb","googlebooks","youtubepublic"] {
            let source = try #require(ComponentServiceSource.source(id))
            let read = ["immich":"albums.read","wordpress":"posts.read","paperless":"documents.read","reader":"documents.read","readwise":"highlights.read","zotero":"library.read","raindrop":"bookmarks.read"][id] ?? "read"
            var draft = ComponentAccountDraft(name:"Work",scopeText:read)
            draft.prepareService(source)
            if source.needsLogin { draft.subject = id == "wordpress" ? "editor" : "42" }
            else { #expect(UUID(uuidString:draft.subject) != nil) }
            if source.bound {
                draft.endpoint = "https://instance.example:8043/tenant"
                draft.privateNetwork = true
            }
            func fields(_ offered: [String]) -> ComponentClient.Payload? {
                draft.fields(installation:"fixture",entry:id,choices:[choice(source)],replacing:nil,manualScopes:offered)
            }
            #expect(fields([]) == nil)
            #expect(fields(["write"]) == nil)
            let payload = try #require(fields([read,"write"]))
            #expect(payload["method"] == .string(source.method))
            #expect(payload["secret"] == nil)
            #expect(payload["endpoint"] == (source.bound ? .string(draft.endpoint) : nil))
            #expect(payload["privateNetwork"] == (source.bound ? .bool(true) : nil))
            draft.endpoint = source.bound ? "" : "https://another.example"
            #expect(fields([read]) == nil)
            draft.method = "oauth"
            #expect(fields([read]) == nil)
        }
        for bad in ["http://instance.example","https://name:pass@instance.example","https://wordpress.invalid",
                    "https://instance.example/api","https://instance.example/wp-json","https://instance.example?token=bad",
                    "https://graph.microsoft.com","https://api.zotero.org","https://instance.example/../tenant"] {
            #expect(!ComponentServiceSource.validInstance(bad))
        }
    }

    @Test func replacementOnlyNarrowsOriginalGrant() throws {
        let source = try #require(ComponentServiceSource.source("paperless"))
        let id = UUID().uuidString
        let prior = ComponentJSON.object(["id":.string(id),"origin":.string(source.origin),"method":.string("token"),
            "entry":.string(source.id),"declaration":.string(source.id),"installation":.string("fixture"),
            "scopes":.array([.string("documents.read")])])
        var draft = ComponentAccountDraft(scopeText:"documents.read")
        func fields() -> ComponentClient.Payload? {
            draft.fields(installation:"fixture",entry:source.id,choices:[choice(source)],replacing:prior,manualScopes:["documents.read","documents.upload"])
        }
        let result = try #require(fields())
        #expect(result["connection"] == .string(id))
        #expect(Set(result.keys) == ["connection","scopes"])
        draft.scopeText = "documents.read, documents.upload"
        #expect(fields() == nil)
        draft.scopeText = "documents.read"
        draft.endpoint = "https://other.example"
        #expect(fields() == nil)
    }

    @Test func prerequisitesAreExplicitAndNeverGrantThemselves() {
        var draft = ComponentAccountDraft(scopeText:"write")
        for id in ["googlecalendar","googletasks","youtube","mstodo","outlookcalendar","onenote","todoist"] {
            #expect(draft.missingServiceScopes(id) == ["read"])
            #expect(draft.scopes == ["write"])
        }
        draft.scopeText = "read, write"
        #expect(draft.missingServiceScopes("mstodo").isEmpty)
        draft.scopeText = "files.content.read"
        #expect(draft.missingServiceScopes("dropbox") == ["account_info.read","files.metadata.read"])
    }

    @Test func dedicatedAndSignedSourcesDisallowTypedFallback() {
        for id in ["googlecalendar","googletasks","googledocs","googlesheets","googleslides","googlebookslibrary",
                   "googlecalendaragent","googlesheetsagent","youtube","mstodo","outlookcalendar","onenote",
                   "homeassistant","linear","linearagent","todoist","dropbox","airtable","zoom"] {
            let draft = ComponentAccountDraft(name:"Work",declaration:id,subject:"test",scopeText:"read")
            let choices: [ComponentJSON] = [.object(["id":.string(id),"origin":.string("https://example.org")])]
            #expect(draft.browserRequired(entry:id,choices:choices))
            #expect(draft.fields(installation:"fixture",entry:id,choices:choices,replacing:nil,manualScopes:["read"]) == nil)
        }
    }

    @Test func mcpEndpointAndPrivateFlagAreBoundToReviewedAuthority() throws {
        let source = try #require(ComponentServiceSource.source("homeassistant"))
        let base = "https://house.example:8123/tenant"
        let profile = ComponentJSON.object(["id":.string(source.id),"origin":.string(source.origin),
            "declaration":.string(source.id),"verifiesIdentity":.bool(true),"mcp":.bool(true),"issuer":.string(base),
            "resource":.string(base + "/api/mcp/assist"),"authorizationURL":.string(base + "/auth/authorize"),
            "callbackPath":.string("/oauth/homeassistant"),"scopes":.array([.string("assist.read")]),
            "externalScopes":.array([.string("read")]),"scopeMap":.object(["assist.read":.string("read")])])
        var draft = ComponentAccountDraft(name:"Home",scopeText:"assist.read",endpoint:base,privateNetwork:true)
        draft.prepareService(source)
        func fields() -> ComponentClient.Payload? {
            draft.fields(installation:"fixture",entry:source.id,choices:[choice(source)],replacing:nil,reviewedProfile:profile)
        }
        let payload = try #require(fields())
        #expect(payload["method"] == .string("oauth"))
        #expect(payload["subject"] == .string("oauth"))
        #expect(payload["endpoint"] == .string(base))
        #expect(payload["privateNetwork"] == .bool(true))
        draft.endpoint = "https://house.example:8123/another"
        #expect(fields() == nil)
    }

    @Test func manualDiscoveryIgnoresMalformedHostScopes() async throws {
        let workspace = ComponentJSON.string(UUID().uuidString)
        for list: ComponentJSON in [.array([.string("read")]), .array([.string("read"),.number(2)]),
                                   .array([.string("read"),.string("read")]), .null] {
            let client = ComponentClient(area:nil) { input in
                if input["action"] == .string("catalog") {
                    return .object(["revision":.number(2),"workspaceID":workspace,"installations":.array([])])
                }
                if input["action"] == .string("revision") {
                    return .object(["revision":.number(2),"workspaceAccounts":.bool(true)])
                }
                return .object(["clientCallback":.bool(true),"profiles":.array([]),"manualScopes":list])
            }
            await client.refresh(force:true)
            let result = try await ComponentAccountAccess.discover(client:client,installation:"fixture",entry:"reader",
                workspace:workspace,local:false,standard:true)
            #expect(result.manualScopes == (list == .array([.string("read")]) ? ["read"] : []))
        }
    }
}
