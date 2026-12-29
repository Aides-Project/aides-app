import AidesCore
import AidesExecution
import Foundation
import Synchronization
import Vapor

/// V1 forwarded the full question. Earlier scoped reviews could omit
/// a copy from one place while sending it from another. Keep the original
/// formats for history and accounting, never as fresh authority.
enum HomeLegacyComparison {
    static let notice = "Update Aides and review who can receive each part of the question before starting a new comparison."

    #if DEBUG
    // Synthetic compatibility tests must opt in for their own task.
    @TaskLocal static var allowReplay = false
    #endif

    static func permits(_ consent: HomeSubagentConsent?, delivery: ComparisonDelivery?) -> Bool {
        guard let consent else { return delivery == nil }
        if consent == .v2 {
            guard let delivery, delivery.isKnownFormat else { return false }
            if delivery.hasCopyReview { return true }
        } else if consent != .v1 || delivery != nil { return false }
        #if DEBUG
        return allowReplay
        #else
        return false
        #endif
    }
}

func registerHomeResearchRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.post("preview") { request in
        let device = try await service.authenticatedDevice(request)
        let proposal = try decode(HomeResearchProposal.self, request)
        guard proposal.sources == nil, proposal.subagents == nil, proposal.delivery == nil else { throw Abort(.badRequest) }
        return try await json(service.researchPreview(proposal, device: device))
    }
    api.post("confirm") { request in
        let device = try await service.authenticatedDevice(request)
        let review = try decode(HomeResearchReview.self, request)
        guard review.proposal.sources == nil, review.materials == nil,
              review.proposal.subagents == nil, review.proposal.delivery == nil else { throw Abort(.badRequest) }
        return try await json(service.researchConfirm(review, device: device))
    }
    // Never let an older host silently drop the selected sources.
    api.post("compare", "search") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.researchSources(decode(HomeResearchSourceRequest.self, request), device: device))
    }
    api.post("compare", "preview") { request in
        let device = try await service.authenticatedDevice(request)
        let proposal = try decode(HomeResearchProposal.self, request)
        guard proposal.sources?.count == 2, proposal.subagents == nil, proposal.delivery == nil else { throw Abort(.badRequest) }
        return try await json(service.researchPreview(proposal, device: device))
    }
    api.post("compare", "confirm") { request in
        let device = try await service.authenticatedDevice(request)
        let review = try decode(HomeResearchReview.self, request)
        guard review.proposal.sources?.count == 2, review.materials?.count == 2,
              review.proposal.subagents == nil, review.proposal.delivery == nil else { throw Abort(.badRequest) }
        return try await json(service.researchConfirm(review, device: device))
    }
    // An older host must reject both steps rather than silently decode a
    // comparison without the extra budget. Search itself is unchanged.
    api.post("compare", "subagents", "preview") { request in
        let device = try await service.authenticatedDevice(request)
        let proposal = try decode(HomeResearchProposal.self, request)
        guard proposal.sources?.count == 2, proposal.subagents == .v1, proposal.delivery == nil else { throw Abort(.badRequest) }
        return try await json(service.researchPreview(proposal, device: device))
    }
    api.post("compare", "subagents", "confirm") { request in
        let device = try await service.authenticatedDevice(request)
        let review = try decode(HomeResearchReview.self, request)
        guard review.proposal.sources?.count == 2, review.materials?.count == 2,
              review.proposal.subagents == .v1, review.proposal.delivery == nil else { throw Abort(.badRequest) }
        return try await json(service.researchConfirm(review, device: device))
    }
    // A host that decodes only V1 must never accept a scoped comparison
    // and substitute the whole question for each approved projection.
    api.post("compare", "scoped", "preview") { request in
        let device = try await service.authenticatedDevice(request)
        let proposal = try decode(HomeResearchProposal.self, request)
        guard proposal.sources?.count == 2, proposal.subagents == .v2, proposal.delivery != nil else {
            throw Abort(.badRequest)
        }
        return try await json(service.researchPreview(proposal, device: device))
    }
    api.post("compare", "scoped", "confirm") { request in
        let device = try await service.authenticatedDevice(request)
        let review = try decode(HomeResearchReview.self, request)
        guard review.proposal.sources?.count == 2, review.materials?.count == 2,
              review.proposal.subagents == .v2, review.proposal.delivery != nil else { throw Abort(.badRequest) }
        return try await json(service.researchConfirm(review, device: device))
    }
    api.post("detail") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.researchDetail(decode(HomeResearchReference.self, request), device: device))
    }
    api.post("cancel") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.researchCancel(decode(HomeResearchReference.self, request), device: device))
    }
}

