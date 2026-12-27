import AidesCore
import SwiftUI

struct ChatComponentBlock: View {
    let context: ChatBlockContext

    var body: some View {
        if let id = context.block.componentChatID, context.isCurrent {
            ChatComponentResult(workspace: context.workspace, task: context.message.id, locator: id,
                                privateUntil: nil, expanded: context.isExpanded, lifetime: context.lifetime,
                                current: { context.isCurrent })
        } else {
            context.fallback
        }
    }
}

/// A private reply has no presentation. Do not construct a synthetic block:
/// its locators and projections are available only inside this visible lease.
struct ChatPrivateComponentCards: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message

    private struct Key: Hashable {
        let owner: ChatCardOwner
        let task: UUID
        let expiry: Date
        let revision: Int
    }
    @ViewState private var visible = false
    @ViewState private var inWindow = false
    @ViewState private var height: CGFloat = 1

    private var key: Key? {
        guard let owner = ChatCardOwner(workspace,chat:chat), message.role == .assistant,
              let expires = message.privateReplyExpiry, expires > .now,
              let active = workspace.state.chats.first(where: { $0.id == chat.id }),
              active.archivedAt == nil, active.projectID == chat.projectID, active.areaID == chat.areaID,
              active.messages.contains(where: { $0.id == message.id && $0.privateReplyExpiry == expires }) else { return nil }
        return Key(owner:owner,task:message.id,expiry:expires,revision:workspace.state.revision)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            if visible && inWindow, let active = key {
                PrivateCardList(workspace:workspace,task:active.task,expires:active.expiry,current:{ active == key })
                    .id(active)
                    .onGeometryChange(for:CGFloat.self) { $0.size.height } action: { height = max(1,$0) }
            } else {
                Color.clear.frame(height:height).accessibilityHidden(true)
            }
        }
        .frame(maxWidth:.infinity,minHeight:1)
        .background { MonitorWindowVisibility { inWindow = $0 }.allowsHitTesting(false).accessibilityHidden(true) }
        .onScrollVisibilityChange(threshold:0.001) { visible = $0 }
        .onDisappear { visible = false }
        .privacySensitive()
    }
}

private struct PrivateCardList: View {
    let workspace: Workspace
    let task: UUID
    let expires: Date
    let current: @MainActor () -> Bool
    @ViewState private var ids: [UUID] = []
    @ViewState private var lifetime = ChatBlockLifetime()

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            if current(), lifetime.visible {
                ForEach(ids,id:\.self) { locator in
                    ChatComponentResult(workspace:workspace,task:task,locator:locator,
                                        privateUntil:expires,expanded:false,lifetime:lifetime,current:current)
                }
            }
        }
        .task {
            lifetime.limit(to:expires)
            guard current(), lifetime.visible else { return }
            let path = ["chat",task.uuidString,"cards"]
            guard let items: [UUID] = try? await workspace.authenticated().get(path),
                  items.count <= 8, Set(items).count == items.count, current(), lifetime.visible,
                  !Task.isCancelled else { return }
            ids = items
        }
        .task(id:lifetime.expiresAt) { await lifetime.waitForExpiry() }
        .onReceive(NotificationCenter.default.publisher(for:.NSSystemClockDidChange)) { _ in lifetime.checkClock() }
        .onDisappear { lifetime.invalidate(); ids = [] }
    }
}

