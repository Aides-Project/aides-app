import AidesCore
import Foundation
import Observation

/// Only native display data. No page result, cursor, image, approval, link
/// capability or favorite record crosses from one operation to the next.
struct MetChoices {
    struct Option: Identifiable, Equatable {
        let id: String
        let name: String
    }

    struct Work: Identifiable, Equatable {
        let id, title, accession, artist, date, medium, size: String
        let revision, fetched, notice, citation: String
        let wasOpen: Bool

        init?(_ row: ComponentJSON, id: String, fetched: String) {
            let page = "https://www.metmuseum.org/art/collection/search/" + id
            let stamp = row.text("metadataDate")
            let line = row.text("citation")
            guard row.text("objectID") == id, row.text("objectURL") == page,
                  stamp.hasSuffix("Z"), stamp.utf8.count <= 64,
                  (try? Date(stamp, strategy: .iso8601)) != nil ||
                    (try? Date(stamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) != nil,
                  let open = row["openImage"]?.boolValue, line.utf8.count <= 2048, line.hasSuffix(page),
                  !open || row.text("rightsAndReproduction").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            self.id = id
            self.fetched = fetched
            revision = stamp
            wasOpen = open
            title = row.text("title")
            artist = row.text("artistDisplayName")
            accession = row.text("accessionNumber")
            date = row.text("objectDate")
            medium = row.text("medium")
            size = row.text("dimensions")
            notice = row.text("rightsAndReproduction")
            citation = line
        }
    }

    static let filters = ["query","departmentId","artistOrCulture","dateBegin","dateEnd","medium","hasImages","limit"]
    static let capacity = 3
    private(set) var departments = [Option]()
    private(set) var hits = [Option]()
    private(set) var searchAction: String?
    private(set) var candidate: Work?
    private(set) var works = [Work]()

    mutating func edited(from old: ComponentJSON, to new: ComponentJSON) {
        if old != new { candidate = nil }
        if Self.filters.contains(where: { old[$0] != new[$0] }) {
            hits = []
            searchAction = nil
        }
    }

    mutating func select(_ option: Option, department: Bool, fields: ComponentJSON) -> ComponentJSON? {
        let key = department ? "departmentId" : "objectID"
        guard fields[key]?.stringValue != nil, (department ? departments : hits).contains(option) else { return nil }
        let updated = fields.updating(key, .string(option.id))
        edited(from: fields, to: updated)
        return updated
    }

    mutating func include(_ work: Work) {
        guard candidate == work, works.count < Self.capacity, !works.contains(where: { $0.id == work.id }) else { return }
        works.append(work)
    }

    mutating func remove(_ id: String?) {
        works.removeAll { id == nil || $0.id == id }
    }

    mutating func receive(action: String, result: ComponentJSON, fields: ComponentJSON) -> Bool {
        let status = result.text("status")
        let fetched = result.text("fetched")
        guard result.text("source") == "met", result.text("language") == "en",
              (try? Date(fetched, strategy: .iso8601)) != nil,
              let rows = result["items"]?.arrayValue else { return false }
        candidate = nil
        if action == "object" {
            let id = fields.text("objectID")
            guard id.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil else { return false }
            // Even a restricted or missing replacement invalidates this ID.
            // Never silently replace a comparison with a newer read.
            remove(id)
            if status == "ok" {
                guard rows.count == 1, let work = Work(rows[0], id: id, fetched: fetched) else { return false }
                candidate = work
            }
            return true
        }
        let department = action == "departments"
        guard department || action == "search" || action == "next", rows.count <= (department ? 128 : 500)
        else { return false }
        var options = [Option]()
        var seen = Set<String>()
        for row in rows {
            let id = row.text(department ? "departmentId" : "objectID")
            let name = department ? row.text("displayName") : ""
            guard ["ok","partial","refine"].contains(status),
                  id.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil, seen.insert(id).inserted,
                  !department || (id.count <= 4 && !name.isEmpty && name.utf8.count <= 256)
            else { return false }
            options.append(Option(id: id, name: name))
        }
        if department {
            departments = options
        } else {
            hits = options
            searchAction = action
        }
        return true
    }
}

@MainActor
@Observable
final class MetSelection {
    private let binding, page: ComponentJSON
    private let current: () -> Bool
    private(set) var deadline: ContinuousClock.Instant
    private(set) var choices = MetChoices()
    private(set) var ended = false

    private init(binding: ComponentJSON, page: ComponentJSON, deadline: ContinuousClock.Instant,
                 current: @escaping () -> Bool) {
        self.binding = binding
        self.page = page
        self.deadline = deadline
        self.current = current
    }

    func active(binding: ComponentJSON?, page: ComponentJSON) -> Bool {
        self.binding == binding && self.page == page && valid
    }

    private var valid: Bool { !ended && .now < deadline && current() }

    func end() {
        guard !ended else { return }
        ended = true
        choices = MetChoices()
    }

