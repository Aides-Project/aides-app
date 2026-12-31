import AidesCore
import SwiftUI

/// A receipt is a server-owned decision, never an invocation to reconstruct or replay.
@MainActor
@Observable
final class ComponentReceiptInbox {
    struct Item: Identifiable, Equatable {
        enum Status: String { case waiting, unknown }
        let id: UUID
        let status: Status
        let operation: String
        let summary: String
        let detail: ComponentJSON?
        let binding: ComponentJSON
        let source: String
        let timestamp: Date?
        let expires: Date?
        let devices: DecisionDevices
        let needsReview: Bool
        let modelRunning: Bool
    }

    struct Review: Identifiable {
        let item: Item
        let summary: String
        let detail: ComponentJSON?
        let digest: String?
        var id: UUID { item.id }
    }

    private let client: ComponentClient
    private let epoch: UUID
    private var snapshot: [Item] = []
    private var inspection = UUID()
    private(set) var hasRead = false
    private var submitted = Set<UUID>()
    private var pendingQuestions = Set<UUID>()
    var servicePending: Set<UUID> { isCurrent ? pendingQuestions : [] }

    func serviceQuestion(_ run: UUID, pending: Bool) {
        guard isCurrent, pendingQuestions.contains(run) != pending else { return }
        if pending { pendingQuestions.insert(run) } else { pendingQuestions.remove(run) }
    }
    private var opened: Review?
    var reviewing: Review? {
        guard let opened, items.contains(opened.item) else { return nil }
        return opened
    }
    private var recent = [ComponentJSON]()
    private var automations = [ComponentJSON]()
    var isCurrent: Bool { client.epoch == epoch }
    var area: UUID? { client.area }
    var project: UUID? { client.project }

    func projectName(in workspace: Workspace) -> String? {
        guard isCurrent, let area = client.area, let project else { return nil }
        return workspace.state.projects.first { $0.id == project && $0.areaID == area }?.name
    }
    var history: [ComponentJSON] { isCurrent ? recent : [] }
    var rules: [ComponentJSON] { isCurrent ? automations : [] }
    private(set) var message: String?
    private(set) var busy = false

    init(client: ComponentClient) {
        self.client = client
        epoch = client.epoch
    }

    var items: [Item] {
        guard client.epoch == epoch else { return [] }
        return snapshot.filter { ($0.expires ?? .distantFuture) > .now }
    }

    /// Resolve display copy on the current client. Neither the localized name
    /// nor the operation ID alone can establish the scope or authorize a review.
    func operationTitle(_ item: Item) -> ReceiptOperationTitle? {
        guard isCurrent else { return nil }
        return ReceiptOperationTitle(item.operation, page: item.binding, client: client)
    }

    func historyTitle(_ row: ComponentJSON) -> String {
        let id = row.text("operation")
        guard isCurrent, let page = client.bindings.first(where: { $0.fieldID == row.text("binding") }),
              page["version"] == row["version"] else { return id }
        return ReceiptOperationTitle(id, page: page, client: client)?.name ?? id
    }

    func discardExpired() {
        snapshot.removeAll { ($0.expires ?? .distantFuture) <= .now }
        if reviewing == nil { opened = nil }
    }

