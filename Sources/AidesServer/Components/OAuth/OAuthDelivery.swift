import AidesCore
import Foundation
import Synchronization

/// A workspace-scoped, read-only projection of the latest verified OAuth
/// channel. Never decode it from an ordinary workspace snapshot or a client.
/// Only the store actor publishes, after the SQLite transaction commits.
final class OAuthDelivery: Sendable, Codable {
    #if DEBUG
    @TaskLocal static var testKeys: [String:String]?
    #endif
    static var trustedKeys: [String:String] {
        #if DEBUG
        if let testKeys { return testKeys }
        #endif
        return OfficialCatalog.trustedKeys
    }

    enum Refresh: String, Sendable { case idle, accepted, offline, rejected }

    static func referenced(by manifest: ComponentManifest, definitions: [String:CJ]?, entry: String? = nil) -> Bool {
        manifest.connectors?.contains { connector in
            guard entry == nil || connector.id == entry else { return false }
            guard let definition = definitions?[connector.entry] else { return false }
            return HostAccount.referencesStandard(definition)
        } == true
    }

    fileprivate struct View: Sendable {
        var refresh = Refresh.idle
        var stamp: Stamp?
        var snapshot: OAuthServiceSnapshot?
        var damaged = false

        var status: String {
            guard !damaged else { return "invalid" }
            guard let snapshot else { return refresh == .rejected ? "invalid" : "missing" }
            return (try? snapshot.checkTime()) != nil ? "available" : "expired"
        }

        var profiles: [OAuthServiceProfile] {
            guard status == "available", let snapshot else { return [] }
            return snapshot.profiles.filter(\.isActive)
        }
    }

    private let value = Mutex(View())
    init() {}
    init(from decoder: Decoder) {}
    func encode(to encoder: Encoder) throws {}

    func failed(_ result: Refresh) {
        value.withLock { $0.refresh = result }
    }

    fileprivate func publish(_ view: View) {
        value.withLock { $0 = view }
    }

    fileprivate func view(workspace: UUID?) -> View {
        value.withLock {
            guard $0.stamp == nil || $0.stamp?.workspace == workspace else { return View(damaged: true) }
            return $0
        }
    }
}

// Like private context rows, the side table survives older versions rewriting
// ServerState. A newly decoded workspace must verify its own envelope again.
extension KeyedDecodingContainer {
    func decode(_ type: OAuthDelivery.Type, forKey key: Key) -> OAuthDelivery { OAuthDelivery() }
}

extension KeyedEncodingContainer {
    mutating func encode(_ value: OAuthDelivery, forKey key: Key) {}
}

extension ServerState {
    private var oauthView: OAuthDelivery.View { oauthDelivery.view(workspace: workspaceID) }

    var oauthProfiles: [OAuthServiceProfile] { oauthView.profiles }
    var oauthProfileStatus: String { oauthView.status }
    var oauthRefreshStatus: String { oauthView.refresh.rawValue }
    var oauthLifetime: TimeInterval { oauthView.snapshot?.expiresAt.timeIntervalSinceNow ?? 0 }
    var oauthReservedOrigins: Set<String> { oauthView.stamp?.origins ?? [] }
    var oauthReservedIDs: Set<String> { oauthView.stamp.map { Set($0.profiles.keys) } ?? [] }

    /// For presentation only. Never expose another installation's registration
    /// or use this result to authorize a callback, credential or API operation.
    func oauthAvailability(installation: UUID, entry: String) -> String? {
        guard let package = installed?[installation.uuidString], package.installation == installation,
              OAuthDelivery.referenced(by: package.manifest, definitions: package.definitions, entry: entry)
        else { return nil }
        let view = oauthView
        guard view.status != "invalid" else { return "invalid" }
        guard let snapshot = view.snapshot else { return view.refresh == .offline ? "offline" : "unregistered" }
        guard let profile = snapshot.profiles.first(where: { $0.id == entry }), profile.matches(package)
        else { return "unregistered" }
        guard view.status == "available" else { return "expired" }
        guard profile.status == "active" else { return profile.status }
        return profile.isActive ? "available" : "incompatible"
    }

    func oauthIdentity(_ id: String) -> (profile: OAuthServiceProfile, epoch: Int)? {
        let view = oauthView
        guard let profile = view.profiles.first(where: { $0.id == id }),
              let epoch = view.stamp?.profiles[id]?.epoch else { return nil }
        return (profile, epoch)
    }

    func oauthEpoch(_ id: String) -> Int? { oauthIdentity(id)?.epoch }
}

