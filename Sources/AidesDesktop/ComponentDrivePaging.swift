import AidesCore
import SwiftUI

/// Only the current View's granted host browse operation may interpret an
/// empty search as "list this directory". A page or action name isn't a grant.
struct ComponentDriveListing: Equatable {
    let epoch: UUID
    let storage: ComponentStorageContext
    let browse: ComponentJSON
    let local: String?
    let paged: Bool
    var remote: String { browse.fieldID }
    var query: String? { browse["input"]?["query"] == .string("$state.query") ? "query" : nil }

    func allowsBlank(_ field: String) -> Bool { field == "folder" || field == query }

    func changed(from old: ComponentJSON, to fields: ComponentJSON) -> Bool {
        fields["folder"] != old["folder"] || (query != nil && fields["query"] != old["query"])
    }

    func folders(_ fields: ComponentJSON, data: [String:ComponentJSON]) -> ComponentStorageFolders? {
        ComponentStorageFolders(storage:storage,source:browse,fields:fields,result:data[remote])
    }

    func offsetKey(_ source: String) -> String? {
        if source == remote && paged { return "offset" }
        return source == local ? "localOffset" : nil
    }
}

extension ComponentClient {
    func driveListing(_ page: ComponentPage, binding: ComponentJSON) -> ComponentDriveListing? {
        guard let storage = storageContext(binding), storage.profile != .webdav,
              let allowed = storageSources(page,binding:binding),
              let browse = page.sources.first(where:{ $0.text("operation") == "browse" }),
              allowed.contains(browse.fieldID), storageRead(browse,page:binding),
              let op = nativeHostOperation(browse,page:binding),
              browse["input"]?["folder"] == .string("$state.folder"),
              browse["input"]?["query"] == nil || browse["input"]?["query"] == .string("$state.query")
        else { return nil }
        let paged = browse["input"]?["offset"] == .string("$state.offset") &&
            op["input"]?["properties"]?["offset"]?["type"] == .string("integer") &&
            op["output"]?["properties"]?["next"]?["type"] == .string("integer")
        let local = page.sources.first {
            allowed.contains($0.fieldID) && $0["input"]?["offset"] == .string("$state.localOffset") &&
                $0["input"]?["limit"] == .number(50) && nativeFileAction($0,page:binding) == "list"
        }
        return ComponentDriveListing(epoch:epoch,storage:storage,browse:browse,local:local?.fieldID,paged:paged)
    }
}

struct ComponentDrivePaging: Equatable {
    enum Direction: String, CaseIterable { case first, previous, next }
    struct Page: Equatable {
        let source: String
        let generation: UUID
        let number: Int
        let next: Int?
        let version: String?

        func allows(_ direction: Direction) -> Bool { direction == .next ? next != nil : number > 1 }
    }

    // A filtered page need not be full. Return to the actual preceding
    // offset, never to current minus an assumed server page size.
    private var history = [String:[Int]]()
    private(set) var generation = UUID()
    private var version: String?

    mutating func reset(_ listing: ComponentDriveListing, fields: ComponentJSON) -> ComponentJSON {
        history[listing.remote] = nil
        generation = UUID()
        version = nil
        return listing.paged ? fields.updating("offset",.number(0)) : fields
    }

    func page(_ source: String, listing: ComponentDriveListing, fields: ComponentJSON,
              data: [String:ComponentJSON]) -> Page? {
        guard let field = listing.offsetKey(source), let offset = fields[field]?.intValue,
              (0...10000).contains(offset) else { return nil }
        let remote = source == listing.remote
        let result = data[source]
        let candidate: Int?
        let stamp: String?
        if remote {
            let valid = listing.folders(fields,data:data) != nil && result?.text("version").isEmpty == false
            candidate = valid ? result?["next"]?.intValue : nil
            stamp = valid ? result?.text("version") : nil
        } else {
            // FileHost returns the end offset, not the starting offset.
            candidate = result?.flag("more") == true && result?["offset"]?.intValue == offset + 50 ? offset + 50 : nil
            stamp = nil
        }
        let next = candidate.flatMap { $0 > offset && $0 <= 10000 ? $0 : nil }
        return Page(source:source,generation:generation,number:(history[source]?.count ?? 0) + 1,
                    next:next,version:stamp)
    }

