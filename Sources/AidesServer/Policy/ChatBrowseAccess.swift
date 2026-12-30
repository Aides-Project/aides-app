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

        static func permitsReading(_ text: String, signedChats: Bool = true) -> Bool {
            guard signedChats else {
                return TurnOmission(text) == nil && !RecallDirections(text).excludeChat &&
                    CloudBoundary.classify(text) == .ordinary && HistoryClassification.mayReuseUserInput(text)
            }
            if let current, current.matches(text) { return current.readable }
            return checkReader(text)
        }

        private static func checkReader(_ text: String) -> Bool {
            let directions = ChatBrowseAccess.sourceInstructions(in: text)
            return TurnOmission(directions) == nil && !RecallDirections(directions).excludeChat &&
                CloudBoundary.classify(text) == .ordinary && !CloudDeliveryRestriction.applies(to: text) &&
                HistoryClassification.mayReuseUserInput(directions)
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
    enum SelectionConflict: Equatable { case correction, extent, withheld }

    // Only the reviewed-chat source checks need to distinguish a mention
    // of a past directive from a new instruction. Require a complete,
    // first-person historical question followed by an affirmative instruction
    // to consult the records now. Never consume the actual instruction, a
    // named target, arbitrary quoted text, or a condition. Approval, delivery,
    // storage and the model always see the full original bytes.
    private static func sourceInstructions(in text: String) -> String {
        guard let mark = text.firstIndex(where: { $0 == "？" || $0 == "?" }) else { return text }
        let question = text[..<mark].trimmingCharacters(in: .whitespacesAndNewlines)
        guard question.wholeMatch(of: /我(?:们)?(?:之前|以前|上次|当时|先前)(?:是不是|有没有)(?:曾经)?(?:让|叫|要求|嘱咐|告诉)过?你(?:不要|请勿|不得|不[许准能可]|禁止|别)(?:查(?:看|阅|找|询)?|阅读|读取?|翻阅?|访问|打开|检索|参考|使用|看)(?:另|那|这|其[他它]|别的)?[一两二]?(?:份|个|条|段)?(?:聊天|对话|消息|记录)/) != nil else { return text }
        let rest = text[text.index(after: mark)...]
        let instruction = rest.prefix { !"，。！？；,.;!?\n".contains($0) }.trimmingCharacters(in: .whitespaces)
        guard instruction.wholeMatch(of: /(?:本次|这次|现在|这回)(?:可以|请|允许)(?:你|模型|助手)?(?:核对|阅读|查看|查阅|打开|读取)(?:这|已选|选中的?)?(?:两|二|所有|全部)(?:个|份|段|条)?(?:记录|聊天|对话|消息)/) != nil else { return text }
        return String(rest)
    }

    static func selectionConflict(_ text: String) -> SelectionConflict? {
        let direct = RecallPolicy.direct(text, quoteMarker: "\u{fffc}").lowercased()
        let zhRead = #"(?:查(?:看|阅|找|询)?|阅读|读取?|翻阅?|访问|打开|检索|参考|使用|看)"#
        let zhSource = #"(?:[一这那某](?:条|份|段)|发言|消息|记录|原话|原文|对话|聊天|项目|领域|其[他它]|别的|\x{FFFC})"#
        let recipient = #"(?:你|模型|助手)?"#
        let zhLimit = #"[只仅](?:允许|能|许|准|可|限于?)?"#
        let zhVeto = #"(?:不要|请勿|不得|不[许准能可]|禁止|(?<![特分别])别)"#
        let read = #"(?:read|open|consult|access|check|search|inspect|look (?:in|at)|refer to|use)"#
        let source = #"(?:\b(?:messages?|chats?|conversations?|projects?|areas?|posts?|repl(?:y|ies)|records?|turns?|others?|notes?|exchanges?)\b|\x{FFFC})"#
        let pronoun = #"\b(?:them|it|those|these|both|either|all)\b"#
        let limit = #"(?:only|exclusively|solely)"#
        let veto = #"(?:never|do not|don['’]t|cannot|must not)"#
        for clause in direct.split(whereSeparator: { "，。！？；,.;!?\n".contains($0) }) {
            func has(_ pattern: String) -> Bool { clause.range(of: pattern, options: .regularExpression) != nil }
            // A correction of the selection itself invalidates the offered set.
            if has(#"(?:勾选?|选中?)错(?:了|的|聊天|记录|项目)"#) && direct.contains(/(?:勾选?|选中?|已选).{0,12}(?:聊天|对话|记录|消息|项目|领域)/) ||
                has(#"\b(?:selected|picked|checked) the wrong (?:chat|project|conversation|messages?)\b"#) {
                return .correction
            }
            // A bare negative imperative can refer to the reviewed sources
            // even if the noun was in an earlier clause. Do not treat a
            // negative output request as an instruction about access.
            if has(#"^\s*(?:请|本次|这次|现在|暂时|先|还|都|两份)*\#(zhVeto)\s*\#(recipient)(?:再)?\#(zhRead)(?:它们?|这两份|这些|那些|了|吧|啊|呀)*\s*$"#) ||
                has(#"\b\#(veto)\s+\#(read)\s+\#(pronoun)"#) {
                return .withheld
            }
            if has(zhSource) {
                if has(#"\#(zhVeto)\s*\#(recipient)\#(zhRead)"#) { return .withheld }
                if has(#"\#(zhLimit)\s*\#(recipient)\#(zhRead)|\#(zhRead)\s*仅限"#) { return .extent }
            }
            if has(source) || has(pronoun) {
                if has(source) && has(#"\b\#(veto)\s+\#(read)\b"#) { return .withheld }
                if has(#"\b(?:unread|unopened|inaccessible|off limits)\b"#) {
                    // "Did I leave instructions to keep ...?" asks whether
                    // a past instruction exists. Remove only the reported
                    // verbs from this check. A new imperative, even in the
                    // same question, still independently constrains access.
                    let reported = #"^\s*did (?:i|we|you) (?:(?:ever|previously|already) )?(?:(?:leave|give|write|send) (?:you )?(?:(?:any|the|an?) )?(?:instructions?|requests?|directions?|notes?)|(?:ask|tell|instruct) (?:you|me|us)) to (?:keep|leave)\b"#
                    let action = String(clause).replacingOccurrences(of: reported, with: "", options: .regularExpression)
                    if action.contains(/\b(?:leave|keep)\b.+\b(?:unread|unopened|inaccessible|off limits)\b/) {
                        return .withheld
                    }
                }
                guard has(source) else { continue }
                if has(#"\b(?:\#(limit)\s+\#(read)|\#(read)\s+\#(limit))\b"#) { return .extent }
                // Bind a postposed limit to the read, never to a later output verb.
                if let action = clause.range(of: #"\b\#(read)\b"#, options: .regularExpression),
                   let bound = clause.range(of: #"\b(?:and nothing else|only)\s*$"#, options: .regularExpression),
                   action.upperBound < bound.lowerBound,
                   !clause[action.upperBound..<bound.lowerBound].contains(/\b(?:answer|reply|report|say|tell|return|quote|include|write)\b/) {
                    return .extent
                }
            }
        }
        return nil
    }

    // The comparison audience check also treats a prohibition on
    // consulting a second record as a recipient restriction. Only for an
    // independently approved chat selection, re-evaluate this one question
    // against the active clauses. Keep delivery, transfer and omission
    // checks over the original, including the entire first sentence.
    static func cloudIssue(_ text: String, prior: ArraySlice<Message>) -> String? {
        let directions = sourceInstructions(in: text)
        if directions.utf8.elementsEqual(text.utf8) {
            return TurnOmission.cloudIssue(text, prior: prior, audience: .ordinary)
        }
        return TurnOmission.cloudIssue(text, prior: prior, audience: .separatelyReviewed)
            ?? TurnOmission.cloudIssue(directions, prior: prior, audience: .ordinary)
    }

    static func barrier(_ text: String) -> Barrier? {
        let directions = sourceInstructions(in: text)
        if selectionConflict(directions) != nil { return .boundedRange }
        let limits = RecallDirections(directions)
        if limits.requiresRange { return .boundedRange }
        if limits.excludesRecall || limits.exclusiveRecall { return .excludedSource }
        if TurnOmission(directions) != nil { return .omittedTurns }
        if CloudDeliveryRestriction.applies(to: text) || CloudBoundary.classify(text) != .ordinary { return .delivery }
        if RecallPolicy(directions).excludesHistory { return .recall }
        let scope = LookupScope(directions, reviewedChat: true)
        if !scope.canDiscover { return .discovery(scope) }
        if cloudIssue(text, prior: []) != nil { return .audience }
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
