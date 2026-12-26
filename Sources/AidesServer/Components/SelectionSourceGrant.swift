import AidesCore
import Foundation

/// A selection adds a restriction to an ordinary page invocation. The source
/// cannot replace the destination's own grant. Its opaque pin is created on
/// the host and carried only in the original pending request.
enum SelectionSourceGrant {
    static func seal(_ request:CJ, in state:ServerState) throws -> CJ {
        guard request["selectionGrant"] == nil else { throw ComponentAdapterError.denied }
        guard let source = request["selectionSource"], var fields = request.objectValue else { return request }
        fields["selectionGrant"] = try .string(pin(source, request:request, in:state))
        return .object(fields)
    }

    static func check(_ request:CJ, in state:ServerState) throws {
        guard let source = request["selectionSource"] else {
            guard request["selectionGrant"] == nil else { throw ComponentAdapterError.denied }
            return
        }
        guard request["selectionGrant"] == .string(try pin(source, request:request, in:state))
        else { throw ComponentAdapterError.denied }
    }

    /// Apply the same source policy to the catalog (including a draft
    /// attachment) and to every subsequent gateway authorization.
    static func mayRetain(_ binding:ComponentBinding, settings:CJ, original:CJ, in state:ServerState,
                          syncGrant: DataPurposeGrant? = nil) -> Bool {
        let blocked = ["gmail","gmailagent","googledrive","googledriveagent"]
        guard !LocalDatasetUse.applies(binding, in: state), !blocked.contains(binding.entry),
              !["apple.maps","apple.music","apple.weather"].contains(settings["apple"]?["profile"]?.text ?? ""),
              original["operations"]?.list.contains(where:{
                  guard let descriptor = $0["execution"] else { return false }
                  // A verified sync projection does not replay a private
                  // model turn. User selections never carry a sync grant.
                  if syncGrant != nil && DataPurposePolicy.managed(descriptor) {
                      return ContentUse.isolated(descriptor) || LogHost.extract(descriptor)
                  }
                  return ContentUse.privateTurn(descriptor)
              }) != true else { return false }
        if let account = settings["connection"] {
            guard let identity = account.uuid, state.accountState(identity) == .active,
                  let row = state.components.connections[identity],
                  !blocked.contains(row["declaration"]?.text ?? ""), !ContentUse.mail(.null,account:row)
            else { return false }
        }
        return true
    }

