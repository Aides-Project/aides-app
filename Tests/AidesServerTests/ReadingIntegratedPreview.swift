#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

private final class ReadingCanvasBundle: NSObject {}

extension ReadingIntegratedTests {
    /// A SwiftPM test process is not a signed .app. Exercise the same
    /// self-sandboxing helper as an isolated child, accepting *only* the
    /// built-in weekly script. Production signature checks stay untouched.
    private static func weeklyFrame(_ input: CanvasInvocation) throws -> CanvasFrame {
        let accepted = try #require(WeeklyCanvasPlan(state: input.state))
        let fixed = accepted.document(chinese: false, capturedAt: .now)
        guard input.script == fixed.work.script else { throw CanvasRunnerError.failed }
        let bytes = try input.encoded()
        guard bytes.count < 4096 else { throw CanvasRunnerError.limit }
        let child = Process(), feed = Pipe(), output = Pipe()
        child.executableURL = Bundle(for: ReadingCanvasBundle.self).bundleURL.deletingLastPathComponent()
            .appending(path: "AidesCanvasRunner")
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        child.environment = [:]
        child.standardInput = feed
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        guard try output.fileHandleForReading.read(upToCount: 1) == Data("!".utf8) else {
            throw CanvasRunnerError.unavailable
        }
        try feed.fileHandleForWriting.write(contentsOf: bytes)
        try feed.fileHandleForWriting.close()
        let data = try #require(try output.fileHandleForReading.readToEnd())
        child.waitUntilExit()
        guard child.terminationStatus == 0 else { throw CanvasRunnerError.failed }
        return try CanvasFrame.decode(data)
    }

    static func verifyPreview(_ f: OperationFixture, turn: ChatTurnIdentity, reply: Message, reader: PairingResult,
                              output: ReadingReplay) async throws -> ArtifactAccess {
        let service = f.service
        let state = await service.store.snapshot()
        let hash = Host.digest(reader.token), viewer = reader.deviceID
        let peer = CanvasPeer(device: viewer, credentialHash: hash)
        let presentation = try #require(reply.presentation)
        let block = try #require(presentation.blocks.first { $0.kind == "canvas" })
        let canvas = try #require(block.artifact)
        let cover = try #require(presentation.blocks.filter { $0.kind == "gallery" }.dropFirst().first?.artifact)
        let report = try #require(presentation.blocks.first { $0.kind == "file" }?.artifact)
        func access(_ ref: ArtifactRef, _ purpose: ArtifactPurpose) -> ArtifactAccess {
            ArtifactAccess(workspaceID: turn.workspaceID, areaID: turn.areaID, chatID: turn.chatID,
                           messageID: turn.taskID, reference: ref, purpose: purpose)
        }
        let sessions = CanvasSessions(service: service) { try weeklyFrame($0) }
        let start = CanvasSessionStart(access: access(canvas, .run), blockID: block.id,
                                       presentationRevision: presentation.revision)
        let first = try await sessions.start(start, peer: peer)
        let initial = try #require(WeeklyCanvasPlan(state: first.frame.state))
        #expect(initial.weekday == 35 && initial.total == 280)
        let event = CanvasSessionEvent(sessionID: first.receipt.sessionID, reference: canvas,
                                       event: .init(id: "weekday", value: .number(40), sequence: 1))
        let second = try await sessions.event(event, peer: peer)
        let updated = try #require(WeeklyCanvasPlan(state: second.frame.state))
        #expect(updated.total == initial.total + 25 && initial.saturday == updated.saturday && initial.sunday == updated.sunday)
        await sessions.stop(.init(attemptID: start.attemptID), peer: peer)
        await #expect(throws: (any Error).self) { try await sessions.check(first.receipt.sessionID, peer: peer) }
        if let dir = output.folder {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            for (key, frame) in [("start", first), ("event", second)] {
                let name = "canvas-" + key
                try encoder.encode(frame.receipt).write(to: dir.appending(path: name + "-receipt.json"), options: .withoutOverwriting)
                try encoder.encode(frame.frame).write(to: dir.appending(path: name + "-frame.json"), options: .withoutOverwriting)
            }
        }
        let original = try await service.authorizedArtifact(access(report, .export), deviceID: viewer)
        let photo = try await service.authorizedArtifact(access(cover, .export), deviceID: viewer)
        let proposed = try #require(WeeklyReportRevision.markdown(original: original.data, coverJPEG: photo.data, plan: updated))
        let request = WeeklyReportRevisionRequest(report: original.access, cover: cover, canvas: canvas, plan: updated,
                                                   expectedDigest: ArtifactFormat.digest(proposed))
        let issued = try await service.reviseWeeklyReport(request, device: viewer, credentialHash: hash)
        let revision = try await service.authorizedArtifact(issued, deviceID: viewer)
        #expect(issued.reference.id == report.id && issued.reference.revision == 2)
        #expect(revision.data == proposed && String(decoding: revision.data, as: UTF8.self).contains("305"))
        #expect(try await service.authorizedArtifact(original.access, deviceID: f.owner).data == original.data)
        let after = await service.store.snapshot()
        #expect(after.app.chats.first?.messages == state.app.chats.first?.messages)
        return issued
    }

    static func verifyRevocation(_ service: AidesService, turn: ChatTurnIdentity, sender: UUID, viewer: UUID,
                                 document: UUID, revision: ArtifactAccess) async throws {
        let previous = try await service.authorizedArtifact(revision, deviceID: sender)
        #expect(previous.format == .markdown)
        try await service.store.update { state in
            state.documents?.removeAll { $0.id == document }
            state.pruneUnownedArtifacts()
            state.revise()
        }
        for device in [sender, viewer] {
            await #expect(throws: (any Error).self) { try await service.authorizedArtifact(revision, deviceID: device) }
            let state = try await service.state(deviceID: device)
            let projected = try #require(state.chats.first?.messages.first { $0.id == turn.taskID })
            let visible = try #require(projected.presentation?.blocks)
            #expect(!projected.text.contains("280"))
            #expect(visible.filter { $0.kind == "citation" }.count == 1)
            #expect(!visible.contains { $0.text?.contains("280") == true })
            #expect(visible.filter { $0.kind == "gallery" }.count == 3)
            #expect(visible.contains { $0.kind == "component" })
            #expect(!visible.contains { ["file", "table", "canvas", "math", "chart"].contains($0.kind) })
        }
    }
}
#endif
