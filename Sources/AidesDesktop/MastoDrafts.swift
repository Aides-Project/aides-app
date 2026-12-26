import AidesCore
import CryptoKit
import Foundation
import Observation

/// One pending post per device, workspace, Area and authorized native View.
/// Changing a connection retires its connector and bumps its version on the
/// server, including when reauthorization preserves the same account UUID.
@MainActor @Observable
final class MastoDrafts {
    static let shared = MastoDrafts(store:MastoDraftKeychain())
    private let store: any MastoDraftStorage
    private var change = UUID()
    @ObservationIgnored private var latest = [String:Int]()
    @ObservationIgnored private var empty = Set<String>()
    // If a locked Keychain blocks retirement, intersect permissions across
    // intervening snapshots. Do not re-expose a removed slot on unlock.
    @ObservationIgnored private var pending = [String:Set<String>]()

    init(store: any MastoDraftStorage) { self.store = store }

    private func identifier(_ fields: [String]) -> String {
        Data(SHA256.hash(data:Data(fields.joined(separator:"\0").utf8))).base64EncodedString()
    }

    private func service(_ client: ComponentClient) -> String? {
        guard let area = client.area, client.project == nil, client.supportsMembership,
              let workspace = client.catalog?.text("workspaceID"), let revision = client.revision
        else { return nil }
        let service = "org.typogalaxy.aides.masto-drafts.v1." + identifier([workspace,area.uuidString])
        guard revision >= latest[service,default:0] else { return nil }
        return service
    }

    private func slot(_ access: MastoLocalAccess?) -> String? {
        guard let access, access.canDraft else { return nil }
        let grant = access.grant
        return identifier([access.installation,grant.generation.uuidString,grant.view.uuidString,
                           String(grant.viewVersion),grant.connector.uuidString,String(grant.connectorVersion),
                           grant.account.uuidString,access.resource])
    }

    private func vault(_ client: ComponentClient, _ binding: ComponentJSON,
                       countOnly: Bool = false) throws -> MastoDraftVault {
        guard client.chatProject == nil, let service = service(client) else { throw MastoDraftError.denied }
        let access = countOnly && binding.text("kind") == "widget"
            ? client.mastoTileAccess(binding)
            : MastoLocalAccess(client,view:binding,now:.now)
        guard let slot = slot(access) else { throw MastoDraftError.denied }
        if pending[service] != nil {
            // Widget rendering must not trigger a deferred write or deletion.
            guard !countOnly else { throw MastoDraftError.unavailable }
            try clean(service)
        }
        return MastoDraftVault(store:store,service:service,slot:slot)
    }

    func save(_ draft: MastoDraft, client: ComponentClient, binding: ComponentJSON) throws {
        let vault = try vault(client,binding)
        empty.remove(vault.service)
        try vault.save(draft)
        change = UUID()
    }

    func load(client: ComponentClient, binding: ComponentJSON) throws -> MastoDraft? {
        try vault(client,binding).load()
    }

    func discard(client: ComponentClient, binding: ComponentJSON) throws {
        try vault(client,binding).discard()
        change = UUID()
    }

    func discard(ifMatching draft: MastoDraft, client: ComponentClient, binding: ComponentJSON) throws {
        try vault(client,binding).discard(ifMatching:draft)
        change = UUID()
    }

    /// Widget callers can only obtain a count. Never read the draft chunks.
    func count(client: ComponentClient, binding: ComponentJSON) -> Int? {
        _ = change
        return try? vault(client,binding,countOnly:true).count()
    }

    /// Only a complete, authenticated Area catalog can retire slots. Session
    /// invalidation, transport loss and project / language subsets cannot.
    func reconcile(client: ComponentClient) {
        guard let service = service(client), let catalog = client.catalog,
              catalog["areaEnabled"]?.boolValue != nil, catalog["bindings"]?.arrayValue != nil,
              catalog["connections"]?.arrayValue != nil, catalog["accountAccess"]?.objectValue != nil,
              catalog["installations"]?.arrayValue != nil, catalog["unavailablePages"]?.arrayValue != nil
        else { return }
        if latest[service] != client.revision {
            latest[service] = client.revision
            if !empty.contains(service) { change = UUID() }
        }
        guard !empty.contains(service) else { return }
        let live = Set(client.bindings.compactMap { slot(MastoLocalAccess(client,view:$0,now:.now)) })
        pending[service] = pending[service]?.intersection(live) ?? live
        try? clean(service)
    }

    private func clean(_ service: String) throws {
        guard let live = pending[service] else { return }
        let names = try store.names(service)
        if names.isEmpty { empty.insert(service) }
        for name in names where !live.contains(String(name.prefix(while:{ $0 != "." }))) {
            try store.delete(service,name)
        }
        pending[service] = nil
        for name in live where !names.isEmpty {
            try? MastoDraftVault(store:store,service:service,slot:name).prune()
        }
    }
}
