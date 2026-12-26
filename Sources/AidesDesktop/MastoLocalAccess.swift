import AidesCore
import CryptoKit
import Foundation

/// Recheck the exact native view, account and display permission independently
/// for local drafts and bookmark refresh events. Reconciliation also runs while
/// a chat is open, so callers restrict chat access at the point of disclosure.
struct MastoLocalAccess {
    let grant: MastoTileState.Grant
    let canRead, canDraft: Bool
    let resource, installation: String

    @MainActor init?(_ client: ComponentClient, view: ComponentJSON, now: Date) {
        guard view.text("entry") == "mastodon", view.text("kind") == "view", view.items("projects").isEmpty,
              client.areaEnabled, client.project == nil, client.bindings.contains(view),
              view.flag("enabled"), !client.pagePresentation(view).needsReview,
              let workspace = UUID(uuidString: client.catalog?.text("workspaceID") ?? ""),
              let page = UUID(uuidString: view.fieldID), let version = view["version"]?.intValue,
              let source = client.bindings.first(where: { $0["id"] == view["connector"] }),
              source.text("entry") == "mastodon", let connector = UUID(uuidString: source.fieldID),
              let connectorVersion = source["version"]?.intValue,
              let item = client.members.first(where: { $0["id"] == view["installation"] }),
              item.canJoinArea, item["manifest"]?.fieldID == "mastodon",
              let generation = UUID(uuidString: item.text("generation")),
              let definition = item["connectors"]?["mastodon"],
              let service = ServiceResourceSelection(connector: definition, entry: "mastodon", installation: item.fieldID),
              service.profile == "mastodon", service.origin == MastodonSignIn.origin,
              let actor = client.availableAccounts.first(where: { $0["id"] == source["connection"] }),
              service.accepts(actor), actor.strings("scopes").contains("profile"),
              let account = UUID(uuidString: actor.fieldID),
              client.catalog?["accountAccess"]?[actor.fieldID]?["status"] == .string("active"),
              let resource = source.strings("resources").first, source["resources"] == .array([.string(resource)]),
              service.validID(resource), let policy = ComponentDataPurposeSelection(connector: definition, draft: source),
              policy.choices(for: resource).contains(.display) else { return nil }
        let expirations = [view["expires"]?.intValue, source["expires"]?.intValue, client.accountExpiry(for: source)]
        guard expirations.compactMap({ $0 }).allSatisfy({ Double($0) > now.timeIntervalSince1970 }) else { return nil }
        self.resource = resource
        installation = item.fieldID
        grant = .init(workspace: workspace, generation: generation, view: page, connector: connector,
                      account: account, viewVersion: version, connectorVersion: connectorVersion,
                      resourceDigest: Data(SHA256.hash(data: Data(resource.utf8))))
        func permitted(_ operation: String) -> Bool {
            guard actor.strings("serviceOperations").contains(operation),
                  source["availableOperations"] == nil || source.strings("availableOperations").contains(operation),
                  let op = client.nativeHostOperation(.object(["operation": .string(operation)]), page: view),
                  policy.limit(for: op) == [.display], op.text("connection") == "mastodon",
                  op.strings("availability") == ["view"], op.strings("resources") == ["resource"],
                  let execution = op["execution"], execution.text("capability") == "service",
                  execution["profile"]?.fieldID == "mastodon", execution.text("action") == "read" else { return false }
            return true
        }
        canDraft = permitted("preview")
        canRead = actor.strings("scopes").contains("bookmarks") && permitted("bookmarks")
    }
}

extension ComponentClient {
    func isMastoTile(_ binding: ComponentJSON) -> Bool {
        binding.text("kind") == "widget" && binding.text("entry") == "mastodon" &&
            installations.contains { $0["id"] == binding["installation"] && $0["manifest"]?.fieldID == "mastodon" }
    }

    func mastoTileAccess(_ widget: ComponentJSON, now: Date = .now) -> MastoLocalAccess? {
        guard chatProject == nil, isMastoTile(widget), (try? visibleWidget(matching: widget)) != nil,
              Double(widget["expires"]?.intValue ?? Int.max) > now.timeIntervalSince1970,
              let id = pageDestination("mastodon", from: widget),
              let view = bindings.first(where: { $0.fieldID == id }),
              let item = installations.first(where: { $0["id"] == widget["installation"] }),
              item["manifest"]?.items("widgets").first(where: { $0.fieldID == "mastodon" })?.strings("requires")
                == ["connector:mastodon"] else { return nil }
        return MastoLocalAccess(self, view: view, now: now)
    }
}
