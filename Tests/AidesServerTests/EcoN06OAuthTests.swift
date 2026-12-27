#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Only the v2 parser fixture is reused. No snapshot is trusted or installed,
/// and an unsigned local archive can never qualify as a production source.
struct EcoN06OAuthTests {
    private func profile() throws -> OAuthServiceProfile {
        let url = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/OAuthService/v2/payload.json")
        let sample = try JSONDecoder().decode(CJ.self,from:Data(contentsOf:url))
        var row = try #require(sample["profiles"]?.list.first?.objectValue)
        for key in ["id","entry","declaration","component"] { row[key] = .string("todoist") }
        row["repository"] = .string("Aides-Project/comp-todoist")
        row["native"] = .bool(true)
        row["origin"] = .string("https://api.todoist.com")
        row["issuer"] = .string("https://app.todoist.com")
        row["authorizationURL"] = .string("https://app.todoist.com/oauth/authorize")
        row["tokenURL"] = .string("https://api.todoist.com/oauth/access_token")
        row["revocationURL"] = .string("https://api.todoist.com/api/v1/revoke")
        row["callbackPath"] = .string("/oauth/todoist")
        row["refreshPolicy"] = .string("rotate")
        row["apiRoot"] = .string("/api/v1")
        row["identityPath"] = .string("/api/v1/user")
        row["scopes"] = .object(["read":.string("data:read"),"write":.string("data:read_write"),"add":.string("task:add")])
        row["actions"] = .array(EcoN06.routes.map { route in
            .object(["operation":.string(route.operation),"action":.string(route.action),
                     "scopes":.array(route.scopes.sorted().map(CJ.string)),
                     "callers":.array(route.callers.sorted().map(CJ.string)),
                     "uses":.array(route.uses.map(\.rawValue).sorted().map(CJ.string))])
        })
        return try OAuthServiceProfile(.object(row))
    }

    @Test func nativeRegistrationAndRevocationBoundary() throws {
        let reviewed = try profile()
        try reviewed.validateNativeRegistration()
        #expect(reviewed.profileID == "todoist")
        #expect(!reviewed.permits(["add"]))
        #expect(!reviewed.permits(["read","delete"]))
        #expect(reviewed.permits(["read","add"]))
        #expect(reviewed.permits(["read","write"]))
        #expect(reviewed.actions.count == 10)
        #expect(reviewed.actions.allSatisfy { $0.http == nil })
        #expect(ServiceHost.adapters.flatMap { $0.routes }.filter { $0.profile == "todoist" }.count == 10)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_TODOIST_ARCHIVE"] != nil))
    func packagedContractAgainstNativeReview() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_TODOIST_ARCHIVE"])
        let zip = try Data(contentsOf:URL(filePath:path))
        let batch = try ComponentArchive.unpack(zip)
        let (manifest,definitions) = try PackageContract(files:batch.files).validate()
        let reviewed = try profile()
        let package = InstalledComponent(manifest:manifest,source:batch.source,hashes:[:],definitions:definitions)
        #expect(!reviewed.matches(package))
        #expect(package.hostRequirements["ecosystemServices"] == .int(2))
        let definition = try package.fixtureConnector("todoist")
        let ops = try #require(definition["operations"]?.arrayValue)
        #expect(ops.count == reviewed.actions.count)
        for op in ops {
            let action = try #require(reviewed.action(for:op))
            let route = try #require(EcoN06.routes.first(where:{ $0.operation == action.operation }))
            #expect(Set(op["input"]?["properties"]?.objectValue?.keys.map { $0 } ?? []) == route.inputs)
            #expect(reviewed.permits(["read"],for:op) == (route.action == "read"))
            #expect(reviewed.permits(["read","add"],for:op) == (route.action == "read" || route.operation == "create"))
            #expect(!HostContract.permits(op,"automation"))
        }
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace:service.host.directory,testImports:true)
        let gateway = OperationGateway(registry:registry)
        func manage(_ fields: [String:CJ], device: UUID) async throws -> CJ {
            var request = fields
            request["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(request),device:device,service:service)
        }
        var install = ["action":CJ.string("install"),"zip":.string(zip.base64EncodedString()),
                       "hostCapabilities":HostCapability.advertisement]
        let reply = try await manage(install,device:fixture.owner)
        let key = try reply.field("installation")
        let installed = await service.store.snapshot()
        let record = try #require(installed.installed?[key])
        #expect(record.github == nil)
        #expect(!reviewed.matches(record))
        try registry.verifyContents(record)
        install["installation"] = .string(key)
        install["hostCapabilities"] = HostCapability.capabilities(for:"0.8.2")
        let oldClient = install
        await #expect(throws: StorageError.self) { try await manage(oldClient,device:fixture.peer) }
        let unchanged = await service.store.snapshot()
        #expect(unchanged.installed?[key]?.generation == record.generation)
        _ = try await manage(["action":.string("uninstall"),"installation":.string(key)],device:fixture.peer)
        let removed = await service.store.snapshot()
        #expect(removed.installed?[key] == nil)
    }
}
#endif
