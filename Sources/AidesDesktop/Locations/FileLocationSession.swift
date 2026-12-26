import AidesCore
import Foundation
import Observation

extension FileLocationRequest {
    /// Other device actions return a review first. Only the later approval
    /// waits for execution, through the normal component page transport.
    func waitsForApple(at location: FileLocation?) -> Bool {
        guard let location, location.id == reference, location.provider == .apple else { return false }
        return action == .browse || action == .details
    }
}

struct LocationReview: Identifiable {
    let request: FileLocationRequest
    let page: ComponentJSON
    let detail: ComponentJSON
    let caption: String
    var id: UUID { request.requestID }
}

/// Only foreground, human-initiated commands reach this session. All preview
/// data lives on this lease, apart from declarative results and chat history.
@MainActor @Observable
final class FileLocationSession {
    typealias Send = @MainActor (FileLocationRequest, Bool) async throws -> FileLocationReply
    private let scope: LocationScope
    private let client: ComponentClient
    private let device: UUID
    private let epoch: UUID
    private let connected: @MainActor () -> Bool
    private let send: Send
    private var sequence = UUID()
    @ObservationIgnored private(set) var task: Task<Void,Never>?
    private(set) var busy = false
    private(set) var action: FileLocationAction?
    private(set) var locations = [FileLocation]()
    private(set) var directory: LocationDirectory?
    private(set) var selected: FileLocationItem?
    private(set) var versions: [FileLocationItem]?
    private(set) var deadline: ContinuousClock.Instant?
    private(set) var pending: LocationReview?
    private(set) var notice: String?
    var preview: ComponentFilePreview?
    var content: ComponentContentPreview?
    var sort: LocationSort = .name
    var search = ""
    var draft = ""
    var editing: FileLocationAction?
    var previewPage = 1
    var previewPages = 1
    var current: Bool { client.epoch == epoch && connected() }
    var locked: Bool { busy || pending != nil || !current }
    var location: FileLocation? { directory?.location }

    var accountIssue: AccountAccessIssue? {
        guard current, let location, location.status != .available,
              let page = client.displayPages("view").first(where:{ $0.fieldID == location.id.page.uuidString }),
              page.text("connector") == location.id.binding.uuidString else { return nil }
        return client.accountIssue(for:page)
    }

    /// The source's specialized page handles exports. Navigation hands it
    /// neither the selected ticket nor content from this session.
    var sourceView: String? {
        guard current, let location, [.onedrive,.webdav,.googledrive,.dropbox].contains(location.provider),
              let page = try? scope.reviewPage(location.id.page,location:location,client:client) else { return nil }
        return page.fieldID
    }

    convenience init(scope: LocationScope, client: ComponentClient, device: UUID,
                     connected: @escaping @MainActor () -> Bool,
                     send: @escaping @MainActor (FileLocationRequest) async throws -> FileLocationReply) {
        self.init(scope: scope, client: client, device: device, connected: connected) { call, _ in
            try await send(call)
        }
    }

    init(scope: LocationScope, client: ComponentClient, device: UUID,
         connected: @escaping @MainActor () -> Bool, send: @escaping Send) {
        self.scope = scope
        self.client = client
        self.device = device
        self.connected = connected
        self.send = send
        epoch = client.epoch
    }

    private func check() throws {
        try Task.checkCancellation()
        guard current, deadline.map({ .now < $0 }) ?? true else { throw CancellationError() }
    }

    private func clearItem() {
        preview = nil
        content = nil
        selected = nil
        versions = nil
        editing = nil
        draft = ""
        previewPage = 1
        previewPages = 1
    }

    func closeDirectory() {
        task?.cancel()
        task = nil
        busy = false
        action = nil
        sequence = UUID()
        deadline = nil
        clearItem()
        directory = nil
        search = ""
        pending = nil
        notice = nil
    }

    func invalidate(_ message: String? = nil) {
        closeDirectory()
        locations = []
        notice = message
    }

    func cancel() {
        let download = action == .download
        closeDirectory()
        notice = download ? L10n.text("Stopped waiting. The selected Mac may continue downloading. Refresh before retrying.")
                          : L10n.text("Cancelled")
    }

    func expire(_ expected: ContinuousClock.Instant) {
        guard expected == deadline, expected <= .now else { return }
        closeDirectory()
        notice = FileLocationStatus.expired.locationNotice
    }

    /// Covers device reachability and GUI locks that can change independently
    /// of the Area catalog revision. Never browse a replacement automatically.
    func revalidate() async {
        let start = sequence
        do {
            try check()
            let rows = try scope.authorized(await send(scope.list(), false))
            guard start == sequence, !Task.isCancelled else { return }
            try check()
            if let location, !rows.contains(location) {
                let status = rows.first { $0.id.binding == location.id.binding && $0.provider == location.provider }?.status
                closeDirectory()
                notice = (status == .available ? .expired : status ?? .denied).locationNotice
            }
            locations = rows
        } catch {
            guard start == sequence, !Task.isCancelled else { return }
            invalidate(FileLocationStatus.unavailable.locationNotice)
        }
    }

