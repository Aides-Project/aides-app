import AidesCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private typealias Value = ComponentJSON

/// Discover only the user's existing active, area-wide views. There is no
/// package-to-package API, implicit connection choice, or hidden network task.
extension ComponentClient {
    func collaborationSource(_ page: ComponentJSON, component: String, entry: String) -> Bool {
        let allowed: (String, Set<String>)
        switch (component,entry) {
        case ("travel","itinerary"): allowed = (entry,["trips","items"])
        case ("maps","maps"): allowed = (entry,["route"])
        case ("weather","weather"): allowed = ("forecast",["forecast"])
        case ("weather","appleforecast"): allowed = ("apple",["forecast"])
        case ("calendar","calendar"): allowed = (entry,["list","commit"])
        case ("email","fastmail"), ("email","outlook"), ("email","icloud"), ("email","imap"):
            allowed = (entry,["inbox","open"])
        default: return false
        }
        guard project == nil, chatProject == nil, page.text("entry") == entry,
              let connector = selectionConnector(for: page), connector.items("projects").isEmpty,
              connector.text("entry") == allowed.0, allowed.1.isSubset(of:connector.strings("operations")),
              let package = installations.first(where: { $0["id"] == page["installation"] }),
              package["manifest"]?["id"] == .string(component) else { return false }
        #if DEBUG
        if package.text("source") == "local", package["generation"] != nil { return true }
        #endif
        return OfficialInstallRequest.installed(package)?.id == component &&
            package.text("repository") == "Aides-Project/comp-" + component
    }
}

struct ComponentCollaborationPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    @ViewState private var presented = false

    var body: some View {
        if client.collaborationSource(binding, component: "travel", entry: "itinerary") {
            Button(L10n.text("Plan with other components", id: "component.collaboration.plan",
                             language: AppLanguage.match(client.componentPreferences ?? ComponentCopy.preferred))) {
                presented = true
            }
            .buttonStyle(.desktopFlat)
            .sheet(isPresented: $presented) {
                TravelPlanner(workspace: workspace, client: client, itinerary: binding, epoch: client.epoch)
            }
        }
    }
}

// Keep notice state independent of the current translation. A language change
// should update a visible notice without rerunning its action.
private enum PlannerNotice {
    case service(ExternalServiceState)
    case unknownResult, expired, cannotOpenCopy, declined, alreadyRecorded, unknownBooking
    case multipleMatches, checkFields, cannotReadCopy, createTrip, checkDates
    case inboxUnavailable, partialResults, noMail, alreadyLinked, saved

    @MainActor func text(in language: AppLanguage) -> String {
        switch self {
        case .service(let state): state.message
        case .unknownResult:
            L10n.text("Check the result and reload before trying again.",
                      id: "component.collaboration.unknownResult", language: language)
        case .expired:
            L10n.text("The temporary comparison expired. Choose a source again.",
                      id: "component.collaboration.expired", language: language)
        case .cannotOpenCopy:
            L10n.text("Couldn’t open that copy. Choose a local UTF-8 text file.",
                      id: "component.collaboration.cannotOpenCopy", language: language)
        case .declined:
            L10n.text("Declined.", id: "component.collaboration.declined", language: language)
        case .alreadyRecorded:
            L10n.text("Already recorded. Nothing changed.", id: "component.collaboration.alreadyRecorded", language: language)
        case .unknownBooking:
            L10n.text("No matching booking. Check the trip.", id: "component.collaboration.unknownBooking", language: language)
        case .multipleMatches:
            L10n.text("Multiple matches. Select one booking manually.",
                      id: "component.collaboration.multipleMatches", language: language)
        case .checkFields:
            L10n.text("Check the confirmation fields and time zones or enter them manually.",
                      id: "component.collaboration.checkFields", language: language)
        case .cannotReadCopy:
            L10n.text("Couldn’t read that copy. Choose another local UTF-8 text file.",
                      id: "component.collaboration.cannotReadCopy", language: language)
        case .createTrip:
            L10n.text("Create a trip in Itinerary first.", id: "component.collaboration.createTrip", language: language)
        case .checkDates:
            L10n.text("Check the UTC dates and the 31-day limit.", id: "component.collaboration.checkDates", language: language)
        case .inboxUnavailable:
            L10n.text("Inbox unavailable. Check access and try later.",
                      id: "component.collaboration.inboxUnavailable", language: language)
        case .partialResults:
            L10n.text("Partial results. Narrow the date range.",
                      id: "component.collaboration.partialResults", language: language)
        case .noMail:
            L10n.text("No matching mail.", id: "component.collaboration.noMail", language: language)
        case .alreadyLinked:
            L10n.text("Already linked. Check the existing calendar event.",
                      id: "component.collaboration.alreadyLinked", language: language)
        case .saved:
            L10n.text("Saved. Reload to review the updated record.", id: "component.collaboration.saved", language: language)
        }
    }
}

