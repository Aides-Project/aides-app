import AidesCore
import Foundation

struct HomeRuleSource {
    let id: UUID
    let binding: ComponentBinding
    let version: Int
    fileprivate let searchableName: String?
    let connection: UUID?

    var name: String? {
        guard let line = searchableName else { return nil }
        return line.count <= 48 ? line : String(line.prefix(47)) + "…"
    }

    /// Rule names are management labels visible in the paired account
    /// directory. Classify before shortening. Never use a label as evidence,
    /// as a link to a different source or as part of a model request.
    private static func label(_ text: String?) -> String? {
        guard let text, text.utf8.count <= 512, ModelContent.classify(text) == .ordinary,
              text.range(of: #"[\p{C}@/\\]"#, options: .regularExpression) == nil else { return nil }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : line
    }

    init?(_ id: UUID, raw: CJ, in state: ServerState, now: Date) {
        guard raw["id"]?.uuid == id, raw["workspace"]?.uuid == state.workspaceID,
              let version = raw["version"]?.intValue, let device = raw["device"]?.uuid,
              (try? state.requirePairedDevice(device)) != nil,
              let key = raw["binding"]?.uuid, state.bindingInTime(key, now: now),
              let binding = state.bindings?.first(where: { $0.id == key && $0.enabled }),
              binding.kind == .connector, binding.projects.isEmpty,
              binding.area == raw["area"]?.uuid, binding.version == raw["bindingVersion"]?.intValue,
              (try? state.requireMember(binding.component, in: binding.area)) != nil,
              let settings = state.components.settings[key], let operation = raw["operation"]?.stringValue,
              settings["operations"]?.strings.contains(operation) == true,
              let descriptor = state.installed?[binding.component]?.definition(binding)?["operations"]?.list.first(where: {
                  $0["id"] == .string(operation) && $0["availability"]?.strings.contains("automation") == true
              }) else { return nil }
        if let actor = raw["approvedBy"]?.uuid, (try? state.requirePairedDevice(actor)) == nil { return nil }
        if let executor = raw["executor"]?.uuid {
            guard state.devices?.host == executor, (try? state.requirePairedDevice(executor)) != nil,
                  state.devices?.profiles.contains(where: { $0.id == executor && $0.verifiedHost == true }) == true
            else { return nil }
        }
        self.id = id
        self.binding = binding
        self.version = version
        self.searchableName = Self.label(raw["name"]?.stringValue)
        // Mixed connectors can also have independent local operations.
        self.connection = descriptor["connection"] == nil ? nil : settings["connection"]?.uuid
    }

    var pin: String {
        "\(id)/\(version)/\(binding.id)/\(binding.version)/\(binding.generation?.uuidString ?? "")/\(searchableName ?? "")"
    }
}

/// A transient, per-question result. The UI can explain a match outside its
/// six examples without putting the list into Home storage or model evidence.
struct HomeConnectionMatch: Sendable {
    let count: Int
    let name: String?
    let crossArea: Bool
}

extension ServerState {
    /// Only a configured grant expiry can wake an otherwise idle workspace.
    /// OAuth refresh timing, retry dates and estimated account dates are not
    /// evidence of a problem and belong to their original owners.
    func nextHomeFactCheck(after now: Date) -> Date? {
        var next: Date?
        func consider(_ seconds: Int?) {
            guard let seconds else { return }
            let date = Date(timeIntervalSince1970: Double(seconds))
            if date > now, date < (next ?? .distantFuture) { next = date }
        }
        for raw in components.rules.values {
            guard raw["enabled"] == .bool(true) || raw["status"] == .string("interrupted"),
                  raw["trigger"] != .string("record"),
                  let id = raw["binding"]?.uuid, let settings = components.settings[id] else { continue }
            consider(settings["expires"]?.intValue)
            if let connection = settings["connection"]?.uuid,
               let expiry = components.connections[connection]?["expiresAt"]?.intValue,
               accountState(connection) == .active { consider(expiry) }
        }
        return next
    }

    func homeAutomationFacts(now: Date) -> [HomeCandidate] {
        var result: [HomeCandidate] = []
        visitHomeAutomations(now: now) { item, _, _ in result.append(item) }
        return result
    }

