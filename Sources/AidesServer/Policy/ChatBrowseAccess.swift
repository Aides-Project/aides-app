import AidesCore
import Foundation
import Vapor

enum ChatBrowseAccess {
    static let notice = "Review the selected chat messages and the receiving model before sending again."

    /// A dedicated, one-message grant narrows discovery to signed chat
    /// originals. An ordinary lookup flag never supplies these permissions.
    static func allows(_ text: String) -> Bool {
        if let input = CheckedText.current, input.matches(text) { return input.discoverable }
        return barrier(text) == nil
    }

    /// One subscription attempt, one exact question. Only predicates of the
    /// text alone belong here. This holds no approval, history or route.
    struct CheckedText: Sendable {
        @TaskLocal static var current: CheckedText?
        private let question: String
        fileprivate let discoverable: Bool
        private let readable: Bool

        init(_ text: String) {
            question = text
            discoverable = ChatBrowseAccess.barrier(text) == nil
            readable = Self.checkReader(text)
        }

        func matches(_ text: String) -> Bool { question.utf8.elementsEqual(text.utf8) }

        static func permitsReading(_ text: String) -> Bool {
            if let current, current.matches(text) { return current.readable }
            return checkReader(text)
        }

        private static func checkReader(_ text: String) -> Bool {
            TurnOmission(text) == nil && !RecallDirections(text).excludeChat &&
                CloudBoundary.classify(text) == .ordinary && HistoryClassification.mayReuseUserInput(text)
        }
    }

    // Diagnosis is local. Never record the original message, quote, titles
    // or grant in the error, and never infer extra rights from this result.
    enum Barrier: Equatable {
        case boundedRange, excludedSource, omittedTurns, delivery, recall, discovery(LookupScope), audience
    }

    // A signed directory describes the maximum set of readable pairs. It
    // cannot prove which *one* message, project or speaker a further textual
    // limit denotes. Do not issue even a directory in that case. This check
    // only restricts access, and it never inspects quoted search terms.
    private static func narrowerSource(_ text: String) -> Bool {
        let direct = RecallPolicy.direct(text, quoteMarker: "\u{fffc}").lowercased()
        let chineseRead = #"(?:查(?:看|阅|找|询)?|阅读|读取?|翻阅?|访问|打开|检索|参考|使用|看)"#
        let chineseSource = #"(?:[一这那某]条|发言|消息|记录|原话|原文|对话|聊天|项目|领域|其[他它]|别的|\x{FFFC})"#
        let chineseLimit = #"(?:[只仅](?:允许|能|许|准|可|限于?)?|不要|请勿|不得|不[许准能可]|禁止|(?<![特分别])别)"#
        let read = #"(?:read|open|consult|access|check|search|inspect|look (?:in|at)|refer to|use)"#
        let source = #"(?:\b(?:messages?|chats?|conversations?|projects?|areas?|posts?|repl(?:y|ies)|records?|turns?|others?)\b|\x{FFFC})"#
        let limit = #"(?:only|exclusively|solely|never|do not|don['’]t|cannot|must not)"#
        let zh = #"\#(chineseLimit)\s*\#(chineseRead)|\#(chineseRead)\s*仅限"#
        let en = #"\b(?:\#(limit)\s+\#(read)|\#(read)\s+(?:only|solely|exclusively))\b"#
        for clause in direct.split(whereSeparator: { "，。！？；,.;!?\n".contains($0) }) {
            func has(_ pattern: String) -> Bool { clause.range(of: pattern, options: .regularExpression) != nil }
            if (has(zh) && has(chineseSource)) || (has(en) && has(source)) { return true }
        }
        return false
    }

    static func barrier(_ text: String) -> Barrier? {
        if narrowerSource(text) { return .boundedRange }
        let limits = RecallDirections(text)
        if limits.requiresRange { return .boundedRange }
        if limits.excludesRecall || limits.exclusiveRecall { return .excludedSource }
        if TurnOmission(text) != nil { return .omittedTurns }
        if CloudDeliveryRestriction.applies(to: text) || CloudBoundary.classify(text) != .ordinary { return .delivery }
        if RecallPolicy(text).excludesHistory { return .recall }
        let scope = LookupScope(text, reviewedChat: true)
        if !scope.canDiscover { return .discovery(scope) }
        if TurnOmission.cloudIssue(text, prior: [], audience: .ordinary) != nil { return .audience }
        return nil
    }
}

