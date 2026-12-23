import AidesCore
import Foundation

/// Static compatibility checks only. A well-formed descriptor is not a grant.
enum ComponentExecutionContract {
    private static let fields = [
        "host":"capability action version profile",
        "http":"method url query body select resultKey ifMatch resourceFields pagination bind fixed map errors refresh retries",
        "javascript":"script reads proposes", "cli":"program arguments",
        "mcp":"program url tool schemaDigest arguments",
        "browser":"url action body", "files":"action name", "storage":"action collection field slot"
    ]

    static func allowsProgram(_ program: String, arguments: [String]) -> Bool {
        switch (program, arguments) {
        case ("/bin/pwd", []), ("/bin/pwd", ["-P"]), ("/bin/ls", ["-1"]): true
        default: false
        }
    }

    static func validate(_ operation: CJ, in connector: CJ, path: String, minimum: String = "0.5.0") throws {
        let at = path + "/execution"
        func require(_ condition: Bool, _ field: String) throws {
            guard condition else { throw StorageError("operation: " + field) }
        }
        func names(_ value: CJ?, _ field: String) throws -> [String] {
            guard let raw = value?.arrayValue, let names = value?.strings, names.count == raw.count,
                  names.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty })
            else { throw StorageError("array: " + field) }
            return names
        }
        guard let e = operation["execution"], let adapter = e["adapter"]?.stringValue,
              let allowed = fields[adapter] else { throw StorageError("adapter: " + at + "/adapter") }
        func string(_ key: String) throws -> String {
            guard let text = e[key]?.stringValue, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
            else { throw StorageError("string: " + at + "/" + key) }
            return text
        }
        try e.fields("adapter " + allowed, at)
        let effects = try Set(names(operation["effects"],path + "/effects"))
        let origins = try names(operation["availability"],path + "/availability")
        try require(operation["input"]?["type"] == .string("object") && !effects.isEmpty && !origins.isEmpty, path)
        for key in ["aliases", "keywords", "examples"] where operation[key] != nil {
            let values = try names(operation[key], path + "/" + key)
            try require(values.count <= 32 && values.allSatisfy { $0.utf8.count <= 512 }, path + "/" + key)
        }
        if let connection = operation["connection"] {
            try require(connector["connections"]?.list.contains(where:{ $0["id"] == connection }) == true, path + "/connection")
        }
        if let resources = operation["resources"] {
            for ref in try names(resources,path + "/resources") {
                try require(connector["resources"]?.list.contains(where:{ $0["id"] == .string(ref) }) == true, path + "/resources")
            }
        }
        for key in ["query","body","reads","arguments"] where e[key] != nil { _ = try names(e[key], at + "/" + key) }
        if adapter == "http" || adapter == "browser" || (adapter == "mcp" && e["url"] != nil) {
            let url = try string("url")
            try require(url.wholeMatch(of: #/https://[a-z0-9][a-z0-9.-]*\.[a-z]{2,}/[A-Za-z0-9_.~/{}-]*/#) != nil &&
                        effects.contains("outbound"), at + "/url")
        }
        switch adapter {
        case "host":
            try HostContract.validate(operation, minimum:minimum, path:path)
            if e["capability"] == .string("apple") {
                // A binding has a single device-owned source grant. Different
                // profiles require separate connectors and explicit selection.
                let slots = connector["resources"]?.list.filter { $0["id"] == .string("apple") }
                try require(slots == [.object(["id": .string("apple"), "type": .string("resource")])],
                            path + "/resources")
                let operations = connector["operations"]?.list ?? []
                if e["profile"]?["id"] == .string("apple.weather") {
                    try require(operations.count == 1, at + "/profile")
                }
                try require(operations.allSatisfy { sibling in
                    let execution = sibling["execution"]
                    return execution?["capability"] != .string("apple") || execution?["profile"] == e["profile"]
                }, at + "/profile")
            }
        case "http":
            if let check = operation["verification"] { try ComponentDelivery.checkDescriptor(check) }
            let method = e["method"]?.text ?? ""
            try require(["GET","POST","PUT","PATCH","DELETE"].contains(method),at + "/method")
            switch method {
            case "GET": try require(effects.contains("read") && e["body"]?.list.isEmpty != false,path + "/effects")
            case "PATCH","PUT": try require(effects.contains("update"), path + "/effects")
            case "DELETE": try require(effects.contains("delete"),path + "/effects")
            default: try require(!effects.isDisjoint(with:["create","update"]),path + "/effects")
            }
        case "javascript":
            if let target = e["proposes"] {
                guard operation["effects"]?.strings == ["read"], origins.contains("agent"),
                      let operation = connector["operations"]?.list.first(where: { $0["id"] == target }),
                      operation["availability"]?.strings.contains("agent") == true,
                      let action = operation["execution"], let effects = operation["effects"]?.strings,
                      !Set(effects).isDisjoint(with: ["create", "update", "delete"]),
                      (action["adapter"] == .string("storage") && ["commit","delete"].contains(action["action"]?.text)) ||
                      (action["adapter"] == .string("http") && action["method"] != .string("GET") &&
                       (operation["verification"]?["id"] != nil || operation["verification"]?["equals"] != nil))
                else { throw StorageError("operation: " + at + "/proposes") }
            }
            for name in e["reads"]?.strings ?? [] {
                guard let child = connector["operations"]?.list.first(where:{ $0["id"] == .string(name) }),
                      child["execution"]?["adapter"] != .string("javascript"),
                      child["availability"]?.strings.contains("script") == true,
                      child["effects"]?.strings.allSatisfy({ ["read","outbound"].contains($0) }) == true
                else { throw StorageError("operation: " + at + "/reads") }
            }
        case "cli":
            try require(effects.isSuperset(of:["read","execute"]),path + "/effects")
            let program = try string("program")
            try require(allowsProgram(program, arguments:e["arguments"]?.strings ?? []), at + "/program")
        case "storage":
            let action = e["action"]?.text ?? ""
            try require(["documents","list","summary","get","commit","delete"].contains(action), at + "/action")
            if action != "documents" { _ = try string("collection") }
            let slots = action == "documents"
                ? connector["resources"]?.list.filter { $0["type"] == .string("documents") } ?? []
                : connector["datasets"]?.list ?? []
            if e["slot"] != nil {
                let slot = try string("slot")
                guard let target = slots.first(where: { $0["id"] == .string(slot) }),
                      action == "documents" || target["collections"]?.list.contains(where:{ $0["id"] == e["collection"] }) == true
                else { throw StorageError("operation: " + at + "/slot") }
            } else if slots.count > 1 { throw StorageError("operation: " + at + "/slot") }
            if action == "summary" { _ = try string("field") }
            switch action {
            case "commit": try require(!effects.isDisjoint(with:["create","update"]), path + "/effects")
            case "delete": try require(effects.contains("delete"),path + "/effects")
            default: try require(effects.contains("read"),path + "/effects")
            }
        case "browser":
            try require(["navigate","submit"].contains(e["action"]?.text ?? ""), at + "/action")
            try require(e["action"] == .string("navigate") ? effects.contains("read") :
                        !effects.isDisjoint(with:["create","update"]),path + "/effects")
        case "files":
            let name = try string("name")
            try require(e["action"] == .string("read") && effects.contains("read") && !name.contains("/") && !name.hasPrefix("."), at)
        case "mcp":
            _ = try string("tool")
            let digest = try string("schemaDigest")
            if e["program"] != nil {
                let program = try string("program")
                try require(program.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{0,127}/) != nil &&
                            effects.contains("execute"), at + "/program")
            }
            try require((e["url"] != nil) != (e["program"] != nil) && digest.wholeMatch(of: /[a-f0-9]{64}/) != nil,at)
        default: throw StorageError("adapter: " + at + "/adapter")
        }
    }
}
