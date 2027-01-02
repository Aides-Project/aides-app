import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AgentLoopTests {
    @Test func anotherConnectorNeedsOnlyLogicalDependenciesAndVerifiedObservations() {
        let now = ContinuousClock.now
        let probe = UUID(), check = UUID()
        let catalog = [AgentLoop.Step(id: check, requires: [probe]), .init(id: probe, requires: [])]
        let core = AgentLoop()
        func decide(_ done: Set<UUID>, paused: Bool = false) -> AgentLoop.Action {
            core.next(eligible: false, consumed: 0, reads: 0, now: now, deadline: now,
                      steps: catalog, completed: done, paused: paused)
        }
        #expect(decide([]) == .perform(probe))
        #expect(decide([probe]) == .perform(check))
        #expect(decide([probe], paused: true) == .wait)
        #expect(decide([probe, check]) == .answer)
        #expect(decide([UUID()]) == .wait)
    }

    @Test func aLiveDeadlineAndProgressSurviveTheOldCounters() throws {
        let start = ContinuousClock.now
        let end = start + .seconds(35)
        var loop = AgentLoop()
        func next(_ seconds: Int, calls: Int = 0, reads: Int = 0) -> AgentLoop.Action {
            loop.next(eligible: true, consumed: calls, reads: reads, now: start + .seconds(seconds), deadline: end)
        }
        #expect(next(0) == .lookup(until: start + .seconds(12)))
        #expect(next(32, calls: 2, reads: 5) == .lookup(until: end))
        #expect(next(35) == .answer)
        #expect(next(0, calls: 3) == .lookup(until: start + .seconds(12)))
        #expect(next(0, reads: 6) == .lookup(until: start + .seconds(12)))
        #expect(loop.next(eligible: false, consumed: 0, reads: 0, now: start, deadline: end) == .answer)
        let partial = BatchObservation(answer: false, duplicateOnly: false, gained: true,
                                       adjusted: false, verified: 1, missing: 1)
        let phase = loop.observe(partial)
        #expect(phase == .gap)
        loop = try AppJSON.decoder().decode(AgentLoop.self, from: AppJSON.encoder().encode(loop))
        #expect(next(2, calls: 3, reads: 6) == .lookup(until: start + .seconds(14)))
        let adjusted = loop.observe(.init(answer: false, duplicateOnly: false, gained: true,
                                          adjusted: true, verified: 2, missing: 0))
        #expect(adjusted == .adjusted)
        #expect(next(4) == .lookup(until: start + .seconds(16)))
    }

    @Test func openingOneResultDoesNotCompleteAnOpenDirectorySearch() throws {
        var loop = AgentLoop()
        _ = loop.observe(.init(answer: false, duplicateOnly: false, gained: true,
                               adjusted: false, verified: 0, missing: 1, openDiscovery: true))
        loop = try AppJSON.decoder().decode(AgentLoop.self, from: AppJSON.encoder().encode(loop))
        _ = loop.observe(.init(answer: false, duplicateOnly: false, gained: true,
                               adjusted: false, verified: 1, missing: 0, openDiscovery: true))
        #expect(!loop.finished)
        let now = ContinuousClock.now
        #expect(loop.next(eligible: true, consumed: 2, reads: 2, now: now, deadline: now + .seconds(1)) ==
                .lookup(until: now + .seconds(1)))
        #expect(loop.next(eligible: true, consumed: 3, reads: 2, now: now, deadline: now + .seconds(1)) ==
                .lookup(until: now + .seconds(1)))
        _ = loop.observe(.init(answer: true, duplicateOnly: false, gained: false,
                               adjusted: false, verified: 1, missing: 0, openDiscovery: true))
        #expect(loop.finished)
    }

    @Test func absenceIsNotEvidenceAndFallbackCannotResetTheLoop() {
        var loop = AgentLoop()
        let gap = BatchObservation(answer: false, duplicateOnly: false, gained: false, adjusted: false,
                                   verified: 0, missing: 1)
        _ = loop.observe(gap)
        #expect(!loop.finished)
        _ = loop.observe(gap)
        #expect(!loop.finished && loop.verified == 0 && loop.missing == 1)
        var repeated = AgentLoop()
        _ = repeated.observe(.init(answer: false, duplicateOnly: true, gained: false,
                                   adjusted: false, verified: 1, missing: 0))
        #expect(!repeated.finished)
        var fallback = AgentLoop()
        let first = fallback.beginFallback()
        let again = fallback.beginFallback()
        #expect(first && !again && fallback.finished)
    }
}

extension AgentLoopTests {
    @Test func aNewChecksumConnectorUsesTheSameLoopAndAuditedScope() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        let gateway = OperationGateway(registry: f.registry)
        let bytes = Data("abc".utf8)
        let checksum = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let step = AgentLoop.Step(id: UUID(), requires: [])
        let loop = AgentLoop()
        var done: Set<UUID> = []
        let now = ContinuousClock.now
        func next() -> AgentLoop.Action {
            loop.next(eligible: false, consumed: 0, reads: 0, now: now,
                      deadline: now, steps: [step], completed: done)
        }
        // Test-only connector. Its only possible input is this fixture.
        let connector = { (id: UUID) throws -> String in
            guard id == step.id else { throw OperationGateway.Denied() }
            let scope = try gateway.policy.scope(for: f.pin, in: f.state)
            return try gateway.observed("test.checksum", scope: scope, key: id.uuidString) {
                LocalImport.digest(bytes)
            }
        }
        guard case .perform(let id) = next() else { Issue.record("Skipped connector"); return }
        #expect(throws: OperationGateway.Denied.self) { try connector(UUID()) }
        let observation = try connector(id)
        #expect(next() == .perform(id))
        if observation == checksum { done.insert(id) }
        #expect(next() == .answer)
        let checks = f.audit.recorded.filter { $0.action == "test.checksum" }
        #expect(checks.count == 1 && checks.first?.scope.run == f.work.id && checks.first?.outcome == .completed)
    }
}
