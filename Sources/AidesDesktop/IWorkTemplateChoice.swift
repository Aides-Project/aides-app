import AidesCore
import Foundation

/// Only a live Apple connector can turn a template result into a choice.
/// A create-only grant still permits a blank document.
struct IWorkTemplateSource: Equatable {
    let field: String
    let offset: String
    let browse: Bool
    let create: Bool
    private let epoch: UUID
    private let reset: Int
    private let host, device: UUID?
    private let binding, connector: ComponentJSON

    @MainActor
    init?(page: ComponentPage, binding: ComponentJSON, client: ComponentClient,
          online: Bool, reset: Int, host: UUID?, device: UUID?, paired: (UUID) -> Bool) {
        guard binding.text("kind") == "view", let list = page.action("templates"),
              list.text("operation") == "templates", let make = page.action("create"),
              make.text("operation") == "create",
              let value = list["input"]?["offset"]?.stringValue, value.hasPrefix("$state."),
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let installation = client.installations.first(where: { $0.fieldID == binding.text("installation") }),
              let operation = installation["connectors"]?[connector.text("entry")]?.items("operations")
                .first(where: { $0.fieldID == "templates" }),
              let profile = AppleRoute.resolve(operation, caller: "view")?.profile else { return nil }
        // Keep the field read-only even when the grant has been removed.
        let apple = connector["apple"] ?? .null
        switch profile {
        case "apple.pages", "apple.numbers": field = "template"
        case "apple.keynote": field = "theme"
        default: return nil
        }
        self.binding = binding
        self.connector = connector
        self.host = host
        self.device = device
        self.reset = reset
        epoch = client.epoch
        offset = String(value.dropFirst("$state.".count))
        let live = online && device != nil && apple.text("profile") == profile
            && UUID(uuidString: apple.text("device")).map(paired) == true
            && connector.strings("resources").contains("apple")
            && apple["revision"]?.intValue != nil && apple["revision"] == connector["version"]
        func allowed(_ action: ComponentJSON) -> Bool {
            guard live, apple.strings("actions").contains(action.fieldID),
                  let op = client.nativeHostOperation(action, page: binding),
                  let route = AppleRoute.resolve(op, caller: "view") else { return false }
            return route.profile == profile && route.requiresApproval
        }
        browse = allowed(list)
        create = allowed(make) && make["input"]?[field] == .string("$state." + field)
    }
}

struct IWorkTemplateList: Equatable {
    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let position: Int
        var title: String { "\(position) · \(name)" }
    }
    let rows: [Row]
    let next: Int?

    init?(_ result: ComponentJSON, offset: Int) {
        guard (0...100_000).contains(offset),
              let entries = result["items"]?.arrayValue, entries.count <= 20,
              !result.flag("partial") else { return nil }
        var ids = Set<String>()
        var rows = [Row]()
        for item in entries {
            let id = item.fieldID, name = item.text("name")
            guard !id.trimmed.isEmpty, id.utf8.count <= 128, ids.insert(id).inserted,
                  !name.trimmed.isEmpty, name.utf8.count <= 512,
                  id.rangeOfCharacter(from: .controlCharacters) == nil,
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            rows.append(Row(id: id, name: name, position: offset + rows.count + 1))
        }
        if let value = result["next"] {
            guard let next = value.intValue, next > offset, next <= 100_000 else { return nil }
            self.next = next
        } else { next = nil }
        self.rows = rows
    }
}

struct IWorkTemplateChoice {
    private(set) var selected: IWorkTemplateList.Row?
    private(set) var source: IWorkTemplateSource?
    private(set) var list: IWorkTemplateList?

    /// Only called on a successful, approved templates response, including
    /// pickup of a decision made on another device. Do not trust $result alone.
    mutating func accept(_ result: ComponentJSON, approval: ComponentJSON?,
                         source: IWorkTemplateSource, form: ComponentActionForm) throws {
        guard source.browse, self.source == nil || self.source == source,
              let token = approval?.stringValue, UUID(uuidString: token) != nil,
              form.actionID == "templates", form.submittedRow == .null,
              form.fields == form.submittedFields, let offset = form.fields[source.offset]?.intValue,
              let offered = IWorkTemplateList(result, offset: offset)
        else { throw ServerError.invalidResponse }
        self.source = source
        list = offered
    }

    mutating func select(_ row: IWorkTemplateList.Row?, source: IWorkTemplateSource,
                         form: inout ComponentActionForm) -> Bool {
        guard source == self.source, source.browse, source.create else { return false }
        if let row {
            guard form.actionID == "templates", let result = form.result, let list,
                  form.fields == form.submittedFields, let offset = form.fields[source.offset]?.intValue,
                  IWorkTemplateList(result, offset: offset) == list, list.rows.contains(row) else { return false }
        } else if selected == nil { return false }
        selected = row
        list = nil
        form.clearSubmission()
        form.fields = form.fields.updating(source.field, .string(row?.id ?? ""))
        return true
    }

    func permits(_ input: ComponentJSON, source: IWorkTemplateSource) -> Bool {
        guard source.create else { return false }
        if let selected {
            return self.source == source && source.browse && input[source.field] == .string(selected.id)
        }
        return input[source.field] == .string("")
    }

    mutating func invalidate(_ field: String, form: inout ComponentActionForm) {
        self = Self()
        form.clearSubmission()
        form.fields = form.fields.updating(field, .string(""))
    }
}
