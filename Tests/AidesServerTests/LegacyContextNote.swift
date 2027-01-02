import AidesCore
import Foundation

extension ContextNote {
    /// Reproduce records and requests written by older clients.
    init(scope: ContextScope, type: NoteType = .fact, topic: String = "", value: String, source: UUID?) {
        self.init(scope: scope, type: type, topic: topic, value: value)
        self.source = source
    }
}
