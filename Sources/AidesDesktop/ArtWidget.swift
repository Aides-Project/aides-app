import AidesCore
import SwiftUI

extension ComponentClient {
    func isArtWidget(_ binding: ComponentJSON) -> Bool {
        binding.text("kind") == "widget" && binding.text("entry") == "met" &&
            installations.contains { $0["id"] == binding["installation"] && $0["manifest"]?.fieldID == "art" }
    }

    /// Re-check the frozen grant before both reading and displaying the local list.
    /// The server independently intersects the binding, purpose and dataset grants.
    func canShowArtWidget(_ binding: ComponentJSON, online: Bool, visible: Bool) -> Bool {
        guard online, visible, areaEnabled, project == nil, isArtWidget(binding),
              let current = try? visibleWidget(matching: binding),
              let package = members.first(where: { $0["id"] == current["installation"] }), package.canJoinArea,
              package["manifest"]?.items("widgets").first(where: { $0.fieldID == "met" })?.strings("requires") == ["connector:met"],
              let connector = bindings.first(where: { $0["id"] == current["connector"] }),
              connector.text("entry") == "met", connector["connection"] == nil, connector["resourcePurposes"] == nil,
              connector.strings("operations").contains("saved"),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              let op = package["connectors"]?["met"]?.items("operations").first(where: { $0.fieldID == "saved" }),
              op["connection"] == nil, op.strings("effects") == ["read"], op.strings("availability").contains("widget"),
              let execution = op["execution"], execution.text("adapter") == "storage",
              execution.text("action") == "list", execution.text("slot") == "met",
              execution.text("collection") == "bookmarks" else { return false }
        return true
    }
}

enum ArtWidget {
    /// A restricted or malformed reply cannot revive rows from a prior display grant.
    static func acceptsSnapshot(_ snapshot: ComponentJSON) -> Bool {
        guard snapshot["status"] == nil, let revision = snapshot["revision"]?.intValue, revision >= 0,
              let rows = snapshot["items"]?.arrayValue, rows.count <= 20 else { return false }
        return rows.allSatisfy { $0.text("source") == "met" && !$0.text("objectID").isEmpty }
    }

    /// The widget never executes a service operation, a periodic read or a row action.
    static func accepts(_ page: ComponentJSON) -> Bool {
        let sources = page.items("dataSources"), layout = page.items("layout")
        return page.text("target") == "met" && page["refresh"] == nil && page.items("actions").isEmpty &&
            sources.count == 1 && sources[0].fieldID == "saved" && sources[0].text("operation") == "saved" &&
            sources[0]["input"] == .object(["limit": .number(20), "offset": .number(0),
                                            "sort": .string("fetched"), "descending": .bool(true)]) &&
            layout.count == 2 && layout[0].text("type") == "text" && layout[1].text("type") == "list" &&
            layout[1].text("source") == "saved" && layout[1]["action"] == nil && layout[1].items("children").isEmpty &&
            layout[1].strings("fields") == ["title", "objectID", "fetched", "revision", "permalink", "citation"]
    }
}

/// Only presentation state survives a tick. No records, references, client or operation closures.
struct ArtRotation {
    private(set) var index = 0
    var paused = false
    var list = false

    func advances(count: Int, active: Bool, voiceOver: Bool, reduceMotion: Bool) -> Bool {
        count > 1 && active && !voiceOver && !reduceMotion && !paused && !list
    }

    mutating func advance(count: Int, backward: Bool = false) {
        guard count > 0 else { index = 0; return }
        index = (index + (backward ? count - 1 : 1)) % count
    }

    func visible(_ rows: [ComponentJSON]) -> [ComponentJSON] {
        if list || rows.isEmpty { return rows }
        return [rows[rows.indices.contains(index) ? index : 0]]
    }
}

