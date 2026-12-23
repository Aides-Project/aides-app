import Foundation

/// Apple v1 is a closed set of (profile, operation) pairs. Neither a manifest
/// nor a paired client can select an implementation via an input parameter.
package struct AppleRoute: Sendable, Hashable {
    static let minimumParts = [0, 8, 1]
    package static let minimum = minimumParts.map(String.init).joined(separator: ".")

    package let profile: String
    package let operation: String
    package let action: String
    package let effects: Set<String>
    package let callers: Set<String>

    package var requiresApproval: Bool { !effects.isSubset(of: ["read", "outbound"]) }

    private init(profile: String, operation: String, action: String, effects: Set<String>, callers: Set<String>) {
        self.profile = profile
        self.operation = operation
        self.action = action
        self.effects = effects
        self.callers = callers
    }

    // Checked against the SDK's v1 route table by AppleRouteTests.
    package static let all: [Self] = {
        var routes = [Self]()
        func add(_ profile: String, _ operations: [String], _ action: String,
                 _ effects: Set<String>, _ callers: Set<String>) {
            routes += operations.map {
                Self(profile: profile, operation: $0, action: action, effects: effects, callers: callers)
            }
        }
        add("apple.calendar", ["list", "get"], "read", ["read"], ["view", "agent"])
        add("apple.calendar", ["create"], "create", ["create", "outbound"], ["view", "agent"])
        add("apple.calendar", ["update"], "update", ["update", "outbound"], ["view", "agent"])
        add("apple.calendar", ["delete"], "delete", ["delete", "outbound"], ["view", "agent"])
        add("apple.reminders", ["list", "get"], "read", ["read"], ["view", "agent"])
        add("apple.reminders", ["create"], "create", ["create", "outbound"], ["view", "agent"])
        add("apple.reminders", ["update", "complete", "reopen"], "update", ["update", "outbound"], ["view", "agent"])
        add("apple.reminders", ["delete"], "delete", ["delete", "outbound"], ["view", "agent"])
        add("apple.contacts", ["search", "get", "duplicates"], "read", ["read"], ["view", "agent"])
        add("apple.contacts", ["create"], "create", ["create", "outbound"], ["view", "agent"])
        add("apple.contacts", ["update"], "update", ["update", "outbound"], ["view", "agent"])
        add("apple.notes", ["list", "search", "get"], "read", ["read"], ["view", "agent"])
        add("apple.notes", ["create"], "create", ["create", "outbound"], ["view", "agent"])
        add("apple.notes", ["update", "append"], "update", ["update", "outbound"], ["view", "agent"])
        add("apple.notes", ["open"], "execute", ["read", "execute"], ["view"])
        add("apple.dictionary", ["lookup"], "read", ["read"], ["view", "agent"])
        add("apple.translation", ["availability", "translate"], "read", ["read"], ["view", "agent"])
        add("apple.translation", ["download"], "execute", ["execute", "outbound"], ["view"])
        add("apple.weather", ["forecast"], "read", ["read", "outbound"], ["view", "widget"])
        add("apple.pages", ["templates", "inspect"], "read", ["read", "execute"], ["view", "agent"])
        add("apple.pages", ["create"], "create", ["create", "execute"], ["view", "agent"])
        add("apple.pages", ["open"], "execute", ["read", "execute"], ["view"])
        add("apple.pages", ["savecopy", "export"], "create", ["read", "create", "execute"], ["view", "agent"])
        add("apple.pages", ["replace", "paragraph", "style", "table", "image", "page", "section"], "update", ["read", "update", "execute"], ["view", "agent"])
        add("apple.numbers", ["templates", "inspect"], "read", ["read", "execute"], ["view", "agent"])
        add("apple.numbers", ["create"], "create", ["create", "execute"], ["view", "agent"])
        add("apple.numbers", ["open"], "execute", ["read", "execute"], ["view"])
        add("apple.numbers", ["savecopy", "export"], "create", ["read", "create", "execute"], ["view", "agent"])
        add("apple.numbers", ["sheet", "table", "cells", "formula", "rows", "columns", "sort", "format"], "update", ["read", "update", "execute"], ["view", "agent"])
        add("apple.keynote", ["templates", "inspect"], "read", ["read", "execute"], ["view", "agent"])
        add("apple.keynote", ["create"], "create", ["create", "execute"], ["view", "agent"])
        add("apple.keynote", ["open"], "execute", ["read", "execute"], ["view"])
        add("apple.keynote", ["savecopy", "export"], "create", ["read", "create", "execute"], ["view", "agent"])
        add("apple.keynote", ["addslide", "duplicate", "reorder", "layout", "text", "image", "table", "chart", "notes"], "update", ["read", "update", "execute"], ["view", "agent"])
        add("apple.keynote", ["present", "next", "previous", "stop"], "execute", ["read", "execute"], ["view"])
        add("apple.shortcuts", ["inspect"], "read", ["read"], ["view"])
        add("apple.shortcuts", ["run"], "execute", ["execute", "outbound"], ["view"])
        add("apple.photos", ["pick"], "execute", ["read", "execute"], ["view"])
        add("apple.photos", ["list", "get"], "read", ["read"], ["view"])
        add("apple.photos", ["import", "createalbum"], "create", ["create", "outbound"], ["view"])
        add("apple.photos", ["addtoalbum", "removefromalbum"], "update", ["update", "outbound"], ["view"])
        add("apple.photos", ["export"], "create", ["read", "create"], ["view"])
        add("apple.maps", ["search", "geocode", "route"], "read", ["read", "outbound"], ["view", "agent"])
        add("apple.maps", ["locate"], "execute", ["read", "execute"], ["view"])
        add("apple.maps", ["open"], "execute", ["execute", "outbound"], ["view"])
        add("apple.music", ["search", "list", "get"], "read", ["read", "outbound"], ["view"])
        add("apple.music", ["open"], "execute", ["execute", "outbound"], ["view"])
        add("apple.music", ["createplaylist"], "create", ["create", "outbound"], ["view"])
        add("apple.music", ["append"], "update", ["update", "outbound"], ["view"])
        add("apple.files", ["reveal", "open", "preview", "grapher", "download"], "execute", ["read", "execute"], ["view"])
        add("apple.files", ["browse", "details", "read"], "read", ["read"], ["view"])
        add("apple.files", ["create"], "create", ["create"], ["view"])
        return routes
    }()

    private static let index = Dictionary(grouping: all, by: \.profile).mapValues { routes in
        Dictionary(uniqueKeysWithValues: routes.map { ($0.operation, $0) })
    }

    package static func resolve(profile: String, operation: String) -> Self? {
        index[profile]?[operation]
    }

    /// Check the complete descriptor again at dispatch. Match the *whole*
    /// declared caller set even if today's caller alone would be permitted.
    package static func resolve(_ op: ComponentJSON, caller: String) -> Self? {
        guard let e = op["execution"], e.objectValue?.count == 5,
              e["adapter"] == .string("host"), e["capability"] == .string("apple"),
              e["version"]?.intValue == 1, e["profile"]?.objectValue?.count == 1,
              let profile = e["profile"]?["id"]?.stringValue, let operation = op["id"]?.stringValue,
              let route = resolve(profile: profile, operation: operation), e["action"] == .string(route.action),
              let effects = uniqueStrings(op["effects"]), effects == route.effects,
              let declared = uniqueStrings(op["availability"]), declared.isSubset(of: route.callers),
              declared.contains(caller), op["resources"] == .array([.string("apple")]),
              op["connection"] == nil, op["verification"] == nil, op["output"]?["type"] == .string("object"),
              let schema = op["input"], schema["type"] == .string("object"), acceptsSchema(schema, depth: 0)
        else { return nil }
        // The native panel alone supplies attribution and unmodified alerts.
        // The selected location and units are part of the device grant.
        if route.profile == "apple.weather" {
            guard schema["properties"] == nil || schema["properties"] == .object([:]),
                  schema["required"] == nil || schema["required"] == .array([]),
                  schema["default"] == nil || schema["default"] == .object([:]),
                  schema["enum"] == nil else { return nil }
        }
        return route
    }

    /// Only native WeatherKit surfaces can attach the mark, legal link and
    /// unmodified alerts. Page layouts may explain the binding, never access
    /// forecast values directly, initiate a second action or schedule polling.
    package static func acceptsWeatherPage(_ page: ComponentJSON) -> Bool {
        guard let sources = page["dataSources"]?.arrayValue, sources.count == 1,
              sources[0]["id"] == .string("forecast"), sources[0]["operation"] == .string("forecast"),
              sources[0]["input"] == .object([:]), page["refresh"] == nil,
              page["actions"] == nil || page["actions"] == .array([]) else { return false }
        func staticLayout(_ value: ComponentJSON?, depth: Int) -> Bool {
            guard depth <= 8, let nodes = value?.arrayValue else { return false }
            return nodes.allSatisfy { node in
                node.objectValue != nil && node["source"] == nil && node["action"] == nil &&
                node["createAction"] == nil && (node["children"] == nil || staticLayout(node["children"], depth: depth + 1))
            }
        }
        return staticLayout(page["layout"], depth: 0)
    }

    private static func uniqueStrings(_ value: ComponentJSON?) -> Set<String>? {
        guard let array = value?.arrayValue else { return nil }
        let values = Set(array.compactMap(\.stringValue))
        return values.count == array.count ? values : nil
    }

    private static let reserved: Set<String> = [
        "action", "operation", "profile", "capability", "device", "targetdevice", "deviceid", "targetdeviceid",
        "path", "url", "script", "command", "payload", "arguments", "bookmark", "credential", "token", "endpoint",
        "account", "workspace", "binding", "installation", "effects", "caller", "approval"
    ]

    private static func permits(_ key: String, depth: Int) -> Bool {
        let name = key.lowercased()
        if name == "resource" { return depth == 0 && key == "resource" }
        return !reserved.contains(name)
    }

    /// In addition to the package schema rules, require closed input objects at
    /// every depth. An untyped container could hide a second dispatch request.
    private static func acceptsSchema(_ schema: ComponentJSON, depth: Int, resource: Bool = false) -> Bool {
        guard depth <= 8, let type = schema["type"]?.stringValue else { return false }
        if resource && type != "string" { return false }
        if let value = schema["default"], !acceptsValue(value, depth: depth, resource: resource) { return false }
        if let values = schema["enum"] {
            guard let choices = values.arrayValue,
                  choices.allSatisfy({ acceptsValue($0, depth: depth, resource: resource) }) else { return false }
        }
        switch type {
        case "object":
            guard schema["additionalProperties"] == .bool(false) else { return false }
            guard let properties = schema["properties"] else { return true }
            guard let fields = properties.objectValue else { return false }
            return fields.allSatisfy { key, field in
                permits(key, depth: depth) && acceptsSchema(field, depth: depth + 1, resource: key == "resource")
            }
        case "array":
            guard let item = schema["items"] else { return false }
            return acceptsSchema(item, depth: depth + 1)
        case "string", "number", "integer", "boolean", "null": return true
        default: return false
        }
    }

    /// The gateway also checks ComponentSchema, the binding and the device
    /// lease. Each adapter checks its own operation-specific field types,
    /// object identity and current OS permission before accessing the service.
    package func accepts(input: ComponentJSON) -> Bool {
        if profile == "apple.weather" { return input == .object([:]) }
        return input.objectValue != nil && Self.acceptsValue(input, depth: 0)
    }

    private static func acceptsValue(_ value: ComponentJSON, depth: Int, resource: Bool = false) -> Bool {
        guard depth <= 8 else { return false }
        if resource { return value == .string("apple") }
        switch value {
        case .object(let fields):
            return fields.count <= 128 && fields.allSatisfy { key, child in
                permits(key, depth: depth) && acceptsValue(child, depth: depth + 1, resource: key == "resource")
            }
        case .array(let items):
            return items.count <= 10_000 && items.allSatisfy { acceptsValue($0, depth: depth + 1) }
        case .number(let n): return n.isFinite
        case .string, .bool, .null: return true
        }
    }
}
