import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ServiceSourceTests {
    @Test func fixedOriginsAndIsolatedSubjects() throws {
        let entries = ["raindrop","zotero","readwise","reader","openalex","pubmed","usda","aeroapi","tmdb",
                       "toggl","googlebooks","youtubepublic","paperless","immich","wordpress","homeassistant","homehistory"]
        for id in entries {
            let source = try #require(ComponentServiceSource.source(id))
            #expect(ComponentServiceSource.reserves(source.origin.uppercased() + ".:443/path"))
            #expect(!ComponentServiceSource.reserves(source.origin + ".example.org"))
            #expect(ComponentOAuthService.required(entry:id, declaration:id, origin:source.origin) == (source.method == "oauth"))
            #expect(source.bound == ["wordpress","homeassistant","homehistory","paperless","immich"].contains(id))
        }
        #expect(ComponentServiceSource.source("ZOTERO") == nil)
        #expect(!ComponentServiceSource.reserves("https://www.googleapis.com"))
        let source = try #require(ComponentServiceSource.source("zotero"))
        #expect(source.validSubject("123"))
        for invalid in ["0001","-1","9\n","account@example.org","9999999999999999999"] {
            #expect(!source.validSubject(invalid))
        }
        let key = try #require(ComponentServiceSource.source("immich"))
        #expect(key.validSubject(UUID().uuidString))
        #expect(!key.validSubject("user@example.org"))
    }

    @Test func credentialFormats() {
        func permits(_ entry: String, _ subject: String, _ value: String) -> Bool {
            ManualConnectionPolicy.validSecret(value, declaration: entry, subject: subject)
        }
        #expect(!permits("homeassistant","oauth","example"))
        #expect(permits("homehistory",UUID().uuidString,"example"))
        #expect(!permits("homehistory","oauth","example"))
        #expect(!permits("wordpress","user:other","abcd abcd abcd abcd abcd abcd"))
        #expect(!permits("wordpress","user","password"))
        #expect(permits("wordpress","user","abcd abcd abcd abcd abcd abcd"))
        #expect(permits("wordpress","user","abcdabcdabcdabcdabcdabcd"))
        #expect(!permits("toggl","123","token:password"))
        #expect(permits("toggl","123","example"))
        #expect(!permits("paperless",UUID().uuidString,"test\r\nnext"))
        #expect(!permits("reader",UUID().uuidString,"Token demo"))
    }
}

struct ServiceSourceGrantTests {
    private func route(_ name: String, scope: String, write: Bool = false) -> ServiceRoute {
        ServiceRoute(profile:"paperless", operation:name, action:write ? "update" : "read",
                     origin:"https://paperless.invalid",endpoint:.bound,methods:["token"],
                     scopes:[scope],callers:["view"],inputs:["resource"])
    }

    private func operation(_ route: ServiceRoute, caller: String = "view") -> CJ {
        .object(["id":.string(route.operation), "availability":.array([.string(caller)]),
                 "connection":.string(route.profile),
                 "execution":.object(["adapter":.string("host"),"capability":.string("service"),
                    "action":.string(route.action),"profile":.object(["id":.string(route.profile)])])])
    }

    private func grant(_ catalog: [ServiceRoute], component: String = "paperless",
                       caller: String = "view", operations: [ServiceRoute]? = nil) throws -> ServiceSourceGrant {
        let source = try #require(ComponentServiceSource.source("paperless"))
        let definition = CJ.object([
            "connections":.array([.object(["id":.string(source.id),"origin":.string(source.origin)])]),
            "operations":.array((operations ?? catalog).map { operation($0,caller:caller) })
        ])
        return try ServiceSourceGrant(source:source,component:component,definition:definition,catalog:catalog)
    }

    private func account(_ changes: [String:CJ] = [:]) throws -> HostAccount {
        var fields: [String:CJ] = ["entry":.string("paperless"), "declaration":.string("paperless"),
            "origin":.string("https://paperless.invalid"), "method":.string("token"), "name":.string("Fixture"),
            "subject":.id(UUID()), "privateNetwork":.bool(false), "permissions":.array([.string("read")]),
            "endpoint":.string("https://example.org:4443/tenant")]
        for key in ["id","generation","workspace","installation","owner"] { fields[key] = .id(UUID()) }
        return try HostAccount.decode(.object(fields.merging(changes) { _, value in value }))
    }

