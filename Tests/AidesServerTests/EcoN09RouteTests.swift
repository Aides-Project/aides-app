import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN09RouteTests {
    @Test func separatePreviewStorageAndAutomation() {
        #expect(Set(EcoN09.routes.map(\.operation)).count == 12)
        for route in EcoN09.routes {
            #expect(route.profile == "dropbox" && route.origin == "https://api.dropboxapi.com")
            #expect(route.requiresResource && route.methods == ["oauth"])
            #expect(route.inputs.contains("resource"))
            #expect(route.scopes.isSuperset(of:["account_info.read","files.metadata.read"]))
            #expect(!route.callers.contains("agent"))
            #expect(route.callers.contains("widget") == (route.operation == "recent"))
            #expect(route.scopes.contains("files.content.read") ==
                    ["preview","download","upload","replace"].contains(route.operation))
            #expect(route.scopes.contains("files.content.write") ==
                    ["mkdir","move","rename","upload","replace"].contains(route.operation))
            if route.operation == "refresh" {
                #expect(route.callers == ["automation"] && route.action == "refresh")
                #expect(route.uses == [.display,.storage,.automation])
            } else if route.operation == "download" {
                #expect(route.action == "create" && route.callers == ["view"])
                #expect(route.uses == [.display, .storage])
            } else {
                #expect(route.uses == [.display])
            }
        }
    }

    @Test func contentReadDoesNotAuthorizeSaving() throws {
        let expiry = Date(timeIntervalSince1970: 2_000_000_000)
        let now = expiry.addingTimeInterval(-1)
        let all: Set<DataPurpose> = [.display, .storage, .automation]
        let grant = DataPurposeGrant(source: "fixture", expiresAt: expiry, platform: all,
                                     user: all, resource: all, selection: all, sensitivity: all)
        let preview = grant.restricted(to: [.display])
        let save = grant.restricted(to: [.display, .storage])
        try EcoN09.requirePurposes(preview, for: "preview", now: now)
        try EcoN09.requirePurposes(save, for: "download", now: now)
        try EcoN09.requirePurposes(grant, for: "refresh", now: now)
        for denied: DataPurposeGrant? in [nil, preview, grant.restricted(to: [.storage]),
                                          grant.restricted(to: [.display, .automation])] {
            #expect(throws: ComponentAdapterError.denied) {
                try EcoN09.requirePurposes(denied, for: "download", now: now)
            }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try EcoN09.requirePurposes(save, for: "refresh", now: now)
        }
        #expect(throws: ComponentAdapterError.denied) {
            try EcoN09.requirePurposes(save, for: "download", now: expiry)
        }
    }

    @Test func scheduledNetworkContextIsOnlyAcceptedForRefresh() {
        #expect(DropboxDrive.acceptsInvocation(action:"refresh",caller:"automation",conditional:true))
        #expect(!DropboxDrive.acceptsInvocation(action:"refresh",caller:"view",conditional:true))
        #expect(!DropboxDrive.acceptsInvocation(action:"create",caller:"view",conditional:true))
        #expect(!DropboxDrive.acceptsInvocation(action:"read",caller:"automation",conditional:true))
        #expect(!DropboxDrive.acceptsInvocation(action:"read",caller:"agent",conditional:false))
        #expect(DropboxDrive.acceptsInvocation(action:"read",caller:"widget",conditional:false))
    }

    @Test func restrictedTransportAuthoritiesAndRange() throws {
        let api = try ServiceEndpoint(official:EcoN09.origin)
        let identity = try ServiceCommand.query(.null).prepare(on:api,path:["2","users","get_current_account"],
                                                              action:"read",headers:[:],profile:"dropbox")
        #expect(!identity.mutating && identity.method == "POST" && identity.body == Data("null".utf8))
        let args = CJ.object(["path":.string("rev:123456789a")])
        let content = try ServiceEndpoint(official:"https://content.dropboxapi.com")
        let command = ServiceCommand.dropboxDownload(args)
        let plan = try command.prepare(on:content,path:["2","files","download"],action:"read",
                                       headers:["Range":"bytes=0-10"],profile:"dropbox")
        #expect(!plan.mutating && plan.headers["range"] == "bytes=0-10")
        #expect(throws:ComponentAdapterError.denied) {
            try command.prepare(on:api,path:["2","files","download"],action:"read",headers:[:],profile:"dropbox")
        }
        #expect(throws:ComponentAdapterError.denied) {
            try ServiceCommand.query(args).prepare(on:api,path:["2","files","move_v2"],action:"read",headers:[:],profile:"dropbox")
        }
    }
}
