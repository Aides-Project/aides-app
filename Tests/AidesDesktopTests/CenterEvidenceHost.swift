#if DEBUG
import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesDesktop

/// Playback of a signed v2 snapshot. The snapshot can be historical, so it
/// never installs software or serves as a live freshness check.
@MainActor final class CenterEvidenceHost {
    typealias Payload = ComponentClient.Payload
    enum Mode { case normal, cached, legacy, pngOnly, missingImages, unavailable, empty, updatesUnavailable, noUpdates, pendingApproval }
    let workspace = Workspace(preview: true)
    private let device = UUID()
    let workspaceID = UUID()
    private let registry: ComponentJSON
    private let verifiedAt: Date
    var inValidityWindow: Bool {
        guard let issued = try? Date(registry.text("issuedAt"), strategy: .iso8601),
              let expires = try? Date(registry.text("expiresAt"), strategy: .iso8601) else { return false }
        return issued.timeIntervalSince(verifiedAt) <= 300 && verifiedAt < expires && Date() < expires
            && expires > issued && expires.timeIntervalSince(issued) <= 14 * 86_400
    }
    private let feed: URL?
    private var copies = [String: ComponentJSON]()
    private var selections = Payload()
    private var packages = [ComponentJSON]()
    private var updates = [ComponentJSON]()
    private var revision = 10
    private(set) var requests = [Payload]()
    let mode: Mode
    private(set) var artwork: CenterArtworkIndex?
    private var artworkRoot: URL?
    var beforeReply: ((Payload) async throws -> Void)?
    var onResponse: ((Payload, Int) -> Void)?
    var permitUpdateCheck = false
    var imageRequests: [Payload] { requests.filter { $0["asset"] != nil } }

    init(snapshot: URL, feed: URL?, mode: Mode = .normal) throws {
        self.mode = mode
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(ComponentJSON.self, from: Data(contentsOf: snapshot))
        // Fixture verification only. OfficialCatalog remains the authority in production.
        let bytes = try #require(Data(base64Encoded: envelope.text("payload")))
        let signature = try #require(Data(base64Encoded: envelope.text("signature")))
        let key = try #require(Data(base64Encoded: "kCjR8wjSNyD4E8KI+aypMH0Xlb+mKs235qofB3L7pu0="))
        let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        try #require(envelope.text("keyId") == "aides-registry-2026")
        try #require(verifier.isValidSignature(signature, for: bytes))
        verifiedAt = Date()
        registry = try decoder.decode(ComponentJSON.self, from: bytes)
        self.feed = feed
        try #require(registry["schemaVersion"] == .number(2))
        if let feed {
            let root = feed.deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "component-artwork/v1", directoryHint: .isDirectory)
            let sidecar = root.appending(path: "index.json")
            if mode != .legacy && mode != .pngOnly && FileManager.default.fileExists(atPath: sidecar.path) {
                artwork = try CenterArtworkIndex(data: Data(contentsOf: sidecar))
                artworkRoot = root
            }
            for locale in ["en", "zh"] {
                let path = feed.appending(path: locale + "/index.json")
                let data = try Data(contentsOf: path)
                if let artwork {
                    try #require(artwork.content["center"]?[locale] == .string(LocalImport.digest(data)))
                }
                copies[locale] = try decoder.decode(ComponentJSON.self, from: data)
            }
        }