    @Test func routeIntersectionAndOperationDowngrade() throws {
        let read = route("list",scope:"read")
        let write = route("edit",scope:"write",write:true)
        let approved = try grant([read,write])
        #expect(approved.scopes == ["read","write"])
        try approved.validate(account(),operation:operation(read))
        #expect(throws:ComponentAdapterError.denied) {
            try approved.validate(account(),operation:operation(write))
        }
        let readOnly = try grant([read,write],operations:[read])
        #expect(readOnly.scopes == ["read"])
        #expect(throws:ComponentAdapterError.denied) {
            try readOnly.validate(account(["permissions":.array([.string("read"),.string("write")])]))
        }
        #expect(throws:ComponentAdapterError.denied) { try grant([read,read]) }
        #expect(throws:ComponentAdapterError.denied) { try grant([],operations:[read]) }
        #expect(throws:ComponentAdapterError.denied) { try grant([read],component:"other") }
        #expect(throws:ComponentAdapterError.denied) { try grant([read],caller:"agent") }
    }

    @Test func rejectAliasedAndUnboundGrants() throws {
        let approved = try grant([route("list",scope:"read")])
        let invalid: [[String:CJ]] = [
            ["entry":.string("other")],["declaration":.string("immich")],["method":.string("appPassword")],
            ["origin":.string("https://example.org")],["endpoint":.null],
            ["endpoint":.string("https://paperless.invalid")],["endpoint":.string("https://api.zotero.org/private")],
            ["endpoint":.string("https://example.org/api")],["endpoint":.string("https://example.org/../tenant")],
            ["endpoint":.string("https://192.168.1.20")],["endpoint":.string("https://127.0.0.1")]
        ]
        for changes in invalid {
            #expect(throws:(any Error).self) { try approved.validate(account(changes)) }
        }
        try approved.validate(account(["endpoint":.string("https://192.168.1.20/tenant"),"privateNetwork":.bool(true)]))
        #expect(HostAccount.reservedService(entry:"other",declaration:"other",origin:"https://API.ZOTERO.ORG.:443"))
        #expect(HostAccount.reservedService(entry:"other",declaration:"todoist",origin:"https://example.org"))
        #expect(!HostAccount.reservedService(entry:"webdav",declaration:"webdav",origin:"https://webdav.invalid"))
    }
}

extension ServiceSourceGrantTests {
    @Test func selectedResourcesAreExplicitAndScopedToConnection() throws {
        func validate(_ entry: String, profile: String, resources: [String], connected: Bool = true) throws {
            let operation = CJ.object(["connection":.string(entry),"resources":.array([.string("service")]),
                "execution":.object(["profile":.object(["id":.string(profile)])])])
            let settings = CJ.object(["connection":connected ? .id(UUID()) : .null,
                "resources":.array(resources.map(CJ.string))])
            try ServiceSourceGrant.validateSelection(settings,operation:operation,entry:entry)
        }
        try validate("paperless",profile:"paperless",resources:["bank","receipts"])
        for resources in [[],["folder","folder"],[""],["a\nb"],[" root"],[String(repeating:"a",count:513)]] {
            #expect(throws:(any Error).self) { try validate("paperless",profile:"paperless",resources:resources) }
        }
        #expect(throws:ComponentAdapterError.denied) {
            try validate("readwise",profile:"reader",resources:["library"])
        }
        try validate("todoist",profile:"oauth.v2.todoist",resources:["todoist"])
        #expect(throws:ComponentAdapterError.denied) {
            try validate("todoist",profile:"oauth.v2.todoist",resources:["todoist","extra"])
        }
        #expect(throws:ComponentAdapterError.denied) {
            try validate("todoist",profile:"oauth.v2.todoist",resources:["todoist"],connected:false)
        }
    }
}