    func reload() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        await read()
    }

    private func read() async {
        defer { if reviewing == nil { opened = nil } }
        guard client.epoch == epoch, let area = client.area, client.revision != nil else {
            recent = []
            automations = []
            snapshot = []
            return
        }
        do {
            var query: ComponentClient.Payload = ["area": .string(area.uuidString)]
            if let project {
                guard client.catalog?.flag("projectActivity") == true else {
                    snapshot = []
                    recent = []
                    automations = []
                    message = L10n.text("Update Aides on the workspace host to review project activity.")
                    return
                }
                query["project"] = .string(project.uuidString)
            }
            func matches(_ row: ComponentJSON, _ page: ComponentJSON) -> Bool {
                guard row["project"] == query["project"] else { return false }
                return page.items("projects").isEmpty || project.map { page.strings("projects").contains($0.uuidString) } == true
            }
            let response = try await client.request(client.catalog?.flag("activity") == true ? "activity" : "receipts", query)
            guard isCurrent, !Task.isCancelled else { return }
            guard let rows = response["items"]?.arrayValue else { throw ServerError.invalidResponse }
            hasRead = true
            let bindings = Dictionary(client.bindings.map { ($0.fieldID, $0) }, uniquingKeysWith: { first, _ in first })
            recent = response.items("recent").compactMap { row in
                guard row.text("area") == area.uuidString, ["ok", "denied", "failed", "cancelled"].contains(row.text("status")),
                      let page = bindings[row.text("binding")], page.flag("enabled"), matches(row, page),
                      ["view", "widget"].contains(page.text("kind")), let version = page["version"]?.intValue,
                      row["version"]?.intValue == version else { return nil }
                let projection = client.pagePresentation(page)
                guard !projection.needsReview else { return nil }
                // The host omits other devices’ arguments and results. Only
                // show the already authorized source for this exact binding.
                return row.updating("source", .string(client.entryTitle(page, localized: false)))
                    .updating("boundSource", .string(projection.sourceSummary))
            }
            automations = response.items("rules").filter { row in
                guard project == nil, row["project"] == nil, row.text("area") == area.uuidString, let source = bindings[row.text("binding")],
                      source.flag("enabled"), source.text("kind") == "connector", source.items("projects").isEmpty,
                      let version = source["version"]?.intValue else { return false }
                return row["version"]?.intValue == version
            }
            var sources = [String: ComponentPagePresentation]()
            var seen = Set<UUID>()
            snapshot = rows.compactMap { row in
                guard let id = UUID(uuidString: row.fieldID), seen.insert(id).inserted,
                      let status = Item.Status(rawValue: row.text("status")),
                      status == .unknown || row["expires"]?.intValue != nil,
                      row.text("area") == area.uuidString, !row.text("operation").isEmpty,
                      !row.text("summary").isEmpty, let version = row["version"]?.intValue,
                      let page = bindings[row.text("binding")],
                      page.flag("enabled"), page["version"]?.intValue == version,
                      ["view", "widget"].contains(page.text("kind")), matches(row, page),
                      project == nil || status != .waiting || row.flag("needsReview"),
                      page["connector"]?.stringValue != nil else { return nil }
                let info = sources[page.fieldID] ?? client.pagePresentation(page)
                sources[page.fieldID] = info
                let devices = DecisionDevices(row)
                guard !info.needsReview, row["needsReview"] == nil || row["needsReview"]?.boolValue != nil,
                      !row.flag("needsReview") || devices.origin != nil else { return nil }
                // A stale waiting snapshot after an interrupted POST is not
                // permission to submit the same decision a second time.
                let unconfirmed = status == .waiting && submitted.contains(id)
                return Item(id: id, status: unconfirmed ? .unknown : status, operation: row.text("operation"), summary: row.appleGatewayNotice ?? row.text("summary"),
                            detail: row.flag("needsReview") ? nil : row["review"], binding: page,
                            source: client.botReviewSource(info.label, binding: page, operation: row.text("operation")),
                            timestamp: row["timestamp"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) },
                            expires: row["expires"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) },
                            devices: devices, needsReview: row.flag("needsReview"),
                            modelRunning: status == .unknown && row.flag("modelRunning"))
            }
        } catch {
            guard isCurrent, !Task.isCancelled else { return }
            hasRead = false
            recent = []
            automations = []
            snapshot = []
            if !Task.isCancelled { message = L10n.error(error.localizedDescription) }
        }
    }

    /// List data is insufficient to approve another device’s request. A
    /// deliberate review fetches the exact presentation and its host digest.
    func inspect(_ item: Item) async {
        guard !busy, item.status == .waiting, items.contains(item) else { return }
        message = nil
        let start = UUID()
        inspection = start
        guard item.needsReview else {
            opened = Review(item: item, summary: item.summary, detail: item.detail, digest: nil)
            return
        }
        busy = true
        opened = nil
        defer { busy = false }
        do {
            let response = try await client.pageRequest("approve", binding: item.binding,
                fields: ["approval": .string(item.id.uuidString), "inspect": .bool(true)])
            guard start == inspection else { return }
            let summary = response.text("summary")
            let digest = response.text("reviewDigest")
            guard items.contains(item), response.text("status") == "waiting",
                  response["approval"] == nil || response.text("approval") == item.id.uuidString,
                  DecisionDevices(response) == item.devices,
                  digest.utf8.count == 64, digest.allSatisfy(\.isHexDigit),
                  OperationReview(summary: summary, detail: response["review"])?.operation == item.operation
            else { throw ServerError.invalidResponse }
            opened = Review(item: item, summary: summary, detail: response["review"], digest: digest)
        } catch {
            guard !Task.isCancelled, isCurrent else { return }
            message = Self.failure(error)
            await read()
        }
    }

    func dismiss() {
        inspection = UUID()
        opened = nil
    }

    private static func failure(_ error: Error) -> String {
        if case ServerError.response(409, _) = error {
            return L10n.text("This approval is no longer pending. Check Activity for the latest result.")
        }
        return L10n.text("Approval unavailable. Check the connection and reload Activity.")
    }

    func cancelModel(_ item: Item) async {
        guard !busy, item.modelRunning, items.contains(item) else { return }
        await submit(item, fields: ["approval": .string(item.id.uuidString), "cancel": .bool(true), "allow": .bool(false)])
    }

    func decide(_ item: Item, allow: Bool, review: Review? = nil) async {
        guard !busy, item.status == .waiting, items.contains(item) else { return }
        var fields: ComponentClient.Payload = ["approval": .string(item.id.uuidString), "allow": .bool(allow)]
        if item.needsReview {
            guard let review, review.item == item, let digest = review.digest,
                  reviewing?.item == item, reviewing?.digest == digest else { return }
            fields["reviewDigest"] = .string(digest)
        }
        await submit(item, fields: fields)
    }

    private func submit(_ item: Item, fields: ComponentClient.Payload) async {
        guard item.modelRunning || submitted.insert(item.id).inserted else { return }
        busy = true
        defer { busy = false }
        opened = nil
        message = nil
        snapshot.removeAll { $0.id == item.id }
        do {
            let response = try await client.pageRequest("approve", binding: item.binding, fields: fields)
            switch response.text("status") {
            case "ok", "denied", "cancelled", "failed":
                if client.catalog?.flag("activity") != true {
                    message = Self.resultLabel(response)
                }
            case "unknown": message = L10n.text("Check the destination before taking further action. Aides will not send this again.")
            default: throw ServerError.invalidResponse
            }
            if let notice = response.appleGatewayNotice { message = notice }
        } catch {
            if !Task.isCancelled {
                message = L10n.text("Check the destination before taking further action. Aides will not send this again.")
            }
        }
        // Even after an ambiguous delivery we only read current receipts.
        await read()
        if isCurrent, history.contains(where: { $0.fieldID == item.id.uuidString }) {
            message = nil
        }
    }

    static func resultLabel(_ row: ComponentJSON) -> String {
        if let notice = row.appleGatewayNotice { return notice }
        switch row.text("status") {
        case "ok": return L10n.text("Completed")
        case "failed": return L10n.text("Failed")
        case "cancelled": return L10n.text("Cancelled")
        case "denied": return L10n.text("Denied")
        default: return L10n.text("Result unknown")
        }
    }
}

