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
        guard let grant = pin.selection?.agentTools, grant.validToolVersion, grant.offer == agentToolOffer(for: pin.deviceID),
              pin.needsNewApproval != true, pin.followUps?.isEmpty != false,
              context.mail[pin.taskID] == nil, pin.basisVersion == 12,
              AgentToolAccess(text, grant: grant, local: pin.basis?.target.provider.isLocal == true).enabled
        else { throw StorageError("The tool approval has ended. Review the model and tools again.") }
    }
}

struct AgentToolAccess: Sendable {
    private(set) var search = false
    private(set) var open = false
    private(set) var terminal = false
    private(set) var extended = false
    private(set) var stepLimit = 6
    var inputLimit: Int { extended ? 16 * 1024 : 3072 }
    var argumentLimit: Int { extended ? 32 * 1024 : 4096 }
    var enabled: Bool { search || open || terminal }
    static let denied = "Check the host, model and one-message tool permissions. Full terminal access can also use the network."

    init(_ text: String, grant: AgentToolGrant, local: Bool) {
        // Strictly additive vetoes. A positive phrase cannot grant an action.
        let deviceBound = CloudDeliveryRestriction.applies(to: text)
        guard grant.validToolVersion, local || !deviceBound else { return }
        var value = text.precomposedStringWithCompatibilityMapping.lowercased()
        value.unicodeScalars.removeAll { $0.properties.isDefaultIgnorableCodePoint }
        value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        // Keep the negation attached to its own operation. An anonymous
        // access requirement constrains authentication, not public reading.
        value = value.replacingOccurrences(of: #"(?<=搜索|检索|浏览|打开|终端)(?=只)"#,
                                            with: "，", options: .regularExpression)
        value = value.replacingOccurrences(of: #"\bwithout (?:logging|signing) in(?= and )"#,
                                            with: ",", options: .regularExpression)
        let denied = #"(?:不(?:要|许|准|能|可|得)?|禁止|(?<![分特])别|无需|拒绝|不允许|勿|do not|don['’]t|never|must not|no |without |avoid )"#
        func excludes(_ target: String) -> Bool {
            value.range(of: denied + #"[^,，。！？.!?;；]{0,40}(?:"# + target + ")", options:.regularExpression) != nil
        }
        guard !value.contains(/\b(?:offline only|stay offline|work offline|without internet)\b|离线(?:处理|回答|完成|运行)/),
              !excludes(#"联网|网络|上网|互联网|外网|出网|\b(?:network|internet|online)\b"#) else { return }
        terminal = grant.terminal && !excludes(#"终端|运行命令|执行命令|\b(?:shell|terminal|run commands?)\b"#)
        extended = terminal && grant.terminalVersion == 2
        if extended { stepLimit = grant.maxSteps }
        guard grant.web, !deviceBound else { return }
        let noWeb = excludes(#"使用网页|访问网页|用网页|\b(?:use the web|web access|web tools)\b"#)
        search = !noWeb && !excludes(#"搜|检索|\b(?:search\w*|google|look up)\b"#)
            && !value.contains(/只(?:要|需|许)?打开|\bonly open\b/)
        open = !noWeb && !excludes(#"打开|访问|浏览|\b(?:brows\w*|visit|open|fetch)\b"#)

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
              AgentToolAccess(input.text, grant: grant, local: route.kind.isLocal).enabled,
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
