import AidesCore
import Foundation

struct ShortcutChoice: Sendable {
    let item: ShortcutIdentity
    let scope: ShortcutScope
}

typealias ShortcutView = @MainActor (ShortcutIdentity) async throws -> Void

@MainActor
protocol ShortcutPicker: AnyObject {
    func choose(_ catalog: ShortcutCatalog, actions: Set<String>, expires: Date,
                view: @escaping ShortcutView) async throws -> ShortcutChoice
    func file(for choice: ShortcutChoice, expires: Date, check: @escaping ShortcutCheck) async throws -> ComponentFilePin
    func cancel()
}

@MainActor
final class AppleShortcutsAdapter: AppleServiceAdapter {
    let profile = "apple.shortcuts"
    private let provider: any ShortcutProvider
    private let picker: any ShortcutPicker

    convenience init() { self.init(provider: ShortcutCLI(), picker: ShortcutPanel()) }

    init(provider: any ShortcutProvider, picker: any ShortcutPicker) {
        self.provider = provider
        self.picker = picker
    }

    func disconnect() { picker.cancel() }

    func status() async -> AppleServiceStatus { await provider.status() }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        let actions = Set(request.actions)
        guard call.profile == profile, call.authorization, call.operation == "selectSource", call.caller == "view",
              !call.mutation, call.resource.isEmpty, !actions.isEmpty, actions.count == request.actions.count,
              actions.isSubset(of: ShortcutScope.allowed),
              call.input == .object(["actions": .array(request.actions.map(ComponentJSON.string))])
        else { throw AppleFailure.invalid }
        let check: ShortcutCheck = { try await request.check() }
        try await check()
        let catalog = try await provider.list(expires: request.expires, check: check)
        try await check()
        guard !catalog.items.isEmpty else { throw AppleFailure.unavailable }
        let choice = try await picker.choose(catalog, actions: actions, expires: request.expires) { [provider] item in
            try await check()
            try catalog.require(item, catalog.version)
            try await provider.view(item, version: catalog.version, expires: request.expires, check: check)
            try await check()
        }
        try await check()
        guard choice.scope.actions == actions else { throw AppleFailure.unauthorized }
        try catalog.require(choice.item, catalog.version)
        let fresh = try await provider.list(expires: request.expires, check: check)
        try await check()
        try fresh.require(choice.item, catalog.version)
        let reference = try choice.scope.reference(for: choice.item, version: catalog.version, call: call)
        let label = choice.label
        guard label.utf8.count <= 256 else { throw AppleFailure.tooLarge }
        return AppleSourceSelection(resourceID: reference, label: label)
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        let scope = try ShortcutScope.decode(call)
        let text = try scope.textInput(call)
        let check: ShortcutCheck = { try await request.check() }
        try await check()
        let catalog = try await provider.list(expires: request.expires, check: check)
        try await check()
        let item = try scope.resolve(in: catalog.items, version: catalog.version, call: call)
        if call.operation == "inspect" { return scope.inspect(item, version: catalog.version) }

        let input: ShortcutPayload
        if scope.input == .file {
            let choice = ShortcutChoice(item: item, scope: scope)
            input = .file(try await picker.file(for: choice, expires: request.expires, check: check))
            try await check()
        } else if let text { input = .text(text) }
        else { input = .none }
        try await check()
        let bytes = try await provider.run(item, version: catalog.version, input: input, output: scope.output,
                                           expires: request.expires, check: check)
        do {
            try await check()
            return try scope.result(bytes)
        } catch { throw AppleFailure.unknown }
    }
}
