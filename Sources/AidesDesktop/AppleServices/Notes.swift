import AidesCore
import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The opaque grant and note handles only resolve on this execution Mac.
/// Keep one local, non-synchronizing wrapping key, not a store of note IDs.
private actor NotesDeviceKey {
    static let shared = NotesDeviceKey()

    func handles(create: Bool) throws -> NotesHandles {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.typogalaxy.aides.apple.notes",
            kSecAttrAccount as String: "notes-v1",
            kSecAttrSynchronizable as String: false
        ]
        var lookup = identity
        let context = LAContext()
        context.interactionNotAllowed = true
        lookup[kSecUseAuthenticationContext as String] = context
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(lookup as CFDictionary, &item) {
        case errSecSuccess:
            guard let data = item as? Data, data.count == 32 else { throw AppleFailure.revoked }
            return NotesHandles(key: SymmetricKey(data: data))
        case errSecItemNotFound:
            guard create else { throw AppleFailure.revoked }
            let key = SymmetricKey(size: .bits256)
            var insert = identity
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            insert[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            switch SecItemAdd(insert as CFDictionary, nil) {
            case errSecSuccess: return NotesHandles(key: key)
            case errSecDuplicateItem: return try handles(create: false)
            default: throw AppleFailure.unavailable
            }
        case errSecInteractionNotAllowed: throw AppleFailure.locked
        default: throw AppleFailure.unavailable
        }
    }
}

@MainActor
protocol NotesFolderPicker: AnyObject {
    func choose(_ options: [NotesSource], expires: Date) async throws -> Int
    func cancel()
}

@MainActor
final class AppleNotesAdapter: AppleServiceAdapter {
    let profile = "apple.notes"
    private let picker: any NotesFolderPicker
    private let authorize: (AppleSourceRequest) async throws -> AppleServiceStatus
    private let sources: (AppleSourceRequest, Set<String>) async throws -> [NotesSource]
    private let handles: (Bool) async throws -> NotesHandles

    convenience init() {
        self.init(picker: NotesPanel(), authorize: { try await AppleAutomation.authorize(.notes, request: $0) },
            sources: { request, actions in
                try await AppleAutomation.perform(.notes, operation: "selection", notes: .selection,
                                                  check: { try await request.check() }) { ae in
                    try NotesSource.enumerate(ae, actions: actions, project: request.invocation.project)
                }
            }, handles: { try await NotesDeviceKey.shared.handles(create: $0) })
    }

    init(picker: any NotesFolderPicker, authorize: @escaping (AppleSourceRequest) async throws -> AppleServiceStatus,
         sources: @escaping (AppleSourceRequest, Set<String>) async throws -> [NotesSource],
         handles: @escaping (Bool) async throws -> NotesHandles) {
        self.picker = picker
        self.authorize = authorize
        self.sources = sources
        self.handles = handles
    }

    func status() async -> AppleServiceStatus { await AppleAutomation.status(.notes) }

    func disconnect() { picker.cancel() }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let actions = try NotesSource.actions(request)
        try await request.check()
        let status = try await authorize(request)
        try await request.check()
        guard status.access == .authorized, status.profile == profile,
              actions.isSubset(of: status.operations) else { throw AppleFailure.unauthorized }
        let options = try await sources(request, actions)
        try await request.check()
        guard !options.isEmpty else { throw AppleFailure.unavailable }
        let index = try await picker.choose(options, expires: request.expires)
        try await request.check()
        guard options.indices.contains(index) else { throw AppleFailure.invalid }
        let selected = options[index]
        guard options.filter({ $0.label == selected.label }).count == 1 else { throw AppleFailure.conflict }
        // Re-enumerate metadata only during this explicit selection. No
        // account list, note or folder scan is needed for subsequent calls.
        let refreshed = try await sources(request, actions)
        try await request.check()
        guard refreshed.filter({ $0.label == selected.label }) == [selected] else { throw AppleFailure.revoked }
        let key = try await handles(true)
        try await request.check()
        let resource = try key.resource(selected.scope, for: request.invocation)
        return AppleSourceSelection(resourceID: resource, label: L10n.lookup("Apple Notes") + " · " + selected.label)
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let input = try NotesInput(request.invocation)
        try await request.check()
        let key = try await handles(false)
        let scope = try key.scope(input.call)
        if !input.id.isEmpty { _ = try key.nativeID(input) }
        try await request.check()
        return try await AppleAutomation.perform(.notes, operation: input.call.operation, notes: scope.automation,
                                                  check: { try await request.check() }) { ae in
            try NotesOperations(input: input, scope: scope, handles: key, ae: ae).run()
        }
    }
}
