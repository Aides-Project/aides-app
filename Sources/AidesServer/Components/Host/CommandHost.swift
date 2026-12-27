import AidesCore
import Foundation

enum CommandHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        let context = try GitContext(request)
        guard context.query.action.write else { return try await context.read(capture: request.gitCapture) }
        let plan = try await context.plan()
        defer { plan.repo.snapshot.remove() }
        try await GitReviews.shared.consume(request.id, plan.fingerprint)
        return try await plan.apply(context)
    }

    static func review(_ request: HostRequest) async throws -> String {
        let context = try GitContext(request)
        let plan = try await context.plan()
        defer { plan.repo.snapshot.remove() }
        try await request.check()
        try await GitReviews.shared.remember(request.id, plan.fingerprint)
        return plan.review
    }
}

struct GitContext: Sendable {
    let folder: URL
    let identity: String
    let alias: String
    let query: GitQuery
    let id: UUID
    let check: @Sendable () async throws -> Void

    init(_ request: HostRequest) throws {
        guard request.capability == "command", request.profile == "git", request.target != nil,
              request.caller != "agent" || request.localModel == true,
              HostContract.permits(request.operation, request.caller),
              let directory = request.directory, let pin = request.settings["directoryID"]?.stringValue,
              let selector = request.selector, request.settings["resources"]?.strings.contains(selector) == true
        else { throw ComponentAdapterError.denied }
        folder = directory
        identity = pin
        alias = selector
        query = try GitQuery(action: request.action, input: request.input)
        if let target = request.mailBasis?.namedFile {
            guard (query.action == .status && target.repositoryStatus) ||
                  (query.action == .diff && query.paths.count == 1 && target.matchesGitPath(query.paths[0]))
            else { throw ComponentAdapterError.denied }
        }
        id = request.id
        check = request.check
    }

    func plan() async throws -> GitPlan {
        guard query.action.write else { throw ComponentAdapterError.denied }
        let snapshot = try await GitSnapshot.capture(folder, identity: identity, check: check)
        do {
            let repo = try await GitRead(snapshot: snapshot, alias: alias, check: check)
            return try await GitPlan(repo: repo, query: query)
        } catch {
            snapshot.remove()
            throw error
        }
    }

    func read(capture: GitChatCapture? = nil) async throws -> CJ {
        guard !query.action.write else { throw ComponentAdapterError.denied }
        let snapshot = try await GitSnapshot.capture(folder, identity: identity, check: check)
        defer { snapshot.remove() }
        let repository = try await GitRead(snapshot: snapshot, alias: alias, check: check)
        let result = try await repository.read(query)
        try await check()
        guard try ComponentAdapterHost.directoryID(folder) == identity else { throw ComponentAdapterError.conflict }
        if let capture, query.action == .status || query.action == .diff {
            await capture.record(repository, action: query.action, result: result)
        }
        return result
    }
}