/// Operation IDs are local to a connector. Do not interpret verbs or use
/// another installation’s vocabulary, even for an apparently common ID.
struct ReceiptOperationTitle {
    let name: String
    private let id: String
    private let effects: [String]

    @MainActor init?(_ id: String, page: ComponentJSON, client: ComponentClient) {
        let bindings = client.bindings
        let sources = bindings.filter { $0.fieldID == page.text("connector") }
        let packages = client.installations.filter { $0.fieldID == page.text("installation") }
        guard !id.isEmpty, page.flag("enabled"), ["view", "widget"].contains(page.text("kind")),
              bindings.filter({ $0.fieldID == page.fieldID }) == [page],
              !client.pagePresentation(page).needsReview,
              sources.count == 1, let source = sources.first,
              source.strings("operations").contains(where: { $0.utf8.elementsEqual(id.utf8) }),
              packages.count == 1, let package = packages.first, package.canJoinArea,
              let connector = package["connectors"]?[source.text("entry")] else { return nil }
        let matches = connector.items("operations").filter { $0.fieldID.utf8.elementsEqual(id.utf8) }
        guard matches.count == 1, let operation = matches.first, !operation.text("name").trimmed.isEmpty else { return nil }
        let label = ComponentFeatureChoices(row: source, item: package).label(operation)
        guard !label.trimmed.isEmpty, label != id else { return nil }
        self.id = id
        name = label
        effects = operation.strings("effects")
    }

    func matches(_ fields: OperationReview) -> Bool {
        fields.operation.utf8.elementsEqual(id.utf8) && Set(fields.effects) == Set(effects)
    }
}

