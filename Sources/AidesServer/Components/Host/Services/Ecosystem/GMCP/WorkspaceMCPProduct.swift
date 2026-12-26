import AidesCore
import Foundation

/// Reviewed subset of https://developers.google.com/workspace/guides/mcp-server-tools.
/// Elicitation-free routes never switch to /mcp/v1, even for a single call.
/// A tool being present here does not grant access. The host must also have an
/// active OAuth review and a pin for the entire tool descriptor.
enum WorkspaceMCPProduct: String, CaseIterable, Sendable {
    case calendar, tasks, docs, sheets, slides

    var host: String { rawValue + "mcp.googleapis.com" }
    var origin: String { "https://" + host }
    var url: String { origin + "/mcp/v1self" }
    var human: String { "google" + rawValue }
    var agent: String { human + "agent" }

    struct Tool: Sendable {
        let action: String
        let scopes: Set<String>
        init(_ action: String, _ scopes: Set<String>) {
            self.action = action
            self.scopes = scopes
        }
    }

    var tools: [String:Tool] {
        let read = Tool("read", ["read"])
        let create = Tool("create", ["read","write"])
        let update = Tool("update", ["read","write"])
        let inspect = Tool("read", ["file"])
        let edit = Tool("update", ["file"])
        switch self {
        case .calendar:
            return ["get_event":read, "list_events":read, "search_events":read,
                    "list_calendars":Tool("read", ["calendars"]), "suggest_time":Tool("read", ["busy"]),
                    "create_event":create, "respond_to_event":update, "update_event":update]
        case .tasks:
            return ["get_task":read, "list_task_lists":read, "list_tasks":read,
                    "create_task":create, "create_task_list":create, "update_task":update,
                    "update_task_list":update, "complete_task":update, "uncomplete_task":update, "move_task":update]
        case .docs:
            return ["read_doc":inspect, "update_doc":edit]
        case .sheets:
            return ["get_spreadsheet":inspect, "get_values":inspect, "append_values":edit,
                    "update_values":edit, "update_formulas":edit, "insert_dimension":edit,
                    "update_spreadsheet":edit]
        case .slides:
            return ["read_presentation":inspect, "read_slide_page":inspect,
                    "read_slide_page_thumbnail":inspect, "update_presentation":edit]
        }
    }

    func authorize(tool name: String, on route: ServiceRoute) throws -> Tool {
        guard let tool = tools[name], agent == route.profile, origin == route.origin,
              case .specialized = route.endpoint, route.methods == ["oauth"], route.callers == ["agent"],
              route.requiresResource, route.uses == [.display,.localModel],
              route.scopes.isSuperset(of:tool.scopes), ["read","create","update"].contains(route.action),
              tool.action == "read" || tool.action == route.action else { throw ComponentAdapterError.denied }
        return tool
    }

    /// Only independent human operations and explicitly authorized calendar
    /// refresh may use the REST account. Never expose an agent grant there.
    static func permitsCredential(entry: String, profile: String?, caller: String, capability: String,
                                  localModel: Bool?, specialized: Bool) -> Bool {
        if let product = allCases.first(where:{ $0.agent == entry }) {
            return profile == product.agent && specialized && capability == "service" &&
                caller == "agent" && localModel == true
        }
        guard let product = allCases.first(where:{ $0.human == entry }) else { return !specialized }
        guard profile == product.human, !specialized, localModel == nil else { return false }
        return (capability == "service" && ["view","widget"].contains(caller)) ||
            (product == .calendar && capability == "sync" && caller == "automation")
    }
}

extension WorkspaceMCPClient {
    static func excludesGenericTransport(host: String) -> Bool {
        reserves(host:host) || ["tasks.googleapis.com","calendar.googleapis.com","docs.googleapis.com",
            "sheets.googleapis.com","slides.googleapis.com","www.googleapis.com"].contains(host)
    }

    static func reserves(host: String) -> Bool {
        host == "gmailmcp.googleapis.com" || host == "drivemcp.googleapis.com" ||
            WorkspaceMCPProduct.allCases.contains { $0.host == host }
    }
}
