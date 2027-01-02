#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Service tests start with an empty dashboard, sometimes with multiple
/// accounts bound to the same widget. Only place the explicitly selected one.
func placeFirstBoundWidget(_ widget: ComponentBinding, on service: AidesService, as device: UUID) async throws {
    let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
    let query = CJ.object(["action": .string("catalog"), "area": .id(widget.area),
                           "hostCapabilities": HostCapability.advertisement])
    let catalog = try await gateway.manage(query, device: device, service: service)
    let grid = try #require(catalog["widgetGrid"])
    let rows = try #require(grid["items"]?.arrayValue)
    try #require(rows.allSatisfy { $0["hidden"] == .bool(true) })
    let selected = try #require(rows.first { $0["binding"] == .id(widget.id) })
    try #require(selected["version"] == .int(widget.version) && selected["placeholder"] == .bool(false))
    let items = try rows.map { row -> CJ in
        var fields = try #require(row.objectValue)
        fields["name"] = nil
        fields["order"] = nil
        fields["placeholder"] = nil
        if row["binding"] == .id(widget.id) {
            fields["hidden"] = .bool(false)
            fields["row"] = .int(0)
            fields["column"] = .int(0)
        }
        return .object(fields)
    }
    let request = CJ.object([
        "action": .string("widgetLayout"), "requestID": .id(UUID()), "layoutVersion": .int(3),
        "workspaceID": try #require(catalog["workspaceID"]), "area": .id(widget.area),
        "revision": try #require(catalog["revision"]), "widgetRevision": try #require(catalog["widgetRevision"]),
        "areaRevision": try #require(grid["areaRevision"]), "columns": .int(4), "items": .array(items)
    ])
    let receipt = try await gateway.manage(request, device: device, service: service)
    let updated = try await gateway.manage(query, device: device, service: service)
    #expect(updated["revision"] == catalog["revision"])
    #expect(updated["widgetGrid"]?["areaRevision"] == receipt["areaRevision"])
    let placed = try #require(updated["widgetGrid"]?["items"]?.arrayValue)
    #expect(placed.count == rows.count)
    #expect(placed.filter { $0["hidden"] == .bool(false) }.map { $0["binding"] } == [.id(widget.id)])
}
#endif