    mutating func move(_ direction: Direction, on offered: Page, listing: ComponentDriveListing,
                       fields: ComponentJSON, data: [String:ComponentJSON]) -> ComponentJSON? {
        let source = offered.source
        guard offered.allows(direction),
              offered == page(source,listing:listing,fields:fields,data:data),
              let field = listing.offsetKey(source), let current = fields[field]?.intValue else { return nil }
        let offset: Int
        switch direction {
        case .first:
            history[source] = nil
            offset = 0
        case .previous:
            guard let previous = history[source]?.popLast() else { return nil }
            offset = previous
        case .next:
            guard let next = offered.next else { return nil }
            history[source, default:[]].append(current)
            offset = next
        }
        if source == listing.remote { version = offset == 0 ? nil : offered.version }
        generation = UUID()
        return fields.updating(field,.number(Double(offset)))
    }

    func current(_ listing: ComponentDriveListing, fields: ComponentJSON, data: [String:ComponentJSON]) -> Bool {
        guard let version, listing.folders(fields,data:data) != nil else { return true }
        return data[listing.remote]?.text("version") == version
    }
}

@MainActor struct ComponentDriveControls {
    let listing: ComponentDriveListing
    let paging: ComponentDrivePaging
    let move: (ComponentDrivePaging.Page,ComponentDrivePaging.Direction) -> Void

    func pager(_ source: String, fields: ComponentJSON, data: [String:ComponentJSON]) -> ComponentDrivePager? {
        guard let page = paging.page(source,listing:listing,fields:fields,data:data) else { return nil }
        return ComponentDrivePager(page:page,move:{ move(page,$0) })
    }
}

struct ComponentDrivePager: View {
    let page: ComponentDrivePaging.Page
    let move: (ComponentDrivePaging.Direction) -> Void

    var body: some View {
        if page.allows(.previous) || page.allows(.next) {
            HStack(spacing:8) {
                control(.first,"First page","chevron.backward.to.line")
                control(.previous,"Previous page","chevron.backward")
                Text(verbatim:String(page.number)).monospacedDigit()
                    .accessibilityLabel(L10n.text("Page") + " " + String(page.number))
                control(.next,"Next page","chevron.forward")
            }.desktopUIFont(.body)
        }
    }

    private func control(_ direction: ComponentDrivePaging.Direction, _ title: LocalizedText, _ icon: String) -> some View {
        Button { move(direction) } label: { Label(L10n.text(title),systemImage:icon) }
            .labelStyle(.iconOnly).buttonStyle(.desktopFlat)
            .help(L10n.text(title)).disabled(!page.allows(direction))
            .accessibilityIdentifier("component-drive-" + page.source + "-" + direction.rawValue)
    }
}

extension ComponentDriveListing {
    /// Do not publish rows, references or local grants after a failed browse
    /// or if the server response does not match the selected root and folder.
    func validate(_ batch: inout PageReadBatch, fields: ComponentJSON) -> Bool {
        let result = batch.data[remote]
        if folders(fields,data:batch.data) != nil, result?.text("version").isEmpty == false { return true }
        batch.offers = [:]
        batch.data = [:]
        if let result {
            if ["restricted","unavailable","rateLimited","offline"].contains(result.text("status")) {
                var status = ComponentJSON.object(["status":.string(result.text("status")),"items":.array([])])
                if let retry = result["retryAfter"]?.intValue, retry >= 0 {
                    status = status.updating("retryAfter",.number(Double(retry)))
                }
                batch.data[remote] = status
            } else {
                batch.failures.append(L10n.text("This record is no longer available. Reload to see the latest items."))
            }
        }
        return false
    }
}