private struct ChatComponentResult: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let task: UUID
    let locator: UUID
    let privateUntil: Date?
    let expanded: Bool
    let lifetime: ChatBlockLifetime
    let current: @MainActor () -> Bool

    @ViewState private var card: ComponentChatCard?
    @ViewState private var labels: ComponentJSON = .null
    @ViewState private var failed = false
    @ViewState private var busy = false
    @ViewState private var review: ChatCardReview?
    @ViewState private var locked = false
    @ViewState private var completed = false
    @ViewState private var retry = 0
    @ViewState private var problem: String?
    @Environment(\.chatCardReceipt) private var report

    private var active: Bool { current() && lifetime.visible && !Task.isCancelled }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if let card, current(), lifetime.visible {
                if card.reading != nil {
                    ChatReadingCard(card: card, expanded: expanded) {
                        guard active, self.card == card else { return false }
                        do {
                            let fresh = try await fetch()
                            guard active, fresh.rows == card.rows, fresh.reading == card.reading,
                                  fresh.page == card.page, fresh.binding == card.binding,
                                  fresh.installation == card.installation else { throw ServerError.invalidResponse }
                            return true
                        } catch {
                            if active { clear(); failed = true }
                            return false
                        }
                    }
                } else {
                    ChatCardSummary(card:card, labels:labels, expanded:expanded, canAct:!busy && !locked) { index in
                        guard review == nil, !locked, !busy, card.canComplete(index) else { return }
                        issue(ChatCardGesture(index:index), phase:.review, card:card)
                    }
                }
                if busy { ProgressView().controlSize(.small) }
            } else if completed {
                Label(L10n.text("Completed"), systemImage: "checkmark.circle")
            } else if failed || !lifetime.visible {
                Text(ccText("Couldn’t verify this result. Check access and the connection.",
                            "无法核验这份结果，请检查权限与连接。"))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                if !locked && lifetime.visible && current() {
                    Button(L10n.text("Retry")) { retry += 1 }.desktopLink().disabled(busy)
                }
            } else {
                ProgressView().controlSize(.small)
            }
            if let problem { Text(problem).desktopUIFont(.callout).foregroundStyle(.secondary) }
        }
        .desktopUIFont(.body)
        .padding(13).frame(maxWidth:.infinity,alignment:.leading)
        .background(palette.shade.color,in:.rect(cornerRadius:12))
        .overlay { RoundedRectangle(cornerRadius:12).strokeBorder(palette.edge.color) }
        .privacySensitive()
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("chat-component-result")
        .task(id: retry) { await load() }
        .onDisappear { clear() }
        .onChange(of: current() && lifetime.visible) { _, authorized in
            if !authorized { clear() }
        }
        .sheet(item:$review) { item in
            if let card, current(), lifetime.visible {
                ComponentApprovalSheet(source:card.component + "\n" + card.source,
                    summary:item.reply.text("summary"),detail:item.reply["review"],
                    devices:DecisionDevices(item.reply).labels(in:workspace,reviewing:true),
                    expires:item.gesture.deadline) { choice in
                        guard review?.id == item.id, active, self.card == card, !busy, item.gesture.deadline > .now else { return }
                        review = nil
                        // A dismissed review must not leave a second pending edit.
                        let phase: ChatCardGesture.Phase = choice == true ? .confirm(item.digest) : .deny(item.digest)
                        issue(item.gesture,phase:phase,card:card)
                    }.interactiveDismissDisabled()
                    .task(id:item.id) {
                        do { try await Task.sleep(for:.seconds(max(0,item.gesture.deadline.timeIntervalSinceNow))) }
                        catch { return }
                        if review?.id == item.id {
                            review = nil
                            problem = L10n.text("This approval is no longer pending. Check Activity for the latest result.")
                        }
                    }
            }
        }
    }

    private func clear() {
        card = nil
        review = nil
        labels = .null
    }

    private func fetch() async throws -> ComponentChatCard {
        guard active else { throw CancellationError() }
        let path = ["chat",task.uuidString,"cards",locator.uuidString]
        let result: ComponentChatCard = try await workspace.authenticated().get(path)
        guard active, result.accepts(task:task,locator:locator,privateUntil:privateUntil) else {
            throw ServerError.invalidResponse
        }
        lifetime.limit(to:result.expires)
        return result
    }

    private func load() async {
        failed = false
        do {
            let result = try await fetch()
            let metadata: ComponentJSON
            if let reading = result.reading { metadata = reading.labels }
            else { metadata = try await workspace.authenticated().get(result.endpoint + ["labels"]) }
            guard active else { return }
            labels = metadata
            card = result
        } catch {
            if !Task.isCancelled { failed = true; clear() }
        }
    }

    private func issue(_ gesture: ChatCardGesture, phase: ChatCardGesture.Phase, card: ComponentChatCard) {
        guard !busy, active, self.card == card, card.canComplete(gesture.index) else { return }
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                guard try await fetch() == card, self.card == card, active else { throw ServerError.invalidResponse }
            } catch { clear(); failed = true; return }
            do {
                let server = try workspace.authenticated()
                let response = try await gesture.send(phase) { body in
                    try await server.post(card.endpoint + ["action"],body:body)
                }
                if phase == .review, gesture.deadline > .now, let pending = ChatCardReview(gesture,response) {
                    guard active else { return }
                    review = pending
                    return
                }
                guard active, self.card == card else { return }
                let receipt = ChatCardReceipt(gesture,response)
                report?(receipt)
                locked = receipt.status == "unknown" || receipt.status == "ok"
                if receipt.status == "ok" { clear(); completed = true }
                if receipt.status == "unknown" { problem = receipt.label }
            } catch let ServerError.response(status, _) where [401,403,404,409].contains(status) {
                // A conflict never changes the snapshot. Remove it if the
                // original read is no longer authorized.
                locked = true
                if (try? await fetch()) != card { clear(); failed = true }
                else { problem = L10n.text("This item changed. Check the original view and Activity.") }
            } catch {
                guard active, self.card == card else { return }
                locked = true
                let receipt = ChatCardReceipt(gesture,.null)
                problem = receipt.label
                report?(receipt)
            }
        }
    }
}