    /// Rebuild only the requested groups, in a single pass over the rules.
    /// A stale item cannot authorize a name, even if its six examples are
    /// unchanged. Each predicate sees exactly one complete, approved label.
    func homeConnectionMatches(_ items: [HomeAgentItem], for device: UUID, now: Date,
                               matching: (String) -> Bool) -> [String: HomeConnectionMatch] {
        guard let workspaceID, let ledger = homeAgent, ledger.workspace == workspaceID,
              ledger.active(now), !ledger.settings.muted.contains(.connection),
              (try? requirePairedDevice(device)) != nil else { return [:] }
        var requested = [UUID: HomeAgentItem]()
        for item in items where item.kind == .connection {
            if let connection = item.connectionID { requested[connection] = item }
        }
        guard !requested.isEmpty else { return [:] }

        var results = [String: HomeConnectionMatch]()
        visitHomeAutomations(now: now, connections: Set(requested.keys)) { source, rules, crossArea in
            guard let key = source.connectionID, let item = requested[key],
                  item.id == Host.digest(workspaceID.uuidString + "/" + source.id),
                  item.version == Host.digest(item.id + "/" + source.version) else { return }
            var current = source
            current.version = item.version
            guard ledger.visible(current, now: now) else { return }
            var count = 0
            var name: String?
            for rule in rules {
                guard let label = rule.searchableName, matching(label) else { continue }
                count += 1
                if name == nil { name = HomeOverviewTask.label(rule.name) }
            }
            results[item.version] = HomeConnectionMatch(count: count, name: name, crossArea: crossArea)
        }
        return results
    }

    private func visitHomeAutomations(now: Date, connections: Set<UUID>? = nil,
                                      _ visit: (HomeCandidate, [HomeRuleSource], Bool) -> Void) {
        var grouped: [UUID: [HomeRuleSource]] = [:]
        for (id, raw) in components.rules {
            guard raw["trigger"] != .string("record"), raw["current"] == nil,
                  let status = raw["status"]?.stringValue else { continue }
            if status == "interrupted" || (status == "failed" && raw["network"] != .bool(true)) {
                if connections == nil, let item = homeFailedAutomation(id, raw: raw, now: now) {
                    visit(item, [], false)
                }
                continue
            }
            // Most rules are healthy. Check the committed link state and
            // deadline before resolving any descriptor or reading its label.
            guard raw["enabled"] == .bool(true), ["ready", "completed", "queued", "failed"].contains(status),
                  let budget = raw["budget"]?.intValue, let spent = raw["spent"]?.intValue, spent < budget,
                  let binding = raw["binding"]?.uuid, let key = components.settings[binding]?["connection"]?.uuid,
                  connections?.contains(key) != false,
                  let link = accounts.links[key], !link.paused, link.cleanup == nil,
                  let row = components.connections[key], row["id"]?.uuid == key, row["workspace"]?.uuid == workspaceID
            else { continue }
            let expired = row["expiresAt"]?.intValue.map { Double($0) <= now.timeIntervalSince1970 } ?? false
            guard link.status == .reauthorizationRequired || (link.status == .active && expired),
                  let identity = accounts.identities[link.account], identity.id == link.account, !identity.paused,
                  trustsCredential(row), let source = HomeRuleSource(id, raw: raw, in: self, now: now),
                  source.connection == key, row["entry"]?.text == source.binding.entry,
                  row["installation"]?.text == source.binding.component else { continue }
            grouped[key, default: []].append(source)
        }
        for (connection, sources) in grouped {
            guard let link = accounts.links[connection] else { continue }
            let ordered = sources.sorted { $0.id < $1.id }
            let areas = Set(ordered.map(\.binding.area)).count
            let evidence = areas > 1 ? [
                "One connection requires reauthorization.",
                "\(ordered.count) configured automations depend on this connection across \(areas) areas."
            ] : []
            let pins = [link.generation.uuidString] + ordered.map(\.pin)
            guard let version = try? TaskBasis.fingerprint(pins) else { continue }
            let item = HomeCandidate(id: "connection/\(connection)", version: version, kind: .connection,
                                     connectionID: connection, count: ordered.count, evidence: evidence,
                                     sourceNames: Array(ordered.lazy.compactMap(\.name).prefix(6)))
            visit(item, ordered, areas > 1)
        }
    }

    /// Interrupted operations have no verified outcome. Never announce that
    /// they failed or suggest a retry, and never surface a normal backoff.
    private func homeFailedAutomation(_ id: UUID, raw: CJ, now: Date) -> HomeCandidate? {
        guard let source = HomeRuleSource(id, raw: raw, in: self, now: now),
              let rule = try? automation(raw), rule.current == nil, rule.pending.isEmpty,
              let event = rule.events.last(where: { $0.started != nil }),
              (rule.status == .interrupted && !rule.enabled) ||
              (rule.status == .failed && rule.enabled && rule.trigger != .schedule &&
               rule.retryAfter == nil && event.outcome == .failed),
              let binding = try? activeBinding(rule.binding),
              let lock = try? automationLock(binding: binding, operation: rule.operation, input: rule.input,
                  device: rule.device, model: rule.model, executor: rule.executor, recipient: rule.recipient),
              lock == rule.lock else { return nil }
        return HomeCandidate(id: "automation/\(id)/\(event.id)", version: "\(source.version)/\(rule.status.rawValue)",
                             kind: .automation, areaID: rule.area)
    }
}