struct ServiceIdentityProbeTests {
    private func plan(_ entry: String, endpoint: String? = nil) throws -> ServiceIdentityProbe {
        let source = try #require(ComponentServiceSource.source(entry))
        var fields: [String:CJ] = ["entry":.string(entry), "declaration":.string(entry),
            "origin":.string(source.origin), "method":.string(source.method), "name":.string("Fixture"),
            "subject":.string(entry == "wordpress" ? "test-user" : "123"), "privateNetwork":.bool(false),
            "permissions":.array([.string("read")])]
        for key in ["id","generation","workspace","installation","owner"] { fields[key] = .id(UUID()) }
        fields["endpoint"] = endpoint.map(CJ.string)
        return try ServiceIdentityProbe(HostAccount.decode(.object(fields)))
    }

    @Test func verifiedSubjectsNeverUseDisplayNames() throws {
        let wp = try plan("wordpress",endpoint:"https://example.org:8443/blog")
        #expect(try wp.url().path == "/blog/wp-json/wp/v2/users/me")
        #expect(try wp.matches(.object(["id":.int(44),"username":.string("test-user")])))
        #expect(try !wp.matches(.object(["id":.int(44),"name":.string("test-user"),"username":.string("other")])))
        #expect(throws:ComponentAdapterError.invalid) { try wp.matches(.object(["username":.string("test-user")])) }
        let toggl = try plan("toggl")
        #expect(try toggl.url().absoluteString == "https://api.track.toggl.com/api/v9/me")
        #expect(try toggl.matches(.object(["id":.int(123)])))
        #expect(try !toggl.matches(.object(["id":.int(234)])))
        let zotero = try plan("zotero")
        #expect(try zotero.url().absoluteString == "https://api.zotero.org/keys/current")
        #expect(try zotero.matches(.object(["userID":.int(123)])))
        #expect(throws:ComponentAdapterError.invalid) { try zotero.matches(.object(["id":.int(123)])) }
        #expect(throws:ComponentAdapterError.invalid) { try zotero.matches(.object(["userID":.int(123),"error":.bool(true)])) }
        #expect(throws:ComponentAdapterError.denied) { try plan("toggl",endpoint:"https://example.org") }
        #expect(throws:ComponentAdapterError.denied) { try plan("paperless") }
    }
}

extension ServiceSourceTests {
    @Test func sharedOAuthAuthoritiesStillRequireDedicatedProducts() {
        for product in ["outlookcalendar","mstodo","onenote"] {
            #expect(HostAccount.sharedOAuthOrigin(entry:product,declaration:product,origin:OutlookOAuth.origin))
            let alias = product + "agent"
            #expect(!HostAccount.sharedOAuthOrigin(entry:alias,declaration:alias,origin:OutlookOAuth.origin))
            #expect(!ComponentOAuthService.matches(entry:alias,declaration:alias,origin:OutlookOAuth.origin))
            #expect(ComponentOAuthService.required(entry:alias,declaration:alias,origin:OutlookOAuth.origin))
            #expect(!HostAccount.sharedOAuthOrigin(entry:product,declaration:"outlook",origin:OutlookOAuth.origin))
            #expect(!HostAccount.sharedOAuthOrigin(entry:product,declaration:product,origin:OutlookOAuth.origin + ":443"))
        }
        let host = "https://www.googleapis.com"
        #expect(HostAccount.sharedOAuthOrigin(entry:"googlecalendar",declaration:"googlecalendar",origin:host))
        for product in ["googledrive","googlecalendaragent","gmail","youtube","googlebooks","googlebookslibrary","other"] {
            #expect(!HostAccount.sharedOAuthOrigin(entry:product,declaration:product,origin:host))
        }
        #expect(!HostAccount.sharedOAuthOrigin(entry:"googlecalendar",declaration:"googlecalendar",origin:host + "."))
        #expect(!HostAccount.sharedOAuthOrigin(entry:"googlecalendar",declaration:"googlecalendar",origin:"https://drive.googleapis.com"))
    }
}

