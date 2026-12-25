#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension ComponentRegistry {
    /// Test metadata only. Install through the existing isolated import hook,
    /// then simulate the catalog receipt for the corresponding component.
    @discardableResult
    func installReviewedFixture(_ archive: LocalImport, id: String, state: inout ServerState) throws -> UUID {
        try install(archive,state:&state)
        var package = try #require(state.installed?.values.first { $0.manifest.id == id })
        if id == "email" {
            GmailInstallation.markFixtureTrusted(&package)
        } else {
            try #require(id == "onedrive")
            package.github = ComponentOrigin(repository:"Aides-Project/comp-onedrive",ownerID:368857922,
                repositoryID:1507976949,version:package.manifest.version,digest:package.source)
            package.digest = package.source
        }
        state.installed?[package.storageKey] = package
        return try #require(package.installation)
    }
}

struct DedicatedInstallationTests {
    @Test func sameOriginDoesNotShareDiscoveryLoginOrRefreshAcrossInstallations() async throws {
        try await OneDriveTests().loopback { peer in
            let mail = try OutlookOAuth.profile(UUID(uuidString:"33333333-3333-4333-8333-333333333333"))
            let drive = try OneDriveOAuth.profile(OneDriveTests.client)
            let auth = OAuthCoordinator(providers:[mail,drive],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(auth) {
                let x = try await OAuthIdentityChoiceTests.Fixture(peer)
                let service = x.f.service
                #expect(try await x.request("oauthProfiles")["profiles"] == .array([]))
                let id = try await x.request("oauthPoll",x.begin("onedrive")).identifier("connection")
                let snapshot = await service.store.snapshot()
                let grant = try HostAccount.decode(#require(snapshot.components.connections[id]))
                let original = try x.f.vault.read(grant)
                let oldMail = try #require(snapshot.installed?[x.mail.uuidString])
                let oldDrive = try #require(snapshot.installed?[x.drive.uuidString])
                #expect(throws:ComponentAdapterError.denied) { try mail.requireCurrent(for:grant,in:snapshot) }
                try drive.requireCurrent(for:grant,in:snapshot)
                let recovery = try await x.begin("onedrive",recovery:id)
                for (entry,installation,wrong) in [("outlook",x.mail,oldDrive),("onedrive",x.drive,oldMail)] {
                    let selector: [String:CJ] = ["entry":.string(entry),"installation":.id(installation)]
                    let visible = try await x.request("oauthProfiles",selector)
                    #expect(visible["profiles"]?.list.compactMap { $0["id"] } == [.string(entry)])
                    try await service.store.update { state in
                        state.installed?[installation.uuidString]?.github = wrong.github
                    }
                    let blocked = try await x.request("oauthProfiles",selector)
                    #expect(blocked["availability"] == .string("untrustedComponent"))
                    #expect(blocked["profiles"] == .array([]))
                    await #expect(throws:ComponentAdapterError.denied) { try await x.begin(entry) }
                }
                await #expect(throws:ComponentAdapterError.denied) { try await x.request("oauthPoll",recovery) }
                await #expect(throws:ComponentAdapterError.denied) {
                    try await auth.credential(grant,host:service.host,store:service.store,check:{})
                }
                #expect(try x.f.vault.read(grant).version == original.version)
                let receipt = try await x.f.manage("disconnect",["connection":.id(id)])
                #expect(receipt["local"] == .string("disconnected"))
                #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(grant) }
            }
        }
    }
}
#endif