private struct TravelPlanner: View {
    let workspace: Workspace
    let client: ComponentClient
    let itinerary: Value
    let epoch: UUID
    @Environment(\.dismiss) private var dismiss
    @ViewState private var trips: [Value] = []
    @ViewState private var items: [Value] = []
    @ViewState private var revision: Int?
    @ViewState private var trip = ""
    @ViewState private var item = ""
    @ViewState private var owner = ""
    @ViewState private var account = ""
    @ViewState private var after = ""
    @ViewState private var before = ""
    @ViewState private var messages: [Value] = []
    @ViewState private var draft: ReservationCandidate.Preview?
    @ViewState private var chosenFile = false
    @ViewState private var weather = ""
    @ViewState private var maps = ""
    @ViewState private var notice: PlannerNotice?
    @ViewState private var work: Task<Void, Never>?
    @ViewState private var reviewingAction = false
    @ViewState private var waiting: Value?
    @ViewState private var formReceipt: UUID?
    @ViewState private var reopenedResult: String?
    @ViewState private var reviewing: Value?
    @ViewState private var purpose: Purpose?
    @ViewState private var expiry = UUID()
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    @ViewState private var discard: Bool?

    private var exitBlocked: Bool {
        reviewingAction || waiting != nil || chosenFile || blocked || discard != nil
    }

    private func close() {
        guard !exitBlocked else { return }
        if dirty { discard = true } else { dismiss() }
    }

    enum Purpose { case openMail, saveBooking, saveEvent }

    private var language: AppLanguage {
        AppLanguage.match(client.componentPreferences ?? ComponentCopy.preferred)
    }

    private var current: Bool {
        client.epoch == epoch && workspace.isConnected && workspace.connectionError == nil &&
        !workspace.hasPendingTransition && client.collaborationSource(itinerary, component:"travel", entry:"itinerary")
    }
    private func sources(_ component: String, _ entries: [String]) -> [Value] {
        client.pages("view").filter { page in
            entries.contains { client.collaborationSource(page, component: component, entry: $0) }
        }
    }
    private var mail: [Value] { sources("email", ["fastmail","outlook","imap","icloud"]) }
    private var mailbox: Value? { mail.first { $0.fieldID == account } }
    private var selected: Value? { items.first { $0.fieldID == item && $0.text("trip") == trip } }
    private var departure: TravelEvent? {
        guard let selected, let connector = UUID(uuidString: itinerary.text("connector")) else { return nil }
        return TravelEvent(item: selected, connector: connector)
    }
    private var day: String? {
        guard let selected, selected.text("start").count >= 10 else { return nil }
        return String(selected.text("start").prefix(10))
    }

