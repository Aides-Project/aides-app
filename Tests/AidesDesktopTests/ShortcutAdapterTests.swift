import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesDesktop

private final class FakeShortcuts: ShortcutProvider, Sendable {
    struct State {
        var items: [ShortcutIdentity]
        var version = "10.0"
        var lists = 0
        var viewed = [ShortcutIdentity]()
        var runs = [ShortcutPayload]()
        var result: Result<Data, AppleFailure> = .success(Data("OK".utf8))
    }
    let state: Mutex<State>
    init(_ items: [ShortcutIdentity]) { state = Mutex(State(items: items)) }

    func status() async -> AppleServiceStatus {
        AppleServiceStatus(profile: "apple.shortcuts", access: .authorized, version: "10.0", operations: ["inspect", "run"])
    }
    func list(expires: Date, check: @escaping ShortcutCheck) async throws -> ShortcutCatalog {
        try await check()
        return state.withLock {
            $0.lists += 1
            return ShortcutCatalog(items: $0.items, version: $0.version)
        }
    }
    func view(_ item: ShortcutIdentity, version: String, expires: Date, check: @escaping ShortcutCheck) async throws {
        try await check()
        state.withLock { $0.viewed.append(item) }
    }
    func run(_ item: ShortcutIdentity, version: String, input: ShortcutPayload, output: ShortcutOutput,
             expires: Date, check: @escaping ShortcutCheck) async throws -> Data {
        try await check()
        return try state.withLock { value in
            try ShortcutCatalog(items: value.items, version: value.version).require(item, version)
            value.runs.append(input)
            return try value.result.get()
        }
    }
}

@MainActor private final class FakeShortcutPicker: ShortcutPicker {
    let scope: ShortcutScope
    var selectedFile: ComponentFilePin?
    var cancelled = false
    var onSelect = {}
    init(_ scope: ShortcutScope) { self.scope = scope }
    func choose(_ catalog: ShortcutCatalog, actions: Set<String>, expires: Date,
                view: @escaping ShortcutView) async throws -> ShortcutChoice {
        guard let item = catalog.items.first, !cancelled else { throw AppleFailure.cancelled }
        try await view(item)
        onSelect()
        return ShortcutChoice(item: item, scope: scope)
    }
    func file(for choice: ShortcutChoice, expires: Date, check: @escaping ShortcutCheck) async throws -> ComponentFilePin {
        guard let selectedFile, !cancelled else { throw AppleFailure.cancelled }
        return selectedFile
    }
    func cancel() { cancelled = true }
}

@MainActor struct ShortcutAdapterTests {
    private let f = ShortcutFixture()
    private var select: AppleInvocation {
        f.call("selectSource", .object(["actions": .array([.string("inspect"), .string("run")])]))
    }
    private var source: AppleSourceRequest {
        AppleSourceRequest(invocation: select, actions: ["inspect", "run"], expires: .now.addingTimeInterval(15), validate: {})
    }
    private let message = ComponentJSON.object(["text": .string("合成输入")])

    @Test func onlyTheSelectedItemLeavesThePicker() async throws {
        let provider = FakeShortcuts([f.item, ShortcutIdentity(id: UUID(), name: "Unrelated")])
        let picker = FakeShortcutPicker(f.scope)
        let adapter = AppleShortcutsAdapter(provider: provider, picker: picker)
        #expect(await adapter.status().operations == ["inspect", "run"])
        #expect(provider.state.withLock { $0.lists } == 0)
        let binding = try await adapter.selectSource(source)
        #expect(binding.label.contains(f.item.name) && binding.label.contains(f.scope.purpose))
        #expect(!binding.label.contains("Unrelated") && !binding.label.contains(f.item.id.uuidString))
        #expect(provider.state.withLock { $0.viewed } == [f.item])
        let inspect = f.call("inspect", resource: binding.resourceID)
        let metadata = try await adapter.execute(.init(invocation: inspect, expires: source.expires, validate: {}))
        #expect(metadata == f.scope.inspect(f.item, version: "10.0"))
        #expect(provider.state.withLock { $0.viewed.count == 1 && $0.runs.isEmpty })
        let call = f.call("run", message, resource: binding.resourceID)
        let result = try await adapter.execute(.init(invocation: call, expires: source.expires, validate: {}))
        #expect(result["stepsVerified"] == .bool(false))
        #expect(result["text"] == .string("OK"))
        #expect(provider.state.withLock { $0.runs } == [.text(Data("合成输入".utf8))])
    }

