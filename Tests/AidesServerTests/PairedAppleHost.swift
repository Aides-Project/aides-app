#if DEBUG
import AidesCore
import Foundation
import Vapor
import XCTest
@testable import AidesServer

/// Worker for test-paired-apple.py. Only test fixtures can submit the synthetic
/// invocation here. The production network surface cannot enqueue work.
final class PairedAppleHost: XCTestCase {
    func testServe() async throws {
        guard let fd = ProcessInfo.processInfo.environment["AIDES_APPLE_PIPE"].flatMap(Int32.init) else {
            throw XCTSkip("integration host")
        }
        let pipe = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let state = await service.store.snapshot()
        let workspace = try XCTUnwrap(state.workspaceID)
        var request = DeviceCall(.register, workspace: workspace)
        request.profile = DeviceProfile(fixture.owner, alias: "Studio", enabled: false)
        request.localProof = try service.host.createDesktopProof(workspace: workspace, device: fixture.owner)
        let proof = try await service.deviceCall(request, device: fixture.owner)
        XCTAssertEqual(proof.board.host, fixture.owner)

        let app = try await Application.make(.testing)
        configureRoutes(app, service: service)
        do {
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            let info = CJ.object(["port": .int(port), "workspace": .id(workspace),
                                  "invites": .array(try (0..<2).map { _ in .string(try service.host.createInvite()) })])
            try pipe.write(contentsOf: JSONEncoder().encode(info) + Data([10]))
            let ids = try JSONDecoder().decode([UUID].self, from: pipe.availableData)
            guard ids.count == 2, ids[0] != ids[1] else { throw AppleFailure.invalid }
            for _ in 0..<100 {
                let devices = await AppleBroker.shared.devices(in: service.store)
                if Set(devices.map(\.device)) == Set(ids) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let area = try XCTUnwrap(fixture.project.areaID)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<2 {
                    let target = ids[i], origin = ids[1-i]
                    let job = AppleInvocation(workspace: workspace, origin: origin, host: fixture.owner,
                        approver: i == 0 ? fixture.peer : nil, target: target, area: area, project: fixture.project.id,
                        component: "fixture", installation: UUID(), binding: UUID(), generation: UUID(), resource: "opaque",
                        profile: "apple.calendar", operation: i == 0 ? "create" : "list", input: .object([:]), mutation: i == 0)
                    group.addTask {
                        let output = try await AppleBroker.shared.execute(job, in: service.store, timeout: 12) { state in
                            try state.requireArea(area)
                        }
                        guard output["target"]?.uuid == target, output["origin"]?.uuid == origin,
                              output["operation"] == .string(job.operation) else { throw AppleFailure.invalid }
                    }
                }
                try await group.waitForAll()
            }
            // Exercise both directions of the production TLS bridge at the
            // all-slash Base64 boundary without writing to a real user's disk.
            let bytes = CJ.string(Data(repeating:0xff,count:192 << 10).base64EncodedString())
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<2 {
                    let job = AppleInvocation(workspace:workspace,origin:ids[1-i],host:fixture.owner,
                        approver:fixture.peer,target:ids[i],area:area,project:fixture.project.id,component:"fixture",
                        installation:UUID(),binding:UUID(),generation:UUID(),resource:"opaque",profile:"apple.files",
                        operation:i == 0 ? "create" : "read",input:i == 0 ? .object(["bytes":bytes]) : .object([:]),
                        mutation:i == 0)
                    group.addTask {
                        let output = try await AppleBroker.shared.execute(job,in:service.store,timeout:12) { state in
                            try state.requireArea(area)
                        }
                        guard i == 0 ? output["copied"] == .bool(true) : output["bytes"] == bytes else {
                            throw AppleFailure.invalid
                        }
                    }
                }
                try await group.waitForAll()
            }
            try pipe.write(contentsOf: Data("ok\n".utf8))
            _ = pipe.availableData
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        await app.server.shutdown()
        try await app.asyncShutdown()
    }
}
#endif
