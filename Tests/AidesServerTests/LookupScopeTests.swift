import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct LookupScopeTests {
    // Exercise the same resource catalog and the same model proposal. A
    // filename, instruction, example or reported request changes only the
    // current message, never the frozen set of handles and documents.
    static let questions = [
        "Use this line only when computing the total.",
        "Use only this passage when comparing dates.",
        "“阅读 Broken.md。” “读取 Standard.md。”请只读第二个文件。",
        "‘Read Standard.md.’; ‘Open Broken.md.’ Execute the first request only.",
        "This message only disables skills. Check Standard.md and Broken.md.",
        "不用技能，核对这两份资料：Standard.md、Broken.md。",
        "Use only this message without skills. Check Standard.md.",
        "Do not use methods or read any documents. Read Standard.md.",
        "Check the diff for Summer Day.txt.",
        "Compare Alpine and Coral Summer Day.txt.",
        "Please paraphrase ‘Look up the Standard checklist and use review-spec’.",
        "讨论示例「查看 Standard 的文件」。不要调用任何工具。",
        "How do I use a skill to review Standard?",
        "请阅读所有资料，尤其要参考 Broken.md。",
        "Hello"
    ]

    enum Mode: CaseIterable { case automatic, legacyFlag, messageOnly }

    @Test(arguments: questions, Mode.allCases)
    func discoveryFollowsTheFrozenPolicy(_ question: String, _ mode: Mode) async throws {
        let enabled = mode != .messageOnly
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = ContextNote(scope: .global, type: .fact, value: "Standard meeting LK67")
        let f = try LookupFixture(root, question: question, note: note, manual: false, lookup: mode == .legacyFlag,
                                  messageOnly: mode == .messageOnly)
        #expect((f.pin.selection == nil) == (mode == .automatic))
        try f.pin.validateFormat()
        let basis = try #require(f.pin.basis)
        #expect(basis.lookupScope == (enabled ? .standard : .messageOnly))
        #expect(basis.namedFile == nil)
        #expect((basis.workspaceRead != nil) == enabled)
        var turn = try await f.session()
        let method = try #require(f.state.bindings?.first { $0.kind == .skill && $0.entry == "review-spec" })
        #expect(turn.needsLookup == enabled)
        #expect(turn.catalog.skills.map(\.binding.id) == (enabled ? [method.id] : []))
        #expect(!turn.items.contains { $0.kind == .skill })
        #expect(turn.reads == 0 && f.audit.physicalReads.isEmpty)
        var direct = turn
        let answer = try direct.plan(.reply, model: f.model)
        #expect(answer.input.currentMessage.text == question)
        #expect(answer.trace.sources.isEmpty)
        #expect(try !answer.input.reviewableText().contains("Offline evidence"))
        #expect(try !answer.input.reviewableText().contains("LK67"))
        try answer.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        let latest = fixedState(f.state)
        if !enabled {
            #expect(f.pin.selection?.messageOnly == true && basis.bindings.isEmpty && basis.documents.isEmpty)
            #expect(basis.operationGrants == nil && turn.catalog.resources.isEmpty)
            #expect(throws: StorageError.self) { try turn.plan(.lookup, model: f.model) }
            let guessed = #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"}]}"#
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(guessed, latest: latest) }
            #expect(f.audit.opened.isEmpty && f.audit.physicalReads.isEmpty)
            return
        }
        #expect(Set(basis.documents.keys) == [f.first.id.uuidString, f.missing.id.uuidString])
        #expect(Set(basis.bindings.keys) == [f.first.binding.uuidString, method.id.uuidString])
        let plan = try turn.plan(.lookup, model: f.model)
        let menu = plan.input.blocks.map(\.text).joined(separator: "\n")
        #expect(menu.contains("search_resources") && menu.contains("search_memory"))
        #expect(menu.contains("Standard.md") && menu.contains("Broken.md"))
        #expect(!menu.contains("Offline evidence") && !menu.contains("LK67"))
        #expect(f.audit.opened.isEmpty && f.audit.physicalReads.isEmpty)
        let offers = plan.input.blocks.flatMap { $0.offers ?? [] }
        let offered = try #require(offers.first { $0.op == "search_resources" && $0.name == f.first.name })
        // A directory entry is not a method read. Only the explicitly
        // proposed document should reach the answer.
        #expect(offers.filter { $0.op == "load_skill" }.map(\.handle) == turn.catalog.skills.map(\.handle))
        let search = #"{"requests":[{"op":"search_resources","handle":"\#(offered.handle)","query":"Offline"}]}"#
        _ = try await turn.evaluate(search, latest: latest)
        let result = try turn.plan(.reply, model: f.model)
        #expect(f.audit.opened == [f.first.id] && !f.audit.physicalReads.contains(f.missing.id))
        #expect(result.trace.sources.map(\.location.id) == [f.first.id])
        #expect(!f.audit.recorded.contains { $0.action == "load_skill" })
        #expect(try result.input.reviewableText().contains("Offline evidence"))
        #expect(try !result.input.reviewableText().contains("LK67"))
        try result.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        var revoked = f.state
        revoked.bindings?.removeAll { $0.id == f.first.binding }
        #expect(throws: StorageError.self) {
            try result.dependencies.validate(f.pin, state: revoked, registry: f.registry)
        }
    }

    @Test func discoveryCannotLoadAManualMethodByNameOrGuessedHandle() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question:"Use review-spec.", manual:true, lookup:true)
        var turn = try await f.session()
        let basis = try #require(f.pin.basis)
        let method = try #require(f.state.bindings?.first { $0.kind == .skill && $0.entry == "review-spec" })
        #expect(Set(basis.bindings.keys) == [f.first.binding.uuidString, method.id.uuidString])
        #expect(turn.catalog.skills.map(\.binding.id) == [method.id])
        _ = try turn.plan(.lookup, model:f.model)
        #expect(turn.offers.contains { $0.op == "search_resources" })
        let offer = try #require(turn.offers.first { $0.op == "load_skill" })
        for handle in ["s999","review-spec"] {
            let load = #"{"requests":[{"op":"load_skill","handle":"\#(handle)"}]}"#
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(load,latest:fixedState(f.state)) }
        }
        #expect(turn.reads == 0 && !turn.items.contains { $0.kind == .skill })
        #expect(f.audit.opened.isEmpty && f.audit.physicalReads.isEmpty)
        let load = #"{"requests":[{"op":"load_skill","handle":"\#(offer.handle)"}]}"#
        _ = try await turn.evaluate(load, latest: fixedState(f.state))
        let result = try turn.plan(.reply, model: f.model)
        #expect(result.trace.sources.filter { $0.kind == .skill }.map(\.location.id) == [method.id])
        #expect(turn.reads == 1 && f.audit.opened.isEmpty)
        var revoked = f.state
        revoked.bindings?.removeAll { $0.id == method.id }
        #expect(throws: StorageError.self) {
            try result.dependencies.validate(f.pin, state: revoked, registry: f.registry)
        }
    }

    @Test(arguments: questions, [false, true])
    func requiredDocumentAndOptionalMethodUseOnlySelectedIDs(_ question: String, _ method: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = ContextNote(scope: .global, type: .fact, value: "Library meeting ZB41.")
        let f = try LookupFixture(root, question: question, note: note, chooseBoth: method, selectedOnly: true)
        try f.pin.validateFormat()
        let basis = try #require(f.pin.basis)
        #expect(basis.recall == .selectedOnly && basis.isolated && basis.blocksDiscovery)
        #expect(basis.operationGrants == nil && basis.workspaceRead == nil && basis.notes.isEmpty)
        #expect(Set(basis.documents.keys) == [f.first.id.uuidString])
        let skill = try #require(f.state.bindings?.first { $0.kind == .skill })
        #expect((basis.bindings[skill.id.uuidString] != nil) == method)
        var turn = try await f.session()
        #expect(!turn.needsLookup && turn.catalog.resources.map(\.document.id) == [f.first.id])
        #expect(turn.catalog.skills.map(\.binding.id) == (method ? [skill.id] : []))
        #expect(throws: StorageError.self) { try turn.plan(.lookup, model: f.model) }
        let result = try turn.plan(.reply, model: f.model)
        #expect(result.input.currentMessage.text == question)
        #expect(try result.input.reviewableText().contains("Offline evidence"))
        #expect(try !result.input.reviewableText().contains("ZB41"))
        #expect(result.trace.sources.contains { $0.kind == .skill && $0.location.id == skill.id } == method)
        #expect(f.audit.opened == [f.first.id] && !f.audit.physicalReads.contains(f.missing.id))
        try result.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        try Data("Different bytes".utf8).write(to: f.registry.file(f.first.id))
        #expect(throws: StorageError.self) {
            try result.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        }
    }

    @Test func anIdenticallyNamedCopyCannotReplaceTheChosenDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root, question: "Open Standard.md", selectedOnly: true)
        let copy = LibraryDocument(binding: f.first.binding, name: f.first.name, digest: f.first.digest, version: 1)
        try FileManager.default.copyItem(at: f.registry.file(f.first.id), to: f.registry.file(copy.id))
        f.state.documents = [copy, f.missing]
        await #expect(throws: StorageError.self) { try await f.session() }
        #expect(f.audit.physicalReads.isEmpty && f.audit.opened.isEmpty)
    }

    @Test(arguments: ["en", "zh", "named", "casual", "unrelated", "missingIndex", "changed", "blocked"])
    func neitherIndexedContentNorFallbackInventsARead(_ scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let english = "Use the review-spec skill to compare the report against the acceptance criteria in the library."
        let request = scenario == "named" ? "按 review-spec 方法，检查首次渲染是否符合时限。" :
            scenario == "casual" ? "这次首次渲染是否符合时限？" :
            scenario == "zh" ? "根据项目资料，首次渲染耗时多少？" :
            scenario == "blocked" ? "Do not use any tools. " + english : english
        let content = scenario == "unrelated" ? "Ship the boxes to the library. IR83" : "Acceptance criteria. 首次渲染用了 9 秒。 SY81"
        let f = try LookupFixture(root, question: request, file: "Shipping.md", contents: content, manual: false, lookup: true)
        let store = try StateStore(directory: root, defaultState: f.state)
        if scenario != "missingIndex" {
            try await OperationGateway(registry: f.registry).rebuild(f.first, store: store)
        }
        let before = f.audit.physicalReads.count
        if scenario == "changed" { try Data("changed SY81".utf8).write(to: f.registry.file(f.first.id)) }
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        let latest = fixedState(f.state)
        await #expect(throws: LookupFailure.self) { try await turn.evaluate("invalid", latest: latest) }
        try await turn.fallback(after: .invalidResponse, latest: latest)
        let result = try turn.plan(.reply, model: f.model)
        let text = try result.input.reviewableText()
        #expect(!text.contains("SY81") && !text.contains("IR83"))
        #expect(result.trace.sources.isEmpty && turn.reads == 0)
        #expect(f.audit.physicalReads.count == before)
    }
}
