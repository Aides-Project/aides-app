import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

/// Use the built helper, including the real pipe framing and journal lease.
/// Only the paired relay providing single-item permits is replaceable here.
enum RemoteEditDiskProcess {
    private final class TestBundle {}

    static func exchange(_ request: RemoteEditDiskRequest,
                         permit: (UUID, UUID, String) async throws -> RemoteEditReply) async throws -> Data {
        let folder = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = folder.appending(path: "AidesServer")
        process.arguments = ["project-edit-device"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        try process.run()
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            try? writer.close()
            try? reader.close()
        }
        func send(_ value: some Encodable) throws {
            var frame = try AppJSON.encoder().encode(value)
            frame.append(10)
            try writer.write(contentsOf: frame)
        }
        func receive() throws -> RemoteEditDiskEvent {
            var frame = Data()
            while frame.count <= RemoteEditDiskEvent.lineLimit {
                var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&descriptor, 1, 15_000) > 0 else { throw ProjectIO.unavailable }
                let chunk = reader.availableData
                guard !chunk.isEmpty else { throw ProjectIO.unavailable }
                frame.append(chunk)
                if frame.last == 10 { return try AppJSON.decoder().decode(RemoteEditDiskEvent.self, from: frame) }
            }
            throw ProjectIO.uncertain
        }
        try send(request)
        while true {
            switch try receive() {
            case .failed:
                throw ProjectIO.changed
            case .result(let result):
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw ProjectIO.uncertain }
                return result
            case let .permit(job, item, fingerprint):
                let reply = try await permit(job, item, fingerprint)
                try send(reply)
            }
        }
    }
}

struct RemoteEditDiskTests {
    private struct Session {
        let grant: ProjectEditGrant
        let intent: ProjectEditIntent
        let directory: URL
        let selection = UUID()

        init(_ fixture: OperationFixture, directive: ProjectEditDirective, mode: ProjectEditMode = .direct) async throws {
            let tool = try await ProjectEditToolGatewayTests.Tool(fixture, directive: directive, mode: mode)
            grant = tool.grant
            let state = await fixture.service.store.snapshot()
            intent = try #require(state.context.requests[tool.claim.run.id]?.editIntent)
            directory = fixture.root.appending(path: grant.workspace.uuidString).appending(path: grant.grantor.uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
        }

        func request(_ command: RemoteDiskCommand, localAccess: ProjectEditAccess? = nil,
                     chosen: UUID? = nil) throws -> RemoteEditDiskRequest {
            let job = RemoteEditJob(id: UUID(), workspace: grant.workspace, area: grant.area,
                                    project: grant.project, requester: intent.device, selection: selection,
                                    binding: grant.binding, payload: try AppJSON.encoder().encode(command))
            return .init(job: job, directory: directory, workspace: grant.workspace, area: grant.area,
                         project: grant.project, target: grant.grantor, selection: chosen ?? selection,
                         root: grant.root, access: localAccess ?? grant.binding.access)
        }

        func query<T: Decodable>(_ command: RemoteDiskCommand) async throws -> T {
            let response = try await RemoteEditDiskProcess.exchange(request(command)) { _, _, _ in
                Issue.record("Read, status or preparation tried to dispatch a write")
                return .idle
            }
            #expect(!String(decoding: response, as: UTF8.self).contains(grant.root.identity))
            return try AppJSON.decoder().decode(T.self, from: response)
        }

        func edit(_ path: String, text: String, new: Bool = true) async throws -> RemoteDiskEdit {
            let file: RemoteDiskFile = try await query(.read(intent, path, new))
            #expect(file.path == path && file.seal.utf8.count == 64)
            return RemoteDiskEdit(input: .init(kind: new ? .create : .modify, name: path, text: text),
                                  source: file.seal, destination: nil)
        }
    }