    var body: some View {
        VStack(alignment:.leading, spacing:12) {
            HStack {
                Text(L10n.text("Plan a trip",
                               id: "component.collaboration.title", language: language)).desktopUIFont(.title2, weight:.semibold)
                if work != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.text("Done", language: language), action: close).keyboardShortcut(.cancelAction)
                    .disabled(exitBlocked)
            }
            if let notice { Text(verbatim: notice.text(in: language)).foregroundStyle(DesktopSecondary()) }
            if current {
                let ticket = workspace.pageReviews.ticket(for: itinerary, planner: true, in: workspace, client: client)
                if let ticket, waiting == nil {
                    PageReviewLink(workspace: workspace, client: client, ticket: ticket) { review, approved in
                        guard formReceipt == ticket.id, reviewing == review.page, let purpose else { return false }
                        resolve(review.response, page: review.page, purpose: purpose, approved: approved, reopening: review)
                        return true
                    } report: { reopenedResult = $0 }
                    .id(ticket.id)
                    .disabled(work != nil)
                } else if let reopenedResult { Text(verbatim: reopenedResult) }
                ScrollView {
                    VStack(alignment:.leading, spacing:14) {
                        plans
                        if revision != nil && !trip.isEmpty {
                            Divider()
                            booking
                            Divider()
                            calendar
                            Divider()
                            location
                        }
                    }.frame(maxWidth:.infinity, alignment:.leading)
                }.disabled(work != nil || waiting != nil || ticket != nil)
            }
        }
        .padding(20).frame(minWidth:460, idealWidth:600, maxWidth:720, minHeight:400, idealHeight:575)
        .buttonStyle(.desktopFlat)
        .background {
            // Inbox dates are filters. Only an actionable booking or an
            // unsaved edit inside an embedded form needs a discard decision.
            Color.clear
                .preference(key: SettingsDraftKey.self, value: revision.flatMap { revision in
                    try? draft?.input(revision: revision)
                } != nil)
                .preference(key: SettingsBusyKey.self, value: reviewingAction || waiting != nil || chosenFile)
        }
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $discard) { _ in
            if !reviewingAction && waiting == nil && !chosenFile { dismiss() }
        }
        .modalBackdropDismiss(disabled: exitBlocked) { close() }
        .privacySensitive()
        .environment(\.selectionSource, Value.null)
        .onChange(of: current) { if !$1 { dismiss() } }
        .onDisappear { work?.cancel(); clearMail(); items = []; trips = [] }
        .task(id: expiry) {
            guard !messages.isEmpty || draft != nil else { return }
            try? await Task.sleep(for: .seconds(180))
            if !Task.isCancelled {
                clearMail()
                notice = .expired
            }
        }
        .fileImporter(isPresented: $chosenFile, allowedContentTypes: [.plainText]) { result in
            guard current else { return }
            guard case .success(let file) = result else {
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                    notice = .cannotOpenCopy
                }
                return
            }
            clearMail()
            launch(kind: .file) {
                let scoped = file.startAccessingSecurityScopedResource()
                defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                let attributes = try file.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                      (attributes.fileSize ?? Int.max) <= 65536 else { throw ReservationCandidate.Problem.incomplete }
                let reader = try FileHandle(forReadingFrom: file)
                defer { try? reader.close() }
                guard let bytes = try reader.read(upToCount: 65537),
                      let text = String(data:bytes,encoding:.utf8) else { throw ReservationCandidate.Problem.incomplete }
                try compare(text, source:.independentCopy)
            }
        }
        .sheet(isPresented:Binding(get:{ waiting != nil }, set:{ if !$0 { waiting = nil } })) {
            if let request = waiting, let page = reviewing, let purpose {
                ComponentApprovalSheet(source:client.pagePresentation(page).label, approval:request, waiting:$waiting,
                    devices:DecisionDevices(request).labels(in: workspace, reviewing: true)) { review, approved in
                    resolve(review, page: page, purpose: purpose, approved: approved)
                }
                .interactiveDismissDisabled()
                .task {
                    guard let reply = await client.pickup(request, binding:page, visible:{ current && waiting == request }),
                          current, waiting == request else { return }
                    waiting = nil
                    if reply.text("status") == "unknown" { notice = .unknownResult; return }
                    if let id = formReceipt { workspace.pageReviews.clear(id) }
                    formReceipt = nil
                    launch { try finish(reply, purpose: purpose) }
                }
                .id(request.text("approval"))
            }
        }
    }

    @ViewBuilder private var plans: some View {
        let loadTitle = trips.isEmpty
            ? L10n.text("Load active trips", id: "component.collaboration.loadTrips", language: language)
            : L10n.text("Reload", language: language)
        Button(loadTitle) {
            launch(kind: .read) { try await loadTrips() }
        }.buttonStyle(.desktopFlatProminent)
        if !trips.isEmpty {
            DesktopPicker(L10n.text("Trip", id: "component.collaboration.trip", language: language), selection: $trip, options:
                [.init("", "—")] + trips.map { .init($0.fieldID, $0.text("title")) })
            .onChange(of: trip) { _, choice in
                clearMail()
                item = ""; items = []; revision = nil; maps = ""; weather = ""
                if !choice.isEmpty { launch(kind: .read) { try await loadItems(choice) } }
            }
        }
        if !items.isEmpty {
            let available = items.filter { $0.text("status") != "cancelled" && !$0.text("start").isEmpty }
            let language = self.language
            let options = available.map { item in
                let title = item.text("title")
                let start = item.text("start")
                let label = L10n.text("\(title) (\(start))", id: "component.collaboration.itemSummary", language: language)
                return DesktopOption(item.fieldID, label)
            }
            DesktopPicker(L10n.text("Departure or stay", id: "component.collaboration.item", language: language),
                          selection: $item, options: [.init("", "—")] + options)
            .onChange(of: item) { weather = ""; maps = ""; owner = "" }
        }
    }

    @ViewBuilder private var booking: some View {
        Text(L10n.text("Booking changes",
                       id: "component.collaboration.bookingChanges", language: language)).desktopUIFont(.headline)
        Text(L10n.text("Choose one inbox and a UTC date range, up to 31 days. Mail is temporary. Gmail is excluded.",
                       id: "component.collaboration.mailScope", language: language)).foregroundStyle(DesktopSecondary())
        if !mail.isEmpty {
            sourcePicker(L10n.text("Inbox",
                                   id: "component.collaboration.inbox", language: language), pages:mail, selection:$account)
                .onChange(of:account) { clearMail() }
            if let mailbox {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)]) {
                    TextField(L10n.text("From YYYY-MM-DD",
                                        id: "component.collaboration.fromDate", language: language), text: $after).desktopInput()
                    TextField(L10n.text("Before YYYY-MM-DD",
                                        id: "component.collaboration.beforeDate", language: language), text: $before).desktopInput()
                }.onChange(of:[after,before]) { clearMail() }
                Button(L10n.text("Find mail", id: "component.collaboration.findMail", language: language)) {
                    launch(kind: .read) { try await find(mailbox) }
                }
                ForEach(messages, id:\.fieldID) { message in
                    Button {
                        launch {
                            guard let id = message["id"], let version = message["version"] else { throw ServerError.invalidResponse }
                            try await review(mailbox, action:"open", operation:"open",
                                             input:.object(["id":id,"version":version]), purpose:.openMail)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: message.text("subject")).fixedSize(horizontal: false, vertical: true)
                            Text(verbatim: message.text("sender")).desktopUIFont(.callout)
                            Text(verbatim: message.text("date")).desktopUIFont(.caption)
                        }.multilineTextAlignment(.leading)
                    }
                }
            }
        } else {
            Text(L10n.text("No eligible mailbox. You can still enter a booking by hand.",
                           id: "component.collaboration.noInbox", language: language))
        }
        Button(L10n.text("Choose a text copy…",
                         id: "component.collaboration.chooseCopy", language: language)) { chosenFile = true }
        Text(L10n.text("Use a UTF-8 file up to 64 KiB that you may keep. Review changes before saving them to this trip.",
                       id: "component.collaboration.copyScope", language: language))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        if let draft, let revision {
            ForEach(draft.changes, id: \.field) { change in
                bookingChange(change)
            }
            if let input = try? draft.input(revision:revision) {
                Button(L10n.text("Review one booking", id: "component.collaboration.reviewBooking", language: language)) {
                    launch {
                        try await review(itinerary, action:draft.updating ? "edititem" : "saveitem",
                                         operation:"saveitem", input:input, purpose:.saveBooking)
                    }
                }
            } else {
                Text(L10n.text("Temporary comparison only. No copy will be saved.",
                               id: "component.collaboration.temporaryOnly", language: language)).foregroundStyle(DesktopSecondary())
            }
        }
    }

    private func bookingChange(_ change: ReservationCandidate.Change) -> some View {
        let language = self.language
        let field = switch change.field {
        case .code: L10n.text("Booking reference", id: "component.collaboration.bookingReference", language: language)
        case .title: L10n.text("Title", id: "component.collaboration.tripTitle", language: language)
        case .from: L10n.text("From", id: "component.collaboration.origin", language: language)
        case .to: L10n.text("To", id: "component.collaboration.destination", language: language)
        case .start: L10n.text("Departure", id: "component.collaboration.departure", language: language)
        case .zone: L10n.text("Departure time zone", id: "component.collaboration.departureZone", language: language)
        case .end: L10n.text("Arrival", id: "component.collaboration.arrival", language: language)
        case .endZone: L10n.text("Arrival time zone", id: "component.collaboration.arrivalZone", language: language)
        case .status: L10n.text("Status", id: "component.collaboration.status", language: language)
        }
        func display(_ value: String) -> String {
            guard change.field == .status else { return value }
            return switch value {
            case "confirmed": L10n.text("Confirmed", id: "component.collaboration.confirmed", language: language)
            case "cancelled": L10n.text("Cancelled", id: "component.collaboration.cancelled", language: language)
            default: value
            }
        }
        return VStack(alignment: .leading, spacing: 4) {
            if let before = change.before {
                Text(verbatim: field).desktopUIFont(.body, weight: .medium)
                ReviewField(title: L10n.text("Current", id: "component.collaboration.currentValue", language: language),
                            value: display(before))
                ReviewField(title: L10n.text("Proposed", id: "component.collaboration.proposedValue", language: language),
                            value: display(change.after))
            } else {
                ReviewField(title: field, value: display(change.after))
            }
        }
    }

    @ViewBuilder private var calendar: some View {
        Text(L10n.text("Calendar", id: "component.collaboration.calendar", language: language)).desktopUIFont(.headline)
        if let departure {
            ReviewField(title: L10n.text("Departure", id: "component.collaboration.departure", language: language),
                        value: departure.date + " " + departure.time + " " + departure.zone)
            ForEach(sources("calendar",["calendar"]), id:\.fieldID) { page in
                Button(L10n.text("Review in \(client.pagePresentation(page).label)",
                                 id: "component.collaboration.reviewIn", language: language)) {
                    launch { try await add(departure, to: page) }
                }
            }
            let areas = workspace.state.areas.filter { $0.id != client.area }
            DesktopPicker(L10n.text("Request in another Area",
                                    id: "component.collaboration.otherArea", language: language), selection: $owner, options:
                [.init("", "—")] + areas.map { .init($0.id.uuidString, $0.name) })
            if let area = workspace.state.areas.first(where: { $0.id.uuidString == owner }) {
                Text(L10n.text("To use this example, send it yourself in a local chat in this Area. Check the details and any approvals in that chat.",
                               id: "component.collaboration.checkExample", language: language))
                Text(verbatim: TravelRequestExample.text(departure.description, area: area.name, language: language))
                    .textSelection(.enabled)
            }
        } else {
            Text(L10n.text("Choose a confirmed departure with an unambiguous time.",
                           id: "component.collaboration.selectDeparture", language: language))
        }
    }

    private func sourcePicker(_ label: String, pages: [Value], selection: Binding<String>) -> some View {
        let options = pages.map { page in
            let display = client.pagePresentation(page)
            let details = display.sourceSummary.split(separator: "\n").joined(separator: ", ")
            let title = details.isEmpty ? client.entryTitle(page) : details
            return DesktopOption(page.fieldID, title, detail: details.isEmpty ? nil : client.entryTitle(page))
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: label).desktopUIFont(.body)
            DesktopPicker(label, selection: selection, options: [.init("", "—")] + options, showsLabel: false)
                .modifier(SourceSelectionName(name: options.first { $0.value == selection.wrappedValue }?.title))
        }
    }

    @ViewBuilder private var location: some View {
        Text(L10n.text("Weather and routes",
                       id: "component.collaboration.weatherAndRoutes", language: language)).desktopUIFont(.headline)
        Text(L10n.text("Choose a configured location. Enter route endpoints in Maps. No itinerary is sent.",
                       id: "component.collaboration.locationScope", language: language)).foregroundStyle(DesktopSecondary())
        let forecasts = sources("weather", ["weather","appleforecast"])
        let routes = sources("maps",["maps"])
        if forecasts.isEmpty && routes.isEmpty {
            Text(L10n.text("Enable Weather or Maps in this Area.",
                           id: "component.collaboration.enableLocation", language: language))
        }
        if !forecasts.isEmpty && day == nil {
            Text(L10n.text("Choose a departure or stay to see a forecast.",
                           id: "component.collaboration.selectForecast", language: language))
        }
        if !forecasts.isEmpty, let day {
            sourcePicker(L10n.text("Weather",
                                   id: "component.collaboration.weather", language: language), pages: forecasts, selection: $weather)
            if let source = forecasts.first(where: { $0.fieldID == weather }) {
                if client.usesAppleWeather(source) {
                    ComponentWeatherPanel(workspace:workspace, client:client, binding:source,
                        alias:client.entryTitle(source), navigate:{ _ in false }, requestedDay:day)
                        .id(source.fieldID)
                } else {
                    ComponentPanel(workspace:workspace,client:client,binding:source,alias:client.entryTitle(source),
                        label:client.pagePresentation(source).label,inbox:nil,navigate:{ _ in false },
                        daySelection:.constant(nil), requestedDay:day).id(source.fieldID)
                }
            }
        }
        if !routes.isEmpty {
            sourcePicker(L10n.text("Maps",
                                   id: "component.collaboration.maps", language: language), pages: routes, selection: $maps)
            if let source = routes.first(where: { $0.fieldID == maps }), client.mapConnector(for:source) != nil {
                ComponentMapPanel(workspace:workspace, client:client, binding:source, title:client.entryTitle(source))
                    .id(source.fieldID)
            }
        }
    }
}