        workspace.deviceID = device
        workspace.previewConnection(.init(mode: .remote("https://studio.example.test")))
        let personal = Area(name: ccText("Personal", "个人"), icon: .star, sortOrder: 0)
        let work = Area(name: ccText("Work", "工作"), icon: .folder, sortOrder: 1)
        let study = Area(name: ccText("Study", "学习"), icon: .book, sortOrder: 2)
        workspace.state.areas = [personal, work, study]
        var members: [String: [Area]] = [
            "calendar": [personal, work], "library": [study], "github": [work], "tasks": [personal],
            "notes": [study], "pdf": [], "terminal": [work]
        ]
        if mode == .pendingApproval {
            // Only the account channel needs a session identity. The injected
            // ComponentClient below handles every read without a network call.
            let peer = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53287"),
                credential: .init(token: "synthetic", deviceID: device), requests: ConnectionRequests(revoked: {}))
            workspace.previewPeer(peer, cursor: .init(workspaceID: workspaceID, generation: UUID(), position: 0))
            workspace.previewConnection(.init(mode: .local, workspaceID: workspaceID))
            members["youtube"] = [work]
        }
        for entry in registry.items("entries") {
            let id = entry.fieldID
            guard let areas = members[id] else {
                selections[id] = .object(["status": .string("installable")])
                continue
            }
            let installation = ComponentJSON.string(UUID().uuidString)
            let generation = ComponentJSON.string(UUID().uuidString)
            let upgrade = mode != .noUpdates && ["calendar", "github"].contains(id)
            let policy = id == "github" ? "notify" : id == "pdf" ? "manual" : "auto"
            selections[id] = .object([
                "installation": installation, "generation": generation,
                "status": .string(upgrade ? "available" : "installed")
            ])
            let outcome = upgrade ? (policy == "auto" ? "review" : "available") : "current"
            updates.append(.object([
                "installation": installation, "name": .string(entry.fieldName), "status": .string(outcome),
                "checkedAt": .string(registry.text("issuedAt")), "version": .string(entry.text("version")),
                "digest": .string(entry.text("digest"))
            ]))
            var package: Payload = [
                "id": installation, "generation": generation, "source": .string("github"), "official": .bool(true),
                "memberAreas": .array(areas.map { .string($0.id.uuidString) }), "updatePolicy": .string(policy),
                "manifest": .object(["id": .string(id), "name": .string(entry.fieldName),
                    "description": .string(entry.text("description")),
                    "version": .string(upgrade ? "1.0.0" : entry.text("version"))])
            ]
            for field in ["repository", "repositoryID", "ownerID", "digest", "commit"] { package[field] = entry[field] }
            if mode == .pendingApproval && id == "youtube" {
                let connectors = entry.items("entries").filter { $0.text("kind") == "connector" }
                package["manifest"] = package["manifest"]?.updating("connectors", .array(connectors))
                var sources = Payload()
                for connector in connectors {
                    let capability = try #require(entry.items("capabilities").first { $0["connector"] == connector["id"] })
                    let connection = ComponentJSON.object(["id": try #require(capability["connection"]),
                                                           "origin": try #require(capability["destination"])])
                    sources[connector.fieldID] = .object(["connections": .array([connection])])
                }
                package["connectors"] = .object(sources)
            }
            if upgrade {
                package["digest"] = .string(String(repeating: "a", count: 64))
                package["commit"] = .string(String(repeating: "b", count: 40))
            }
            packages.append(.object(package))
        }
    }

    func client(area: UUID? = nil, simulateConfirmationFor target: String? = nil) -> ComponentClient {
        ComponentClient(area: area) { [self] payload in
            requests.append(payload)
            var transferred = -1
            defer { onResponse?(payload, transferred) }
            try await beforeReply?(payload)
            var result: Payload = ["workspaceID": .string(workspaceID.uuidString), "revision": .number(Double(revision)),
                                   "componentRetirementVersion": .number(1), "backgroundUpdates": .bool(mode != .legacy)]
            switch payload["action"]?.stringValue {
            case "revision":
                if mode == .pendingApproval { result["workspaceAccounts"] = .bool(true) }
            case "oauthProfiles":
                try #require(mode == .pendingApproval && payload["workspaceID"] == result["workspaceID"])
                try #require(payload["installation"] == selections["youtube"]?["installation"])
                result["profiles"] = .array([])
                result["clientCallback"] = .bool(true)
                result["availability"] = .string("missingReview")
            case "catalog":
                result["memberships"] = .bool(true)
                result["installations"] = .array(mode == .empty ? [] : packages)
                result["bindings"] = .array([])
                if let area {
                    try #require(payload["area"] == .string(area.uuidString))
                    result["areaEnabled"] = .bool(area != workspace.state.areas.last?.id)
                }
            case "index":
                if mode == .unavailable { throw URLError(.notConnectedToInternet) }
                result["deviceID"] = .string(device.uuidString)
                result["schemaVersion"] = .number(1)
                result["registryVersion"] = .number(2)
                result["catalogRevision"] = registry["revision"]
                result["issuedAt"] = registry["issuedAt"]
                // Never extend an archived snapshot or report its issue time as a successful fetch.
                let cached = mode == .cached || !inValidityWindow
                result["expiresAt"] = registry["expiresAt"]
                result["checkedAt"] = cached ? .null : .string(verifiedAt.ISO8601Format())
                result["entries"] = mode == .empty ? .array([]) : registry["entries"]
                result["selections"] = .object(mode == .empty ? [:] : selections)
                result["cached"] = .bool(cached)
                if mode != .legacy { result["centerVersion"] = .number(1) }
                if artwork != nil { result["artworkVersion"] = .number(1) }
            case "updates":
                if payload["fresh"] == nil {
                    try #require(payload["cachedOnly"] == .bool(true))
                } else {
                    try #require(permitUpdateCheck && payload["fresh"] == .bool(true))
                }
                if mode == .updatesUnavailable { throw URLError(.timedOut) }
                result["updates"] = .array(mode == .empty ? [] : updates)
            case "center":
                try #require(mode != .legacy)
                try #require(payload["workspaceID"] == .string(workspaceID.uuidString))
                try #require(payload["path"] == nil && payload["url"] == nil)
                result["catalogRevision"] = registry["revision"]
                result["content"] = try content(payload)
                result["cached"] = .bool(mode == .cached)
                result["checkedAt"] = .string(ISO8601DateFormatter().string(from: Date()))
            case "install":
                return try simulateInstall(payload, target: try #require(target))
            default:
                Issue.record("Unexpected operation while browsing: \(payload["action"]?.stringValue ?? "unknown")")
                throw ServerError.invalidResponse
            }
            transferred = payload["asset"] == nil ? 0 : Data(base64Encoded: result["content"]?.stringValue ?? "")?.count ?? 0
            return .object(result)
        }
    }

    private func simulateInstall(_ request: Payload, target: String) throws -> ComponentJSON {
        let entry = try #require(registry.items("entries").first { $0.fieldID == target })
        let original = try #require(selections[target])
        try #require(mode == .normal && ["installable", "available"].contains(original.text("status")))
        try #require(request["catalogEntry"] == entry && request["delivery"] == .string("registry"))
        try #require(request["revision"] == .number(Double(revision)) && request["catalogRevision"] == registry["revision"])
        try #require(request["workspaceID"] == .string(workspaceID.uuidString))
        try #require(request["deviceID"] == .string(device.uuidString))
        try #require(request["installation"] == original["installation"] && request["generation"] == original["generation"])
        let previous = packages.first { $0["id"] == original["installation"] }
        let installation = original["installation"] ?? .string(UUID().uuidString)
        let generation = ComponentJSON.string(UUID().uuidString)
        var row: Payload = [
            "id": installation, "generation": generation, "source": .string("github"), "official": .bool(true),
            "memberAreas": previous?["memberAreas"] ?? .array([]), "updatePolicy": previous?["updatePolicy"] ?? .string("auto"),
            "manifest": .object(["id": .string(target), "name": .string(entry.fieldName),
                                 "version": .string(entry.text("version")), "description": .string(entry.text("description"))])
        ]
        for field in ["repository", "repositoryID", "ownerID", "digest", "commit"] { row[field] = entry[field] }
        packages.removeAll { $0["id"] == installation }
        packages.append(.object(row))
        selections[target] = .object(["installation": installation, "generation": generation, "status": .string("installed")])
        updates.removeAll { $0["installation"] == installation }
        revision += 1
        return .object(["installation": installation, "generation": generation])
    }

    private func content(_ payload: Payload) throws -> ComponentJSON {
        guard let feed, let locale = payload["locale"]?.stringValue, let copy = copies[locale]
        else { throw URLError(.resourceUnavailable) }
        if payload["kind"] == .string("index") { return copy }
        if payload["kind"] == .string("artworkIndex") { return try #require(artwork?.content) }
        let entry = try #require(copy.items("entries").first { $0["id"] == payload["component"] })
        let digest = try #require(payload["sha256"]?.stringValue)
        try #require(digest.wholeMatch(of: /[a-f0-9]{64}/) != nil)
        let file: URL
        if payload["kind"] == .string("detail") {
            try #require(entry["detail"]?["sha256"] == .string(digest))
            file = feed.appending(path: "details/" + digest + ".json")
        } else {
            if mode == .missingImages { throw URLError(.resourceUnavailable) }
            let kind = try #require(payload["asset"]?.stringValue)
            let scale = try #require(payload["scale"]?.intValue)
            let original = try #require(entry["assets"]?.items(kind).first { $0["scale"]?.intValue == scale })
            if payload["kind"] == .string("artworkAsset") {
                let png = try #require(payload["png"]?.stringValue)
                try #require(original["sha256"] == .string(png))
                let mapped = try #require(artwork?.file(png: png, kind: kind, scale: scale))
                try #require(mapped["sha256"] == .string(digest))
                file = try #require(artworkRoot).appending(path: "assets/" + digest + ".webp")
            } else {
                try #require(payload["kind"] == .string("asset") && payload["png"] == nil)
                try #require(original["sha256"] == .string(digest))
                file = feed.appending(path: "assets/" + digest + ".png")
            }
        }
        let data = try Data(contentsOf: file)
        try #require(LocalImport.digest(data) == digest)
        if payload["asset"] != nil { return .string(data.base64EncodedString()) }
        return try JSONDecoder().decode(ComponentJSON.self, from: data)
    }
}
#endif
