import AidesCore
import Foundation

enum ComponentActivationError: LocalizedError {
    case changed, unknown, access, selection, unverified, invalid, upgrade

    var errorDescription: String? {
        switch self {
        case .upgrade: ccText("Update Aides on the workspace host to change individual features without changing other permissions.",
                              "请更新工作区主机上的 Aides，以便单独修改功能并保留其他权限。")
        case .changed: ccText("Setup changed. Review the latest settings before continuing.", "设置已变化，请重新核对后再继续。")
        case .unknown: ccText("The host has not confirmed this change. Check the result before saving again.", "主机尚未确认本次更改。请先核实结果，再决定是否重新保存。")
        case .access: ccText("Access is unavailable. Check the account, device and resource permissions.", "访问不可用，请检查账户、设备和资源权限。")
        case .selection: ccText("The selected source cannot grant all requested actions. Check the source and turn off unavailable actions.", "所选来源无法授予全部请求的操作。请核对来源并关闭不可用的操作。")
        case .unverified: ccText("Could not verify the saved access. Check the current settings.", "未能核实保存的权限，请检查当前设置。")
        case .invalid: ccText("Check the selected data and required settings, then review again.", "请检查已选数据及必填设置，再重新预览。")
        }
    }

    static func message(_ error: Error) -> String {
        if let error = error as? Self { return error.localizedDescription }
        switch error {
        case ServerError.response(409, _): return Self.changed.localizedDescription
        case ServerError.response(401, _), ServerError.response(403, _): return Self.access.localizedDescription
        case ServerError.response(400, _): return Self.invalid.localizedDescription
        default: return ccText("Could not load setup. Check the connection and try again.", "无法载入设置，请检查连接后重试。")
        }
    }
}

extension ComponentClient {
    var supportsFeatureSwitches: Bool {
        supportsActivation && catalog?["featureSwitchVersion"] == .number(1)
    }

    // An activation-v1 host can add an installation after a full first-use
    // review. Its repair planner may silently change unrelated grants. Never
    // send a scoped edit to it, even for an installation without bindings.
    func permitsActivation(_ item: ComponentJSON, intent: ComponentJSON, preview: ComponentJSON? = nil) -> Bool {
        guard supportsActivation, !item.isRetiredInstallation, canUseComponents(for: item),
              let keys = intent.objectValue?.keys else { return false }
        if supportsFeatureSwitches {
            return preview == nil || preview?["featureSwitchVersion"] == .number(1)
        }
        guard catalog?["featureSwitchVersion"] == nil,
              item["memberAreas"]?.arrayValue != nil, !isMember(item),
              catalog?["bindings"]?.arrayValue != nil,
              !bindings.contains(where: { $0["installation"] == item["id"] }),
              keys.allSatisfy({ $0 == "timeZone" }) else { return false }
        guard let preview else { return true }
        guard preview["featureSwitchVersion"] == nil, let rows = preview["entries"]?.arrayValue,
              !rows.isEmpty else { return false }
        return rows.allSatisfy { row in
            row.text("history") == "first" && row["binding"] == nil &&
                !row.flag("shouldDisable") && !row.flag("restoring") && !row.flag("unchanged")
        }
    }

    var supportsActivation: Bool {
        area != nil && project == nil && supportsMembership && catalog?["activationVersion"] == .number(1)
    }
}

extension ComponentJSON {
    var activationKey: String { text("kind") + ":" + text("entry") }
}

/// No selector, account, configuration, name, source ticket or business data
/// goes to preferences. Recovery asks this same host about the original ID.
@MainActor
struct ComponentActivationJournal {
    // Two windows can have independent clients for the same installation.
    // A lookup while the write is travelling could return "not found" and
    // erase the only durable recovery handle. Serialize by scope on MainActor.
    private static var writing = Set<String>()
    private let store: UserDefaults?
    private let key: String
    private var value: ComponentClient.Payload? {
        guard let data = store?.data(forKey: key),
              let row = try? JSONDecoder().decode(ComponentClient.Payload.self, from: data),
              Set(row.keys) == Self.allowed else { return nil }
        return row
    }
    private static let allowed: Set<String> = [
        "activationVersion", "workspaceID", "area", "installation", "generation", "version",
        "revision", "requestID", "digest"
    ]

    init(client: ComponentClient, target: ComponentSetupTarget, store: UserDefaults?) {
        self.store = store
        key = ["aides.activationReceipt.v1", client.catalog?.text("workspaceID") ?? "",
               target.device.uuidString, client.area?.uuidString ?? "", target.id.uuidString,
               target.generation.uuidString].joined(separator: ".")
    }

    var hasPending: Bool { value != nil }

    fileprivate func begin(_ fields: ComponentClient.Payload) throws {
        try save(fields)
        Self.writing.insert(key)
    }

    fileprivate func end() { Self.writing.remove(key) }

