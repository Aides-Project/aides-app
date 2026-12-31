import AidesCore
import Foundation

@MainActor
enum ChatCanvasRevision {
    // This is the legacy two-valued request flag for generated revisions,
    // not the locale used for buttons or for the original canvas content.
    private static var chinese: Bool { DesktopLocalization.shared.language.resolved == .simplifiedChinese }

    static func history(context: ChatBlockContext, original: ArtifactAccess? = nil) -> [ArtifactAccess] {
        guard context.isCurrent, let workspaceID = context.scope.workspaceID,
              let id = original?.reference.id ?? context.block.artifact?.id,
              let owner = context.workspace.state.chats.first(where: { $0.id == context.chat.id }) else { return [] }
        var history = [ArtifactAccess]()
        for message in owner.messages where message.role == .assistant && message.privateReplyExpiry == nil {
            for block in message.presentation?.blocks ?? [] where block.kind == "canvas" {
                guard let ref = block.artifact, ref.id == id else { continue }
                history.append(.init(workspaceID: workspaceID, areaID: context.scope.areaID, chatID: owner.id,
                                     messageID: message.id, reference: ref, purpose: .edit))
            }
        }
        return history.sorted { $0.reference.revision > $1.reference.revision }
    }

    static func read(_ access: ArtifactAccess, context: ChatBlockContext) async throws -> CanvasDocument {
        guard context.isCurrent, access.chatID == context.chat.id, access.purpose == .edit
        else { throw CancellationError() }
        let file = try await context.workspace.artifact(access)
        guard file.format == .canvas else { throw ServerError.invalidResponse }
        let document = try await decode(file.data)
        try Task.checkCancellation()
        guard context.isCurrent, document.isIndependentExample else { throw CancellationError() }
        return document
    }

    nonisolated private static func decode(_ data: Data) async throws -> CanvasDocument {
        try CanvasDocument.decode(data, validators: .standard)
    }

    static func origin(_ source: ArtifactAccess, context: ChatBlockContext) async throws -> ArtifactAccess? {
        guard context.isCurrent else { throw CancellationError() }
        let client = try context.workspace.authenticated()
        let result: CanvasRevisionOrigin = try await client.post(["chat", "canvas", "origin"], body: source)
        try Task.checkCancellation()
        guard context.isCurrent else { throw CancellationError() }
        guard let parent = result.parent else { return nil }
        guard parent.chatID == source.chatID, parent.areaID == source.areaID,
              parent.workspaceID == source.workspaceID, parent.purpose == .edit,
              parent.owningMessage(in: context.workspace.state) != nil else { throw ServerError.invalidResponse }
        return parent
    }

    static func importCopy(_ document: CanvasDocument, context: ChatBlockContext) async throws -> ArtifactAccess {
        guard context.isCurrent else { throw CancellationError() }
        return try await importCopy(document, workspace: context.workspace, chat: context.chat)
    }

    static func importCopy(_ document: CanvasDocument, workspace: Workspace, chat: Chat) async throws -> ArtifactAccess {
        guard document.isIndependentExample else { throw ServerError.invalidResponse }
        return try await write(.importCopy, workspace: workspace, chat: chat,
                               imported: document.encoded(validators: .standard))
    }

    static func write(_ action: CanvasRevisionRequest.Action, workspace: Workspace, chat: Chat,
                      source: ArtifactAccess? = nil, base: ArtifactAccess? = nil, name: String? = nil,
                      parameters: [String: ComponentJSON] = [:], imported: Data? = nil) async throws -> ArtifactAccess {
        try Task.checkCancellation()
        guard let session = ChatSession(workspace), let workspaceID = workspace.currentWorkspaceID,
              let live = workspace.state.chats.first(where: { $0.id == chat.id && $0.archivedAt == nil }),
              chat.projectID == live.projectID, chat.areaID == live.areaID else { throw CancellationError() }
        let area = chat.projectID.flatMap { id in workspace.state.projects.first { $0.id == id }?.areaID } ?? chat.areaID
        let request = CanvasRevisionRequest(action: action, workspaceID: workspaceID, chatID: chat.id, areaID: area,
                                            projectID: chat.projectID, source: source, base: base, name: name,
                                            parameters: parameters, imported: imported, chinese: chinese)
        let result: ArtifactAccess = try await workspace.authenticated().post(["chat", "canvas", "revise"], body: request)
        try Task.checkCancellation()
        guard session == ChatSession(workspace), workspace.currentWorkspaceID == workspaceID,
              result.workspaceID == workspaceID, result.chatID == chat.id, result.areaID == area,
              result.purpose == .edit, result.messageID != source?.messageID,
              result.reference.revision > 0, result.reference.revision - 1 == (base?.reference.revision ?? 0),
              base.map({ result.reference.id == $0.reference.id }) ?? (result.reference.id != source?.reference.id)
        else { throw ServerError.invalidResponse }
        return result
    }

    /// Use a fresh composer slot. A pending project operation, selected files,
    /// and the user's unsent text in the ordinary composer are left untouched.
    static func ask(_ text: String, source: ArtifactAccess, parameters: [String: ComponentJSON],
                    target: ChatTurnTarget, context: ChatBlockContext) async throws {
        let workspace = context.workspace
        let chat = context.chat
        guard context.isCurrent, target.chatID == chat.id,
              target.route == workspace.chatRoutesSeen[chat.id],
              let profile = workspace.state.chatModels.first(where: { $0.id == chat.modelID }),
              ChatTurnTarget(workspace, chat: chat, model: profile) == target else { throw ChatModelProblem.changed }
        let options: ContextOptions = try await workspace.authenticated().post(["context", "options"], body: OptionsRequest(chat))
        try Task.checkCancellation()
        guard context.isCurrent, ChatTurnTarget(workspace, chat: chat, model: profile) == target,
              target.route == workspace.chatRoutesSeen[chat.id] else { throw ChatModelProblem.changed }
        var selection = target.initialSelection(options.revision)
        selection.canvasRevision = .init(source: source, parameters: parameters)
        let draft = UUID()
        workspace.chatRoutesSeen[draft] = target.route
        workspace.turnSelections[draft] = selection
        defer {
            workspace.chatRoutesSeen[draft] = nil
            workspace.turnSelections[draft] = nil
        }
        guard await workspace.send(text, in: chat.id, modelID: target.route.modelID,
                                   approveCloud: !target.route.kind.isLocal, draftID: draft) else {
            throw ServerError.invalidResponse
        }
    }
}
