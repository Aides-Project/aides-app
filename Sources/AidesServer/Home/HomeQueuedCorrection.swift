import AidesCore
import Foundation

/// Only one unstarted correction can be compared to its direct parent.
/// These are untrusted statements of intent, never facts about execution.
/// They are not stored on a Home item, sent to peers or added to any Run.
struct HomeQueuedCorrection: Sendable {
    let version: String
    let original: String
    let queued: String

    var evidence: [String] {
        [
            "The original task is waiting for the user. Its unchanged request was: " + original,
            "The same user queued this separate message behind that task. It has not changed the original: " + queued
        ]
    }
}

extension ServerState {
    /// Call with verified queue receipts from homeBlockedQueue. Ambiguity,
    /// steering, private scopes and a different sender suppress comparison.
    func homeQueuedCorrection(_ head: Run, queue: [RunFollowUp]) -> HomeQueuedCorrection? {
        guard queue.count == 1, let addition = queue.first, let childID = addition.display.queuedTaskID,
              let request = context.requests[head.id], request.deviceID == addition.deviceID,
              request.steering.sequence == 0, request.origin == addition.display.originMessageID,
              request.attemptID == addition.display.attemptID, request.attemptID != nil,
              context.traces[head.id]?.restricted != true, context.traces[childID]?.restricted != true,
              let offset = homeRunOffset(childID), let chat = app.chats.first(where: { $0.id == head.chatID }),
              let parent = homeFactScope(head, in: chat), let child = homeFactScope(runs[offset], in: chat),
              parent.inputIndex < child.inputIndex else { return nil }
        let queued = chat.messages[child.inputIndex].text
        let original = chat.messages[parent.inputIndex].text
        guard queued == addition.display.text, queued != original, original.utf8.count <= 32_000,
              queued.utf8.count <= 16_000 else { return nil }

        // A request to correct something warrants a check, not an assertion
        // of conflict. Ordinary new questions and later steps cost no tokens.
        let text = queued.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cues = ["correction:", "correction ", "actually,", "instead of ", "change the previous ",
                    "replace the previous ", "do not use ", "don't use ", "更正", "纠正", "改一下", "刚才说错",
                    "上一条", "上一个任务", "前面说错", "不要用", "应该改成"]
        guard cues.contains(where: text.hasPrefix),
              let version = try? TaskBasis.fingerprint([head.id.uuidString, childID.uuidString, addition.digest,
                                                        original, queued]) else { return nil }
        return HomeQueuedCorrection(version: version, original: original, queued: queued)
    }
}
