import AidesCore
import Foundation

/// Reconstructed from live records for exactly one authorized device. Raw
/// keys and inference evidence never enter the delivery ledger or public API.
struct HomeCandidate: Equatable, Sendable {
    var id: String
    var version: String
    var kind: HomeAgentItem.Kind
    var chatID: UUID?
    var taskID: UUID?
    var areaID: UUID?
    var projectID: UUID?
    var pageID: UUID?
    var receiptID: UUID?
    var connectionID: UUID?
    var count = 1
    var expiresAt: Date?
    var eventDate: Date?
    var previousEventDate: Date?
    var lastReadDeadline: Date?
    var evidence: [String] = []
    var sourceNames: [String] = []
    var blockedCount = 0
    var interrupted = false
    var queuedMessageID: UUID?
    var relatedTasks: [UUID] = []
    var sourceEpochs: [ContextScope: UUID] = [:]
}