    func save(_ fields: ComponentClient.Payload) throws {
        guard !Self.writing.contains(key), !hasPending else { throw ComponentActivationError.unknown }
        let metadata = fields.filter { Self.allowed.contains($0.key) }
        guard Set(metadata.keys) == Self.allowed else { throw ComponentActivationError.invalid }
        store?.set(try JSONEncoder().encode(metadata), forKey: key)
    }

    func clear(_ id: ComponentJSON?) {
        if let id, value?["requestID"] == id { store?.removeObject(forKey: key) }
    }

    func recover(_ client: ComponentClient, target: ComponentSetupTarget) async throws -> ComponentJSON? {
        guard !Self.writing.contains(key) else { throw ComponentActivationError.unknown }
        guard let pending = value else { return nil }
        guard client.supportsActivation, pending["workspaceID"] == client.catalog?["workspaceID"],
              pending["area"]?.stringValue == client.area?.uuidString,
              pending["installation"] == .string(target.id.uuidString),
              pending["generation"] == .string(target.generation.uuidString) else { throw ComponentActivationError.changed }
        let receipt: ComponentJSON
        do { receipt = try await client.request("activationReceipt", pending) }
        catch {
            // Definitive missing/obsolete acknowledgements still require a
            // catalog read and a fresh user decision. Never replay a mutation.
            if case ServerError.response(let status, _) = error, [403, 404, 409].contains(status) {
                await client.refresh(force: true)
                if client.revision != nil { clear(pending["requestID"]) }
            }
            throw ComponentActivationError.unknown
        }
        await client.refresh(force: true)
        do { try ComponentActivationReview.validate(receipt, request: pending, client: client, target: target) }
        catch {
            // A subsequent edit can supersede an authenticated receipt. Show
            // the conflict and allow a new preview instead of looping forever.
            if let latest = client.revision, let saved = receipt["revision"]?.intValue, latest > saved,
               let original = pending["revision"]?.intValue, original < Int.max, saved == original + 1,
               client.catalog?["workspaceID"] == pending["workspaceID"],
               ["requestID","workspaceID","area","installation","generation","activationVersion"].allSatisfy({
                   receipt[$0] == pending[$0]
               }) {
                clear(pending["requestID"])
                throw ComponentActivationError.changed
            }
            throw error
        }
        clear(pending["requestID"])
        return receipt
    }
}

/// A confirmation can consume one preview exactly once. Changing a toggle,
/// revision, installation generation or client lease requires another preview.
@MainActor
final class ComponentActivationReview {
    typealias Payload = ComponentClient.Payload
    let fields: Payload
    let plan: ComponentJSON
    let epoch: UUID
    let target: ComponentSetupTarget
    let revision: Int
    private(set) var consumed = false

    private init(fields: Payload, plan: ComponentJSON, epoch: UUID, target: ComponentSetupTarget, revision: Int) {
        self.fields = fields
        self.plan = plan
        self.epoch = epoch
        self.target = target
        self.revision = revision
    }

    static func preview(_ client: ComponentClient, target: ComponentSetupTarget,
                        intent: ComponentJSON) async throws -> ComponentActivationReview {
        let epoch = client.epoch
        let matching = client.installations.filter(target.matches)
        guard client.supportsActivation, !client.busy, client.areaEnabled,
              let workspace = client.catalog?["workspaceID"], let area = client.area,
              let revision = client.revision, revision >= 0, revision < Int.max, matching.count == 1,
              let item = matching.first, let version = item["manifest"]?["version"], version.stringValue?.isEmpty == false,
              intent.objectValue != nil else { throw ComponentActivationError.changed }
        guard client.permitsActivation(item, intent: intent) else { throw ComponentActivationError.upgrade }
        let featureVersion = client.catalog?["featureSwitchVersion"]
        var fields: Payload = [
            "workspaceID": workspace, "area": .string(area.uuidString), "installation": .string(target.id.uuidString),
            "generation": .string(target.generation.uuidString), "version": version, "activationVersion": .number(1),
            "revision": .number(Double(revision)), "intent": intent
        ]
        let plan = try await client.request("activationPreview", fields)
        let keys = ComponentSettingsEntry.list(in: item).map { $0.kind + ":" + $0.definition.fieldID }
        guard epoch == client.epoch, revision == client.revision, client.areaEnabled,
              client.installations.contains(item), let digest = plan["digest"],
              let stamp = digest.stringValue, !stamp.isEmpty, stamp.utf8.count <= 128,
              ["activationVersion","revision","workspaceID","area","installation","generation"].allSatisfy({ fields[$0] == plan[$0] }),
              let entries = plan["entries"]?.arrayValue, entries.map(\.activationKey).sorted() == keys.sorted(),
              Set(keys).count == keys.count,
              entries.allSatisfy({ ["ready","review","needsChoice","disabled","unavailable"].contains($0.text("status")) })
        else { throw ComponentActivationError.changed }
        guard featureVersion == client.catalog?["featureSwitchVersion"],
              client.permitsActivation(item, intent: intent, preview: plan) else { throw ComponentActivationError.upgrade }
        fields["digest"] = digest
        fields["requestID"] = .string(UUID().uuidString)
        return .init(fields: fields, plan: plan, epoch: epoch, target: target, revision: revision)
    }

