import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// A paired endpoint alone cannot obtain a tool grant. The verified host
    /// must also mint a fresh, single-use local proof when the user sends.
    func agentToolOffer(for device: UUID) -> AgentToolOffer? {
        guard ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1",
              let workspaceID, (try? ResourceChoice.host(device, in: self)) != nil else { return nil }
        return .init(host: device, account: NSUserName(), searchProvider: "Mwmbl", workspace: workspaceID)
    }

    func validateAgentTools(_ pin: ContextRequest, text: String) throws {
        guard let grant = pin.selection?.agentTools, grant.offer == agentToolOffer(for: pin.deviceID),
              pin.needsNewApproval != true, pin.followUps?.isEmpty != false,
              context.mail[pin.taskID] == nil, pin.basisVersion == 12,
              !AgentToolAccess.conflicts(text, grant: grant)
        else { throw StorageError("The tool approval has ended. Review the model and tools again.") }
    }
}

enum AgentToolAccess {
    static let denied = "Check the host, model and one-message tool permissions. Full terminal access can also use the network."

    static func conflicts(_ text: String, grant: AgentToolGrant) -> Bool {
        // Strictly additive vetoes. A positive phrase cannot grant an action.
        guard !CloudDeliveryRestriction.applies(to: text) else { return true }
        var value = text.precomposedStringWithCompatibilityMapping.lowercased()
        value.unicodeScalars.removeAll { $0.properties.isDefaultIgnorableCodePoint }
        value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let denied = #"(?:不(?:要|许|准|能|可|得)?|禁止|别|无需|拒绝|不允许|勿|do not|don['’]t|never|must not|no |without |avoid )"#
        func excludes(_ target: String) -> Bool {
            value.range(of: denied + #"[^，。！？.!?;；]{0,40}(?:"# + target + ")", options:.regularExpression) != nil
        }
        if value.contains(/(?:只(?:能|许|用|限|在)?(?:在)?(?:本机|本地|这台)|离线(?:处理|回答|完成|运行)|\b(?:offline only|stay offline|work offline|local only|on-device only)\b)/) ||
            excludes(#"联网|网络|上网|互联网|外网|出网|\b(?:network|internet|online)\b"#) { return true }
        if grant.web && excludes(#"网页|网站|搜索|浏览|\b(?:web|search|brows\w*|open urls?)\b"#) { return true }
        if grant.terminal && excludes(#"终端|运行命令|执行命令|\b(?:shell|terminal|run commands?)\b"#) { return true }
        return false
    }
}

extension AidesService {
    func checkToolSubmission(_ input: NewMessage, device: UUID) throws {
        guard let selection = input.selection, selection.permitsAgentTools,
              let grant = selection.agentTools, grant.offer.host == device, grant.offer.version == 1,
              grant.web || grant.terminal, let proof = input.agentToolProof, input.requestID != nil,
              let route = input.expectedRoute, route.kind.supportsChat, route.modelID == input.modelID,
              route.modelID == selection.modelID, input.approveCloud == !route.kind.isLocal,
              input.operation == nil, input.targetDevice == nil, input.attachments?.isEmpty != false,
              input.sensitiveReply == nil, input.cloudPreferenceRevision == nil,
              !AgentToolAccess.conflicts(input.text, grant: grant),
              host.consumeDesktopProof(proof, workspace: grant.offer.workspace, device: device)
        else { throw Abort(.forbidden, reason: AgentToolAccess.denied) }
    }
}

extension ContextRequest {
    /// Do not discover private workspace content for an external tool. Bind
    /// this attempt to the same immutable model, input and source restrictions
    /// as ordinary chat while leaving every workspace capability absent.
    mutating func freezeAgentTools(_ work: Run, message: Message, model: ModelProfile, in state: ServerState) throws {
        let limits = RecallDirections(message.text)
        guard selection?.permitsAgentTools == true, selection?.agentTools?.offer == state.agentToolOffer(for: deviceID),
              work.submissionID != nil, work.submissionDigest != nil, !limits.currentOnly,
              !limits.exclusiveRecall, !limits.requiresRange, state.pendingChatAttachments?[work.id] == nil,
              work.cloudPreferenceRevision == nil, work.approvedCloud == !model.kind.isLocal,
              model.kind.isLocal || TurnOmission.cloudIssue(message.text, prior: [], audience: .ordinary) == nil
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
            operationGrants: nil, agentVersion: 1)
        basis?.lookupScope = .messageOnly
        basis?.recall = .excluded
        basis?.scopedRecall = true
        basis?.sourceLimits = RecallSources(limits, recall: .excluded, isolated: true)
        try validateFormat()
        try state.validateAgentTools(self, text: message.text)
    }

    func checkAgentToolFormat() throws {
        let invalid = StorageError("Invalid one-message host tool approval.")
        guard (basisVersion == 12) == (selection?.agentTools != nil) else { throw invalid }
        guard let selection, let grant = selection.agentTools else { return }
        guard selection.permitsAgentTools, grant.web || grant.terminal, grant.offer.version == 1,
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