/// Only the latest preview per paired device is valid. An unaccepted preview
/// expires on restart. Accepted retries use the original run's submission digest.
final class HomeResearchReviews: Sendable {
    private struct Ticket {
        let digest: String
        let deadline: ContinuousClock.Instant
    }
    private let pending = Mutex<[UUID: Ticket]>([:])

    func issue(_ digest: String, for device: UUID, now: ContinuousClock.Instant = .now) {
        pending.withLock {
            $0 = $0.filter { $0.value.deadline > now }
            $0[device] = Ticket(digest: digest, deadline: now + .seconds(300))
        }
    }

    func consume(_ digest: String, for device: UUID, now: ContinuousClock.Instant = .now) throws {
        try pending.withLock {
            guard let ticket = $0[device], ticket.digest == digest, ticket.deadline > now else {
                throw Abort(.conflict, reason: "Review the question and the recipient again.")
            }
            $0[device] = nil
        }
    }
}

/// Frozen authorization. V2 retains only the reviewed delivery choice, never
/// a local draft, model answer, host ticket, account or Home conversation.
struct HomeResearchGrant: Codable, Sendable {
    let route: ChatModelRoute
    let digest: String
    var sourceEpoch: String?
    var subagents: HomeSubagentConsent?
    var delivery: ComparisonDelivery?
    var replyCallID: UUID?
    var answerDigest: String?

    /// Keep the reviewed permission separate from mutable dispatch receipts.
    /// A change to both the format number and the grant must also fail closed.
    func subagentDigest(_ pin: ContextRequest) throws -> String? {
        guard let subagents else { return nil }
        guard let epoch = sourceEpoch else { throw StorageError("Missing reviewed sources.") }
        guard pin.comparisonConsent == subagents else { throw StorageError("Invalid comparison authorization.") }
        // Preserve the original V1 digest byte for byte for existing receipts.
        var fields = [delivery == nil ? "research/1" : "research/2", digest, epoch,
                      try TaskBasis.fingerprint(subagents), try TaskBasis.fingerprint(route),
                      pin.taskID.uuidString, pin.deviceID.uuidString, pin.origin.uuidString,
                      try TaskBasis.fingerprint(pin.scope), try TaskBasis.fingerprint(pin.selection)]
        if let delivery { fields.append(try TaskBasis.fingerprint(delivery)) }
        return try TaskBasis.fingerprint(fields)
    }