    func edited(from old: ComponentJSON, to new: ComponentJSON) {
        choices.edited(from: old, to: new)
    }

    func select(_ option: MetChoices.Option, department: Bool, fields: ComponentJSON) -> ComponentJSON? {
        guard valid else { end(); return nil }
        return choices.select(option, department: department, fields: fields)
    }

    func include(_ work: MetChoices.Work) {
        guard valid else { end(); return }
        choices.include(work)
    }

    func remove(_ id: String?) { choices.remove(id) }

    static func permits(_ action: ComponentJSON, operation: ComponentJSON) -> Bool {
        let name = action.fieldID
        let op = name == "next" ? "search" : name
        guard ["departments","search","object"].contains(op), action.text("operation") == op,
              operation.fieldID == op, operation["connection"] == nil,
              operation.strings("availability") == ["view"], Set(operation.strings("effects")) == ["read","outbound"],
              let execution = operation["execution"], execution.text("adapter") == "host",
              execution["version"]?.intValue == 1, execution.text("capability") == "service",
              execution.text("action") == "read", execution["profile"]?.fieldID == "met" else { return false }
        var input = [String:ComponentJSON]()
        if op == "object" { input["objectID"] = .string("$state.objectID") }
        if op == "search" {
            for key in MetChoices.filters { input[key] = .string("$state." + key) }
            if name == "next" { input["cursor"] = .string("$result.next") }
        }
        return action["input"] == .object(input)
    }

    /// Called only at successful approval or paired pickup. Pin the display
    /// lifetime to the earliest read, both grants and this foreground session.
    static func approved(previous: MetSelection?, workspace: Workspace, client: ComponentClient,
                         binding: ComponentJSON, page: ComponentPage, form: ComponentActionForm,
                         approval: ComponentJSON?) -> MetSelection? {
        let now = Date.now
        guard !workspace.isPreview, let session = ChatSession(workspace), session.lease != nil,
              let workspaceID = workspace.currentWorkspaceID, client.catalog?["workspaceID"] == .string(workspaceID.uuidString),
              let area = client.area, binding.text("area") == area.uuidString, client.areaEnabled,
              binding.text("entry") == "met", form.submittedRow == .null, form.fields == form.submittedFields,
              approval?.stringValue.flatMap(UUID.init(uuidString:)) != nil,
              let name = form.actionID, let action = page.action(name),
              let op = client.nativeHostOperation(action, page: binding), permits(action, operation: op),
              let source = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              source.text("entry") == "met", source["connection"] == nil,
              source["dataPurposes"] == nil || source.strings("dataPurposes").contains("display"),
              let package = client.installations.first(where: { $0["id"] == binding["installation"] }),
              package["manifest"]?.fieldID == "art", package.canJoinArea, client.isMember(package),
              let generation = package["generation"]?.stringValue, UUID(uuidString: generation) != nil,
              package["connectors"]?["met"]?["purposeUses"]?.strings(op.fieldID).contains("display") == true,
              let result = form.result, let fetched = try? Date(result.text("fetched"), strategy: .iso8601)
        else { previous?.end(); return nil }
        let project = client.project ?? (client.chatProjectContains(binding) ? client.chatProject : nil)
        guard binding.items("projects").isEmpty || project.map({ binding.strings("projects").contains($0.uuidString) }) == true
        else { previous?.end(); return nil }
        var expires = min(now, fetched).addingTimeInterval(300)
        for grant in [binding, source] {
            if let seconds = grant["expires"]?.intValue {
                expires = min(expires, Date(timeIntervalSince1970: Double(seconds)))
            }
        }
        guard expires > now else { previous?.end(); return nil }
        let deadline = ContinuousClock.now.advanced(by: .seconds(expires.timeIntervalSince(now)))
        let selection: MetSelection
        if let previous, previous.active(binding: binding, page: page.content) {
            selection = previous
            selection.deadline = min(previous.deadline, deadline)
        } else {
            previous?.end()
            let epoch = client.epoch, chat = client.chatProject, revision = workspace.connectionRevision
            let purposeUses = package["connectors"]?["met"]?["purposeUses"]
            let wallDeadline = expires
            selection = MetSelection(binding: binding, page: page.content, deadline: deadline) {
                wallDeadline > .now && session == ChatSession(workspace) && workspace.currentWorkspaceID == workspaceID &&
                workspace.connectionRevision == revision && client.epoch == epoch && client.chatProject == chat &&
                client.areaEnabled && client.bindings.contains(source) && client.bindings.contains(binding) &&
                client.installations.contains { $0["id"] == binding["installation"] && $0.text("generation") == generation &&
                    $0["connectors"]?["met"]?["purposeUses"] == purposeUses && $0.canJoinArea && client.isMember($0) }
            }
        }
        guard selection.choices.receive(action: name, result: result, fields: form.fields) else {
            selection.end()
            return nil
        }
        return selection
    }
}
