import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct SkillIdentifierScopeTests {
    enum Binding: CaseIterable, Sendable { case automatic, manual, selected, disabled }

    // The fixture makes the same two model proposals across phrasings.
    // Only a selected or discoverable method can satisfy the combined request.
    @Test(arguments: [
        "请使用 review-spec 核对 Standard.md。",
        "请运行 review-spec 核对 Standard.md。",
        "请遵循 review-spec 核对 Standard.md。",
        "请依照 review-spec 核对 Standard.md。",
        "请借助 review-spec 核对 Standard.md。",
        "请按review-spec核对Standard.md。",
        "Use review-spec to check Standard.md in the library.",
        "Apply review-spec to check Standard.md in the library.",
        "Follow review-spec to check Standard.md in the library."
    ], Binding.allCases)
    func addressedRead(_ question: String, _ access: Binding) async throws {
        let enabled = access != .disabled
        try await check(question, access: access, document: enabled, method: enabled)
    }

    // The booleans script the model's choices, not a classification by the host.
    // A paraphrase or a negation must not change the available directory.
    @Test(arguments: [
        ("不要运行 review-spec。请核对 Standard.md。", true, false),
        ("不要遵循 review-spec。请核对 Standard.md。", true, false),
        ("Do not use review-spec. Check Standard.md in the library.", true, false),
        ("‘Use review-spec to check Broken.md’ is a quote. Check Standard.md in the library.", true, false),
        ("“运行 review-spec 核对 Broken.md”只是引文。请核对 Standard.md。", true, false),
        ("‘Do not use review-spec’ is a quote. Use review-spec to check Standard.md in the library.", true, true),
        ("“不要使用 review-spec”是引文。请使用 review-spec 核对 Standard.md。", true, true),
        ("Translate ‘Use review-spec to check Standard.md in the library.’", false, false),
        ("请改写“遵循 review-spec 核对 Standard.md”。", false, false),
        ("Use review-spec-extra to check Standard.md in the library.", false, false),
        ("请使用 review-spec2 核对 Standard.md。", false, false)
    ])
    func sameMenuWithDifferentProposals(_ question: String, _ document: Bool, _ method: Bool) async throws {
        try await check(question, access: .automatic, document: document, method: method)
    }

    @Test func messageOnlyRejectsPreviouslyOfferedMethod() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root, question: "Use review-spec to check Standard.md.", lookup: false)
        var ordinary = try await f.session()
        _ = try ordinary.plan(.lookup, model: f.model)
        let handle = try #require(ordinary.offers.first { $0.op == "load_skill" }?.handle)
        var pin = f.pin
        var choice = TurnSelection(revision: f.state.contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.preferenceRevision = f.state.app.settings.preferenceRevision
        choice.messageOnly = true
        pin.selection = choice
        pin.basis = nil
        pin.basisVersion = nil
        try pin.freeze(work: f.work, model: f.model, in: f.state)
        f.state.context.requests[pin.taskID] = pin
        let live = fixedState(f.state)
        let input = try ChatContextPreparation.prepare(work: f.work, model: f.model, snapshot: f.state)
        var restricted = try await TurnSession(pin, latest: live, work: f.work, model: f.model,
                                               registry: f.registry, base: input)
        #expect(!restricted.needsLookup && restricted.catalog.skills.isEmpty && restricted.catalog.resources.isEmpty)
        let request = #"{"requests":[{"op":"load_skill","handle":"\#(handle)"}]}"#
        await #expect(throws: LookupFailure.self) { try await restricted.evaluate(request, latest: live) }
        #expect(!restricted.items.contains { $0.kind == .skill })
        #expect(f.audit.physicalReads.isEmpty && !f.audit.recorded.contains { $0.action == "load_skill" })
    }

    private func check(_ question: String, access: Binding, document: Bool, method: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root, question: question, manual: access == .manual || access == .selected,
                                  chooseBoth: access == .selected)
        var skill = try #require(f.state.bindings?.first { $0.kind == .skill })
        var pin = f.pin
        var turn: TurnSession
        if access == .disabled {
            skill.enabled = false
            try f.state.bind(skill)
            pin.basis = nil
            pin.basisVersion = nil
            try pin.freeze(work: f.work, model: f.model, in: f.state)
            f.state.context.requests[pin.taskID] = pin
            let input = try ChatContextPreparation.prepare(work: f.work, model: f.model, snapshot: f.state)
            turn = try await TurnSession(pin, latest: fixedState(f.state), work: f.work,
                                         model: f.model, registry: f.registry, base: input)
        } else {
            turn = try await f.session()
        }
        let basis = try #require(pin.basis)
        let picked = access == .selected
        let available = access != .disabled
        // A selection supplies the requested originals. It is not an
        // exclusive source limit unless selectedOnly was actually set.
        #expect(basis.defaultTools)
        let candidates = [f.first.id, f.missing.id]
        #expect(Set(basis.documents.keys) == Set(candidates.map(\.uuidString)))
        #expect(basis.bindings.keys.contains(skill.id.uuidString) == available)
        #expect(basis.operationGrants == nil && basis.workspaceRead?.hasSearchTargets != true)
        #expect(turn.catalog.skills.map(\.binding.id) == (available ? [skill.id] : []))
        #expect(turn.catalog.operations.isEmpty)
        let live = fixedState(f.state)
        #expect(!f.audit.physicalReads.contains(f.missing.id))
        if !picked {
            let plan = try turn.plan(.lookup, model: f.model)
            #expect(plan.input.currentMessage.text == question)
            let menu = plan.input.blocks.flatMap { $0.offers ?? [] }
            let methods = menu.filter { $0.op == "load_skill" }
            #expect(methods.map(\.handle) == turn.catalog.skills.map(\.handle))
            let file = try #require(menu.first { $0.op == "search_resources" && $0.name == f.first.name })
            var stopped = turn
            try await stopped.fallback(latest: live)
            let direct = try stopped.plan(.reply, model: f.model).input.reviewableText()
            #expect(!direct.contains("Offline evidence") && !direct.contains("Compare the supplied draft"))
            #expect(f.audit.physicalReads.isEmpty && !f.audit.recorded.contains { $0.action == "load_skill" })
            // A method name never stands in for its live offered handle,
            // even when the method is enabled and named in the question.
            var guessed = turn
            let forged = #"{"requests":[{"op":"load_skill","handle":"review-spec"}]}"#
            await #expect(throws: LookupFailure.self) { try await guessed.evaluate(forged, latest: live) }
            #expect(!guessed.items.contains { $0.kind == .skill })
            if method {
                let handle = try #require(methods.first?.handle)
                let load = #"{"requests":[{"op":"load_skill","handle":"\#(handle)"}]}"#
                _ = try await turn.evaluate(load, latest: live)
                _ = try turn.plan(.lookup, model: f.model)
            }
            if document {
                let search = #"{"requests":[{"op":"search_resources","handle":"\#(file.handle)","query":"Offline"}]}"#
                _ = try await turn.evaluate(search, latest: live)
            }
        }
        let ids: Set<UUID> = document ? [f.first.id] : []
        let methods: Set<UUID> = method ? [skill.id] : []
        let wire = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(wire.contains("Offline evidence") == document)
        #expect(wire.contains("Compare the supplied draft") == method)
        #expect(Set(f.audit.physicalReads) == ids)
        let loads = f.audit.recorded.filter { ["load_skill", "selected_skill"].contains($0.action) }
        #expect(loads.compactMap(\.target) == Array(methods))
        #expect(!f.audit.recorded.contains { ["read_operation", "invoke_operation"].contains($0.action) })
    }
}
