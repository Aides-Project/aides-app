import AidesCore
import AidesExecution
import Foundation

/// Resolve file identifiers without reading secrets. A connection key takes precedence even
/// when the file is missing. Never retry with another key or billing method.
struct CloudKeyFiles: Sendable {
    private let connection: CloudConnection
    let shared: UUID?
    let legacy: [ModelProfile]

    init(_ connection: CloudConnection, ids: [UUID: UUID]?, models: [ModelProfile]) {
        self.connection = connection
        guard connection.method.kind.needsAPIKey else {
            shared = nil
            legacy = []
            return
        }
        let key = ids?[connection.id]
        shared = key
        legacy = key == nil ? models.filter {
            $0.connectionID == connection.id && $0.kind == connection.method.kind
        } : []
    }

    var all: [UUID] { shared.map { [$0] } ?? legacy.map(\.id) }

    func id(for model: ModelProfile) throws -> UUID {
        guard model.hasCredential, model.kind.needsAPIKey, model.connectionID == connection.id,
              model.kind == connection.method.kind else { throw ModelExecutionError.invalidConfiguration }
        if let shared { return shared }
        guard legacy.contains(where: { $0.id == model.id && $0.model == model.model && $0.hasCredential })
        else { throw ModelExecutionError.invalidConfiguration }
        return model.id
    }
}