private struct ChatCardSummary: View {
    let card: ComponentChatCard
    let labels: ComponentJSON
    let expanded: Bool
    let canAct: Bool
    let complete: (Int) -> Void
    @Environment(\.openChatCard) private var open
    @ViewState private var showAll = false
    @ViewState private var sort: String?
    @ViewState private var descending = false

    private var columns: [PageColumn] { card.fields.map { PageColumn(path:$0,labels:labels) } }
    private var order: [Int] { card.order(by:sort,descending:descending) }
    private var limit: Int { expanded || showAll ? card.rows.count : 4 }

    var body: some View {
        VStack(alignment:.leading,spacing:9) {
            let title = labels["title"]?.stringValue.map { labels.componentCopy.resolve($0) } ?? card.component
            Text(verbatim:title).desktopUIFont(.headline,weight:.medium).accessibilityAddTraits(.isHeader)
            let sources = card.sourceLabels(metadata: labels).filter { $0 != title }
            SettingsActions {
                ForEach(sources.indices, id: \.self) { index in Text(verbatim: sources[index]) }
                Text(verbatim: card.createdAt.formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale)))
            }
            .desktopUIFont(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if let notice = card.resultNotice { Text(notice.message).foregroundStyle(DesktopWarning()) }
            if let expires = card.expires {
                Text(L10n.text("Visible on this device until \(expires.formatted(.dateTime.hour().minute().second().locale(L10n.locale)))"))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            }
            if card.showsEmptyState {
                Text(verbatim:labels["empty"]?.stringValue.map { labels.componentCopy.resolve($0) } ?? L10n.text("No results"))
                    .foregroundStyle(.secondary)
            } else if let plot = ChatCardPlot(card, metadata:labels) {
                if let index = plot.summary {
                    record(index, fields:columns.filter { card.rows[index][$0.key] != nil }, showLink:false)
                }
                if !expanded {
                    Button {
                        showAll.toggle()
                    } label: {
                        Label(showAll ? L10n.text("Hide sampled plot") : L10n.text("Show sampled plot"),
                              systemImage:showAll ? "chevron.down" : "chevron.right")
                    }.buttonStyle(.desktopFlat).accessibilityIdentifier("chat-component-plot-toggle")
                }
                if expanded || showAll {
                    // Zoom and inspect the authorized snapshot in place. Never
                    // offer the component page's export menu on a leased card.
                    PresentationPlot(title:L10n.text("Sampled plot"),data:plot.data,preview:true)
                        .accessibilityIdentifier("chat-component-plot")
                }
            } else if !card.rows.isEmpty {
                rows
            }
            let credits = labels.strings("credits")
            ForEach(credits.indices,id:\.self) { index in
                Text(verbatim:labels.componentCopy.resolve(credits[index]))
                    .desktopUIFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if card.page == nil {
                Text(ccText("Read-only result with no linked view", "只读结果，没有关联页面")).desktopUIFont(.caption).foregroundStyle(.secondary)
            } else if let open {
                let focus = card.rows.count == 1 && card.hasRecordLink(0, metadata:labels)
                Button(focus ? L10n.text("Open in component") : L10n.text("Open default view")) {
                    open(ChatCardOpen(card,index:focus ? 0 : nil))
                }.buttonStyle(.desktopFlat).accessibilityIdentifier("chat-component-open")
            }
        }
    }

