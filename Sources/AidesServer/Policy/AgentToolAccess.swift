import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// Any paired requester can ask the current host for a proposal. A
    /// proposal grants no command execution or output delivery by itself.
    func agentToolOffer(for device: UUID) -> AgentToolOffer? {
        guard ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1",
              let workspaceID, let executor = try? ResourceChoice.executionHost(for: device, in: self) else { return nil }
        return .init(host: executor, account: NSUserName(), searchProvider: "Mwmbl",
                     workspace: workspaceID, executionRevision: hostToolRevision)
    }

    func validateAgentTools(_ pin: ContextRequest) throws {
        // Read legacy receipts, but never reinterpret a queued grant from a
        // host that narrowed the menu using the question's wording.
        try pin.checkAgentToolFormat()
        guard pin.basisVersion == 12, let basis = pin.basis,
              basis.agentVersion == AgentToolAccess.version, basis.sourceLimits == RecallSources.none,
              let grant = pin.selection?.agentTools, grant.offer == agentToolOffer(for: pin.deviceID),
              basis.selectionDigest == (try TaskBasis.fingerprint(pin.selection)),
              pin.needsNewApproval != true, context.mail[pin.taskID] == nil
        else { throw StorageError("The tool approval has ended. Review the model and tools again.") }
    }
}

/// Both the catalog and action parser use the same one-message grant. The
/// model receives the original question and may answer without using a tool.
struct AgentToolAccess: Sendable {
    static let version = 2
    static let denied = "Check the host, model and one-message tool permissions. Full terminal access can also use the network."

    // An ordinary offer permits proposals only. Never persist a synthesized
    // whole-turn grant or pass it through the dedicated submission path.
    let reviewEachAction: Bool
    let grant: AgentToolGrant
    var web: Bool { grant.web }
    var terminal: Bool { grant.terminal }
    var extended: Bool { grant.terminalVersion == 2 }
    var stepLimit: Int? { grant.maxSteps }
    var inputLimit: Int { extended ? 16 * 1024 : 3072 }
    var argumentLimit: Int? { stepLimit == nil ? nil : (extended ? 32 * 1024 : 4096) }

    init?(grant: AgentToolGrant) {
        guard grant.offer.version == AgentToolOffer.currentVersion, grant.validToolVersion, grant.web || grant.terminal else { return nil }
        self.grant = grant
        reviewEachAction = false
    }

    init?(ordinary offer: AgentToolOffer) {
        guard offer.version == AgentToolOffer.currentVersion else { return nil }
        grant = .init(offer: offer, web: true, terminal: true, terminalVersion: 2)
        reviewEachAction = true
    }
}

extension AidesService {
    func checkToolSubmission(_ input: NewMessage, device: UUID) throws {
        guard let selection = input.selection, selection.permitsAgentTools,
              let grant = selection.agentTools, grant.offer.host == device, AgentToolAccess(grant: grant) != nil,
              let proof = input.agentToolProof, input.requestID != nil,
              let route = input.expectedRoute, route.kind.supportsChat, route.modelID == input.modelID,
              route.modelID == selection.modelID, input.approveCloud == !route.kind.isLocal,
              input.operation == nil, input.targetDevice == nil, input.attachments?.isEmpty != false,
              input.sensitiveReply == nil, input.cloudPreferenceRevision == nil,
              host.consumeDesktopProof(proof, workspace: grant.offer.workspace, device: device)
        else { throw Abort(.forbidden, reason: AgentToolAccess.denied) }
    }
}

extension ContextRequest {
    var ordinaryHostOffer: AgentToolOffer? {
        guard permitsDefaultTools, basis?.defaultTools == true,
              hostActionAttempt == nil || hostActionAttempt == attemptID,
              !hasQuestion, needsNewApproval != true, let offer = basis?.hostToolOffer,
              offer.workspace == scope.workspaceID, offer.version == AgentToolOffer.currentVersion else { return nil }
        return offer
    }

    var actionReviewOffer: AgentToolOffer? {
        if let grant = selection?.agentTools, grant.web && grant.terminal { return grant.offer }
        return ordinaryHostOffer
    }


    /// Do not discover private workspace content for an external tool. Bind
    /// this attempt to the same immutable model, input and source restrictions
    /// as ordinary chat while leaving every workspace capability absent.
    mutating func freezeAgentTools(_ work: Run, message: Message, model: ModelProfile, in state: ServerState) throws {
        guard selection?.permitsAgentTools == true, selection?.agentTools?.offer == state.agentToolOffer(for: deviceID),
              work.submissionID != nil, work.submissionDigest != nil, state.pendingChatAttachments?[work.id] == nil,
              work.cloudPreferenceRevision == nil, work.approvedCloud == !model.kind.isLocal
        else { throw Abort(.forbidden, reason: AgentToolAccess.denied) }
        let reviewer = state.app.models.first { $0.id == reviewModelID }.map(TaskBasis.Model.init)
        guard reviewer?.id == reviewModelID else { throw Abort(.conflict) }
        basisVersion = authorizationVersion
        basis = TaskBasis(target: .init(model), method: state.app.cloudConnection(for: model)?.method,
            reviewer: reviewer, refiner: nil, refinementEpoch: nil,
            automaticEpochs: scope.path.map { state.automaticEpochs?[$0] },
            approvedCloud: work.approvedCloud, cloudPreferenceRevision: nil,
            selectionDigest: try TaskBasis.fingerprint(selection), originDigest: try TaskBasis.fingerprint(message),
            attachmentDigest: nil, reference: nil, notes: [:], bindings: [:], packages: [:], documents: [:],
            operationGrants: nil, agentVersion: AgentToolAccess.version)
        basis?.lookupScope = .messageOnly
        basis?.recall = .excluded
        basis?.scopedRecall = true
        basis?.sourceLimits = RecallSources.none
        try validateFormat()
        try state.validateAgentTools(self)
    }

    func checkAgentToolFormat() throws {
        let invalid = StorageError("Invalid one-message host tool approval.")
        guard (basisVersion == 12) == (selection?.agentTools != nil) else { throw invalid }
        guard let selection, let grant = selection.agentTools else { return }
        // Persisted grants are readable even if they predate explicit input.
        // Only a current offer and live host proof authorize new work.
        guard selection.permitsAgentTools, grant.web || grant.terminal, grant.validToolVersion,
              (1...AgentToolOffer.currentVersion).contains(grant.offer.version),
              grant.offer.workspace == scope.workspaceID, grant.offer.host == deviceID,
              selection.revision == scope.revision, selection.modelID == modelID,
              selection.connectionID == connectionID, selection.credentialRevision == credentialRevision,
              let basis, basis.lookupScope == .messageOnly, basis.recall == .excluded, basis.sourceLimits != nil,
              basis.workspaceRead == nil, basis.notes.isEmpty, basis.bindings.isEmpty,
              basis.packages.isEmpty, basis.documents.isEmpty, basis.reference == nil,
              basis.attachmentDigest == nil, basis.operationGrants == nil, basis.subagentVersion == nil,
              basis.cloudPreferenceRevision == nil, basis.deviceDigest == nil, deviceTurn == nil,
              sensitiveReply == nil, queuedAfter == nil, followUps?.isEmpty != false,
              editIntent == nil, projectWork == nil, homeResearch == nil, handoffDigest == nil
        else { throw invalid }
    }
}