extension AidesService {
    func checkBrowseSubmission(_ input: NewMessage, device: UUID) throws {
        guard let selection = input.selection, selection.permitsChatBrowse,
              let grant = selection.chatBrowse, grant.offer.host == device,
              let proof = input.agentToolProof, input.requestID != nil,
              let route = input.expectedRoute, route.kind == .openAI || route.kind == .chatGPT,
              route.modelID == selection.modelID, route.modelID == input.modelID,
              input.approveCloud == true, input.cloudPreferenceRevision == nil,
              input.operation == nil, input.targetDevice == nil, input.attachments?.isEmpty != false,
              input.sensitiveReply == nil, ChatBrowseAccess.allows(input.text),
              host.consumeDesktopProof(proof, workspace: grant.offer.workspace, device: device)
        else { throw Abort(.forbidden, reason: ChatBrowseAccess.notice) }
    }
}

extension ContextRequest {
    mutating func freezeChatBrowse(_ work: Run, message: Message, model: ModelProfile, in state: ServerState) throws {
        guard let grant = selection?.chatBrowse, grant.offer == state.agentToolOffer(for: deviceID),
              work.submissionID != nil, work.submissionDigest != nil,
              work.approvedCloud, work.cloudPreferenceRevision == nil, state.pendingChatAttachments?[work.id] == nil,
              work.matches(message), work.chatID == scope.chatID, work.id == taskID,
              ChatBrowseAccess.allows(message.text)
        else { throw Abort(.forbidden, reason: ChatBrowseAccess.notice) }
        let reviewer = state.app.models.first { $0.id == reviewModelID }.map(TaskBasis.Model.init)
        guard reviewer?.id == reviewModelID else { throw Abort(.conflict) }
        basisVersion = authorizationVersion
        basis = TaskBasis(target: .init(model), method: state.app.cloudConnection(for: model)?.method,
            reviewer: reviewer, refiner: nil, refinementEpoch: nil,
            automaticEpochs: scope.path.map { state.automaticEpochs?[$0] },
            approvedCloud: true, cloudPreferenceRevision: nil,
            selectionDigest: try TaskBasis.fingerprint(selection), originDigest: try TaskBasis.fingerprint(message),
            attachmentDigest: nil, reference: nil, notes: [:], bindings: [:], packages: [:], documents: [:],
            operationGrants: nil, agentVersion: 1)
        basis?.lookupScope = .standard
        basis?.recall = .standard
        basis?.scopedRecall = true
        do {
            let approved = try WorkspaceReadBasis(browse: grant, state: state, revision: cutoff)
            basis?.workspaceRead = approved
            try validateFormat()
            try state.validateChatBrowse(self, text: message.text)
        } catch { throw Abort(.conflict, reason: ChatBrowseAccess.notice) }
    }

    func checkChatBrowseFormat() throws {
        let denied = StorageError(ChatBrowseAccess.notice)
        guard (basisVersion == 13) == (selection?.chatBrowse != nil) else { throw denied }
        guard let selection, let grant = selection.chatBrowse else { return }
        guard selection.permitsChatBrowse, grant.reviewer == reviewModelID, grant.offer.workspace == scope.workspaceID, grant.offer.host == deviceID,
              selection.revision == scope.revision, selection.modelID == modelID,
              connectionID != nil, credentialRevision != nil,
              selection.connectionID == connectionID, selection.credentialRevision == credentialRevision,
              let basis, basis.approvedCloud, basis.target.provider == .chatGPT || basis.target.provider == .openAI,
              basis.lookupScope == .standard, basis.recall == .standard, basis.scopedRecall == true,
              basis.workspaceRead != nil, basis.notes.isEmpty, basis.bindings.isEmpty,
              basis.packages.isEmpty, basis.documents.isEmpty, basis.reference == nil,
              basis.attachmentDigest == nil, basis.operationGrants == nil, basis.subagentVersion == nil,
              basis.cloudPreferenceRevision == nil, basis.deviceDigest == nil, deviceTurn == nil,
              sensitiveReply == nil, queuedAfter == nil, followUps?.isEmpty != false,
              editIntent == nil, projectWork == nil, homeResearch == nil, handoffDigest == nil
        else { throw denied }
    }
}

extension ServerState {
    func validateChatBrowse(_ pin: ContextRequest, text: String) throws {
        try pin.checkChatBrowseFormat()
        guard let grant = pin.selection?.chatBrowse, grant.offer == agentToolOffer(for: pin.deviceID),
              pin.needsNewApproval != true, context.mail[pin.taskID] == nil,
              ChatBrowseAccess.allows(text), let frozen = pin.basis?.workspaceRead,
              try TaskBasis.fingerprint(frozen) == TaskBasis.fingerprint(
                WorkspaceReadBasis(browse: grant, state: self, revision: pin.cutoff))
        else { throw StorageError(ChatBrowseAccess.notice) }
    }
}