    @ViewBuilder private var rows: some View {
        let fields = columns
        let indices = order
        if indices.count > 1 {
            let reset = DesktopOption<String?>(nil, L10n.text("Original order"))
            let options = fields.map { field in
                DesktopOption(Optional(field.key), field.label,
                              systemImage: sort == field.key ? (descending ? "arrow.down" : "arrow.up") : nil)
            }
            DesktopPicker(L10n.text("Sort"), selection: Binding(get: { sort }, set: { key in
                descending = key != nil && sort == key && !descending
                sort = key
            }), options: options + [reset], showsLabel: false, allowsReselection: true)
            .accessibilityValue(sort == nil ? L10n.text("Original order") :
                (descending ? L10n.text("Sorted descending") : L10n.text("Sorted ascending")))
        }
        ForEach(ChatCardSeries.resolve(card:card, metadata:labels, columns:fields, order:indices)) { series in
            PresentationBars(title:series.amount.label, rows:series.indices.map { .object(card.rows[$0]) },
                             columns:[series.label,series.amount])
        }
        ForEach(indices.prefix(limit),id:\.self) { index in
            Divider()
            record(index, fields:fields.filter { card.rows[index][$0.key] != nil })
        }
        if indices.count > 4 && !expanded {
            Button(showAll ? L10n.text("Show fewer results") : L10n.text("Show all results")) { showAll.toggle() }
                .desktopLink()
        }
    }

    private func record(_ index: Int, fields: [PageColumn], showLink: Bool = true) -> some View {
        let row = card.rows[index]
        return VStack(alignment:.leading,spacing:6) {
            if card.layout == "table" {
                ViewThatFits(in:.horizontal) {
                    Grid(alignment:.topLeading,horizontalSpacing:10,verticalSpacing:4) {
                        ForEach(fields,id:\.key) { field in
                            GridRow {
                                Text(verbatim:field.label).foregroundStyle(.secondary)
                                Text(verbatim:field.display(row[field.key])).monospacedDigit()
                            }
                        }
                    }.fixedSize()
                    VStack(alignment:.leading,spacing:8) {
                        ForEach(fields,id:\.key) { field in
                            VStack(alignment:.leading,spacing:2) {
                                Text(verbatim:field.label).desktopUIFont(.caption).foregroundStyle(.secondary)
                                Text(verbatim:field.display(row[field.key])).monospacedDigit()
                            }.fixedSize(horizontal:false,vertical:true)
                        }
                    }
                }
            } else {
                ForEach(fields,id:\.key) { field in
                    let text = field.display(row[field.key])
                    if ["latex","comparison"].contains(field.key),
                       ChatCardPlot.declared(by:card,metadata:labels),
                       let value = row[field.key], let formula = try? DisplayFormula(value) {
                        FormulaLabel(title:field.label,formula:formula)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: field.label).desktopUIFont(.caption).foregroundStyle(.secondary)
                            Text(verbatim: text).fontWeight(field.key == fields.first?.key ? .medium : .regular)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if card.canComplete(index) {
                Button { complete(index) } label: {
                    Label(L10n.text("Mark complete…"),systemImage:"circle")
                }.buttonStyle(.desktopFlat).disabled(!canAct)
                    .accessibilityHint(L10n.text("Review this change before confirming."))
                    .accessibilityIdentifier("chat-component-complete-\(index)")
            } else if card.action != nil, row["items.status"] == .string("done") {
                Label(L10n.text("Completed"),systemImage:"checkmark.circle").foregroundStyle(.secondary)
            }
            if showLink, let open, card.rows.count > 1, card.hasRecordLink(index, metadata:labels) {
                Button(L10n.text("Open view")) { open(ChatCardOpen(card,index:index)) }
                    .desktopLink().desktopUIFont(.caption)
            }
        }.accessibilityElement(children:.contain)
    }
}
