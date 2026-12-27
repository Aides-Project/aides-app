import AidesCore
import Foundation

private struct CanvasWrite: Equatable, Sendable {
    let source: ArtifactRecord?
    let base: ArtifactRecord?

    init(_ request: CanvasRevisionRequest, peer: CanvasPeer, state: ServerState) throws {
        try state.requirePairedDevice(peer.device)
        guard ChatProjection.available, state.tokenOwners[peer.credentialHash] == peer.device,
              let chat = state.app.chats.first(where: { $0.id == request.chatID && $0.archivedAt == nil }),
              let scope = try? state.resolve(chat), scope.workspaceID == request.workspaceID,
              scope.projectID == request.projectID, scope.areaID == request.areaID else {
            throw ArtifactFileError.unavailable
        }
        if request.action == .importCopy {
            guard request.imported != nil, request.base == nil, request.source == nil,
                  request.name == nil, request.parameters.isEmpty else { throw ArtifactFileError.invalid }
            source = nil
            base = nil
            return
        }
        guard let access = request.source, request.imported == nil else { throw ArtifactFileError.invalid }
        let record = try state.editableCanvas(access, chatID: request.chatID, device: peer.device)
        source = record
        switch request.action {
        case .importCopy: throw ArtifactFileError.invalid
        case .branch:
            guard request.base == nil else { throw ArtifactFileError.invalid }
            base = nil
        case .save:
            guard request.base == access else { throw ArtifactFileError.invalid }
            base = record
        case .restore:
            guard let current = request.base, current.reference.id == access.reference.id,
                  current.reference.revision > access.reference.revision,
                  request.name == nil, request.parameters.isEmpty else { throw ArtifactFileError.invalid }
            base = try state.editableCanvas(current, chatID: request.chatID, device: peer.device)
        case .adopt:
            // Only the reply to this exact request may become a new version
            // of its original. An arbitrary message cannot name a parent.
            guard let parent = request.base, state.canvasParent(access, peer: peer) == parent,
                  parent.reference.id != access.reference.id else { throw ArtifactFileError.invalid }
            base = try state.editableCanvas(parent, chatID: request.chatID, device: peer.device)
        }
        if let base, state.artifacts.values.contains(where: {
            $0.ref.id == base.ref.id && $0.ref.revision > base.ref.revision
        }) { throw ArtifactFileError.conflict }
        let run = ArtifactAccess(workspaceID: access.workspaceID, areaID: access.areaID,
                                 chatID: access.chatID, messageID: access.messageID,
                                 reference: access.reference, purpose: .run)
        guard try state.requireArtifact(run, deviceID: peer.device) == record else {
            throw ArtifactFileError.unavailable
        }
    }
}

extension ServerState {
    func canvasParent(_ access: ArtifactAccess, peer: CanvasPeer) -> ArtifactAccess? {
        guard tokenOwners[peer.credentialHash] == peer.device, access.reference.revision == 1,
              let pin = context.requests[access.messageID], pin.taskID == access.messageID,
              pin.scope.chatID == access.chatID, let original = pin.selection?.scopedCanvasRevision?.source,
              (try? editableCanvas(access, chatID: access.chatID, device: peer.device)) != nil,
              (try? editableCanvas(original, chatID: access.chatID, device: peer.device)) != nil
        else { return nil }
        return original
    }
}

extension CanvasWork {
    func revisionFallback(revision: Int, chinese: Bool) -> String {
        let heading = chinese ? "交互画布第 \(revision) 版" : "Interactive canvas v\(revision)"
        return [heading, title, summary].joined(separator: "\n")
    }
}

extension AidesService {
    /// Imports are always inert copies. All other writes require an explicit
    /// test-run action. A bad script never advances the current revision.
    func reviseCanvas(_ request: CanvasRevisionRequest, peer: CanvasPeer,
                      runner: CanvasSessions.Runner = CanvasRunner.run) async throws -> ArtifactAccess {
        let expected = try CanvasWrite(request, peer: peer, state: await store.snapshot())
        let files = ArtifactFiles(directory: host.directory)
        let proposed: CanvasDocument
        if let imported = request.imported {
            let original = try CanvasDocument.decode(imported, validators: .standard)
            try original.validatePortable()
            // Do not represent a foreign timestamp or source label as evidence.
            let snapshot = CanvasSnapshot(basis: .example, scope: request.chinese ? "导入的示例" : "Imported example",
                                          capturedAt: .now, input: .object([:]))
            proposed = .init(work: original.work, snapshot: snapshot, savedState: original.savedState)
        } else {
            guard let source = expected.source else { throw ArtifactFileError.invalid }
            let original = try CanvasDocument.decode(files.read(source), validators: .standard)
            proposed = try original.revising(name: request.name, parameters: request.parameters)
            guard try CanvasWrite(request, peer: peer, state: await store.snapshot()) == expected else {
                throw ArtifactFileError.unavailable
            }
            let frame = try await runner(proposed.invocation())
            try frame.validate(for: proposed.work, validators: .standard)
        }
        try Task.checkCancellation()
        let messageID = UUID()
        let next = try files.prepare(data: proposed.encoded(validators: .standard), format: .canvas,
                                     workspaceID: request.workspaceID, chatID: request.chatID, messageID: messageID,
                                     areaID: request.areaID, projectID: request.projectID, source: .generated,
                                     replacing: expected.base)
        defer { withExtendedLifetime(next) {} }
        let reference = next.record.ref
        let description = proposed.work.revisionFallback(revision: reference.revision, chinese: request.chinese)
        let block = MessageBlock(id: "work", kind: "canvas", fallback: description, artifact: reference)
        let message = Message(description, role: .assistant, id: messageID, presentation: .init(blocks: [block]))
        let access = ArtifactAccess(workspaceID: request.workspaceID, areaID: request.areaID,
                                    chatID: request.chatID, messageID: messageID, reference: reference, purpose: .edit)
        return try await store.update { state in
            try Task.checkCancellation()
            guard try CanvasWrite(request, peer: peer, state: state) == expected,
                  let index = state.app.chats.firstIndex(where: { $0.id == request.chatID }),
                  message.presentation != nil else { throw ArtifactFileError.unavailable }
            try next.insert(into: &state.artifacts)
            state.app.chats[index].messages.append(message)
            // A manual revision has no Run delta. Leave replyRevision untouched
            // so the journal requests a fresh projection on every paired device.
            state.revise()
            guard try state.requireArtifact(access, deviceID: peer.device) == next.record else {
                throw ArtifactFileError.unavailable
            }
            return access
        }
    }
}
