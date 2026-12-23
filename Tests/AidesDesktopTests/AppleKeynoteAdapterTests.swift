import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleKeynoteAdapterTests {
    @Test func missingShowInvalidScopesAndExpiredRequestsFailBeforeAnyApplicationAccess() async throws {
        let sample = FileDeviceSample()
        let adapter = AppleKeynoteAdapter()
        let call = sample.work("next", "bound", profile: "apple.keynote")
        let request = AppleServiceRequest(invocation: call, expires: .distantFuture, validate: {})
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(request) }
        adapter.disconnect()
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(request) }
        let expired = AppleServiceRequest(invocation: call, expires: .distantPast, validate: {})
        await #expect(throws: AppleFailure.timeout) { try await adapter.execute(expired) }
        let revoked = AppleServiceRequest(invocation: call, expires: .distantFuture) { throw AppleFailure.revoked }
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(revoked) }
        for actions in [["next", "inspect"], ["present"], ["bad"]] {
            await #expect(throws: AppleFailure.unauthorized) {
                try await adapter.selectSource(sample.sourceRequest(.keynote, actions: actions))
            }
        }
        #expect(KeynoteShowScope(call) == KeynoteShowScope(sample.work("stop", "bound", profile: "apple.keynote")))
        #expect(KeynoteShowScope(call) != KeynoteShowScope(sample.work("stop", "other", profile: "apple.keynote")))
        #expect(KeynoteShowScope(call) != KeynoteShowScope(sample.work("next", "bound", generation: UUID(), profile: "apple.keynote")))
        #expect(KeynoteShowScope(call) != KeynoteShowScope(sample.work("next", "bound", target: UUID(), profile: "apple.keynote")))
    }

    @Test func presentationRequiresTheSpecifiedUnlockedConsoleAndCannotReplay() async throws {
        for (session, failure) in [(AppleSession.locked, AppleFailure.locked), (.headless, .headless)] {
            let registry = AppleServiceRegistry([AppleKeynoteAdapter()], session: { session }, permits: { _, _ in true })
            let call = KeynoteFixture.invocation("present", ["version": .string("pin"), "slide": .number(1)])
            func attempt(on device: UUID) async -> AppleFailure? {
                await registry.invoke(call, workspace: call.workspace, device: device, expires: .distantFuture) {
                    Issue.record("The request reached the lease despite a missing console")
                    throw AppleFailure.revoked
                }.failure
            }
            #expect(await attempt(on: UUID()) == .unauthorized)
            #expect(await attempt(on: call.target) == failure)
            #expect(await attempt(on: call.target) == .conflict)
        }
    }

    @Test func stageRealFileAndReopenBeforePublishingOnce() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let original = sample.root.appending(path: "Presentation.key")
        let name = "第二份.key"
        let deck = try IWorkArchive.store(SyntheticKeynote.members().map { ($0.key, $0.value) })
        try deck.write(to: original)
        let choice = IWorkChoice(document: original, image: nil, folder: sample.root)
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let record = try await IWorkBookmark.create(choice,
            request: sample.sourceRequest(.keynote, actions: ["inspect", "savecopy"]), target: .keynote, access: access)
        let inspect = sample.invoke("inspect", record)
        let preview = try await IWorkFiles.run(inspect, target: .keynote, access: access, source: true) { stage in
            try await Self.perform(inspect, stage: stage)
        }
        #expect(preview["version"] == .string(record.version))
        #expect(preview["notes"] == nil)
        let save = sample.invoke("savecopy", record, name: name, version: record.version)
        let result = try await IWorkFiles.run(save, target: .keynote, access: access,
                                              source: true, version: record.version, name: name) { stage in
            try await Self.perform(save, stage: stage)
        }
        #expect(result == .object(["name": .string(name), "status": .string("verified"),
                                   "state": .string("local"), "slides": .number(2)]))
        #expect(try Data(contentsOf: original) == deck)
        #expect(try Data(contentsOf: sample.root.appending(path: name)) == deck)
        await #expect(throws: AppleFailure.conflict) {
            try await IWorkFiles.run(save, target: .keynote, access: access,
                                     source: true, version: record.version, name: name) { _ in
                Issue.record("An occupied target reached the event transport")
            }
        }
    }

    private nonisolated static func perform(_ request: AppleServiceRequest, stage: IWorkStage) async throws -> ComponentJSON {
        let call = request.invocation
        let plan = try KeynotePlan(call)
        let peer = try KeynotePeer()
        let session = try AutomationSession(target: .keynote, operation: call.operation, files: stage.files,
            notes: nil, terms: ["KnSd", "KnMs", "imag", "NmTb", "shct"], preflight: { _ in }) { op, args in
            if op == .save {
                let output = try #require(stage.output)
                #expect(args["kfil"]?.fileURLValue == output)
                let source = try #require(stage.document)
                try Data(contentsOf: source).write(to: output, options: .withoutOverwriting)
                peer.path = output
                return .null()
            }
            return try peer.send(op, args)
        }
        let outcome = try session.run { ae in
            try KeynoteOutcome.perform(plan, generation: call.generation, stage: stage, ae: ae)
        }
        #expect(peer.path == nil)
        return try await outcome.finish(plan, stage: stage)
    }
}