    func reload() {
        invalidate()
        launch(nil) { await self.revalidate() }
    }

    func open(_ row: FileLocation) {
        guard !locked, locations.contains(row) else { return }
        closeDirectory()
        directory = LocationDirectory(row)
        guard row.status == .available else { notice = row.status.locationNotice; return }
        browse()
    }

    func select(_ item: FileLocationItem?) {
        guard !locked, directory?.moving == nil,
              item == nil || directory?.items.contains(where:{ $0 == item }) == true else { return }
        clearItem()
        selected = item
        notice = nil
    }

    func move(_ item: FileLocationItem?) {
        guard !locked else { return }
        do { try directory?.move(item); clearItem() }
        catch { invalidate(FileLocationStatus.denied.locationNotice) }
    }

    func browse(folder: FileLocationItem? = nil, depth: Int? = nil, more: Bool = false) {
        guard !locked, var listing = directory else { return }
        do {
            if let folder { try listing.enter(folder); search = "" }
            else if let depth { try listing.back(to:depth); search = "" }
            else if !more { listing.reset(search:search) }
            guard !more || listing.next != nil else { return }
            let call = try listing.request(.browse,offset:more ? listing.next ?? 0 : 0)
            clearItem()
            directory = listing
            dispatch(call)
        } catch { invalidate(FileLocationStatus.failed.locationNotice) }
    }

    func perform(_ requested: FileLocationAction) {
        guard !locked, let directory, requested != .browse else { return }
        let usesName = requested == .rename || requested == .mkdir
        do {
            let call = try directory.request(requested,item:requested == .mkdir ? nil : selected,
                                             name:usesName ? draft : nil, offset:requested == .preview ? previewPage : 0)
            editing = nil
            draft = ""
            dispatch(call)
        } catch { notice = FileLocationStatus.failed.locationNotice }
    }

    private func dispatch(_ call: FileLocationRequest) {
        launch(call.action) {
            let result = try await self.send(call, call.waitsForApple(at: self.location))
            try self.check()
            if result.status == .waiting {
                try await self.inspect(result,call:call)
            } else {
                try self.apply(result,call:call)
            }
        }
    }

    private func launch(_ action: FileLocationAction?, _ run: @escaping @MainActor () async throws -> Void) {
        let token = UUID()
        sequence = token
        busy = true
        notice = nil
        self.action = action
        task = Task {
            defer {
                if sequence == token { busy = false; self.action = nil; task = nil }
            }
            do {
                try check()
                try await run()
            } catch {
                guard sequence == token else { return }
                let status: FileLocationStatus
                if !current { status = .denied }
                else if case ServerError.response(409,_) = error { status = .conflict }
                else if let action, [.move,.mkdir,.rename,.open,.grapher,.reveal].contains(action) { status = .unknown }
                else { status = .unavailable }
                invalidate(status.locationNotice)
            }
        }
    }

    private func inspect(_ reply: FileLocationReply, call: FileLocationRequest) async throws {
        guard let location, let pageID = reply.approvalPage, reply.approval == call.requestID,
              call.reference == location.id, let label = reply.summary else { throw ServerError.invalidResponse }
        let page = try scope.reviewPage(pageID,location:location,client:client)
        client.activityChanged()
        let review = try await approval(call,page:page,field:"inspect")
        try check()
        let devices = DecisionDevices(review)
        guard review.text("status") == "waiting", devices.origin == device,
              location.device == nil || devices.executor == location.device,
              OperationReview(summary:review.text("summary"),detail:review["review"]) != nil,
              review.text("reviewDigest").utf8.count == 64 else { throw ServerError.invalidResponse }
        pending = LocationReview(request:call,page:page,detail:review,caption:label)
    }

    private func approval(_ call: FileLocationRequest, page: ComponentJSON,
                          field: String, value: Bool = true, digest: String? = nil) async throws -> ComponentJSON {
        try check()
        var fields: ComponentClient.Payload = [
            "approval":.string(call.requestID.uuidString), "workspaceID":.string(scope.workspace.uuidString),
            field:.bool(value)
        ]
        fields["project"] = scope.project.map { .string($0.uuidString) }
        fields["reviewDigest"] = digest.map(ComponentJSON.string)
        return try await client.pageRequest("approve",binding:page,fields:fields)
    }

    func decide(_ review: LocationReview, allow: Bool?) {
        guard !busy, pending?.id == review.id else { return }
        pending = nil
        guard let allow else {
            notice = L10n.text("This request is still pending in Activity.")
            return
        }
        launch(review.request.action) {
            let response = try await self.approval(review.request,page:review.page,field:"allow",value:allow,
                                                   digest:review.detail.text("reviewDigest"))
            try self.check()
            try self.finish(response,call:review.request)
        }
    }

