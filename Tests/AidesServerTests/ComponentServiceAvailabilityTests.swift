#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentServiceAvailabilityTests {
    @Test func reviewedServiceDenialDiffersFromAnUnknownSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let service = fixture.service
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let installation = UUID()
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"youtube","name":"Example","schemaVersion":1,"version":"1.0.0","minAidesVersion":"0.8.3",
         "connectors":[{"id":"youtubepublic","name":"Example","entry":"connector/example.json"}]}
        """#.utf8))
        let body = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"connections":[{"id":"youtubepublic","origin":"https://youtube.googleapis.com"}],
         "operations":[{"id":"search","connection":"youtubepublic","availability":["view"],
         "execution":{"adapter":"host","capability":"service","action":"read","profile":{"id":"youtubepublic"}}}]}
        """#.utf8))
        let digest = try TaskBasis.fingerprint(body)
        let package = InstalledComponent(manifest: manifest, source: digest, hashes: [:], installation: installation,
            github: .init(repository: "Aides-Project/comp-youtube", ownerID: OfficialCatalog.ownerID,
                          repositoryID: 123, version: "1.0.0", digest: digest),
            digest: digest, definitions: ["connector/example.json": body])
        try await service.store.update { $0.installed?[installation.uuidString] = package }
        func discover(_ device: UUID) async throws -> CJ {
            try await gateway.manage(.object(["action": .string("oauthProfiles"), "workspaceID": .id(workspace),
                "installation": .id(installation), "entry": .string("youtubepublic")]), device: device, service: service)
        }
        for device in [fixture.owner.id, fixture.remote.id] {
            let result = try await discover(device)
            #expect(result["manualScopes"] == nil)
            if (try? YouTubeSearchApproval.current()) == nil {
                #expect(result["availability"] == .string("missingReview"))
            }
        }
        try await service.store.update { $0.installed?[installation.uuidString]?.github = nil }
        let local = try await discover(fixture.remote.id)
        #expect(local["availability"] == .string("untrustedComponent"))
        #expect(local["manualScopes"] == nil)
        try await service.store.update { $0.installed?[installation.uuidString]?.definitions = [:] }
        let invalid = try await discover(fixture.remote.id)
        #expect(invalid["availability"] == nil)
        #expect(invalid["manualScopes"] == nil)
    }
}
#endif
