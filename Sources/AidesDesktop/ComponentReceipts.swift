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
        let binding: ComponentJSON
        let source: String
        let timestamp: Date?
        let expires: Date?
    }

    private let client: ComponentClient
    private let epoch: UUID
    private var snapshot: [Item] = []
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
            let response = try await client.request("receipts", ["area": .string(area.uuidString)])
            guard let rows = response["items"]?.arrayValue else { throw ServerError.invalidResponse }
            let bindings = Dictionary(client.bindings.map { ($0.fieldID, $0) }, uniquingKeysWith: { first, _ in first })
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
                      let connector = bindings[page.text("connector")],
                      connector.flag("enabled"), connector.text("kind") == "connector",
                      connector["installation"] == page["installation"], connector.items("projects").isEmpty,
                      connector["version"] == page["connectorVersion"] else { return nil }
                let origin = client.installations.first { $0.fieldID == page.text("installation") }?.sourceLabel
                return Item(id: id, status: status, operation: row.text("operation"), summary: row.text("summary"),
                            binding: page, source: [page.fieldName, origin].compactMap { $0 }.joined(separator: " · "),
                            timestamp: row["timestamp"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) },
                            expires: row["expires"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) })
            }
        } catch {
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

struct ComponentReceipts: View {
    @ViewState private var inbox: ComponentReceiptInbox
    @ViewState private var reviewing: UUID?
    @Environment(\.scenePhase) private var phase

    init(client: ComponentClient) {
        _inbox = ViewState(initialValue: ComponentReceiptInbox(client: client))
    }

    var body: some View {
        let rows = inbox.items
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.text("Pending approvals and unknown results")).font(.title2.bold())
                Spacer()
                if inbox.busy { ProgressView().controlSize(.small) }
                Button { Task { await inbox.reload() } } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.disabled(inbox.busy)
            }
            if let message = inbox.message {
                Text(message).foregroundStyle(.orange).textSelection(.enabled)
            }
            if rows.isEmpty && !inbox.busy && inbox.message == nil {
                Text(L10n.text("No unresolved operations on this device in this Area.")).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(rows) { row in
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(row.operation).font(.headline)
                                    if let date = row.timestamp {
                                        Text(date, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if row.status == .waiting {
                                        Label(L10n.text("Pending approval"), systemImage: "clock")
                                        Button(L10n.text("Review…")) { reviewing = row.id }.disabled(inbox.busy)
                                    } else {
                                        Label(L10n.text("Result unknown"), systemImage: "questionmark.circle").foregroundStyle(.orange)
                                    }
                                }
                                Text(row.source).font(.caption).foregroundStyle(.secondary)
                                Text(row.summary).textSelection(.enabled).lineLimit(row.status == .waiting ? 4 : nil)
                                if row.status == .unknown {
                                    Text(L10n.text("Check the destination before taking further action. Aides will not send this again."))
                                        .foregroundStyle(.secondary)
                                }
                            }.padding(8)
                        }
                    }
                }
            }
        }
        .sheet(item: Binding(get: { inbox.items.first { $0.id == reviewing && $0.status == .waiting } },
                             set: { reviewing = $0?.id })) { row in
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.text("Aides · Review operation")).font(.title2.bold())
                Text(row.source).foregroundStyle(.secondary)
                ScrollView {
                    Text(row.summary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button(L10n.text("Cancel")) { reviewing = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(L10n.text("Deny"), role: .destructive) { decide(row, allow: false) }
                    Button(L10n.text("Allow once")) { decide(row, allow: true) }
                }
            }.padding(24).frame(width: 500, height: 380)
        }
        .task(id: phase) {
            if phase == .active { await inbox.reload() }
        }
        .task(id: rows.compactMap(\.expires).min()) {
            guard let next = rows.compactMap(\.expires).min() else { return }
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) } catch { return }
            inbox.discardExpired()
        }
    }

    private func decide(_ row: ComponentReceiptInbox.Item, allow: Bool) {
        reviewing = nil
        Task { await inbox.decide(row, allow: allow) }
    }
}