    func check(_ pin: ContextRequest) throws {
        let invalid = StorageError("The reviewed research authorization is incomplete.")
        guard var choice = pin.selection, let basis = pin.basis,
              (delivery != nil) == (subagents == .v2) else { throw invalid }
        if let subagents {
            guard pin.comparisonConsent == subagents, sourceEpoch != nil,
                  basis.agentVersion == 1, basis.subagentVersion == nil, choice.subagents == nil,
                  choice.modelID == route.modelID, choice.connectionID == route.connectionID,
                  choice.credentialRevision == route.credentialRevision,
                  basis.target.connection == route.connectionID, basis.reviewer?.provider.isLocal != false,
                  basis.operationGrants == nil, basis.selectedConnectors == nil, basis.namedFile == nil,
                  basis.displayWidgetStamp == nil, basis.deviceDigest == nil,
                  pin.editBlock == nil, pin.steeredReplyID == nil, pin.pendingFollowUpAttemptID == nil,
                  try subagentDigest(pin) == basis.researchSubagentDigest else { throw invalid }
        }
        if sourceEpoch != nil {
            guard !choice.limitedToMessage, let sources = choice.workspaceSources,
                  let read = basis.workspaceRead, basis.lookupScope == .noDiscovery,
                  !read.hasSearchTargets,
                  try TaskBasis.fingerprint(read) == TaskBasis.fingerprint(WorkspaceReadBasis(research: sources, revision: pin.cutoff)),
                  choice.revision == pin.scope.revision, choice.preferenceRevision == pin.preferenceRevision,
                  basis.cloudPreferenceRevision == nil, basis.attachmentDigest == nil, basis.reference == nil,
                  basis.notes.isEmpty, basis.bindings.isEmpty, basis.documents.isEmpty, basis.packages.isEmpty,
                  pin.deviceTurn == nil, pin.projectWork == nil, pin.editIntent == nil, pin.sensitiveReply == nil,
                  pin.handoffDigest == nil, (pin.lookupCount ?? 0) == 0 else { throw invalid }
            choice.workspaceSources = nil
        } else {
            guard choice.messageOnly == true, basis.isolated else { throw invalid }
        }
        guard choice.compatibleWithMessageOnly, basis.approvedCloud,
              pin.basis?.method == .chatGPTSubscription, pin.basis?.target.provider == .chatGPT,
              pin.basis?.target.endpoint == ChatGPTPlan.resource,
              pin.basis?.target.identifier == route.model, pin.modelID == route.modelID,
              route.kind == .chatGPT, route.method == .chatGPTSubscription,
              route.connectionID != nil, route.connectionID == pin.connectionID,
              route.credentialRevision != nil, route.credentialRevision == pin.credentialRevision,
              pin.queuedAfter == nil, pin.followUps?.isEmpty != false else {
            throw StorageError("The reviewed research authorization is incomplete.")
        }
    }
}

extension ContextRequest {
    // Unlike permitsResearchSubagents, this also works on closed or revoked
    // runs. Restoration must retain their original format and accounting.
    var comparisonConsent: HomeSubagentConsent? {
        guard let grant = homeResearch, let consent = grant.subagents, consent.supportsChecks,
              (grant.delivery != nil) == (consent == .v2),
              grant.delivery?.isKnownFormat != false,
              basisVersion == authorizationVersion else { return nil }
        return consent
    }

    /// Live use also depends on claim validation and re-reading both originals
    /// at handoff. A disabled feature must not prevent loading old receipts.
    var permitsResearchSubagents: Bool {
        guard SubagentGrant.available, let comparisonConsent,
              HomeLegacyComparison.permits(comparisonConsent, delivery: homeResearch?.delivery),
              needsNewApproval != true, editWaitID == nil, steering.sequence == 0,
              pendingQuestion == nil else { return false }
        return (try? validateFormat()) != nil
    }
}

private struct ResearchTarget {
    let scope: ResolvedScope
    let model: ModelProfile
    let review: HomeResearchReview

    private struct Boundary: Encodable {
        let digest: String
        let scope: ResolvedScope
        let model: TaskBasis.Model
        let reviewer: UUID?
        let homeVersion: Int
        let sourceEpoch: String?
    }

    func seal(_ digest: String, in state: ServerState) throws -> String {
        try TaskBasis.fingerprint(Boundary(digest: digest, scope: scope, model: .init(model),
            reviewer: state.app.settings.reviewModelID, homeVersion: state.homeAgent?.settings.version ?? 0,
            sourceEpoch: review.proposal.sources.map(state.researchEpoch)))
    }
}

