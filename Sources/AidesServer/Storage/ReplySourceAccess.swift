import AidesCore
import Foundation

/// A per-attempt integrity pin, not an access token. The host never emits
/// document IDs, file names or the underlying trace location in block IDs.
extension ChatSourceIdentity {
    func pin(_ block: MessageBlock) -> MessageBlock? {
        guard let digest, !block.id.contains(":") else { return nil }
        return MessageBlock(id: "src1:\(key):\(digest):\(block.id)", kind: block.kind, fallback: block.fallback,
                            text: block.text, payload: block.payload, artifact: block.artifact)
    }

    fileprivate var digest: String? {
        try? TaskBasis.fingerprint([TaskBasis.fingerprint(turn), key, TaskBasis.fingerprint(location)])
    }
}

extension ServerState {
    /// Re-evaluate inline projections for every authenticated reader, including
    /// journal updates. The trace must still resolve to the exact fitted input,
    /// and the original grant must still allow that kind of projection.
    func canDisplayReplySource(_ block: MessageBlock, chat: UUID, task: UUID, device: UUID?) -> Bool {
        let parts = block.id.split(separator: ":", omittingEmptySubsequences: false)
        let pinned = parts.first == "src1"
        if !pinned && block.kind != "citation" {
            return block.kind != "table" || block.payload?["key"] == nil
        }
        guard let device, (try? requirePairedDevice(device)) != nil, context.mail[task] == nil,
              let request = context.requests[task], request.taskID == task,
              request.scope.chatID == chat, request.scope.workspaceID == workspaceID,
              let trace = context.traces[task] else { return false }
        let key: String
        if pinned {
            guard parts.count == 4 else { return false }
            key = String(parts[1])
        } else {
            guard let legacyKey = block.payload?["key"]?.stringValue else { return false }
            key = legacyKey
        }
        let matches = trace.sources.filter { $0.id == key }
        guard matches.count == 1, let item = matches.first, item.kind == .reference,
              let target = try? citation(task, key: key) else { return false }
        if pinned {
            guard let turn = request.turnIdentity else { return false }
            let source = ChatSourceIdentity(turn: turn, key: key, location: item.location)
            guard let digest = source.digest, digest == parts[2] else { return false }
        }
        if block.kind == "citation" { return block.payload?["key"]?.stringValue == key }
        guard pinned, block.kind != "table" || block.payload?["key"]?.stringValue == key else { return false }
        if case .document = target {
            let quote = block.kind == "markdown" && parts.last == "excerpt"
            return displayDocument(request, location: item.location, csvOnly: !quote) != nil
        }
        return displayOperation(request, location: item.location) != nil
    }
}
