import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleDictionaryAdapterTests {
    private let workspace = UUID(), area = UUID(), installation = UUID(), binding = UUID()
    private let target = UUID(), generation = UUID()
    private let adapter = AppleDictionaryAdapter(reader: AppleDictionaryReader(
        detect: { text, _ in CFRange(location: 0, length: text.utf16.count) }, define: { _, _ in "水果" }))

    private func call(resource: String = "", selection: Bool = false,
                      origin: UUID? = nil, target: UUID? = nil, generation: UUID? = nil, installation: UUID? = nil,
                      area: UUID? = nil, workspace: UUID? = nil, binding: UUID? = nil,
                      caller: String = "view", operation: String = "lookup",
                      mutation: Bool = false, component: String = "sample") -> AppleInvocation {
        .init(workspace: workspace ?? self.workspace, origin: origin ?? self.target, host: nil, approver: nil,
              target: target ?? self.target, area: area ?? self.area, project: nil, component: component,
              installation: installation ?? self.installation, binding: binding ?? self.binding,
              generation: generation ?? self.generation, resource: resource,
              profile: "apple.dictionary", operation: selection ? "selectSource" : operation,
              input: selection ? .object(["actions": .array([.string("lookup")])]) : .object(["text": .string("apple")]),
              mutation: mutation, authorization: selection, caller: caller)
    }

    private func select() async throws -> AppleSourceSelection {
        try await adapter.selectSource(.init(invocation: call(selection: true), actions: ["lookup"],
                                             expires: .distantFuture, validate: {}))
    }

    @Test func capabilityAndExplicitSelectionRemainReadOnly() async throws {
        #expect(await adapter.status() == .init(profile: "apple.dictionary", access: .authorized, operations: ["lookup"]))
        let source = try await select()
        #expect(source.resourceID.count == 64 && !source.label.isEmpty)
        let wrong = AppleSourceRequest(invocation: call(selection: true), actions: ["lookup", "list"],
                                       expires: .distantFuture, validate: {})
        await #expect(throws: AppleFailure.invalid) { try await adapter.selectSource(wrong) }
        let locked = AppleSourceRequest(invocation: call(selection: true), actions: ["lookup"],
                                        expires: .distantFuture) { throw AppleFailure.locked }
        await #expect(throws: AppleFailure.locked) { try await adapter.selectSource(locked) }

        let id = source.resourceID
        for invocation in [call(resource: id, caller: "widget"), call(resource: id, operation: "export"),
                           call(resource: id, mutation: true), call(selection: true)] {
            let request = AppleServiceRequest(invocation: invocation, expires: .distantFuture, validate: {})
            await #expect(throws: AppleFailure.invalid) { try await adapter.execute(request) }
        }
    }

    @Test(arguments: ["view", "agent"])
    func pairedOriginUsesOnlyTheBoundTargetAndLiveLease(_ caller: String) async throws {
        let id = try await select().resourceID
        let peer = UUID()
        let registry = AppleServiceRegistry([adapter], session: { .interactive }, permits: { _, _ in true })
        for origin in [target, peer] {
            let lookup = call(resource: id, origin: origin, caller: caller)
            let wrong = await registry.invoke(lookup, workspace: workspace, device: peer, expires: .distantFuture) {}
            #expect(wrong.failure == .unauthorized && wrong.value == nil)
            let result = await registry.invoke(lookup, workspace: workspace, device: target, expires: .distantFuture) {}
            #expect(result.value?["definition"] == .string("水果"))
            let replay = await registry.invoke(lookup, workspace: workspace, device: target, expires: .distantFuture) {}
            #expect(replay.failure == .conflict && replay.value == nil)
        }
        let redirected = call(resource: id, origin: peer, target: peer, caller: caller)
        await #expect(throws: AppleFailure.unauthorized) {
            try await adapter.execute(.init(invocation: redirected, expires: .distantFuture, validate: {}))
        }
        let remote = call(resource: id, origin: peer, caller: caller)
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.execute(.init(invocation: remote, expires: .distantFuture) { throw AppleFailure.revoked })
        }
    }

    @Test func sourceCannotBeReplayedInAnotherScope() async throws {
        let id = try await select().resourceID
        for invocation in [call(resource: id, target: UUID()), call(resource: id, generation: UUID()),
                           call(resource: id, installation: UUID()), call(resource: id, area: UUID()),
                           call(resource: id, workspace: UUID()), call(resource: id, binding: UUID()),
                           call(resource: id, component: "other"), call(resource: "")] {
            let request = AppleServiceRequest(invocation: invocation, expires: .distantFuture, validate: {})
            await #expect(throws: AppleFailure.unauthorized) { try await adapter.execute(request) }
        }
    }

    @Test func leaseMustRemainValidUntilDeliveryAndNewRequestsCanRecover() async throws {
        actor Lease {
            var first = true
            func check() throws {
                guard first else { throw AppleFailure.revoked }
                first = false
            }
        }
        let id = try await select().resourceID
        let lease = Lease()
        let stale = AppleServiceRequest(invocation: call(resource: id, origin: UUID(), caller: "agent"), expires: .distantFuture) {
            try await lease.check()
        }
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(stale) }
        adapter.disconnect()
        for caller in ["view", "agent"] {
            let invocation = call(resource: id, caller: caller)
            let offline = AppleServiceRequest(invocation: invocation, expires: .distantFuture) { throw AppleFailure.offline }
            await #expect(throws: AppleFailure.offline) { try await adapter.execute(offline) }
            let fresh = AppleServiceRequest(invocation: call(resource: id, caller: caller),
                                            expires: .distantFuture, validate: {})
            let value = try await adapter.execute(fresh)
            #expect(value["definition"] == .string("水果"))
            #expect(value["source"] == .string("system"))
            #expect(value.objectValue?.count == 5)
        }
    }

    #if DEBUG
    @Test func selectionMessagesKeepSystemDefinitionsVerbatimInBothLanguages() async throws {
        let suite = "AppleDictionaryTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        try await DesktopLocalization.$shared.withValue(localization) {
            let missing = AppleDictionaryResult(term: "q", definition: nil)
            let known = AppleDictionaryResult(term: "apple", definition: "A [fruit]")
            localization.language = .english
            #expect(known.message == "A [fruit]")
            #expect(known.sourceLabel == "First match in the system dictionary")
            #expect(missing.message.contains("Dictionary settings"))
            let english = try await select()
            #expect(english.label == "Enabled macOS dictionaries")
            localization.language = .simplifiedChinese
            #expect(known.message == "A [fruit]")
            #expect(known.sourceLabel == "系统词典的首个匹配")
            #expect(missing.message.contains("未找到释义"))
            let chinese = try await select()
            #expect(chinese.label == "macOS 已启用的词典")
            let long = AppleDictionaryResult(term: "a", definition: String(repeating: "a", count: 9000))
            #expect(long.message.hasSuffix("此处仅显示部分释义。"))
        }
    }
    #endif
}