fileprivate extension OAuthDelivery {
    static let invalid = StorageError("Could not verify the OAuth service configuration.")
    static let changed = StorageError("The OAuth service revision conflicts with a trusted update.")

    struct Signed {
        let snapshot: OAuthServiceSnapshot
        let digest: String

        init(_ document: Data, keys: [String:String]) throws {
            guard document.count <= 2 * OAuthServiceSnapshot.maximumBytes,
                  let payload = try? OfficialCatalog.verifiedPayload(document, keys: keys),
                  let snapshot = try? OAuthServiceSnapshot(payload: payload) else { throw invalid }
            self.snapshot = snapshot
            digest = LocalImport.digest(payload)
        }
    }

    /// Carry the earliest revision of each uninterrupted authorization
    /// identity. A → withdrawn → A must not reactivate any old credentials.
    struct Stamp: Codable, Equatable, Sendable {
        struct Mark: Codable, Equatable, Sendable {
            let revision: Int
            let epoch: Int
            let semanticDigest: String
            let name: String
            let nameZh: String?
            // Nil keeps the existing v1 watermark byte-compatible on reopen.
            let tableVersion: Int?
        }
        let workspace: UUID
        let revision: Int
        let digest: String
        var profiles = [String:Mark]()
        var origins = Set<String>()

        init(_ signed: Signed, workspace: UUID, after previous: Stamp?) throws {
            self.workspace = workspace
            revision = signed.snapshot.revision
            digest = signed.digest
            if let previous {
                guard previous.workspace == workspace, revision > previous.revision ||
                      (revision == previous.revision && digest == previous.digest) else { throw changed }
                origins = previous.origins
            }
            for profile in signed.snapshot.profiles {
                let prior = previous?.profiles[profile.id]
                let epoch = prior.flatMap { $0.semanticDigest == profile.semanticDigest ? $0.epoch : nil }
                let mark = Mark(revision: profile.revision, epoch: epoch ?? profile.revision,
                                semanticDigest: profile.semanticDigest, name: profile.name, nameZh: profile.nameZh,
                                tableVersion: profile.actions.isEmpty ? nil : 2)
                if let prior {
                    guard prior.epoch > 0, prior.epoch <= prior.revision,
                          prior.tableVersion == nil || mark.tableVersion == prior.tableVersion,
                          mark.revision > prior.revision || mark == prior else { throw changed }
                }
                profiles[profile.id] = mark
                origins.insert(profile.origin)
            }
            if let previous {
                guard Set(previous.profiles.keys).isSubset(of: profiles.keys),
                      revision > previous.revision || self == previous else { throw changed }
            }
        }

        static func load(in tx: StoreTransaction, workspace: UUID) throws -> Stamp? {
            guard try tx.number("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='signed_oauth_v1'") == 1
            else { return nil }
            guard let bytes = try tx.rows("SELECT stamp FROM signed_oauth_v1 WHERE id=1").first,
                  let stamp = try? JSONDecoder().decode(Stamp.self, from: bytes),
                  stamp.workspace == workspace, stamp.revision > 0,
                  stamp.profiles.values.allSatisfy({ $0.epoch > 0 && $0.revision >= $0.epoch }) else { throw invalid }
            return stamp
        }
    }
}

extension StateStore where State == ServerState {
    /// Verify on every reopen, including offline. An expired envelope still
    /// reserves its origins and imposes its full anti-rollback watermark.
    func restoreOAuthSnapshot() {
        let state = snapshot()
        guard let workspace = state.workspaceID else { return }
        let cache = state.oauthDelivery
        do {
            let restored = try inspect { _, tx -> OAuthDelivery.View in
                guard let stamp = try OAuthDelivery.Stamp.load(in: tx, workspace: workspace) else { return .init() }
                guard let bytes = try tx.rows("SELECT envelope FROM signed_oauth_v1 WHERE id=1").first,
                      let signed = try? OAuthDelivery.Signed(bytes, keys: OAuthDelivery.trustedKeys),
                      (try? OAuthDelivery.Stamp(signed, workspace: workspace, after: stamp)) == stamp
                else { return .init(stamp: stamp, damaged: true) }
                return .init(stamp: stamp, snapshot: signed.snapshot)
            }
            cache.publish(restored)
        } catch {
            cache.publish(.init(damaged: true))
        }
    }

    func acceptOAuthSnapshot(_ bytes: Data, keys: [String:String], workspace: UUID, device: UUID? = nil) throws {
        let signed = try OAuthDelivery.Signed(bytes, keys: keys)
        let view = try auxiliary { state, tx -> OAuthDelivery.View in
            try Task.checkCancellation()
            guard state.workspaceID == workspace else { throw OperationGateway.Denied() }
            if let device { try state.requirePairedDevice(device) }
            try signed.snapshot.checkTime()
            let previous = try OAuthDelivery.Stamp.load(in: tx, workspace: workspace)
            let stamp = try OAuthDelivery.Stamp(signed, workspace: workspace, after: previous)
            if previous == nil {
                try tx.write("""
                    CREATE TABLE signed_oauth_v1 (
                        id INTEGER PRIMARY KEY CHECK (id=1), stamp BLOB NOT NULL, envelope BLOB NOT NULL
                    )
                    """)
            }
            if try previous != stamp || tx.rows("SELECT envelope FROM signed_oauth_v1 WHERE id=1").first != bytes {
                try tx.write("INSERT OR REPLACE INTO signed_oauth_v1(id,stamp,envelope) VALUES(1,?,?)",
                             [.blob(try JSONEncoder().encode(stamp)), .blob(bytes)])
            }
            return .init(refresh: .accepted, stamp: stamp, snapshot: signed.snapshot)
        }
        snapshot().oauthDelivery.publish(view)
    }
}
