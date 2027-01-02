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
    let presentation = UUID()
    var id: UUID { request.requestID }
}

/// Leaving the file browser drops its directory tickets, names, results and
/// review text. Returning to the same page may inspect this receipt again,
/// but never extends the original lease or repeats the file operation.
@MainActor @Observable
final class FileLocationReviews {
    struct Key: Hashable {
        let lease: WorkspaceRouteLease
        let area: UUID
        let project: UUID?
        let browser: UUID
        let version: Int
    }

    struct Pointer {
        let id: UUID
        let reference: FileLocationReference
        let provider: FileLocationProvider
        let target: UUID?
        let page: UUID
        let version: Int
        let digest: String?
        let deadline: ContinuousClock.Instant
    }

    private var waiting: [Key:Pointer] = [:]

    func remember(_ pointer: Pointer, at key: Key) {
        let previous = waiting[key]
        waiting[key] = pointer
        guard previous?.deadline != pointer.deadline else { return }
        let deadline = pointer.deadline
        Task { [weak self] in
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            if self?.waiting[key]?.deadline == deadline { self?.waiting[key] = nil }
        }
    }

    func pointer(_ key: Key) -> Pointer? {
        waiting = waiting.filter { $0.key.lease == key.lease && $0.value.deadline > .now }
        return waiting[key]
    }

    func remove(_ id: UUID, at key: Key) {
        if waiting[key]?.id == id { waiting[key] = nil }
    }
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
    private enum ReviewState { case presented, closed, checking, deciding, dispatching }
    private var reviewState = ReviewState.checking
    private var submittedAllow: UUID?
    @ObservationIgnored private var returnRoute: (FileLocationReviews,FileLocationReviews.Key)?
    @ObservationIgnored private var collecting: Task<Void,Never>?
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
    var presentedReview: LocationReview? {
        guard reviewState == .presented, let pending, valid(pending) else { return nil }
        return pending
    }
    var canReopen: Bool {
        guard !busy, reviewState == .closed, let pending else { return false }
        return valid(pending)
    }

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

    func link(_ reviews: FileLocationReviews, lease: WorkspaceRouteLease, browser: ComponentJSON) {
        guard lease.workspace == scope.workspace, lease.device == device,
              let page = UUID(uuidString:browser.fieldID), let version = browser["version"]?.intValue else { return }
        returnRoute = (reviews,.init(lease:lease,area:scope.area,project:scope.project,browser:page,version:version))
    }

    func leave() {
        returnRoute = nil
        invalidate()
    }

    // The area lease can disappear before the file view gets onDisappear.
    // Record the pointer when the host reports waiting, not during teardown.
    private func remember() {
        guard let (reviews,key) = returnRoute, let review = pending, valid(review),
              let deadline, let ref = review.request.reference,
              let location = locations.first(where:{ $0.id == ref }),
              let page = UUID(uuidString:review.page.fieldID), let version = review.page["version"]?.intValue else { return }
        reviews.remember(.init(id:review.id,reference:ref,provider:location.provider,target:location.device,
                               page:page,version:version,digest:review.detail["reviewDigest"]?.stringValue,
                               deadline:deadline),at:key)
    }

    private func clearReview() {
        if let (reviews,key) = returnRoute, let pending { reviews.remove(pending.id,at:key) }
        submittedAllow = nil
        pending = nil
        reviewState = .checking
    }

