#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcosystemGraphExchangeTests {
    private typealias Graph = EcosystemGraphOAuth

    private func withPeer(_ test: (OutlookTests.Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/ecosystem_graph.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        try await test(.init(root:root,transport:ServiceTransport(loopbackTestAnchor:anchor,port:port)))
    }

    @Test func delegatedPKCEAndRenewalVerifyThreeIndependentProducts() async throws {
        let cases: [(Graph.Product,String,String,String,String)] = [
            (.outlookcalendar,"44444444-4444-4444-8444-444444444444","Calendars.Read","personal","9188040d-6c67-4c5b-b112-36a304b66dad"),
            (.mstodo,"55555555-5555-4555-8555-555555555555","Tasks.Read","school","77777777-7777-4777-8777-777777777777"),
            (.onenote,"66666666-6666-4666-8666-666666666666","Notes.Read","work","88888888-8888-4888-8888-888888888888")
        ]
        let registrations: [Graph.Registration] = try cases.enumerated().map { index, item in
            let client = try #require(UUID(uuidString:item.1))
            return .init(product:item.0,environment:.testing,client:client,repositoryID:1 + index,
                         reviewNumber:1,checks:EcosystemGraphOAuthTests.checks,
                         scopes:["User.Read","openid","offline_access",item.2,item.2 + "Write"])
        }
        let providers = Graph.providers(registrations,in:.testing,reserved:[])
        try await withPeer { peer in
            for (product,client,read,kind,tenant) in cases {
                let id = product.rawValue
                let provider = try #require(providers.first { $0.id == id })
                let callback = try OAuthCallback(provider:provider,port:53080,expiry:.now + .seconds(90))
                defer { callback.close() }
                var fields: [String:CJ] = [
                    "id":.id(UUID()), "generation":.id(UUID()), "workspace":.id(UUID()), "owner":.id(UUID()),
                    "installation":.id(UUID()), "entry":.string(id), "declaration":.string(id),
                    "origin":.string("https://graph.microsoft.com"), "name":.string("Synthetic"), "subject":.string("oauth"),
                    "method":.string("oauth"), "privateNetwork":.bool(false), "permissions":.array([.string("write")])
                ]
                let writeOnly = try HostAccount.decode(.object(fields))
                await #expect(throws:ComponentAdapterError.denied) {
                    try await provider.begin(writeOnly,callback:callback,transport:peer.transport)
                }
                for mode in ["read","write"] {
                    let state = [id,kind,mode].joined(separator:" ") + " "
                    fields["subject"] = .string("oauth")
                    fields["permissions"] = .array(mode == "read" ? [.string("read")] : [.string("read"),.string("write")])
                    let pending = try HostAccount.decode(.object(fields))
                    let (url,pin) = try await provider.begin(pending,callback:callback,transport:peer.transport)
                    let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
                    var expected = ["openid","offline_access","User.Read",read]
                    if mode == "write" { expected.append(read + "Write") }
                    #expect(items.contains(URLQueryItem(name:"scope",value:expected.sorted().joined(separator:" "))))
                    #expect(items.contains(URLQueryItem(name:"client_id",value:client)))
                    #expect(items.contains(URLQueryItem(name:"code_challenge",value:OAuthProvider.challenge(callback.verifier))))
                    #expect(items.contains(URLQueryItem(name:"code_challenge_method",value:"S256")))
                    #expect(items.contains(URLQueryItem(name:"prompt",value:"select_account")))
                    #expect(callback.redirect == "http://127.0.0.1:53080/oauth/" + id)
                    try peer.scenario(state + "policy")
                    await #expect(throws:EntraRefusal.organizationPolicy) {
                        try await provider.exchange(.code("approved",callback),account:pending,registration:pin,transport:peer.transport)
                    }
                    try peer.scenario(state + "qualified")
                    let secret = try await provider.exchange(.code("approved",callback),account:pending,
                                                              registration:pin,transport:peer.transport)
                    let bound = try #require(secret.oauth)
                    #expect(bound.verifiedSubject == tenant + ":object-A")
                    fields["subject"] = .string(tenant + ":object-A")
                    let account = try HostAccount.decode(.object(fields))
                    #expect(provider.accepts(secret,for:account))
                    #expect(!provider.accepts(secret,for:pending))
                    for sibling in providers where sibling.id != id {
                        #expect(!sibling.accepts(secret,for:account))
                    }
                    try peer.scenario(state + "normal")
                    let renewed = try await provider.exchange(.refresh("first"),account:account,
                                                               registration:bound,transport:peer.transport)
                    #expect(renewed.refresh == "next")
                    #expect(provider.accepts(renewed,for:account))
                    #expect(await provider.withdraw(renewed,for:account,transport:peer.transport) == "unsupported")
                    if mode == "write" {
                        var failures = ["revoked", "lost", "excess", "wrongResource", "duplicate", "missingRefresh",
                                        "repeatedRefresh", "invalidSignature", "wrongIssuer", "wrongAudience", "changedObject"]
                            .map { state + $0 }
                        failures.append(id + (kind == "work" ? " school" : " work") + " write normal")
                        for scenario in failures {
                            try peer.scenario(scenario)
                            await #expect(throws:ComponentAdapterError.denied) {
                                try await provider.exchange(.refresh("first"),account:account,
                                                            registration:bound,transport:peer.transport)
                            }
                        }
                    }
                }
            }
        }
    }
}
#endif
