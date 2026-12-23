#if DEBUG
import AidesCore
import Foundation
import Vapor
import XCTest
@testable import AidesServer

/// Isolated App Server worker for scripts/test-paired-oauth.py. Use the real
/// store, host proof, signed installation, routes, policy and vault. Only the
/// remote issuer transport and the registry mirror are fixtures.
final class PairedOAuthHost: XCTestCase {
    func testServe() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fd = env["AIDES_HOST_PIPE"].flatMap(Int32.init),
              let port = env["AIDES_ISSUER_PORT"].flatMap(Int.init),
              let root = env["AIDES_PEER_TEST_ROOT"] else { throw XCTSkip("integration host") }
        let pipe = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let folder = URL(filePath: root)
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": folder.appending(path: "workspace").path])
        let lock = try host.acquireProcessLock()
        defer { close(lock) }
        let mirror = try SignedOAuthMirror()
        let service = try await OAuthDelivery.$testKeys.withValue(mirror.keys) {
            try await AidesService(host: host)
        }
        let initial = await service.store.snapshot()
        let workspace = try XCTUnwrap(initial.workspaceID)
        let owner: UUID
        let installed: InstalledComponent
        if let existing = initial.devices?.host {
            owner = existing
            installed = try XCTUnwrap(initial.installed?.values.first)
        } else {
            owner = try await service.pair(code: host.createInvite(), name: "Host A").deviceID
            var request = DeviceCall(.register, workspace: workspace)
            request.profile = DeviceProfile(owner, alias: "Fixture", enabled: false)
            request.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
            let proof = try await service.deviceCall(request, device: owner)
            XCTAssertEqual(proof.board.host, owner)
            installed = try await OAuthChannelTests.install(mirror.source(1), service: service, device: owner)
        }
        guard installed.github?.official == true, installed.manifest.id == "demo" else {
            throw ServerFailure.missingPackage
        }
        let anchor = try Data(contentsOf: folder.appending(path: "issuer/ca.der"))
        let coordinator = OAuthCoordinator(transport: ServiceTransport(loopbackTestAnchor: anchor, port: port))
        let app = try await Application.make(.testing)
        do {
            app.middleware.use(LocalIssuer(coordinator: coordinator))
            app.routes.defaultMaxBodySize = "128kb"
            configureRoutes(app, service: service)
            try await app.http.server.shared.start(address: .hostname("127.0.0.1", port: 0))
            let bound = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            let payload = CJ.object(["port": .int(bound), "owner": .id(owner),
                                     "workspace": .id(workspace), "installation": .string(installed.storageKey)])
            try pipe.write(contentsOf: JSONEncoder().encode(payload) + Data([10]))
            while true {
                let data = pipe.availableData
                if data.isEmpty { break }
                guard data == Data([1]) else { throw ServerFailure.invalidCommand }
                try pipe.write(contentsOf: Data((try host.createInvite() + "\n").utf8))
            }
            await app.http.server.shared.shutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private enum ServerFailure: Error { case invalidCommand, missingPackage }
}

private struct LocalIssuer: AsyncMiddleware {
    let coordinator: OAuthCoordinator
    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        try await OAuthCoordinator.$current.withValue(coordinator) {
            try await next.respond(to: request)
        }
    }
}
#endif
