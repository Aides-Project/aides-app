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
    private var opened: Review?
    var reviewing: Review? {
        guard let opened, items.contains(opened.item) else { return nil }
        return opened
    }
    private var recent = [ComponentJSON]()
    private var automations = [ComponentJSON]()
    var isCurrent: Bool { client.epoch == epoch }
    var project: UUID? { client.project }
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
            guard let rows = response["items"]?.arrayValue else { throw ServerError.invalidResponse }
            let bindings = Dictionary(client.bindings.map { ($0.fieldID, $0) }, uniquingKeysWith: { first, _ in first })
            recent = response.items("recent").compactMap { row in
                guard row.text("area") == area.uuidString, ["ok", "denied", "failed", "cancelled"].contains(row.text("status")),
                      let page = bindings[row.text("binding")], page.flag("enabled"), matches(row, page),
                      ["view", "widget"].contains(page.text("kind")), let version = page["version"]?.intValue,
                      row["version"]?.intValue == version, !client.pagePresentation(page).needsReview else { return nil }
                return row.updating("source", .string(client.entryTitle(page, localized: false)))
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
                return Item(id: id, status: status, operation: row.text("operation"), summary: row.appleGatewayNotice ?? row.text("summary"),
                            detail: row.flag("needsReview") ? nil : row["review"], binding: page,
                            source: client.botReviewSource(info.label, binding: page, operation: row.text("operation")),
                            timestamp: row["timestamp"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) },
                            expires: row["expires"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) },
                            devices: devices, needsReview: row.flag("needsReview"),
                            modelRunning: status == .unknown && row.flag("modelRunning"))
            }
        } catch {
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
        busy = true
        defer { busy = false }
        opened = nil
        message = nil
        snapshot.removeAll { $0.id == item.id }
        do {
            let response = try await client.pageRequest("approve", binding: item.binding, fields: fields)
            switch response.text("status") {
            case "ok", "denied", "cancelled", "failed": break
            case "unknown": message = L10n.text("Check the destination before taking further action. Aides will not send this again.")
            default: throw ServerError.invalidResponse
            }
            if let notice = response.appleGatewayNotice { message = notice }
        } catch {
            if !Task.isCancelled { message = Self.failure(error) }
        }
        // Even after an ambiguous delivery we only read current receipts.
        await read()
    }
}

