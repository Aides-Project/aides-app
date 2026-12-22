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
        guard let smaller = input.discardingOldestOptionalContent(),
              purpose != .reply || dependencies.keepsReference(in: smaller) else { return false }
        try dependencies.fit(smaller, trace: &trace)
        input = smaller
        return true
    }
}
