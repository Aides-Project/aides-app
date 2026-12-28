import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct SkillIdentifierScopeTests {
    enum Binding: CaseIterable, Sendable { case automatic, manual, selected, disabled }

    // Keep the document, method ID and read verb fixed within each language.
    // A method required for this read cannot be silently dropped or substituted.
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
        let enabled = access == .automatic || access == .selected
        try await check(question, access: access, document: enabled, method: enabled)
    }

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
    func directInstructionOnly(_ question: String, _ document: Bool, _ method: Bool) async throws {
        try await check(question, access: .automatic, document: document, method: method)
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
        let ids: Set<UUID> = document ? [f.first.id] : []
        let methods: Set<UUID> = method ? [skill.id] : []
        #expect(Set(basis.documents.keys) == Set(ids.map(\.uuidString)))
        #expect(basis.bindings.keys.contains(skill.id.uuidString) == method)
        #expect(basis.operationGrants == nil && basis.workspaceRead?.hasSearchTargets != true)
        #expect(Set(turn.catalog.skills.map(\.binding.id)) == methods)
        #expect(turn.catalog.operations.isEmpty)
        try await turn.fallback(latest: fixedState(f.state))
        let wire = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(wire.contains("Offline evidence") == document)
        #expect(wire.contains("Compare the supplied draft") == method)
        #expect(Set(f.audit.physicalReads) == ids)
        let loads = f.audit.recorded.filter { ["load_skill", "selected_skill"].contains($0.action) }
        #expect(loads.compactMap(\.target) == Array(methods))
        #expect(!f.audit.recorded.contains { ["read_operation", "invoke_operation"].contains($0.action) })
    }
}
