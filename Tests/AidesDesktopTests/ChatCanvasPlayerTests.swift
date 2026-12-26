import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor private final class PlayerWire: ChatCanvasConnection {
    var calls: [String] = []
    var answer: CheckedContinuation<CanvasFrame, Error>?
    var live = true
    var releases = 0

    func start() async throws -> CanvasFrame {
        calls.append("start")
        return try await withCheckedThrowingContinuation { answer = $0 }
    }

    func send(id: String, value: ComponentJSON) async throws -> CanvasFrame {
        calls.append(id)
        return try await withCheckedThrowingContinuation { answer = $0 }
    }

    func stop() { calls.append("stop") }

    func wait(for condition: () -> Bool) async {
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < end { await Task.yield() }
        #expect(condition())
    }

    func resolve(_ n: Double) async throws {
        await wait { self.answer != nil }
        let reply = try #require(answer)
        answer = nil
        reply.resume(returning: CanvasFrame(state: .object(["n": .number(n)])))
        await Task.yield()
    }

    func player() -> ChatCanvasPlayer {
        let work = CanvasWork(title: "Sample", purpose: "Test", summary: "A slider", interaction: "Change n",
                              controls: [.init(id: "n", kind: .slider, label: "n", min: 0, max: 500, step: 1),
                                         .init(id: "click", kind: .button, label: "Click")],
                              initialState: .object(["n": .number(0)]), script: "return {state}")
        let snapshot = CanvasSnapshot(basis: .example, scope: "Synthetic", capturedAt: Date(), input: .object([:]))
        let doc = CanvasDocument(work: work, snapshot: snapshot, savedState: .object(["n": .number(3)]))
        return ChatCanvasPlayer(document: doc, canRead: { self.live }, connect: { self }, release: { self.releases += 1 })
    }
}

@MainActor @Test func canvasPlayerCoalescesWithoutLosingClicksOrTheLastValue() async throws {
    let wire = PlayerWire()
    let player = wire.player()
    #expect(player.phase == .preview && player.frame.state["n"] == .number(3))
    player.send(id: "click", value: .bool(true))
    #expect(wire.calls.isEmpty)
    player.start()
    await Task.yield()
    try await wire.resolve(3)
    await wire.wait { player.phase == .running }
    for i in 1...499 { player.send(id: "n", value: .number(Double(i))) }
    player.send(id: "click", value: .bool(true))
    player.send(id: "n", value: .number(500))
    await wire.wait { wire.answer != nil }
    #expect(wire.calls == ["start", "n"])
    #expect(player.displayState["n"] == .number(500))
    #expect(player.frame.state["n"] == .number(3))
    player.pause()
    try await wire.resolve(1)
    player.send(id: "click", value: .bool(true))
    #expect(wire.calls == ["start", "n"] && !player.settled)
    player.resume()
    await Task.yield()
    try await wire.resolve(499)
    await Task.yield()
    try await wire.resolve(499)
    await Task.yield()
    try await wire.resolve(500)
    await wire.wait { player.settled }
    #expect(wire.calls == ["start", "n", "n", "click", "n"])
    #expect(player.settled && player.frame.state["n"] == .number(500))
    player.stop()
    #expect(player.frame.state["n"] == .number(3))
}

@MainActor @Test func canvasPlayerRejectsInvalidControlsAndDropsRepliesAfterStopOrRevocation() async throws {
    let wire = PlayerWire()
    let player = wire.player()
    player.start()
    await Task.yield()
    try await wire.resolve(3)
    await wire.wait { player.phase == .running }
    for value in [ComponentJSON.number(.nan), .number(501), .number(4.5), .string("3")] {
        player.send(id: "n", value: value)
        #expect(player.rejectedInput)
    }
    player.send(id: "undeclared", value: .bool(true))
    #expect(player.rejectedInput && wire.calls == ["start"])
    player.send(id: "n", value: .number(5))
    await wire.wait { wire.answer != nil }
    player.stop()
    try await wire.resolve(5)
    #expect(player.phase == .preview && player.frame.state["n"] == .number(3))
    player.start()
    await wire.wait { wire.answer != nil }
    wire.live = false
    try await wire.resolve(10)
    await wire.wait { player.phase == .preview }
    player.start()
    #expect(player.phase == .preview && player.frame.state["n"] == .number(3))
    #expect(wire.calls == ["start", "n", "stop", "start", "stop"])
}