struct ComponentApprovalSheet: View {
    let source: String
    let summary: String
    let detail: ComponentJSON?
    var devices: [String] = []
    var presenter: WorkspacePresentation? = nil
    var cancelEffect: ReviewCancelEffect = .deny
    let decide: (Bool?) -> Void
    @ViewState private var submission = ReviewSubmission()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(L10n.text("Aides · Review operation"), systemImage: "checkmark.shield")
                .desktopUIFont(.body, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    reviewField("Source", source)
                    DecisionLabels(lines: devices)
                    Divider()
                    if let fields = OperationReview(summary: summary, detail: detail) {
                        reviewField("Operation", fields.operation)
                        reviewField("Effects", fields.effects.map(OperationReview.label).joined(separator: " · "))
                        reviewField("Destination", fields.destination)
                        reviewField("Account", fields.account)
                        if !fields.account.isEmpty && !devices.isEmpty {
                            Text(L10n.text("Connected account credentials stay on the workspace host."))
                                .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                        }
                        reviewField("Resources", fields.resources.joined(separator: "\n"))
                        reviewField("Content", fields.arguments == "{}" ? L10n.text("No additional parameters") : fields.arguments)
                        DisclosureGroup(L10n.text("Original request summary")) {
                            Text(summary).desktopCodeFont().fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(L10n.text("Operation, effects, destination and content")).desktopUIFont(.headline)
                        Text(summary).fixedSize(horizontal: false, vertical: true)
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

struct ComponentReceipts: View {
    @ViewState private var presenter = WorkspacePresentation()
    let workspace: Workspace
    let inbox: ComponentReceiptInbox?
    let feed: AreaRunFeed
    let openChat: (UUID) -> Void

    var body: some View {
        let rows = inbox?.items ?? []
        let history = inbox?.history ?? []
        let rules = inbox?.rules ?? []
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                PageHeading(L10n.text("Activity"), description: inbox?.project == nil
                    ? L10n.text("Requests, decisions and results in this Area across workspace devices.")
                    : L10n.text("Requests, decisions and results in this project across workspace devices."))
                if inbox?.busy == true { ProgressView().controlSize(.small) }
                Button { Task { await inbox?.reload() } } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).disabled(inbox?.busy != false)
            }
            if let message = inbox?.message {
                Text(message).foregroundStyle(DesktopWarning()).textSelection(.enabled)
            } else if rows.isEmpty && feed.rows.isEmpty && history.isEmpty && rules.isEmpty && inbox?.busy != true {
                Text(L10n.text("No activity to show.")).foregroundStyle(ReviewSecondary())
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(row.operation).desktopUIFont(.headline)
                                Spacer()
                                if row.status == .waiting {
                                    Label(L10n.text("Pending approval"), systemImage: "clock")
                                    Button(L10n.text("Review…")) { Task { await inbox?.inspect(row) } }
                                        .disabled(inbox?.busy == true)
                                        .accessibilityIdentifier("review-component-request")
                                } else if row.modelRunning {
                                    Label(L10n.text("In progress"), systemImage: "clock")
                                    Button(L10n.text("Cancel run")) { Task { await inbox?.cancelModel(row) } }
                                        .disabled(inbox?.busy == true)
                                } else {
                                    Label(L10n.text("Result unknown"), systemImage: "questionmark.circle").foregroundStyle(DesktopWarning())
                                }
                            }
                            DecisionLabels(lines: row.devices.labels(in: workspace))
                            Text(row.source).desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
                            Text(row.summary).textSelection(.enabled).lineLimit(row.status == .waiting ? 4 : nil)
                            if row.status == .unknown && !row.modelRunning {
                                Text(L10n.text("Check the destination before taking further action. Aides will not send this again."))
                                    .foregroundStyle(ReviewSecondary())
                            }
                        }.padding(16).background(.primary.opacity(0.045), in: .rect(cornerRadius: 12))
                    }
                    if !feed.rows.isEmpty {
                        Text(L10n.text("Chats")).desktopUIFont(.headline)
                        ForEach(feed.rows) { row in
                            Button { openChat(row.chat.id) } label: {
                                HStack {
                                    Text(chatTitle(row.chat)).lineLimit(2)
                                    Spacer()
                                    ActivityTaskStatus(workspace: workspace, row: row)
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }.frame(minHeight: 26).contentShape(.rect)
                            }.buttonStyle(.plain)
                        }
                    }
                    if !rules.isEmpty {
                        Text(L10n.text("Automations")).desktopUIFont(.headline)
                        ForEach(rules, id: \.fieldID) { row in
                            LabeledContent(row.fieldName, value: L10n.lookup(row.text("status").capitalized))
                        }
                    }
                    if !history.isEmpty {
                        Text(L10n.text("Recent operations")).desktopUIFont(.headline)
                        ForEach(history, id: \.fieldID) { row in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(row.text("source") + " · " + row.text("operation"))
                                    Spacer()
                                    if let time = row["timestamp"]?.intValue {
                                        Text(Date(timeIntervalSince1970: Double(time)), format: .dateTime.month().day().hour().minute())
                                            .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                                    }
                                    Text(row.appleGatewayNotice ?? (row.text("status") == "ok" ? L10n.text("Completed") : L10n.lookup(row.text("status").capitalized)))
                                }
                                DecisionLabels(lines: DecisionDevices(row).labels(in: workspace))
                            }
                        }
                    }
                }.padding(4)
            }
        }
        .desktopUIFont(.body)
        .background { WorkspaceWindowAnchor(owner: presenter).allowsHitTesting(false).accessibilityHidden(true) }
        .sheet(item: Binding(get: { inbox?.reviewing }, set: { if $0 == nil { inbox?.dismiss() } })) { review in
            ComponentApprovalSheet(source: review.item.source, summary: review.summary, detail: review.detail,
                devices: review.item.devices.labels(in: workspace, reviewing: true), presenter: presenter, cancelEffect: .leavePending) { choice in
                guard let choice else { inbox?.dismiss(); return }
                Task { await inbox?.decide(review.item, allow: choice, review: review) }
            }
            .disabled(inbox?.busy != false)
        }
        .onDisappear { inbox?.dismiss() }
    }
}

/// The Area feed can signal a provider question while another chat is open.
/// Poll only visible running operations and never load the underlying text.
private struct ActivityTaskStatus: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let row: AreaRunFeed.Row
    @ViewState private var pending = false

    private var session: ChatSession? {
        guard row.summary.status == .running, row.summary.hasOperations == true, !workspace.isPreview else { return nil }
        return ChatSession(workspace)
    }

    var body: some View {
        Text(pending && session != nil ? L10n.text("Pending approval") : row.title)
            .foregroundStyle(row.needsAttention || pending ? palette.warning : palette.secondary.color)
            .task(id: session) {
                pending = false
                guard let session, let client = try? workspace.authenticated() else { return }
                while !Task.isCancelled {
                    do {
                        let result: ServiceApprovalState = try await client.get(
                            ["tasks", row.id.uuidString, "service-approval"],
                            query: [URLQueryItem(name: "pending", value: "1")])
                        guard !Task.isCancelled, self.session == session else { return }
                        pending = ServiceQuestion(result) != nil
                    } catch {
                        guard !Task.isCancelled else { return }
                        pending = false
                        if case ServerError.response(404, _) = error { return }
                    }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
    }
}