    private static func pin(_ source:CJ, request:CJ, in state:ServerState) throws -> String {
        if source["cardApproval"] != nil {
            return try CardEmailOffer.draftPin(source, request: request, in: state)
        }
        let denied = ComponentAdapterError.denied
        guard request["action"] == .string("invoke"), request["readOnly"] == .bool(false),
              request["project"] == nil, source.objectValue?.count == 6,
              let workspace = state.workspaceID, source["workspace"] == .id(workspace),
              let area = request["area"]?.uuid, let input = request["input"],
              let id = source["page"]?.uuid, let destination = request["binding"]?.uuid else { throw denied }
        let page = try state.activeBinding(id)
        let target = try state.activeBinding(destination)
        let binding = try state.pageConnector(page)
        let receiver = try state.pageConnector(target)
        guard [page,target,binding,receiver].allSatisfy({ $0.area == area && $0.projects.isEmpty }),
              page.kind == .view, target.kind == .view, page.version == source["version"]?.intValue,
              source["connector"] == .id(binding.id), source["connectorVersion"] == .int(binding.version),
              let package = state.installed?[page.component], let generation = package.generation,
              source["generation"] == .id(generation), let settings = state.components.settings[binding.id],
              let original = package.definition(binding),
              let handler = state.installed?[target.component], let operation = request["operation"]?.stringValue,
              let action = request["source"]?.stringValue,
              handler.definition(target)?["actions"]?.list.contains(where:{
                  $0["id"] == .string(action) && $0["operation"] == .string(operation)
              }) == true,
              let execution = handler.definition(receiver)?["operations"]?.list.first(where:{
                  $0["id"] == .string(operation)
              })?["execution"] else { throw denied }

        if action == "new", operation == "commit", execution["adapter"] == .string("storage"),
           execution["action"] == .string("commit"), execution["slot"] == .string("calendar"),
           execution["collection"] == .string("events"), target.entry == "calendar" {
            return try TravelCalendarHandoff.localPin(travel:binding,calendar:receiver,page:page,input:input,state:state)
        }
        guard mayRetain(binding,settings:settings,original:original,in:state) else { throw denied }

        switch execution["adapter"]?.text {
        case "storage":
            guard handler.manifest.id == "flashcards", execution["action"] == .string("commit"),
                  execution["slot"] == .string("flashcards"), execution["collection"] == .string("flashcards"),
                  action == "selection-save", operation == "save",
                  input["records"]?.list.count == 1, let row = input["records"]?.list.first?.objectValue,
                  Set(row.keys) == ["id","question","answer","interval","nextDate"], row["id"]?.uuid != nil,
                  row["interval"] == .int(1) else { throw denied }
        case "host":
            if execution["capability"] == .string("apple") {
                if execution["profile"]?["id"] == .string("apple.reminders") {
                    // Copy only the selected event title. Omitting the due date,
                    // recurrence and alarms leaves Calendar in charge of alerts.
                    guard package.manifest.id == "calendar", handler.manifest.id == "reminders",
                          action == "create", operation == "create", input.objectValue?.count == 1,
                          let title = input["title"]?.stringValue, title.utf8.count <= 512,
                          !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          title.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                          package.definition(page)?["actions"]?.list.contains(where: {
                              $0["id"] == .string("details") && $0["operation"] == .string("get")
                          }) == true,
                          let get = original["operations"]?.list.first(where: { $0["id"] == .string("get") }),
                          AppleRoute.resolve(get, caller: "view")?.profile == "apple.calendar",
                          let create = handler.definition(receiver)?["operations"]?.list.first(where: {
                              $0["id"] == .string("create")
                          }), let grant = state.components.settings[receiver.id] else { throw denied }
                    _ = try AppleHost.selection(get, caller: "view", binding: binding, settings: settings, state: state)
                    _ = try AppleHost.selection(create, caller: "view", binding: receiver, settings: grant, state: state)
                } else if execution["profile"]?["id"] == .string("apple.notes") {
                    guard handler.manifest.id == "notes", action == "create", operation == "create",
                          execution["action"] == .string("create"), input.objectValue?.count == 1,
                          let text = input["text"]?.stringValue, AppleNoteText.accepts(text),
                          let grant = state.components.settings[receiver.id] else { throw denied }
                    // Opening a model is unrelated to this explicit export.
                    // Documents still need outbound permission, and both
                    // devices and the folder must remain authorized.
                    try checkDocumentExport(settings, area: area, in: state)
                    if let system = settings["apple"] {
                        try state.requireDeviceParticipant(system.identifier("device"))
                        if system["profile"] == .string("apple.notes") {
                            _ = try AppleSourceGrant(settings: settings, binding: binding, profile: "apple.notes",
                                operation: "get", cloud: false, target: nil, state: state)
                        }
                    }
                    _ = try AppleSourceGrant(settings: grant, binding: receiver, profile: "apple.notes",
                        operation: "create", cloud: false, target: nil, state: state)
                } else {
                    guard action == operation,
                      (operation == "lookup" && execution["profile"]?["id"] == .string("apple.dictionary")) ||
                      (operation == "translate" && execution["profile"]?["id"] == .string("apple.translation"))
                    else { throw denied }
                }
            } else if execution["capability"] == .string("service") {
                // Only Contacts → a new local mail draft. No source record,
                // attachment, replacement, sender or additional recipient.
                let permitted = MailCompose.keys.union(["local","revision"])
                guard action == "localdraft", operation == action, execution["action"] == .string("create"),
                      ContentUse.mail(execution), page.component != target.component,
                      let fields = input.objectValue, Set(fields.keys) == permitted,
                      permitted.subtracting(["to","subject","body"]).allSatisfy({ fields[$0] == .string("") }),
                      let address = fields["to"]?.stringValue, try MailCompose.address(address) == address,
                      let read = original["operations"]?.list.first(where: { $0["id"] == .string("get") }),
                      AppleRoute.resolve(read, caller: "view")?.profile == "apple.contacts",
                      package.definition(page)?["actions"]?.list.contains(where: {
                          $0["id"] == .string("get") && $0["operation"] == .string("get")
                      }) == true else { throw denied }
                _ = try AppleSourceGrant(settings: settings, binding: binding, profile: "apple.contacts",
                                         operation: "get", cloud: false, target: nil, state: state)
            } else {
                guard execution["capability"] == .string("model"),
                      execution["profile"]?["id"] == .string("translation"), action == operation,
                      ["translate-text","translate"].contains(operation), input["handle"] == nil else { throw denied }
                let destination = try ModelTaskDestination(input,state:state)
                if !destination.model.kind.isLocal {
                    guard binding.eligible, settings["apple"] == nil || settings["apple"]?["cloud"] == .bool(true)
                    else { throw denied }
                    try checkDocumentExport(settings, area: area, in: state)
                }
            }
        default: throw denied
        }
        return try state.pageGrant(page,binding)
    }

    private static func checkDocumentExport(_ settings: CJ, area: UUID, in state: ServerState) throws {
        if settings["slots"] == nil, let legacy = settings["dataset"] {
            guard let id = legacy.uuid, let set = state.components.datasets[id],
                  set.area == area, set.definition != ComponentDataset.documents else { throw ComponentAdapterError.denied }
        }
        for grant in settings["slots"]?.objectValue?.values ?? [:].values {
            guard let id = grant["dataset"]?.uuid, let set = state.components.datasets[id],
                  set.area == area, set.definition != ComponentDataset.documents ||
                    grant["permissions"]?.strings.contains("outbound") == true else { throw ComponentAdapterError.denied }
        }
    }
}