private extension TravelPlanner {
    enum RequestKind { case read, file, review }

    func launch(kind: RequestKind = .review, _ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, current else { return }
        notice = nil
        reviewingAction = kind == .review
        work = Task { @MainActor in
            defer { work = nil; reviewingAction = false }
            do {
                try Task.checkCancellation()
                try await action()
            } catch is CancellationError {
                return
            } catch let error as ReservationCandidate.Problem {
                switch error {
                case .duplicate: notice = .alreadyRecorded
                case .unknownBooking: notice = .unknownBooking
                case .ambiguous: notice = .multipleMatches
                default: notice = .checkFields
                }
            } catch {
                guard !Task.isCancelled else { return }
                switch kind {
                case .review:
                    notice = .unknownResult
                    item = ""; trip = ""; revision = nil; items = []; trips = []; clearMail()
                case .read:
                    notice = .service(ExternalServiceState.classify(error) ?? .unavailable)
                case .file:
                    notice = .cannotReadCopy
                }
            }
        }
    }

    func clearMail() {
        messages = []
        draft = nil
        expiry = UUID()
    }

    func compare(_ text: String, source: ReservationCandidate.Source) throws {
        draft = nil
        let candidate = try ReservationCandidate(text, source:source)
        draft = try candidate.preview(trip:trip,items:items)
        expiry = UUID()
    }

