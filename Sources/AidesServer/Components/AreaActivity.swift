import Foundation
import Vapor

extension ServerState {
    /// Cross-device status only. Another device must explicitly open a pending
    /// review, and can never access its result through this feed.
    func projectedActivity(area: UUID, device: UUID, project: UUID? = nil) throws -> CJ {
        let scope = project.map(CJ.id)
        let pending = try projectedReceipts(area: area, device: device, project: project)["items"]?.list ?? []
        let history = components.receipts.compactMap { id, entry -> CJ? in
            guard entry["project"] == scope, let origin = entry["device"]?.uuid, entry["area"]?.uuid == area,
                  let status = entry["status"]?.text, ["ok", "failed", "denied", "cancelled"].contains(status),
                  let pageID = entry["page"]?.uuid, let page = try? activeBinding(pageID),
                  page.area == area, page.projects.isEmpty || project.map(page.projects.contains) == true, page.generation == entry["pageGeneration"]?.uuid,
                  page.version == entry["pageVersion"]?.intValue,
                  let connector = try? pageConnector(page), connector.id == entry["binding"]?.uuid,
                  connector.generation == entry["generation"]?.uuid, connector.version == entry["version"]?.intValue,
                  let operation = entry["operation"], let time = entry["timestamp"]?.intValue else { return nil }
            var item: [String:CJ] = ["id": .id(id), "status": .string(status), "operation": operation,
                            "binding": .id(pageID), "area": .id(area), "version": .int(page.version),
                            "appleFailure": entry["appleFailure"] ?? .null,
                            "originDevice": .id(origin), "approver": entry["approver"] ?? .null,
                            "executionDevice": entry["executionDevice"] ?? .null,
                            "cancelledBy": entry["cancelledBy"] ?? .null, "timestamp": .int(time)]
            item["project"] = scope
            return .object(item)
        }.sorted { lhs, rhs in
            let left = lhs["timestamp"]?.intValue ?? 0, right = rhs["timestamp"]?.intValue ?? 0
            // A sibling decision can reorder the receipt dictionary. Break ties
            // before limiting the feed so the same records stay visible.
            if left != right { return left > right }
            return (lhs["id"]?.text ?? "") < (rhs["id"]?.text ?? "")
        }
        let rules = components.rules.values.compactMap { raw -> CJ? in
            guard project == nil, let rule = try? automation(raw), rule.area == area,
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
