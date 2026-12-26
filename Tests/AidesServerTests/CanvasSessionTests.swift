import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct CanvasSessionTests {
    private struct Fixture: Sendable {
        let service: AidesService
        let peer: CanvasPeer
        let other: CanvasPeer
        let input: CanvasSessionStart

        func event(_ id: UUID, _ sequence: Int, value: Double = 5) -> CanvasSessionEvent {
            CanvasSessionEvent(sessionID: id, reference: input.access.reference,
                               event: CanvasEvent(id: "n", value: .number(value), sequence: sequence))
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        func pair(_ name: String) async throws -> CanvasPeer {
            let credential = try await service.pair(code: host.createInvite(), name: name)
            return CanvasPeer(device: credential.deviceID, credentialHash: Host.digest(credential.token))
        }
        let peer = try await pair("A")
        let other = try await pair("B")
        let work = CanvasWork(title: "Double", purpose: "Test", summary: "Double n", interaction: "Slide n",
                              controls: [.init(id: "n", kind: .slider, label: "n", min: 0, max: 10)],
                              initialState: .object(["n": .number(2)]),
                              script: "if(event)state.n=event.value;state.result=state.n*2;return {state};")
        let document = CanvasDocument(work: work, snapshot: .init(basis: .example, scope: "Example",
                                                                  capturedAt: .now, input: .object([:])))
        let workspace = await service.store.snapshot().workspaceID
        let item = try ArtifactFiles(directory: host.directory).prepare(
            data: document.encoded(), format: .canvas, workspaceID: #require(workspace),
            chatID: UUID(), messageID: UUID(), areaID: nil, projectID: nil, source: .generated
        )
        let record = item.record
        try await service.store.update { state in
            let block = MessageBlock(id: "work", kind: "canvas", fallback: "Double", artifact: record.ref)
            var chat = Chat(title: "Demo", role: .task, id: record.chatID)
            chat.messages = [Message("Double", role: .assistant, id: record.messageID,
                                     presentation: .init(blocks: [block]))]
            state.app.chats = [chat]
            try item.insert(into: &state.artifacts)
            state.revise()
        }
        let access = ArtifactAccess(workspaceID: record.workspaceID, areaID: nil, chatID: record.chatID,
                                    messageID: record.messageID, reference: record.ref, purpose: .run)
        let input = CanvasSessionStart(access: access, blockID: "work", presentationRevision: 1)
        try await test(.init(service: service, peer: peer, other: other, input: input))
    }

    @Test func onlyAcceptsBoundedNativeEventFields() throws {
        let event = CanvasSessionEvent(sessionID: UUID(), reference: .init(id: UUID(), revision: 2),
                                       event: .init(id: "n", value: .number(1), sequence: 1))
        let data = try JSONEncoder().encode(event)
        let decoded: CanvasSessionEvent = try canvasInput(data)
        #expect(decoded.event == event.event)
        let json = String(decoding: data, as: UTF8.self)
        for field in [#""sequence":1,"#, #""script":"private","#, #""state":{},"#, #""device":"b","#] {
            let changed = json.replacingOccurrences(of: #""event":{"#, with: #""event":{"# + field)
            #expect(throws: (any Error).self) { try canvasInput(Data(changed.utf8)) as CanvasSessionEvent }
        }
        #expect(throws: (any Error).self) { try canvasInput(Data(repeating: 32, count: 4097)) as CanvasSessionEvent }
    }

    @Test func enforcesPeerScopeSequenceControlsAndQuota() async throws {
        try await withFixture { f in
            let sessions = CanvasSessions(service: f.service) { invocation in
                if let event = invocation.event { return CanvasFrame(state: .object(["n": event.value])) }
                return CanvasFrame(state: invocation.state)
            }
            let a = try await sessions.start(f.input, peer: f.peer).receipt.sessionID
            let b = try await sessions.start(f.input, peer: f.other).receipt.sessionID
            func additionalStart() -> CanvasSessionStart {
                CanvasSessionStart(access: f.input.access, blockID: f.input.blockID, presentationRevision: 1)
            }
            await #expect(throws: ArtifactFileError.conflict) { try await sessions.start(f.input, peer: f.peer) }
            let extra = additionalStart()
            _ = try await sessions.start(extra, peer: f.peer)
            await #expect(throws: CanvasRunnerError.self) { try await sessions.start(additionalStart(), peer: f.peer) }
            await sessions.stop(.init(attemptID: extra.attemptID), peer: f.other)
            await #expect(throws: CanvasRunnerError.self) { try await sessions.start(additionalStart(), peer: f.peer) }
            await sessions.stop(.init(attemptID: extra.attemptID), peer: f.peer)
            await #expect(throws: (any Error).self) { try await sessions.event(f.event(a, 1), peer: f.other) }
            await #expect(throws: (any Error).self) { try await sessions.event(f.event(a, 2), peer: f.peer) }
            await #expect(throws: (any Error).self) { try await sessions.event(f.event(a, 1, value: 11), peer: f.peer) }
            let wrong = CanvasSessionEvent(sessionID: a, reference: .init(id: f.input.access.reference.id, revision: 2),
                                           event: f.event(a, 1).event)
            await #expect(throws: (any Error).self) { try await sessions.event(wrong, peer: f.peer) }
            let first = try await sessions.event(f.event(a, 1), peer: f.peer)
            #expect(first.frame.state["n"] == .number(5))
            await #expect(throws: (any Error).self) { try await sessions.event(f.event(a, 1), peer: f.peer) }
            _ = try await f.service.revoke(f.peer.device, deviceID: f.other.device)
            await #expect(throws: (any Error).self) { try await sessions.event(f.event(a, 2), peer: f.peer) }
            let second = try await sessions.event(f.event(b, 1, value: 7), peer: f.other)
            #expect(second.frame.state["n"] == .number(7))
            await sessions.stop(.init(attemptID: f.input.attemptID), peer: f.other)
            await #expect(throws: (any Error).self) { try await sessions.event(f.event(b, 2), peer: f.other) }
        }
    }

    @Test func stopWinsInEitherDeliveryOrderAndOnlyForItsOwnPeer() async throws {
        try await withFixture { f in
            let sessions = CanvasSessions(service: f.service) { CanvasFrame(state: $0.state) }
            let stop = CanvasSessionStop(attemptID: f.input.attemptID)
            await sessions.stop(stop, peer: f.peer)
            await #expect(throws: ArtifactFileError.conflict) { try await sessions.start(f.input, peer: f.peer) }
            let other = try await sessions.start(f.input, peer: f.other)
            await sessions.stop(stop, peer: f.peer)
            try await sessions.check(other.receipt.sessionID, peer: f.other)
            await sessions.stop(stop, peer: f.other)
            await #expect(throws: ArtifactFileError.conflict) { try await sessions.start(f.input, peer: f.other) }
            let fresh = CanvasSessionStart(access: f.input.access, blockID: f.input.blockID, presentationRevision: 1)
            _ = try await sessions.start(fresh, peer: f.peer)
            await sessions.stop(.init(attemptID: fresh.attemptID), peer: f.peer)
        }
    }

    @Test func cancellationWindowExpiresMonotonicallyAndBoundsOnePeersStopFlood() {
        let peer = CanvasPeer(device: UUID(), credentialHash: "a")
        let other = CanvasPeer(device: UUID(), credentialHash: "b")
        let first = UUID(), second = UUID(), now = ContinuousClock.now
        var stopped = CanvasCancellations()
        stopped.record(first, peer: peer, now: now)
        stopped.record(second, peer: peer, now: now + .seconds(1))
        #expect(stopped.contains(first, peer: peer, now: now + .seconds(299)))
        #expect(!stopped.contains(first, peer: peer, now: now + .seconds(300)))
        #expect(stopped.contains(second, peer: peer, now: now + .seconds(300)))
        let later = now + .seconds(301)
        for _ in 0...256 { stopped.record(UUID(), peer: peer, now: later) }
        #expect(stopped.contains(first, peer: peer, now: later))
        #expect(!stopped.contains(first, peer: other, now: later))
        #expect(!stopped.contains(first, peer: peer, now: later + .seconds(300)))
    }

    @Test func stopCancelsBeforeFirstFrame() async throws {
        try await withFixture { f in
            let (started, signal) = AsyncStream<Void>.makeStream()
            let sessions = CanvasSessions(service: f.service) { invocation in
                signal.yield()
                try? await Task.sleep(for: .seconds(3))
                return CanvasFrame(state: invocation.state)
            }
            let pending = Task {
                defer { signal.finish() }
                return try await sessions.start(f.input, peer: f.peer)
            }
            for await _ in started { break }
            await sessions.stop(.init(attemptID: f.input.attemptID), peer: f.peer)
            await #expect(throws: (any Error).self) { try await pending.value }
        }
    }

    @Test func deletionCancelsRunningEventAndRejectsLateOutput() async throws {
        try await withFixture { f in
            let (started, signal) = AsyncStream<Void>.makeStream()
            let sessions = CanvasSessions(service: f.service) { invocation in
                if invocation.event != nil {
                    signal.yield()
                    try? await Task.sleep(for: .seconds(3))
                }
                return CanvasFrame(state: invocation.state)
            }
            let id = try await sessions.start(f.input, peer: f.peer).receipt.sessionID
            let pending = Task {
                defer { signal.finish() }
                return try await sessions.event(f.event(id, 1), peer: f.peer)
            }
            for await _ in started { break }
            await #expect(throws: (any Error).self) { try await sessions.event(f.event(id, 1), peer: f.peer) }
            try await f.service.store.update { state in
                state.app.chats = []
                state.revise()
            }
            await #expect(throws: (any Error).self) { try await pending.value }
            await #expect(throws: (any Error).self) { try await sessions.start(f.input, peer: f.peer) }
        }
    }

    @Test func rejectsBadRevisionInvalidFrameAndIdleResume() async throws {
        try await withFixture { f in
            let invalid = CanvasSessions(service: f.service) { _ in .init(state: .object(["n": .number(20)])) }
            await #expect(throws: (any Error).self) { try await invalid.start(f.input, peer: f.peer) }
            let sessions = CanvasSessions(service: f.service, idle: .milliseconds(300)) { .init(state: $0.state) }
            let start = CanvasSessionStart(access: f.input.access, blockID: f.input.blockID, presentationRevision: 2)
            await #expect(throws: (any Error).self) { try await sessions.start(start, peer: f.peer) }
            let id = try await sessions.start(f.input, peer: f.peer).receipt.sessionID
            try await Task.sleep(for: .milliseconds(350))
            await #expect(throws: (any Error).self) { try await sessions.event(f.event(id, 1), peer: f.peer) }
        }
    }
}