struct ComponentApprovalSheet: View {
    let source: String
    let summary: String
    let detail: ComponentJSON?
    var devices: [String] = []
    var presenter: WorkspacePresentation? = nil
    var expires: Date? = nil
    var operationTitle: ReceiptOperationTitle? = nil
    var project: String? = nil
    var cancelEffect: ReviewCancelEffect = .deny
    let decide: (Bool?) -> Void
    @ViewState private var submission = ReviewSubmission()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(L10n.text("Review operation"), systemImage: "checkmark.shield")
                .desktopUIFont(.body, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let project { ReviewField(title: L10n.text("Project"), value: project) }
                    let fields = OperationReview(summary: summary, detail: detail)
                    if let fields {
                        if let operationTitle, operationTitle.matches(fields) {
                            reviewField("Operation", operationTitle.name)
                        } else {
                            reviewField("Operation", fields.operation)
                        }
                        reviewField("Effects", fields.effects.map(OperationReview.label).joined(separator: "\n"))
                        reviewField("Destination", fields.destination)
                        reviewField("Account", fields.account)
                        if !fields.account.isEmpty && !devices.isEmpty {
                            Text(L10n.text("Connected account credentials stay on the workspace host."))
                                .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                        }
                    }
                    DecisionLabels(lines: devices)
                    if let expires { ActivityExpiry(date: expires) }
                    reviewField("Source", source)
                    Divider()
                    if let fields {
                        reviewField("Resources", fields.resources.joined(separator: "\n"))
                        reviewField("Content", fields.arguments == "{}" ? L10n.text("No additional parameters") : fields.arguments)
                        DisclosureGroup(L10n.text("Original request summary")) {
                            Text(verbatim: summary).desktopCodeFont().fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(L10n.text("Operation, effects, destination and content")).desktopUIFont(.headline)
                        Text(verbatim: summary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 16)
                .textSelection(.enabled)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text(cancelEffect.notice)).desktopUIFont(.callout)
                    .foregroundStyle(ReviewSecondary()).fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack { cancel; Spacer(); decisions }
                    VStack(alignment: .trailing, spacing: 6) {
                        cancel
                        HStack { decisions }
                    }.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(.vertical, 12)
            .disabled(submission.submitted)
        }
        .desktopUIFont(.body)
        .padding(.horizontal, 16)
        .reviewSheetSize(presenter: presenter)
        .privacySensitive()
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .background {
            // At other call sites nil *denies* the request. Those reviews
            // must never intercept the backdrop, including embedded reviews.
            if cancelEffect == .leavePending {
                PendingReviewExit(submitted: submission.submitted) { submit(nil) }
            }
        }
    }

    private struct PendingReviewExit: View {
        @Environment(\.isEnabled) private var enabled
        let submitted: Bool
        let close: @MainActor () -> Void

        var body: some View {
            Color.clear.allowsHitTesting(false)
                .modalBackdropDismiss(disabled: !enabled || submitted, perform: close)
        }
    }

    private var cancel: some View {
        Button(cancelEffect == .deny ? L10n.text("Cancel") : L10n.text("Close"), role: .cancel) {
            submit(nil)
        }
        .keyboardShortcut(.cancelAction)
        .buttonStyle(.desktopFlat)
        .accessibilityIdentifier("component-review-cancel")
        .accessibilityHint(L10n.text(cancelEffect.notice))
    }

    @ViewBuilder private var decisions: some View {
        Button(L10n.text("Deny"), role: .destructive) { submit(false) }.buttonStyle(.desktopFlat)
            .accessibilityIdentifier("component-review-deny")
        Button(L10n.text("Allow once")) { submit(true) }.buttonStyle(.desktopFlatProminent)
            .accessibilityIdentifier("component-review-allow")
    }

    private func submit(_ choice: Bool?) {
        guard submission.begin() else { return }
        decide(choice)
    }

    @ViewBuilder private func reviewField(_ label: LocalizedText, _ value: String) -> some View {
        if !value.isEmpty { ReviewField(title: L10n.text(label), value: value) }
    }
}

struct ActivityExpiry: View {
    let date: Date
    var body: some View {
        Text(L10n.text("Expires at \(date.formatted(.dateTime.month().day().hour().minute().second().locale(L10n.locale)))"))
            .desktopUIFont(.callout)
    }
}

enum ActivitySection: CaseIterable {
    case verify, review, running, history

    static func section(_ item: ComponentReceiptInbox.Item) -> Self {
        guard item.needsAttention else { return .running }
        return item.status == .waiting ? .review : .verify
    }

