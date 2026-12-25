#if DEBUG
import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesDesktop

/// Read-only playback of a signed v2 snapshot. The snapshot can be historical,
/// so it is never used for installation or as a live freshness check.
@MainActor final class CenterEvidenceHost {
    typealias Payload = ComponentClient.Payload
    enum Mode { case normal, cached, legacy, missingImages, unavailable, empty }
    let workspace = Workspace(preview: true)
    private let device = UUID()
    private let workspaceID = UUID()
    private let registry: ComponentJSON
    private let feed: URL?
    private var copies = [String: ComponentJSON]()
    private var selections = Payload()
    private var packages = [ComponentJSON]()
    private var updates = [ComponentJSON]()
    private(set) var requests = [Payload]()
    var mode = Mode.normal

    init(snapshot: URL, feed: URL?) throws {
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(ComponentJSON.self, from: Data(contentsOf: snapshot))
        // Fixture verification only. OfficialCatalog remains the authority in production.
        let bytes = try #require(Data(base64Encoded: envelope.text("payload")))
        let signature = try #require(Data(base64Encoded: envelope.text("signature")))
        let key = try #require(Data(base64Encoded: "kCjR8wjSNyD4E8KI+aypMH0Xlb+mKs235qofB3L7pu0="))
        let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        try #require(envelope.text("keyId") == "aides-registry-2026")
        try #require(verifier.isValidSignature(signature, for: bytes))
        registry = try decoder.decode(ComponentJSON.self, from: bytes)
        self.feed = feed
        try #require(registry["schemaVersion"] == .number(2))
        if let feed {
            for locale in ["en", "zh"] {
                let path = feed.appending(path: locale + "/index.json")
                copies[locale] = try decoder.decode(ComponentJSON.self, from: Data(contentsOf: path))
            }
        }

        workspace.deviceID = device
        workspace.previewConnection(.init(mode: .remote("https://studio.example.test")))
        let personal = Area(name: ccText("Personal", "个人"), icon: .star, sortOrder: 0)
        let work = Area(name: ccText("Work", "工作"), icon: .folder, sortOrder: 1)
        let study = Area(name: ccText("Study", "学习"), icon: .book, sortOrder: 2)
        workspace.state.areas = [personal, work, study]
        let members: [String: [Area]] = [
            "calendar": [personal, work], "library": [study], "github": [work], "tasks": [personal],
            "notes": [study], "pdf": [], "terminal": [work]
        ]
        for entry in registry.items("entries") {
            let id = entry.fieldID
            guard let areas = members[id] else {
                selections[id] = .object(["status": .string("installable")])
                continue
            }
            let installation = ComponentJSON.string(UUID().uuidString)
            let generation = ComponentJSON.string(UUID().uuidString)
            let upgrade = ["calendar", "github"].contains(id)
            let policy = id == "github" ? "notify" : id == "pdf" ? "manual" : "auto"
            selections[id] = .object([
                "installation": installation, "generation": generation,
                "status": .string(upgrade ? "available" : "installed")
            ])
            if upgrade {
                updates.append(.object([
                    "installation": installation, "name": .string(entry.fieldName),
                    "status": .string(policy == "auto" ? "review" : "available"),
                    "version": .string(entry.text("version")), "digest": .string(entry.text("digest"))
                ]))
            }
            var package: Payload = [
                "id": installation, "generation": generation, "source": .string("github"), "official": .bool(true),
                "memberAreas": .array(areas.map { .string($0.id.uuidString) }), "updatePolicy": .string(policy),
                "manifest": .object(["id": .string(id), "name": .string(entry.fieldName),
                    "description": .string(entry.text("description")),
                    "version": .string(upgrade ? "1.2.0" : entry.text("version"))])
            ]
            for field in ["repository", "repositoryID", "ownerID", "digest", "commit"] { package[field] = entry[field] }
            if upgrade {
                package["digest"] = .string(String(repeating: "a", count: 64))
                package["commit"] = .string(String(repeating: "b", count: 40))
            }
            packages.append(.object(package))
        }
    }

    func client() -> ComponentClient {
        ComponentClient(area: nil) { [self] payload in
            requests.append(payload)
            var result: Payload = ["workspaceID": .string(workspaceID.uuidString), "revision": .number(10),
                                   "backgroundUpdates": .bool(mode != .legacy)]
            switch payload["action"]?.stringValue {
            case "revision": break
            case "catalog":
                result["memberships"] = .bool(true)
                result["installations"] = .array(mode == .empty ? [] : packages)
            case "index":
                if mode == .unavailable { throw URLError(.notConnectedToInternet) }
                result["deviceID"] = .string(device.uuidString)
                result["schemaVersion"] = .number(1)
                result["registryVersion"] = .number(2)
                result["catalogRevision"] = registry["revision"]
                result["issuedAt"] = registry["issuedAt"]
                result["entries"] = mode == .empty ? .array([]) : registry["entries"]
                result["selections"] = .object(mode == .empty ? [:] : selections)
                result["cached"] = .bool(mode == .cached)
                if mode != .legacy { result["centerVersion"] = .number(1) }
            case "updates":
                try #require(payload["cachedOnly"] == .bool(true))
                try #require(payload["fresh"] == nil)
                result["updates"] = .array(mode == .empty ? [] : updates)
            case "center":
                try #require(mode != .legacy)
                result["content"] = try content(payload)
                result["cached"] = .bool(mode == .cached)
                result["checkedAt"] = registry["issuedAt"]
            default:
                Issue.record("Unexpected operation while browsing: \(payload["action"]?.stringValue ?? "unknown")")
                throw ServerError.invalidResponse
            }
            return .object(result)
        }
    }

    private func content(_ payload: Payload) throws -> ComponentJSON {
        guard let feed, let locale = payload["locale"]?.stringValue, let copy = copies[locale]
        else { throw URLError(.resourceUnavailable) }
        if payload["kind"] == .string("index") { return copy }
        let digest = try #require(payload["sha256"]?.stringValue)
        try #require(digest.wholeMatch(of: /[a-f0-9]{64}/) != nil)
        let asset = payload["kind"] == .string("asset")
        if asset && mode == .missingImages { throw URLError(.resourceUnavailable) }
        let path = asset ? "assets/" + digest + ".png" : "details/" + digest + ".json"
        let data = try Data(contentsOf: feed.appending(path: path))
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try #require(hash == digest)
        if asset { return .string(data.base64EncodedString()) }
        return try JSONDecoder().decode(ComponentJSON.self, from: data)
    }
}
#endif