    func read(_ page: Value, source: String, operation: String, input: Value) async throws -> Value {
        guard current else { throw CancellationError() }
        let reply = try await client.pageRequest("invoke",binding:page,fields:[
            "requestID":.string(UUID().uuidString), "source":.string(source), "operation":.string(operation),
            "readOnly":.bool(true), "input":input
        ])
        guard current, reply.text("status") == "ok", let data = reply["data"] else { throw ServerError.invalidResponse }
        return data
    }

    func loadTrips() async throws {
        trip = ""; item = ""; owner = ""; revision = nil; trips = []; items = []; clearMail()
        let result = try await read(itinerary,source:"trips",operation:"trips",
            input:.object(["limit":.number(500),"sort":.string("title")]))
        guard let all = result["items"]?.arrayValue else { throw ServerError.invalidResponse }
        guard result["total"]?.intValue == all.count else { throw ServerError.invalidResponse }
        trips = all.filter { !$0.flag("archived") }
        if trips.isEmpty { notice = .createTrip }
    }

    func loadItems(_ choice: String) async throws {
        let result = try await read(itinerary,source:"items",operation:"items",
            input:.object(["limit":.number(500),"filter":.object(["trip":.string(choice)])]))
        guard let all = result["items"]?.arrayValue else { throw ServerError.invalidResponse }
        guard trip == choice, result["total"]?.intValue == all.count,
              all.allSatisfy({ $0.text("trip") == choice }) else { throw ServerError.invalidResponse }
        guard let version = result["revision"]?.intValue else { throw ServerError.invalidResponse }
        items = all
        revision = version
    }

