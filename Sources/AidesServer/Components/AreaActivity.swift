import Foundation
import Vapor

extension ServerState {
    /// An Area feed never includes raw request bodies, results, or other devices'
    /// automation runs. Pending items stay on the original approval path.
    func projectedActivity(area: UUID, device: UUID) throws -> CJ {
        let pending = try projectedReceipts(area: area, device: device)["items"]?.list ?? []
        let history = components.receipts.compactMap { id, entry -> CJ? in
            guard entry["device"]?.uuid == device, entry["area"]?.uuid == area,
                  let status = entry["status"]?.text, ["ok", "failed", "denied"].contains(status),
                  let pageID = entry["page"]?.uuid, let page = try? activeBinding(pageID),
                  page.area == area, page.projects.isEmpty, page.generation == entry["pageGeneration"]?.uuid,
                  page.version == entry["pageVersion"]?.intValue,
                  let connector = try? pageConnector(page), connector.id == entry["binding"]?.uuid,
                  connector.generation == entry["generation"]?.uuid, connector.version == entry["version"]?.intValue,
                  let operation = entry["operation"], let time = entry["timestamp"]?.intValue else { return nil }
            return .object(["id": .id(id), "status": .string(status), "operation": operation,
                            "binding": .id(pageID), "area": .id(area), "version": .int(page.version),
                            "timestamp": .int(time)])
        }.sorted { ($0["timestamp"]?.intValue ?? 0) > ($1["timestamp"]?.intValue ?? 0) }
        let rules = components.rules.values.compactMap { raw -> CJ? in
            guard let rule = try? automation(raw), rule.device == device, rule.area == area,
                  let binding = try? activeBinding(rule.binding), binding.kind == .connector,
                  binding.area == area, binding.projects.isEmpty, binding.version == rule.bindingVersion,
                  let status = automationProjection(raw)?["status"] else { return nil }
            return .object(["id": .id(rule.id), "name": .string(rule.name), "status": status,
                            "binding": .id(binding.id), "version": .int(binding.version), "area": .id(area),
                            "operation": .string(rule.operation)])
        }
        return .object(["items": .array(pending), "recent": .array(Array(history.prefix(100))), "rules": .array(rules)])
    }
}