    @Test func interruptSecondDispatchThenRecoverWithoutReplayingEitherItem() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let folder = f.folder.appending(path: "report")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let original = folder.appending(path: "daily.txt")
        let next = folder.appending(path: "new.md")
        let before = "\u{feff}intro\r\nvalue: 1\r\nno newline"
        let after = "\u{feff}intro\r\nvalue: 2\r\nno newline"
        try Data(before.utf8).write(to: original)
        let s = try await Session(f, directive: .init(changes: [.init(kind: .modify, name: "report/daily.txt"), .init(kind: .create, name: "report/new.md")]))
        let edits = try await [s.edit("report/daily.txt", text: after, new: false),
                               s.edit("report/new.md", text: "一周阅读手记")]
        let prepared: RemoteDiskPlan = try await s.query(.prepare(s.intent, edits))
        let plan = try #require(prepared.plan)
        try #require(prepared.automatic && !prepared.decided && plan.items.count == 2)
        #expect(plan.items.allSatisfy { $0.before == nil && $0.after == nil })
        let request = try s.request(.apply(s.intent, plan.fingerprint))
        var issued = [UUID]()
        do {
            _ = try await RemoteEditDiskProcess.exchange(request) { job, item, fingerprint in
                try #require(job == request.job.id && fingerprint == plan.fingerprint)
                issued.append(item)
                if issued.count == 2 { throw CancellationError() } // SIGKILL on exit from exchange
                return .authorized(job, item, fingerprint)
            }
            Issue.record("Expected the second dispatched operation to be interrupted")
        } catch is CancellationError {}
        #expect(issued == plan.items.map(\.id))
        let recovered: RemoteDiskPlan = try await s.query(.status(s.intent))
        #expect(recovered.plan?.items.map(\.status) == [.verified, .failed])
        #expect(recovered.results?.files.count == 2 && recovered.decided)
        for action in [RemoteDiskCommand.apply(s.intent, plan.fingerprint), .prepare(s.intent, edits)] {
            let duplicate: RemoteDiskPlan = try await s.query(action)
            #expect(duplicate.plan == recovered.plan && duplicate.results == recovered.results)
            #expect(!duplicate.automatic)
        }
        #expect(try Data(contentsOf: original) == Data(after.utf8))
        #expect(!FileManager.default.fileExists(atPath: next.path))
    }

    @Test func authorityAndBaselineCannotBeSuppliedByPeer() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: "daily.md")
        try Data("text".utf8).write(to: file)
        let s = try await Session(f, directive: .files(.modify, ["daily.md"]))
        let read = RemoteDiskCommand.read(s.intent, "daily.md", false)
        #expect(throws: (any Error).self) {
            try RemoteEditDisk(s.request(read, localAccess: .init(mode: .ask, recursive: true))).perform()
        }
        #expect(throws: (any Error).self) {
            try RemoteEditDisk(s.request(read, chosen: UUID())).perform()
        }
        #expect(throws: (any Error).self) {
            try RemoteEditDisk(s.request(.read(s.intent, "../daily.md", false))).perform()
        }
        let edit = try await s.edit("daily.md", text: "text plus", new: false)
        try Data("text".utf8).write(to: file, options: .atomic)
        #expect(throws: (any Error).self) {
            try RemoteEditDisk(s.request(.prepare(s.intent, [edit]))).perform()
        }
        #expect(try Data(contentsOf: file) == Data("text".utf8))
    }

    @Test(arguments: [ProjectEditMode.ask, .direct])
    func wrongPermitAndReviewEscalationCannotWrite(_ mode: ProjectEditMode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let s = try await Session(f, directive: .files(.create, ["daily.md"]), mode: mode)
        let edit = try await s.edit("daily.md", text: "one")
        let prepared: RemoteDiskPlan = try await s.query(.prepare(s.intent, [edit]))
        let fingerprint = try #require(prepared.plan?.fingerprint)
        let apply = RemoteDiskCommand.apply(s.intent, fingerprint)
        if mode == .ask {
            #expect(!prepared.automatic && prepared.results?.reviews.count == 1)
            #expect(throws: (any Error).self) { try RemoteEditDisk(s.request(apply)).perform() }
        } else {
            let result = try await RemoteEditDiskProcess.exchange(s.request(apply)) { job, _, seal in
                .authorized(job, UUID(), seal)
            }
            let reply = try AppJSON.decoder().decode(RemoteDiskPlan.self, from: result)
            #expect(reply.plan?.items.first?.status == .failed)
            let retry: RemoteDiskPlan = try await s.query(apply)
            #expect(retry.plan == reply.plan)
        }
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "daily.md").path))
    }
}