    static func section(_ row: AreaRunFeed.Row, servicePending: Set<UUID>) -> Self {
        if row.unknown { return .verify }
        if row.needsAttention(servicePending: servicePending) { return .review }
        return row.summary.isPendingReply ? .running : .history
    }

    var title: String {
        switch self {
        case .verify: L10n.text("Check the result")
        case .review: L10n.text("Needs attention")
        case .running: L10n.text("In progress")
        case .history: L10n.text("Chats")
        }
    }
}

struct ComponentReceipts: View {
    @Environment(\.homeReview) private var homeReview
    @ViewState private var presenter = WorkspacePresentation()
    let workspace: Workspace
    let inbox: ComponentReceiptInbox?
    let feed: AreaRunFeed
    let openChat: (UUID) -> Void

    var body: some View {
        let rows = inbox?.items ?? []
        let history = inbox?.history ?? []
        let rules = inbox?.rules ?? []
        let pending = inbox?.servicePending ?? []
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                PageHeading(L10n.text("Activity"), description: inbox?.project == nil
                    ? L10n.text("Requests, decisions and results in this Area across workspace devices.")
                    : L10n.text("Requests, decisions and results in this project across workspace devices."))
                if inbox?.busy == true || inbox == nil && !workspace.isPreview { ProgressView().controlSize(.small) }
                Button { Task { await inbox?.reload() } } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly).buttonStyle(DesktopIconButtonStyle())
                .help(L10n.text("Reload")).disabled(inbox?.busy != false)
            }
            if let message = inbox?.message {
                Text(verbatim: message).foregroundStyle(DesktopWarning()).textSelection(.enabled)
            } else if rows.isEmpty && feed.rows.isEmpty && history.isEmpty && rules.isEmpty &&
                        inbox?.busy != true && (workspace.isPreview || inbox?.hasRead == true) {
                Text(L10n.text("No activity to show.")).foregroundStyle(ReviewSecondary())
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(ActivitySection.allCases, id: \.self) { section in
                        let items = rows.filter { ActivitySection.section($0) == section }
                        let runs = feed.rows.filter { ActivitySection.section($0, servicePending: pending) == section }
                        if !items.isEmpty || !runs.isEmpty {
                            Text(section.title).desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
                            ForEach(items) { receipt($0) }
                            ForEach(runs) { row in
                                VStack(alignment: .leading, spacing: 6) {
                                    chat(row, section: section)
                                    if row.summary.projectEditReview != nil {
                                        ChatProjectEditSummary(workspace: workspace, task: row.summary)
                                    }
                                }
                            }
                        }
                    }
                    if !rules.isEmpty {
                        Text(L10n.text("Automations")).desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
                        ForEach(rules, id: \.fieldID) { row in
                            LabeledContent(row.fieldName, value: L10n.lookup(row.text("status").capitalized))
                        }
                    }
                    if !history.isEmpty {
                        Text(L10n.text("Recent operations")).desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
                        ForEach(history, id: \.fieldID) { result($0) }
                    }
                }.padding(4)
            }
        }
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .background { WorkspaceWindowAnchor(owner: presenter).allowsHitTesting(false).accessibilityHidden(true) }
        .onChange(of: homeReviewable(homeReview), initial: true) { _, item in
            guard let item, let inbox else { return }
            Task {
                guard homeReviewable(homeReview) == item else { return }
                homeReview?.clear()
                await inbox.inspect(item)
            }
        }
        .sheet(item: Binding(get: { inbox?.reviewing }, set: { if $0 == nil { inbox?.dismiss() } })) { review in
            ComponentApprovalSheet(source: review.item.source, summary: review.summary, detail: review.detail,
                devices: review.item.devices.labels(in: workspace, reviewing: true), presenter: presenter,
                expires: review.item.expires, operationTitle: inbox?.operationTitle(review.item),
                project: inbox?.projectName(in: workspace), cancelEffect: .leavePending) { choice in
                guard let choice else { inbox?.dismiss(); return }
                Task { await inbox?.decide(review.item, allow: choice, review: review) }
            }
            .disabled(inbox?.busy != false)
        }
        .onDisappear { inbox?.dismiss() }
    }

    private func receipt(_ row: ComponentReceiptInbox.Item) -> some View {
        let title = inbox?.operationTitle(row)?.name ?? row.operation
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title).desktopUIFont(.body, weight: .medium)
            Text(verbatim: row.source).desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
            if let date = row.timestamp { requestTime(date) }
            if row.status == .waiting {
                if let date = row.expires { ActivityExpiry(date: date) }
            } else if !row.modelRunning {
                Label(L10n.text("Check the destination before taking further action. Aides will not send this again."),
                      systemImage: "questionmark.circle").foregroundStyle(DesktopWarning())
            }
            DecisionLabels(lines: row.devices.labels(in: workspace))
            if row.status == .waiting {
                Button(L10n.text("Review…")) { Task { await inbox?.inspect(row) } }
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(inbox?.busy == true)
                    .accessibilityIdentifier("review-component-request")
                    .accessibilityValue(Text(verbatim: title))
            } else if row.modelRunning {
                Button(L10n.text("Cancel run")) { Task { await inbox?.cancelModel(row) } }
                    .disabled(inbox?.busy == true)
            } else {
                Button(L10n.text("Check status", id: "componentReceipts.checkStatus")) { Task { await inbox?.reload() } }
                    .disabled(inbox?.busy == true)
                    .accessibilityIdentifier("check-receipt-status")
            }
            if row.status == .unknown {
                DisclosureGroup(L10n.text("Receipt ID")) {
                    Text(verbatim: row.id.uuidString).desktopCodeFont().textSelection(.enabled)
                }
            } else if row.summary != row.operation && !row.needsReview {
                DisclosureGroup(L10n.text("Original request summary")) {
                    Text(verbatim: row.summary).textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    private func chat(_ row: AreaRunFeed.Row, section: ActivitySection) -> some View {
        Button { openChat(row.chat.id) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: chatTitle(row.chat)).lineLimit(2)
                    if section != .running {
                        Text(section == .review && row.summary.status == .running ? L10n.text("Pending approval") : row.title)
                            .desktopUIFont(.callout)
                            .foregroundStyle(section == .verify ? AnyShapeStyle(DesktopWarning()) : AnyShapeStyle(ReviewSecondary()))
                    }
                }
                Spacer()
                Image(systemName: "chevron.forward").foregroundStyle(.tertiary)
            }.frame(minHeight: 26).contentShape(.rect)
        }.buttonStyle(.plain)
    }

    // Activity carries the time of the request, not a completion timestamp.
    private func requestTime(_ date: Date) -> some View {
        let time = date.formatted(.dateTime.year().month().day().hour().minute().second().locale(L10n.locale))
        return Text(verbatim: L10n.text("Requested at ") + time)
            .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
    }

    private func result(_ row: ComponentJSON) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: inbox?.historyTitle(row) ?? row.text("operation")).desktopUIFont(.body, weight: .medium)
            Text(verbatim: ComponentReceiptInbox.resultLabel(row))
            Text(verbatim: row.text("source")).desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
            if !row.text("boundSource").isEmpty, row.text("boundSource") != row.text("source") {
                Text(verbatim: row.text("boundSource")).desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
            }
            if let time = row["timestamp"]?.intValue {
                requestTime(Date(timeIntervalSince1970: Double(time)))
            }
            DecisionLabels(lines: DecisionDevices(row).labels(in: workspace))
        }
    }
}