    private func valid(_ review: LocationReview) -> Bool {
        guard current, let deadline, deadline > .now,
              let row = locations.first(where:{ $0.id == review.request.reference }), row.status == .available,
              location == nil || row == location, let page = UUID(uuidString:review.page.fieldID) else { return false }
        return (try? scope.reviewPage(page,location:row,client:client)) == review.page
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
        collecting?.cancel()
        collecting = nil
        busy = false
        action = nil
        sequence = UUID()
        deadline = nil
        clearItem()
        directory = nil
        search = ""
        clearReview()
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
            if let review = pending {
                guard valid(review) else { invalidate(FileLocationStatus.denied.locationNotice); return }
                // A re-entered page has no preview lease. Inspect only the
                // known receipt, never collect its one-time file result.
                if directory == nil, !busy, reviewState == .checking {
                    try await inspect(review, present:false)
                }
            }
        } catch {
            guard start == sequence, !Task.isCancelled else { return }
            if keepUnconfirmed(error) { return }
            invalidate(FileLocationStatus.unavailable.locationNotice)
        }
    }

    func reload() {
        guard pending == nil else { return }
        invalidate()
        launch(nil) {
            await self.revalidate()
            try self.check()
            guard let (reviews,key) = self.returnRoute, let prior = reviews.pointer(key) else { return }
            guard let location = self.locations.first(where:{ $0.id == prior.reference }), location.status == .available,
                  location.device == prior.target, location.provider == prior.provider,
                  let page = try? self.scope.reviewPage(prior.page,location:location,client:self.client),
                  page["version"]?.intValue == prior.version else {
                reviews.remove(prior.id,at:key)
                self.notice = FileLocationStatus.denied.locationNotice
                return
            }
            let ref = prior.reference
            let request = FileLocationRequest(workspace:ref.workspace,area:ref.area,project:ref.project,
                                              reference:ref,requestID:prior.id)
            let proof = prior.digest.map { ComponentJSON.object(["reviewDigest":.string($0)]) } ?? .null
            let review = LocationReview(request:request,page:page,detail:proof,caption:self.client.entryTitle(page))
            self.deadline = prior.deadline
            self.pending = review
            try await self.inspect(review,present:false)
        }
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
                if keepUnconfirmed(error) { return }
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
        client.reviewChanged()
        let reference = LocationReview(request:call,page:page,detail:.null,caption:label)
        pending = reference
        remember()
        reviewState = .checking
        try await inspect(reference,present:true)
    }

    private func inspect(_ reference: LocationReview, present: Bool) async throws {
        guard valid(reference) else { throw CancellationError() }
        let review: ComponentJSON
        do {
            review = try await approval(reference.request,page:reference.page,field:"inspect")
        } catch ServerError.response(409,_) {
            // A paired device can finish between dismissal and re-opening.
            // The live browser's existing pickup loop owns any file result.
            try check()
            guard pending?.presentation == reference.presentation else { return }
            reviewState = .checking
            notice = FileLocationStatus.unknown.locationNotice
            if directory == nil { await checkDetachedResult(reference) }
            return
        }
        try check()
        guard pending?.presentation == reference.presentation else { return }
        guard valid(reference), let location = locations.first(where:{ $0.id == reference.request.reference }) else {
            invalidate(FileLocationStatus.denied.locationNotice)
            return
        }
        let devices = DecisionDevices(review)
        let digest = review.text("reviewDigest")
        guard review.text("status") == "waiting", devices.origin == device,
              review["approval"] == nil || review["approval"] == .string(reference.id.uuidString),
              review["executionDevice"] == nil || review["executionDevice"] == .null || devices.executor != nil,
              location.device == nil || devices.executor == location.device,
              devices.approver == nil, devices.cancelledBy == nil,
              OperationReview(summary:review.text("summary"),detail:review["review"]) != nil,
              digest.utf8.count == 64, digest.allSatisfy(\.isHexDigit),
              reference.detail["reviewDigest"] == nil || reference.detail["reviewDigest"] == .string(digest),
              reference.detail["review"] == nil || reference.detail == review else {
            invalidate(FileLocationStatus.denied.locationNotice)
            return
        }
        pending = LocationReview(request:reference.request,page:reference.page,detail:review,caption:reference.caption)
        remember()
        reviewState = present ? .presented : .closed
        notice = present ? nil : L10n.text("This request is still pending.")
    }

    private func checkDetachedResult(_ review: LocationReview) async {
        let status = await client.confirmedStatus(of:.string(review.id.uuidString),for:review.page)
        guard !Task.isCancelled, pending?.presentation == review.presentation else { return }
        guard valid(review) else { invalidate(FileLocationStatus.denied.locationNotice); return }
        guard let status else { invalidate(FileLocationStatus.unknown.locationNotice); return }
        finishDetached(status)
    }

    private func finishDetached(_ status: String) {
        closeDirectory()
        notice = status == "ok" ? L10n.text("Completed") : ComponentJSON.object(["status":.string(status)]).pickupNotice
    }

    /// A transport interruption does not prove cancellation or delivery.
    /// Keep the same receipt, but never allow a decision on stale proof.
    private func keepUnconfirmed(_ error: Error) -> Bool {
        guard let pending, valid(pending) else { return false }
        if case let ServerError.response(status,_) = error {
            guard status >= 500 || [408,429].contains(status) else { return false }
        } else if !(error is URLError) { return false }
        reviewState = .checking
        notice = FileLocationStatus.unknown.locationNotice
        return true
    }

    func reopen() {
        guard canReopen, let review = pending else { return }
        launch(nil) {
            await self.collecting?.value
            guard self.pending?.presentation == review.presentation, self.reviewState == .closed else { return }
            await self.revalidate()
            guard self.pending?.presentation == review.presentation, self.reviewState == .closed else { return }
            try await self.inspect(review,present:true)
        }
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
        guard !busy, reviewState == .presented, pending?.presentation == review.presentation else { return }
        guard valid(review) else { invalidate(FileLocationStatus.denied.locationNotice); return }
        guard let allow else {
            reviewState = .closed
            notice = L10n.text("This request is still pending.")
            return
        }
        reviewState = .deciding
        launch(review.request.action) {
            await self.collecting?.value
            guard self.pending?.presentation == review.presentation, self.reviewState == .deciding else { return }
            guard self.valid(review) else { throw CancellationError() }
            let response: ComponentJSON
            do {
                if allow { self.submittedAllow = review.id }
                response = try await self.approval(review.request,page:review.page,field:"allow",value:allow,
                                                   digest:review.detail.text("reviewDigest"))
            } catch ServerError.response(409,_) {
                try self.check()
                self.reviewState = .checking
                self.notice = FileLocationStatus.unknown.locationNotice
                if self.directory == nil { await self.checkDetachedResult(review) }
                return
            }
            try self.check()
            if self.directory == nil {
                self.finishDetached(response.text("status"))
                return
            }
            try self.finish(response,call:review.request)
            self.clearReview()
        }
    }

    /// Concurrent approval from another paired Mac returns only to the
    /// requesting session. Polling never reissues a command or an approval.
    func pickup(_ review: LocationReview) async {
        guard !Task.isCancelled, !busy, collecting == nil, directory != nil,
              let live = pending, live.id == review.id else { return }
        // A pickup consumes the result. A racing click must wait for it
        // rather than discard the data and attempt another decision.
        let task = Task { await self.collect(live) }
        collecting = task
        await task.value
        if collecting == task { collecting = nil }
    }

    private func collect(_ review: LocationReview) async {
        do {
            guard valid(review) else { throw CancellationError() }
            let response = try await approval(review.request,page:review.page,field:"pickup")
            try check()
            guard pending?.id == review.id else { return }
            switch response.text("status") {
            case "waiting":
                if reviewState == .checking && !busy {
                    reviewState = .closed
                    notice = L10n.text("This request is still pending.")
                }
                return
            case "dispatching":
                reviewState = .dispatching
                notice = L10n.text("In progress")
                return
            default: break
            }
            client.reviewChanged()
            try finish(response,call:review.request)
            clearReview()
        } catch {
            guard pending?.id == review.id, !Task.isCancelled else { return }
            if keepUnconfirmed(error) { return }
            invalidate(FileLocationStatus.unknown.locationNotice)
        }
    }

    private func finish(_ response: ComponentJSON, call: FileLocationRequest) throws {
        if let failure = response.appleGatewayNotice {
            invalidate(call.action == .download ? failure + " " + LocationText.downloadHelp : failure)
            return
        }
        // An acknowledgement lost after a local Allow can leave only the
        // terminal status. No data does not identify which Mac decided.
        if submittedAllow == call.requestID, response.text("status") == "ok", response["data"] == nil {
            invalidate(L10n.text("Completed") + "\n" + L10n.text("Output unavailable or expired."))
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
