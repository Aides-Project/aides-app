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

    private func slot(_ client: ComponentClient, _ page: ComponentJSON) -> String? {
        guard client.areaEnabled, page.text("entry") == "mastodon", page.items("projects").isEmpty,
              UUID(uuidString:page.fieldID) != nil, let version = page["version"]?.intValue,
              let source = client.bindings.first(where:{ $0["id"] == page["connector"] }),
              source.text("entry") == "mastodon", UUID(uuidString:source.fieldID) != nil,
              let sourceVersion = source["version"]?.intValue,
              let item = client.members.first(where:{ $0["id"] == page["installation"] }),
              item.canJoinArea, item["manifest"]?.fieldID == "mastodon",
              let generation = UUID(uuidString:item.text("generation")),
              let definition = item["connectors"]?["mastodon"],
              let service = ServiceResourceSelection(connector:definition,entry:"mastodon",installation:item.fieldID),
              service.profile == "mastodon", service.origin == MastodonSignIn.origin,
              let account = client.availableAccounts.first(where:{ $0["id"] == source["connection"] }),
              service.accepts(account), account.strings("scopes").contains("profile"),
              account.strings("serviceOperations").contains("preview"),
              client.catalog?["accountAccess"]?[account.fieldID]?["status"] == .string("active"),
              let resource = source.strings("resources").first, source["resources"] == .array([.string(resource)]),
              service.validID(resource), let policy = ComponentDataPurposeSelection(connector:definition,draft:source),
              policy.choices(for:resource).contains(.display),
              source["availableOperations"] == nil || source.strings("availableOperations").contains("preview"),
              let op = client.nativeHostOperation(.object(["operation":.string("preview")]),page:page),
              policy.limit(for:op) == [.display], op.text("connection") == "mastodon",
              op.strings("availability") == ["view"], op.strings("resources") == ["resource"],
              let execution = op["execution"], execution.text("capability") == "service",
              execution["profile"]?.fieldID == "mastodon", execution.text("action") == "read"
        else { return nil }
        let deadlines = [page["expires"]?.intValue, source["expires"]?.intValue, client.accountExpiry(for:source)]
        guard deadlines.compactMap({ $0 }).allSatisfy({ Double($0) > Date.now.timeIntervalSince1970 }) else { return nil }
        return identifier([item.fieldID,generation.uuidString,page.fieldID,String(version),
                           source.fieldID,String(sourceVersion),account.fieldID,resource])
    }

    private func vault(_ client: ComponentClient, _ binding: ComponentJSON) throws -> MastoDraftVault {
        guard client.chatProject == nil, let service = service(client), let slot = slot(client,binding)
        else { throw MastoDraftError.denied }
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
        var page = binding
        if binding.text("kind") == "widget" {
            guard binding.text("entry") == "mastodon", (try? client.visibleWidget(matching:binding)) != nil,
                  Double(binding["expires"]?.intValue ?? Int.max) > Date.now.timeIntervalSince1970,
                  let id = client.pageDestination("mastodon",from:binding),
                  let target = client.bindings.first(where:{ $0.fieldID == id }),
                  let item = client.members.first(where:{ $0["id"] == binding["installation"] }),
                  item["manifest"]?.items("widgets").first(where:{ $0.fieldID == "mastodon" })?.strings("requires")
                    == ["connector:mastodon"] else { return nil }
            page = target
        }
        return try? vault(client,page).count()
    }

    /// Only a complete, authenticated Area catalog can retire slots. Session
    /// invalidation, transport loss and project / language subsets cannot.
    func reconcile(client: ComponentClient) {
        guard let service = service(client), let catalog = client.catalog,
              catalog["areaEnabled"]?.boolValue != nil, catalog["bindings"]?.arrayValue != nil,
              catalog["connections"]?.arrayValue != nil, catalog["accountAccess"]?.objectValue != nil,
              catalog["installations"]?.arrayValue != nil, catalog["unavailablePages"]?.arrayValue != nil
        else { return }
        latest[service] = client.revision
        guard !empty.contains(service) else { return }
        // Cache only the absence of items. Retry a locked Keychain on refresh.
        guard let names = try? store.names(service) else { return }
        if names.isEmpty { empty.insert(service); return }
        let live = Set(client.bindings.compactMap { slot(client,$0) })
        for name in names where !live.contains(String(name.prefix(while:{ $0 != "." }))) {
            try? store.delete(service,name)
        }
        for name in live {
            try? MastoDraftVault(store:store,service:service,slot:name).prune()
        }
    }
}