@MainActor @Test func canvasPlayerBoundsQueueAndRequiresExplicitRetryOnError() async throws {
    let wire = PlayerWire()
    let player = wire.player()
    player.start()
    await Task.yield()
    try await wire.resolve(3)
    await wire.wait { player.phase == .running }
    for _ in 0...CanvasLimits.controlCount + 1 { player.send(id: "click", value: .bool(true)) }
    #expect(player.rejectedInput)
    await wire.wait { wire.answer != nil }
    let reply = try #require(wire.answer)
    wire.answer = nil
    reply.resume(throwing: ChatCanvasSessionError.runtime)
    await wire.wait { player.phase == .failed }
    #expect(player.phase == .failed && player.settled)
    player.resume()
    #expect(wire.calls == ["start", "click", "stop"])
    player.start()
    await Task.yield()
    try await wire.resolve(3)
    await wire.wait { player.phase == .running }
    #expect(player.phase == .running)
    player.stop()
}

@MainActor @Test func canvasRestartIgnoresAnEarlierGenerationEvenWhenItsReplyArrivesLast() async throws {
    let first = PlayerWire()
    let second = PlayerWire()
    var connections = [first, second]
    let player = ChatCanvasPlayer(document: first.player().document, canRead: { true }, connect: {
        connections.removeFirst()
    }, release: {})
    player.start()
    await first.wait { first.answer != nil }
    let token = player.generation
    player.start()
    #expect(player.generation != token)
    try await second.resolve(20)
    await second.wait { player.phase == .running }
    let revision = player.revision
    try await first.resolve(99)
    player.send(id: "n", value: .number(30))
    await second.wait { second.answer != nil }
    #expect(player.revision == revision && player.frame.state["n"] == .number(20))
    try await second.resolve(30)
    await second.wait { player.settled }
    #expect(player.frame.state["n"] == .number(30))
    #expect(first.calls == ["start", "stop"] && second.calls == ["start", "n"])
    player.stop()
}

#if DEBUG
@MainActor @Test func canvasPlayerFailedStartKeepsPreviewAndOffersExplicitRetry() async throws {
    let wire = PlayerWire()
    let player = wire.player()
    let preview = player.frame
    player.start()
    await wire.wait { wire.answer != nil }
    let reply = try #require(wire.answer)
    wire.answer = nil
    reply.resume(throwing: ChatCanvasSessionError.unavailable)
    await wire.wait { player.phase == .failed }
    let failure = try #require(player.failure)
    #expect(player.settled && player.frame == preview)
    let name = "canvas-recovery-" + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: name))
    defer { preferences.removePersistentDomain(forName: name) }
    let localization = DesktopLocalization(preferences: preferences)
    DesktopLocalization.$shared.withValue(localization) {
        for (language, fix, retry) in [(AppLanguage.english, "fix", "Retry"), (.simplifiedChinese, "修正", "重试")] {
            localization.language = language
            #expect(failure.localizedDescription.contains(fix))
            #expect(failure.localizedDescription.contains(retry))
            #expect(ChatCanvasSessionError.runtime.localizedDescription.contains(retry))
            #expect(ChatCanvasSessionError.limit.localizedDescription.contains(retry))
        }
    }
    player.resume()
    #expect(wire.calls == ["start", "stop"])
    player.start()
    try await wire.resolve(5)
    await wire.wait { player.phase == .running }
    #expect(player.failure == nil && player.frame.state["n"] == .number(5))
    player.stop()
}
#endif