    func supported(by client: ComponentClient) -> Bool {
        guard let intent = fields["intent"], let item = client.installations.first(where: target.matches) else { return false }
        return client.permitsActivation(item, intent: intent, preview: plan)
    }

    func commit(_ client: ComponentClient, journal: ComponentActivationJournal) async throws -> ComponentJSON {
        guard !consumed, !client.busy, epoch == client.epoch, revision == client.revision,
              client.supportsActivation, client.areaEnabled, client.catalog?["workspaceID"] == fields["workspaceID"],
              client.area?.uuidString == fields["area"]?.stringValue,
              client.installations.filter(target.matches).count == 1 else { throw ComponentActivationError.changed }
        guard supported(by: client) else { throw ComponentActivationError.upgrade }
        consumed = true
        try journal.begin(fields)
        defer { journal.end() }
        let receipt: ComponentJSON
        do { receipt = try await client.change("activate", fields, at: revision) }
        catch {
            if case ServerError.response(let status, _) = error, (400...499).contains(status), status != 408 {
                journal.clear(fields["requestID"])
                throw error
            }
            throw ComponentActivationError.unknown
        }
        try Self.validate(receipt, request: fields, client: client, target: target)
        let saved = receipt.items("bindings")
        for entry in plan.items("entries") where entry.text("status") == "ready" || entry.flag("shouldDisable") {
            guard let result = saved.first(where: { $0.activationKey == entry.activationKey }),
                  entry["binding"] == nil || entry["binding"] == result["id"],
                  let binding = client.bindings.first(where: { $0["id"] == result["id"] }),
                  entry.flag("shouldDisable") == (result.text("change") == "disabled")
            else { throw ComponentActivationError.unverified }
            if entry.text("kind") == "connector", !entry.flag("shouldDisable") {
                guard Set(binding.strings("operations")) == Set(entry.strings("operations")) else {
                    throw ComponentActivationError.unverified
                }
                for resource in entry.items("resources") {
                    let slot = binding["slots"]?[resource.text("key")]
                    let dataset = slot?["dataset"] ?? binding["dataset"]
                    guard let dataset, client.datasets.contains(where: { $0["id"] == dataset && !$0.flag("quarantined") }),
                          resource.flag("create") ? receipt.items("datasets").contains(dataset) : resource["id"] == dataset,
                          slot == nil || Set(slot?.strings("permissions") ?? []) == Set(resource.strings("permissions"))
                    else { throw ComponentActivationError.unverified }
                }
            }
        }
        journal.clear(fields["requestID"])
        return receipt
    }

    static func validate(_ receipt: ComponentJSON, request: Payload, client: ComponentClient,
                         target: ComponentSetupTarget) throws {
        let keys = ["workspaceID","area","installation","generation","requestID","activationVersion"]
        guard keys.allSatisfy({ receipt[$0] != nil && receipt[$0] == request[$0] }),
              let original = request["revision"]?.intValue, original < Int.max,
              let revision = receipt["revision"]?.intValue, revision == original + 1,
              let latest = client.revision, latest >= revision,
              client.catalog?["workspaceID"] == receipt["workspaceID"], client.area?.uuidString == receipt.text("area"),
              client.installations.filter(target.matches).count == 1,
              let item = client.installations.first(where: target.matches), client.isMember(item), client.canUseComponents(for: item),
              let rows = receipt["bindings"]?.arrayValue, Set(rows.map(\.fieldID)).count == rows.count,
              let datasets = receipt["datasets"]?.arrayValue, receipt["pending"]?.arrayValue != nil,
              datasets.allSatisfy({ id in client.datasets.contains { $0["id"] == id && !$0.flag("quarantined") } })
        else { throw ComponentActivationError.unverified }
        for row in rows {
            guard let binding = client.bindings.first(where: { $0["id"] == row["id"] }),
                  binding["installation"] == receipt["installation"], binding.activationKey == row.activationKey,
                  binding["version"] == row["version"], binding.items("projects").isEmpty,
                  binding.flag("enabled") == (row.text("change") != "disabled"),
                  ["created","updated","unchanged","disabled"].contains(row.text("change"))
            else { throw ComponentActivationError.unverified }
            if binding.flag("enabled"), ["view","widget"].contains(row.text("kind")),
               !client.pages(row.text("kind")).contains(binding) { throw ComponentActivationError.unverified }
        }
    }
}