extension HomeComparison {
    // Apply the same checks at preview, confirmation and live authorization.
    // Only the fixed planning instruction goes to the planner. Inspect each
    // selected condition alone as well as in its recipients' final texts so
    // surrounding quotes or a different condition cannot suppress a veto.
    static func validateDelivery(_ delivery: ComparisonDelivery, question: String,
                                 originals: [String], prior: ArraySlice<Message>) throws {
        guard delivery.isValid(question: question, originals: originals, mode: .home),
              delivery.question(for: .answer).utf8.elementsEqual(question.utf8) else {
            throw Abort(.badRequest, reason: "Review the comparison question and the recipients again.")
        }
        let conditions = delivery.conditions.map(\.text)
        let texts = [question, delivery.question(for: .first), delivery.question(for: .second)] + conditions
        var checked = Set<Data>()
        for text in texts where checked.insert(Data(text.utf8)).inserted {
            do { try CloudBoundary.validate(text) }
            catch { throw Abort(.badRequest, reason: error.localizedDescription) }
            if let issue = TurnOmission.cloudIssue(text, prior: prior, audience: .separatelyReviewed) {
                throw Abort(.badRequest, reason: issue)
            }
            guard !HomeComparisonAudience.isRestricted(text, planning: false) else {
                throw Abort(.unprocessableEntity, reason: HomeComparisonAudience.notice)
            }
            guard !SubagentMessage.declined(text) else {
                throw Abort(.unprocessableEntity, reason: delegationConflict)
            }
            guard !hasAdditionalSources(text, originals: originals, planning: false) else {
                throw Abort(.unprocessableEntity, reason: additionalSources)
            }
        }
    }
}

extension ServerState {
    fileprivate func researchTarget(_ proposal: HomeResearchProposal, device: UUID, token: UUID) throws -> ResearchTarget {
        try requirePairedDevice(device)
        guard HomeLegacyComparison.permits(proposal.subagents, delivery: proposal.delivery) else {
            throw Abort(.conflict, reason: HomeLegacyComparison.notice)
        }
        if let consent = proposal.subagents {
            guard consent.supportsChecks, proposal.sources?.count == 2 else { throw Abort(.badRequest) }
            guard SubagentGrant.available else {
                throw Abort(.conflict, reason: "This host does not support read-only comparison subtasks.")
            }
        }
        guard workspaceID == proposal.workspaceID, homeAgent?.settings.enabled != false,
              let chat = app.chats.first(where: { $0.id == proposal.chatID && $0.archivedAt == nil }),
              let model = app.models.first(where: { $0.id == proposal.modelID }),
              model.kind == .chatGPT, model.endpoint == ChatGPTPlan.resource,
              app.canUse(model, interactively: false), let route = ChatModelRoute(model, in: app),
              route.method == .chatGPTSubscription, route.credentialRevision != nil else { throw Abort(.conflict) }
        let scope = try resolve(chat)
        guard !homeMemoryPaused(scope),
              scope.areaID.map({ components.pausedAreas?.contains($0) }) != true else { throw Abort(.forbidden) }
        let text = try AidesService.required(proposal.question, max: 20_000)
        guard text.utf8.elementsEqual(proposal.question.utf8) else { throw Abort(.badRequest) }
        do { try CloudBoundary.validate(text) }
        catch { throw Abort(.badRequest, reason: error.localizedDescription) }
        // A standalone question also sends its own text. Recheck the
        // recipient before preview as well as at admission and dispatch.
        if let issue = TurnOmission.cloudIssue(text, prior: chat.messages[...], messageOnly: proposal.sources == nil,
                                                audience: proposal.sources == nil ? .directAnswer : .separatelyReviewed) {
            throw Abort(.badRequest, reason: issue)
        }
        let materials = try proposal.sources.map {
            try researchMaterials($0, for: chat.id, device: device, route: route)
        }
        if let materials {
            switch HomeComparisonAudience.limit(of: text) {
            case .sharedQuestion: throw Abort(.unprocessableEntity, reason: HomeComparisonAudience.notice)
            case .planning where proposal.subagents == .v1:
                throw Abort(.unprocessableEntity, reason: HomeComparisonAudience.planningNotice)
            default: break
            }
            if proposal.subagents != nil, SubagentMessage.declined(text) {
                throw Abort(.unprocessableEntity, reason: HomeComparison.delegationConflict)
            }
            if let delivery = proposal.delivery {
                try HomeComparison.validateDelivery(delivery, question: text, originals: materials.map(\.text),
                                                    prior: chat.messages[...])
            } else if proposal.subagents != nil, HomeComparison.hasAdditionalSources(text, originals: materials.map(\.text)) {
                throw Abort(.unprocessableEntity, reason: HomeComparison.additionalSources)
            }
            let original = try Self.researchInput(question: text, id: proposal.requestID, materials: materials, model: model)
            if proposal.subagents != nil {
                do { try HomeComparison.preflight(original, model: model, delivery: proposal.delivery) }
                catch { throw Abort(.badRequest, reason: "Check the question, approved originals and model capacity.") }
            }
        }
        let review = HomeResearchReview(proposal: proposal, token: token, chatTitle: chat.title, route: route,
            contextRevision: scope.revision, preferenceRevision: app.settings.preferenceRevision, materials: materials)
        return ResearchTarget(scope: scope, model: model, review: review)
    }

