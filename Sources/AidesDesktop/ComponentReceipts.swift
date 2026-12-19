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
    }

    private let client: ComponentClient
    private let epoch: UUID
    private var snapshot: [Item] = []
    private var recent = [ComponentJSON]()
    private var automations = [ComponentJSON]()
    var isCurrent: Bool { client.epoch == epoch }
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
    }

    func reload() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        await read()
    }

    private func read() async {
        guard client.epoch == epoch, let area = client.area, client.project == nil, client.revision != nil else {
            snapshot = []
            return
        }
        do {
            let response = try await client.request(client.catalog?.flag("activity") == true ? "activity" : "receipts", ["area": .string(area.uuidString)])
            guard let rows = response["items"]?.arrayValue else { throw ServerError.invalidResponse }
            let bindings = Dictionary(client.bindings.map { ($0.fieldID, $0) }, uniquingKeysWith: { first, _ in first })
            recent = response.items("recent").compactMap { row in
                guard row.text("area") == area.uuidString, ["ok", "denied", "failed"].contains(row.text("status")),
                      let page = bindings[row.text("binding")], page.flag("enabled"), page.items("projects").isEmpty,
                      ["view", "widget"].contains(page.text("kind")), let version = page["version"]?.intValue,
                      row["version"]?.intValue == version, !client.pagePresentation(page).needsReview else { return nil }
                return row.updating("source", .string(client.entryTitle(page, localized: false)))
            }
            automations = response.items("rules").filter { row in
                guard row.text("area") == area.uuidString, let source = bindings[row.text("binding")],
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
                      ["view", "widget"].contains(page.text("kind")), page.items("projects").isEmpty,
                      page["connector"]?.stringValue != nil else { return nil }
                let info = sources[page.fieldID] ?? client.pagePresentation(page)
                sources[page.fieldID] = info
                guard !info.needsReview else { return nil }
                return Item(id: id, status: status, operation: row.text("operation"), summary: row.text("summary"),
                            detail: row["review"], binding: page, source: info.label,
                            timestamp: row["timestamp"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) },
                            expires: row["expires"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) })
            }
        } catch {
            recent = []
            automations = []
            snapshot = []
            if !Task.isCancelled { message = L10n.error(error.localizedDescription) }
        }
    }

    func decide(_ item: Item, allow: Bool) async {
        guard !busy, item.status == .waiting, items.contains(item) else { return }
        busy = true
        defer { busy = false }
        message = nil
        snapshot.removeAll { $0.id == item.id }
        do {
            let response = try await client.pageRequest("approve", binding: item.binding,
                fields: ["approval": .string(item.id.uuidString), "allow": .bool(allow)])
            switch response.text("status") {
            case "ok", "denied": break
            case "unknown": message = L10n.text("Check the destination before taking further action. Aides will not send this again.")
            default: throw ServerError.invalidResponse
            }
        } catch {
            if !Task.isCancelled { message = L10n.error(error.localizedDescription) }
        }
        // Even after an ambiguous delivery we only read current receipts.
        await read()
    }
}

struct ComponentApprovalSheet: View {
    let source: String
    let summary: String
    let detail: ComponentJSON?
    let decide: (Bool?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeading(L10n.text("Aides · Review operation"))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(source).desktopUIFont(.callout).foregroundStyle(.secondary)
                    Divider()
                    if let fields = OperationReview(summary: summary, detail: detail) {
                        reviewField("Operation", fields.operation)
                        reviewField("Effects", fields.effects.map(OperationReview.label).joined(separator: " · "))
                        reviewField("Destination", fields.destination)
                        reviewField("Account", fields.account)
                        reviewField("Resources", fields.resources.joined(separator: "\n"))
                        reviewField("Content", fields.arguments == "{}" ? L10n.text("No additional parameters") : fields.arguments)
                        DisclosureGroup(L10n.text("Original request summary")) {
                            Text(summary).desktopCodeFont().fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(L10n.text("Operation, effects, destination and content")).desktopUIFont(.headline)
                        Text(summary).fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            HStack {
                Button(L10n.text("Cancel")) { decide(nil) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.text("Deny"), role: .destructive) { decide(false) }
                Button(L10n.text("Allow once")) { decide(true) }.buttonStyle(.desktopFlatProminent)
            }
        }
        .padding(24)
        .frame(width: 540, height: 440)
    }

    @ViewBuilder
    private func reviewField(_ label: LocalizedText, _ value: String) -> some View {
        if !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(L10n.text(label)).foregroundStyle(.secondary).frame(width: 112, alignment: .leading)
                Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct ComponentReceipts: View {
    @Environment(\.desktopPalette) private var palette
    let inbox: ComponentReceiptInbox?
    let feed: AreaRunFeed
    let openChat: (UUID) -> Void
    @ViewState private var reviewing: UUID?

    var body: some View {
        let rows = inbox?.items ?? []
        let history = inbox?.history ?? []
        let rules = inbox?.rules ?? []
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                PageHeading(L10n.text("Activity"), description:
                    L10n.text("Available chats and operation records for this Area on this device."))
                if inbox?.busy == true { ProgressView().controlSize(.small) }
                Button { Task { await inbox?.reload() } } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).disabled(inbox?.busy != false)
            }
            if let message = inbox?.message {
                Text(message).foregroundStyle(DesktopWarning()).textSelection(.enabled)
            } else if rows.isEmpty && feed.rows.isEmpty && history.isEmpty && rules.isEmpty && inbox?.busy != true {
                Text(L10n.text("No activity to show.")).foregroundStyle(.secondary)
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
                                    Button(L10n.text("Review…")) { reviewing = row.id }.disabled(inbox?.busy == true)
                                } else {
                                    Label(L10n.text("Result unknown"), systemImage: "questionmark.circle").foregroundStyle(DesktopWarning())
                                }
                            }
                            Text(row.source).desktopUIFont(.caption).foregroundStyle(.secondary)
                            Text(row.summary).textSelection(.enabled).lineLimit(row.status == .waiting ? 4 : nil)
                            if row.status == .unknown {
                                Text(L10n.text("Check the destination before taking further action. Aides will not send this again."))
                                    .foregroundStyle(.secondary)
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
                                    Text(row.title).foregroundStyle(row.needsAttention ? palette.warning : Color.secondary)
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
                            HStack {
                                Text(row.text("source") + " · " + row.text("operation"))
                                Spacer()
                                if let time = row["timestamp"]?.intValue {
                                    Text(Date(timeIntervalSince1970: Double(time)), format: .dateTime.month().day().hour().minute())
                                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                                }
                                Text(row.text("status") == "ok" ? L10n.text("Completed") : L10n.lookup(row.text("status").capitalized))
                            }
                        }
                    }
                }.padding(4)
            }
        }
        .sheet(item: Binding(get: { inbox?.items.first { $0.id == reviewing && $0.status == .waiting } },
                             set: { reviewing = $0?.id })) { row in
            ComponentApprovalSheet(source: row.source, summary: row.summary, detail: row.detail) { choice in
                reviewing = nil
                if let choice { Task { await inbox?.decide(row, allow: choice) } }
            }
        }
    }
}