#if DEBUG
struct ServiceAccountLifecycleTests {
    /// Isolated local installation with two real, independently scoped service
    /// routes. Exercise paired devices without making a provider request.
    @Test func manualConnectionsNarrowAndRetireIndependently() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await AccountFixture(root)
        let manifest = #"""
        {"id":"readwise","name":"Fixture","schemaVersion":1,"version":"1.0.0","minAidesVersion":"0.8.3",
         "connectors":[{"id":"readwise","name":"Readwise","entry":"connector/readwise.json"}]}
        """#
        let connector = #"""
        {"connections":[{"id":"readwise","origin":"https://readwise.io"}],
         "resources":[{"id":"library","type":"resource"}],"operations":[
          {"id":"books","name":"Books","effects":["read","outbound"],"availability":["view"],
           "resources":["library"],"connection":"readwise","input":{"type":"object"},"output":{"type":"object"},
           "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"readwise"}}},
          {"id":"editnote","name":"Edit","effects":["update","outbound"],"availability":["view"],
           "resources":["library"],"connection":"readwise","input":{"type":"object"},"output":{"type":"object"},
           "execution":{"adapter":"host","capability":"service","action":"update","version":1,"profile":{"id":"readwise"}}}]}
        """#
        let token = UUID()
        let archive = LocalImport(source:"test", files:["component.json":Data(manifest.utf8),
            "connector/readwise.json":Data(connector.utf8)])
        let service = fixture.service
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:service.host.directory,testImports:true))
        try archive.stage(in:service.host.directory,id:token)
        let before = await service.store.snapshot()
        let workspace = try #require(before.workspaceID)
        let result = try await gateway.manage(.object(["action":.string("install"),"token":.id(token),
            "revision":.int(before.contextRevision ?? 0),"hostCapabilities":HostCapability.advertisement]),
            device:fixture.owner.id,service:service)
        let installation = try result.identifier("installation")
        let ready = await service.store.snapshot()
        let query = CJ.object(["installation":.id(installation),"entry":.string("readwise")])
        #expect(ready.manualServiceScopes(query)?.strings == ["highlights.read","highlights.write"])
        let fields: [String:CJ] = ["installation":.id(installation),"entry":.string("readwise"),
            "origin":.string("https://readwise.io"),"method":.string("token"),"declaration":.string("readwise"),
            "subject":.id(UUID()),"name":.string("Same"), "secret":.string("fixture-one"),
            "scopes":.array([.string("highlights.read"),.string("highlights.write")])]
        let first = try await fixture.manage("connect",fields,as:fixture.remote.id).identifier("connection")
        let second = try await fixture.manage("connect",fields.merging(["subject":.id(UUID()),
            "secret":.string("fixture-two")]){ _,new in new }).identifier("connection")
        let connected = await service.store.snapshot()
        let original = try HostAccount.decode(#require(connected.components.connections[first]))
        #expect(connected.accounts.links[first]?.account != connected.accounts.links[second]?.account)
        #expect(original.catalogProjection(in:connected)["serviceOperations"]?.strings == ["books","editnote"])
        let lease = try connected.connectionLease(first)
        _ = try await fixture.manage("rotateAccount",["connection":.id(first),"secret":.string("fixture-three"),
            "scopes":.array([.string("highlights.read")])])
        let narrowed = await service.store.snapshot()
        let live = try HostAccount.decode(#require(narrowed.components.connections[first]))
        #expect(try narrowed.connectionLease(first) != lease)
        #expect(throws:ComponentAdapterError.self) { try fixture.vault.read(original) }
        #expect(original.catalogProjection(in:narrowed)["serviceOperations"] == .array([]))
        #expect(live.catalogProjection(in:narrowed)["serviceOperations"]?.strings == ["books"])
        #expect(live.catalogProjection(in:narrowed)["subject"] == nil)
        let directory = try await fixture.manage("accounts",["workspaceID":.id(workspace)],as:fixture.remote.id)
        let encoded = try JSONEncoder().encode(directory)
        #expect(encoded.range(of:Data("fixture-three".utf8)) == nil)
        #expect(encoded.range(of:Data(live.subject.utf8)) == nil)
        _ = try await fixture.manage("disconnect",["connection":.id(first)],as:fixture.remote.id)
        let revoked = await service.store.snapshot()
        #expect(live.catalogProjection(in:revoked)["serviceOperations"] == .array([]))
        #expect(throws:ComponentAdapterError.self) { try revoked.connectionLease(first) }
        #expect(throws:ComponentAdapterError.self) { try fixture.vault.read(live) }
        let other = try HostAccount.decode(#require(revoked.components.connections[second]))
        #expect(try fixture.vault.read(other).access == "fixture-two")
    }
}
#endif