    func validateHomeResearch(_ pin: ContextRequest, model: ModelProfile) throws {
        try requirePairedDevice(pin.deviceID)
        guard HomeLegacyComparison.permits(pin.homeResearch?.subagents, delivery: pin.homeResearch?.delivery) else {
            throw Abort(.conflict, reason: HomeLegacyComparison.notice)
        }
        guard let grant = pin.homeResearch, let index = homeRunOffset(pin.taskID),
              runs[index].submissionDigest == grant.digest, runs[index].submissionID != nil,
              let chat = app.chats.first(where: { $0.id == pin.scope.chatID }),
              let question = chat.messages.firstIndex(where: runs[index].matches),
              !TurnOmission.needsCloudRangeReview(chat.messages[question].text, prior: chat.messages[..<question],
                                                   messageOnly: grant.sourceEpoch == nil),
              !HomeComparisonAudience.isRestricted(chat.messages[question].text, planning: grant.subagents == .v1),
              grant.subagents == nil || pin.permitsResearchSubagents,
              grant.route == ChatModelRoute(model, in: app), app.canUse(model, interactively: false),
              researchSourceAvailable(pin, teamQuestion: grant.subagents == nil ? nil : chat.messages[question].text,
                                      prior: chat.messages[..<question]) else { throw Abort(.conflict) }
    }

    // Home may stop following an accepted request. The ordinary run still
    // depends on its own source, device and model authorization.
    func reviewedResearchMaterials(_ pin: ContextRequest) throws -> [HomeResearchMaterial]? {
        guard let grant = pin.homeResearch else { throw Abort(.conflict) }
        guard let sources = pin.selection?.workspaceSources else {
            guard grant.sourceEpoch == nil else { throw Abort(.conflict) }
            return nil
        }
        guard let epoch = grant.sourceEpoch, try researchEpoch(sources) == epoch else { throw Abort(.conflict) }
        return try researchMaterials(sources, for: pin.scope.chatID, device: pin.deviceID, route: grant.route, pin: pin)
    }

    func researchSourceAvailable(_ pin: ContextRequest, teamQuestion: String? = nil,
                                 prior: ArraySlice<Message> = []) -> Bool {
        do {
            let materials = try reviewedResearchMaterials(pin)
            if let teamQuestion {
                guard let materials, materials.count == 2 else { return false }
                if let delivery = pin.homeResearch?.delivery {
                    try HomeComparison.validateDelivery(delivery, question: teamQuestion,
                                                        originals: materials.map(\.text), prior: prior)
                } else if HomeComparison.hasAdditionalSources(teamQuestion, originals: materials.map(\.text)) {
                    return false
                }
            }
        } catch { return false }
        return pin.scope.workspaceID == workspaceID &&
            !homeMemoryPaused(pin.scope) && pin.scope.areaID.map({ components.pausedAreas?.contains($0) }) != true &&
            context.forgotten[pin.origin] == nil && includesOriginal(pin.origin, through: pin.cutoff)
    }