struct ArtWidgetContent: View {
    let page: ComponentPage
    let rows: [ComponentJSON]
    @ViewState private var rotation = ArtRotation()
    @ViewState private var expanded = false
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let count = rows.count
        let running = !expanded && rotation.advances(count: count, active: phase == .active,
                                                     voiceOver: voiceOver, reduceMotion: reduceMotion)
        let notice = page.localize(page.controls.first?.text("text") ?? "")
        let current = rotation.visible(rows)
        let title = widgetTitle ?? page.title
        VStack(alignment: .leading, spacing: 4) {
            if let node = page.controls.last, let work = current.first {
                toolbar(count, notice: notice)
                if rotation.list || expanded {
                    records(node, current, notice: notice)
                } else {
                    let model = Self.face(page: page, title: title, size: size, presentation: presentation, work: work)
                    Button(action: showDetails) {
                        WidgetFaceContent(model: model).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: model.accessibilityLabel))
                    .accessibilityHint(Text(verbatim: notice))
                    .accessibilityIdentifier("component-record")
                    .help(notice)
                    if size == .large { warning(notice) }
                }
            } else {
                WidgetFaceContent(model: .init(title: title, size: size, state: .empty, message: page.emptyMessage))
            }
        }
        .environment(\.componentMessages, page.localized ? page.copy : nil)
        .environment(\.locale, L10n.locale)
        .environment(\.layoutDirection, page.copy.direction)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityElement(children: .contain)
        .accessibilityLabel(page.localize(page.content.text("accessibility")))
        .accessibilityIdentifier("art-saved-works")
        .task(id: running ? count : 0) { [count, _rotation] in
            guard running else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard !Task.isCancelled else { return }
                _rotation.wrappedValue.advance(count: count)
            }
        }
    }

    /// The active work comes only from the current authorized snapshot. Keep
    /// revision, permalink and citation in the expanded record, never the face.
    static func face(page: ComponentPage, title: String, size: WidgetGridSize,
                     presentation: WidgetPresentation?, work: ComponentJSON) -> WidgetFaceModel {
        guard let node = page.controls.last, !work.text("objectID").isEmpty, work.text("source") == "met" else {
            return .init(title: title, size: size, state: .error, message: page.errorMessage)
        }
        let id = PageColumn("objectID", in: node, page: page)
        let identifier = id.label + " " + work.text("objectID")
        let fetched = work.text("fetched")
        let parser = ISO8601DateFormatter()
        if fetched.contains(".") { parser.formatOptions.insert(.withFractionalSeconds) }
        let date = parser.date(from: fetched).map { date in
            let recent = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
            let format = Date.FormatStyle.dateTime.month(.abbreviated).day().locale(L10n.locale)
            return date.formatted(recent && size != .large ? format : format.year())
        }
        let name = work.text("title").trimmingCharacters(in: .whitespacesAndNewlines)
        let row = WidgetFaceRow(title: name.isEmpty ? page.title : name, value: date ?? identifier,
                                detail: date == nil ? nil : identifier)
        return .init(title: title, size: size, rows: [row], presentation: presentation)
    }

    private func showDetails() {
        rotation.paused = true
        expanded = true
    }

    private func warning(_ text: String) -> some View {
        Text(verbatim: text).desktopUIFont(.callout)
            .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
    }

    /// Keep the full list and its filter in the card. Neither a popover nor
    /// a separate copy of the work may outlive the parent's display lease.
    private func records(_ node: ComponentJSON, _ works: [ComponentJSON], notice: String) -> some View {
        let columns = node.strings("fields").map { PageColumn($0, in: node, page: page) }
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                warning(notice)
                if rotation.list {
                    PresentationRows(table: false, title: "", columns: columns, rows: works,
                                     action: nil, perform: { _ in }, reference: nil,
                                     reset: { if $0 != nil { rotation.paused = true } },
                                     editor: { _ in AnyView(EmptyView()) })
                } else if let work = works.first {
                    ForEach(columns, id: \.key) { column in
                        if let value = work[column.key], value.objectValue == nil, value.arrayValue == nil {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: column.label).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                                SelectionText(column.display(value)).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .desktopUIFont(.body)
        }
    }

    private func toolbar(_ count: Int, notice: String) -> some View {
        HStack(spacing: 2) {
            if expanded {
                control(L10n.text("Show one saved work"), "chevron.backward", "back") { expanded = false }
            } else {
                if count > 1 && !rotation.list {
                    step(count, backward: true)
                    if size != .small { position(count) }
                    step(count, backward: false)
                }
                Spacer(minLength: 0)
                if !rotation.list {
                    control(L10n.text("Work details and usage rights"), "info.circle", "details",
                            action: showDetails)
                        .accessibilityHint(Text(verbatim: notice))
                }
                if count > 1 { modes }
            }
        }
        .buttonStyle(.plain)
        .labelStyle(.iconOnly)
        .desktopUIFont(.body)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func step(_ count: Int, backward: Bool) -> some View {
        control(backward ? L10n.text("Previous saved work") : L10n.text("Next saved work"),
                backward ? "chevron.backward" : "chevron.forward", backward ? "previous" : "next") {
            rotation.paused = true
            rotation.advance(count: count, backward: backward)
        }
        .accessibilityValue(L10n.text("Saved work \(min(rotation.index + 1, count)) of \(count)"))
    }

    private func position(_ count: Int) -> some View {
        let position = min(rotation.index + 1, count)
        return ZStack {
            Text(verbatim: "\(count) / \(count)").hidden().accessibilityHidden(true)
            Text(verbatim: "\(position) / \(count)")
                .accessibilityLabel(L10n.text("Saved work \(position) of \(count)"))
        }.monospacedDigit().desktopUIFont(.callout).fixedSize()
    }

    @ViewBuilder private var modes: some View {
        if !rotation.list && !voiceOver && !reduceMotion {
            control(rotation.paused ? L10n.text("Resume artwork rotation") : L10n.text("Pause artwork rotation"),
                    rotation.paused ? "play.fill" : "pause.fill", "playback") { rotation.paused.toggle() }
        }
        control(rotation.list ? L10n.text("Show one saved work") : L10n.text("Show saved works as a list"),
                rotation.list ? "rectangle" : "list.bullet", "layout") { rotation.list.toggle() }
    }

    private func control(_ title: String, _ symbol: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).frame(width: 28, height: 28).contentShape(.rect)
        }
        .accessibilityLabel(title).help(title).accessibilityIdentifier("art-" + id)
    }
}
