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
            Button(ComponentCopy.prefersLegacyChinese ? "与其他组件一起规划" : "Plan with other components") {
                presented = true
            }
            .buttonStyle(.desktopFlat)
            .sheet(isPresented: $presented) {
                TravelPlanner(workspace: workspace, client: client, itinerary: binding, epoch: client.epoch)
            }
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
    @ViewState private var notice = ""
    @ViewState private var work: Task<Void, Never>?
    @ViewState private var reviewingAction = false
    @ViewState private var waiting: Value?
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

    private var zh: Bool {
        ComponentCopy.order(client.componentPreferences ?? ComponentCopy.preferred)
            .first(where: { ["zh-Hans","en"].contains($0) }) == "zh-Hans"
    }
    private func title(_ english: String, _ chinese: String) -> String { zh ? chinese : english }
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
    private var unknown: String {
        title("Check Activity and reload before trying again.", "请先核对活动记录并重新加载，再决定是否重试。")
    }

    var body: some View {
        VStack(alignment:.leading, spacing:12) {
            HStack {
                Text(title("Plan a trip", "行程协作")).desktopUIFont(.title2, weight:.semibold)
                if work != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.text("Done"), action: close).keyboardShortcut(.cancelAction)
                    .disabled(exitBlocked)
            }
            if !notice.isEmpty { Text(verbatim:notice).foregroundStyle(DesktopSecondary()) }
            if current {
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
                }.disabled(work != nil || waiting != nil)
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
                notice = title("The temporary comparison expired. Choose a source again.", "临时比较已过期，请重新选择来源。")
            }
        }
        .fileImporter(isPresented: $chosenFile, allowedContentTypes: [.plainText]) { result in
            guard current else { return }
            guard case .success(let file) = result else {
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                    notice = title("Couldn’t open that copy. Choose a local UTF-8 text file.", "无法打开副本，请选择本机 UTF-8 文本文件。")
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
                    launch {
                        guard let id = review["approval"] else { throw ServerError.invalidResponse }
                        let response = try await client.pageRequest("approve",binding:page,
                            fields:["approval":id,"allow":.bool(approved)])
                        guard approved else { notice = title("Declined.", "已拒绝。"); return }
                        try finish(response, purpose: purpose)
                    }
                }
                .interactiveDismissDisabled()
                .task {
                    guard let reply = await client.pickup(request, binding:page, visible:{ current && waiting == request }),
                          current, waiting == request else { return }
                    waiting = nil
                    launch { try finish(reply, purpose: purpose) }
                }
                .id(request.text("approval"))
            }
        }
    }

    @ViewBuilder private var plans: some View {
        Button(trips.isEmpty ? title("Load active trips", "载入未归档行程") : L10n.text("Reload")) {
            launch(kind: .read) { try await loadTrips() }
        }.buttonStyle(.desktopFlatProminent)
        if !trips.isEmpty {
            DesktopPicker(title("Trip", "行程"), selection: $trip, options:
                [.init("", "—")] + trips.map { .init($0.fieldID, $0.text("title")) })
            .onChange(of: trip) { _, choice in
                clearMail()
                item = ""; items = []; revision = nil; maps = ""; weather = ""
                if !choice.isEmpty { launch(kind: .read) { try await loadItems(choice) } }
            }
        }
        if !items.isEmpty {
            let available = items.filter { $0.text("status") != "cancelled" && !$0.text("start").isEmpty }
            DesktopPicker(title("Departure or stay", "出发或住宿"), selection: $item, options:
                [.init("", "—")] + available.map { .init($0.fieldID, $0.text("title") + " (" + $0.text("start") + ")") })
            .onChange(of: item) { weather = ""; maps = ""; owner = "" }
        }
    }

    @ViewBuilder private var booking: some View {
        Text(title("Booking changes", "预订变更")).desktopUIFont(.headline)
        Text(title("Choose one inbox and a UTC date range, up to 31 days. Mail is temporary. Gmail is excluded.",
                   "选择一个收件箱和不超过 31 天的 UTC 日期范围。邮件只供临时比较，不含 Gmail。")).foregroundStyle(DesktopSecondary())
        if !mail.isEmpty {
            sourcePicker(title("Inbox","收件箱"), pages:mail, selection:$account)
                .onChange(of:account) { clearMail() }
            if let mailbox {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)]) {
                    TextField(title("From YYYY-MM-DD", "起日 YYYY-MM-DD"),text:$after).desktopInput()
                    TextField(title("Before YYYY-MM-DD", "止日（不含）YYYY-MM-DD"),text:$before).desktopInput()
                }.onChange(of:[after,before]) { clearMail() }
                Button(title("Find mail", "查邮件")) { launch(kind: .read) { try await find(mailbox) } }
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
        } else { Text(title("No eligible mailbox. You can still enter a booking by hand.", "没有可用的邮箱。仍可手填预订。")) }
        Button(title("Choose a text copy…", "选择文本副本…")) { chosenFile = true }
        Text(title("Use a UTF-8 file up to 64 KiB that you may keep. Review changes before saving them to this trip.",
                   "请选择你有权保留的 UTF-8 文本文件，最大 64 KiB。复核变更后才会保存到本行程。"))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        if let draft, let revision {
            ForEach(draft.changes, id: \.field) { change in
                bookingChange(change)
            }
            if let input = try? draft.input(revision:revision) {
                Button(title("Review one booking", "复核此预订")) {
                    launch {
                        try await review(itinerary, action:draft.updating ? "edititem" : "saveitem",
                                         operation:"saveitem", input:input, purpose:.saveBooking)
                    }
                }
            } else {
                Text(title("Temporary comparison only. No copy will be saved.", "仅临时比较，不会保存副本。")).foregroundStyle(DesktopSecondary())
            }
        }
    }

    private func bookingChange(_ change: ReservationCandidate.Change) -> some View {
        let field = switch change.field {
        case .code: title("Booking reference", "预订号")
        case .title: title("Title", "行程名称")
        case .from: title("From", "出发地")
        case .to: title("To", "目的地")
        case .start: title("Departure", "出发时间")
        case .zone: title("Departure time zone", "出发时区")
        case .end: title("Arrival", "到达时间")
        case .endZone: title("Arrival time zone", "到达时区")
        case .status: title("Status", "状态")
        }
        func display(_ value: String) -> String {
            guard change.field == .status else { return value }
            return switch value {
            case "confirmed": title("Confirmed", "已确认")
            case "cancelled": title("Cancelled", "已取消")
            default: value
            }
        }
        return VStack(alignment: .leading, spacing: 4) {
            if let before = change.before {
                Text(verbatim: field).desktopUIFont(.body, weight: .medium)
                ReviewField(title: title("Current", "当前值"), value: display(before))
                ReviewField(title: title("Proposed", "拟改为"), value: display(change.after))
            } else {
                ReviewField(title: field, value: display(change.after))
            }
        }
    }

    @ViewBuilder private var calendar: some View {
        Text(title("Calendar", "日历")).desktopUIFont(.headline)
        if let departure {
            ReviewField(title: title("Departure", "出发时间"), value: departure.date + " " + departure.time + " " + departure.zone)
            ForEach(sources("calendar",["calendar"]), id:\.fieldID) { page in
                Button(title("Review in ", "复核并添加到 ") + client.pagePresentation(page).label) {
                    launch { try await add(departure, to: page) }
                }
            }
            let areas = workspace.state.areas.filter { $0.id != client.area }
            DesktopPicker(title("Request in another Area", "请求其他领域添加"), selection: $owner, options:
                [.init("", "—")] + areas.map { .init($0.id.uuidString, $0.name) })
            if let area = workspace.state.areas.first(where: { $0.id.uuidString == owner }) {
                Text(title("Send this exact request yourself in a local Chat in this Area. Review in the owning conversation.",
                           "请在当前领域的本地对话中亲自发送下列请求，再到归属对话审批。"))
                Text(verbatim:departure.command(area:area.name,chinese:zh)).textSelection(.enabled)
            }
        } else { Text(title("Choose a confirmed departure with an unambiguous time.", "请选择时间明确、已确认的出发行程。")) }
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
        Text(title("Weather and routes", "天气与路线")).desktopUIFont(.headline)
        Text(title("Choose a configured location. Enter route endpoints in Maps. No itinerary is sent.",
                   "请选择已配置的地点，在地图中输入起终点。不会发送行程。")).foregroundStyle(DesktopSecondary())
        let forecasts = sources("weather", ["weather","appleforecast"])
        let routes = sources("maps",["maps"])
        if forecasts.isEmpty && routes.isEmpty {
            Text(title("Enable Weather or Maps in this Area.", "请在此领域启用天气或地图。"))
        }
        if !forecasts.isEmpty && day == nil {
            Text(title("Choose a departure or stay to see a forecast.", "请选择出发或住宿日期，再查看预报。"))
        }
        if !forecasts.isEmpty, let day {
            sourcePicker(title("Weather","天气"),pages:forecasts,selection:$weather)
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
            sourcePicker(title("Maps","地图"),pages:routes,selection:$maps)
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
        notice = ""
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
                case .duplicate: notice = title("Already recorded. Nothing changed.", "已记录，无变更。")
                case .unknownBooking: notice = title("No matching booking. Check the trip.", "没有匹配的预订，请检查行程。")
                case .ambiguous: notice = title("Multiple matches. Select one booking manually.", "匹配项不唯一，请手工选择。")
                default: notice = title("Check the confirmation fields and time zones or enter them manually.", "请核对确认单字段和时区，或手工填写。")
                }
            } catch {
                guard !Task.isCancelled else { return }
                switch kind {
                case .review:
                    notice = unknown
                    item = ""; trip = ""; revision = nil; items = []; trips = []; clearMail()
                case .read:
                    notice = ExternalServiceState.operationError(error)
                case .file:
                    notice = title("Couldn’t read that copy. Choose another local UTF-8 text file.",
                                   "无法读取副本，请选择另一个本机 UTF-8 文本文件。")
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
        if trips.isEmpty { notice = title("Create a trip in Itinerary first.", "请先在行程页面新建行程。") }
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
            notice = title("Check the UTC dates and the 31-day limit.", "请核对 UTC 日期，最多 31 天。")
            return
        }
        let result = try await read(page,source:"inbox",operation:"inbox",
            input:.object(["after":.string(after),"before":.string(before)]))
        guard page == mailbox, ["ok","empty","partial"].contains(result.text("status")) else {
            notice = title("Inbox unavailable. Check access and try later.", "收件箱不可用，请检查权限后稍后重试。")
            return
        }
        guard let results = result["items"]?.arrayValue else { throw ServerError.invalidResponse }
        messages = results
        expiry = UUID()
        if result.text("status") == "partial" || !result.text("next").isEmpty {
            notice = title("Partial results. Narrow the date range.", "仅显示部分结果，请缩小日期范围。")
        } else if messages.isEmpty { notice = title("No matching mail.", "没有匹配的邮件。") }
    }

    func add(_ departure: TravelEvent, to page: Value) async throws {
        let result = try await read(page,source:"rows",operation:"list",
            input:.object(["limit":.number(1),"ids":.array([.string(departure.eventID)])]))
        guard let revision = result["revision"] else { throw ServerError.invalidResponse }
        guard let existing = result["items"]?.arrayValue else { throw ServerError.invalidResponse }
        if !existing.isEmpty {
            notice = title("Already linked. Check the existing calendar event.", "已关联，请核对已有日程。")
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
        guard current, reply.text("status") == "waiting", reply["approval"] == fields["requestID"] else {
            throw ServerError.invalidResponse
        }
        self.purpose = purpose
        reviewing = page
        waiting = reply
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
            notice = title("Saved. Reload to review the updated record.", "已保存，请重新加载查看记录。")
            if purpose == .saveBooking { trip = ""; items = []; revision = nil }
        }
    }
}

struct ForecastCoverage: View {
    let day: String
    let dates: [String]
    var body: some View {
        if !dates.contains(day) {
            Text(verbatim:day + (ComponentCopy.prefersLegacyChinese ? " 不在本次预报范围内。" : " is outside this forecast."))
                .foregroundStyle(DesktopWarning())
        } else { Text(verbatim:day).desktopUIFont(.headline) }
    }
}
