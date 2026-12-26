import AidesCore
import AidesExecution
import Foundation

struct ResolvedScope: Codable, Equatable, Sendable {
    let workspaceID: UUID
    let areaID: UUID?
    let projectID: UUID?
    let chatID: UUID
    let revision: Int

    var path: [ContextScope] {
        [.global, areaID.map(ContextScope.area), projectID.map(ContextScope.project), .chat(chatID)].compactMap { $0 }
    }
}

struct ContextRequest: Codable, Sendable {
    let scope: ResolvedScope
    let deviceID: UUID
    let taskID: UUID
    let origin: UUID
    let modelID: UUID
    let connectionID: UUID?
    let credentialRevision: Int?
    let preferenceRevision: Int
    let cutoff: Int
    var selection: TurnSelection?
    var lookupCount: Int?
    var reviewModelID: UUID?
    var contextLength: Int?
    var attemptID: UUID?
    var needsNewApproval: Bool?
    var basisVersion: Int?
    var basis: TaskBasis?
    var projectWork: ProjectAuthority?
    var deviceTurn: DeviceTurn?
    var componentTimeZone: String?
    var componentLocale: String?

    func accepts(_ current: ResolvedScope) -> Bool {
        if basis == nil { return basisVersion == nil && scope == current }
        return basisVersion == (projectWork == nil ? 1 : 2) && scope.workspaceID == current.workspaceID && scope.path == current.path
    }
}

struct ContextItem: Sendable {
    let kind: ContextKind
    let source: SourceLocation
    let scope: ContextScope
    let label: String
    let text: String
    var required = false
    var score = 1
    var localOnly = true
    var expires: Date?
}

protocol ContextSource: Sendable {
    func items(in scope: ResolvedScope, purpose: ContextPurpose, budget: Int) throws -> [ContextItem]
}

struct ContextPlan: Sendable {
    let purpose: ContextPurpose
    private(set) var input: ModelContext
    var trace: ContextTrace
    private(set) var dependencies: PlanDependencies
    var verifiedIDs = Set<UUID>()
    var unresolved = 0
    private(set) var presentationOffer: PresentationOffer?
    private var plainInput: ModelContext?
    var canvasInput: CanvasInputGrant?
    var projectDraftsAllowed = false

    /// Replace the selected document before capturing *either* the enriched
    /// or the retry context. The model is allowed to see only the fixed schema.
    mutating func restrictToCanvasSchema() throws {
        guard let canvasInput else { return }
        input = canvasInput.schemaOnly(input)
        try dependencies.fit(input, trace: &trace)
    }

    /// This is the same already approved, fitted context on every transport.
    /// Guidance is strictly optional, and never exposed to the lookup loop.
    mutating func selectPresentation(for model: ModelProfile) {
        guard plainInput == nil, ProcessInfo.processInfo.environment["AIDES_DISABLE_PRESENTATION"] != "1",
              let choice = PresentationSelection.select(self, model: model),
              let enriched = try? input.appendingInstructions(choice.guidance),
              ContextBudget(model: model, purpose: purpose).accommodates(enriched),
              let bytes = try? enriched.inputBytes() else { return }
        plainInput = input
        input = enriched
        presentationOffer = choice.offer
        trace.estimatedBytes = bytes
    }

    /// Recompute from the actual fitted input, including every MLX template retry.
    var coverage: (verified: Int, missing: Int) {
        let sent = Set(trace.sources.map { $0.location.id }).union(input.history.compactMap { $0.sourceMessageID })
        let retained = verifiedIDs.intersection(sent).count
        return (retained, unresolved + verifiedIDs.count - retained)
    }

    init(purpose: ContextPurpose, input: ModelContext, trace: ContextTrace,
         dependencies: PlanDependencies = PlanDependencies()) {
        self.purpose = purpose
        self.input = input
        self.trace = trace
        self.dependencies = dependencies
    }

    /// A template overflow permits removing optional content, never replacing
    /// approved input or attaching new evidence after review.
    mutating func trimOptional() throws -> Bool {
        // Drop the optional format before any source, including the nonce
        // and all source hints tied to this particular fitted context.
        if let plainInput {
            input = plainInput
            self.plainInput = nil
            presentationOffer = nil
            canvasInput = nil
            trace.estimatedBytes = try input.inputBytes()
            return true
        }
        guard let smaller = input.discardingOldestOptionalContent(),
              purpose != .reply || dependencies.keepsReference(in: smaller) else { return false }
        try dependencies.fit(smaller, trace: &trace)
        input = smaller
        return true
    }
}
