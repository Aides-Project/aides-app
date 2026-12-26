import AidesCore
import Foundation

/// One interactive, approved CRM operation. The human's verified OAuth subject
/// selects the only permitted portal. Neither a selector nor a tool result
/// creates identity, grants a scope or authorizes a different deployment.
struct HubSpotMCP: Sendable {
    typealias Tool = HubSpotReview.Tool
    typealias Call = @Sendable (String, [String:CJ]) async throws -> CJ

    let portal: String
    let user: String
    private let call: Call

    static var reviewedMCP: [MCPAuthorization] {
        guard let row = HubSpotReview.installed, let oauth = try? row.authorization() else { return [] }
        return [oauth]
    }

    private static func require(_ session: ServiceSession) throws -> (subject:String, selector:String) {
        let route = session.route, request = session.request, account = try session.principal()
        try route.requirePurposes(request.purposeGrant)
        guard route.profile == HubSpotReview.id, route.origin == HubSpotReview.resource,
              route.uses == [.display], route.action == "read", route.scopes == ["read"],
              route.methods == ["oauth"], case .official(HubSpotReview.resource) = route.endpoint,
              request.profile == route.profile, request.binding.entry == route.profile,
              request.caller == "view", request.action == "read", request.capability == "service",
              request.operation["id"] == .string(route.operation), route.callers.contains("view"),
              let selector = request.selector, request.input["resource"] == .string(selector),
              account.entry == route.profile, account.declaration == route.profile, account.origin == route.origin,
              !account.expired, account.scopes == route.scopes, account.method == "oauth",
              account.endpoint == nil, !account.privateNetwork,
              try HubSpotReview.split(account.subject).portal == selector else { throw ComponentAdapterError.denied }
        return (account.subject,selector)
    }

    /// Gate direct use of P02 as well as the adapter. No path variants,
    /// caller-selected descriptors, write tools or background credential use.
    static func requireTransport(_ session: ServiceSession, url: URL, tool: String, digest: String) throws {
        _ = try require(session)
        guard url.absoluteString == HubSpotReview.resource, let row = HubSpotReview.installed,
              row.pins[tool] == digest else { throw ComponentAdapterError.denied }
    }

    static func open(_ session: ServiceSession) async throws -> Self {
        let (subject,selector) = try require(session)
        guard let row = HubSpotReview.installed else { throw ComponentAdapterError.unavailable }
        return try await verified(subject:subject, selector:selector) { name, args in
            guard row.current, let digest = row.pins[name] else { throw ComponentAdapterError.denied }
            let result = try await session.remoteMCP(tool:name,schemaDigest:digest,arguments:args,readOnly:true)
            _ = try require(session)
            guard row.current else { throw ComponentAdapterError.denied }
            return result
        }
    }

    static func verified(subject: String, selector: String, call: @escaping Call) async throws -> Self {
        let (portal,user) = try HubSpotReview.split(subject)
        guard selector == portal else { throw ComponentAdapterError.denied }
        let reader = Self(portal:portal,user:user,call:call)
        let details = try await reader.fetch(HubSpotReview.identity,[:])
        // Do not substitute an owner id, email, name or CRM object id for the
        // authenticated user. Conflicting aliases are also rejected.
        let portals = portalKeys.compactMap { details[$0] }
        let users = ["userId","user_id","userID"].compactMap { details[$0] }
        guard !portals.isEmpty, !users.isEmpty, users.allSatisfy({ identifier($0) == user }) else {
            throw ComponentAdapterError.denied
        }
        return reader
    }

    /// Arguments come only from GroupS13's operation-specific projections.
    /// P02 re-lists and validates the full reviewed schema for every tool call.
    func read(_ tool: Tool, arguments: [String:CJ]) async throws -> CJ {
        try await fetch(tool.rawValue, arguments)
    }

    private func fetch(_ name: String, _ args: [String:CJ]) async throws -> CJ {
        try Task.checkCancellation()
        try checkPortal(.object(args))
        let result = try await call(name,args)
        try Task.checkCancellation()
        guard result["isError"] == nil || result["isError"] == .bool(false) else {
            throw ComponentAdapterError.failed
        }
        let body: CJ
        if let structured = result["structuredContent"] {
            body = structured
        } else {
            guard let blocks = result["content"]?.arrayValue, blocks.count == 1,
                  blocks[0]["type"] == .string("text"), let text = blocks[0]["text"]?.stringValue,
                  text.utf8.count <= RemoteMCPResponse.limit,
                  let parsed = try? ComponentJSONDocument.decode(Data(text.utf8),path:"hubspot",maxDepth:20) else {
                throw ComponentAdapterError.invalid
            }
            body = parsed
        }
        guard body.objectValue != nil, body["error"] == nil, body["success"] != .bool(false),
              body["status"] != .string("error") else { throw ComponentAdapterError.invalid }
        try checkPortal(body)
        return body
    }

    private static let portalKeys = ["portalId","portalID","portal_id","hubId","hubID","hub_id"]

    private static func identifier(_ value: CJ) -> String? {
        if let text = value.stringValue { return text }
        if let n = value.intValue, (1...9_007_199_254_740_991).contains(n) { return String(n) }
        return nil
    }

    private func checkPortal(_ body: CJ, depth: Int = 0) throws {
        guard depth <= 24 else { throw ComponentAdapterError.limit }
        if let fields = body.objectValue {
            for (key,value) in fields {
                if Self.portalKeys.contains(key), Self.identifier(value) != portal {
                    throw ComponentAdapterError.denied
                }
                try checkPortal(value,depth:depth+1)
            }
        } else if let values = body.arrayValue {
            for value in values { try checkPortal(value,depth:depth+1) }
        }
    }
}
