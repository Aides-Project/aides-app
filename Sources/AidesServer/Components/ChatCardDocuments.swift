import AidesCore
import Foundation

/// A search may return several passages from one authorized copy. Pin the
/// collection metadata independently of editable records. Opening the View
/// never selects a copy as a user reference or grants a full preview.
struct ChatCardDocuments {
    private let copies: [LibraryDocument]

    init?(execution: CJ, binding: ComponentBinding, state: ServerState) throws {
        guard execution["adapter"] == .string("storage"), execution["action"] == .string("documents")
        else { return nil }
        // Authority has already checked the Agent's search, reference and
        // (for cloud models) outbound grants for this exact slot.
        copies = try state.grantedDocuments(binding, slot: execution["slot"]?.stringValue, permission: "search")
        guard Set(copies.map(\.id)).count == copies.count else { throw ComponentAdapterError.conflict }
    }

    /// Recompute on replay. A changed copy ID, version, generation, digest or
    /// membership invalidates the card even when the revision was reused.
    func stamp(_ action: String) throws -> String {
        try TaskBasis.fingerprint([action, TaskBasis.fingerprint(copies)])
    }

    func validate(_ result: CJ) throws {
        guard let hits = result["items"]?.arrayValue else { throw ComponentAdapterError.invalid }
        for hit in hits {
            guard let id = hit["id"]?.uuid, let document = copies.first(where: { $0.id == id }),
                  hit["version"] == .int(document.version), hit["name"] == .string(document.name)
            else { throw ComponentAdapterError.conflict }
        }
    }
}