    /// Concurrent approval from another paired Mac returns only to the
    /// requesting session. Polling never reissues a command or an approval.
    func pickup(_ review: LocationReview) async {
        guard pending?.id == review.id, !busy else { return }
        do {
            let response = try await approval(review.request,page:review.page,field:"pickup")
            try check()
            guard pending?.id == review.id, !busy, !["waiting","dispatching"].contains(response.text("status")) else { return }
            pending = nil
            client.activityChanged()
            try finish(response,call:review.request)
        } catch {
            guard pending?.id == review.id, !Task.isCancelled else { return }
            invalidate(FileLocationStatus.unknown.locationNotice)
        }
    }

    private func finish(_ response: ComponentJSON, call: FileLocationRequest) throws {
        if let failure = response.appleGatewayNotice {
            invalidate(call.action == .download ? failure + " " + LocationText.downloadHelp : failure)
            return
        }
        guard response.text("status") == "ok", let data = response["data"] else {
            invalidate(response.pickupNotice ?? FileLocationStatus.unknown.locationNotice)
            return
        }
        let raw = data.text("status")
        let status: FileLocationStatus
        if call.action == .download || call.action == .details && location?.provider == .apple {
            status = .available
        } else if ["","ok","success","verified"].contains(raw) {
            status = .available
        } else { status = FileLocationStatus(rawValue:raw) ?? .failed }
        var rows = [FileLocationItem]()
        guard [.available,.partial,.empty].contains(status) else { invalidate(status.locationNotice); return }
        if call.action == .details {
            guard let selected, let row = data["items"]?.arrayValue?.first ?? (location?.provider == .apple ? data : nil),
                  (row["version"] ?? row["etag"]) == .string(selected.version),
                  (row["title"] ?? row["name"]) == .string(selected.name),
                  location?.provider != .apple || selected.matchesDeviceDetails(row) else {
                invalidate(FileLocationStatus.conflict.locationNotice)
                return
            }
            rows = [selected]
        }
        if call.action == .preview, location?.provider != .apple {
            guard let selected, data.text("name") == selected.name, data["size"]?.intValue == selected.size,
                  data["transfer"] == nil, data["file"] == nil, data["handle"] == nil else {
                invalidate(FileLocationStatus.conflict.locationNotice)
                return
            }
        }
        if call.action == .versions {
            guard let records = data["items"]?.arrayValue, let location, records.count <= location.provider.versionLimit else { throw ServerError.invalidResponse }
            for row in records {
                let version = row.text("version")
                guard row.text("type") == "version", LocationDirectory.validName(version) else { throw ServerError.invalidResponse }
                rows.append(.init(id:version,name:version,kind:"version",version:version,size:row["size"]?.intValue,actions:[]))
            }
        }
        guard call.action != .browse else { throw ServerError.invalidResponse }
        try apply(.init(status:status,items:rows,preview:data["preview"] ?? data["contentPreview"]),call:call)
    }

    private func apply(_ reply: FileLocationReply, call: FileLocationRequest) throws {
        guard let act = call.action, let location, call.reference == location.id else { throw ServerError.invalidResponse }
        guard [.available,.partial,.empty].contains(reply.status) else {
            invalidate(reply.status.locationNotice)
            return
        }
        if reply.status == .empty && act != .browse && act != .versions {
            invalidate(FileLocationStatus.conflict.locationNotice)
            return
        }
        if reply.status == .partial && act != .browse { notice = reply.status.locationNotice }
        switch act {
        case .browse:
            try directory?.append(reply,offset:call.offset)
            if deadline == nil { deadline = .now.advanced(by:.seconds(115)) }
        case .preview where location.provider != .apple:
            guard let item = selected, item.id == call.item, let data = reply.preview else {
                throw ServerError.invalidResponse
            }
            if data["blocks"] != nil {
                var output: ComponentJSON = .object(["contentPreview":data])
                content = try ComponentContentPreview(output:&output,epoch:epoch)
                return
            }
            guard let size = item.size else { throw ServerError.invalidResponse }
            let output: ComponentJSON = .object(["name":.string(item.name),"size":.number(Double(size)),
                "kind":.string(location.provider == .host ? "external" : "staged"),"preview":data])
            let value = try ComponentFilePreview(output,action:"preview",epoch:epoch)
            if case let .thumbnail(_,page,pages) = value.content {
                guard page == call.offset else { throw ServerError.invalidResponse }
                previewPages = pages
            }
            preview = value
        case .versions: versions = reply.items
        case .details:
            guard let item = selected, call.item == item.id, reply.items == [item] else {
                throw ServerError.invalidResponse
            }
            notice = L10n.text("File details checked.")
        case .download, .mkdir, .rename, .move:
            let partial = reply.status == .partial
            closeDirectory()
            notice = partial ? FileLocationStatus.partial.locationNotice :
                L10n.text("Review the updated location before continuing. Cloud sync is not confirmed.")
        case .open, .grapher, .preview, .reveal:
            guard location.provider == .apple else { throw ServerError.invalidResponse }
            if reply.status == .available { notice = LocationText.presentationReceipt(act) }
        case .select, .create, .read: throw ServerError.invalidResponse
        }
    }
}