/// The Area lease survives navigation. Project activity only observes its
/// own running tasks while the corresponding project sheet is open.
struct ActivityServiceReader: View {
    let workspace: Workspace
    let area: UUID?
    let inbox: ComponentReceiptInbox?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if let area, let inbox, inbox.isCurrent, phase == .active, !workspace.isPreview,
           let session = ChatSession(workspace) {
            let feed = AreaRunFeed(workspace: workspace, area: area, project: inbox.project)
            let running = feed.rows.filter { $0.summary.status == .running && $0.summary.hasOperations == true }
            ZStack {
                ForEach(running) { row in
                    Color.clear.task(id: session) {
                        guard let client = try? workspace.authenticated() else { return }
                        await PendingServiceQuestions.shared.watch(.init(session: session, run: row.id), client: client) { update in
                            guard !Task.isCancelled, inbox.isCurrent, ChatSession(workspace) == session else { return false }
                            switch update {
                            case .success(let state):
                                inbox.serviceQuestion(row.id, pending: ServiceQuestion(state) != nil)
                            case .failure(let error):
                                inbox.serviceQuestion(row.id, pending: false)
                                if case .response(404, _) = error { return false }
                            }
                            return true
                        }
                    }
                    .onDisappear { inbox.serviceQuestion(row.id, pending: false) }
                }
            }
            .id(ObjectIdentifier(inbox))
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