    func find(_ page: Value) async throws {
        clearMail()
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withFullDate]
        guard let start = format.date(from:after), let end = format.date(from:before),
              format.string(from:start) == after, format.string(from:end) == before,
              (86400...2678400).contains(end.timeIntervalSince(start)) else {
            notice = .checkDates
            return
        }
        let result = try await read(page,source:"inbox",operation:"inbox",
            input:.object(["after":.string(after),"before":.string(before)]))
        guard page == mailbox, ["ok","empty","partial"].contains(result.text("status")) else {
            notice = .inboxUnavailable
            return
        }
        guard let results = result["items"]?.arrayValue else { throw ServerError.invalidResponse }
        messages = results
        expiry = UUID()
        if result.text("status") == "partial" || !result.text("next").isEmpty {
            notice = .partialResults
        } else if messages.isEmpty { notice = .noMail }
    }

    func add(_ departure: TravelEvent, to page: Value) async throws {
        let result = try await read(page,source:"rows",operation:"list",
            input:.object(["limit":.number(1),"ids":.array([.string(departure.eventID)])]))
        guard let revision = result["revision"] else { throw ServerError.invalidResponse }
        guard let existing = result["items"]?.arrayValue else { throw ServerError.invalidResponse }
        if !existing.isEmpty {
            notice = .alreadyLinked
            return
        }
        try await review(page,action:"new",operation:"commit",
                         input:.object(["revision":revision,"records":.array([departure.record])]),purpose:.saveEvent)
    }

    func review(_ page: Value, action: String, operation: String, input: Value, purpose: Purpose) async throws {
        guard current else { throw CancellationError() }
        var fields: ComponentClient.Payload = [
            "requestID":.string(UUID().uuidString), "source":.string(action), "operation":.string(operation),
            "readOnly":.bool(false), "input":input
        ]
        if purpose == .openMail { draft = nil }
        if purpose == .saveEvent {
            guard let connector = client.selectionConnector(for:itinerary),
                  let package = client.installations.first(where:{ $0["id"] == itinerary["installation"] }),
                  let workspaceID = client.catalog?["workspaceID"], let generation = package["generation"],
                  let version = connector["version"], let pageVersion = itinerary["version"] else {
                throw ServerError.invalidResponse
            }
            fields["selectionSource"] = .object(["workspace":workspaceID,"generation":generation,
                "page":.string(itinerary.fieldID),"version":pageVersion,
                "connector":.string(connector.fieldID),"connectorVersion":version])
        }
        let reply = try await client.pageRequest("invoke",binding:page,fields:fields)
        guard current, PageReviewBookmarks.matches(reply, requestID: fields["requestID"],
                                                   operation: operation, readOnly: false) else {
            throw ServerError.invalidResponse
        }
        self.purpose = purpose
        reviewing = page
        reopenedResult = nil
        workspace.pageReviews.hold(reply, source: itinerary, target: page, planner: true, in: workspace, client: client)
        formReceipt = UUID(uuidString: reply.text("approval"))
        waiting = reply
    }

    private func resolve(_ review: Value, page: Value, purpose: Purpose, approved: Bool,
                         reopening: PageReviewBookmarks.Review? = nil) {
        launch {
            guard let id = review["approval"], let key = UUID(uuidString: review.text("approval")) else {
                throw ServerError.invalidResponse
            }
            if let reopening {
                guard current, formReceipt == key, reviewing == page,
                      workspace.pageReviews.claim(reopening, in: workspace, client: client) else { return }
            } else {
                guard workspace.pageReviews.claim(key, source: itinerary, planner: true, in: workspace, client: client) else { return }
            }
            defer { workspace.pageReviews.clear(key) }
            formReceipt = nil
            var fields: ComponentClient.Payload = ["approval":id, "allow":.bool(approved)]
            fields["reviewDigest"] = review["reviewDigest"]
            let response = try await client.pageRequest("approve", binding: page, fields: fields)
            guard approved else { notice = .declined; return }
            try finish(response, purpose: purpose)
        }
    }

    func finish(_ response: Value, purpose: Purpose) throws {
        guard current, response.text("status") == "ok", var data = response["data"] else { throw ServerError.invalidResponse }
        if purpose == .openMail {
            guard data.text("status") == "ok", mailbox == reviewing else { throw ServerError.invalidResponse }
            let preview = try ComponentContentPreview(output:&data, epoch:epoch)
            let lines = preview.blocks.compactMap { block -> String? in
                switch block {
                case .text(let text), .item(let text): return text
                default: return nil
                }
            }
            try compare(lines.joined(separator:"\n"),source:.privatePreview)
        } else {
            guard data["changed"]?.intValue == 1, data["revision"]?.intValue != nil else { throw ServerError.invalidResponse }
            clearMail()
            notice = .saved
            if purpose == .saveBooking { trip = ""; items = []; revision = nil }
        }
    }
}

struct ForecastCoverage: View {
    let day: String
    let dates: [String]
    var body: some View {
        if !dates.contains(day) {
            Text(verbatim: L10n.text("\(day) is outside this forecast.", id: "component.collaboration.outsideForecast"))
                .foregroundStyle(DesktopWarning())
        } else { Text(verbatim:day).desktopUIFont(.headline) }
    }
}

/// Copyable text only. No lookup, calendar write or approval is requested here.
enum TravelRequestExample {
    static func text(_ departure: String, area: String, language: AppLanguage) -> String {
        L10n.text("Add travel event \(departure) to \(area) calendar",
                  id: "component.collaboration.travelExample", language: language)
    }
}