    @Test func changesAndRevocationsStopBeforeDispatch() async throws {
        let provider = FakeShortcuts([f.item])
        let picker = FakeShortcutPicker(f.scope)
        let adapter = AppleShortcutsAdapter(provider: provider, picker: picker)
        let binding = try await adapter.selectSource(source)
        picker.onSelect = { provider.state.withLock { $0.version = "10.1" } }
        await #expect(throws: AppleFailure.conflict) { try await adapter.selectSource(source) }
        let call = f.call("run", message, resource: binding.resourceID)
        let request = AppleServiceRequest(invocation: call, expires: source.expires, validate: {})
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(request) }
        let f = self.f
        for changed in [[], [ShortcutIdentity(id: f.item.id, name: "Renamed")],
                        [ShortcutIdentity(id: UUID(), name: f.item.name)]] {
            provider.state.withLock { $0.items = changed; $0.version = "10.0" }
            await #expect(throws: AppleFailure.conflict) { try await adapter.execute(request) }
        }
        provider.state.withLock { $0.items = [f.item] }
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.execute(.init(invocation: call, expires: source.expires, validate: { throw AppleFailure.revoked }))
        }
        await #expect(throws: AppleFailure.timeout) {
            try await adapter.execute(.init(invocation: call, expires: .distantPast, validate: {}))
        }
        adapter.disconnect()
        await #expect(throws: AppleFailure.cancelled) { try await adapter.selectSource(source) }
        #expect(provider.state.withLock { $0.runs.isEmpty })
    }

    @Test func noImplicitFileAndNoUnrequestedOutput() async throws {
        let provider = FakeShortcuts([f.item])
        let picker = FakeShortcutPicker(.init(input: .file, output: .none, purpose: "test", actions: f.scope.actions))
        let adapter = AppleShortcutsAdapter(provider: provider, picker: picker)
        let selection = try await adapter.selectSource(source)
        let request = AppleServiceRequest(invocation: f.call(resource: selection.resourceID), expires: source.expires, validate: {})
        await #expect(throws: AppleFailure.cancelled) { try await adapter.execute(request) }
        #expect(provider.state.withLock { $0.runs.isEmpty })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        try Data("test".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let pin = try ShortcutFileCopy.pin(url)
        picker.selectedFile = pin
        provider.state.withLock { $0.result = .success(Data()) }
        let result = try await adapter.execute(request)
        #expect(result["outputType"] == .string("none") && result["text"] == .string(""))
        #expect(provider.state.withLock { $0.runs } == [.file(pin)])
    }

    @Test func unknownResultsNeverReplayAndHeadlessRequestsNeverLaunch() async throws {
        for response in [Result<Data, AppleFailure>.failure(.unknown),
                         .success(Data(repeating: 120, count: ShortcutScope.outputLimit + 1)), .success(Data([255]))] {
            let provider = FakeShortcuts([f.item])
            provider.state.withLock { $0.result = response }
            let adapter = AppleShortcutsAdapter(provider: provider, picker: FakeShortcutPicker(f.scope))
            let registry = AppleServiceRegistry([adapter], session: { .interactive })
            let selection = try await adapter.selectSource(source)
            let request = f.call("run", message, resource: selection.resourceID)
            let expires = source.expires
            func offer(_ registry: AppleServiceRegistry) async -> AppleFailure? {
                await registry.invoke(request, workspace: f.workspace, device: f.target, expires: expires, lease: {}).failure
            }
            #expect(await offer(AppleServiceRegistry([adapter], session: { .headless })) == .headless)
            #expect(await offer(AppleServiceRegistry([adapter], session: { .locked })) == .locked)
            #expect(await offer(registry) == .unknown)
            #expect(await offer(registry) == .conflict)
            #expect(provider.state.withLock { $0.runs.count } == 1)
        }
    }

    @Test func disconnectAfterLaunchDoesNotClaimCancellation() async throws {
        let provider = FakeShortcuts([f.item])
        let adapter = AppleShortcutsAdapter(provider: provider, picker: FakeShortcutPicker(f.scope))
        let selection = try await adapter.selectSource(source)
        let call = f.call("run", message, resource: selection.resourceID)
        let request = AppleServiceRequest(invocation: call, expires: source.expires) {
            if provider.state.withLock({ !$0.runs.isEmpty }) { throw AppleFailure.offline }
        }
        await #expect(throws: AppleFailure.unknown) { try await adapter.execute(request) }
        #expect(provider.state.withLock { $0.runs.count } == 1)
    }
}