    fileprivate mutating func acceptResearch(_ review: HomeResearchReview, device: UUID, hostInfo: DeviceDescription,
                                              tickets: HomeResearchReviews) throws -> HomeResearchSummary {
        try requirePairedDevice(device)
        let input = review.proposal
        let digest = try TaskBasis.fingerprint(review)
        if let run = runs.first(where: { $0.submissionID == input.requestID }) {
            guard run.chatID == input.chatID, run.submissionDigest == digest else { throw Abort(.conflict) }
            return try researchSummary(.init(workspaceID: input.workspaceID, taskID: run.id,
                                             requestID: input.requestID), device: device)
        }
        let target = try researchTarget(input, device: device, token: review.token)
        guard try TaskBasis.fingerprint(target.review) == digest,
              try !acceptedSubmission(input.requestID, digest: digest, chatID: input.chatID, deviceID: device),
              let index = app.chats.firstIndex(where: { $0.id == input.chatID }) else { throw Abort(.conflict) }
        try tickets.consume(target.seal(digest, in: self), for: device)
        var selection = TurnSelection(revision: review.contextRevision)
        if let sources = input.sources {
            selection.workspaceSources = sources
        } else {
            selection.messageOnly = true
        }
        selection.modelID = review.route.modelID
        selection.connectionID = review.route.connectionID
        selection.credentialRevision = review.route.credentialRevision
        selection.preferenceRevision = review.preferenceRevision
        let request = NewMessage(text: input.question, modelID: input.modelID, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: review.route, requestID: input.requestID)
        let messageID = ChatSubmission.messageID(device: device, chat: input.chatID, request: input.requestID)
        let message = Message(input.question, role: .user, id: messageID)
        let task = UUID()
        // Use ordinary admission without changing the chat's selected model.
        app.chats[index].messages.append(message)
        try enqueueMessage(message, input: request, replyID: task, deviceID: device,
                           scope: target.scope, model: target.model, hostInfo: hostInfo, submissionDigest: digest,
                           homeResearch: .init(route: review.route, digest: digest, sourceEpoch: input.sources.map(researchEpoch),
                                               subagents: input.subagents, delivery: input.delivery))
        revise()
        return try researchSummary(.init(workspaceID: input.workspaceID, taskID: task,
                                         requestID: input.requestID), device: device)
    }
}

extension AidesService {
    func researchPreview(_ input: HomeResearchProposal, device: UUID) async throws -> HomeResearchReview {
        let state = await store.snapshot()
        let target = try state.researchTarget(input, device: device, token: UUID())
        let digest = try TaskBasis.fingerprint(target.review)
        researchReviews.issue(try target.seal(digest, in: state), for: device)
        return target.review
    }

    func researchConfirm(_ review: HomeResearchReview, device: UUID) async throws -> HomeResearchSummary {
        // The old client may be recovering a lost acknowledgement. An exact
        // replay can read its receipt under the current device and source
        // checks. This path cannot consume a ticket or enqueue a new task.
        if !HomeLegacyComparison.permits(review.proposal.subagents, delivery: review.proposal.delivery) {
            return try await store.inspect { state, _ in
                try state.requirePairedDevice(device)
                let input = review.proposal
                guard let consent = input.subagents,
                      let run = state.runs.first(where: { $0.submissionID == input.requestID }),
                      run.chatID == input.chatID, state.context.requests[run.id]?.comparisonConsent == consent,
                      run.submissionDigest == (try TaskBasis.fingerprint(review)) else {
                    throw Abort(.conflict, reason: HomeLegacyComparison.notice)
                }
                return try state.researchSummary(.init(workspaceID: input.workspaceID, taskID: run.id,
                                                       requestID: input.requestID), device: device)
            }
        }
        return try await store.update {
            try $0.acceptResearch(review, device: device, hostInfo: host.deviceDescription, tickets: researchReviews)
        }
    }

    func researchDetail(_ reference: HomeResearchReference, device: UUID) async throws -> HomeResearchDetail {
        try await store.inspect { state, tx in
            var detail = try state.researchDetail(reference, device: device)
            if detail.answer != nil, detail.materials?.count == 2 {
                detail.comparisonRecord = try state.comparisonRecord(detail.summary, ledger: TaskLedger(tx))
            }
            return detail
        }
    }

    func researchCancel(_ reference: HomeResearchReference, device: UUID) async throws -> HomeResearchSummary {
        let (summary, running) = try await store.update { state in
            _ = try state.researchSummary(reference, device: device)
            let running = try state.cancelReply(reference.taskID)
            return (try state.researchSummary(reference, device: device), running)
        }
        if running { await jobs.cancel(reference.taskID) }
        return summary
    }
}
