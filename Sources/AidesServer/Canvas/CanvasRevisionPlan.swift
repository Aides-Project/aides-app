import AidesCore
import AidesExecution
import Foundation

/// This pin lives only through the fitted call. It cannot be deserialized from
/// an answer, passed to another model, or used to bypass a source withdrawal.
struct CanvasRevisionGrant: Sendable {
    let record: ArtifactRecord
    let reference: ContextBlock

    func check(_ pin: ContextRequest, plan: ContextPlan, state: ServerState) throws {
        let references = plan.input.blocks.filter { $0.citation != DeviceTurn.citation }
        guard plan.purpose == .reply, references == [reference], plan.trace.restricted,
              plan.input.history.isEmpty, plan.input.preference == nil, plan.input.attachments.isEmpty,
              plan.input.excerpts.isEmpty, plan.canvasInput == nil, !plan.dependencies.mail,
              !plan.dependencies.deviceOperation, plan.dependencies.lookup.isEmpty,
              plan.input.localOnly == plan.dependencies.local,
              try state.canvasRevisionSource(pin) == record else { throw ArtifactFileError.unavailable }
    }
}

extension ServerState {
    /// Only durable, independent examples may be sent for revision. An
    /// imported or edited work cannot inherit the authority of a CSV grant.
    func editableCanvas(_ access: ArtifactAccess, chatID: UUID, device: UUID) throws -> ArtifactRecord {
        guard access.chatID == chatID, access.purpose == .edit,
              access.owningMessage(in: app)?.presentation?.blocks.contains(where: {
                  $0.kind == "canvas" && $0.artifact == access.reference
              }) == true else { throw ArtifactFileError.unavailable }
        let record = try requireArtifact(access, deviceID: device)
        guard record.format == .canvas, record.source == .generated, record.expiresAt == nil
        else { throw ArtifactFileError.unavailable }
        return record
    }

    func canvasRevisionSource(_ pin: ContextRequest) throws -> ArtifactRecord {
        guard let choice = pin.selection?.scopedCanvasRevision, let basis = pin.basis,
              basis.selectionDigest == (try TaskBasis.fingerprint(pin.selection)),
              pin.selection?.modelID == pin.modelID, pin.selection?.connectionID == pin.connectionID,
              pin.selection?.credentialRevision == pin.credentialRevision,
              pin.scope.workspaceID == choice.source.workspaceID, pin.scope.areaID == choice.source.areaID,
              basis.attachmentDigest == nil, basis.cloudPreferenceRevision == nil, pin.projectWork == nil,
              pin.deviceTurn?.action == nil, pin.deviceTurn?.clarify != true, pin.deviceTurn?.target == nil,
              pendingChatAttachments?[pin.taskID] == nil, context.mail[pin.taskID] == nil else {
            throw ArtifactFileError.unavailable
        }
        return try editableCanvas(choice.source, chatID: pin.scope.chatID, device: pin.deviceID)
    }

    func canvasRevisionPlan(claim: ClaimedReply, model: ModelProfile, base: ModelContext,
                            directory: URL) throws -> ContextPlan {
        try claim.validate(in: self, model: model)
        guard let pin = context.requests[claim.run.id], let choice = pin.selection?.scopedCanvasRevision,
              base.attachments.isEmpty, base.currentMessage.sourceMessageID == claim.origin else {
            throw StorageError("Review the selected canvas and try again.")
        }
        let record = try canvasRevisionSource(pin)
        let bytes = try ArtifactFiles(directory: directory).read(record)
        let document = try CanvasDocument.decode(bytes, validators: .standard)
        _ = try document.revising(name: nil, parameters: choice.parameters)

        // Never include savedState, a linked snapshot, history, preferences,
        // stable identifiers or a caller-supplied reference label.
        let reference = try Self.canvasRevisionBlock(work: document.work, parameters: choice.parameters)
        if !model.kind.isLocal {
            guard !CanvasDocument.containsSensitiveText(reference.text) else {
                throw StorageError("Review the selected canvas or use a local model.")
            }
            try CloudBoundary.validate(reference.text)
        }
        var blocks = [reference]
        var instructions = base.applicationInstructions
        if let turn = pin.deviceTurn {
            instructions += "\n" + DeviceTurn.instructions
            blocks.append(.init(.progress, citation: DeviceTurn.citation, label: "Device scope",
                                text: turn.modelFacts(available: false)))
        }
        let input = ModelContext(applicationInstructions: instructions, currentMessage: base.currentMessage)
            .including(blocks, localOnly: model.kind.isLocal, removalOrder: [])
        var dependencies = PlanDependencies(local: model.kind.isLocal, scopeRevision: pin.scope.revision,
                                            taskID: pin.taskID, attemptID: pin.attemptID)
        dependencies.canvasRevision = .init(record: record, reference: reference)
        var trace = ContextTrace()
        trace.calls = 1
        trace.approved = !model.kind.isLocal
        try dependencies.fit(input, trace: &trace)
        var plan = ContextPlan(purpose: .reply, input: input, trace: trace, dependencies: dependencies)
        try plan.offerCanvasRevision(for: model, locale: pin.componentLocale)
        return plan
    }

    static func canvasRevisionBlock(work: CanvasWork, parameters: [String: ComponentJSON]) throws -> ContextBlock {
        struct Reference: Encodable {
            let work: CanvasWork
            let parameters: [String: ComponentJSON]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let body = try encoder.encode(Reference(work: work, parameters: parameters))
        return .init(.reference, citation: "R1", label: "Selected example and requested parameter overrides",
                     text: String(decoding: body, as: UTF8.self))
    }
}
